import SwiftUI
import BackgroundTasks

/// One playable channel parsed from an extended-M3U playlist.
/// `url`/`headers` are the channel's only line (yang-1989 playlist).
struct LiveChannel: Identifiable, Hashable {
    let index: Int
    let name: String
    let group: String
    let logo: String
    let tvgName: String
    let url: String
    let headers: [String: String]
    var id: String { "\(index)|\(url)" }
}

/// Tolerant extended-M3U parser for the built-in 直播 tab.
///
/// Unlike `M3UImport.parse` (which rejects the whole list on the first unsafe
/// entry, because it mints a plugin), this keeps every channel the player can
/// actually open and silently drops the rest: non-https, non-443 ports,
/// credentials in the URL, and signed/expiring query parameters.
enum LivePlaylist {
    static let defaultURL = "https://iptv.yang-1989.xyz/playlist.m3u"
    /// Second subscription (522 platform-live channels: 虎牙/斗鱼/抖音/
    /// 哔哩/歪歪/Twitch/SOOP…), merged into 电视直播 at the user's request
    /// even though those platforms also have their own tabs.
    static let extraURL = "https://live.yang-1989.eu.org/Live.m3u"
    /// Backup subscription: Pixman (4GTV, 143 台湾频道) self-hosted on the
    /// user's domestic Tencent Cloud box. Optional source — it must never
    /// block refresh or count towards cache completeness (the box is a
    /// free trial expiring ~2027-01-22, and its port may be closed).
    /// Note the litv segment CDN only resolves in Taiwan, so playback
    /// generally needs a 台湾/香港 proxy node; the list itself is backup.
    static let pixmanURL = "http://119.91.32.82:5000/4gtv.m3u"
    /// 央视频 (64 路央视+卫视) self-hosted on the user's US VPS
    /// (ysp-live, 1080p) behind Cloudflare Tunnel. Optional source like
    /// Pixman — best-effort only, never gates refresh. Verified playable
    /// from the US datacenter IP 2026-12-24 (CCTV-1 segment ~7.9 Mbps).
    static let yspURL = "https://ysp.weidc.cc.cd/all.m3u"
    static let defaultURLs = [defaultURL, extraURL, pixmanURL, yspURL]
    /// Indices of the required subscriptions (yang ×2). The Pixman backup
    /// (index 2) and 央视频 (index 3) are best-effort only.
    private static let requiredIndices = [0, 1]

    private static let signedKeys: Set<String> = [
        "sign", "signature", "sig", "token", "access_token", "auth", "auth_key",
        "authorization", "key", "api_key", "password", "pass", "secret",
        "expire", "expires", "expiry", "volcsecret", "volctime", "s_anchor",
    ]

    /// Platform live-stream groups mixed into TV playlists (斗鱼直播、虎牙直播…).
    /// The user doesn't want them in 电视直播 — platform rooms have their own
    /// tabs. Matched by explicit platform names so normal TV groups that
    /// merely contain 直播 (e.g. 体育直播) are never dropped.
    private static let platformLiveNames: Set<String> = [
        "tiktok", "twitch", "yy", "快手", "抖音", "斗鱼", "虎牙", "酷狗",
        "bilibili", "哔哩哔哩", "小红书", "微博", "youtube", "facebook",
        "instagram", "花椒", "映客", "陌陌", "一直播", "淘宝", "京东",
    ]

    static func isPlatformLiveGroup(_ group: String) -> Bool {
        // Strip emoji/decoration/spaces, e.g. "🔥 斗鱼直播" -> "斗鱼直播".
        let name = group.lowercased().filter { $0.isLetter || $0.isNumber }
        if name.contains("tg频道") || name.contains("telegram") { return true }
        if platformLiveNames.contains(name) { return true }
        guard name.hasSuffix("直播") else { return false }
        return platformLiveNames.contains(String(name.dropLast(2)))
    }

