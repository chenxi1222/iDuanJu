import SwiftUI
import UIKit

// MARK: - App Visual Theme & Appearance Store

/// User-selectable control/bar surface material for iOS (preserves the full Obsidian/Paper + Doodle visual identity in both modes):
/// - `doodle`: Signature Obsidian / Warm Paper frosted controls with hand-drawn sketch rims.
/// - `liquidGlass`: Native iOS 26+ transparent Liquid Glass (`.glassEffect`) on floating docks, pills, nav buttons & sheets, keeping all Doodle icons, titles, sparkles & Acid Lime/Olive palette intact.
enum AppVisualTheme: String, CaseIterable, Identifiable, Hashable {
    case doodle = "doodle"
    case liquidGlass = "liquid_glass"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .doodle: return "曜石手绘"
        case .liquidGlass: return "液态玻璃"
        }
    }

    var subtitle: String {
        switch self {
        case .doodle: return "磨砂手账 · 虚线描边"
        case .liquidGlass:
            if #available(iOS 26.0, *) {
                return "原生大液态玻璃 · 自动收缩底栏"
            }
            return "高透毛玻璃拟态 · 保留涂鸦"
        }
    }

    static var platformDefault: AppVisualTheme {
        if #available(iOS 26.0, *) { return .liquidGlass }
        return .doodle
    }
}

enum AppAppearanceMode: String, CaseIterable, Identifiable, Hashable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}


