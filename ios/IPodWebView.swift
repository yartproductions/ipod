import SwiftUI
import WebKit
import UIKit
import CoreHaptics
import AVFoundation
import MediaPlayer
import CoreMotion

// Root view of the native wrapper. Loads the hosted iPod page in a WKWebView and turns
// `window.webkit.messageHandlers.ipodHaptics.postMessage(...)` calls into Taptic Engine feedback.
// Only the top-level page from the trusted origin (hostedURL's scheme + host) can trigger haptics;
// messages from other origins or from embedded frames (e.g. the YouTube player) are ignored.
//
// Message body: either a plain kind string ("selection" | "confirm" | "success"), or an object
// { kind, intensity: 0–1, sharpness: 0–1, count } built from the iPod's Settings ▸ Haptic Strength / Feel.
struct IPodWebView: UIViewRepresentable {
    let hostedURL: URL

    func makeCoordinator() -> Coordinator { Coordinator(trustedURL: hostedURL) }

    /// Plain container that pins the web view to its edges with Auto Layout, so the page always gets the
    /// real window size (also mid-rotation), and tells the page to re-measure whenever the size changes.
    final class WebContainer: UIView {
        let webView: WKWebView
        private var lastSize: CGSize = .zero
        init(webView: WKWebView) {
            self.webView = webView
            super.init(frame: .zero)
            backgroundColor = .black
            webView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(webView)
            NSLayoutConstraint.activate([
                webView.leadingAnchor.constraint(equalTo: leadingAnchor),
                webView.trailingAnchor.constraint(equalTo: trailingAnchor),
                webView.topAnchor.constraint(equalTo: topAnchor),
                webView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != lastSize, bounds.width > 0, bounds.height > 0 else { return }
            lastSize = bounds.size
            webView.setNeedsLayout(); webView.layoutIfNeeded()
            // WebKit can report the old viewport for a moment after rotating; ask the page to fit again.
            webView.evaluateJavaScript("window.ipodRefit && window.ipodRefit()", completionHandler: nil)
        }
    }

    func makeUIView(context: Context) -> WebContainer {
        let controller = WKUserContentController()
        controller.add(context.coordinator, name: Coordinator.handlerName)
        controller.add(context.coordinator, name: Coordinator.batteryHandlerName)
        controller.add(context.coordinator, name: Coordinator.audioRouteHandlerName)
        controller.add(context.coordinator, name: Coordinator.alarmHandlerName)
        controller.add(context.coordinator, name: Coordinator.volumeHandlerName)
        controller.add(context.coordinator, name: Coordinator.shareFileHandlerName)
        controller.add(context.coordinator, name: Coordinator.keepAwakeHandlerName)
        controller.add(context.coordinator, name: Coordinator.shakeHandlerName)
        controller.add(context.coordinator, name: Coordinator.tiltHandlerName)
        controller.add(context.coordinator, name: Coordinator.nowPlayingHandlerName)
        // native song store + player: these reply to the page (postMessage returns a promise)
        controller.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: Coordinator.storeHandlerName)
        controller.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: Coordinator.playerHandlerName)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .black
        webView.scrollView.backgroundColor = .black
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never   // the page handles safe areas itself
        webView.allowsBackForwardNavigationGestures = false
        #if DEBUG
        if #available(iOS 16.4, *) { webView.isInspectable = true }   // Safari ▸ Develop for on-device debugging
        #endif
        webView.uiDelegate = context.coordinator
        webView.navigationDelegate = context.coordinator
        context.coordinator.monitorDevice(in: webView)
        webView.load(URLRequest(url: hostedURL, cachePolicy: .reloadRevalidatingCacheData))   // always pick up the latest site
        return WebContainer(webView: webView)
    }

    func updateUIView(_ uiView: WebContainer, context: Context) {}