    /// Favorite key: decoration-insensitive channel name (keeps "+" so
    /// CCTV5+ never collides with CCTV5).
    static func normalizeName(_ raw: String) -> String {
        raw.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "+" }
    }

    /// 中间分类 (region) for a playlist group, e.g. yang 清单的
    /// 中國/咪視 -> 国内, 香港/台灣 -> 港台. Unknown groups land in 其他
    /// so a future playlist with 国外/海外 groups maps without code changes.
    static func region(forGroup group: String) -> String {
        let g = group.lowercased()
        let hkTw = ["香港", "澳門", "澳门", "台灣", "台湾", "港台", "hongkong", "taiwan", "macau"]
        if hkTw.contains(where: { g.contains($0) }) { return "港台" }
        let domestic = ["中國", "中国", "央视", "央視", "卫视", "衛視", "咪視", "咪视",
                        "地方", "省份", "cctv", "cgtn",
                        // Second playlist's platform groups (虎牙「娱乐」etc.).
                        "虎牙", "斗鱼", "抖音", "哔哩", "歪歪", "游戏"]
        if domestic.contains(where: { g.contains($0) }) { return "国内" }
        let foreign = ["国外", "國外", "海外", "国际", "國際", "美国", "美國", "英国", "英國",
                       "twitch", "soop",
                       "日本", "韩国", "韓國", "法国", "法國", "德国", "德國", "印度", "泰国",
                       "泰國", "越南", "新加坡", "马来", "馬來", "印尼", "菲律宾", "菲律賓",
                       "俄罗斯", "俄羅斯", "加拿大", "澳大利亚", "澳大利亞", "欧洲", "歐洲",
                       "美洲", "亚洲", "亞洲", "非洲", "中东", "中東", "拉美",
                       "foreign", "international", "usa", "japan", "korea"]
        if foreign.contains(where: { g.contains($0) }) { return "国外" }
        return "其他"
    }

    /// Chip/row label for a raw group-title: "•中國「Relay」" -> "中國".
    static func displayGroup(_ group: String) -> String {
        var s = group.trimmingCharacters(in: CharacterSet(charactersIn: "•·・-— \t"))
        if let r = s.range(of: "「") { s = String(s[..<r.lowerBound]) }
        s = s.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? group : s
    }

    static func isPlayable(_ raw: String) -> Bool {
        guard let c = URLComponents(string: raw),
              ["http", "https"].contains(c.scheme?.lowercased() ?? ""),
              let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil else { return false }
        for item in c.queryItems ?? [] {
            let k = item.name.lowercased()
            if signedKeys.contains(k) || k.hasPrefix("x-amz-") || k.hasPrefix("x-goog-") { return false }
        }
        return true
    }

    private static func attribute(_ key: String, in line: String) -> String? {
        // key="value" with the value allowed to contain '=' but not '"'.
        guard let r = line.range(of: "\(key)=\"") else { return nil }
        let rest = line[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let v = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }

    /// Relative stream/logo addresses resolve against the playlist URL
    /// (borrowed from dart_simple_live's M3uParser._resolve).
    private static func resolve(_ raw: String, base: URL?) -> String {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, let base, URL(string: value)?.scheme == nil else { return value }
        return URL(string: value, relativeTo: base)?.absoluteString ?? value
    }

    static func parse(_ text: String, baseURL: URL? = nil) -> [LiveChannel] {
        // TXT playlists ("分组,#genre#" headers, "频道名,地址" lines),
        // borrowed from dart_simple_live's M3uParser TXT branch.
        if !text.contains("#EXTINF"), text.contains("#genre#") {
            var out: [LiveChannel] = []
            var group = "全部频道"
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                if line.hasSuffix("#genre#") {
                    let name = line.replacingOccurrences(of: "#genre#", with: "")
                        .trimmingCharacters(in: CharacterSet(charactersIn: ",， \t"))
                    if !name.isEmpty { group = name }
                    continue
                }
                guard let comma = line.firstIndex(of: ",") else { continue }
                let name = String(line[..<comma]).trimmingCharacters(in: .whitespaces)
                let url = resolve(String(line[line.index(after: comma)...]), base: baseURL)
                guard !name.isEmpty, !isPlatformLiveGroup(group), isPlayable(url) else { continue }
                out.append(LiveChannel(index: out.count, name: name, group: group,
                                       logo: "", tvgName: "", url: url, headers: [:]))
            }
            return out
        }
        var out: [LiveChannel] = []
        var pending: (name: String, group: String, logo: String, tvgName: String, headers: [String: String])?
        var fallbackGroup: String?
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF:") {
                // Channel name is after the last comma outside quotes; the
                // common shape has exactly one, but titles may contain commas.
                var name = ""
                var inQuotes = false
                var lastComma: String.Index?
                for i in line.indices {
                    if line[i] == "\"" { inQuotes.toggle() }
                    else if line[i] == ",", !inQuotes { lastComma = i }
                }
                if let lastComma { name = String(line[line.index(after: lastComma)...]).trimmingCharacters(in: .whitespaces) }
                var headers: [String: String] = [:]
                if let ua = attribute("http-user-agent", in: line) { headers["User-Agent"] = ua }
                if let ref = attribute("http-referrer", in: line) { headers["Referer"] = ref }
                pending = (
                    name: name,
                    group: attribute("group-title", in: line) ?? fallbackGroup ?? "全部频道",
                    logo: resolve(attribute("tvg-logo", in: line) ?? "", base: baseURL),
                    tvgName: attribute("tvg-name", in: line) ?? attribute("tvg-id", in: line) ?? "",
                    headers: headers
                )
            } else if line.hasPrefix("#EXTGRP:") {
                let g = String(line.dropFirst("#EXTGRP:".count)).trimmingCharacters(in: .whitespaces)
                if !g.isEmpty {
                    fallbackGroup = g
                    if var p = pending { p.group = g; pending = p }
                }
            } else if line.hasPrefix("#EXTVLCOPT:") {
                let option = String(line.dropFirst("#EXTVLCOPT:".count))
                let parts = option.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, var p = pending else { continue }
                let value = String(parts[1]).trimmingCharacters(in: .whitespaces)
                switch parts[0].lowercased() {
                case "http-user-agent": p.headers["User-Agent"] = value
                case "http-referrer": p.headers["Referer"] = value
                default: break
                }
                pending = p
            } else if line.hasPrefix("#") {
                continue
            } else {
                defer { pending = nil }
                let url = resolve(line, base: baseURL)
                guard let p = pending, !p.name.isEmpty, !isPlatformLiveGroup(p.group),
                      isPlayable(url) else { continue }
                out.append(LiveChannel(index: out.count, name: p.name, group: p.group,
                                       logo: p.logo, tvgName: p.tvgName, url: url, headers: p.headers))
            }
        }
        return out
    }

    static func fetchText(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https"
                // Sole http exception: the self-hosted Pixman backup list.
                || urlString == pixmanURL else {
            throw LivePlaylistError.badURL
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15",
                     forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw LivePlaylistError.http(http.statusCode)
        }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        guard text.contains("#EXTINF") || text.contains("#genre#") else { throw LivePlaylistError.notPlaylist }
        return text
    }

    static func fetch(_ urlString: String) async throws -> [LiveChannel] {
        parse(try await fetchText(urlString), baseURL: URL(string: urlString))
    }

    /// Merge playlists in order, dropping duplicate stream URLs (the two
    /// yang lists share the 温馨提示 entries, and the second list repeats
    /// its announcement URL). Same channel on a different URL is a
    /// different line and is kept. Indices are reassigned.
    static func merged(_ lists: [[LiveChannel]]) -> [LiveChannel] {
        var seen = Set<String>()
        var out: [LiveChannel] = []
        for list in lists {
            for ch in list where seen.insert(ch.url).inserted {
                out.append(LiveChannel(index: out.count, name: ch.name, group: ch.group,
                                       logo: ch.logo, tvgName: ch.tvgName,
                                       url: ch.url, headers: ch.headers))
            }
        }
        return out
    }

    /// Bundled merged snapshot of both yang playlists (128 + 522 channels,
    /// deduped). The online addresses sit behind Cloudflare and 403
    /// datacenter IPs, so the bundled file is the reliable source; online
    /// refresh is best-effort.
    static func bundled() -> [LiveChannel] {
        guard let url = Bundle.main.url(forResource: "live-playlist", withExtension: "m3u"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return merged([parse(text, baseURL: URL(string: defaultURL))])
    }

    // MARK: - 定时后台刷新订阅
    //
    // The yang playlist is a subscription: refresh it every 6 hours without
    // the user pulling to refresh. Three triggers share `refreshIfStale()`:
    // an hourly check while the app runs (直播页), returning to foreground,
    // and a BGAppRefreshTask while the app is closed (system-scheduled, so
    // the exact time is up to iOS). A successful fetch is cached on disk;
    // failures keep the last good cache, then the bundled copy.

    static let backgroundTaskID = "com.local.STV.live-playlist-refresh"
    static let refreshInterval: TimeInterval = 6 * 60 * 60
    private static let lastRefreshKey = "stv.live.playlistLastRefresh"

    /// One cache file per subscription, so a source that fails to refresh
    /// keeps its own last good copy instead of dropping out of the merge.
    private static func cacheURL(for index: Int) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(index == 0 ? "live-playlist-cache.m3u"
                                               : "live-playlist-cache-\(index + 1).m3u")
    }

    private static var isStale: Bool {
        let last = UserDefaults.standard.double(forKey: lastRefreshKey)
        return last <= 0 || Date().timeIntervalSince1970 - last >= refreshInterval
    }

    /// Parse one subscription's text; Pixman/央视频 groups get a prefix so
    /// their generic chips don't mix with the yang groups.
    private static func channels(from text: String, index: Int) -> [LiveChannel] {
        let parsed = parse(text, baseURL: URL(string: defaultURLs[index]))
        let prefix: String
        switch index {
        case 2: prefix = "Pixman·"
        case 3: prefix = "央视频·"
        default: return parsed
        }
        return parsed.map {
            LiveChannel(index: $0.index, name: $0.name, group: "\(prefix)\($0.group)",
                        logo: $0.logo, tvgName: $0.tvgName, url: $0.url, headers: $0.headers)
        }
    }

    private static func cachedChannels(for index: Int) -> [LiveChannel] {
        guard let url = cacheURL(for: index),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return channels(from: text, index: index)
    }

    /// Last successfully fetched playlists from disk, merged + deduped.
    static func cached() -> [LiveChannel] {
        merged(defaultURLs.indices.map { cachedChannels(for: $0) })
    }

    /// True when every required subscription has a cached copy. An old
    /// install may only have the first list cached; that must not count
    /// as fresh. The Pixman backup never counts (best-effort only).
    private static var cacheComplete: Bool {
        requiredIndices.allSatisfy { !cachedChannels(for: $0).isEmpty }
    }

    private static func saveCache(_ text: String, for index: Int) {
        guard let url = cacheURL(for: index) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Fetch + cache all subscriptions now (concurrently) and return the
    /// merged, deduped channels. A source that fails falls back to its
    /// cache, then to the bundled snapshot, so one dead list never halves
    /// the channel list. Nil only when nothing could be fetched at all.
    @discardableResult
    static func refreshNow() async -> [LiveChannel]? {
        async let first = try? fetchText(defaultURLs[0])
        async let second = try? fetchText(defaultURLs[1])
        async let third = try? fetchText(defaultURLs[2])
        async let fourth = try? fetchText(defaultURLs[3])
        let texts = [await first, await second, await third, await fourth]
        var lists: [[LiveChannel]] = []
        var fetchedAny = false
        for (index, text) in texts.enumerated() {
            if let text {
                let channels = channels(from: text, index: index)
                if !channels.isEmpty {
                    saveCache(text, for: index)
                    lists.append(channels)
                    fetchedAny = true
                    continue
                }
            }
            let cache = cachedChannels(for: index)
            lists.append(cache)
        }
        guard fetchedAny else { return nil }
        // Only the required yang lists gate the 6-hour timer; a dead
        // Pixman backup must not force a refresh on every launch.
        if requiredIndices.allSatisfy({ texts[$0] != nil }) {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastRefreshKey)
        }
        // Bundled snapshot only as filler when a source failed with no
        // cache; appending it always would resurrect removed channels.
        // Dedup keeps the fresh entries first.
        if requiredIndices.contains(where: { lists[$0].isEmpty }) {
            return merged(lists + [bundled()])
        }
        return merged(lists)
    }

    /// Refresh only when the cache is older than `refreshInterval`.
    static func refreshIfStale() async {
        guard isStale else { return }
        await refreshNow()
    }

    /// Ask iOS to wake the app later for the next refresh. Re-submitting
    /// replaces the pending request, so calling this often is harmless.
    static func scheduleBackgroundRefresh(after delay: TimeInterval = refreshInterval) {
        let request = BGAppRefreshTaskRequest(identifier: backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: delay)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Fresh cache first; online fetch when stale (or forced by pull-to-
    /// refresh); stale cache, then bundled copy, when the fetch fails.
    static func loadChannels(force: Bool = false) async -> [LiveChannel] {
        let cache = cached()
        if !force, !cache.isEmpty, !isStale, cacheComplete { return cache }
        if let online = await refreshNow() { return online }
        return cache.isEmpty ? bundled() : cache
    }
}

enum LivePlaylistError: LocalizedError {
    case badURL, http(Int), notPlaylist
    var errorDescription: String? {
        switch self {
        case .badURL: return "清单地址无效，只支持 https 地址"
        case .http(let code): return "清单拉取失败（HTTP \(code)）"
        case .notPlaylist: return "这个地址返回的不是 M3U 频道清单"
        }
    }
}

/// 直播 home: M3U channel list with group chips and search, fixed in the bottom
/// tab bar next to 漫画. Tapping a channel plays it in the app player as a live
/// channel list, so the player's own channel/guide panels keep working.
struct LiveHomeView: View {
    @State private var channels: [LiveChannel] = []
    @State private var selectedGroup: String?
    /// 中间分类：国内/港台/国外/其他；nil = 全部。
    @State private var selectedRegion: String?
    @State private var query = ""
    @State private var loading = false
    @State private var error: String?
    @State private var playing: LiveChannel?
    @State private var showURLSettings = false
    @AppStorage(LiveEPG.urlDefaultsKey) private var epgURL = LiveEPG.defaultURL
    @State private var draftEPGURL = ""
    @State private var epg: [String: [LiveProgramme]] = [:]
    /// Flat top-level sections: 电视直播 (M3U) alongside the four platforms.
    @State private var section: LiveSection = .tv
    @State private var searchNonce = 0
    /// Favorite channels by normalized name (stable across line/URL churn,
    /// unlike dart_simple_live which keys favorites by line URL).
    @State private var favorites: Set<String> = []
    @State private var showFavoritesOnly = false
    // No channel probing: the yang relay enforces a single concurrent
    // stream per IP and serves a 「请勿多开，保持唯一」 slate to extra
    // opens. Range-GETting every channel URL for a status dot counted as
    // opening 128 streams, and the still-running probe overlapped the
    // tapped channel's playback, so the player showed that slate.
    // Never request a channel's stream URL except to play it.

    private static let favoritesKey = "stv.live.favoriteChannels"

    enum LiveSection: String, CaseIterable, Identifiable {
        case tv, douyu, huya, kuaishou, bilibili
        var id: String { rawValue }
        var title: String {
            switch self {
            case .tv: return "电视直播"
            case .douyu: return "斗鱼"
            case .huya: return "虎牙"
            case .kuaishou: return "快手"
            case .bilibili: return "哔哩哔哩"
            }
        }
        var platform: LivePlatformKind? { LivePlatformKind(rawValue: rawValue) }
        var icon: String {
            switch self {
            case .tv: return "tv.fill"
            case .douyu: return "fish.fill"
            case .huya: return "pawprint.fill"
            case .kuaishou: return "bolt.fill"
            case .bilibili: return "play.rectangle.fill"
            }
        }
    }

    private var searchPlaceholder: String {
        section == .tv ? "在「电视直播」\(channels.count) 个频道中搜索"
                       : "搜索\(section.title)直播间（回车搜索）"
    }

    /// 中间分类 present in the playlist, fixed order 国内/港台/国外/其他.
    private var regions: [String] {
        let present = Set(channels.map { LivePlaylist.region(forGroup: $0.group) })
        return ["国内", "港台", "国外", "其他"].filter { present.contains($0) }
    }

    /// Groups under the selected 中间分类 (all groups when 全部).
    private var groups: [String] {
        var seen = Set<String>()
        return channels
            .filter { selectedRegion == nil || LivePlaylist.region(forGroup: $0.group) == selectedRegion }
            .compactMap { seen.insert($0.group).inserted ? $0.group : nil }
    }

    private var visible: [LiveChannel] {
        channels.filter { ch in
            (!showFavoritesOnly || favorites.contains(LivePlaylist.normalizeName(ch.name)))
                && (selectedRegion == nil || LivePlaylist.region(forGroup: ch.group) == selectedRegion)
                && (selectedGroup == nil || ch.group == selectedGroup)
                && (query.isEmpty || ch.name.localizedCaseInsensitiveContains(query))
        }
    }

    private func toggleFavorite(_ ch: LiveChannel) {
        let key = LivePlaylist.normalizeName(ch.name)
        if favorites.contains(key) { favorites.remove(key) } else { favorites.insert(key) }
        UserDefaults.standard.set(Array(favorites), forKey: Self.favoritesKey)
    }

    var body: some View {
        Group {
            if let platform = section.platform {
                LivePlatformView(platform: platform, searchQuery: query, searchNonce: searchNonce)
                    .id(platform.rawValue)
            } else {
                tvBody
            }
        }
        .liquidTopBar {
            topSection.padding(.top, 8).padding(.bottom, 8)
        }
        .background(STVTheme.bg.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showURLSettings) { urlSettingsSheet }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.home")
    }

    private var tvBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if loading && channels.isEmpty {
                    DSLoading(label: "正在拉取频道清单…").padding(.top, 60)
                } else if let error, channels.isEmpty {
                    DSEmptyState("频道清单拉取失败", systemImage: "antenna.radiowaves.left.and.right",
                                 message: error, actionTitle: "重试") { Task { await load(force: true) } }
                        .padding(.top, 60)
                } else if channels.isEmpty {
                    DSEmptyState("没有可播放的频道", systemImage: "tv.slash",
                                 message: "清单里没有可播放的频道，下拉刷新试试。",
                                 actionTitle: "刷新清单") { Task { await load(force: true) } }
                        .padding(.top, 60)
                } else {
                    if let error {
                        Text(error).dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(STVTheme.accentWarm).padding(.horizontal, 16)
                    }
                    LazyVStack(spacing: 2) {
                        ForEach(visible) { ch in
                            Button { playing = ch } label: { channelRow(ch) }
                                .buttonStyle(PressScale(scale: 0.98))
                                .accessibilityIdentifier("live.channel.\(ch.index)")
                        }
                    }
                    .padding(.horizontal, 12)
                    if visible.isEmpty {
                        DSEmptyState("没有匹配的频道", systemImage: "magnifyingglass",
                                     message: "换个关键词，或切到「全部」分组看看。")
                            .padding(.top, 30)
                    }
                }
            }
            .padding(.top, 4).padding(.bottom, 24)
            .compatScrollContent()
        }
        .scrollIndicators(.hidden)
        .refreshable { await load(force: true) }
        .task { if channels.isEmpty { await load() } }
        .task {
            // 定时刷新：App 开着时每小时检查一次，清单超过 6 小时就自动拉新。
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                await load()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willEnterForegroundNotification)) { _ in
            // 后台期间刷新过/已过期：回前台立刻对齐最新清单。
            Task { await load() }
        }
        .navigationDestination(item: $playing) { ch in
            LivePlayerView(channels: channels, start: ch)
        }
    }

    /// Top section styled like 漫画: search pill + right pill (直播 · 频道数), then group chips.
    private var topSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .semibold))
                    TextField(searchPlaceholder, text: $query,
                              prompt: Text(searchPlaceholder).foregroundColor(STVTheme.secondary))
                        .submitLabel(.search)
                        .onSubmit { if section != .tv { searchNonce += 1 } }
                        .font(.system(size: 14.5)).foregroundStyle(STVTheme.text).tint(STVTheme.accent)
                        .accessibilityIdentifier("live.search.input")
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                                .foregroundStyle(STVTheme.tertiary)
                                .frame(width: 28, height: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("清除搜索")
                    }
                }
                .foregroundStyle(STVTheme.secondary)
                .padding(.horizontal, 14).frame(height: 42).contentShape(Capsule())
                .ymControlSurface(Capsule(style: .continuous), floating: true)
                if section == .tv {
                // 手动刷新按钮: force-refetch both subscriptions now,
                // bypassing the 6-hour cache (same as pull-to-refresh).
                Button { Task { await load(force: true) } } label: {
                    Group {
                        if loading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .foregroundStyle(STVTheme.accent)
                    .frame(width: 42, height: 42).contentShape(Circle())
                    .ymControlSurface(Circle(), floating: true)
                }
                .buttonStyle(GlassPress())
                .disabled(loading)
                .accessibilityIdentifier("live.refresh")
                .accessibilityLabel("手动刷新频道清单")
                Menu {
                    Button { Task { await load(force: true) } } label: { Label("刷新清单", systemImage: "arrow.clockwise") }
                    Button { openURLSettings() } label: { Label("直播设置", systemImage: "gearshape") }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "line.3.horizontal.decrease").font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(STVTheme.accent)
                        Text("电视 · \(channels.count)").font(.system(size: 13.5, weight: .semibold))
                    }
                    .foregroundStyle(STVTheme.text)
                    .padding(.horizontal, 14).frame(height: 42).contentShape(Capsule())
                    .ymControlSurface(Capsule(style: .continuous), floating: true)
                }
                .buttonStyle(GlassPress())
                .accessibilityIdentifier("live.channels").accessibilityLabel("直播清单设置")
                }
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(LiveSection.allCases) { item in
                        GlassChip(title: item.title, selected: section == item, systemImage: item.icon) { section = item }
                    }
                }.padding(.horizontal, 16)
            }
            .frame(height: 34)
            .compatScrollBounceBasedOnSize(axes: .horizontal)
            if section == .tv && !channels.isEmpty {
                // 中间分类行：全部/收藏 + 国内/港台/国外/其他
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        GlassChip(title: "全部", selected: selectedRegion == nil && !showFavoritesOnly) {
                            selectedRegion = nil; selectedGroup = nil; showFavoritesOnly = false
                        }
                        GlassChip(title: "收藏", selected: showFavoritesOnly, systemImage: "star.fill") {
                            showFavoritesOnly.toggle()
                        }
                        ForEach(regions, id: \.self) { r in
                            GlassChip(title: r, selected: selectedRegion == r && !showFavoritesOnly) {
                                selectedRegion = r; selectedGroup = nil; showFavoritesOnly = false
                            }
                        }
                    }.padding(.horizontal, 16)
                }
                .frame(height: 34)
                .compatScrollBounceBasedOnSize(axes: .horizontal)
                // 分组行：所选中间分类下的清单分组
                if groups.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 8) {
                            GlassChip(title: "全部", selected: selectedGroup == nil && !showFavoritesOnly) {
                                selectedGroup = nil; showFavoritesOnly = false
                            }
                            ForEach(groups, id: \.self) { g in
                                GlassChip(title: LivePlaylist.displayGroup(g),
                                          selected: selectedGroup == g && !showFavoritesOnly) {
                                    selectedGroup = g; showFavoritesOnly = false
                                }
                            }
                        }.padding(.horizontal, 16)
                    }
                    .frame(height: 34)
                    .compatScrollBounceBasedOnSize(axes: .horizontal)
                }
            }
        }
    }

    private func channelRow(_ ch: LiveChannel) -> some View {
        HStack(spacing: 12) {
            Group {
                if ch.logo.isEmpty {
                    Image(systemName: "play.tv").font(.system(size: 18))
                        .foregroundStyle(STVTheme.tertiary)
                } else {
                    CoverView(url: ch.logo, corner: 8, maxPixelSize: CoverPixels.thumb)
                }
            }
            .frame(width: 46, height: 46)
            .background(STVTheme.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(ch.name).dsFont(15, .medium, relativeTo: .body)
                    .foregroundStyle(STVTheme.text).lineLimit(1)
                HStack(spacing: 5) {
                    Text(LivePlaylist.displayGroup(ch.group))
                        .dsFont(12, relativeTo: .caption)
                        .foregroundStyle(STVTheme.secondary).lineLimit(1)
                }
                let guide = LiveEPG.nowNext(in: epg, tvgName: ch.tvgName, name: ch.name)
                if let now = guide.now {
                    Text("\(now.start.formatted(date: .omitted, time: .shortened)) \(now.title)")
                        .dsFont(12, relativeTo: .caption)
                        .foregroundStyle(STVTheme.accent).lineLimit(1)
                }
                if let next = guide.next {
                    Text("下一 \(next.start.formatted(date: .omitted, time: .shortened)) \(next.title)")
                        .dsFont(12, relativeTo: .caption)
                        .foregroundStyle(STVTheme.tertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            // Gesture, not a nested Button: the whole row is already a Button.
            Image(systemName: favorites.contains(LivePlaylist.normalizeName(ch.name)) ? "star.fill" : "star")
                .font(.system(size: 17))
                .foregroundStyle(favorites.contains(LivePlaylist.normalizeName(ch.name)) ? Color.yellow : STVTheme.tertiary)
                .frame(width: 36, height: 36).contentShape(Rectangle())
                .onTapGesture { toggleFavorite(ch) }
                .accessibilityLabel(favorites.contains(LivePlaylist.normalizeName(ch.name)) ? "取消收藏" : "收藏频道")
            Image(systemName: "play.circle.fill").font(.system(size: 20))
                .foregroundStyle(STVTheme.accent)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    private var urlSettingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://iptv.yang-1989.xyz/epg.xml.gz", text: $draftEPGURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: { Text("节目单（EPG）") } footer: {
                    Text("XMLTV 节目单，频道列表与播放器节目单页显示。默认合并两个节目单源。")
                }
            }
            .navigationTitle("直播设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showURLSettings = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并拉取") {
                        epgURL = draftEPGURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        showURLSettings = false
                        selectedRegion = nil; selectedGroup = nil
                        Task { await load() }
                    }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func openURLSettings() {
        draftEPGURL = epgURL
        showURLSettings = true
    }

    private func load(force: Bool = false) async {
        Task { epg = await LiveEPG.cachedFetch(epgURL) }
        // VPS tvproxy is deleted; drop any stored token so nothing routes there.
        UserDefaults.standard.removeObject(forKey: "stv.live.proxyToken")
        if favorites.isEmpty {
            favorites = Set(UserDefaults.standard.stringArray(forKey: Self.favoritesKey) ?? [])
        }
        if loading { return }
        loading = true
        defer { loading = false }
        let fetched = await LivePlaylist.loadChannels(force: force)
        if fetched.isEmpty {
            error = "频道清单拉取失败"
        } else {
            error = nil
            // 定时/回前台刷新只更新磁盘缓存；正在播放时不动当前列表，
            // 免得播放器被重建打断，退出后下一次 load 自然用新清单。
            // 清单没变化时也不重排列表。
            guard playing == nil, fetched != channels else { return }
            channels = fetched
            if let r = selectedRegion,
               !fetched.contains(where: { LivePlaylist.region(forGroup: $0.group) == r }) {
                selectedRegion = nil; selectedGroup = nil
            }
            if let g = selectedGroup, !fetched.contains(where: { $0.group == g }) { selectedGroup = nil }
        }
    }
}

/// Plays the tapped channel in the app player. The whole playlist is handed over
/// as the live channel list (episodes are channels, `page` is the group name,
/// `media` carries the logo JSON the player's channel panel reads), and the
/// resolve closure returns each channel's stream directly.
private struct LivePlayerView: View {
    let channels: [LiveChannel]
    let start: LiveChannel

    var body: some View {
        // Player 节目单 page + now/next line read through LiveHooks;
        // without this they always show 这一天没有节目单.
        let guideChannels = channels
        LiveHooks.guide = { _, ep, day in
            let ch = guideChannels.first { $0.url == ep.vid || $0.name == ep.title }
            let url = UserDefaults.standard.string(forKey: LiveEPG.urlDefaultsKey) ?? LiveEPG.defaultURL
            let epg = await LiveEPG.cachedFetch(url)
            return LiveEPG.dayProgrammes(in: epg, tvgName: ch?.tvgName ?? "",
                                         name: ch?.name ?? ep.title, on: day)
                .map { LiveProgram(start: $0.start, end: $0.stop, title: $0.title) }
        }
        LiveHooks.program = { _, ep in
            let ch = guideChannels.first { $0.url == ep.vid || $0.name == ep.title }
            let url = UserDefaults.standard.string(forKey: LiveEPG.urlDefaultsKey) ?? LiveEPG.defaultURL
            let epg = await LiveEPG.cachedFetch(url)
            let guide = LiveEPG.nowNext(in: epg, tvgName: ch?.tvgName ?? "",
                                        name: ch?.name ?? ep.title)
            guard guide.now != nil || guide.next != nil else { return nil }
            return LiveHooks.Program(now: guide.now?.title ?? "",
                                     next: guide.next?.title ?? "")
        }
        let series = HGSeries(source: .liveTV, seriesId: "playlist", title: "直播",
                              cover: start.logo, orientation: "landscape")
        let episodes = channels.enumerated().map { i, ch in
            HGEpisode(ep: i + 1, vid: ch.url, duration: 0, title: ch.name,
                      page: ch.group, media: Self.logoJSON(ch.logo))
        }
        var detail = HGSeriesDetail(source: .liveTV, seriesId: series.seriesId, title: "直播",
                                    cover: start.logo, author: nil, actors: [], onlineTime: 0,
                                    totalEps: episodes.count, episodes: episodes,
                                    episodeLabel: "共\(episodes.count)个频道")
        detail.isLive = true
        let byIndex = channels
        return PlayerScreen(series: series, startIndex: start.index, detail: detail, resolve: { i in
            guard byIndex.indices.contains(i) else { throw LivePlaylistError.badURL }
            let ch = byIndex[i]
            guard let url = URL(string: ch.url) else { throw LivePlaylistError.badURL }
            return .remote(url, ch.headers)
        })
    }

    private static func logoJSON(_ logo: String) -> String? {
        guard !logo.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["logo": logo]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}
