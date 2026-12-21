import Combine
import SwiftUI

enum HomeFmt {
    /// 次要信息：类型（最多两个标签）· 集数 / 热度；长视频是时长 · 观看。
    static func meta(_ s: HGSeries) -> String {
        if s.source.isLongVideo { return Fmt.meta(s) }
        let genres = s.tags.prefix(2).joined(separator: " · ")
        let parts = [genres.isEmpty ? nil : genres, s.episodeCount > 0 ? "\(s.episodeCount)集" : nil].compactMap { $0 }
        return parts.isEmpty ? Fmt.meta(s) : parts.joined(separator: " · ")
    }
    /// 右下角小角标：「更新至 N 集」/「全 N 集」/ 长视频时长。
    static func progress(_ s: HGSeries) -> String? {
        if let sub = s.subtitle, sub.contains("更新至") || sub.hasPrefix("全") { return sub }
        if s.source.isLongVideo { return s.duration > 0 ? Fmt.clock(s.duration) : nil }
        return s.episodeCount > 0 ? "全\(s.episodeCount)集" : nil
    }
}

/// 分类条：未选中 17pt 次要色，选中 20pt 粗体 + 品牌色短条（随选中项滑动）；点击或翻页时选中项自动滚到居中。
struct HomeChannelBar<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    let label: (T) -> String
    var ink: Color = .white
    var horizontalPadding: CGFloat = 20
    @Namespace private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .lastTextBaseline, spacing: 22) {
                    ForEach(items, id: \.self) { it in
                        let on = it == selection
                        // Do NOT wrap `selection = it` in `withAnimation`: `TabView(.page)` (`UIPageViewController`)
                        // otherwise sweeps & synchronously instantiates every intermediate page on the main thread.
                        Button { if !on { DS.tick(); selection = it } } label: {
                            UnderlineTabLabel(title: label(it), on: on, ink: ink, inkOff: STVTheme.secondary, ns: ns)
                                .frame(minHeight: 40, alignment: .bottom)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).id(it).accessibilityIdentifier("home.channel.\(label(it))")
                            .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .animation(DS.motion(DS.select, reduce: reduceMotion), value: selection)
                .animation(DS.motion(DS.select, reduce: reduceMotion), value: items)
            }
            .accessibilityIdentifier("home.channels")
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.93),
                                         .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
            .compatOnChange(of: selection) { it in withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { proxy.scrollTo(it, anchor: .center) } }
            .compatOnChange(of: items) { _ in proxy.scrollTo(selection, anchor: .center) }
            .onAppear { proxy.scrollTo(selection, anchor: .center) }
        }
        .frame(height: 40)
    }
}

