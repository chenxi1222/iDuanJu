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
    /// 电台收藏（仿电视直播星标）：按 roomId 存本机，跨启动保留。
    @State private var radioFavorites: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "stv.live.radio.favoriteStations") ?? [])
    @State private var showRadioFavoritesOnly = false
    /// 电台正在播放单例：右上角图标据此判断能否点回播放页。
    @ObservedObject private var radioPlayer = RadioPlayerModel.shared
    @State private var showRadioNowPlaying = false

    private var isRadio: Bool { platform == .radio }
    /// 电台列表实际展示行（收藏筛选为本地过滤，不额外请求插件）。
    private var visibleRooms: [LiveRoomItem] {
        showRadioFavoritesOnly ? rooms.filter { radioFavorites.contains($0.roomId) } : rooms
    }

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 电台专属（仿 Apple Music Radio）：大标题 + 精选大卡横滑；
                // 列表仿电视直播行式频道列表。其他平台保持通用卡片不变。
                if isRadio { radioHeader }
                categoryChips
                if selectedParent != nil { subCategoryChips }
                if isRadio, showRadioFavoritesOnly, !rooms.isEmpty, visibleRooms.isEmpty {
                    DSEmptyState("暂无收藏电台", systemImage: "star",
                                 message: "点电台行右侧的星标收藏，收藏的台会出现在这里。")
                        .padding(.top, 50)
                } else if loading && rooms.isEmpty {
                    DSLoading(label: isRadio ? "正在拉取电台…" : "正在拉取\(platform.title)直播间…")
                        .padding(.top, 50)
                } else if let error, rooms.isEmpty {
                    DSEmptyState(isRadio ? "电台拉取失败" : "直播间拉取失败",
                                 systemImage: "antenna.radiowaves.left.and.right",
                                 message: error, actionTitle: "重试") { Task { await reload() } }
                        .padding(.top, 50)
                } else if rooms.isEmpty {
                    DSEmptyState(activeSearch.isEmpty
                                     ? (isRadio ? "暂无电台" : "暂无直播间")
                                     : (isRadio ? "没有搜到电台" : "没有搜到直播间"),
                                 systemImage: isRadio ? "radio" : "tv.slash",
                                 message: activeSearch.isEmpty ? "换个分类看看，或下拉刷新。" : "换个关键词试试。")
                        .padding(.top, 50)
                } else {
                    if let error {
                        Text(error).dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(STVTheme.accentWarm).padding(.horizontal, 16)
                    }
                    if isRadio {
                        if showRadioFeatured { radioFeatured }
                        radioList
                    } else {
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
                    }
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
        .navigationDestination(isPresented: $showRadioNowPlaying) {
            RadioPlayerView(resumingNowPlaying: true)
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
                GlassChip(title: isRadio ? "全部" : "推荐",
                          selected: selectedParent == nil && activeSearch.isEmpty && !showRadioFavoritesOnly) {
                    selectedParent = nil
                    selectedCategory = nil
                    activeSearch = ""
                    showRadioFavoritesOnly = false
                    Task { await reload() }
                }
                if isRadio {
                    GlassChip(title: "收藏", selected: showRadioFavoritesOnly, systemImage: "star.fill") {
                        showRadioFavoritesOnly.toggle()
                    }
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
                        showRadioFavoritesOnly = false
                        Task { await reload() }
                    }
                }
                ForEach(childCategories, id: \.uid) { cat in
                    GlassChip(title: cat.name,
                              selected: selectedCategory?.uid == cat.uid && activeSearch.isEmpty) {
                        selectedCategory = cat
                        activeSearch = ""
                        showRadioFavoritesOnly = false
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
        showRadioFavoritesOnly = false
        // 先落「全部」（斗鱼/哔哩哔哩）或第一个三级（虎牙/快手），
        // 房间列表随二级切换，不停留在上一个二级的结果上。
        selectedCategory = parentAllCategory ?? childCategories.first
        Task { await reload() }
    }

    // MARK: - 电台专属样式（platform == .radio；整体仿 Apple Music Radio，列表仿电视直播）

    private var showRadioFeatured: Bool {
        activeSearch.isEmpty && selectedParent == nil && !showRadioFavoritesOnly && rooms.count >= 2
    }

    private func stationName(_ room: LiveRoomItem) -> String {
        room.title.isEmpty ? room.anchor : room.title
    }

    /// 分类 · 主播/频率（与台名重复的段不重复展示）。
    private func stationSubtitle(_ room: LiveRoomItem) -> String {
        [room.category, room.anchor]
            .filter { !$0.isEmpty && $0 != stationName(room) }
            .joined(separator: " · ")
    }

    private var radioHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("电台")
                        .dsFont(34, .bold, relativeTo: .largeTitle)
                        .foregroundStyle(STVTheme.text)
                        .accessibilityAddTraits(.isHeader)
                    Text("精选电台 · 随时收听")
                        .dsFont(14, relativeTo: .subheadline)
                        .foregroundStyle(STVTheme.secondary)
                }
                Spacer(minLength: 0)
                // 右上角电台图标：有正在播放的电台时点一下返回播放页；
                // 没有在播时只是装饰，不可点。
                Button {
                    if radioPlayer.hasNowPlaying { showRadioNowPlaying = true }
                } label: {
                    Image(systemName: "radio.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(STVTheme.onAccent)
                        .frame(width: 46, height: 46)
                        .background(STVTheme.accent, in: Circle())
                        .opacity(radioPlayer.hasNowPlaying ? 1 : 0.45)
                }
                .buttonStyle(PressScale(scale: 0.94))
                .disabled(!radioPlayer.hasNowPlaying)
                .accessibilityIdentifier("live.radio.nowPlaying")
                .accessibilityLabel(radioPlayer.hasNowPlaying ? "返回正在播放的电台" : "电台")
            }
            Rectangle().fill(STVTheme.hairline).frame(height: 0.5)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    /// 精选台：前几项大封面卡片横滑（点卡直接播放，走现有插件 play）。
    private var radioFeatured: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("精选电台")
                .dsFont(20, .bold, relativeTo: .title3)
                .foregroundStyle(STVTheme.text)
                .padding(.horizontal, 16)
                .accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(Array(rooms.prefix(6))) { room in
                        Button { playing = room } label: { radioFeaturedCard(room) }
                            .buttonStyle(PressScale(scale: 0.98))
                            .accessibilityIdentifier("live.radio.featured.\(room.roomId)")
                            .accessibilityLabel("播放\(stationName(room))")
                    }
                }
                .padding(.horizontal, 16)
            }
            .compatScrollBounceBasedOnSize(axes: .horizontal)
        }
    }

    private func radioFeaturedCard(_ room: LiveRoomItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .frame(width: 252, height: 252)
                .background(STVTheme.elevated.opacity(0.6),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    if room.cover.isEmpty {
                        Image(systemName: "radio")
                            .font(.system(size: 52))
                            .foregroundStyle(STVTheme.tertiary)
                    } else {
                        CoverView(url: room.cover, corner: 0, maxPixelSize: CoverPixels.wide)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            LinearGradient(colors: [.clear, .black.opacity(0.72)],
                           startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .allowsHitTesting(false)
            HStack(alignment: .bottom, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("电台")
                        .dsFont(11, .bold, relativeTo: .caption)
                        .foregroundStyle(.white.opacity(0.75))
                    Text(stationName(room))
                        .dsFont(19, .bold, relativeTo: .title3)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if !stationSubtitle(room).isEmpty {
                        Text(stationSubtitle(room))
                            .dsFont(13, relativeTo: .footnote)
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
            }
            .padding(14)
        }
        .frame(width: 252, height: 252)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var radioListTitle: String {
        if showRadioFavoritesOnly { return "收藏电台" }
        if !activeSearch.isEmpty { return "搜索结果" }
        if let selectedCategory, selectedCategory.name != "全部" { return selectedCategory.name }
        if let selectedParent { return selectedParent }
        return "全部电台"
    }

    /// 台列表：行式频道列表（同电视直播 channelRow 的台标/星标/播放图标排布）。
    private var radioList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(radioListTitle)
                    .dsFont(20, .bold, relativeTo: .title3)
                    .foregroundStyle(STVTheme.text)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Text("\(visibleRooms.count) 个电台")
                    .dsFont(13, relativeTo: .footnote)
                    .foregroundStyle(STVTheme.secondary)
            }
            .padding(.horizontal, 16)
            LazyVStack(spacing: 2) {
                ForEach(visibleRooms) { room in
                    VStack(spacing: 0) {
                        Button { playing = room } label: { radioRow(room) }
                            .buttonStyle(PressScale(scale: 0.98))
                            .accessibilityIdentifier("live.radio.room.\(room.roomId)")
                            .onAppear {
                                // 收藏筛选是本地过滤，不为凑收藏翻页请求插件。
                                if !showRadioFavoritesOnly, room.id == rooms.last?.id {
                                    Task { await loadMore() }
                                }
                            }
                        if room.id != visibleRooms.last?.id {
                            Rectangle().fill(STVTheme.hairline).frame(height: 0.5)
                                .padding(.leading, 68)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func radioRow(_ room: LiveRoomItem) -> some View {
        HStack(spacing: 12) {
            Group {
                if room.cover.isEmpty {
                    Image(systemName: "radio").font(.system(size: 18))
                        .foregroundStyle(STVTheme.tertiary)
                } else {
                    CoverView(url: room.cover, corner: 8, maxPixelSize: CoverPixels.thumb)
                }
            }
            .frame(width: 46, height: 46)
            .background(STVTheme.elevated.opacity(0.6),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(stationName(room)).dsFont(15, .medium, relativeTo: .body)
                    .foregroundStyle(STVTheme.text).lineLimit(1)
                if !stationSubtitle(room).isEmpty {
                    Text(stationSubtitle(room))
                        .dsFont(12, relativeTo: .caption)
                        .foregroundStyle(STVTheme.secondary).lineLimit(1)
                }
                if room.online > 0 {
                    HStack(spacing: 4) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 10, weight: .semibold))
                        Text("\(Self.heatText(room.online)) 收听")
                            .dsFont(12, relativeTo: .caption).lineLimit(1)
                    }
                    .foregroundStyle(STVTheme.accent)
                }
            }
            Spacer(minLength: 0)
            // Gesture, not a nested Button: the whole row is already a Button
            // （与电视直播星标同一做法）。
            Image(systemName: radioFavorites.contains(room.roomId) ? "star.fill" : "star")
                .font(.system(size: 17))
                .foregroundStyle(radioFavorites.contains(room.roomId) ? Color.yellow : STVTheme.tertiary)
                .frame(width: 36, height: 36).contentShape(Rectangle())
                .onTapGesture { toggleRadioFavorite(room) }
                .accessibilityLabel(radioFavorites.contains(room.roomId) ? "取消收藏" : "收藏电台")
            Image(systemName: "play.circle.fill").font(.system(size: 20))
                .foregroundStyle(STVTheme.accent)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    private func toggleRadioFavorite(_ room: LiveRoomItem) {
        if radioFavorites.contains(room.roomId) {
            radioFavorites.remove(room.roomId)
        } else {
            radioFavorites.insert(room.roomId)
        }
        UserDefaults.standard.set(Array(radioFavorites),
                                  forKey: "stv.live.radio.favoriteStations")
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
        // 3902 起直播只走订阅插件：没装/停用/报错都不回退原生，
        // 删掉插件直播栏就和漫画一样没有该平台。
        guard LivePluginBridge.activePluginID(for: platform) != nil else {
            throw LivePlatformError(platform == .radio ? "未安装电台插件，请到插件页从订阅安装" : "未安装\(platform.title)直播插件，请到插件页从订阅安装")
        }
        if !activeSearch.isEmpty {
            return try await LivePluginBridge.search(platform: platform, keyword: activeSearch, page: page)
        }
        return try await LivePluginBridge.rooms(platform: platform, category: selectedCategory, page: page)
    }

    private func loadCategories() async {
        guard LivePluginBridge.activePluginID(for: platform) != nil,
              let cats = try? await LivePluginBridge.categories(platform: platform) else {
            categories = []
            return
        }
        categories = cats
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
        showRadioFavoritesOnly = false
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
        // 电台走专用纯音频播放页（借音乐模块 AVPlayer 能力，见
        // RadioPlayerView）；其余直播走视频播放器。
        if platform == .radio {
            let startIndex = rooms.firstIndex(where: { $0.id == start.id }) ?? 0
            return AnyView(RadioPlayerView(stations: rooms, startIndex: startIndex))
        }
        let isRadio = false
        let startCover = start.cover.isEmpty ? start.avatar : start.cover
        let series = HGSeries(source: .liveTV, seriesId: "platform-\(platform.rawValue)",
                              title: isRadio ? "电台" : "\(platform.title)直播",
                              cover: startCover,
                              orientation: isRadio ? "portrait" : "landscape")
        let episodes = rooms.enumerated().map { i, room in
            HGEpisode(ep: i + 1, vid: room.roomId, duration: 0,
                      title: room.title.isEmpty ? room.anchor : room.title,
                      page: room.category,
                      media: Self.logoJSON(room.cover.isEmpty ? room.avatar : room.cover))
        }
        var detail = HGSeriesDetail(source: .liveTV, seriesId: series.seriesId,
                                    title: series.title, cover: startCover,
                                    author: nil, actors: [], onlineTime: 0,
                                    totalEps: episodes.count, episodes: episodes,
                                    episodeLabel: isRadio ? "共\(episodes.count)个电台"
                                                           : "共\(episodes.count)个直播间")
        detail.isLive = true
        let list = rooms
        let kind = platform
        let startIndex = rooms.firstIndex(where: { $0.id == start.id }) ?? 0
        return AnyView(PlayerScreen(series: series, startIndex: startIndex, detail: detail, resolve: { i in
            guard list.indices.contains(i) else { throw LivePlatformError(kind == .radio ? "电台不存在" : "直播间不存在") }
            // 取流只走插件 streams（画质/线路面板由此发布），不回退原生。
            let stream = try await LivePluginBridge.playStream(platform: kind, roomId: list[i].roomId)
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
        }))
    }

    private static func logoJSON(_ logo: String) -> String? {
        guard !logo.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: ["logo": logo]),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }
}