    static func dismantleUIView(_ container: WebContainer, coordinator: Coordinator) {
        let uiView = container.webView
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.handlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.batteryHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.audioRouteHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.alarmHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.volumeHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.shareFileHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.keepAwakeHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.shakeHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.tiltHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.nowPlayingHandlerName)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.storeHandlerName, contentWorld: .page)
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: Coordinator.playerHandlerName, contentWorld: .page)
        coordinator.setTilt(false)
        coordinator.stopMonitoringDevice()
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKScriptMessageHandlerWithReply, WKUIDelegate, WKNavigationDelegate {
        /// If the page's process is killed (usually for memory), the screen would stay dark: bring it back.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            NSLog("IPod: web content process ended, reloading")
            IPodCrashLog.shared.log("PAGE DIED (web content process ended, usually memory) — reloading")
            IPodCrashLog.shared.write(name: "page-died", text: "The page inside the app stopped (the screen would have gone dark). It was reloaded.\nUsually this is memory. See activity.log for what was happening.")
            webView.reload()
        }

        /// The page couldn't load (no internet, a blocked site, Screen Time limits…): say why and offer Retry instead of a white screen.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { showLoadError(webView, error) }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { showLoadError(webView, error) }
        private func showLoadError(_ webView: WKWebView, _ error: Error) {
            let e = error as NSError
            if e.code == NSURLErrorCancelled { return }
            IPodCrashLog.shared.log("PAGE LOAD FAILED: \(e.domain) \(e.code) \(e.localizedDescription)")
            let why = e.localizedDescription.replacingOccurrences(of: "<", with: "&lt;")
            let html = """
            <html><head><meta name="viewport" content="width=device-width,initial-scale=1"><style>
            body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;background:#1b1d21;color:#eee;font:16px -apple-system,sans-serif;text-align:center}
            div{padding:28px;max-width:320px}b{display:block;font-size:20px;margin-bottom:8px}small{display:block;opacity:.6;margin:10px 0 22px}
            a{display:inline-block;padding:12px 28px;border-radius:22px;background:#2b7fde;color:#fff;text-decoration:none;font-weight:600}
            </style></head><body><div><b>iPod couldn't load</b>\(why)<small>Check Wi-Fi or mobile data. If Screen Time limits websites on this phone, allow yartproductions.github.io. (\(e.code))</small>
            <a href="\(homeURL.absoluteString)">Retry</a></div></body></html>
            """
            webView.loadHTMLString(html, baseURL: nil)
        }

        static let handlerName = "ipodHaptics"
        static let batteryHandlerName = "ipodBattery"
        static let audioRouteHandlerName = "ipodAudioRoute"
        static let alarmHandlerName = "ipodAlarm"
        static let volumeHandlerName = "ipodVolume"
        static let shareFileHandlerName = "ipodShareFile"
        static let keepAwakeHandlerName = "ipodKeepAwake"
        static let shakeHandlerName = "ipodShake"
        static let tiltHandlerName = "ipodTilt"
        static let nowPlayingHandlerName = "ipodNowPlaying"
        static let storeHandlerName = "ipodStore"
        static let playerHandlerName = "ipodPlayer"

        /// Song store and native player. Each call answers the page's promise with a result or an error.
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage,
                                   replyHandler: @escaping (Any?, String?) -> Void) {
            guard isTrusted(message), let body = message.body as? [String: Any], let op = body["op"] as? String else {
                replyHandler(nil, "denied"); return
            }
            if message.name == Self.storeHandlerName { handleStore(op, body, replyHandler) }
            else if message.name == Self.playerHandlerName { handlePlayer(op, body, replyHandler) }
            else { replyHandler(nil, "unknown") }
        }

        private func handleStore(_ op: String, _ b: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
            let store = IPodMusicStore.shared
            let id = b["id"] as? String ?? ""
            do {
                switch op {
                case "inventory": reply(store.inventory(), nil)
                case "begin":
                    try store.begin(id: id, ext: b["ext"] as? String ?? "mp3",
                                    size: (b["size"] as? NSNumber)?.intValue ?? -1, sha: b["sha"] as? String ?? "")
                    reply(true, nil)
                case "chunk": try store.chunk(id: id, base64: b["data"] as? String ?? ""); reply(true, nil)
                case "end": reply(try store.end(id: id), nil)
                case "verify":
                    let size = (b["size"] as? NSNumber)?.intValue ?? -1, sha = b["sha"] as? String ?? ""
                    Task { let r = await store.verify(id: id, size: size, sha: sha); await MainActor.run { reply(r, nil) } }
                case "read":
                    let r = store.read(id: id, offset: (b["offset"] as? NSNumber)?.intValue ?? 0, length: (b["length"] as? NSNumber)?.intValue ?? 0)
                    reply(r, r == nil ? "unreadable" : nil)
                case "art":
                    let ok = store.saveArt(id: id, dataURL: b["data"] as? String ?? "")
                    if ok { IPodPlayer.shared.artworkChanged(for: id) }
                    reply(ok, nil)
                case "delete": store.delete(id: id); reply(true, nil)
                case "exportZip": exportZip(b, reply)
                case "analyze":
                    guard let url = store.fileURL(for: id) else { reply(nil, "missing"); return }
                    DispatchQueue.global(qos: .utility).async {
                        let r = IPodMood.analyze(url)
                        DispatchQueue.main.async { reply(r, r == nil ? "unreadable" : nil) }
                    }
                case "place": IPodPlace.shared.look(reply)
                case "icon":
                    let name = (b["name"] as? String).flatMap { $0.isEmpty || $0 == "Classic" ? nil : "AppIcon-" + $0 }
                    guard UIApplication.shared.supportsAlternateIcons else { reply(nil, "Alternate icons aren't supported here."); return }
                    UIApplication.shared.setAlternateIconName(name) { err in
                        DispatchQueue.main.async { reply(err == nil, err?.localizedDescription) }
                    }
                case "secretGet": reply(IPodSecrets.get(b["key"] as? String ?? "") ?? "", nil)
                case "secretSet": IPodSecrets.set(b["key"] as? String ?? "", b["value"] as? String); reply(true, nil)
                case "video":
                    guard let s = b["url"] as? String, let url = URL(string: s), url.scheme == "https" || url.scheme == "http",
                          let root = deviceWebView?.window?.rootViewController else { reply(nil, "bad url"); return }
                    var top = root; while let p = top.presentedViewController { top = p }
                    let headers = (b["headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
                    IPodVideo.shared.play(url: url, headers: headers, title: b["title"] as? String ?? "", start: (b["start"] as? NSNumber)?.doubleValue ?? 0,
                                          from: top) { result in reply(result, nil) }
                case "torbox": IPodTorBox.call(b, reply)
                case "locConfig": IPodLocShare.shared.configure(b, reply)
                case "locStatus": reply(IPodLocShare.shared.status(), nil)
                case "torboxKey":
                    if let k = b["set"] as? String { IPodSecrets.set(IPodTorBox.keyName, k.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    reply(IPodTorBox.hasKey, nil)
                case "clap":
                    IPodClap.shared.onDoubleClap = { [weak self] in
                        self?.deviceWebView?.evaluateJavaScript("window.ipodClap && window.ipodClap()", completionHandler: nil) }
                    if let on = b["on"] as? Bool { IPodClap.shared.set(on) { reply($0, nil) } } else { reply(IPodClap.shared.enabled, nil) }
                case "lockArt":
                    if let st = b["style"] as? String, ["vinyl", "pan", "living"].contains(st) {
                        UserDefaults.standard.set(st, forKey: "ipod.lockArt"); IPodPlayer.shared.lockArtChanged()
                    }
                    reply(UserDefaults.standard.string(forKey: "ipod.lockArt") ?? "pan", nil)
                case "livingPrefs":
                    var d = UserDefaults.standard.dictionary(forKey: "ipod.living") ?? [:]
                    if let set = b["set"] as? [String: Any] {
                        for (k, v) in set where ["motion", "depth", "beat", "particles", "light"].contains(k) { d[k] = v }
                        UserDefaults.standard.set(d, forKey: "ipod.living"); IPodPlayer.shared.lockArtChanged()
                    }
                    reply(d, nil)
                case "iconGet":
                    reply((UIApplication.shared.alternateIconName ?? "AppIcon-Classic").replacingOccurrences(of: "AppIcon-", with: ""), nil)
                case "log":
                    IPodCrashLog.shared.log("page: " + String((b["text"] as? String ?? "").prefix(2000)))
                    if b["error"] as? Bool == true { IPodCrashLog.shared.write(name: "page-error", text: b["text"] as? String ?? "") }
                    reply(true, nil)
                case "expiry":
                    if let d = IPodExpiry.date { reply(["at": d.timeIntervalSince1970 * 1000], nil) } else { reply(["at": 0], nil) }
                case "shareExport":
                    let url = Self.exportURL(b["name"] as? String)
                    guard FileManager.default.fileExists(atPath: url.path) else { reply(nil, "The ZIP is gone. Prepare it again."); return }
                    presentShare(url); reply(true, nil)
                default: reply(nil, "unknown")
                }
            } catch { reply(nil, "\(error)") }
        }

        private func handlePlayer(_ op: String, _ b: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
            let player = IPodPlayer.shared
            func tracks() -> [IPodTrack] {
                ((b["tracks"] as? [[String: Any]]) ?? []).map {
                    IPodTrack(id: $0["id"] as? String ?? "", title: $0["title"] as? String ?? "",
                              artist: $0["artist"] as? String ?? "", album: $0["album"] as? String ?? "",
                              track: ($0["track"] as? NSNumber)?.intValue ?? 0,
                              local: ($0["web"] as? Bool) != true)
                }
            }
            let index = (b["index"] as? NSNumber)?.intValue ?? 0
            switch op {
            case "load": player.load(tracks(), index: index, at: (b["t"] as? NSNumber)?.doubleValue ?? 0, play: b["play"] as? Bool ?? false)
            case "requeue": player.requeue(tracks(), index: index)
            case "jump": player.jump(to: index, play: b["play"] as? Bool ?? true)
            case "play": player.play()
            case "pause": player.pause()
            case "toggle": player.toggle()
            case "seek": player.seek(to: (b["t"] as? NSNumber)?.doubleValue ?? 0)
            case "next": player.next()
            case "prev": player.previous()
            case "stop": player.stop()
            case "config":
                if let c = b["crossfade"] as? NSNumber { player.crossfade = c.doubleValue }
                if let r = b["repeat"] as? String { player.repeatMode = r }
                if let s = b["stopAfterCurrent"] as? Bool { player.stopAfterCurrent = s }
                if let s = b["smart"] as? Bool { player.smart = s }
                if b["eq"] != nil { player.setEQ((b["eq"] as? [NSNumber])?.map { $0.doubleValue }) }
            case "state": break
            default: reply(nil, "unknown"); return
            }
            reply(player.state(), nil)
        }
        /// Screen Glare: how the phone is tilted, sent to the page ~20 times a second while it asks for it.
        private let motion = CMMotionManager()
        func setTilt(_ on: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !on { self.motion.stopDeviceMotionUpdates(); return }
                guard self.motion.isDeviceMotionAvailable, !self.motion.isDeviceMotionActive else { return }
                self.motion.deviceMotionUpdateInterval = 1.0 / 20.0
                self.motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
                    guard let g = data?.gravity, let web = self?.deviceWebView else { return }
                    let js = String(format: "window.ipodTilt&&window.ipodTilt(%.3f,%.3f)", g.x, g.y)
                    web.evaluateJavaScript(js, completionHandler: nil)
                }
            }
        }
        /// Shake to Shuffle is on in the iPod's settings.
        private var shakeEnabled = false
        /// A nearly invisible system volume view: lets the click wheel set the real iPhone volume
        /// and hides the iOS volume pop-up, so the iPod's own volume bar shows instead.
        private let volumeView = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 10, height: 10))
        private var volumeObservation: NSKeyValueObservation?
        private weak var deviceWebView: WKWebView?
        private var previousBatteryMonitoring = false

        private let trustedScheme: String
        private let trustedHost: String
        private let trustedPort: Int
        private let homeURL: URL
        private let player = HapticPlayer()

        init(trustedURL: URL) {
            homeURL = trustedURL
            trustedScheme = (trustedURL.scheme ?? "https").lowercased()
            trustedHost = (trustedURL.host ?? "").lowercased()
            trustedPort = trustedURL.port ?? (trustedScheme == "https" ? 443 : 80)
        }

        func monitorDevice(in webView: WKWebView) {
            deviceWebView = webView
            // the native player reports what it's doing to the page (which song, position, playing)
            IPodPlayer.shared.onState = { [weak webView] state in
                guard let webView, let data = try? JSONSerialization.data(withJSONObject: state),
                      let json = String(data: data, encoding: .utf8) else { return }
                webView.evaluateJavaScript("window.ipodNativeState && window.ipodNativeState(\(json))", completionHandler: nil)
            }
            previousBatteryMonitoring = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            for name in [UIDevice.batteryLevelDidChangeNotification,
                         UIDevice.batteryStateDidChangeNotification,
                         UIApplication.didBecomeActiveNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(batteryChanged(_:)),
                                                       name: name, object: nil)
            }
            volumeView.alpha = 0.01
            volumeView.isUserInteractionEnabled = false
            webView.addSubview(volumeView)
            volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] session, _ in
                DispatchQueue.main.async { self?.sendVolume(session.outputVolume) }
            }
            NotificationCenter.default.addObserver(self, selector: #selector(wakeRequested(_:)), name: .ipodWakeUp, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(deviceShaken(_:)), name: .ipodDeviceShaken, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(remoteCommand(_:)), name: .ipodRemote, object: nil)
            if IPodAlarm.shared.pendingWake { deliverWake(attempt: 0) }   // launched by tapping the alarm
            for name in [AVAudioSession.routeChangeNotification, UIApplication.didBecomeActiveNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChanged(_:)),
                                                       name: name, object: nil)
            }
        }

        @objc private func wakeRequested(_ note: Notification) { deliverWake(attempt: 0) }

        /// A tap on the CarPlay widget or Live Activity (next, previous, play/pause, play an album).
        @objc private func remoteCommand(_ note: Notification) {
            let cmd = (note.userInfo?["cmd"] as? String) ?? ""
            let arg = (note.userInfo?["arg"] as? Int) ?? 0
            guard ["next", "prev", "toggle", "album"].contains(cmd) else { return }
            // the native player handles these itself, even while the page is asleep in the background
            if cmd != "album", IPodPlayer.shared.currentTrack != nil {
                DispatchQueue.main.async {
                    switch cmd {
                    case "next": IPodPlayer.shared.next()
                    case "prev": IPodPlayer.shared.previous()
                    default: IPodPlayer.shared.toggle()
                    }
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                self?.deviceWebView?.evaluateJavaScript("window.ipodRemote && window.ipodRemote('\(cmd)', \(arg))", completionHandler: nil)
            }
        }

        /// iOS's shake gesture (same as shake-to-undo): no motion permission needed.
        @objc private func deviceShaken(_ note: Notification) {
            guard shakeEnabled else { return }
            deviceWebView?.evaluateJavaScript("window.ipodShake && window.ipodShake()", completionHandler: nil)
        }

        /// Export Music: one ZIP of every song, streamed from disk on a background queue, then the share sheet.
        static func exportURL(_ raw: String?) -> URL {
            let name = (raw ?? "iPod Music.zip").replacingOccurrences(of: "/", with: "-")
            return FileManager.default.temporaryDirectory.appendingPathComponent(name.hasSuffix(".zip") ? name : name + ".zip")
        }

        private func exportZip(_ b: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
            let store = IPodMusicStore.shared
            var entries: [MusicZip.Entry] = []
            for item in b["entries"] as? [[String: Any]] ?? [] {
                guard let path = item["path"] as? String else { continue }
                if let id = item["id"] as? String {
                    guard let file = store.fileURL(for: id) else { reply(nil, "A song file is missing (\(path))."); return }
                    entries.append(.init(path: path, file: file, data: nil, tags: MusicTags(item["tags"] as? [String: Any])))
                } else if let s = item["data"] as? String, let data = Data(base64Encoded: s) {
                    entries.append(.init(path: path, file: nil, data: data))
                }
            }
            let url = Self.exportURL(b["name"] as? String)
            // Old exports take as much space as the library itself: clear them first.
            let tmp = FileManager.default.temporaryDirectory
            for old in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
            where old.lastPathComponent.hasPrefix("iPod Music") && old.pathExtension == "zip" { try? FileManager.default.removeItem(at: old) }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var last = Date.distantPast
                do {
                    try MusicZip.write(entries, to: url) { done, total in
                        guard done == total || Date().timeIntervalSince(last) > 0.3 else { return }
                        last = Date()
                        DispatchQueue.main.async {
                            self?.deviceWebView?.evaluateJavaScript("window.ipodExportProgress && window.ipodExportProgress(\(done),\(total))", completionHandler: nil)
                        }
                    }
                    DispatchQueue.main.async { self?.presentShare(url); reply(true, nil) }
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    DispatchQueue.main.async { reply(nil, error.localizedDescription) }
                }
            }
        }

        private func presentShare(_ url: URL) {
            DispatchQueue.main.async {
                guard let webView = self.deviceWebView,
                      let root = webView.window?.rootViewController else { return }
                var top = root
                while let presented = top.presentedViewController { top = presented }
                let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                sheet.popoverPresentationController?.sourceView = webView
                sheet.popoverPresentationController?.sourceRect = CGRect(x: webView.bounds.midX, y: webView.bounds.midY, width: 1, height: 1)
                top.present(sheet, animated: true)
            }
        }

        /// Backup & Restore: hand the backup file to the share sheet (Save to Files, AirDrop, …).
        private func shareFile(named name: String, contents: String) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            do { try contents.data(using: .utf8)?.write(to: url, options: .atomic) } catch { return }
            presentShare(url)
        }

        private func sendVolume(_ value: Float) {
            deviceWebView?.evaluateJavaScript("window.ipodSystemVolume && window.ipodSystemVolume(\(value))", completionHandler: nil)
        }

        private func setSystemVolume(_ value: Float) {
            let v = min(max(value, 0), 1)
            guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
            DispatchQueue.main.async { slider.setValue(v, animated: false); slider.sendActions(for: .valueChanged) }
        }

        /// Calls the page's `ipodWakeUp()`, retrying while the page is still loading.
        private func deliverWake(attempt: Int) {
            guard let webView = deviceWebView, attempt < 40 else { return }
            webView.evaluateJavaScript("window.ipodWakeUp && window.ipodWakeUp() ? 1 : 0") { [weak self] result, _ in
                if (result as? NSNumber)?.intValue == 1 { _ = IPodAlarm.shared.takePendingWake(); return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self?.deliverWake(attempt: attempt + 1) }
            }
        }

        func stopMonitoringDevice() {
            UIApplication.shared.isIdleTimerDisabled = false
            volumeObservation?.invalidate(); volumeObservation = nil
            volumeView.removeFromSuperview()
            NotificationCenter.default.removeObserver(self)
            UIDevice.current.isBatteryMonitoringEnabled = previousBatteryMonitoring
            deviceWebView = nil
        }

        @objc private func batteryChanged(_ notification: Notification) {
            sendBattery()
        }

        private func sendBattery() {
            let device = UIDevice.current
            let level = device.batteryLevel
            let charging = device.batteryState == .charging || device.batteryState == .full
            let script = """
                const port = location.port || (location.protocol === 'https:' ? '443' : '80');
                if (location.protocol === scheme + ':' && location.hostname === host && port === expectedPort) {
                    window.ipodSetBattery?.(level, charging);
                }
                """
            deviceWebView?.callAsyncJavaScript(script, arguments: [
                "level": Double(level), "charging": charging, "scheme": trustedScheme,
                "host": trustedHost, "expectedPort": String(trustedPort)
            ], in: nil, in: .page, completionHandler: nil)
        }

        @objc private func audioRouteChanged(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in self?.sendAudioRoute() }
        }

        private func sendAudioRoute() {
            let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            let isCarPlay = outputs.contains { $0.portType == .carAudio }
            // Wired EarPods report as headphones (Lightning / 3.5 mm adapter) or USB audio (USB-C).
            let wiredPorts: [AVAudioSession.Port] = [.headphones, .usbAudio]
            let bluetoothPorts: [AVAudioSession.Port] = [.bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
            let headphones = outputs.contains { wiredPorts.contains($0.portType) } ? "wired"
                : outputs.contains { bluetoothPorts.contains($0.portType) } ? "bluetooth" : ""
            let script = """
                const port = location.port || (location.protocol === 'https:' ? '443' : '80');
                if (location.protocol === scheme + ':' && location.hostname === host && port === expectedPort) {
                    window.ipodSetCarPlayRoute?.(isCarPlay);
                    window.ipodSetHeadphones?.(headphones);
                }
                """
            deviceWebView?.callAsyncJavaScript(script, arguments: [
                "isCarPlay": isCarPlay, "headphones": headphones, "scheme": trustedScheme,
                "host": trustedHost, "expectedPort": String(trustedPort)
            ], in: nil, in: .page, completionHandler: nil)
        }

        /// True only for the main frame of the hosted page's own origin.
        func isTrusted(_ message: WKScriptMessage) -> Bool {
            guard message.frameInfo.isMainFrame else { return false }
            return isTrusted(origin: message.frameInfo.securityOrigin)
        }

        // Shake to Shuffle: let the iPod page read the motion sensors without a web prompt
        // (WKWebView otherwise denies DeviceMotionEvent.requestPermission()).
        func webView(_ webView: WKWebView, requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            decisionHandler(isTrusted(origin: origin) ? .grant : .deny)
        }

        func isTrusted(origin: WKSecurityOrigin) -> Bool {
            let port = origin.port == 0 ? (origin.protocol == "https" ? 443 : 80) : origin.port
            return origin.protocol.lowercased() == trustedScheme
                && origin.host.lowercased() == trustedHost
                && port == trustedPort
        }

        func userContentController(_ userContentController: WKUserContentController,
                                   didReceive message: WKScriptMessage) {
            guard isTrusted(message) else { return }
            if message.name == Self.batteryHandlerName {
                sendBattery()
                return
            }
            if message.name == Self.audioRouteHandlerName {
                sendAudioRoute()
                return
            }
            if message.name == Self.nowPlayingHandlerName {
                // CarPlay widget + Live Activity
                guard let d = message.body as? [String: Any] else { return }
                Task { @MainActor in IPodLive.shared.update(from: d) }
                return
            }
            if message.name == Self.tiltHandlerName {
                setTilt(((message.body as? [String: Any])?["on"] as? Bool) ?? false)
                return
            }
            if message.name == Self.shakeHandlerName {
                shakeEnabled = ((message.body as? [String: Any])?["on"] as? Bool) ?? false
                return
            }
            if message.name == Self.keepAwakeHandlerName {
                // Hold switch: keep the iPhone's screen from dimming and auto-locking while it's on.
                let on = ((message.body as? [String: Any])?["on"] as? Bool) ?? false
                DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = on }
                return
            }
            if message.name == Self.shareFileHandlerName {
                guard let d = message.body as? [String: Any], let text = d["text"] as? String else { return }
                let raw = (d["name"] as? String) ?? "iPod Backup.json"
                let name = raw.replacingOccurrences(of: "/", with: "-")
                shareFile(named: name, contents: text)
                return
            }
            if message.name == Self.volumeHandlerName {
                let d = message.body as? [String: Any] ?? [:]
                if let v = (d["set"] as? NSNumber)?.floatValue { setSystemVolume(v) }
                else { sendVolume(AVAudioSession.sharedInstance().outputVolume) }
                return
            }
            if message.name == Self.alarmHandlerName {
                guard let d = message.body as? [String: Any] else { return }
                if (d["action"] as? String) == "night" {
                    IPodAlarm.shared.nightMode = (d["on"] as? Bool) ?? false
                    return
                }
                if (d["action"] as? String) == "schedule" {
                    IPodAlarm.shared.schedule(hour: (d["hour"] as? NSNumber)?.intValue ?? 7,
                                              minute: (d["minute"] as? NSNumber)?.intValue ?? 0,
                                              repeats: (d["repeat"] as? Bool) ?? true,
                                              label: (d["label"] as? String) ?? "your music")
                } else {
                    IPodAlarm.shared.cancel()
                }
                return
            }
            guard message.name == Self.handlerName else { return }

            var kind = "selection"
            var intensity: Float?
            var sharpness: Float?
            var count = 1
            if let s = message.body as? String {
                kind = s
            } else if let d = message.body as? [String: Any] {
                kind = d["kind"] as? String ?? kind
                intensity = (d["intensity"] as? NSNumber)?.floatValue
                sharpness = (d["sharpness"] as? NSNumber)?.floatValue
                count = (d["count"] as? NSNumber)?.intValue ?? count
            } else { return }

            // Defaults for plain-string messages from older versions of the page.
            let defaults: (Float, Float, Int) = {
                switch kind {
                case "confirm": return (1.0, 0.6, 1)
                case "success": return (1.0, 0.8, 2)
                default:        return (0.85, 0.9, 1)
                }
            }()
            let i = min(max(intensity ?? defaults.0, 0), 1)
            let s = min(max(sharpness ?? defaults.1, 0), 1)
            let n = min(max(count, 1), 4)
            DispatchQueue.main.async { self.player.play(intensity: i, sharpness: s, count: n) }
        }
    }
}

