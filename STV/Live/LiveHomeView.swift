import SwiftUI

/// One playable channel parsed from an extended-M3U playlist.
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
    static let defaultURL = "https://iptv.445569.xyz/live.m3u"
    static let urlDefaultsKey = "stv.live.playlistURL"
    static let proxyTokenKey = "stv.live.proxyToken"
    /// Domestic VPS relay for TV live (http sources + anti-leech headers).
    /// Token is user-filled in settings, never hardcoded (public repo).
    static let proxyBase = "http://119.91.32.82:9322"
    static func proxied(_ raw: String, headers: [String: String] = [:]) -> URL? {
        let token = UserDefaults.standard.string(forKey: proxyTokenKey) ?? ""
        // https 且无防盗链头的频道直连：国内免费机出网带宽实测约
        // 2.7 Mbps，低于央视等频道约 3.3 Mbps 码率，全走代理必卡；
        // 代理只留给 http 源（ATS 拦截）和带头的源。
        if raw.lowercased().hasPrefix("https://"), headers.isEmpty {
            return URL(string: raw)
        }
        guard !token.isEmpty else { return URL(string: raw) }
        let b64 = Data(raw.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "\(proxyBase)/p?t=\(token)&u=\(b64)")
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

    static func parse(_ text: String) -> [LiveChannel] {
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
                    logo: attribute("tvg-logo", in: line) ?? "",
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
                guard let p = pending, !p.name.isEmpty, !isPlatformLiveGroup(p.group),
                      isPlayable(line) else { continue }
                out.append(LiveChannel(index: out.count, name: p.name, group: p.group,
                                       logo: p.logo, tvgName: p.tvgName, url: line, headers: p.headers))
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
        guard text.contains("#EXTINF") else { throw LivePlaylistError.notPlaylist }
        return parse(text)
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
    @AppStorage(LivePlaylist.urlDefaultsKey) private var playlistURL = LivePlaylist.defaultURL
    @State private var channels: [LiveChannel] = []
    @State private var selectedGroup: String?
    @State private var query = ""
    @State private var loading = false
    @State private var error: String?
    @State private var playing: LiveChannel?
    @State private var showURLSettings = false
    @State private var draftURL = ""
    @AppStorage(LivePlaylist.proxyTokenKey) private var proxyToken = ""
    @State private var draftProxyToken = ""
    @AppStorage(LiveEPG.urlDefaultsKey) private var epgURL = LiveEPG.defaultURL
    @State private var draftEPGURL = ""
    @State private var epg: [String: [LiveProgramme]] = [:]
    /// Flat top-level sections: 电视直播 (M3U) alongside the four platforms.
    @State private var section: LiveSection = .tv
    @State private var searchNonce = 0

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
            (selectedGroup == nil || ch.group == selectedGroup)
                && (query.isEmpty || ch.name.localizedCaseInsensitiveContains(query))
        }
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
                                 message: "清单里没有 https 的频道，或地址不对。可以换一个清单地址试试。",
                                 actionTitle: "修改清单地址") { openURLSettings() }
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
                    Button { openURLSettings() } label: { Label("修改清单地址", systemImage: "link") }
                    if playlistURL != LivePlaylist.defaultURL {
                        Button {
                            playlistURL = LivePlaylist.defaultURL
                            Task { await load() }
                        } label: { Label("恢复默认清单", systemImage: "arrow.uturn.backward") }
                    }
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
                        GlassChip(title: "全部", selected: selectedGroup == nil) { selectedGroup = nil }
                        ForEach(groups, id: \.self) { g in
                            GlassChip(title: g, selected: selectedGroup == g) { selectedGroup = g }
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
                Text(ch.group).dsFont(12, relativeTo: .caption)
                    .foregroundStyle(STVTheme.secondary).lineLimit(1)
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
                    TextField("https://…/playlist.m3u", text: $draftURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("live.playlistURL.input")
                } header: {
                    Text("M3U 清单地址")
                } footer: {
                    Text("http/https 频道均保留（平台直播分组已过滤），播放可经代理中转。默认清单：\(LivePlaylist.defaultURL)")
                }
                Section {
                    TextField("代理 token（留空直连）", text: $draftProxyToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("电视直播代理") } footer: {
                    Text("填入后电视直播经国内 VPS 中转，http 源（如央视）也能播。")
                }
                Section {
                    TextField("https://epg.aptv.app/pp.xml.gz", text: $draftEPGURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: { Text("节目单（EPG）") } footer: {
                    Text("XMLTV 节目单，频道列表显示当前与下一节目。默认 APTV 节目单。")
                }
                if draftURL != LivePlaylist.defaultURL {
                    Section {
                        Button("恢复默认清单") { draftURL = LivePlaylist.defaultURL }
                    }
                }
            }
            .navigationTitle("直播清单")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showURLSettings = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存并拉取") {
                        playlistURL = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        proxyToken = draftProxyToken.trimmingCharacters(in: .whitespacesAndNewlines)
                        epgURL = draftEPGURL.trimmingCharacters(in: .whitespacesAndNewlines)
                        showURLSettings = false
                        selectedGroup = nil
                        Task { await load() }
                    }
                    .disabled(draftURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func openURLSettings() {
        draftURL = playlistURL
        draftProxyToken = proxyToken
        draftEPGURL = epgURL
        showURLSettings = true
    }

    private func load() async {
        Task { epg = await LiveEPG.fetch(epgURL) }
        if loading { return }
        loading = true
        defer { loading = false }
        do {
            let fetched = try await LivePlaylist.fetch(playlistURL)
            channels = fetched
            error = nil
            if let g = selectedGroup, !fetched.contains(where: { $0.group == g }) { selectedGroup = nil }
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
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
            guard byIndex.indices.contains(i), let url = LivePlaylist.proxied(byIndex[i].url, headers: byIndex[i].headers) else {
                throw LivePlaylistError.badURL
            }
            return .remote(url, byIndex[i].headers)
        })
    }

    private static func logoJSON(_ logo: String) -> String? {
        guard !logo.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["logo": logo]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}