/// User-selectable theme color (native reimplementation of the IDJTheme tweak):
/// index persisted under `idj.themeColorIndex`; 0 keeps the original olive/lime identity.
struct ThemeColorOption: Identifiable {
    let index: Int
    let name: String
    let light: (Double, Double, Double)
    let dark: (Double, Double, Double)
    var id: Int { index }
    var swatch: Color {
        Color(UIColor { trait in
            let c = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
    static let all: [ThemeColorOption] = [
        .init(index: 0, name: "默认绿", light: (0.310, 0.420, 0.000), dark: (0.784, 0.961, 0.259)),
        .init(index: 1, name: "蓝色", light: (0.000, 0.350, 0.850), dark: (0.350, 0.650, 1.000)),
        .init(index: 2, name: "紫色", light: (0.450, 0.250, 0.850), dark: (0.700, 0.550, 1.000)),
        .init(index: 3, name: "橙色", light: (0.900, 0.450, 0.050), dark: (1.000, 0.650, 0.300)),
        .init(index: 4, name: "粉色", light: (0.900, 0.250, 0.550), dark: (1.000, 0.500, 0.750)),
        .init(index: 5, name: "红色", light: (0.850, 0.150, 0.150), dark: (1.000, 0.450, 0.450)),
        .init(index: 6, name: "青色", light: (0.000, 0.550, 0.550), dark: (0.300, 0.850, 0.850)),
    ]
    static func option(_ index: Int) -> ThemeColorOption {
        all.first { $0.index == index } ?? all[0]
    }
}

@MainActor
final class AppThemeStore: ObservableObject {
    static let shared = AppThemeStore()
    static let visualKey = "stv.theme.visual"
    static let appearanceKey = "stv.theme.appearance"
    static let themeColorKey = "idj.themeColorIndex"
    static let systemBackgroundKey = "idj.systemBackground"

    nonisolated(unsafe) static var currentVisualTheme: AppVisualTheme = AppVisualTheme.platformDefault
    /// Mirrors of the published values for nonisolated palette reads in STVTheme.
    nonisolated(unsafe) static var currentThemeColorIndex: Int = 0
    nonisolated(unsafe) static var currentSystemBackground: Bool = false

    @Published var themeColorIndex: Int {
        didSet {
            Self.currentThemeColorIndex = themeColorIndex
            UserDefaults.standard.set(themeColorIndex, forKey: Self.themeColorKey)
        }
    }

    @Published var systemBackground: Bool {
        didSet {
            Self.currentSystemBackground = systemBackground
            UserDefaults.standard.set(systemBackground, forKey: Self.systemBackgroundKey)
        }
    }

    @Published var visualTheme: AppVisualTheme {
        didSet {
            Self.currentVisualTheme = visualTheme
            UserDefaults.standard.set(visualTheme.rawValue, forKey: Self.visualKey)
        }
    }

    @Published var appearance: AppAppearanceMode {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: Self.appearanceKey)
            StatusBarGate.shared.refreshAppearance(animated: false, reason: "appearanceChanged")
        }
    }

    private init() {
        let d = UserDefaults.standard
        let savedVisual = d.string(forKey: Self.visualKey).flatMap(AppVisualTheme.init(rawValue:)) ?? AppVisualTheme.platformDefault
        let savedAppearance = d.string(forKey: Self.appearanceKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        self.visualTheme = savedVisual
        self.appearance = savedAppearance
        self.themeColorIndex = ThemeColorOption.option(d.integer(forKey: Self.themeColorKey)).index
        self.systemBackground = d.bool(forKey: Self.systemBackgroundKey)
        Self.currentVisualTheme = savedVisual
        Self.currentThemeColorIndex = self.themeColorIndex
        Self.currentSystemBackground = self.systemBackground
    }

    func reloadFromDefaults() {
        let d = UserDefaults.standard
        let v = d.string(forKey: Self.visualKey).flatMap(AppVisualTheme.init(rawValue:)) ?? AppVisualTheme.platformDefault
        let a = d.string(forKey: Self.appearanceKey).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        if visualTheme != v { visualTheme = v }
        if appearance != a { appearance = a }
        let idx = ThemeColorOption.option(d.integer(forKey: Self.themeColorKey)).index
        if themeColorIndex != idx { themeColorIndex = idx }
        let sysBg = d.bool(forKey: Self.systemBackgroundKey)
        if systemBackground != sysBg { systemBackground = sysBg }
    }
}

private struct AppVisualThemeKey: EnvironmentKey { static let defaultValue: AppVisualTheme = AppVisualTheme.platformDefault }
extension EnvironmentValues {
    var appVisualTheme: AppVisualTheme {
        get { self[AppVisualThemeKey.self] }
        set { self[AppVisualThemeKey.self] = newValue }
    }
}

/// Unified app palette (Obsidian / Warm Paper + Acid Lime / Olive + Heart Pink), shared across both
/// Obsidian Doodle and Liquid Glass surface modes so switching glass never strips the Doodle brand identity.
/// Screens that must stay dark (player, image viewer, manga reader) scope `.stvLocalColorScheme(.dark)` to their
/// own subtree + leaf hosting controller, so underlying NavigationStack pages stay in the user's light/dark theme.
enum STVTheme {
    static var isLiquidGlass: Bool { AppThemeStore.currentVisualTheme == .liquidGlass }

    /// Page background: system background when `idj.systemBackground` is on, otherwise the
    /// warm-paper/obsidian base lightly tinted by the selected theme color.
    static var bg: Color {
        if AppThemeStore.currentSystemBackground { return Color(UIColor.systemBackground) }
        let o = ThemeColorOption.option(AppThemeStore.currentThemeColorIndex)
        return Color(UIColor { trait in
            let dark = trait.userInterfaceStyle == .dark
            let base: (Double, Double, Double) = dark ? (0.039, 0.039, 0.047) : (0.965, 0.961, 0.945)
            let c = dark ? o.dark : o.light
            let k = dark ? 0.08 : 0.06
            return UIColor(red: base.0 + (c.0 - base.0) * k,
                           green: base.1 + (c.1 - base.1) * k,
                           blue: base.2 + (c.2 - base.2) * k, alpha: 1)
        })
    }
    static let surface = adaptive(light: (1, 1, 1), dark: (0.078, 0.078, 0.094))
    static let elevated = adaptive(light: (0.922, 0.918, 0.902), dark: (0.149, 0.153, 0.176))
    static let text = adaptive(light: (0.078, 0.078, 0.086), dark: (0.957, 0.957, 0.965))
    static let secondary = adaptive(light: (0.392, 0.400, 0.431), dark: (0.604, 0.612, 0.651))
    static var accent: Color { ThemeColorOption.option(AppThemeStore.currentThemeColorIndex).swatch }
    static let accentWarm = adaptive(light: (0.835, 0.522, 0.078), dark: (0.949, 0.710, 0.361))

    // MARK: Unified editorial tokens (shared with Yimeng palette — crisp obsidian/cream + acid lime/olive)
    /// Third-level text: dimension labels, hints, timestamps.
    static let tertiary = rgba(light: (100, 102, 110, 0.68), dark: (154, 156, 166, 0.64))
    /// Unselected control ground (chips, segmented track, round buttons).
    static let glass = rgba(light: (20, 20, 22, 0.055), dark: (255, 255, 255, 0.07))
    static let glassBorder = rgba(light: (20, 20, 22, 0.11), dark: (255, 255, 255, 0.13))
    /// 1 px separators between rows / around the segmented track.
    static let hairline = rgba(light: (20, 20, 22, 0.09), dark: (255, 255, 255, 0.10))
    static var accentSoft: Color { accent.opacity(0.13) }
    static var accentLine: Color { accent.opacity(0.40) }
    /// Text / icon on a solid accent fill (dark text only on bright dark-mode accents like lime).
    static var onAccent: Color {
        let o = ThemeColorOption.option(AppThemeStore.currentThemeColorIndex)
        return Color(UIColor { trait in
            if trait.userInterfaceStyle != .dark { return .white }
            let lum = 0.299 * o.dark.0 + 0.587 * o.dark.1 + 0.114 * o.dark.2
            return lum > 0.62 ? UIColor(red: 10 / 255, green: 10 / 255, blue: 12 / 255, alpha: 1) : .white
        })
    }
    static let warmSoft = rgba(light: (213, 133, 20, 0.12), dark: (242, 181, 92, 0.15))
    static let ok = rgba(light: (30, 158, 87, 1), dark: (95, 208, 138, 1))
    static let okSoft = rgba(light: (30, 158, 87, 0.12), dark: (95, 208, 138, 0.14))
    /// Cards: crisp obsidian translucency in dark, warm white + subtle rim in light.
    static let card = rgba(light: (255, 255, 255, 1), dark: (255, 255, 255, 0.055))
    static let cardBorder = rgba(light: (20, 20, 22, 0.09), dark: (255, 255, 255, 0.11))
    /// Selected thumb of the segmented control and neutral ("全部") chips.
    static let thumb = rgba(light: (255, 255, 255, 1), dark: (255, 255, 255, 0.16))
    /// Floating bars (tab bar, sticky filter, play bar) under the blur.
    static let bar = rgba(light: (246, 245, 241, 0.84), dark: (16, 16, 20, 0.78))
    static let sheet = rgba(light: (246, 245, 241, 1), dark: (20, 20, 24, 1))
    static let rail = rgba(light: (20, 20, 22, 0.035), dark: (255, 255, 255, 0.04))
    static let gold = rgba(light: (219, 154, 0, 1), dark: (255, 199, 64, 1))
    static let silver = rgba(light: (135, 147, 173, 1), dark: (199, 209, 230, 1))
    static let bronze = rgba(light: (197, 115, 58, 1), dark: (219, 140, 82, 1))
    /// Pinned headers: page colour at 82 % under the blur.
    static let pin = rgba(light: (246, 245, 241, 0.84), dark: (10, 10, 12, 0.82))
    static let dim = rgba(light: (20, 20, 22, 0.34), dark: (0, 0, 0, 0.56))
    /// Card / thumb shadows only exist in light mode (dark relies on borders).
    static let shadowSoft = rgba(light: (20, 20, 22, 0.06), dark: (0, 0, 0, 0))
    static let shadowThumb = rgba(light: (20, 20, 22, 0.10), dark: (0, 0, 0, 0))
    static let barShadow = rgba(light: (20, 20, 22, 0.12), dark: (0, 0, 0, 0.34))
    /// Top-of-page ambient glow (subtle editorial lime/olive tint on obsidian & warm cream).
    static var ambientWarm: [Color] { [accent.opacity(0.11), accentWarm.opacity(0.05)] }
    static var ambientCool: [Color] { [accent.opacity(0.10), accent.opacity(0.04)] }
    /// Yimeng heart pink for favorites and destructive badges.
    static let favorite = rgba(light: (230, 57, 132, 1), dark: (255, 95, 168, 1))
    static let favoriteSoft = rgba(light: (230, 57, 132, 0.11), dark: (255, 95, 168, 0.17))
    static let favoriteLine = rgba(light: (230, 57, 132, 0.32), dark: (255, 95, 168, 0.42))
    static func rankColor(_ r: Int) -> Color { r == 1 ? gold : r == 2 ? silver : r == 3 ? bronze : tertiary }

    private static func adaptive(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        Color(UIColor { t in
            let c = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
    private static func rgba(light: (Double, Double, Double, Double), dark: (Double, Double, Double, Double)) -> Color {
        Color(UIColor { t in
            let c = t.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: c.3)
        })
    }
}

struct GlassBackground: ViewModifier {
    var radius: CGFloat = 20
    func body(content: Content) -> some View {
        content.liquidGlass(corner: radius)
    }
}

extension View {
    func stvGlass(_ radius: CGFloat = 20) -> some View { modifier(GlassBackground(radius: radius)) }

    /// Scopes `scheme` strictly to this screen's SwiftUI subtree and its own leaf `UIViewController` (never
    /// `UINavigationController`, `UITabBarController`, or `UIWindow`), preventing pushed dark pages from turning
    /// underlying light-mode pages black during back-swipe / pop transitions.
    func stvLocalColorScheme(_ scheme: ColorScheme) -> some View {
        self.environment(\.colorScheme, scheme)
            .background(LocalInterfaceStyleHost(style: scheme == .dark ? .dark : .light))
    }

    /// Locks a presented sheet's SwiftUI environment AND UIKit sheet/presentation controller style to `scheme`,
    /// preventing reader paper overrides or full-height (`.large`) detent transitions from turning sheet text black in dark mode.
    func stvSheetColorScheme(_ scheme: ColorScheme) -> some View {
        self.environment(\.colorScheme, scheme)
            .background(SheetInterfaceStyleHost(style: scheme == .dark ? .dark : .light))
    }
}

private struct SheetInterfaceStyleHost: UIViewRepresentable {
    let style: UIUserInterfaceStyle
    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.targetStyle = style
        v.isUserInteractionEnabled = false
        v.isHidden = true
        return v
    }
    func updateUIView(_ uiView: ProbeView, context: Context) {
        if uiView.targetStyle != style {
            uiView.targetStyle = style
            uiView.applyStyle()
        }
    }

    final class ProbeView: UIView {
        var targetStyle: UIUserInterfaceStyle = .dark
        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyStyle()
        }
        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            applyStyle()
        }
        func applyStyle() {
            var responder: UIResponder? = self
            while let cur = responder {
                if let vc = cur as? UIViewController {
                    if vc.overrideUserInterfaceStyle != targetStyle {
                        vc.overrideUserInterfaceStyle = targetStyle
                    }
                    if let container = vc.presentationController?.containerView, container.overrideUserInterfaceStyle != targetStyle {
                        container.overrideUserInterfaceStyle = targetStyle
                    }
                    if vc.presentingViewController != nil { break }
                }
                responder = cur.next
            }
        }
    }
}

private struct LocalInterfaceStyleHost: UIViewRepresentable {
    let style: UIUserInterfaceStyle
    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.targetStyle = style
        v.isUserInteractionEnabled = false
        v.isHidden = true
        return v
    }
    func updateUIView(_ uiView: ProbeView, context: Context) {
        if uiView.targetStyle != style {
            uiView.targetStyle = style
            uiView.applyStyle()
        }
    }

