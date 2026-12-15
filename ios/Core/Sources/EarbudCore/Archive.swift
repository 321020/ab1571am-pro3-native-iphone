import Foundation

struct Coverage: Codable, Equatable, Sendable {
    var read = 0
    var shared = 0
    var blank: Int
    var regions = 7
    func validate(_ role: Int) throws {
        let minimum = 0x6d000 + (role == 0 ? (0xd0000 - 0x14000) + (0x367000 - 0x1ca000) : 0)
        try require(
            regions == 7 && [read, shared, blank].allSatisfy { (0...Flash.size).contains($0) && $0 % 256 == 0 }
                && read + shared + blank == Flash.size && read >= minimum
                && shared == (role == 0 ? 0 : 0x408000 - 0x14000), "备份范围记录不完整。")
    }
}

/// A parsed file can identify the intended version and the original two earbuds.
/// Never pass the file contents to the updater as a firmware image.
public struct BackupReference: Sendable {
    public let target: Firmware?
    let bindings: [String]
    public let isFast: Bool
    public static func read(_ zip: Data) throws -> BackupReference {
        let decoded = try LocalArchive.decode(zip)
        let hash = digest(decoded.images[0].subdata(in: Flash.mcu))
        let snapshot = try Snapshot(decoded.images, hash: hash, coverage: decoded.coverage)
        let target = Firmware.matching(hash)
        if target != nil { try snapshot.checkHardware() }
        return BackupReference(target: target, bindings: snapshot.bindings, isFast: decoded.coverage != nil)
    }
}

/// A read-only summary. No raw settings, pair identifiers or install capability escape.
public struct PairDiagnostic: Sendable {
    public let programDifferences: [String]
    public let source: String
    public let version: String
    public let hardwareMatches: Bool
    public let distinct: Bool
    public let infoComplete: [Bool]
    public let advice: String
    public let popupAdvice: String

    init(source: String, hash: String, hardwareMatches: Bool, bindings: [String], features: [FeaturePreferences],
         programDifferences: [String] = []) {
        self.programDifferences = programDifferences
        self.source = source
        version = Firmware.matching(hash)?.title ?? "其他主控版本"
        self.hardwareMatches = hardwareMatches
        distinct = bindings.count == 2 && bindings[0] != bindings[1]
        infoComplete = features.map { $0.groupComplete }
        advice = FeaturePreferences.advice(features)
        popupAdvice = FeaturePreferences.advice(features, for: .popup)
    }

    public static func checkZIP(_ zip: Data) throws -> PairDiagnostic {
        let decoded = try LocalArchive.decode(zip)
        let hash = digest(decoded.images[0].subdata(in: Flash.mcu))
        let pair = try Snapshot(decoded.images, hash: hash, coverage: decoded.coverage)
        let hardware = pair.profileID != nil
        return PairDiagnostic(
            source: pair.coverage == nil ? "逐页备份 ZIP" : "快速备份 ZIP", hash: hash,
            hardwareMatches: hardware, bindings: pair.bindings, features: pair.features,
            programDifferences: hardware ? [] : pair.programDifferences)
    }
}

struct Snapshot: Sendable {
    let images: [Data]
    let coverage: [Coverage]?
    let bindings: [String]
    let orderedBindings: [String]
    let continuity: PairContinuity
    let features: [FeaturePreferences]
    let diagnostics: [PreferenceSummary]
    let hash: String

    init(_ images: [Data], hash: String, coverage: [Coverage]?) throws {
        try require(
            images.count == 2 && images.allSatisfy { $0.startIndex == 0 && $0.count == Flash.size },
            "双耳备份长度不完整。")
        if let coverage {
            try require(coverage.count == 2, "缺少双耳校验记录。")
            for (i, c) in coverage.enumerated() { try c.validate(i) }
        }
        var keys: [String] = []
        var observed = [FeaturePreferences]()
        var summaries = [PreferenceSummary]()
        for image in images {
            try Flash.validateLayout(image)
            let settings = try Settings(image)
            if let binding = settings.binding { keys.append(binding) }
            observed.append(settings.features)
            summaries.append(settings.diagnostics)
            try require(digest(image.subdata(in: Flash.mcu)) == hash, "备份中的主控与设备不一致。")
        }
        try require(images[0] != images[1], "两耳镜像完全相同，无法确认两耳。")
        self.images = images
        self.hash = hash
        self.coverage = coverage
        bindings = keys.sorted()
        orderedBindings = keys
        let samples = images.map { $0.subdata(in: Flash.sample..<(Flash.sample + 256)) }
        continuity = PairContinuity(samples: samples, ordered: samples[0] == samples[1] ? keys : [])
        features = observed
        diagnostics = summaries
    }

