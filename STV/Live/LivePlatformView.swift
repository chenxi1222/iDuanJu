import SwiftUI

/// One platform tab （斗鱼/虎牙）: live-fetched categories and
/// rooms, paged, searchable. Play URLs are resolved on tap because the
/// signed addresses expire within minutes.
struct LivePlatformView: View {
    let platform: LivePlatformKind
    /// Search keyword submitted from the shared top search pill.
    let searchQuery: String
    let searchNonce: Int

    @State private var categories: [LiveCategoryItem] = []
    /// 二级分类名（如娱乐）；三级分类行只展示它下面的项（如户外）。
    @State private var selectedParent: String?
    @State private var selectedCategory: LiveCategoryItem?
    @State private var rooms: [LiveRoomItem] = []
    @State private var page = 1
    @State private var hasMore = false
    @State private var loading = false
    @State private var loadingMore = false
    @State private var error: String?
    @State private var activeSearch = ""
    @State private var playing: LiveRoomItem?
    @State private var loadedOnce = false

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                categoryChips
                if selectedParent != nil { subCategoryChips }
                if loading && rooms.isEmpty {
                    DSLoading(label: "正在拉取\(platform.title)直播间…").padding(.top, 50)
                } else if let error, rooms.isEmpty {
                    DSEmptyState("直播间拉取失败", systemImage: "antenna.radiowaves.left.and.right",
                                 message: error, actionTitle: "重试") { Task { await reload() } }
                        .padding(.top, 50)
                } else if rooms.isEmpty {
                    DSEmptyState(activeSearch.isEmpty ? "暂无直播间" : "没有搜到直播间",
                                 systemImage: "tv.slash",
                                 message: activeSearch.isEmpty ? "换个分类看看，或下拉刷新。" : "换个关键词试试。")
                        .padding(.top, 50)
                } else {
                    if let error {
                        Text(error).dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(STVTheme.accentWarm).padding(.horizontal, 16)
                    }
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                        ForEach(rooms) { room in
                            Button { playing = room } label: { roomCard(room) }
                                .buttonStyle(PressScale(scale: 0.98))
                                .accessibilityIdentifier("live.\(platform.rawValue).room.\(room.roomId)")
                                .onAppear {
                                    if room.id == rooms.last?.id { Task { await loadMore() } }
                                }
                        }
                    }
                    .padding(.horizontal, 16)
                    if loadingMore {
                        DSLoading(label: "加载更多…").padding(.vertical, 8)
                    }
                }
            }
            .padding(.top, 4).padding(.bottom, 24)
            .compatScrollContent()
        }
        .scrollIndicators(.hidden)
        .refreshable { await reload() }
        .task {
            if !loadedOnce {
                loadedOnce = true
                await loadCategories()
                await reload()
            }
        }
        .compatOnChange(of: searchNonce) { _ in
            Task { await runSearch() }
        }
        .navigationDestination(item: $playing) { room in
            LivePlatformPlayerView(platform: platform, rooms: rooms, start: room)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("live.platform.\(platform.rawValue)")
    }

    /// 二级分类行：一级是平台 tab 本身（如斗鱼），这里选二级（如娱乐），
    /// 下面一行再选三级（如户外）。四平台统一这套三级展示。
    private var parentNames: [String] {
        var seen = Set<String>()
        return categories.compactMap { cat in
            seen.insert(cat.parentName).inserted ? cat.parentName : nil
        }
    }

    private var childCategories: [LiveCategoryItem] {
        guard let selectedParent else { return [] }
        return categories.filter { $0.parentName == selectedParent }
    }

    /// 斗鱼/哔哩哔哩接口能直接拉二级全部房间；虎牙/快手没有二级聚合，
    /// 选二级时自动落到它的第一个三级，不展示「全部」。
    private var parentAllCategory: LiveCategoryItem? {
        guard platform == .douyu || platform == .bilibili,
              let first = childCategories.first, !first.parentId.isEmpty
        else { return nil }
        return LiveCategoryItem(id: first.parentId, name: "全部",
                                parentName: first.parentName,
                                parentId: first.parentId)
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                GlassChip(title: "推荐", selected: selectedParent == nil && activeSearch.isEmpty) {
                    selectedParent = nil
                    selectedCategory = nil
                    activeSearch = ""
                    Task { await reload() }
                }
                ForEach(parentNames, id: \.self) { parent in
                    GlassChip(title: parent, selected: selectedParent == parent && activeSearch.isEmpty) {
                        selectParent(parent)
                    }
                }
            }.padding(.horizontal, 16)
        }
        .frame(height: 34)
        .compatScrollBounceBasedOnSize(axes: .horizontal)
    }

    private var subCategoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                if let all = parentAllCategory {
                    GlassChip(title: all.name,
                              selected: selectedCategory?.uid == all.uid && activeSearch.isEmpty) {
                        selectedCategory = all
                        activeSearch = ""
                        Task { await reload() }
                    }
                }
                ForEach(childCategories, id: \.uid) { cat in
                    GlassChip(title: cat.name,
                              selected: selectedCategory?.uid == cat.uid && activeSearch.isEmpty) {
                        selectedCategory = cat
                        activeSearch = ""
                        Task { await reload() }
                    }
                }
            }.padding(.horizontal, 16)
        }
        .frame(height: 34)
        .compatScrollBounceBasedOnSize(axes: .horizontal)
    }

    private func selectParent(_ parent: String) {
        selectedParent = parent
        activeSearch = ""
        // 先落「全部」（斗鱼/哔哩哔哩）或第一个三级（虎牙/快手），
        // 房间列表随二级切换，不停留在上一个二级的结果上。
        selectedCategory = parentAllCategory ?? childCategories.first
        Task { await reload() }
    }

    private func roomCard(_ room: LiveRoomItem) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomLeading) {
                // Fixed 16:9 box; cover fills and crops inside it so
                // portrait/odd-ratio covers never change card height.
                Color.clear
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .background(STVTheme.elevated.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        if room.cover.isEmpty {
                            Image(systemName: "play.tv").font(.system(size: 26))
                                .foregroundStyle(STVTheme.tertiary)
                        } else {
                            CoverView(url: room.cover, corner: 0, maxPixelSize: CoverPixels.wide)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                if room.online > 0 {
                    Text(Self.heatText(room.online))
                        .dsFont(11, .semibold, relativeTo: .caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(6)
                }
            }
            // Always reserve two lines so one-line and two-line titles
            // keep the anchor row (and the whole card) the same height.
            Text(room.title.isEmpty ? room.anchor : room.title)
                .dsFont(14, .medium, relativeTo: .body)
                .foregroundStyle(STVTheme.text)
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            HStack(spacing: 5) {
                if room.avatar.isEmpty {
                    Circle().fill(STVTheme.elevated.opacity(0.6))
                        .frame(width: 18, height: 18)
                } else {
                    CoverView(url: room.avatar, corner: 9, maxPixelSize: CoverPixels.thumb)
                        .frame(width: 18, height: 18).clipShape(Circle())
                }
                Text(room.anchor).lineLimit(1)
                if !room.category.isEmpty {
                    Text("·").foregroundStyle(STVTheme.tertiary)
                    Text(room.category).lineLimit(1)
                }
            }
            .dsFont(12, relativeTo: .caption)
            .foregroundStyle(STVTheme.secondary)
            .frame(height: 18)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
    }

    static func heatText(_ v: Int64) -> String {
        if v >= 100_000_000 { return String(format: "%.1f亿", Double(v) / 100_000_000) }
        if v >= 10_000 { return String(format: "%.1f万", Double(v) / 10_000) }
        return "\(v)"
    }

    // MARK: - Data (always live from the platform API)

    private func fetchRooms(page: Int) async throws -> (rooms: [LiveRoomItem], hasMore: Bool) {
        // 直播插件优先（接口改版只更新插件），报错回退内置原生。
        if LivePluginBridge.activePluginID(for: platform) != nil {
            do {
                if !activeSearch.isEmpty {
                    return try await LivePluginBridge.search(platform: platform, keyword: activeSearch, page: page)
                }
                return try await LivePluginBridge.rooms(platform: platform, category: selectedCategory, page: page)
            } catch is CancellationError { throw CancellationError() }
            catch { /* 插件失败落到原生 */ }
        }
        if !activeSearch.isEmpty {
            switch platform {
            case .huya: return try await HuyaLive.search(activeSearch, page: page)
            case .kuaishou: return try await KuaishouLive.search(activeSearch, page: page)
            case .bilibili: return try await BilibiliLive.search(activeSearch, page: page)
            case .douyu: return try await DouyuLive.search(activeSearch, page: page)
            }
        }
        switch platform {
        case .huya: return try await HuyaLive.rooms(category: selectedCategory, page: page)
        case .kuaishou: return try await KuaishouLive.rooms(category: selectedCategory, page: page)
        case .bilibili: return try await BilibiliLive.rooms(category: selectedCategory, page: page)
        case .douyu: return try await DouyuLive.rooms(category: selectedCategory, page: page)
        }
    }

    private func loadCategories() async {
        if LivePluginBridge.activePluginID(for: platform) != nil,
           let cats = try? await LivePluginBridge.categories(platform: platform), !cats.isEmpty {
            categories = cats
            return
        }
        do {
            switch platform {
            case .huya: categories = try await HuyaLive.categories()
            case .kuaishou: categories = try await KuaishouLive.categories()
            case .bilibili: categories = try await BilibiliLive.categories()
            case .douyu: categories = try await DouyuLive.categories()
            }
        } catch {
            // Categories are an enhancement; 推荐 still works without them.
            categories = []
        }
    }

    private func reload() async {
        if loading { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await fetchRooms(page: 1)
            rooms = result.rooms
            hasMore = result.hasMore
            page = 1
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func loadMore() async {
        guard hasMore, !loading, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let result = try await fetchRooms(page: page + 1)
            let known = Set(rooms.map(\.id))
            rooms += result.rooms.filter { !known.contains($0.id) }
            hasMore = result.hasMore && !result.rooms.isEmpty
            page += 1
        } catch {
            hasMore = false
        }
    }

    private func runSearch() async {
        let kw = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        activeSearch = kw
        if kw.isEmpty { selectedParent = nil; selectedCategory = nil }
        await reload()
    }
}

/// Plays a platform room in the app player. The current room list becomes the
/// live channel list; each channel resolves its signed play URL on demand.
private struct LivePlatformPlayerView: View {
    let platform: LivePlatformKind
    let rooms: [LiveRoomItem]
    let start: LiveRoomItem

    var body: some View {
        let series = HGSeries(source: .liveTV, seriesId: "platform-\(platform.rawValue)",
                              title: "\(platform.title)直播", cover: start.cover,
                              orientation: "landscape")
        let episodes = rooms.enumerated().map { i, room in
            HGEpisode(ep: i + 1, vid: room.roomId, duration: 0,
                      title: room.title.isEmpty ? room.anchor : room.title,
                      page: room.category, media: Self.logoJSON(room.cover))
        }
        var detail = HGSeriesDetail(source: .liveTV, seriesId: series.seriesId,
                                    title: "\(platform.title)直播", cover: start.cover,
                                    author: nil, actors: [], onlineTime: 0,
                                    totalEps: episodes.count, episodes: episodes,
                                    episodeLabel: "共\(episodes.count)个直播间")
        detail.isLive = true
        let list = rooms
        let kind = platform
        let startIndex = rooms.firstIndex(where: { $0.id == start.id }) ?? 0
        return PlayerScreen(series: series, startIndex: startIndex, detail: detail, resolve: { i in
            guard list.indices.contains(i) else { throw LivePlatformError("直播间不存在") }
            let stream: LivePlayStream
            if LivePluginBridge.activePluginID(for: kind) != nil,
               let pluginStream = try? await LivePluginBridge.playStream(platform: kind, roomId: list[i].roomId) {
                stream = pluginStream
            } else {
                switch kind {
                case .huya: stream = try await HuyaLive.playStream(roomId: list[i].roomId)
                case .kuaishou: stream = try await KuaishouLive.playStream(roomId: list[i].roomId)
                case .bilibili: stream = try await BilibiliLive.playStream(roomId: list[i].roomId)
                case .douyu: stream = try await DouyuLive.playStream(roomId: list[i].roomId)
                }
            }
            // 走本地 HLS/FLV 代理：防盗链头（UA/Referer）由代理带给
            // 播放列表与每个分片，AVURLAssetHTTPHeaderFieldsKey 只保证
            // 首个请求；direct 直连上游，避免 Surge 等系统代理把国内
            // CDN 流量绕到境外出口被 403。代理起不来才回退直连+头。
            if stream.url.pathExtension.lowercased() == "m3u8",
               let proxied = LocalHLSProxy.shared.playlistURL(
                   stream.url.absoluteString, headers: stream.headers,
                   strip: false, budget: 0, direct: true),
               let pu = URL(string: proxied) {
                return .direct(pu)
            }
            // 斗鱼 FLV 不走分片代理（直播流不支持 Range），直连+头。
            return .remote(stream.url, stream.headers)
        })
    }

    private static func logoJSON(_ logo: String) -> String? {
        guard !logo.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["logo": logo]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}