    final class ProbeView: UIView {
        var targetStyle: UIUserInterfaceStyle = .dark
        private weak var appliedVC: UIViewController?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyStyle()
        }

        override func didMoveToSuperview() {
            super.didMoveToSuperview()
            applyStyle()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            applyStyle()
        }

        func applyStyle() {
            guard let window else { return }
            let root = window.rootViewController
            var responder: UIResponder? = self
            var leafVC: UIViewController?
            while let cur = responder {
                if let vc = cur as? UIViewController {
                    if vc is UINavigationController || vc is UITabBarController || vc is UISplitViewController || vc === root {
                        break
                    }
                    leafVC = vc
                }
                responder = cur.next
            }
            guard let vc = leafVC else { return }
            appliedVC = vc
            if vc.overrideUserInterfaceStyle != targetStyle {
                vc.overrideUserInterfaceStyle = targetStyle
            }
        }
    }
}

struct GlassChip: View {
    let title: String
    let selected: Bool
    var systemImage: String? = nil
    let action: () -> Void
    var body: some View {
        Button { DS.tick(); action() } label: {
            HStack(spacing: 5) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
        }
            .buttonStyle(ToneChipStyle(on: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct GlassChipBar<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    let label: (T) -> String
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items, id: \.self) { it in
                    GlassChip(title: label(it), selected: selection == it) { selection = it }
                }
            }
            .padding(.horizontal, 16)
        }
    }
}
