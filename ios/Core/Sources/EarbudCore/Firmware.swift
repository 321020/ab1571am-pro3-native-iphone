import Foundation

#if canImport(CryptoKit)
    import CryptoKit
#elseif os(Linux)
    import CHash
#endif

struct WorkflowError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw WorkflowError(message) }
}

func hexString(_ bytes: some Sequence<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

func digest(_ data: Data) -> String {
    #if canImport(CryptoKit)
        return hexString(SHA256.hash(data: data))
    #else
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = data.withUnsafeBytes { SHA256($0.bindMemory(to: UInt8.self).baseAddress, data.count, &bytes) }
        return hexString(bytes)
    #endif
}

func little(_ n: Int, _ count: Int = 4) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) }
}

extension Collection where Element == UInt8, Index == Int {
    // Callers validate the complete envelope first. Data slices can have a nonzero startIndex.
    func le(_ offset: Int, _ count: Int = 2) -> Int {
        var n = 0
        for i in 0..<count { n |= Int(self[startIndex + offset + i]) << (8 * i) }
        return n
    }
}

enum Flash {
    static let size = 0x800000
    static let base = 0x0800_0000
    static let mcu = 0x1ca000..<0x408000
    static let boot = 0x3000..<0x13000
    static let dsp = 0x14000..<0x1ca000
    static let storage = 0x4b1000..<0x6f0000
    static let configRegion = 0x7ef000..<size
    static let sample = 0x7f8300
    static let sdk = "IoT_SDK_for_BT_Audio_V3.10.0.c43sp_YFY_1"
    static let build = "2026/10/12 15:44:12 GMT +08:00"
    static let version = "V310.1.865.11"
    static let bootHash = "d317425d5cd7a0525fd80c719fb3caef9474b8bd50d93c19794cabba7275de28"
    static let dspHash = "5f4f3e3da51cfd62163b7f1234fccc8123a3b89bd520ed7cf254ba3df022e469"
    static let layout = [
        (0x1000, 0x1000, 8), (0x2000, 0x1000, 1), (0x3000, 0x10000, 3),
        (0x1ca000, 0x23e000, 4), (0x14000, 0x1b6000, 6), (0x4b1000, 0x33f000, 7),
        (0x7f0000, 0x10000, 15), (0x408000, 0x20000, 9), (0x46f000, 0x42000, 10),
        (0x428000, 0x47000, 16), (0x13000, 0x1000, 68),
    ]

    static func validateLayout(_ data: Data) throws {
        try require(data.count >= 0x218, "分区表不完整。")
        for (i, part) in layout.enumerated() {
            let r = i * 48
            try require(
                data.le(r + 12, 4) == base + part.0 && data.le(r + 20, 4) == part.1
                    && data.le(r + 48, 1) == part.2, "分区布局不匹配。")
        }
        try require(data.dropFirst(0x210).prefix(8).elementsEqual("DUMMYEND".utf8), "分区表结束标记无效。")
    }
}