/// Mixed Top-Bar supporting both standalone tabs and Folder tabs + long-press context menus.
struct HomeTopChannelBar<SourceMenu: View, FolderMenu: View>: View {
    let entries: [HomeTopEntry]
    let activeSource: HomeSource
    var horizontalPadding: CGFloat = 20
    let isUnlocked: (HomeFolder) -> Bool
    let onSelectSource: (HomeSource) -> Void
    let onSelectFolder: (HomeFolder, [HomeSource]) -> Void
    @ViewBuilder let sourceMenu: (HomeSource) -> SourceMenu
    @ViewBuilder let folderMenu: (HomeFolder, [HomeSource]) -> FolderMenu
    @Namespace private var ns
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeToken: String {
        for entry in entries {
            switch entry {
            case .source(let s) where s == activeSource:
                return entry.token
            case .folder(let f, let members) where isUnlocked(f) && members.contains(activeSource):
                return entry.token
            default:
                continue
            }
        }
        return entries.first?.token ?? ""
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .lastTextBaseline, spacing: 20) {
                    ForEach(entries) { entry in
                        let on = entry.token == activeToken
                        switch entry {
                        case .source(let s):
                            sourceTabButton(s, token: entry.token, on: on)

                        case .folder(let f, let members):
                            folderTabButton(f, members: members, token: entry.token, on: on)
                        }
                    }
                }
                .padding(.horizontal, horizontalPadding)
                .animation(DS.motion(DS.select, reduce: reduceMotion), value: activeToken)
            }
            .accessibilityIdentifier("home.channels")
            .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.93),
                                         .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
            .compatOnChange(of: activeToken) { tok in
                guard !tok.isEmpty else { return }
                withAnimation(DS.motion(DS.select, reduce: reduceMotion)) { proxy.scrollTo(tok, anchor: .center) }
            }
            .onAppear {
                if !activeToken.isEmpty { proxy.scrollTo(activeToken, anchor: .center) }
            }
        }
        .frame(height: 40)
    }

    @ViewBuilder
    private func sourceTabButton(_ s: HomeSource, token: String, on: Bool) -> some View {
        let base = Button { onSelectSource(s) } label: {
            UnderlineTabLabel(title: s.label, on: on, ink: STVTheme.text, inkOff: STVTheme.secondary, ns: ns)
                .frame(minHeight: 40, alignment: .bottom)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(token)
        .accessibilityIdentifier("home.channel.\(s.label)")
        .accessibilityAddTraits(on ? .isSelected : [])
        // On iOS 16, `.contextMenu` on Buttons inside a horizontal ScrollView competes with tap recognition
        // and re-evaluates all menus on every scroll/tab change, causing taps to drop and frame drops.
        if #available(iOS 17.0, *) {
            base.contextMenu { sourceMenu(s) }
        } else {
            base
        }
    }

    @ViewBuilder
    private func folderTabButton(_ f: HomeFolder, members: [HomeSource], token: String, on: Bool) -> some View {
        let lockedNow = f.locked && !isUnlocked(f)
        let base = Button { onSelectFolder(f, members) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: HomeTopEntry.sfSymbol(for: f.icon, locked: lockedNow))
                    .font(.system(size: on ? 14 : 12.5, weight: .semibold))
                    .foregroundStyle(on ? STVTheme.accent : STVTheme.secondary)
                UnderlineTabLabel(title: f.name, on: on, ink: STVTheme.text, inkOff: STVTheme.secondary, ns: ns)
                Text(lockedNow ? "锁" : "\(members.count)")
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(on ? STVTheme.onAccent : STVTheme.secondary)
                    .padding(.horizontal, 5.5).padding(.vertical, 2)
                    .background(on ? STVTheme.accent : STVTheme.glass, in: Capsule())
                    .offset(y: -2)
            }
            .frame(minHeight: 40, alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(token)
        .accessibilityIdentifier("home.folder.\(f.name)")
        .accessibilityAddTraits(on ? .isSelected : [])
        if #available(iOS 17.0, *) {
            base.contextMenu { folderMenu(f, members) }
        } else {
            base
        }
    }
}

struct HomeFolderEditorSheet: View {
    let initialFolder: HomeFolder?
    var seedSourceKey: String? = nil
    let allSources: [HomeSource]
    let onSave: (HomeFolder) -> Void
    var onDissolve: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var icon: String = "folder"
    @State private var locked: Bool = false
    @State private var selectedKeys: [String] = []
    @State private var filterText: String = ""

    private static let iconChoices: [(key: String, sf: String, label: String)] = [
        ("folder", "folder.fill", "默认"),
        ("bolt", "bolt.fill", "短剧"),
        ("film", "film.fill", "影视"),
        ("server", "server.rack", "采集"),
        ("sparkles", "sparkles", "精选"),
        ("tv", "tv.fill", "剧场"),
        ("flame", "flame.fill", "热播"),
    ]

    init(
        initialFolder: HomeFolder?,
        seedSourceKey: String? = nil,
        allSources: [HomeSource],
        onSave: @escaping (HomeFolder) -> Void,
        onDissolve: (() -> Void)? = nil
    ) {
        self.initialFolder = initialFolder
        self.seedSourceKey = seedSourceKey
        self.allSources = allSources.filter { $0 != .discoverEmpty }
        self.onSave = onSave
        self.onDissolve = onDissolve
        _name = State(initialValue: initialFolder?.name ?? "")
        _icon = State(initialValue: initialFolder?.icon ?? "folder")
        _locked = State(initialValue: initialFolder?.locked ?? false)
        if let f = initialFolder {
            _selectedKeys = State(initialValue: f.sourceKeys)
        } else if let seed = seedSourceKey {
            _selectedKeys = State(initialValue: [seed])
        } else {
            _selectedKeys = State(initialValue: [])
        }
    }

