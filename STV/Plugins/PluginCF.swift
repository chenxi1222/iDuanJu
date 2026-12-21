import UIKit
import WebKit
import CryptoKit
import SwiftUI

/// Cloudflare & isolated WebKit storage helpers for plugins. Every plugin gets its **own** persistent
/// `WKWebsiteDataStore(forIdentifier:)` (iOS 17+), so a plugin's clearance / login cookies never mix
/// with WebKit's default store, built-in sites, or other plugins.
@MainActor
enum PluginCF {
    nonisolated static func storeID(_ pluginID: String) -> UUID {
        var b = Array(Insecure.MD5.hash(data: Data(("stv.plugin.webstore." + pluginID).utf8)))
        b[6] = (b[6] & 0x0f) | 0x30; b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    static func configuration(_ pluginID: String) -> WKWebViewConfiguration {
        let cfg = WKWebViewConfiguration()
        cfg.mediaTypesRequiringUserActionForPlayback = .all
        if #available(iOS 17.0, *) {
            cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: storeID(pluginID))
        } else {
            cfg.websiteDataStore = .default()
        }
        let v = UIDevice.current.systemVersion.split(separator: ".").prefix(2).joined(separator: ".")
        cfg.applicationNameForUserAgent = "Version/\(v) Mobile/15E148 Safari/604.1"
        return cfg
    }

    /// Deletes the plugin's WebKit data store (on uninstall / 清除数据).
    static func removeStore(_ pluginID: String) async {
        PluginVerifyHost.shared.clearCooldown(for: pluginID)
        if #available(iOS 17.0, *) {
            try? await WKWebsiteDataStore.remove(forIdentifier: storeID(pluginID))
        }
    }

    /// Encodes `(pluginID, url)` into the payload carried by `PluginError.runtime(code: "E_CF_REQUIRED", message:)`.
    nonisolated static func encodeRequiredTarget(pluginID: String, url: URL) -> String {
        "\(pluginID)|\(url.absoluteString)"
    }

    /// Decodes a `"pluginID|url"` payload produced by `encodeRequiredTarget`.
    nonisolated static func decodeRequiredTarget(_ message: String) -> (pluginID: String, url: String)? {
        guard let sep = message.firstIndex(of: "|") else { return nil }
        let pluginID = String(message[..<sep]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawURL = String(message[message.index(after: sep)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pluginID.isEmpty,
              let u = URL(string: rawURL),
              let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = u.host, !host.isEmpty else {
            return nil
        }
        return (pluginID, rawURL)
    }

    /// Filters cookies strictly to allow-listed plugin domains (and apex parent cookies covering an allowed subdomain),
    /// unpartitioning CHIPS `cf_clearance` cookies so URLSession / `PluginCookieJar` can transmit them cleanly.
    nonisolated static func filterAllowedCookies(_ cookies: [HTTPCookie], domains: [String]) -> [HTTPCookie] {
        let policy = DomainPolicy(domains)
        let allowedHosts = domains.compactMap { DomainRule($0)?.suffix }
        return cookies.compactMap { c -> HTTPCookie? in
            let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !d.isEmpty, d.contains(".") else { return nil }
            let matched = policy.allows(d) || allowedHosts.contains { $0 == d || $0.hasSuffix(".\(d)") }
            guard matched else { return nil }
            return CFCookies.unpartitioned(c)
        }
    }

    /// Syncs cookies + real WebView UA from a plugin's isolated `WKWebsiteDataStore` into its cookie jar & store.
    @discardableResult
    static func syncWebCookies(
        pluginID: String,
        cookies: [HTTPCookie],
        allowedDomains: [String],
        ua: String?
    ) -> [HTTPCookie] {
        let mine = filterAllowedCookies(cookies, domains: allowedDomains)
        if !mine.isEmpty {
            PluginRuntime.jar(pluginID).add(mine)
        }
        if let ua = ua?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty {
            PluginStore.shared.setLearnedUA(pluginID, ua)
        }
        PluginVerifyHost.shared.clearCooldown(for: pluginID)
        PluginLog.add(pluginID, "☁︎ 验证页同步 \(mine.count) 个 cookie")
        return mine
    }
}

/// Interactive visible verification host for plugins hitting a Cloudflare / human-verification challenge.
/// Mirrors `PluginDomainAuthorizer`: serialized presentation queue, `topPresenter()`, inflight dedup per
/// `(pluginID, host)`, short 15s cancel cooldown per `(pluginID, host)`, and `XCTestCase` guard + `testHandler`.
@MainActor
final class PluginVerifyHost {
    static let shared = PluginVerifyHost()
    nonisolated static let cancelCooldown: TimeInterval = 15
    nonisolated static let blockingTimeout: TimeInterval = 180

    /// Test hook overriding interactive UI presentation in unit tests.
    /// Receives `(ctx, url)` and returns `true` when verification succeeded (the hook may populate
    /// `ctx.net.jar` / `ctx.learnedUA`), or `false` when cancelled.
    nonisolated(unsafe) static var testHandler: ((_ ctx: PluginHostContext, _ url: URL) -> Bool)?

    private final class Outcome: @unchecked Sendable {
        let ok: Bool
        let ua: String?
        let cookies: [HTTPCookie]
        let userCancelled: Bool
        init(ok: Bool, ua: String? = nil, cookies: [HTTPCookie] = [], userCancelled: Bool = false) {
            self.ok = ok
            self.ua = ua
            self.cookies = cookies
            self.userCancelled = userCancelled
        }
    }

    private var inflight: [String: Task<Outcome, Never>] = [:]
    private var cancelledUntil: [String: Date] = [:]
    private var isPresentingSheet = false
    private var sheetWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeDismissDelegate: SheetDismissDelegate?

    func clearCooldown(for pluginID: String? = nil) {
        if let pluginID {
            let prefix = pluginID + "#"
            cancelledUntil = cancelledUntil.filter { !$0.key.hasPrefix(prefix) }
        } else {
            cancelledUntil.removeAll()
        }
    }

    nonisolated static func resetForTesting() {
        testHandler = nil
        if Thread.isMainThread {
            MainActor.assumeIsolated { shared.clearCooldown() }
        } else {
            let sem = DispatchSemaphore(value: 0)
            Task { @MainActor in shared.clearCooldown(); sem.signal() }
            sem.wait()
        }
    }

    /// Blocking bridge for the plugin thread: presents a visible `PluginVerifySheet` on an already-authorized host
    /// so the user can complete verification directly in the plugin's isolated `WKWebsiteDataStore`.
    nonisolated static func requestUserVerificationBlocking(_ ctx: PluginHostContext, url: URL) -> Bool {
        guard !Thread.isMainThread else { return false }
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = url.host?.lowercased(), !host.isEmpty, !NetGuard.isIPLiteral(host) else { return false }
        let domains = ctx.allowedDomains + (PluginStore.snapshot(ctx.id)?.extraDomains ?? [])
        let policy = DomainPolicy(domains)
        guard policy.allows(host) else { return false }
        if testHandler == nil && NSClassFromString("XCTestCase") != nil {
            return false
        }
        final class Box: @unchecked Sendable {
            var ok = false
            var ua: String?
            var cookies: [HTTPCookie] = []
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        let id = ctx.id
        Task { @MainActor in
            let outcome = await shared.requestVerification(
                ctx: ctx,
                pluginID: id,
                host: host,
                url: url,
                allowedDomains: domains
            )
            box.ok = outcome.ok
            box.ua = outcome.ua
            box.cookies = outcome.cookies
            sem.signal()
        }
        guard sem.wait(timeout: .now() + blockingTimeout) == .success, box.ok else { return false }
        if !box.cookies.isEmpty {
            let mine = PluginCF.filterAllowedCookies(box.cookies, domains: domains)
            if !mine.isEmpty {
                ctx.net.jar.add(mine)
            }
        }
        if let ua = box.ua?.trimmingCharacters(in: .whitespacesAndNewlines), !ua.isEmpty {
            ctx.learnedUA = ua
            Task { @MainActor in PluginStore.shared.setLearnedUA(id, ua) }
        }
        return true
    }

    private func requestVerification(
        ctx: PluginHostContext,
        pluginID: String,
        host: String,
        url: URL,
        allowedDomains: [String]
    ) async -> Outcome {
        let key = "\(pluginID)#\(host)"
        if let until = cancelledUntil[key], until > Date() {
            return Outcome(ok: false, userCancelled: false)
        }
        if let existing = inflight[key] {
            return await existing.value
        }
        let task = Task<Outcome, Never> { @MainActor [weak self] in
            guard let self else { return Outcome(ok: false, userCancelled: false) }
            while self.isPresentingSheet {
                await withCheckedContinuation { self.sheetWaiters.append($0) }
            }
            self.isPresentingSheet = true
            defer {
                self.isPresentingSheet = false
                if !self.sheetWaiters.isEmpty {
                    self.sheetWaiters.removeFirst().resume()
                }
            }
            if let until = self.cancelledUntil[key], until > Date() {
                return Outcome(ok: false, userCancelled: false)
            }
            if let handler = Self.testHandler {
                let ok = handler(ctx, url)
                if ok {
                    self.cancelledUntil.removeValue(forKey: key)
                    return Outcome(ok: true, ua: ctx.learnedUA, cookies: [], userCancelled: false)
                } else {
                    self.cancelledUntil[key] = Date().addingTimeInterval(Self.cancelCooldown)
                    PluginLog.add(pluginID, "☁︎ 用户取消了站点验证（\(host)）")
                    return Outcome(ok: false, userCancelled: true)
                }
            }
            guard NSClassFromString("XCTestCase") == nil else {
                return Outcome(ok: false, userCancelled: false)
            }
            guard let outcome = await self.presentSheet(
                pluginID: pluginID,
                url: url,
                allowedDomains: allowedDomains
            ) else {
                PluginLog.add(pluginID, "☁︎ 当前无法弹出验证页（\(host)），请点击「去验证」手动完成")
                return Outcome(ok: false, userCancelled: false)
            }
            if outcome.ok {
                self.cancelledUntil.removeValue(forKey: key)
            } else if outcome.userCancelled {
                self.cancelledUntil[key] = Date().addingTimeInterval(Self.cancelCooldown)
                PluginLog.add(pluginID, "☁︎ 用户取消了站点验证（\(host)）")
            }
            return outcome
        }
        inflight[key] = task
        let result = await task.value
        inflight.removeValue(forKey: key)
        return result
    }

    private func topPresenter() async -> UIViewController? {
        for attempt in 0..<4 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
            guard UIApplication.shared.applicationState == .active else { continue }
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
            let window = (activeScenes.isEmpty ? scenes : activeScenes)
                .flatMap(\.windows)
                .first(where: { $0.isKeyWindow })
                ?? activeScenes.first?.windows.first
            guard var top = window?.rootViewController else { continue }
            while let presented = top.presentedViewController, !presented.isBeingDismissed {
                top = presented
            }
            if top.isBeingPresented || top.isBeingDismissed || top is UIAlertController {
                continue
            }
            return top
        }
        return nil
    }

    private final class SheetDismissDelegate: NSObject, UIAdaptivePresentationControllerDelegate {
        private let onDismiss: @MainActor () -> Void
        init(onDismiss: @escaping @MainActor () -> Void) { self.onDismiss = onDismiss }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            Task { @MainActor in self.onDismiss() }
        }
    }

    private func presentSheet(
        pluginID: String,
        url: URL,
        allowedDomains: [String]
    ) async -> Outcome? {
        guard let presenter = await topPresenter() else { return nil }
        return await withCheckedContinuation { cont in
            var resumed = false
            var hostVC: UIHostingController<PluginVerifySheet>?

            @MainActor
            func finish(_ outcome: Outcome) {
                guard !resumed else { return }
                resumed = true
                let vc = hostVC
                hostVC = nil
                self.activeDismissDelegate = nil
                if let vc, vc.presentingViewController != nil, !vc.isBeingDismissed {
                    vc.dismiss(animated: true) {
                        cont.resume(returning: outcome)
                    }
                } else {
                    cont.resume(returning: outcome)
                }
            }

            let sheet = PluginVerifySheet(
                pluginID: pluginID,
                url: url,
                allowedDomains: allowedDomains,
                allowOAuthRedirects: false,
                autoCloseOnPass: true,
                managesDismiss: false,
                onComplete: { ok, ua, cookies in
                    finish(Outcome(ok: ok, ua: ua, cookies: cookies, userCancelled: !ok))
                }
            )
            let vc = UIHostingController(rootView: sheet)
            vc.modalPresentationStyle = .pageSheet
            if let sheetCtrl = vc.sheetPresentationController {
                sheetCtrl.detents = [.large()]
                sheetCtrl.prefersGrabberVisible = true
            }
            let delegate = SheetDismissDelegate {
                finish(Outcome(ok: false, userCancelled: true))
            }
            vc.presentationController?.delegate = delegate
            hostVC = vc
            self.activeDismissDelegate = delegate
            presenter.present(vc, animated: true)
        }
    }
}

@MainActor
final class PluginWebViewHandle {
    weak var webView: WKWebView?
}

/// Visible verification / login page for one plugin (its own isolated data store; same allow-list rule).
struct PluginVerifySheet: View {
    let pluginID: String
    let url: URL
    var allowedDomains: [String]? = nil
    var allowOAuthRedirects: Bool = false
    var autoCloseOnPass: Bool = false
    var managesDismiss: Bool = true
    var onComplete: (@MainActor (Bool, String?, [HTTPCookie]) -> Void)? = nil
    var onDone: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var status: String
    @State private var passed = false
    @State private var busy = false
    @State private var finished = false
    @State private var openedAt = Date()
    @State private var lastSnapshot: VerifySnapshot?
    @State private var webHandle = PluginWebViewHandle()

    init(
        pluginID: String,
        url: URL,
        allowedDomains: [String]? = nil,
        allowOAuthRedirects: Bool = false,
        autoCloseOnPass: Bool = false,
        managesDismiss: Bool = true,
        onComplete: (@MainActor (Bool, String?, [HTTPCookie]) -> Void)? = nil,
        onDone: @escaping () -> Void = {}
    ) {
        self.pluginID = pluginID
        self.url = url
        self.allowedDomains = allowedDomains
        self.allowOAuthRedirects = allowOAuthRedirects
        self.autoCloseOnPass = autoCloseOnPass
        self.managesDismiss = managesDismiss
        self.onComplete = onComplete
        self.onDone = onDone
        _status = State(initialValue: autoCloseOnPass
            ? "请在下方完成站点验证，通过后会自动返回；也可点右上角「完成」"
            : "请在下方完成登录或站点验证，完成后点右上角「完成」")
    }

    private var effectiveDomains: [String] {
        let storeDomains = (PluginStore.snapshot(pluginID)?.manifest.httpDomains ?? [])
            + (PluginStore.snapshot(pluginID)?.extraDomains ?? [])
        return (allowedDomains ?? []) + storeDomains
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 10) {
                    Group {
                        if busy {
                            DSSpinner(size: 16, tint: STVTheme.accent)
                        } else {
                            Image(systemName: passed ? "checkmark.seal.fill" : "shield.lefthalf.filled")
                                .foregroundStyle(passed ? STVTheme.ok : STVTheme.accentWarm)
                        }
                    }
                    .frame(width: 18, height: 18)
                    Text(status)
                        .dsFont(13, relativeTo: .footnote)
                        .foregroundStyle(STVTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(STVTheme.surface)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(STVTheme.hairline).frame(height: 0.5)
                }
                .accessibilityElement(children: .combine)

                PluginWebView(
                    pluginID: pluginID,
                    url: url,
                    allowedDomains: effectiveDomains,
                    allowOAuthRedirects: allowOAuthRedirects,
                    monitorChallenge: autoCloseOnPass,
                    handle: webHandle,
                    onSnapshot: { snap in handleSnapshot(snap) }
                )
                .ignoresSafeArea(edges: .bottom)
            }
            .navigationTitle(url.host ?? "验证")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        Task { await finish(force: true, snapshot: lastSnapshot) }
                    }
                    .disabled(busy)
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { cancel() }
                        .disabled(busy)
                }
            }
        }
        .onAppear {
            openedAt = Date()
            PluginLog.add(pluginID, "☁︎ 打开可见验证页 \(url.absoluteString)")
        }
        .onDisappear {
            if !finished {
                finished = true
                onComplete?(false, nil, [])
            }
        }
    }

    private func handleSnapshot(_ snap: VerifySnapshot) {
        lastSnapshot = snap
        guard autoCloseOnPass, !passed, !busy, !finished else { return }
        let host = URL(string: snap.href)?.host ?? url.host ?? ""
        guard !host.isEmpty, !PluginWebView.isChallengeHost(host) else { return }
        let verdict = CFDetect.verdict(
            title: snap.title,
            domChallenge: snap.domChallenge,
            cookies: snap.cookies,
            host: host,
            elapsed: Date().timeIntervalSince(openedAt)
        )
        guard verdict != .waiting else { return }
        Task { await finish(force: false, snapshot: snap) }
    }

    private func finish(force: Bool, snapshot: VerifySnapshot?) async {
        guard !finished, !busy else { return }
        busy = true
        status = force ? "正在同步验证状态…" : "验证通过，正在返回…"
        let liveUA = (try? await webHandle.webView?.evaluateJavaScript("navigator.userAgent")) as? String
        let ua = (liveUA?.isEmpty == false ? liveUA : nil) ?? snapshot?.ua
        let store = webHandle.webView?.configuration.websiteDataStore ?? PluginCF.configuration(pluginID).websiteDataStore
        let cookies = await store.httpCookieStore.allCookies()
        PluginCF.syncWebCookies(pluginID: pluginID, cookies: cookies, allowedDomains: effectiveDomains, ua: ua)
        passed = true
        status = force ? "已同步验证状态，正在返回…" : "验证通过，正在返回…"
        if !force {
            try? await Task.sleep(for: .milliseconds(300))
        }
        finished = true
        busy = false
        onComplete?(true, ua, cookies)
        onDone()
        if managesDismiss { dismiss() }
    }

    private func cancel() {
        guard !finished else { return }
        finished = true
        onComplete?(false, nil, [])
        if managesDismiss { dismiss() }
    }
}

