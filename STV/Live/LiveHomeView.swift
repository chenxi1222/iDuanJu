import SwiftUI

/// One playable line of a channel, tagged with the source it came from
/// (borrowed from June6699/dart_simple_live's AggregatedChannel/IptvLine:
/// same-name channels across sources merge into one channel, many lines).
struct LiveLine: Hashable {
    let source: String
    let url: String
    let headers: [String: String]
}

/// One playable channel parsed from an extended-M3U playlist.
/// `url`/`headers` are the primary (aptv) line; `lines` holds every line
/// aggregated for this channel, primary first.
struct LiveChannel: Identifiable, Hashable {
    let index: Int
    let name: String
    let group: String
    let logo: String
    let tvgName: String
    let url: String
    let headers: [String: String]
    var lines: [LiveLine] = []
    var id: String { "\(index)|\(url)" }
}

/// Tolerant extended-M3U parser for the built-in 直播 tab.
///
/// Unlike `M3UImport.parse` (which rejects the whole list on the first unsafe
/// entry, because it mints a plugin), this keeps every channel the player can
/// actually open and silently drops the rest: non-https, non-443 ports,
/// credentials in the URL, and signed/expiring query parameters.
enum LivePlaylist {
    static let defaultURL = "https://raw.githubusercontent.com/Kimentanm/aptv/master/m3u/iptv.m3u"

    /// Backup-line sources borrowed from June6699/dart_simple_live's preset
    /// pool. They only contribute extra lines for channels already in the
    /// aptv list (same normalized name) — they never add channels, so the
    /// list stays the clean 122 the user picked. Each source lists mirrors
    /// in order (raw -> ghfast), first success wins.
    static let backupSources: [(name: String, urls: [String])] = [
        ("咪咕", [
            "https://raw.githubusercontent.com/fanmingming/live/main/tv/m3u/itv.m3u",
            "https://ghfast.top/https://raw.githubusercontent.com/fanmingming/live/main/tv/m3u/itv.m3u",
        ]),
        ("suxuang", [
            "https://raw.githubusercontent.com/suxuang/myIPTV/main/ipv4.m3u",
            "https://ghfast.top/https://raw.githubusercontent.com/suxuang/myIPTV/main/ipv4.m3u",
        ]),
        ("zhi35", [
            "https://live.zhi35.com/iptv.m3u",
            "https://raw.githubusercontent.com/zhi35/iptv/master/iptv.m3u",
        ]),
    ]

    /// Channel-name key for cross-source aggregation. Keeps "+" (CCTV5+
    /// must not collapse into CCTV5) and "4k" (CCTV4K != CCTV4), unlike
    /// the EPG matcher which strips both.
    static func normalizeName(_ raw: String) -> String {
        var s = raw.lowercased().replacingOccurrences(of: "+", with: "plus")
        s = s.filter { $0.isLetter || $0.isNumber }
        for junk in ["高清", "超清", "标清", "hd", "频道"] {
            s = s.replacingOccurrences(of: junk, with: "")
        }
        return s
    }

    /// Merge backup lines into the aptv channels by normalized name,
    /// deduped by URL, capped so one channel doesn't collect dozens.
    static func mergeBackupLines(into channels: [LiveChannel],
                                 from backups: [(source: String, channels: [LiveChannel])]) -> [LiveChannel] {
        var byName: [String: [LiveLine]] = [:]
        for backup in backups {
            for ch in backup.channels {
                byName[normalizeName(ch.name), default: []]
                    .append(LiveLine(source: backup.source, url: ch.url, headers: ch.headers))
            }
        }
        return channels.map { ch in
            var merged = ch
            var lines = [LiveLine(source: "aptv", url: ch.url, headers: ch.headers)]
            var seen: Set<String> = [ch.url]
            for line in byName[normalizeName(ch.name)] ?? [] where seen.insert(line.url).inserted {
                lines.append(line)
                if lines.count >= 6 { break }
            }
            merged.lines = lines
            return merged
        }
    }