    private var filteredCandidates: [HomeSource] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return allSources }
        return allSources.filter {
            $0.label.localizedCaseInsensitiveContains(q)
                || $0.rawLabel.localizedCaseInsensitiveContains(q)
                || $0.categoryTag.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        DSSheet(initialFolder == nil ? "新建文件夹" : "编辑文件夹", subtitle: "已选 \(selectedKeys.count) 个片源 · 点击勾选加入分组") {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("文件夹名称与图标")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(STVTheme.secondary)
                        DSTextField("输入分组名称（如：短剧、影视、私密）", text: $name, icon: "folder")
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Self.iconChoices, id: \.key) { item in
                                    let on = icon == item.key
                                    Button {
                                        DS.tick()
                                        icon = item.key
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: item.sf).font(.system(size: 12.5, weight: .semibold))
                                            Text(item.label).font(.system(size: 12.5, weight: on ? .bold : .medium))
                                        }
                                        .foregroundStyle(on ? STVTheme.onAccent : STVTheme.secondary)
                                        .padding(.horizontal, 11).frame(height: 32)
                                        .background(on ? STVTheme.accent : STVTheme.glass, in: Capsule())
                                    }
                                    .buttonStyle(PressScale())
                                }
                            }
                        }
                        DSToggleRow("Face ID 隐私锁定", isOn: $locked, icon: "lock.fill", subtitle: "开启后切入该文件夹需先通过生物识别验证")
                    }
                    .padding(14)
                    .dsCard(16)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("选择包含的片源（\(selectedKeys.count)/\(allSources.count)）")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(STVTheme.secondary)
                            Spacer()
                            if !selectedKeys.isEmpty {
                                Button("清空已选") { selectedKeys.removeAll() }
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(STVTheme.secondary)
                            }
                        }
                        if allSources.count > 6 {
                            DSTextField("搜索片源名称…", text: $filterText, icon: "magnifyingglass")
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        LazyVStack(spacing: 0) {
                            ForEach(Array(filteredCandidates.enumerated()), id: \.element.key) { idx, item in
                                let checked = selectedKeys.contains(item.key)
                                Button {
                                    DS.tick()
                                    if let pos = selectedKeys.firstIndex(of: item.key) {
                                        selectedKeys.remove(at: pos)
                                    } else {
                                        selectedKeys.append(item.key)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 19, weight: .semibold))
                                            .foregroundStyle(checked ? STVTheme.accent : STVTheme.tertiary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.label)
                                                .font(.system(size: 15, weight: checked ? .semibold : .regular))
                                                .foregroundStyle(STVTheme.text)
                                            Text(item.categoryTag)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(STVTheme.secondary)
                                        }
                                        Spacer()
                                        if let otherFolder = SourceGate.shared.folderContaining(item.key),
                                           otherFolder.id != initialFolder?.id {
                                            Text("已在「\(otherFolder.name)」")
                                                .font(.system(size: 11))
                                                .foregroundStyle(STVTheme.tertiary)
                                        }
                                    }
                                    .padding(.horizontal, 14).frame(minHeight: 48)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                if idx < filteredCandidates.count - 1 {
                                    Hairline().padding(.leading, 44)
                                }
                            }
                        }
                        .dsCard(16)
                    }

                    if let onDissolve, initialFolder != nil {
                        Button(role: .destructive) {
                            onDissolve()
                            dismiss()
                        } label: {
                            HStack {
                                Image(systemName: "trash")
                                Text("解散此文件夹（保留全部片源插件）")
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(DSTone.danger)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(DSTone.dangerSoft, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(PressScale())
                    }
                }
                .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 24)
            }
        } footer: {
            DSSheetFooter {
                Button {
                    guard !selectedKeys.isEmpty else { return }
                    let finalName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "精选分组" : name
                    let folder = HomeFolder(
                        id: initialFolder?.id ?? "new",
                        name: finalName,
                        icon: icon,
                        sourceKeys: selectedKeys,
                        lastActiveKey: initialFolder?.lastActiveKey ?? selectedKeys.first,
                        locked: locked
                    )
                    onSave(folder)
                    dismiss()
                } label: {
                    PillButtonLabel(title: selectedKeys.isEmpty ? "请至少勾选 1 个片源" : "保存文件夹（\(selectedKeys.count)）", expand: true)
                }
                .buttonStyle(PressScale())
                .disabled(selectedKeys.isEmpty)
            }
        }
        .dsSheetChrome([.medium, .large])
    }
}

