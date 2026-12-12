import Foundation
import CoreBluetooth
import Combine
import EarbudCore

/// CoreBluetooth callbacks and deadlines share the main serial queue. One controller
/// serves one selected device, with at most one in-flight, fixed-scope query.
final class BluetoothProbe: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    struct Choice: Identifiable {
        let id: UUID
        let label: String
    }
    @Published private(set) var busy = false
    @Published private(set) var choices: [Choice] = []
    @Published private(set) var report: Report?
    @Published private(set) var status = "先在 iPhone 蓝牙设置中连接双耳，再开始检测。"
    @Published private(set) var progress = 0.0
    @Published private(set) var errorMessage: String?

    private let serviceID = CBUUID(string: "5052494d-2dab-0341-6972-6f6861424c45")
    private let txID = CBUUID(string: "43484152-2dab-3241-6972-6f6861424c45")
    private let rxID = CBUUID(string: "43484152-2dab-3141-6972-6f6861424c45")
    private var manager: CBCentralManager?
    private var device: CBPeripheral?
    private var output: CBCharacteristic?
    private var input: CBCharacteristic?
    private var probe = Probe()
    private var timer: Timer?
    private var awaiting = false
    private var attAccepted = false
    private var replyComplete = false

    func loadSample() {
        guard !busy else { return }
        report = .sample
        errorMessage = nil
        status = "演示模式，未访问蓝牙。"
        progress = 0
    }

    func start() {
        guard !busy else { return }
        errorMessage = nil
        report = nil
        progress = 0
        probe = Probe()
        busy = true
        status = "等待蓝牙授权"
        manager = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
        timeout(45)
    }

    func cancel() {
        guard busy else { return }
        finish("检测已停止，可随时重新开始。")
    }

    private func timeout(_ seconds: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            guard let self, self.busy else { return }
            self.fail(self.status + "超时。请检查系统蓝牙连接，关闭其他耳机管理工具后重试。")
        }
    }

    private func fail(_ message: String) {
        errorMessage = message
        finish("未完成检测")
    }

    private func finish(_ message: String) {
        timer?.invalidate()
        timer = nil
        status = message
        busy = false
        choices = []
        awaiting = false
        if let device {
            device.delegate = nil
            manager?.cancelPeripheralConnection(device)
        }
        manager?.delegate = nil
        manager = nil
        device = nil
        output = nil
        input = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard busy, central === manager else { return }
        switch central.state {
        case .poweredOn:
            guard device == nil else { return }
            central.registerForConnectionEvents(options: [.serviceUUIDs: [serviceID]])
            listConnected(central)
        case .unknown: break
        case .unauthorized: fail("请在“设置”中允许本应用访问蓝牙。")
        case .poweredOff: fail("请打开蓝牙并连接耳机。")
        case .unsupported: fail("当前设备不支持所需的蓝牙功能。")
        default: fail("蓝牙状态已改变，请重新检测。")
        }
    }

    func centralManager(_ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent,
                        for peripheral: CBPeripheral) {
        guard busy, manager === central else { return }
        if device == nil { listConnected(central) }
        else if peripheral.identifier == device?.identifier && event == .peerDisconnected {
            fail("耳机已断开，未完成检测。")
        }
    }

    private func listConnected(_ central: CBCentralManager) {
        let found = central.retrieveConnectedPeripherals(withServices: [serviceID])
        choices = found.map { Choice(id: $0.identifier, label: $0.name ?? "未命名耳机") }
        if choices.isEmpty {
            status = "查找已连接的耳机服务"
            timeout(20)
        } else {
            status = "请选择要检查的耳机"
            timeout(60)
        }
    }

    func select(_ id: UUID) {
        guard busy, device == nil, let manager, choices.contains(where: { $0.id == id }) else { return }
        let matches = manager.retrieveConnectedPeripherals(withServices: [serviceID]).filter { $0.identifier == id }
        guard matches.count == 1, let selected = matches.first else {
            return fail("所选设备已不可用，请重新检测。")
        }
        device = selected
        choices = []
        status = "连接诊断服务"
        selected.delegate = self
        timeout(15)
        manager.connect(selected, options: nil)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, peripheral === device else { return }
        status = "检查耳机服务"
        timeout(15)
        peripheral.discoverServices([serviceID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === manager, peripheral === device else { return }
        fail("无法连接诊断服务。请确认双耳已开机，未被其他应用占用。")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === manager, peripheral === device else { return }
        fail("耳机连接中断，未生成报告。")
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        guard peripheral === device else { return }
        if invalidatedServices.contains(where: { $0.uuid == serviceID }) {
            fail("耳机诊断服务已变化，请重新检测。")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard device === peripheral else { return }
        let matches = peripheral.services?.filter { $0.uuid == serviceID } ?? []
        guard error == nil, matches.count == 1, let service = matches.first else {
            return fail("未找到唯一的目标服务，无法判断耳机是否兼容。")
        }
        status = "查找收发通道"
        timeout(15)
        peripheral.discoverCharacteristics([txID, rxID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard device === peripheral, service.uuid == serviceID else { return }
        let tx = service.characteristics?.filter { $0.uuid == txID } ?? []
        let rx = service.characteristics?.filter { $0.uuid == rxID } ?? []
        guard error == nil, tx.count == 1, rx.count == 1,
              let send = tx.first, let listen = rx.first,
              send.properties.contains(.write), listen.properties.contains(.notify) else {
            return fail("缺少匹配的查询或通知通道。")
        }
        output = send
        input = listen
        status = "订阅耳机回复"
        timeout(12)
        peripheral.setNotifyValue(true, for: listen)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === device, characteristic === input else { return }
        guard error == nil, characteristic.isNotifying else { return fail("无法接收耳机通知。") }
        if !awaiting { sendCurrentQuery() }
    }

    private func sendCurrentQuery() {
        guard !awaiting, let device, let output, let query = probe.outgoing,
              query.count <= 16, query.count <= device.maximumWriteValueLength(for: .withResponse) else {
            return fail("查询长度或传输状态异常。")
        }
        status = probe.step
        progress = probe.progress
        awaiting = true
        attAccepted = false
        replyComplete = false
        timeout(query.count == 16 ? 35 : 12)
        // GATT 'write' carries the query. Probe emits no flash programming, NV or RAM changes.
        device.writeValue(query, for: output, type: .withResponse)
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard device === peripheral, output === characteristic else { return }
        guard awaiting, !attAccepted, error == nil else { return fail(status + "时，耳机未正常确认查询。") }
        attAccepted = true
        advance()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard device === peripheral, input === characteristic else { return }
        guard awaiting, !replyComplete, error == nil, let bytes = characteristic.value, !bytes.isEmpty else {
            return fail("未收到有效的耳机回复。")
        }
        do {
            replyComplete = try probe.receive(bytes)
            advance()
        } catch { fail(error.localizedDescription) }
    }

    private func advance() {
        guard awaiting && attAccepted && replyComplete else { return }
        awaiting = false
        if let result = probe.result {
            progress = 1
            report = Report(checked: result)
            finish("已核对双耳主控，检测连接已释放。")
        } else {
            sendCurrentQuery()
        }
    }
}
