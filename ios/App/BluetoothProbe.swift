@preconcurrency import CoreBluetooth
import EarbudCore
import Foundation

/// One connection, created only on an explicit lookup. The manager callbacks,
/// queue, ATT write acknowledgments and RACE continuations share the main actor.
@MainActor
final class BluetoothProbe: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency
    CBPeripheralDelegate, EarbudLink
{
    struct Choice: Identifiable {
        let id: UUID
        let label: String
    }

    private let serviceID = CBUUID(string: "5052494D-2DAB-0341-6972-6F6861424C45")
    private let txID = CBUUID(string: "43484152-2DAB-3241-6972-6F6861424C45")
    private let rxID = CBUUID(string: "43484152-2DAB-3141-6972-6F6861424C45")
    private var central: CBCentralManager?
    private var device: CBPeripheral?
    private var output: CBCharacteristic?
    private var input: CBCharacteristic?
    private var framer = GATTFramer()
    private var incoming = [Data]()
    private var receiver: CheckedContinuation<Data, Error>?
    private var transmitter: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?
    private var poll: Task<Void, Never>?
    private var closed = false
    private var collecting = false
    private var selected = false
    private var maximum = 0
    private(set) var connected = false

    var status: ((String) -> Void)?
    var candidates: (([Choice]) -> Void)?
    var ready: (() -> Void)?
    var stopped: ((String) -> Void)?

    func start() {
        guard central == nil, !closed else { return }
        central = CBCentralManager(
            delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        arm(45, "等待蓝牙授权超时。请在 iPhone 设置中检查蓝牙权限。")
    }
    private func arm(_ seconds: TimeInterval, _ message: String) {
        deadline?.cancel()
        deadline = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.fail(message)
        }
    }
    private func disarm() {
        deadline?.cancel()
        deadline = nil
    }
    private func fail(_ reason: String) {
        guard !closed else { return }
        let notify = stopped
        shutdown(TransportError(reason))
        notify?(reason)
    }
    func close() { shutdown(CancellationError()) }
    private func shutdown(_ error: Error) {
        guard !closed else { return }
        closed = true
        connected = false
        disarm()
        poll?.cancel()
        poll = nil
        let read = receiver
        let write = transmitter
        receiver = nil
        transmitter = nil
        if let device {
            device.delegate = nil
            central?.cancelPeripheralConnection(device)
        }
        central?.delegate = nil
        central = nil
        device = nil
        output = nil
        input = nil
        status = nil
        ready = nil
        candidates = nil
        stopped = nil
        incoming.removeAll()
        read?.resume(throwing: error)
        write?.resume(throwing: error)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central, !closed else { return }
        switch central.state {
        case .poweredOn:
            guard !collecting, !selected else { return }
            collecting = true
            central.registerForConnectionEvents(options: [.serviceUUIDs: [serviceID]])
            status?("正在查找已连接耳机的诊断服务")
            arm(45, "iPhone 没有找到耳机诊断服务。请先在系统蓝牙中连接双耳，并退出其他耳机工具。能播放音频不代表开放了诊断通道。")
            refresh()
            poll = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                    guard self?.collecting == true else { return }
                    self?.refresh()
                }
            }
        case .unknown: break
        case .unauthorized: fail("请在 iPhone 的“设置”中允许此应用访问蓝牙。")
        case .poweredOff: fail("蓝牙已关闭。请先连接左右耳机。")
        case .unsupported: fail("这台设备不支持所需的蓝牙服务。")
        default: fail("蓝牙状态变化，请重新连接。")
        }
    }
    func centralManager(
        _ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent,
        for peripheral: CBPeripheral
    ) {
        guard central === self.central else { return }
        if collecting {
            refresh()
        } else if event == .peerDisconnected && peripheral.identifier == device?.identifier {
            fail("耳机已断开连接。")
        }
    }
    private func refresh() {
        guard let central, central.state == .poweredOn, collecting else { return }
        let items = central.retrieveConnectedPeripherals(withServices: [serviceID]).map {
            Choice(id: $0.identifier, label: $0.name ?? "未命名耳机")
        }
        candidates?(items)
    }

    func select(_ id: UUID) {
        guard !closed, !selected, collecting, let central, central.state == .poweredOn else { return }
        let matches = central.retrieveConnectedPeripherals(withServices: [serviceID]).filter {
            $0.identifier == id
        }
        guard matches.count == 1, let p = matches.first else { return fail("所选设备已不可用，请重新查找。") }
        selected = true
        collecting = false
        poll?.cancel()
        device = p
        p.delegate = self
        status?("连接耳机诊断服务")
        arm(20, "连接诊断服务超时，请退出其他耳机管理应用。")
        central.connect(p, options: nil)
    }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central, peripheral === device else { return }
        status?("检查耳机服务")
        arm(15, "无法发现指定耳机服务。")
        peripheral.discoverServices([serviceID])
    }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if central === self.central && peripheral === device { fail("无法连接耳机的诊断服务。") }
    }
    func centralManager(
        _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
    ) {
        if central === self.central && peripheral === device { fail("耳机连接已中断。") }
    }
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        if peripheral === device && invalidatedServices.contains(where: { $0.uuid == serviceID }) {
            fail("诊断服务发生变化，请重新连接。")
        }
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === device else { return }
        let matches = peripheral.services?.filter { $0.uuid == serviceID } ?? []
        guard error == nil, matches.count == 1, let s = matches.first else { return fail("没有找到唯一的目标服务。") }
        status?("核对收发特征")
        arm(15, "查找蓝牙收发通道超时。")
        peripheral.discoverCharacteristics([txID, rxID], for: s)
    }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?)
    {
        guard peripheral === device, service.uuid == serviceID else { return }
        let tx = service.characteristics?.filter { $0.uuid == txID } ?? []
        let rx = service.characteristics?.filter { $0.uuid == rxID } ?? []
        guard error == nil, tx.count == 1, rx.count == 1, let send = tx.first, let listen = rx.first,
            send.properties.contains(.write), listen.properties.contains(.notify)
        else { return fail("耳机缺少可确认写入或接收通知的通道。") }
        output = send
        input = listen
        // Cap to a short characteristic operation, even when .withResponse
        // advertises a larger, prepared-write maximum.
        maximum = min(
            peripheral.maximumWriteValueLength(for: .withResponse),
            peripheral.maximumWriteValueLength(for: .withoutResponse))
        guard maximum >= 20 else { return fail("蓝牙通道的数据长度不足。") }
        status?("订阅耳机回复")
        arm(12, "耳机通知订阅超时。")
        peripheral.setNotifyValue(true, for: listen)
    }
    func peripheral(
        _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard peripheral === device, characteristic === input else { return }
        guard error == nil, characteristic.isNotifying else { return fail("无法接收耳机通知。") }
        guard !connected else { return }
        disarm()
        connected = true
        ready?()
    }

    func send(_ packet: Data, splitProof: Bool) async throws {
        let parts = try GATTFramer.fragments(packet, limit: maximum, splitProof: splitProof)
        for part in parts {
            try Task.checkCancellation()
            guard connected, let device, device.state == .connected, let output, transmitter == nil,
                receiver == nil
            else { throw TransportError("蓝牙连接已中断或正在等待上一次操作。") }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                transmitter = continuation
                arm(12, "耳机没有确认蓝牙数据，已停止。")
                device.writeValue(part, for: output, type: .withResponse)
            }
        }
    }
    func nextFrame(timeout: TimeInterval) async throws -> Data {
        try Task.checkCancellation()
        guard connected, receiver == nil, transmitter == nil else { throw TransportError("无法继续接收耳机回复。") }
        if !incoming.isEmpty { return incoming.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = continuation
            arm(timeout, "等待耳机回复超时，未自动重试。")
        }
    }
    func peripheral(
        _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard peripheral === device, characteristic === output else { return }
        guard error == nil, let transmitter else { return fail("耳机没有正常确认蓝牙数据。") }
        disarm()
        self.transmitter = nil
        transmitter.resume()
    }
    func peripheral(
        _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
    ) {
        guard peripheral === device, characteristic === input else { return }
        guard error == nil, let bytes = characteristic.value else { return fail("耳机通知缺少数据。") }
        do {
            for data in try framer.feed(bytes) {
                if let receiver {
                    self.receiver = nil
                    disarm()
                    receiver.resume(returning: data)
                } else {
                    guard incoming.count < 48 else { return fail("意外收到太多蓝牙回复。") }
                    incoming.append(data)
                }
            }
        } catch { fail(error.localizedDescription) }
    }
}

struct TransportError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