/// 竖海报 hero：整块用当前海报模糊做底，左侧完整 3:4 竖海报（不裁成横图），
/// 右侧榜单名、片名、标签/集数/热度、简介或主演，以及「查看详情」。横滑切换，右上指示点。
/// 长视频站点（横版封面）同一布局里海报区按 16:9 显示在上方。
struct PosterHero: View {
    @Environment(\.zoomNS) private var ns
    @Environment(\.layoutMetrics) private var layout
    @Environment(\.homeHeader) private var header
    @Environment(\.rootTabActive) private var rootTabActive
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var library = LibraryStore.shared
    let board: String
    let picks: [HGSeries]
    @Binding var index: Int

    private var isTablet: Bool { layout.tier != .compact }
    private var corner: CGFloat { isTablet ? 24 : 22 }

    var body: some View {
        TabView(selection: $index) {
            ForEach(Array(picks.enumerated()), id: \.element.id) { i, s in
                Group {
                    if isTablet {
                        tabletPage(s, rank: i + 1)
                    } else {
                        NavigationLink(value: Route.series(s)) { page(s, rank: i + 1) }.buttonStyle(.plain)
                    }
                }
                .tag(i)
                .accessibilityIdentifier("home.hero.page.\(i)")
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        // Same card height for every source so switching pages never makes the top jump.
        .frame(height: height)
        .background { backdrop }
        .overlay(alignment: .bottomTrailing) { dots }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, dash: [7, 5]))
        )
        // Shadow of a plain shape behind the card: radius stays inside horizontal pagePadding so the pager never clips it.
        .background { RoundedRectangle(cornerRadius: corner, style: .continuous).fill(Color.black.shadow(.drop(color: .black.opacity(isTablet ? 0.20 : 0.22), radius: isTablet ? 14 : 15, y: isTablet ? 8 : 14))).padding(1) }
        // Auto-advance only when visible on screen and foregrounded; off-screen sources stay completely idle.
        .task(id: "\(picks.count)-\(index)-\(canAutoAdvance)") {
            guard canAutoAdvance else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            withAnimation(DS.motion(.easeInOut(duration: 0.5), reduce: reduceMotion)) { index = (index + 1) % picks.count }
        }
    }

    private var canAutoAdvance: Bool {
        picks.count > 1 && Self.autoAdvance && scenePhase == .active && rootTabActive && (!header.active || header.pageVisible)
    }

    /// `.hero`: 14 pt padding around a 112 pt 3:4 poster (landscape sites: 16:9 at 176 pt).
    private static let pad: CGFloat = 14
    private static let posterHeight: CGFloat = 112 * 4 / 3
    private static let landscapeHeight: CGFloat = pad + 99 + pad + 62
    private static let portraitHeight: CGFloat = pad + posterHeight + pad
    private var height: CGFloat {
        if layout.tier == .expanded { return 286 }
        if layout.tier == .medium { return 228 }
        return landscape ? Self.landscapeHeight : Self.portraitHeight
    }
    /// DEBUG `STV_HERO_STILL=1` (UI tests) disables auto-advance so taps never race a page change.
    static var autoAdvance: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["STV_HERO_STILL"] == "1" { return false }
        #endif
        return true
    }
    private var landscape: Bool { picks.first?.isLandscapeCover ?? false }

    /// Poster colours: the current cover blurred + 3-layer cinema vignette scrim.
    private var backdrop: some View {
        let url = picks.indices.contains(index) ? picks[index].cover : ""
        return ZStack {
            Color(red: 0.09, green: 0.10, blue: 0.12)
            CoverBackdrop(url: url).opacity(isTablet ? 0.92 : 0.90)
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(isTablet ? 0.16 : 0.18), location: 0),
                    .init(color: .black.opacity(isTablet ? 0.42 : 0.45), location: 0.55),
                    .init(color: .black.opacity(isTablet ? 0.76 : 0.62), location: 1),
                ],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )
        }
        .allowsHitTesting(false)
    }

    private func kicker(_ rank: Int) -> String { board.isEmpty ? "TOP \(rank)" : "\(board) · TOP \(rank)" }

    /// Ambient Glass Stage cinema hero for Medium / Expanded / Ultra tablets.
    private func tabletPage(_ s: HGSeries, rank: Int) -> some View {
        let prog = library.progress(for: s)
        let fav = library.isFavorite(s)
        let expanded = layout.tier == .expanded
        let posterW: CGFloat = landscape ? (expanded ? 320 : 230) : (expanded ? 168 : 132)
        let posterH: CGFloat = landscape ? posterW * 9 / 16 : posterW * 4 / 3
        let playTitle: String = {
            if let p = prog { return "继续第 \(p.episodeNumber) 集" }
            return "立即播放"
        }()

        return HStack(alignment: .center, spacing: expanded ? 28 : 20) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 5) {
                    YMDoodleSparkle().fill(YMTheme.lime).frame(width: 10, height: 10)
                    Text(kicker(rank))
                        .font(.system(size: 12, weight: .heavy)).tracking(0.6)
                        .foregroundStyle(YMTheme.lime)
                        .lineLimit(1)
                }
                Text(s.title)
                    .font(.system(size: expanded ? 28 : 23, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 8)
                let heatText = s.playCount > 0 ? DS.count(s.playCount) + (s.playCount < 10_000 ? " 热度" : "热度") : nil
                let meta = [DS.genres(s), DS.episodes(s), heatText]
                    .compactMap { $0 }.joined(separator: " · ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                        .padding(.top, 8)
                }
                if !s.actors.isEmpty {
                    Text("主演 " + s.actors.prefix(4).joined(separator: " / "))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                Spacer(minLength: 14)
                HStack(spacing: 10) {
                    NavigationLink(value: Route.play(s, prog?.episodeIndex ?? 0)) {
                        HStack(spacing: 7) {
                            Image(systemName: "play.fill").font(.system(size: 13, weight: .bold))
                            Text(playTitle).font(.system(size: 14.5, weight: .semibold))
                        }
                        .foregroundStyle(Color(red: 0.067, green: 0.075, blue: 0.090))
                        .padding(.horizontal, 22)
                        .frame(height: 44)
                        .background(Color.white.opacity(0.97))
                        .overlay(alignment: .bottomLeading) {
                            if let p = prog, p.fraction > 0.01 {
                                GeometryReader { g in
                                    ZStack(alignment: .leading) {
                                        YMTheme.lime.opacity(0.22)
                                        YMTheme.lime
                                            .frame(width: g.size.width * CGFloat(min(max(p.fraction, 0.06), 1)))
                                    }
                                }
                                .frame(height: 4)
                            }
                        }
                        .clipShape(Capsule())
                    }
                    .buttonStyle(PressScale(scale: 0.97))
                    .accessibilityLabel(playTitle)

                    NavigationLink(value: Route.series(s)) {
                        Text("详情")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .frame(height: 44)
                            .ymControlSurface(Capsule(style: .continuous), onMedia: true, floating: true)
                    }
                    .buttonStyle(PressScale(scale: 0.96))

                    Button { DS.tick(); library.toggleFavorite(s) } label: {
                        Image(systemName: fav ? "heart.fill" : "heart")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(fav ? STVTheme.favorite : .white)
                            .frame(width: 44, height: 44)
                            .ymControlSurface(Circle(), onMedia: true, floating: true)
                    }
                    .buttonStyle(PressScale(scale: 0.92))
                    .accessibilityLabel(fav ? "取消收藏" : "收藏")
                }
            }
            .frame(maxWidth: 540, maxHeight: .infinity, alignment: .leading)

            Spacer(minLength: 8)

            NavigationLink(value: Route.series(s)) {
                CoverView(url: s.cover, corner: 16, maxPixelSize: landscape ? CoverPixels.wide : CoverPixels.poster)
                    .frame(width: posterW, height: posterH)
                    .overlay(YMWobblyFrame(seed: UInt64(abs(s.id.hashValue) % 97 + 11), inset: -2).stroke(Color.white.opacity(0.45), lineWidth: 1.35))
                    .shadow(color: .black.opacity(0.42), radius: 18, y: 10)
                    .continuityZoomSource(s.id, in: ns)
                    .accessibilityIdentifier("home.hero.cover")
            }
            .buttonStyle(PressScale(scale: 0.98))
        }
        .padding(.horizontal, expanded ? 30 : 22)
        .padding(.vertical, expanded ? 24 : 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func page(_ s: HGSeries, rank: Int) -> some View {
        if landscape {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 14) {
                    CoverView(url: s.cover, corner: 12, maxPixelSize: CoverPixels.wide)
                        .frame(width: 176, height: 99)
                        .continuityZoomSource(s.id, in: ns)
                        .overlay(alignment: .bottomTrailing) { if let p = HomeFmt.progress(s) { HomeBadge(text: p).padding(5) } }
                        .accessibilityIdentifier("home.hero.cover")
                    VStack(alignment: .leading, spacing: 6) {
                        Text(kicker(rank)).font(.system(size: 11, weight: .heavy)).tracking(0.6)
                            .foregroundStyle(Color(red: 0.949, green: 0.710, blue: 0.361)).lineLimit(1)
                        Text(s.title).font(.system(size: 16, weight: .bold)).foregroundStyle(.white).lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                let line = Fmt.meta(s)
                if !line.isEmpty { Text(line).font(.system(size: 12)).foregroundStyle(.white.opacity(0.74)).lineLimit(1).padding(.top, 9) }
                Spacer(minLength: 0)
                detailButton
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(14)
        } else {
            HStack(alignment: .top, spacing: 14) {
                CoverView(url: s.cover, corner: 12, maxPixelSize: CoverPixels.poster)
                    .frame(width: 112, height: 112 * 4 / 3)
                    .overlay {
                        LinearGradient(stops: [.init(color: .clear, location: 0.46), .init(color: .black.opacity(0.62), location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .overlay(YMWobblyFrame(seed: UInt64(abs(s.id.hashValue) % 97 + 5), inset: -1.5).stroke(Color.white.opacity(0.42), lineWidth: 1.25))
                    .overlay(alignment: .bottomTrailing) {
                        if let e = DS.episodes(s) {
                            Text(e).font(.system(size: 11)).foregroundStyle(.white.opacity(0.9)).padding(.trailing, 8).padding(.bottom, 7)
                        }
                    }
                    .continuityZoomSource(s.id, in: ns)
                info(s, rank: rank)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private func info(_ s: HGSeries, rank: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                YMDoodleSparkle().fill(YMTheme.lime).frame(width: 9, height: 9)
                Text(kicker(rank)).font(.system(size: 11, weight: .heavy)).tracking(0.6)
                    .foregroundStyle(YMTheme.lime).lineLimit(1)
            }
            Text(s.title).font(.system(size: 20, weight: .bold)).foregroundStyle(.white).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            let line1 = [DS.genres(s), s.episodeCount > 0 ? "\(s.episodeCount) 集" : nil].compactMap { $0 }.joined(separator: " · ")
            let line2 = s.playCount > 0 ? DS.count(s.playCount) + "热度" : (s.actors.isEmpty ? "" : "主演 " + s.actors.prefix(3).joined(separator: " / "))
            VStack(alignment: .leading, spacing: 0) {
                if !line1.isEmpty { Text(line1).lineLimit(1) }
                if !line2.isEmpty { Text(line2).lineLimit(1) }
            }
            .font(.system(size: 12)).foregroundStyle(.white.opacity(0.74))
            .lineSpacing(3)
            .padding(.top, 7)
            Spacer(minLength: 0)
            detailButton
        }
        .padding(.top, 3).padding(.bottom, 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var detailButton: some View {
        PillButtonLabel(title: "查看详情", icon: "play.fill", tone: .white, small: true)
    }

    private var dots: some View {
        HStack(spacing: 4) {
            ForEach(picks.indices, id: \.self) { i in
                Capsule().fill(i == index ? YMTheme.lime : Color.white.opacity(0.38)).frame(width: i == index ? 16 : 5, height: 5)
            }
        }
        .animation(DS.motion(DS.select, reduce: reduceMotion), value: index)
        .padding(.trailing, isTablet ? 28 : 14).padding(.bottom, isTablet ? 18 : 14 + 1 + 13.5)
        .opacity(picks.count > 1 ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(index + 1) 部，共 \(picks.count) 部")
        .accessibilityIdentifier("home.hero.dots")
    }
}

/// ui-redesign 10 `.cw`: horizontal 继续观看 cards on phones; equal-width 4-col (Expanded) / 2-col (Medium)
/// frameless cinema grid on tablets so the right edge stays 0px flush with the poster matrix below.
struct HomeContinueRow: View {
    @Environment(\.zoomNS) private var ns
    @Environment(\.layoutMetrics) private var layout
    let items: [WatchProgress]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DSSectionHeader(title: "继续观看", inset: layout.pagePadding) {
                NavigationLink(value: Route.history) { MoreLabel() }.buttonStyle(.plain).accessibilityIdentifier("home.more.继续观看")
            }
            if layout.continueGridCols > 0 {
                let cols = Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top), count: layout.continueGridCols)
                LazyVGrid(columns: cols, spacing: 14) {
                    ForEach(Array(items.prefix(layout.continueGridCols))) { p in
                        tabletContinueCard(p)
                    }
                }
                .padding(.horizontal, layout.pagePadding)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(items) { p in
                            ZStack(alignment: .trailing) {
                                NavigationLink(value: Route.series(p.series)) { card(p) }
                                    .buttonStyle(PressScale(scale: 0.98))
                                    .contextMenu { Button("删除观看记录", systemImage: "trash", role: .destructive) { LibraryStore.shared.removeProgress(p.series) } }
                                NavigationLink(value: Route.play(p.series, p.episodeIndex)) { playButton }
                                    .buttonStyle(PressScale()).padding(.trailing, 12)
                                    .accessibilityLabel("继续播放 \(p.series.title)")
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.vertical, 2)
                }
                .frame(height: 94)
                .compatScrollBounceBasedOnSize(axes: .horizontal)
            }
        }
    }

    private func tabletContinueCard(_ p: WatchProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                NavigationLink(value: Route.series(p.series)) {
                    Color.clear
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .overlay {
                            if p.series.cover.isEmpty {
                                ZStack {
                                    LinearGradient(
                                        colors: [Color(red: 0.14, green: 0.16, blue: 0.21), Color(red: 0.08, green: 0.09, blue: 0.12)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing
                                    )
                                    Image(systemName: "film")
                                        .font(.system(size: 24, weight: .light))
                                        .foregroundStyle(.white.opacity(0.30))
                                }
                            } else {
                                CoverView(url: p.series.cover, corner: 0, maxPixelSize: CoverPixels.wide)
                                    .continuityZoomSource(p.series.id, in: ns)
                            }
                        }
                        .overlay {
                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(0.04), location: 0),
                                    .init(color: .black.opacity(0.20), location: 0.54),
                                    .init(color: .black.opacity(0.68), location: 1),
                                ],
                                startPoint: .top, endPoint: .bottom
                            )
                        }
                        .overlay(alignment: .bottomLeading) {
                            GeometryReader { g in
                                ZStack(alignment: .leading) {
                                    Color.white.opacity(0.22)
                                    STVTheme.accent.frame(width: g.size.width * CGFloat(min(max(p.fraction, 0.04), 1)))
                                }
                            }
                            .frame(height: 3)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(PressScale(scale: 0.98))
                .contextMenu { Button("删除观看记录", systemImage: "trash", role: .destructive) { LibraryStore.shared.removeProgress(p.series) } }

                NavigationLink(value: Route.play(p.series, p.episodeIndex)) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .offset(x: 1)
                        .frame(width: 36, height: 36)
                        .liquidGlass(Circle(), tone: .clear, interactive: true, onMedia: true)
                }
                .buttonStyle(PressScale(scale: 0.92))
                .padding(.trailing, 10)
                .padding(.bottom, 11)
                .accessibilityLabel("继续播放 \(p.series.title)")
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(p.series.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(STVTheme.text)
                    .lineLimit(1)
                Text(line(p))
                    .font(.system(size: 12))
                    .foregroundStyle(STVTheme.secondary)
                    .lineLimit(1)
            }
        }
    }

    private func card(_ p: WatchProgress) -> some View {
        HStack(spacing: 12) {
            CoverView(url: p.series.cover, corner: 10, maxPixelSize: CoverPixels.thumb).frame(width: 52, height: 52 * 4 / 3).continuityZoomSource(p.series.id, in: ns)
            VStack(alignment: .leading, spacing: 0) {
                Text(p.series.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(STVTheme.text).lineLimit(1)
                Text(line(p)).font(.system(size: 12)).foregroundStyle(STVTheme.secondary).lineLimit(1).padding(.top, 2)
                DSProgressBar(value: p.fraction).padding(.top, 9)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(width: 38, height: 38)
        }
        .padding(.leading, 10).padding(.trailing, 12).padding(.vertical, 10)
        .frame(width: 296)
        .dsCard(18)
    }

    private var playButton: some View {
        Image(systemName: "play.fill").font(.system(size: 13, weight: .bold)).foregroundStyle(STVTheme.accent)
            .offset(x: 1)
            .frame(width: 38, height: 38)
            .background(Circle().fill(STVTheme.accentSoft))
            .overlay(Circle().strokeBorder(STVTheme.accentLine, lineWidth: 0.9))
            .contentShape(Circle())
    }

    private func line(_ p: WatchProgress) -> String {
        if p.series.source.isLongVideo { return Fmt.resume(p) }
        let total = p.series.episodeCount
        return total > 0 ? "看到第 \(p.episodeNumber) 集 · 共 \(total) 集" : "看到第 \(p.episodeNumber) 集"
    }
}

/// ui-redesign 10/11: horizontal row on phones; borderless 4/5/6-column poster matrix for the primary tablet board.
struct HomeShelf: View {
    @Environment(\.layoutMetrics) private var layout
    let title: String
    let note: String?
    let items: [HGSeries]
    var more: BoardSpec? = nil
    var gridOnTablet: Bool = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DSSectionHeader(title: title, note: note, inset: layout.pagePadding) {
                if let more {
                    NavigationLink(value: Route.board(more)) { MoreLabel() }.buttonStyle(.plain).accessibilityIdentifier("home.more.\(title)")
                }
            }
            if !items.isEmpty {
                let landscape = items.first?.isLandscapeCover ?? false
                if gridOnTablet && layout.tier != .compact && !landscape {
                    LazyVGrid(columns: layout.posterGridItems(spacing: 14), spacing: 18) {
                        ForEach(items) { s in
                            PosterCellView(series: s, subtitle: DS.shelfMeta(s))
                                .accessibilityIdentifier("home.card")
                        }
                    }
                    .padding(.horizontal, layout.pagePadding)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: layout.tier == .compact ? 10 : 14) {
                            ForEach(items) { s in
                                PosterCellView(series: s, subtitle: DS.shelfMeta(s))
                                    .frame(width: landscape ? (layout.tier == .compact ? 200 : 240) : layout.shelfCardWidth)
                                    .accessibilityIdentifier("home.card")
                            }
                        }
                        .padding(.horizontal, layout.pagePadding)
                    }
                    .compatScrollBounceBasedOnSize(axes: .horizontal)
                }
            }
        }
    }
}

struct HomeBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white).monospacedDigit()
            .lineLimit(1).padding(.horizontal, 5).frame(height: 17)
            .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 5))
    }
}

/// Full list of one board, 3-column numbered grid with infinite paging.
struct BoardListView: View {
    let board: BoardSpec
    @StateObject private var pager = Pager()
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let e = pager.error, pager.items.isEmpty { ErrorStateView(error: e) { reload() } }
                else { NumberedGrid(items: pager.items, numbered: board.isRank, hasMore: pager.hasMore, loading: pager.isLoading) { pager.loadMore() } }
            }.padding(.vertical, 8)
        }
        .accessibilityIdentifier("screen.board")
        .dsNavigation(board.title)
        .task { if pager.items.isEmpty { reload() } }
    }
    private func reload() { let b = board; pager.reset { try await b.fetch($0, $1) } }
}
