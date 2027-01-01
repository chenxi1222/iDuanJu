import Foundation
import CryptoKit
import Combine

/// Platform live （斗鱼/虎牙） shared models and HTTP helpers.
///
/// Ported from Simple Live (dart_simple_live) `simple_live_core` site
/// implementations. Everything is fetched live from the platform APIs:
/// categories, room lists and play URLs are never cached as static data
/// (signed play URLs expire in minutes, so they are resolved on tap).

enum LivePlatformKind: String, CaseIterable, Identifiable {
    case douyu, huya, kuaishou, bilibili, douyin, twitch, soop, radio
    var id: String { rawValue }
    var title: String {
        switch self {
        case .huya: return "虎牙"
        case .kuaishou: return "快手"
        case .bilibili: return "哔哩哔哩"
        case .douyu: return "斗鱼"
        case .douyin: return "抖音"
        case .twitch: return "Twitch"
        case .soop: return "SOOP"
        case .radio: return "电台"
        }
    }
}

struct LiveRoomItem: Identifiable, Hashable {
    let platform: LivePlatformKind
    /// Platform room id used to resolve the play URL (douyu rid, huya profileRoom).
    let roomId: String
    let title: String
    let anchor: String
    let cover: String
    var avatar: String = ""
    /// Heat / online value as reported by the platform (not always a real
    /// viewer count).
    let online: Int64
    let category: String
    var id: String { "\(platform.rawValue)|\(roomId)" }
}

/// 三级分类中的三级项：一级是平台（斗鱼/虎牙/快手/哔哩哔哩 tab），
/// 二级是 parentName（如娱乐），三级是本项（如户外）。
/// parentId 是二级分类的平台 id，斗鱼/哔哩哔哩可用它拉二级「全部」房间；
/// 虎牙/快手接口没有二级聚合，只用于归组。
struct LiveCategoryItem: Identifiable, Hashable {
    /// Opaque per-platform id (douyu "2_<cate2Id>", huya gid).
    let id: String
    let name: String
    let parentName: String
    var parentId: String = ""
    /// 同一三级分类可挂在多个二级下（快手热门/网游重叠），
    /// 唯一键带上二级名，避免芯片选中态串组。
    var uid: String { "\(parentName)|\(id)" }
}

struct LivePlayStream {
    let url: URL
    let headers: [String: String]
    let qualityName: String
}

/// One selectable live quality tier (斗鱼 multirates 一档）。
struct LiveQualityOption: Identifiable, Hashable {
    /// "q:<档位 id>"（斗鱼 rate、虎牙码率、哔哩 qn、快手档名）或 "l:<线路 id>"（CDN/格式/源序号）。
    let id: String
    let name: String
    let detail: String
    /// 面板分组标题（画质 / 线路）；空 = 不分组。
    var group: String = ""
}

/// Quality tiers per room, published by the platform client so the
/// player chrome can offer manual switching without threading
/// options through the single-source resolver. Stored per room id:
/// the coordinator preloads the neighbouring room, and its resolve
/// must not overwrite the room on screen (that left the quality
/// panel empty). Only the current room's tiers ever show.
@MainActor
final class LiveQualityCenter: ObservableObject {
    static let shared = LiveQualityCenter()
    /// Key is "<platform>|<roomId>" （电视 "tv|<频道名>"）: the same
    /// room id can exist on several platforms.
    @Published private(set) var byRoom: [String: (options: [LiveQualityOption], selectedIds: Set<String>)] = [:]
    /// Most recent publish per platform prefix, as a panel fallback:
    /// if the on-screen room's entry is missing (e.g. 斗鱼 publishes
    /// under the real rid while the episode vid is the short rid)
    /// the panel must still offer tiers instead of an empty sheet.
    private var lastPublished: [String: (options: [LiveQualityOption], selectedIds: Set<String>)] = [:]

    func publish(roomId: String, options: [LiveQualityOption], selectedIds: Set<String>) {
        byRoom[roomId] = (options, selectedIds)
        if !options.isEmpty {
            lastPublished[String(roomId.split(separator: "|").first ?? "")] = (options, selectedIds)
        }
    }

    func publish(roomId: String, options: [LiveQualityOption], selectedId: String) {
        publish(roomId: roomId, options: options, selectedIds: [selectedId])
    }

    private func entry(for roomId: String) -> (options: [LiveQualityOption], selectedIds: Set<String>)? {
        if let hit = byRoom[roomId], !hit.options.isEmpty { return hit }
        return lastPublished[String(roomId.split(separator: "|").first ?? "")]
    }

    func options(for roomId: String) -> [LiveQualityOption] {
        entry(for: roomId)?.options ?? []
    }

    func selectedIds(for roomId: String) -> Set<String> {
        entry(for: roomId)?.selectedIds ?? []
    }
}

struct LivePlatformError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

// MARK: - Flexible JSON access (platform payloads mix Int/String/Double)

func liveDict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
func liveArray(_ v: Any?) -> [[String: Any]] { v as? [[String: Any]] ?? [] }
func liveStr(_ v: Any?) -> String {
    switch v {
    case let s as String: return s
    case let n as NSNumber: return n.stringValue
    default: return ""
    }
}
func liveInt(_ v: Any?) -> Int64 {
    switch v {
    case let n as NSNumber: return n.int64Value
    case let s as String: return Int64(s) ?? Int64(Double(s) ?? 0)
    default: return 0
    }
}

func liveMD5Hex(_ s: String) -> String {
    Insecure.MD5.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// "326.0万" / "1.8万" style heat strings -> number.
func liveParseHeat(_ s: String) -> Int64 {
    var t = s.trimmingCharacters(in: .whitespaces)
    var mult = 1.0
    if t.hasSuffix("万") { mult = 10_000; t = String(t.dropLast()) }
    if t.hasSuffix("亿") { mult = 100_000_000; t = String(t.dropLast()) }
    return Int64((Double(t) ?? 0) * mult)
}

enum LiveHTTP {
    static func data(url: String, method: String = "GET", headers: [String: String] = [:],
                     body: Data? = nil) async throws -> (Data, HTTPURLResponse?) {
        guard let u = URL(string: url) else { throw LivePlatformError("接口地址无效") }
        var req = URLRequest(url: u)
        req.httpMethod = method
        req.timeoutInterval = 20
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            return (data, response as? HTTPURLResponse)
        } catch {
            throw LivePlatformError("网络请求失败：\(error.localizedDescription)")
        }
    }

    static func json(url: String, method: String = "GET", headers: [String: String] = [:],
                     body: Data? = nil) async throws -> [String: Any] {
        let (data, http) = try await self.data(url: url, method: method, headers: headers, body: body)
        if let http, !(200..<300).contains(http.statusCode) {
            throw LivePlatformError("接口请求失败（HTTP \(http.statusCode)）")
        }
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw LivePlatformError("接口返回异常，可能被平台风控，稍后再试")
        }
        return dict
    }

    static func text(url: String, headers: [String: String] = [:]) async throws -> String {
        let (data, http) = try await self.data(url: url, headers: headers)
        if let http, !(200..<300).contains(http.statusCode) {
            throw LivePlatformError("页面请求失败（HTTP \(http.statusCode)）")
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    static func postForm(url: String, headers: [String: String], form: String) async throws -> [String: Any] {
        var h = headers
        h["Content-Type"] = "application/x-www-form-urlencoded"
        return try await json(url: url, method: "POST", headers: h, body: Data(form.utf8))
    }

    /// Percent-encode one query value (unreserved set only).
    static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}