    /// Fetch every backup source concurrently (mirrors serial per source);
    /// a dead source is skipped, never blocks the list.
    static func fetchBackupLines() async -> [(source: String, channels: [LiveChannel])] {
        await withTaskGroup(of: (String, [LiveChannel])?.self) { group in
            for source in backupSources {
                group.addTask {
                    for url in source.urls {
                        if let channels = try? await fetch(url), !channels.isEmpty {
                            return (source.name, channels)
                        }
                    }
                    return nil
                }
            }
            var out: [(source: String, channels: [LiveChannel])] = []
            for await result in group {
                if let result { out.append((source: result.0, channels: result.1)) }
            }
            // Stable line order regardless of which source answered first.
            let order = backupSources.map(\.name)
            return out.sorted { (order.firstIndex(of: $0.source) ?? 99) < (order.firstIndex(of: $1.source) ?? 99) }
        }
    }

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

    static func fetch(_ urlString: String) async throws -> [LiveChannel] {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https" else {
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
        return parse(text, baseURL: url)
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
    /// Primary-line probe status by channel URL: 1 fast, 2 slow, 3 dead
    /// (borrowed from dart_simple_live's lineStatus probe).
    @State private var lineStatus: [String: Int] = [:]
    @State private var probeTask: Task<Void, Never>?

    private static let favoritesKey = "stv.live.favoriteChannels"

    enum LiveSection: String, CaseIterable, Identifiable {
        case tv, douyu, huya
        var id: String { rawValue }
        var title: String {
            switch self {
            case .tv: return "电视直播"
            case .douyu: return "斗鱼"
            case .huya: return "虎牙"
            }
        }
        var platform: LivePlatformKind? { LivePlatformKind(rawValue: rawValue) }
        var icon: String {
            switch self {
            case .tv: return "tv.fill"
            case .douyu: return "fish.fill"
            case .huya: return "pawprint.fill"
            }
        }
    }

    private var searchPlaceholder: String {
        section == .tv ? "在「电视直播」\(channels.count) 个频道中搜索"
                       : "搜索\(section.title)直播间（回车搜索）"
    }

    private var groups: [String] {
        var seen = Set<String>()
        return channels.compactMap { seen.insert($0.group).inserted ? $0.group : nil }
    }

    private var visible: [LiveChannel] {
        channels.filter { ch in
            (!showFavoritesOnly || favorites.contains(LivePlaylist.normalizeName(ch.name)))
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
                                 message: error, actionTitle: "重试") { Task { await load() } }
                        .padding(.top, 60)
                } else if channels.isEmpty {
                    DSEmptyState("没有可播放的频道", systemImage: "tv.slash",
                                 message: "清单里没有可播放的频道，下拉刷新试试。",
                                 actionTitle: "刷新清单") { Task { await load() } }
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
        .refreshable { await load() }
        .task { if channels.isEmpty { await load() } }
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
                Menu {
                    Button { Task { await load() } } label: { Label("刷新清单", systemImage: "arrow.clockwise") }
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
            if section == .tv && !groups.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 8) {
                        GlassChip(title: "全部", selected: selectedGroup == nil && !showFavoritesOnly) {
                            selectedGroup = nil; showFavoritesOnly = false
                        }
                        GlassChip(title: "收藏", selected: showFavoritesOnly, systemImage: "star.fill") {
                            showFavoritesOnly.toggle()
                        }
                        ForEach(groups, id: \.self) { g in
                            GlassChip(title: g, selected: selectedGroup == g && !showFavoritesOnly) {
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
                    if let status = lineStatus[ch.url] {
                        Circle()
                            .fill(status == 1 ? Color.green : status == 2 ? Color.orange : Color.red)
                            .frame(width: 7, height: 7)
                    }
                    Text(ch.lines.count > 1 ? "\(ch.group) · \(ch.lines.count)条线路" : ch.group)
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
                    TextField("https://epg.112114.xyz/pp.xml.gz", text: $draftEPGURL)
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
                        selectedGroup = nil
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

    private func load() async {
        Task { epg = await LiveEPG.cachedFetch(epgURL) }
        // VPS tvproxy is deleted; drop any stored token so nothing routes there.
        UserDefaults.standard.removeObject(forKey: "stv.live.proxyToken")
        if favorites.isEmpty {
            favorites = Set(UserDefaults.standard.stringArray(forKey: Self.favoritesKey) ?? [])
        }
        if loading { return }
        loading = true
        defer { loading = false }
        do {
            let fetched = try await LivePlaylist.fetch(LivePlaylist.defaultURL)
            channels = fetched
            error = nil
            if let g = selectedGroup, !fetched.contains(where: { $0.group == g }) { selectedGroup = nil }
            startProbe(fetched)
            // Backup lines merge in afterwards; the aptv list shows first
            // and a slow/dead backup source never blocks it.
            let backups = await LivePlaylist.fetchBackupLines()
            if !backups.isEmpty, channels.map(\.url) == fetched.map(\.url) {
                channels = LivePlaylist.mergeBackupLines(into: fetched, from: backups)
            }
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// Probe each channel's primary line (Range GET, first byte only,
    /// 8 at a time) and paint a status dot, borrowed from
    /// dart_simple_live's line probe. Only primaries: probing every
    /// backup line too would hammer the same few hosts.
    private func startProbe(_ list: [LiveChannel]) {
        probeTask?.cancel()
        lineStatus = [:]
        probeTask = Task {
            for chunkStart in stride(from: 0, to: list.count, by: 8) {
                if Task.isCancelled { return }
                let chunk = Array(list[chunkStart..<min(chunkStart + 8, list.count)])
                await withTaskGroup(of: (String, Int).self) { group in
                    for ch in chunk {
                        group.addTask { (ch.url, await Self.probe(ch)) }
                    }
                    for await (url, status) in group {
                        if !Task.isCancelled { lineStatus[url] = status }
                    }
                }
            }
        }
    }

    private static func probe(_ ch: LiveChannel) async -> Int {
        guard let url = URL(string: ch.url) else { return 3 }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        for (key, value) in ch.headers { req.setValue(value, forHTTPHeaderField: key) }
        let start = Date()
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return 3 }
            for try await _ in bytes { break } // first byte is enough
            return Date().timeIntervalSince(start) < 2 ? 1 : 2
        } catch {
            return 3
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
        let rotator = LineRotator()
        return PlayerScreen(series: series, startIndex: start.index, detail: detail, resolve: { i in
            guard byIndex.indices.contains(i) else { throw LivePlaylistError.badURL }
            let ch = byIndex[i]
            // First resolve plays the aptv line; a re-resolve shortly after
            // (playback failed, user retried) rotates to the next backup
            // line, borrowed from dart_simple_live's auto line switching.
            let lines = ch.lines.isEmpty
                ? [LiveLine(source: "aptv", url: ch.url, headers: ch.headers)] : ch.lines
            let line = lines[rotator.nextIndex(for: i, count: lines.count)]
            guard let url = URL(string: line.url) else { throw LivePlaylistError.badURL }
            return .remote(url, line.headers)
        })
    }

    private static func logoJSON(_ logo: String) -> String? {
        guard !logo.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["logo": logo]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}

/// Per-channel line rotation for the player resolve closure. A resolve
/// within two minutes of the previous one is treated as a failure retry
/// and advances to the next line; a fresh play long after starts over
/// from the primary line.
private final class LineRotator: @unchecked Sendable {
    private let lock = NSLock()
    private var state: [Int: (index: Int, at: Date)] = [:]

    func nextIndex(for channel: Int, count: Int) -> Int {
        guard count > 1 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        if let last = state[channel], now.timeIntervalSince(last.at) < 120 {
            let next = (last.index + 1) % count
            state[channel] = (next, now)
            return next
        }
        state[channel] = (0, now)
        return 0
    }
}