    var profileID: String? {
        ProgramPair.profile(images.map {
            ProgramPair(boot: digest($0.subdata(in: Flash.boot)), dsp: digest($0.subdata(in: Flash.dsp)))
        })
    }

    // Read-only hints about R1's trailing FF bytes. Never used in checkHardware.
    var programDifferences: [String] {
        let regions = [
            (Flash.boot, 38128, Flash.bootHash, "b09cef8450a42a9ccfaf3c09c86dbe0a2869241712579ac832ca8abfb85193fb", "启动程序"),
            (Flash.dsp, 767420, Flash.dspHash, "d8643f450109f0289470847860a9b9b512350b8ba49692aeffebda5f8b2ed223", "音频程序"),
        ]
        var findings = [String]()
        for (i, image) in images.enumerated() {
            for (range, n, full, prefix, label) in regions {
                let part = image.subdata(in: range)
                if digest(part) == full { continue }
                let tail = digest(part.prefix(n)) == prefix
                findings.append((i == 0 ? "连接耳" : "另一耳") + label
                    + (tail ? "仅在参考机的尾部空白范围内有差异" : "在参考机尾部空白范围之前已有差异"))
            }
        }
        return findings
    }

    func checkHardware() throws {
        try require(
            bindings.count == 2 && bindings[0] != bindings[1],
            "无法核实两耳独立标识。")
        // Coverage describes how bytes were read, not which ears supplied them.
        // Imported ZIPs provide only a target and two distinct references. A
        // fresh capture and ordered live comparison are mandatory for staging.
        try require(profileID != nil, "启动程序或音频程序不兼容。")
    }

    func staged(_ target: Firmware) throws -> Bool {
        let regions = images.map { $0.subdata(in: Flash.storage) }
        if regions.allSatisfy({ $0.allSatisfy { $0 == 255 } }) { return false }
        try require(
            regions.allSatisfy { digest($0) == target.packageHash },
            "双耳暂存区有其他内容或上次写入不完整。不会擦除或覆盖。")
        return true
    }
}