/// Plays short transient taps on the Taptic Engine with a given intensity and sharpness.
/// Uses Core Haptics where available (stronger and more tunable than UISelectionFeedbackGenerator),
/// and falls back to UIImpactFeedbackGenerator otherwise.
final class HapticPlayer {
    private var engine: CHHapticEngine?
    private var engineRunning = false
    private let fallback = UIImpactFeedbackGenerator(style: .rigid)

    init() {
        fallback.prepare()
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics,
              let engine = try? CHHapticEngine() else { return }
        engine.playsHapticsOnly = true            // don't interfere with music playback
        engine.isAutoShutdownEnabled = true       // save battery when the wheel is idle
        engine.stoppedHandler = { [weak self] _ in self?.engineRunning = false }
        engine.resetHandler = { [weak self] in
            self?.engineRunning = false
            self?.startEngine()
        }
        self.engine = engine
        startEngine()
    }

    private func startEngine() {
        guard let engine, !engineRunning else { return }
        do { try engine.start(); engineRunning = true } catch { engineRunning = false }
    }

    func play(intensity: Float, sharpness: Float, count: Int, gap: TimeInterval = 0.08) {
        guard let engine else { playFallback(intensity: intensity, count: count, gap: gap); return }
        startEngine()
        let events = (0..<count).map { n in
            CHHapticEvent(eventType: .hapticTransient,
                          parameters: [CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                                       CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness)],
                          relativeTime: gap * Double(n))
        }
        do {
            let pattern = try CHHapticPattern(events: events, parameters: [])
            try engine.makePlayer(with: pattern).start(atTime: CHHapticTimeImmediate)
        } catch {
            engineRunning = false
            playFallback(intensity: intensity, count: count, gap: gap)
        }
    }

    private func playFallback(intensity: Float, count: Int, gap: TimeInterval) {
        for n in 0..<count {
            DispatchQueue.main.asyncAfter(deadline: .now() + gap * Double(n)) {
                self.fallback.impactOccurred(intensity: CGFloat(intensity))
                self.fallback.prepare()
            }
        }
    }
}

extension Notification.Name {
    /// Posted by the window when the iPhone is shaken (Shake to Shuffle).
    static let ipodDeviceShaken = Notification.Name("ipodDeviceShaken")
}

extension UIWindow {
    // Shakes travel up the responder chain to the window: hand them to the iPod.
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake { NotificationCenter.default.post(name: .ipodDeviceShaken, object: nil) }
        super.motionEnded(motion, with: event)
    }
}