public enum Firmware: String, CaseIterable, Identifiable, Codable, Sendable {
    // Existing raw values also identify pending installations across app updates.
    case popup, native, original
    public static let defaultTarget: Firmware = .popup
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .popup: return "iPhone 原生控制弹窗版"
        case .native: return "iPhone 原生控制版"
        case .original: return "原版固件"
        }
    }
    public var detail: String {
        switch self {
        case .popup: return "支持降噪和通透，增加近距离配对提示和连接卡片。实际显示取决于配对状态。"
        case .native: return "在 iPhone 蓝牙设置里切换降噪和通透，同步耳机柄操作，沿用原有弹窗设置。"
        case .original: return "恢复原始主控，保留配对、校准和设备信息上报设置。"
        }
    }
    var webTarget: String {
        switch self {
        case .popup: return "popup"
        case .native: return "upgrade"
        case .original: return "rollback"
        }
    }
    public var fileName: String {
        switch self {
        case .popup: return "pro3-apple-popup.fota.bin"
        case .native: return "pro3-apple-native.fota.bin"
        case .original: return "pro3-original-rollback.fota.bin"
        }
    }
    public var url: URL { URL(string: "https://www.helious.xyz/pro3/packages/" + fileName)! }
    public var packageHash: String {
        switch self {
        case .popup: return "e7bee70a00637fa4e72e6e1a6b1107690da82bfdce79e1c3d5fc928bd9fafbd6"
        case .native: return "5a9360a8abdda8231852985c5959d72b031e49bed0cdc84fa4b080e4b39796dc"
        case .original: return "eb27b920ee9bd52a9b3fa9a3f8ac024e34d4e035d5228eb0d2f7e3020e23df46"
        }
    }
    public var runningHash: String {
        switch self {
        case .popup: return ProbeResult.popupHash
        case .native: return ProbeResult.patchedHash
        case .original: return ProbeResult.originalHash
        }
    }
    public static let fileSize = 2_355_200
    public static func matching(_ hash: String) -> Firmware? { allCases.first { $0.runningHash == hash } }

    public func verify(_ bytes: Data) throws {
        try require(
            bytes.count == Self.fileSize && digest(bytes) == packageHash
                && digest(bytes.dropFirst(4096)) == runningHash, "成品包的长度或校验值不匹配，未写入。")
    }
}

struct ProgramPair: Sendable, Equatable {
    let boot: String
    let dsp: String

    // A row is one complete combination for both ears, never a list of
    // independently interchangeable components. Only R1 has fast-path data.
    static let catalog: [(id: String, programs: ProgramPair)] = [
        ("A3065-R1", ProgramPair(boot: Flash.bootHash, dsp: Flash.dspHash))
    ]
    static func profile(_ ears: [ProgramPair]) -> String? {
        guard ears.count == 2, ears[0] == ears[1] else { return nil }
        return catalog.first { $0.programs == ears[0] }?.id
    }
}

public struct Inspection: Sendable, Equatable {
    public let sdk: String
    public let build: String
    public let version: String
    public let levels: [Int]
    public let states: [Int]
    public let hash: String
    let channel: UInt8
    let peer: [UInt8]
    var observed: [ProgramPair]
    // OTA keeps both readings in connection order. Archive mode still
    // expects one identical source for its two-image ZIP.
    public internal(set) var versions: [String] = []
    public internal(set) var hashes: [String] = []
    var online: Bool { versions.count == 2 && hashes.count == 2 }
    var onlineFast: Bool { online && hashes[0] == hashes[1] && Firmware.matching(hashes[0]) != nil }
    func updateReady() throws {
        try require(online && UpdateOffer.lookup(versions) != nil, "没有适用于当前耳机的更新。")
        try require(levels.count == 2 && levels.allSatisfy { (21...100).contains($0) }, "双耳电量都需高于 20%。")
        try require(states.count == 2 && states.allSatisfy { [0xffff, 0x101].contains($0) },
                    "耳机有未结束的升级，请先复核。")
        try require(!hashes.allSatisfy { $0 == Firmware.popup.runningHash }, "双耳已经是弹窗版。")
    }