/// Byte-compatible with the website's deliberately narrow, four-entry, stored ZIP32 format.
enum LocalArchive {
    static let names = ["connected.bin", "connected.json", "peer.bin", "peer.json"]
    private static let roles = ["connected_ear", "discovered_peer"]
    private static let table: [UInt32] = (0...255).map { i in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c >> 1) ^ (c & 1 == 1 ? 0xedb8_8320 : 0) }
        return c
    }

    static func crc32(_ data: Data) -> Int {
        var crc: UInt32 = .max
        let values = table
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            for byte in buffer { crc = values[Int((crc ^ UInt32(byte)) & 255)] ^ (crc >> 8) }
        }
        return Int(~crc)
    }

    private struct Manifest: Codable {
        var source = "earbud-web"
        var producer = Optional("EarbudLab iOS")
        var target: String
        var target_kind = "random local web session ID, not a Bluetooth address"
        var file: String
        var role: String
        var physical_left_right_known = false
        var start = "0x08000000"
        var bytes_requested = Flash.size
        var page_size = 256
        var pages_verified = Flash.size / 256
        var page_checks = ["command", "status", "address", "length"]
        var hardware_writes = false
        var complete = true
        var sha256: String
        var verification: String?
        var digest_coverage_bytes: Int?
        var pages_read: Int?
        var coverage: Coverage?

        func validate(_ i: Int, _ hash: String, _ session: String?) throws {
            let suffix = String(target.dropFirst(4))
            try require(
                source == "earbud-web" && target.hasPrefix("web-")
                    && UUID(uuidString: suffix)?.uuidString.lowercased() == suffix
                    && suffix.utf8.dropFirst(14).first == 52
                    && ["8", "9", "a", "b"].contains(String(suffix.dropFirst(19).prefix(1)))
                    && (session == nil || session == target) && !hardware_writes && complete
                    && file == names[2 * i] && role == roles[i] && page_size == 256 && start == "0x08000000"
                    && bytes_requested == Flash.size && pages_verified == Flash.size / 256 && sha256 == hash,
                "备份清单、两耳来源或文件校验值不匹配。")
            if let coverage {
                try coverage.validate(i)
                try require(
                    verification == "device-sha256-regions-v1" && digest_coverage_bytes == Flash.size
                        && pages_read == coverage.read / 256, "快速备份校验记录不一致。")
            } else {
                try require(verification == nil && pages_read == nil && digest_coverage_bytes == nil, "备份清单缺失。")
            }
        }
    }

    private static func headers(_ index: Int, _ size: Int, _ crc: Int, _ offset: Int) -> (Data, Data) {
        let name = Array(names[index].utf8)
        var rest: [UInt8] = [20, 0, 0, 8, 0, 0, 0, 0, 0x21, 0]
        rest += little(crc)
        rest += little(size)
        rest += little(size)
        rest += little(name.count, 2) + [0, 0]
        let local = little(0x0403_4b50) + rest + name
        var central = little(0x0201_4b50) + [20, 0] + rest
        central += [UInt8](repeating: 0, count: 10)
        central += little(offset)
        central += name
        return (Data(local), Data(central))
    }

    private static func trailer(_ central: Data, at offset: Int) -> Data {
        var result = central
        let entryCount: [UInt8] = [0, 0, 0, 0, 4, 0, 4, 0]
        result.append(contentsOf: little(0x0605_4b50) + entryCount)
        result.append(contentsOf: little(central.count))
        result.append(contentsOf: little(offset) + [0, 0])
        return result
    }

    static func encode(_ snapshot: Snapshot) throws -> Data {
        let session = "web-" + UUID().uuidString.lowercased()
        var zip = Data()
        var central = Data()
        zip.reserveCapacity(2 * Flash.size + 4096)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for role in 0...1 {
            let image = snapshot.images[role]
            var info = Manifest(
                target: session, file: names[role * 2], role: roles[role], sha256: digest(image))
            if let c = snapshot.coverage?[role] {
                try c.validate(role)
                info.coverage = c
                info.verification = "device-sha256-regions-v1"
                info.pages_read = c.read / 256
                info.digest_coverage_bytes = Flash.size
            }
            for (j, data) in [image, try encoder.encode(info)].enumerated() {
                let (header, dir) = headers(role * 2 + j, data.count, crc32(data), zip.count)
                zip.append(header)
                zip.append(data)
                central.append(dir)
            }
        }
        zip.append(trailer(central, at: zip.count))
        return zip
    }

    static func decode(_ zip: Data) throws -> (images: [Data], coverage: [Coverage]?) {
        let invalid = "请选择本工具保存的原始双耳 ZIP，不要解压或重新打包。"
        try require(
            zip.startIndex == 0 && zip.count > 2 * Flash.size && zip.count <= 2 * Flash.size + 16384, invalid)
        var pos = 0
        var central = Data()
        var images = [Data]()
        var records = [Coverage]()
        var session: String?
        for i in names.indices {
            try require(pos + 30 <= zip.count, invalid)
            let n = zip.le(pos + 18, 4)
            let start = pos + 30 + names[i].utf8.count
            try require(
                (i % 2 == 0 ? n == Flash.size : (1...4096).contains(n)) && start + n <= zip.count, invalid)
            let bytes = zip.subdata(in: start..<(start + n))
            let (header, dir) = headers(i, n, crc32(bytes), pos)
            try require(zip[pos..<start].elementsEqual(header), invalid)
            central.append(dir)
            pos = start + n
            if i % 2 == 0 {
                images.append(bytes)
                continue
            }
            let manifest: Manifest
            do { manifest = try JSONDecoder().decode(Manifest.self, from: bytes) } catch {
                throw WorkflowError("无法识别备份清单。")
            }
            try manifest.validate(i / 2, digest(images[i / 2]), session)
            session = manifest.target
            if let coverage = manifest.coverage { records.append(coverage) }
        }
        try require(
            zip.suffix(from: pos).elementsEqual(trailer(central, at: pos))
                && (records.isEmpty || records.count == 2), invalid)
        return (images, records.isEmpty ? nil : records)
    }
}