struct PluginWebView: UIViewRepresentable {
    let pluginID: String
    let url: URL
    var allowedDomains: [String]? = nil
    var allowOAuthRedirects: Bool = false
    var monitorChallenge: Bool = false
    var handle: PluginWebViewHandle? = nil
    var onSnapshot: (@MainActor (VerifySnapshot) -> Void)? = nil

    static func isChallengeHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "challenges.cloudflare.com" || h.hasSuffix(".challenges.cloudflare.com")
    }

    func makeCoordinator() -> Coordinator {
        let domains = allowedDomains
            ?? ((PluginStore.snapshot(pluginID)?.manifest.httpDomains ?? []) + (PluginStore.snapshot(pluginID)?.extraDomains ?? []))
        return Coordinator(
            policy: DomainPolicy(domains),
            allowOAuthRedirects: allowOAuthRedirects,
            monitorChallenge: monitorChallenge,
            onSnapshot: onSnapshot
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView(frame: .zero, configuration: PluginCF.configuration(pluginID))
        w.navigationDelegate = context.coordinator
        w.uiDelegate = context.coordinator
        w.isOpaque = false
        w.backgroundColor = UIColor(STVTheme.bg)
        handle?.webView = w
        w.load(URLRequest(url: url))
        context.coordinator.start(w)
        return w
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        handle?.webView = uiView
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let policy: DomainPolicy
        let allowOAuthRedirects: Bool
        let monitorChallenge: Bool
        let onSnapshot: (@MainActor (VerifySnapshot) -> Void)?
        private weak var web: WKWebView?
        private var timer: Timer?
        private var finishedOnce = false
        private var probing = false

        private static let oauthSuffixes = [
            "qq.com", "weixin.qq.com", "wechat.com", "163.com", "126.net",
            "douyin.com", "bytedance.com", "snssdk.com", "kugou.com", "kuwo.cn",
            "bilibili.com", "weibo.com", "alipay.com", "geetest.com", "captcha.gtimg.com"
        ]
        private static let oauthPrefixes = ["passport.", "login.", "oauth.", "sso.", "graph.", "open.", "xui.", "ssl."]
        private static let appSchemes: Set<String> = ["weixin", "wtloginmqq", "mqq", "mqqapi", "snssdk1128", "bilibili"]

        init(
            policy: DomainPolicy,
            allowOAuthRedirects: Bool,
            monitorChallenge: Bool,
            onSnapshot: (@MainActor (VerifySnapshot) -> Void)?
        ) {
            self.policy = policy
            self.allowOAuthRedirects = allowOAuthRedirects
            self.monitorChallenge = monitorChallenge
            self.onSnapshot = onSnapshot
        }

        func start(_ wv: WKWebView) {
            web = wv
            guard monitorChallenge, onSnapshot != nil else { return }
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.probe() }
            }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
            web = nil
        }

        private func probe() {
            guard monitorChallenge, let onSnapshot, finishedOnce, !probing,
                  let wv = web, !wv.isLoading, wv.url?.host != nil else { return }
            probing = true
            Task { @MainActor [weak self, weak wv] in
                defer { self?.probing = false }
                guard let self, let wv, self.web === wv else { return }
                guard let snap = await CFSolver.shared.snapshot(wv) else { return }
                onSnapshot(snap)
            }
        }

        private func isOAuthHost(_ host: String) -> Bool {
            let h = host.lowercased()
            if Self.oauthSuffixes.contains(where: { h == $0 || h.hasSuffix(".\($0)") }) { return true }
            return Self.oauthPrefixes.contains(where: { h.hasPrefix($0) })
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finishedOnce = true
            probe()
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let u = action.request.url else { return .allow }
            let scheme = (u.scheme ?? "").lowercased()
            if scheme != "http" && scheme != "https" {
                if allowOAuthRedirects && Self.appSchemes.contains(scheme) {
                    UIApplication.shared.open(u, options: [:], completionHandler: nil)
                }
                return scheme == "about" ? .allow : .cancel
            }
            guard let host = u.host else { return .allow }
            if action.targetFrame?.isMainFrame == false { return .allow }
            if policy.allows(host) { return .allow }
            if PluginWebView.isChallengeHost(host) { return .allow }
            if allowOAuthRedirects && isOAuthHost(host) { return .allow }
            return .cancel
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil, let req = navigationAction.request.url {
                let scheme = (req.scheme ?? "").lowercased()
                if scheme == "http" || scheme == "https" {
                    webView.load(navigationAction.request)
                }
            }
            return nil
        }
    }
}
