import Foundation
@preconcurrency import CoreBluetooth
import UIKit

// CoreBluetooth runs on the main queue. The bridge exposes the two GATT
// protocols used by Studio, never arbitrary device identifiers or services.
@MainActor final class StudioRadio: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    typealias Completion = (Any?, String?) -> Void
    let profiles = [
        "5052494d-2dab-0341-6972-6f6861424c45": ["43484152-2dab-3241-6972-6f6861424c45", "43484152-2dab-3141-6972-6f6861424c45"],
        "fff0": ["fff1","fff2"]
    ]
    var notify: ((String,String,String) -> Void)?
    weak var presenter: UIViewController?
    private var central: CBCentralManager?
    private var results: [UUID:CBPeripheral] = [:]
    private var picker: Picker?
    private var pending: Completion?
    private var operation = ""
    private var watchdog: Timer?
    private var selected: CBPeripheral?
    private var token = ""
    private var tx: CBCharacteristic?
    private var rx: CBCharacteristic?
    private var fragments = [Data]()
    private var responseWrite = false
    private var active = false
    private func finish(_ value: Any? = true, _ error: String? = nil) {
        watchdog?.invalidate()
        watchdog = nil
        operation = ""
        let cb = pending
        pending = nil
        cb?(error == nil ? value : nil, error)
    }
    func stop(_ reason: String = "Disconnected") {
        picker?.dismiss(animated: true)
        picker = nil
        central?.stopScan()
        let old = token, connected = active
        active = false
        let peripheral = selected
        peripheral?.delegate = nil
        selected = nil
        token = ""
        tx = nil
        rx = nil
        results.removeAll()
        fragments.removeAll()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        finish(nil, reason)
        if connected { notify?(old,"","") }
    }
    func receive(_ msg: [String:Any], reply: @escaping Completion) {
        guard let op = msg["op"] as? String else { reply(nil,"Bad request");return }
        if op == "close" {
            if msg["id"] as? String == token { stop() }
            reply(true,nil)
            return
        }
        guard pending == nil else { reply(nil,"Busy");return }
        if op != "pick" {
            guard selected != nil, !token.isEmpty, msg["id"] as? String == token else {
                reply(nil,"Device disconnected");return
            }
        } else { stop() }
        operation = op
        pending = reply
        watchdog = Timer.scheduledTimer(withTimeInterval: op == "pick" ? 90 : (op == "connect" ? 14 : 10), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.stop("Bluetooth timeout") }
        }
        if op == "pick" {
            if central == nil { central = CBCentralManager(delegate: self, queue:nil) }
            else if let c = central { centralManagerDidUpdateState(c) }
            return
        }
        guard let p = selected else { stop();return }
        if op == "connect" { central?.connect(p);return }
        guard active, p.state == .connected else { stop();return }
        let key = msg["key"] as? String
        if op == "subscribe" || op == "unsubscribe", let rx, rx.uuid.uuidString.lowercased() == key {
            p.setNotifyValue(op=="subscribe", for:rx);return
        }
        if op == "write", let tx, tx.uuid.uuidString.lowercased() == key,
           let encoded = msg["bytes"] as? String, encoded.count <= 1024,
           let data = Data(base64Encoded:encoded), !data.isEmpty, data.count <= 512 {
            let size = p.maximumWriteValueLength(for:responseWrite ? .withResponse : .withoutResponse)
            guard size > 0 else { stop("No write length");return }
            fragments = stride(from:0,to:data.count,by:size).map { data.subdata(in:$0..<min($0+size,data.count)) }
            pump()
        } else { finish(nil,"Unsupported operation") }
    }
    private func pump(){
        guard operation == "write",let p=selected,let characteristic=tx else{return}
        while !fragments.isEmpty {
            if !responseWrite && !p.canSendWriteWithoutResponse{return}
            p.writeValue(fragments.removeFirst(), for: characteristic, type: responseWrite ? .withResponse : .withoutResponse)
            if responseWrite{return}
        }
        finish()
    }
    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .unknown || c.state == .resetting {return}
        guard c.state == .poweredOn else { stop(c.state == .unauthorized ? "请在设置中允许蓝牙访问" : "请打开蓝牙");return }
        guard operation == "pick",picker == nil,let presenter else{return}
        let v=Picker()
        picker=v
        v.onPick={ [weak self] id in
            guard let self, self.operation == "pick" else{return}
            guard let id, let p=self.results[id] else { self.stop("cancelled");return }
            self.central?.stopScan()
            self.picker?.dismiss(animated:true)
            self.picker=nil
            self.results.removeAll()
            self.token=UUID().uuidString
            self.selected=p
            p.delegate=self
            self.finish(["id":self.token,"name":p.name ?? "BLE 耳机"])
        }
        let nav=UINavigationController(rootViewController:v)
        nav.isModalInPresentation=true
        presenter.present(nav,animated:true)
        for p in c.retrieveConnectedPeripherals(withServices:profiles.keys.map{CBUUID(string:$0)}) { add(p,p.name) }
        c.scanForPeripherals(withServices:nil, options:[CBCentralManagerScanOptionAllowDuplicatesKey:false])
    }
    private func add(_ p:CBPeripheral, _ name:String?){
        guard operation=="pick", let picker, results[p.identifier]==nil,results.count<100 else{return}
        results[p.identifier]=p
        picker.items.append((p.identifier,(name?.isEmpty == false ? name! : "未命名设备")+" · "+String(p.identifier.uuidString.suffix(4))))
        picker.tableView.reloadData()
    }
    func centralManager(_ central:CBCentralManager,didDiscover peripheral:CBPeripheral,advertisementData:[String:Any],rssi RSSI:NSNumber){
        add(peripheral,advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name)
    }
    func centralManager(_ central:CBCentralManager,didConnect p:CBPeripheral){
        guard p === selected, operation=="connect" else{return}
        p.discoverServices(profiles.keys.map{CBUUID(string:$0)})
    }
    func centralManager(_ central:CBCentralManager,didFailToConnect p:CBPeripheral,error:Error?){
        if p === selected { stop("BLE connection failed") }
    }
    func centralManager(_ central:CBCentralManager,didDisconnectPeripheral p:CBPeripheral,error:Error?){
        if p === selected { stop() }
    }
    func peripheral(_ p:CBPeripheral,didDiscoverServices error:Error?){
        guard p === selected, operation=="connect" else{return}
        guard error == nil, let services=p.services,
              let svc=services.first(where:{$0.uuid.uuidString.lowercased().hasPrefix("5052494d")}) ?? services.first(where:{$0.uuid==CBUUID(string:"fff0")}),
              let ids=profiles[svc.uuid.uuidString.lowercased()] else {stop("No supported BLE service");return}
        p.discoverCharacteristics(ids.map{CBUUID(string:$0)},for:svc)
    }
    func peripheral(_ p:CBPeripheral,didDiscoverCharacteristicsFor svc:CBService,error:Error?){
        guard p === selected,operation=="connect" else{return}
        let service=svc.uuid.uuidString.lowercased()
        guard error==nil,let list=svc.characteristics,let keys=profiles[service],
              let t=list.first(where:{$0.uuid==CBUUID(string:keys[0])}),
              let r=list.first(where:{$0.uuid==CBUUID(string:keys[1])}),
              t.properties.contains(.write) || t.properties.contains(.writeWithoutResponse),
              r.properties.contains(.notify) || r.properties.contains(.indicate)
        else{stop("Unsupported BLE characteristics");return}
        tx=t;rx=r;responseWrite=t.properties.contains(.write);active=true
        finish(["service":service,"keys":keys] as [String:Any])
    }
    func peripheral(_ p:CBPeripheral,didUpdateNotificationStateFor ch:CBCharacteristic,error:Error?){
        guard p === selected,ch === rx,operation=="subscribe" || operation=="unsubscribe" else{return}
        if error != nil || ch.isNotifying != (operation=="subscribe"){stop("BLE subscription failed")}else{finish()}
    }
    func peripheral(_ p:CBPeripheral,didWriteValueFor ch:CBCharacteristic,error:Error?){
        guard p === selected,ch === tx,operation=="write" else{return}
        if error != nil {stop("BLE write failed")}else{pump()}
    }
    func peripheralIsReady(toSendWriteWithoutResponse p:CBPeripheral){
        if p === selected && !responseWrite {pump()}
    }
    func peripheral(_ p:CBPeripheral,didUpdateValueFor ch:CBCharacteristic,error:Error?){
        guard p === selected,ch === rx,active else{return}
        guard error==nil, let data=ch.value else {stop("BLE receive failed");return}
        notify?(token,ch.uuid.uuidString.lowercased(),data.base64EncodedString())
    }
}
private final class Picker:UITableViewController {
    var items=[(UUID,String)]()
    var onPick:((UUID?)->Void)?
    override func viewDidLoad(){
        super.viewDidLoad()
        title="选择耳机"
        navigationItem.leftBarButtonItem=UIBarButtonItem(barButtonSystemItem:.cancel,target:self,action:#selector(cancel))
        let label=UILabel(frame:CGRect(x:0,y:0,width:300,height:76))
        label.text="正在查找附近的蓝牙设备…\n请取出两耳，只选择你自己的耳机。"
        label.numberOfLines=2
        label.font = .preferredFont(forTextStyle:.footnote)
        label.textAlignment = .center
        tableView.tableHeaderView=label
    }
    @objc func cancel(){onPick?(nil)}
    override func tableView(_ tableView:UITableView,numberOfRowsInSection section:Int)->Int{items.count}
    override func tableView(_ tableView:UITableView,cellForRowAt indexPath:IndexPath)->UITableViewCell{
        let cell=UITableViewCell(style:.default,reuseIdentifier:nil)
        cell.textLabel?.text=items[indexPath.row].1
        return cell
    }
    override func tableView(_ tableView:UITableView,didSelectRowAt indexPath:IndexPath){onPick?(items[indexPath.row].0)}
}