    public var current: Firmware? { Firmware.matching(hash) }
    public var known: Bool {
        sdk == Flash.sdk && build == Flash.build && version == Flash.version
            && current != nil && profileID == "A3065-R1"
    }
    public var profileID: String? { ProgramPair.profile(observed) }
    public var hardwareMatches: Bool { profileID != nil }
    public var fast: Bool { known && hardwareMatches && backupIssue == nil }
    // Read-only identity proof is independent of the version stored by the
    // accessory. Unknown programs cannot become an installation source here.
    var canVerifyEqualSamples: Bool {
        let pinned = sdk == Flash.sdk && build == Flash.build && current != nil && hardwareMatches
        // Incompatible hardware can only produce a verified, local diagnostic backup.
        let diagnostic = !hardwareMatches && observed.count == 2 && !sdk.isEmpty && !build.isEmpty
        return backupIssue == nil && (pinned || diagnostic)
            && version.range(of: #"^V[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,4}\.[0-9]{1,4}$"#, options: .regularExpression) != nil
    }
    public var backupIssue: String? {
        guard states.count == 2, states[0] == states[1], [0xffff, 0x0101].contains(states[0]) else {
            return "两耳状态不一致或安装尚未完成。请先复核，切勿重复提交。"
        }
        guard levels.count == 2, levels.allSatisfy({ (60...100).contains($0) }) else {
            return "两耳电量均需达到 60%，请先充电。"
        }
        return nil
    }
    public var installationIssue: String? {
        if let issue = backupIssue { return issue }
        if hardwareMatches { return nil }
        var parts = [String]()
        for (i, program) in observed.enumerated() {
            let label = i == 0 ? "连接耳的" : "另一耳的"
            if program.boot != Flash.bootHash { parts.append(label + "启动程序") }
            if program.dsp != Flash.dspHash { parts.append(label + "音频程序") }
        }
        return (parts.isEmpty ? "启动程序或音频程序" : parts.joined(separator: "、"))
            + "与已验证版本不同，仅支持备份。"
    }
    public func eligible(for target: Firmware?) throws {
        if let issue = backupIssue { throw WorkflowError(issue) }
        if let target {
            if let issue = installationIssue { throw WorkflowError(issue) }
            try require(hash != target.runningHash, "双耳已经在运行所选固件，无需重复安装。")
        }
    }
    func sameAs(_ other: Inspection) -> Bool {
        sdk == other.sdk && build == other.build && version == other.version && states == other.states
            && hash == other.hash && channel == other.channel && peer == other.peer
            && observed == other.observed && versions == other.versions && hashes == other.hashes
    }
    public var report: Report {
        Report(
            checked: ProbeResult(levels: levels, version: version, states: states, hashes: [hash, hash]),
            build: build)
    }
}

/// Local hints only. They never authorize a package, an identity or a write.
struct FeaturePreferences: Equatable, Sendable {
    let service: UInt8?
    let proximity: UInt8?
    let reporting: UInt8?
    let groupComplete: Bool

    static func advice(_ pair: [Self], for target: Firmware = .native) -> String {
        if target == .popup {
            let note = "弹窗版运行时启用近距离配对提示，信息完整加载后向已连接的手机发送设备信息。不会改写配对和校准区。"
            guard pair.count == 2, pair.allSatisfy({
                $0.groupComplete && ($0.proximity ?? 255) <= 2 && ($0.reporting ?? 255) <= 1
            }) else { return note + "部分功能配置未能确认，弹窗可能不显示。" }
            return note + (pair.contains { $0.proximity == 2 }
                ? "部分提示取决于连接状态。" : "一副样机已确认出现弹窗，实际效果取决于耳机和 iPhone 的配对状态。")
        }
        guard pair.count == 2 else { return "暂时无法判断弹窗和卡片效果，安装会保留原设置。" }
        let prefix = pair[0] != pair[1] ? "两耳功能设置有差异。" : pair[0].service != 0 ? "检测到不同的功能设置。" : ""
        if pair.contains(where: { $0.reporting == 0 }) {
            return prefix + "设备信息上报未全部开启，图片或连接卡片可能不显示。"
        }
        guard pair.allSatisfy({ $0.reporting == 1 && $0.groupComplete }) else {
            return prefix + "设备信息配置未能完整确认，弹窗和卡片效果待实测。"
        }
        if pair.allSatisfy({ $0.proximity == 0 }) {
            return prefix + "检测到近距离配对和设备信息上报设置，弹窗以 iPhone 实际显示为准。"
        }
        if pair.allSatisfy({ $0.proximity == 1 }) {
            return prefix + "部分近距离配对提示可能不出现，连接后仍可能显示卡片。"
        }
        if pair.allSatisfy({ $0.proximity == 0 || $0.proximity == 2 }) {
            return prefix + "近距离配对提示还取决于耳机的连接状态。"
        }
        return prefix + "弹窗和卡片以 iPhone 实际显示为准。"
    }
}

struct Settings {
    let binding: String?
    let features: FeaturePreferences
    let diagnostics: PreferenceSummary

