import Foundation

/// 同步 v2 的三个段名（规格见「段映射」）。旧 manifest 中的 tvbox / novels / legado
/// 段（已移除功能）解码时忽略，不下载、不写回。
enum Sync2Segment: String, CaseIterable, Sendable {
    case prefs
    case portable
    case plugins
}

/// 一个段的描述符：未压缩原始字节的 SHA-256 与字节数。
struct Sync2SegmentInfo: Codable, Equatable, Sendable {
    var sha256: String
    var bytes: Int

    init(sha256: String, bytes: Int) {
        self.sha256 = sha256
        self.bytes = bytes
    }

    init(data: Data) {
        sha256 = Sync2Codec.sha256(data)
        bytes = data.count
    }
}

/// `sync2/manifest.json` 与 `sync2/manifest.previous.json` 的内容。
struct Sync2Manifest: Codable, Equatable, Sendable {
    static let version = 2
    static let folderName = "sync2"
    static let blobsFolderName = "blobs"
    static let fileName = "manifest.json"
    static let previousFileName = "manifest.previous.json"

    private static let currentFilePath = "\(folderName)/\(fileName)"
    private static let previousFilePath = "\(folderName)/\(previousFileName)"

    var version: Int
    var segments: [String: Sync2SegmentInfo]

    init(_ infos: [Sync2Segment: Sync2SegmentInfo]) {
        version = Self.version
        segments = Dictionary(uniqueKeysWithValues: infos.map { ($0.key.rawValue, $0.value) })
    }

    static var currentPath: String { currentFilePath }
    static var previousPath: String { previousFilePath }

    static func blobPath(_ sha256: String) -> String { "\(folderName)/\(blobsFolderName)/\(sha256)" }

    /// 三个段的描述符；缺任何一段返回 nil。旧 manifest 的额外段不在此列。
    var infos: [Sync2Segment: Sync2SegmentInfo]? {
        var out: [Sync2Segment: Sync2SegmentInfo] = [:]
        for segment in Sync2Segment.allCases {
            guard let info = segments[segment.rawValue] else { return nil }
            out[segment] = info
        }
        return out.count == Sync2Segment.allCases.count ? out : nil
    }

    func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// 解码：版本必须为 2，必须包含当前三个段名（旧版额外段忽略），哈希必须是 64 位小写十六进制。
    static func decode(_ data: Data) throws -> Sync2Manifest {
        guard let manifest = try? JSONDecoder().decode(Sync2Manifest.self, from: data) else {
            throw Sync2Error.corrupt("manifest 无法解析")
        }
        guard manifest.version == version else { throw Sync2Error.corrupt("manifest 版本 \(manifest.version) 不受支持") }
        let names = Set(manifest.segments.keys)
        let expected = Set(Sync2Segment.allCases.map(\.rawValue))
        guard expected.isSubset(of: names) else { throw Sync2Error.corrupt("manifest 段名不完整") }
        for (name, info) in manifest.segments {
            guard Sync2Codec.isHexDigest(info.sha256) else { throw Sync2Error.corrupt("段 \(name) 的哈希非法") }
            guard info.bytes >= 0 else { throw Sync2Error.corrupt("段 \(name) 的长度非法") }
        }
        return manifest
    }
}