    static func bindingHash(_ a: [UInt8], _ b: [UInt8]) throws -> String {
        try require(
            [a, b].allSatisfy { $0.count == 16 && !$0.allSatisfy { $0 == 0 } && !$0.allSatisfy { $0 == 255 } },
            "双耳识别记录无效。")
        return digest(Data(a + b))
    }

    init(_ image: Data) throws {
        try require(image.count == Flash.size, "需要每耳完整的 8 MiB 备份。")
        try self.init(area: Data(image.suffix(65536)))
    }

    init(area: Data) throws {
        try require(area.count == 65536, "配置区长度不完整。")
        let data = Array(area)
        var seen = Set<String>()
        var keys = [String: [UInt8]]()
        let limits = [
            "FB00": 1, "FB01": 12, "FB17": 18, "FB18": 18, "FB02": 5, "FB07": 10,
            "FB19": 8, "FB24": 2,
        ]
        var lengths = [String: Int]()
        var values = [String: UInt8]()
        var offsets = [String: Int]()
        for sector in stride(from: 0, to: data.count, by: 4096) {
            try require(
                data[sector..<(sector + 4)].elementsEqual("NVDM".utf8) && data[sector + 10] == 1, "配置区格式不匹配。")
            guard data[sector + 8] == 0xe0 else { continue }
            var i = sector + 12
            while i + 20 <= sector + 4096 && [0xf8, 0xfc, 0xfe].contains(data[i]) {
                let groupCount = Int(data[i + 6])
                let keyCount = Int(data[i + 7])
                let first = i + 20
                let second = first + groupCount
                let value = second + keyCount
                let end = value + data.le(i + 8)
                try require(
                    data[i + 1] == UInt8(sector / 4096) && data.le(i + 4) == i - sector - 12
                        && (1...64).contains(groupCount) && (1...64).contains(keyCount)
                        && end + 2 <= sector + 4096, "配置记录越界。")
                var lo = 0
                var hi = 0
                for field in [(i + 1)..<first, first..<value, value..<end] {
                    for j in field {
                        if (j - field.lowerBound) % 2 == 0 { lo += Int(data[j]) } else { hi += Int(data[j]) }
                    }
                }
                try require((lo & 255) | ((hi & 255) << 8) == data.le(end), "配置记录校验失败。")
                if data[i] == 0xfc {
                    func name(_ start: Int, _ stop: Int) throws -> String {
                        let bytes = data[start..<(stop - 1)]
                        try require(data[stop - 1] == 0 && bytes.allSatisfy { $0 > 0 && $0 < 128 }, "配置键无效。")
                        return String(decoding: bytes, as: UTF8.self)
                    }
                    let group = try name(first, second)
                    let key = try name(second, value).uppercased()
                    let unique = seen.insert(group + "\0" + key).inserted
                    try require(unique, "存在重复的设备配置记录。")
                    // Do not retain identifier fields from the info group. Only their
                    // lengths and the three optional single-byte values are needed.
                    if limits[key] != nil || key == "FC04" || key == "FB03" {
                        lengths[key] = lengths[key] == nil ? end - value : -1
                        if ["FC04", "FB03", "FB00"].contains(key) {
                            values[key] = lengths[key] == 1 ? data[value] : nil
                            offsets[key] = i
                        }
                    }
                    if ["FB02", "F33E", "F33F"].contains(key) {
                        try require(keys[key] == nil, "设备配置记录不唯一。")
                        keys[key] = Array(data[value..<end])
                    }
                }
                i = end + 2
            }
        }
        try require(keys["FB02"] == Array("A3065".utf8), "备份的耳机型号不匹配。")
        if let a = keys["F33E"], let b = keys["F33F"] {
            binding = try Self.bindingHash(a, b)
        } else {
            binding = nil
        }
        diagnostics = PreferenceSummary(lengths: lengths, limits: limits, values: values, offsets: offsets)
        features = FeaturePreferences(
            service: values["FC04"], proximity: values["FB03"], reporting: values["FB00"],
            groupComplete: limits.allSatisfy { key, size in (1...size).contains(lengths[key] ?? 0) })
    }
}
