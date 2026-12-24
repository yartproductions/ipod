import Foundation
import AVFoundation
import Accelerate
import CoreLocation
import MapKit
import UserNotifications
import MediaPlayer
import UIKit
import CoreImage
import Vision
import MetricKit
import Security
import AVKit

// MARK: - Expiry reminder

/// Apps installed from Xcode with a free Apple account stop opening when their provisioning profile
/// expires (7 days). The profile ships inside the app, so the app can read its own deadline and warn ahead.
enum IPodExpiry {
    static var date: Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url),
              let start = raw.range(of: Data("<?xml".utf8)),
              let end = raw.range(of: Data("</plist>".utf8), in: start.lowerBound..<raw.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: raw[start.lowerBound..<end.upperBound], format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    /// Notifications a day and a few hours before the app stops opening. Safe to call on every launch.
    static func schedule() {
        guard let exp = date else { return }
        let center = UNUserNotificationCenter.current()
        let ids = ["ipod.expiry.day", "ipod.expiry.hours", "ipod.expiry.now"]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let when = DateFormatter.localizedString(from: exp, dateStyle: .none, timeStyle: .short)
            let plan: [(String, TimeInterval, String, String)] = [
                (ids[0], 24 * 3600, "iPod needs a rebuild tomorrow", "It stops opening at \(when) tomorrow. Plug into the Mac and press Run in Xcode."),
                (ids[1], 3 * 3600, "iPod stops opening in 3 hours", "Plug into the Mac and press Run in Xcode before \(when)."),
                (ids[2], 0, "iPod has expired", "Plug into the Mac and press Run in Xcode to get it back. Your music is safe."),
            ]
            for (id, before, title, body) in plan {
                let fire = exp.addingTimeInterval(-before)
                guard fire > Date().addingTimeInterval(60) else { continue }
                let c = UNMutableNotificationContent()
                c.title = title; c.body = body; c.sound = .default
                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
                center.add(UNNotificationRequest(identifier: id, content: c,
                                                 trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)))
            }
        }
    }
}

// MARK: - Mood analysis

/// Listens to ~40 s from the middle of a song file and measures loudness, tempo and brightness.
/// The page turns these into moods relative to the rest of the library.
enum IPodMood {
    static func analyze(_ url: URL) -> [String: Any]? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let rate = file.processingFormat.sampleRate, total = file.length
        guard rate > 0, total > Int64(rate * 4) else { return nil }
        if Thread.isMainThread { return nil }   // decoding takes a moment: callers run this off the main thread
        let want = AVAudioFrameCount(min(Double(total), rate * 40))
        let start = max(Int64(0), min(total - Int64(want), Int64(Double(total) * 0.3)))
        file.framePosition = start
        guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: want),
              (try? file.read(into: buf, frameCount: want)) != nil,
              let ch = buf.floatChannelData, buf.frameLength > 0 else { return nil }
        let n = Int(buf.frameLength), chans = Int(buf.format.channelCount)
        guard n >= 4096, chans > 0 else { return nil }   // a short or unreadable read: skip the song, never crash

        // mono mix
        var mono = [Float](repeating: 0, count: n)
        var scale = 1 / Float(max(chans, 1))
        mono.withUnsafeMutableBufferPointer { m in
            guard let p = m.baseAddress else { return }
            for c in 0..<chans { vDSP_vadd(p, 1, ch[c], 1, p, 1, vDSP_Length(n)) }
            vDSP_vsmul(p, 1, &scale, p, 1, vDSP_Length(n))
        }

        var rms: Float = 0; vDSP_rmsqv(mono, 1, &rms, vDSP_Length(n))

        // brightness: zero-crossing rate per second
        var zc = 0
        for i in 1..<n where (mono[i - 1] < 0) != (mono[i] < 0) { zc += 1 }
        let zcr = Double(zc) / (Double(n) / rate)

        // tempo: autocorrelation of the onset (energy rise) envelope
        let hop = 512, frames = n / hop
        var env = [Float](repeating: 0, count: frames)
        mono.withUnsafeBufferPointer { m in
            guard let p = m.baseAddress else { return }
            for f in 0..<frames { var e: Float = 0; vDSP_rmsqv(p + f * hop, 1, &e, vDSP_Length(min(1024, n - f * hop))); env[f] = e }
        }
        var onset = [Float](repeating: 0, count: frames)
        for f in 1..<frames { onset[f] = max(0, env[f] - env[f - 1]) }
        let fps = rate / Double(hop)
        var best = 0.0, bestLag = 0
        let lo = Int(fps * 60 / 180), hi = min(frames - 1, Int(fps * 60 / 70))
        if hi > lo {
            for lag in lo...hi {
                var s: Float = 0
                onset.withUnsafeBufferPointer { o in
                    guard let p = o.baseAddress else { return }
                    vDSP_dotpr(p, 1, p + lag, 1, &s, vDSP_Length(frames - lag))
                }
                let w = Double(s) / Double(frames - lag)
                if w > best { best = w; bestLag = lag }
            }
        }
        let bpm = bestLag > 0 ? 60 * fps / Double(bestLag) : 0
        // how much the loudness moves (punchy vs. smooth)
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(env, 1, nil, 1, &mean, &sd, vDSP_Length(frames))
        return ["rms": Double(rms), "zcr": zcr, "bpm": bpm, "punch": mean > 0 ? Double(sd / mean) : 0]
    }
}

// MARK: - Where you are: scenic places and moving

/// One quick look at where the iPhone is: whether a park, beach, marina or similar is close by, and how fast
/// you're moving. Only asked for when you use Moments.
final class IPodPlace: NSObject, CLLocationManagerDelegate {
    static let shared = IPodPlace()
    private let manager = CLLocationManager()
    private var waiting: [(Result<CLLocation, Error>) -> Void] = []

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    func look(_ reply: @escaping ([String: Any]?, String?) -> Void) {
        locate { result in
            guard case .success(let loc) = result else { reply(nil, "location"); return }
            let speed = max(0, loc.speed)
            let req = MKLocalPointsOfInterestRequest(center: loc.coordinate, radius: 600)
            req.pointOfInterestFilter = MKPointOfInterestFilter(including: [.park, .beach, .nationalPark, .marina, .campground, .zoo])
            MKLocalSearch(request: req).start { res, _ in
                let near = res?.mapItems.first
                let kind: String
                switch near?.pointOfInterestCategory {
                case .some(.beach), .some(.marina): kind = "water"
                case .some(.park), .some(.nationalPark), .some(.campground), .some(.zoo): kind = "nature"
                default: kind = ""
                }
                reply(["scenic": near != nil, "kind": kind, "name": near?.name ?? "", "speed": speed], nil)
            }
        }
    }

    private func locate(_ done: @escaping (Result<CLLocation, Error>) -> Void) {
        if let l = manager.location, -l.timestamp.timeIntervalSinceNow < 120 { done(.success(l)); return }
        waiting.append(done)
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted: flush(.failure(CLError(.denied)))
        default: manager.requestLocation()
        }
    }

    private func flush(_ r: Result<CLLocation, Error>) { let w = waiting; waiting = []; w.forEach { $0(r) } }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        guard !waiting.isEmpty else { return }
        switch m.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways: m.requestLocation()
        case .denied, .restricted: flush(.failure(CLError(.denied)))
        default: break
        }
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) { if let x = l.last { flush(.success(x)) } }
    func locationManager(_ m: CLLocationManager, didFailWithError e: Error) { flush(.failure(e)) }
}

// MARK: - Motion art for the iOS 26 full-screen Lock Screen


/// Turns a song's cover into a short looping video (a slow pan and zoom) for the Lock Screen. iOS 26 only shows
/// full-bleed, edge-to-edge art when the app provides animated artwork; a still cover stays in a square box.
@available(iOS 26.0, *)
enum IPodMotionArt {
    private static let fps: Int32 = 20, seconds = 8
    private static let queue = DispatchQueue(label: "ipod.motionart", qos: .background)

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MotionArt")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Lock Screen art style, chosen in Settings: "pan" (the full-screen cover, default), "vinyl" (a big record
    /// turning in from the left edge over the cover) or "living" (the cover itself brought to life).
    static var style: String { UserDefaults.standard.string(forKey: "ipod.lockArt") ?? "pan" }

    /// Lets exactly one of two racers resume a continuation.
    private final class Once: @unchecked Sendable {
        private var done = false; private let l = NSLock()
        func claim() -> Bool { l.lock(); defer { l.unlock() }; if done { return false }; done = true; return true }
    }
    /// One shared Core Image context (each new one costs a lot of memory).
    static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static var made: [String: MPMediaItemAnimatedArtwork] = [:]
    /// The song now playing; renders for any other song stop right away (skipping used to pile up 6 renders).
    private static var current = ""
    private static let curLock = NSLock()
    static func isCurrent(_ key: String) -> Bool { curLock.lock(); defer { curLock.unlock() }; return current == key }
    /// True while the app is in the background; Living (the heavy style) waits for the app to come back.
    nonisolated(unsafe) static var inBackground = false
    static let watcher: Void = {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in inBackground = true }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { _ in inBackground = false }
    }()
    private static let madeLock = NSLock()

    struct Look {
        let style: String, title: String, artist: String
        let blurred: CGImage?
        var id: String = ""
    }

    static func make(id: String, image: UIImage, square: Bool, title: String = "", artist: String = "") -> MPMediaItemAnimatedArtwork {
        // the cover file's save time marks its version, so a new cover gets a new video
        let stamp = IPodMusicStore.shared.artURL(for: id)
            .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .map { Int($0.timeIntervalSince1970) } ?? 0
        let st = style
        let ptag = st == "living" ? IPodLiving.Prefs.current.tag : ""
        let key = "v7-\(IPodMusicStore.safe(id))-\(square ? "1x1" : "3x4")-\(st)\(ptag)-\(Int(image.size.width))-\(stamp)-\(abs((title + artist).hashValue) % 100_000)"
        // Living is drawn at 600×800 (a third of the pixels); iOS scales it up and its soft motion hides the difference
        let size = square ? CGSize(width: 1080, height: 1080) : (st == "living" ? CGSize(width: 600, height: 800) : CGSize(width: 900, height: 1200))
        // the same song keeps the very same artwork object: Now Playing is refreshed on every play, pause and seek,
        // and handing iOS a new object each time can make it start over and never get to the video
        _ = watcher
        curLock.lock(); current = key; curLock.unlock()
        madeLock.lock(); defer { madeLock.unlock() }
        if let same = made[key] { return same }
        // start making the video now, so it's ready (or nearly) when iOS asks; iOS gives up after about a minute
        var lk = look(image, st, title, artist); lk.id = id
        Task.detached(priority: .background) { _ = await video(key: key, image: image, look: lk, size: size) }
        let art = MPMediaItemAnimatedArtwork(artworkID: key, previewImageRequestHandler: { _ in
            frame(image, look: lk, size: size, t: 0)
        }, videoAssetFileURLRequestHandler: { _ in
            // answer within iOS's ~60 s wait: the finished file, or nothing yet (iOS keeps the still and asks again later)
            IPodCrashLog.shared.log("iOS asked for the lock screen video: \(key)")
            // (a task group would wait for the slow child even after the timer wins, so race by hand)
            let url: URL? = await withCheckedContinuation { done in
                let once = Once()
                Task.detached { let u = await video(key: key, image: image, look: lk, size: size); if once.claim() { done.resume(returning: u) } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 40) { if once.claim() { done.resume(returning: nil) } }
            }
            IPodCrashLog.shared.log("gave iOS the lock screen video: \(url == nil ? "not ready" : "ready")")
            return url
        })
        made[key] = art
        if made.count > 6 { made.removeAll(); made[key] = art }
        return art
    }

    private static func look(_ image: UIImage, _ style: String, _ title: String, _ artist: String) -> Look {
        var blurred: CGImage?
        if style == "vinyl", let ci = CIImage(image: image) {
            let f = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputImageKey: ci.clampedToExtent(), kCIInputRadiusKey: 2])
            if let out = f?.outputImage?.cropped(to: ci.extent) { blurred = ciContext.createCGImage(out, from: ci.extent) }
        }
        return Look(style: style, title: title, artist: artist, blurred: blurred)
    }

    private static func frame(_ image: UIImage, look: Look, size: CGSize, t: Double) -> UIImage {
        // the still shown while the video is made: for Living, just the cover (the cut-out work happens off-screen)
        let look = look.style == "living" ? Look(style: "pan", title: look.title, artist: look.artist, blurred: nil, id: look.id) : look
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            draw(image, look: look, in: ctx.cgContext, size: size, t: t, flipped: false)
        }
    }

    /// Draws `img` filling `rect` (top-left coordinates), cropped to keep its shape.
    private static func fill(_ img: CGImage, _ rect: CGRect, in cg: CGContext) {
        let k = max(rect.width / CGFloat(img.width), rect.height / CGFloat(img.height))
        let w = CGFloat(img.width) * k, h = CGFloat(img.height) * k
        let r = CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        cg.saveGState()
        cg.translateBy(x: 0, y: r.maxY + r.minY); cg.scaleBy(x: 1, y: -1)   // CGContext.draw is bottom-up
        cg.draw(img, in: r)
        cg.restoreGState()
    }

    private static func draw(_ image: UIImage, look: Look, in cg: CGContext, size: CGSize, t: Double, flipped: Bool) {
        guard let src = image.cgImage else { return }
        cg.interpolationQuality = .high
        if flipped { cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: 1, y: -1) }   // from here on: top-left, y down
        if look.style == "vinyl" { drawVinyl(src, look: look, in: cg, size: size, t: t); return }
        if look.style == "living" { IPodLiving.draw(src, id: look.id, in: cg, size: size, t: t); return }
        let wave = (1 - cos(2 * .pi * t)) / 2                       // 0 → 1 → 0 over the loop: seamless
        let fillK = max(size.width / CGFloat(src.width), size.height / CGFloat(src.height))
        let k = fillK * (1.04 + 0.10 * CGFloat(wave))
        let w = CGFloat(src.width) * k, h = CGFloat(src.height) * k
        let slackX = max(0, w - size.width), slackY = max(0, h - size.height)
        let x = -slackX / 2 + slackX * 0.4 * CGFloat(sin(2 * .pi * t))
        let y = -slackY / 2 + slackY * 0.3 * CGFloat(wave - 0.5)
        fill(src, CGRect(x: x, y: y, width: w, height: h), in: cg)
    }

    /// The cover's average colour, deepened: what the bottom of the art fades into, so the see-through
    /// Lock Screen player sits on a calm area of the cover's own tone and only its buttons stand out.
    static func deepTone(_ img: CGImage) -> UIColor {
        guard let ctx = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let d = ctx.data else { return .black }
        ctx.interpolationQuality = .medium; ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let p = d.bindMemory(to: UInt8.self, capacity: 4)
        let c = UIColor(red: CGFloat(p[0]) / 255, green: CGFloat(p[1]) / 255, blue: CGFloat(p[2]) / 255, alpha: 1)
        var h: CGFloat = 0, sat: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getHue(&h, saturation: &sat, brightness: &b, alpha: &a)
        return UIColor(hue: h, saturation: min(1, sat * 1.1), brightness: min(0.16, b * 0.35), alpha: 1)
    }

    /// Fades the lower part of the frame into `tone`, then holds it completely still and solid at the very bottom.
    /// iOS stretches the frame's bottom edge down behind the see-through player, so anything moving there made
    /// the player's edges flicker: the last band never moves.
    static func bottomFade(_ cg: CGContext, size: CGSize, tone: UIColor) {
        let H = size.height, W = size.width
        if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [tone.withAlphaComponent(0).cgColor,
              tone.withAlphaComponent(0.8).cgColor, tone.cgColor] as CFArray, locations: [0, 0.6, 1]) {
            cg.drawLinearGradient(g, start: CGPoint(x: 0, y: H * 0.58), end: CGPoint(x: 0, y: H * 0.86), options: [])
        }
        cg.setFillColor(tone.cgColor); cg.fill(CGRect(x: 0, y: H * 0.86, width: W, height: H * 0.14 + 1))
    }

    /// Pre-drawn parts of the vinyl look that don't move, so each video frame only draws the turning label.
    private final class VinylLayers {
        let base: CGImage, top: CGImage
        init(base: CGImage, top: CGImage) { self.base = base; self.top = top }
    }
    private static var vinylCache: (key: String, layers: VinylLayers)?
    private static let cacheLock = NSLock()

    /// Where the record sits. iOS shows the whole width of this 3:4 frame on the Lock Screen, scaled to the
    /// screen, with the frame starting just under the status bar; these numbers put the record where the
    /// design canvas has it: as wide as the screen, its centre on the left edge (half of it showing),
    /// at the clock's lower edge.
    private static func vinylGeometry(_ size: CGSize) -> (c: CGPoint, r: CGFloat) {
        let W = size.width, H = size.height
        if abs(W - H) < 1 { return (CGPoint(x: 0, y: H * 0.5), W * 0.48) }
        return (CGPoint(x: 0, y: H * 0.56), W * 0.5)
    }

    private static func render(size: CGSize, _ draw: (CGContext) -> Void) -> CGImage? {
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt).image { draw($0.cgContext) }.cgImage
    }

    private static func vinylLayers(_ src: CGImage, look: Look, size: CGSize) -> VinylLayers? {
        let key = "\(look.title)|\(look.artist)|\(src.width)x\(src.height)|\(Int(size.width))x\(Int(size.height))|\(src.hashValue)"
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let c = vinylCache, c.key == key { return c.layers }
        let W = size.width, H = size.height
        let (c, r) = vinylGeometry(size)
        let disc = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let base = render(size: size, { cg in
            // the art, clear: just a light softening and a gentle fade at the bottom for the controls
            fill(look.blurred ?? src, CGRect(origin: .zero, size: size), in: cg)
            cg.setFillColor(UIColor(white: 0, alpha: 0.06).cgColor); cg.fill(CGRect(origin: .zero, size: size))
            bottomFade(cg, size: size, tone: deepTone(src))
            // a soft glow of light around the record, then its shadow
            cg.saveGState()
            cg.setShadow(offset: CGSize(width: 22, height: 34), blur: 80, color: UIColor(white: 0, alpha: 0.75).cgColor)
            cg.setFillColor(UIColor(white: 0.05, alpha: 1).cgColor); cg.fillEllipse(in: disc)
            cg.restoreGState()
            // vinyl: a deep black with a faint warm tint, fine grooves, and a few brighter bands between tracks
            if let g = CGGradient(colorsSpace: space, colors: [UIColor(red: 0.10, green: 0.09, blue: 0.10, alpha: 1).cgColor,
                                                                UIColor(red: 0.03, green: 0.03, blue: 0.035, alpha: 1).cgColor] as CFArray, locations: [0, 1]) {
                cg.saveGState(); cg.addEllipse(in: disc); cg.clip()
                cg.drawRadialGradient(g, startCenter: c, startRadius: r * 0.3, endCenter: c, endRadius: r, options: [])
                cg.restoreGState()
            }
            var rr = r * 0.36, i = 0
            while rr < r * 0.975 {
                let band = i % 23 == 0
                cg.setLineWidth(band ? 2.2 : 1)
                cg.setStrokeColor(UIColor(white: 1, alpha: band ? 0.10 : (i % 2 == 0 ? 0.05 : 0.025)).cgColor)
                cg.strokeEllipse(in: CGRect(x: c.x - rr, y: c.y - rr, width: rr * 2, height: rr * 2))
                rr += 3.2; i += 1
            }
            // lead-in and run-out: slightly smoother rings
            cg.setStrokeColor(UIColor(white: 1, alpha: 0.14).cgColor); cg.setLineWidth(2)
            cg.strokeEllipse(in: disc.insetBy(dx: r * 0.018, dy: r * 0.018))
        }), let top = render(size: size, { cg in
            // light on the vinyl: two bright arcs that stay put while the record turns, like a lamp above it
            cg.saveGState(); cg.addEllipse(in: disc); cg.clip()
            for (start, end, a) in [(CGFloat(-0.95), CGFloat(-0.35), 0.22), (CGFloat(0.45), CGFloat(0.95), 0.12)] {
                let wedge = CGMutablePath()
                wedge.move(to: c); wedge.addArc(center: c, radius: r, startAngle: start, endAngle: end, clockwise: false); wedge.closeSubpath()
                cg.saveGState(); cg.addPath(wedge); cg.clip()
                if let g = CGGradient(colorsSpace: space, colors: [UIColor(white: 1, alpha: 0).cgColor, UIColor(white: 1, alpha: CGFloat(a)).cgColor,
                                                                    UIColor(white: 1, alpha: 0).cgColor] as CFArray, locations: [0.3, 0.75, 1]) {
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: r, options: [])
                }
                cg.restoreGState()
            }
            cg.restoreGState()
            // glossy rim
            cg.setStrokeColor(UIColor(white: 1, alpha: 0.22).cgColor); cg.setLineWidth(3)
            cg.strokeEllipse(in: disc.insetBy(dx: 1.5, dy: 1.5))
            // label edge and spindle
            let lr = r * 0.34
            cg.setStrokeColor(UIColor(white: 0, alpha: 0.6).cgColor); cg.setLineWidth(4)
            cg.strokeEllipse(in: CGRect(x: c.x - lr, y: c.y - lr, width: lr * 2, height: lr * 2))
        }) else { return nil }
        let layers = VinylLayers(base: base, top: top)
        vinylCache = (key, layers)
        return layers
    }

    /// The turning record, as designed on the Lock Screen Art canvas: the cover, clear, fills the screen; a record
    /// as wide as the screen sits half off the left edge and turns; its label is the cover, and the song name
    /// and artist run around it (twice, so whichever half shows has the whole name).
    private static func drawVinyl(_ src: CGImage, look: Look, in cg: CGContext, size: CGSize, t: Double) {
        guard let layers = vinylLayers(src, look: look, size: size) else { return }
        let full = CGRect(origin: .zero, size: size)
        fill(layers.base, full, in: cg)
        let (c, r) = vinylGeometry(size)
        let lr = r * 0.34, angle = CGFloat(2 * Double.pi * 4 * t)   // 4 turns per 8 s loop: ~30 rpm, loops seamlessly
        cg.saveGState()
        cg.translateBy(x: c.x, y: c.y); cg.rotate(by: angle); cg.translateBy(x: -c.x, y: -c.y)
        let label = CGRect(x: c.x - lr, y: c.y - lr, width: lr * 2, height: lr * 2)
        cg.saveGState(); cg.addEllipse(in: label); cg.clip()
        fill(src, label, in: cg)
        cg.restoreGState()
        // the name, printed in a ring on the vinyl just outside the label
        let text = (look.artist.isEmpty ? look.title : look.title + "  ·  " + look.artist).uppercased()
        if !text.isEmpty {
            UIGraphicsPushContext(cg)
            let font = UIFont.systemFont(ofSize: max(18, r * 0.055), weight: .heavy)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(white: 1, alpha: 0.92), .kern: 2]
            let ringR = lr + r * 0.085
            let unit = (text + "      ") as NSString
            let w = unit.size(withAttributes: attrs).width
            let copies = max(2, Int((2 * .pi * ringR) / max(w, 1)))         // at least twice around
            let step = (2 * .pi * ringR) / CGFloat(copies)
            for k in 0..<copies {
                var a0 = CGFloat(k) * step / ringR - .pi / 2
                for ch in unit as String {
                    let g = String(ch) as NSString, gw = g.size(withAttributes: attrs).width
                    let mid = a0 + (gw * (step / max(w, 1)) / 2) / ringR
                    cg.saveGState()
                    cg.translateBy(x: c.x + ringR * cos(mid), y: c.y + ringR * sin(mid))
                    cg.rotate(by: mid + .pi / 2)
                    g.draw(at: CGPoint(x: -gw / 2, y: -font.lineHeight / 2), withAttributes: attrs)
                    cg.restoreGState()
                    a0 += gw * (step / max(w, 1)) / ringR   // each copy is spaced to fill its share of the ring
                }
            }
            UIGraphicsPopContext()
        }
        cg.restoreGState()
        fill(layers.top, full, in: cg)
        cg.setFillColor(UIColor(white: 0.88, alpha: 1).cgColor); cg.fillEllipse(in: CGRect(x: c.x - 9, y: c.y - 9, width: 18, height: 18))
    }

    private static func video(key: String, image: UIImage, look: Look, size: CGSize) async -> URL? {
        let url = dir.appendingPathComponent(key + ".mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        return await withCheckedContinuation { done in
            queue.async {
                if FileManager.default.fileExists(atPath: url.path) { done.resume(returning: url); return }
                // skip work for songs that are no longer playing, and heavy Living renders while locked
                if !isCurrent(key) || (look.style == "living" && inBackground) { done.resume(returning: nil); return }
                let started = Date()
                let ok = render(image, look: look, size: size, to: url, key: key)
                IPodCrashLog.shared.log("lock screen art (\(look.style)) \(ok ? "made" : "FAILED") in \(Int(Date().timeIntervalSince(started)))s: \(url.lastPathComponent)")
                done.resume(returning: ok ? url : nil)
            }
        }
    }

    private static func render(_ image: UIImage, look: Look, size: CGSize, to url: URL, key: String) -> Bool {
        // Living draws many layers per frame: half the frame rate keeps it light (still smooth for gentle motion)
        let fps: Int32 = look.style == "living" ? 10 : Self.fps
        let tmp = url.deletingPathExtension().appendingPathExtension("part.mp4")
        try? FileManager.default.removeItem(at: tmp)
        guard let writer = try? AVAssetWriter(outputURL: tmp, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 4_000_000]])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height)])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let frames = Int(fps) * seconds
        for i in 0..<frames {
            if !isCurrent(key) || (look.style == "living" && inBackground) { writer.cancelWriting(); try? FileManager.default.removeItem(at: tmp); return false }
            while !input.isReadyForMoreMediaData { usleep(2000) }
            guard let pool = adaptor.pixelBufferPool else { writer.cancelWriting(); return false }
            var pb: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
            guard let buf = pb else { writer.cancelWriting(); return false }
            CVPixelBufferLockBaseAddress(buf, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buf), width: Int(size.width), height: Int(size.height),
                                   bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buf),
                                   space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.setFillColor(UIColor.black.cgColor); ctx.fill(CGRect(origin: .zero, size: size))
                autoreleasepool { draw(image, look: look, in: ctx, size: size, t: Double(i) / Double(frames), flipped: true) }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            if !adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps)) { writer.cancelWriting(); return false }
            // breathe between frames: with the phone locked iOS closes apps that keep the CPU busy for too long
            usleep(look.style == "living" ? 60_000 : 25_000)
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else { try? FileManager.default.removeItem(at: tmp); return false }
        try? FileManager.default.removeItem(at: url)
        do { try FileManager.default.moveItem(at: tmp, to: url) } catch { return false }
        // keep the cache small: the newest 30 videos
        if let all = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let old = all.sorted { (a, b) in
                ((try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) >
                ((try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }.dropFirst(30)
            old.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        return true
    }
}

// MARK: - Crash reports you can find from the Mac


/// Writes crash reports and a short activity log into Documents/Crash Reports, which File Sharing shows in
/// Finder (iPhone › Files › iPod). Covers:
/// - real crashes (Apple's own diagnostics via MetricKit, delivered on the next launch),
/// - Objective-C exceptions and fatal signals (written the moment they happen),
/// - the app ending while it was open without a crash (usually iOS closing it for memory),
/// - the page inside the app dying (the "screen goes dark" case) and page errors.
final class IPodCrashLog: NSObject, MXMetricManagerSubscriber {
    static let shared = IPodCrashLog()
    static let folder: URL = {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Crash Reports")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static var activity: URL { folder.appendingPathComponent("activity.log") }
    private let io = DispatchQueue(label: "ipod.crashlog")
    private static var signalFD: Int32 = -1
    private let openKey = "ipod.crashlog.open"

    private static let stampFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH.mm.ss"; return f
    }()
    private static var version: String {
        let i = Bundle.main.infoDictionary ?? [:]
        return "\(i["CFBundleShortVersionString"] ?? "?") (\(i["CFBundleVersion"] ?? "?")) · iOS \(UIDevice.current.systemVersion) · \(UIDevice.current.model)"
    }

    func install() {
        // 1. the last run ended while open with no crash written: say so, with the activity leading up to it
        let d = UserDefaults.standard
        if d.bool(forKey: openKey) {
            write(name: "ended-unexpectedly", text: """
            The iPod app stopped while it was open, without a crash report from the app itself.
            Usually this means iOS closed it (memory, a watchdog timeout) or it was force-quit while in front.
            Apple's own report for it, if there is one, arrives in this folder on a later launch.

            Last activity:
            \(Self.tail(lines: 60))
            """)
        }
        d.set(true, forKey: openKey)
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            UserDefaults.standard.set(false, forKey: self?.openKey ?? ""); self?.log("went to background")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            UserDefaults.standard.set(true, forKey: self?.openKey ?? ""); self?.log("came to foreground")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            UserDefaults.standard.set(false, forKey: self?.openKey ?? "")
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            self?.log("memory warning")
        }

        // 2. Apple's crash / hang diagnostics
        MXMetricManager.shared.add(self)

        // 3. exceptions and fatal signals, written straight away
        NSSetUncaughtExceptionHandler { e in
            let text = """
            Uncaught exception: \(e.name.rawValue)
            Reason: \(e.reason ?? "-")

            \(e.callStackSymbols.joined(separator: "\n"))

            Last activity:
            \(IPodCrashLog.tail(lines: 40))
            """
            IPodCrashLog.shared.writeNow(name: "crash-exception", text: text)
        }
        let path = Self.folder.appendingPathComponent("crash-signal-\(Self.stampFmt.string(from: Date())).txt").path
        Self.signalFD = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)   // pre-opened: a signal handler can't open files safely
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig) { s in
                let fd = IPodCrashLog.signalFD
                if fd >= 0 {
                    let head = "iPod app crashed (signal \(s)). Stack:\n"
                    head.withCString { _ = Darwin.write(fd, $0, strlen($0)) }
                    var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
                    let n = backtrace(&frames, 64)
                    backtrace_symbols_fd(&frames, n, fd)
                    close(fd)
                    IPodCrashLog.signalFD = -1
                }
                signal(s, SIG_DFL); raise(s)
            }
        }
        // the pre-opened file stays empty unless a signal fires: clear old empty ones
        if let all = try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: [.fileSizeKey]) {
            for f in all where f.lastPathComponent.hasPrefix("crash-signal-") && f.path != path
                && ((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 1) == 0 { try? FileManager.default.removeItem(at: f) }
        }
        log("launched · \(Self.version)")
    }

    /// One line in activity.log (kept to the last ~300 KB).
    func log(_ line: String) {
        let stamp = Self.stampFmt.string(from: Date())
        io.async {
            let url = Self.activity
            let data = Data("[\(stamp)] \(line)\n".utf8)
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            } else { try? data.write(to: url) }
            if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber, size.intValue > 300_000,
               let all = try? Data(contentsOf: url) { try? all.suffix(150_000).write(to: url) }
        }
    }

    private static func tail(lines: Int) -> String {
        guard let s = try? String(contentsOf: activity, encoding: .utf8) else { return "(none)" }
        return s.split(separator: "\n").suffix(lines).joined(separator: "\n")
    }

    func write(name: String, text: String) { io.async { self.writeNow(name: name, text: text) } }
    func writeNow(name: String, text: String) {
        let url = Self.folder.appendingPathComponent("\(name)-\(Self.stampFmt.string(from: Date())).txt")
        try? "iPod \(Self.version)\n\n\(text)\n".write(to: url, atomically: true, encoding: .utf8)
    }

    // Apple's diagnostics: crashes, hangs, CPU/disk exceptions, each with a readable summary plus the full JSON.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                let m = c.metaData
                let summary = """
                Crash (from iOS)
                Exception type: \(c.exceptionType.map { "\($0)" } ?? "-")  code: \(c.exceptionCode.map { "\($0)" } ?? "-")  signal: \(c.signal.map { "\($0)" } ?? "-")
                Reason: \(c.terminationReason ?? "-")
                \(c.exceptionReason.map { "Exception: \($0.className) \($0.composedMessage)" } ?? "")
                App: \(m.applicationBuildVersion) · OS: \(m.osVersion) · Device: \(m.deviceType)

                Full report (JSON):
                """
                write(name: "crash", text: summary + "\n" + String(decoding: c.jsonRepresentation(), as: UTF8.self))
            }
            for h in p.hangDiagnostics ?? [] {
                write(name: "hang", text: "The app froze for \(h.hangDuration)\n\n" + String(decoding: h.jsonRepresentation(), as: UTF8.self))
            }
            for e in p.cpuExceptionDiagnostics ?? [] {
                write(name: "cpu", text: "Used too much CPU\n\n" + String(decoding: e.jsonRepresentation(), as: UTF8.self))
            }
        }
    }
}

// MARK: - Small secrets (Stremio session) kept in the iPhone Keychain, never in the page's storage


enum IPodSecrets {
    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.yartproductions.ipod", kSecAttrAccount as String: key]
    }
    static func get(_ key: String) -> String? {
        var q = query(key); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ key: String, _ value: String?) {
        SecItemDelete(query(key) as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var q = query(key); q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}

// MARK: - Native video player for Stremio streams

/// Plays a stream with Apple's own player: HLS, MP4/HEVC, request headers some add-ons need, Picture in Picture
/// and AirPlay. Reports where you stopped so Continue Watching works.
final class IPodVideo: NSObject, AVPlayerViewControllerDelegate {
    static let shared = IPodVideo()
    private var player: AVPlayer?
    private var vc: AVPlayerViewController?
    private var timeObs: Any?
    private var done: (([String: Any]) -> Void)?
    private var endObs: NSObjectProtocol?
    private var ended = false

    func play(url: URL, headers: [String: String], title: String, start: Double, from presenter: UIViewController, done: @escaping ([String: Any]) -> Void) {
        finish()
        self.done = done; ended = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        let asset = AVURLAsset(url: url, options: headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        let meta = AVMutableMetadataItem(); meta.identifier = .commonIdentifierTitle; meta.value = title as NSString
        item.externalMetadata = [meta]
        let p = AVPlayer(playerItem: item); player = p
        let v = AVPlayerViewController(); v.player = p; v.delegate = self
        v.allowsPictureInPicturePlayback = true; v.canStartPictureInPictureAutomaticallyFromInline = true
        v.modalPresentationStyle = .fullScreen
        vc = v
        endObs = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.ended = true; self?.vc?.dismiss(animated: true) { self?.finish() }
        }
        presenter.present(v, animated: true) {
            if start > 1 { p.seek(to: CMTime(seconds: start, preferredTimescale: 600)) }
            p.play()
        }
        IPodCrashLog.shared.log("video: play \(url.host ?? "?")")
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { [weak self] ctx in if !ctx.isCancelled { self?.finish() } }
    }

    func finish() {
        guard let p = player else { return }
        let t = p.currentTime().seconds, d = p.currentItem?.duration.seconds ?? 0
        let err = p.currentItem?.error?.localizedDescription
        p.pause()
        if let endObs { NotificationCenter.default.removeObserver(endObs) }
        endObs = nil; player = nil; vc = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        var r: [String: Any] = ["time": t.isFinite ? t : 0, "duration": d.isFinite ? d : 0, "ended": ended]
        if let err { r["error"] = err }
        let cb = done; done = nil; cb?(r)
    }
}


// MARK: - TorBox (debrid) calls for Stremio, made by the app so the API key never reaches the page

/// Only talks to api.torbox.app. The key lives in the Keychain; the app adds it to each request.
enum IPodTorBox {
    static let keyName = "torbox.key"
    static var hasKey: Bool { !(IPodSecrets.get(keyName) ?? "").isEmpty }

    static func call(_ b: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
        guard let key = IPodSecrets.get(keyName), !key.isEmpty else { reply(nil, "NO_KEY"); return }
        let path = b["path"] as? String ?? ""
        guard path.hasPrefix("/v1/api/"), !path.contains(".."), var comps = URLComponents(string: "https://api.torbox.app" + path) else {
            reply(nil, "bad path"); return
        }
        var items = (b["query"] as? [String: Any] ?? [:]).map { URLQueryItem(name: $0.key, value: "\($0.value)") }
        if b["withToken"] as? Bool == true { items.append(URLQueryItem(name: "token", value: key)) }
        comps.queryItems = items.isEmpty ? nil : items
        guard let url = comps.url else { reply(nil, "bad url"); return }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = (b["method"] as? String) == "POST" ? "POST" : "GET"
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let form = b["form"] as? [String: Any] {
            let boundary = "ipod-\(UUID().uuidString)"
            var body = Data()
            for (k, v) in form {
                body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
            }
            body.append(Data("--\(boundary)--\r\n".utf8))
            req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            DispatchQueue.main.async {
                if let err { reply(nil, err.localizedDescription); return }
                reply(["status": status, "body": json ?? NSNull()], nil)
            }
        }.resume()
    }
}

// MARK: - Friends live location (approximate, battery-friendly, keeps going when the app is closed)

/// Shares a rounded (~1 km) location with the friends you picked. iOS wakes the app for significant moves and
/// visits even when it's closed; each update goes to Firestore with your Friends sign-in, and friends who
/// shared with you are checked for "nearby" alerts.
final class IPodLocShare: NSObject, CLLocationManagerDelegate {
    static let shared = IPodLocShare()
    private let manager = CLLocationManager()
    private let d = UserDefaults.standard
    private let project = "ipod-friends", apiKey = "AIzaSyDSMe2R6QTVd3htWfP7-ScKMZyWd5dePNU"
    private let referer = "https://yartproductions.github.io/"
    private var idToken: (token: String, until: Date)?
    private var lastSent: (at: Date, lat: Double, lng: Double)?
    private var foregroundTimer: Timer?

    var on: Bool { d.bool(forKey: "ipod.loc.on") }
    private var uid: String { d.string(forKey: "ipod.loc.uid") ?? "" }
    private var name: String { d.string(forKey: "ipod.loc.name") ?? "" }
    private var alerts: Bool { d.object(forKey: "ipod.loc.alerts") as? Bool ?? true }
    /// Exact spot for close friends only (a separate document only they can read). Off unless toggled.
    private var exact: Bool { d.bool(forKey: "ipod.loc.exact") }

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = UserDefaults.standard.bool(forKey: "ipod.loc.exact") ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyKilometer
        manager.pausesLocationUpdatesAutomatically = true
    }

    /// Called at launch (also when iOS relaunches the app in the background for a move).
    func resume() {
        guard on else { return }
        manager.startMonitoringSignificantLocationChanges()
        manager.startMonitoringVisits()
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.foreground(true) }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in self?.foreground(false) }
        if UIApplication.shared.applicationState == .active { foreground(true) }
    }

    private func foreground(_ active: Bool) {
        foregroundTimer?.invalidate(); foregroundTimer = nil
        guard active, on else { return }
        manager.requestLocation()
        foregroundTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in self?.manager.requestLocation() }
    }

    func configure(_ b: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
        if let u = b["uid"] as? String { d.set(u, forKey: "ipod.loc.uid") }
        if let n = b["name"] as? String { d.set(n, forKey: "ipod.loc.name") }
        if let a = b["alerts"] as? Bool { d.set(a, forKey: "ipod.loc.alerts") }
        if let e = b["exact"] as? Bool {
            d.set(e, forKey: "ipod.loc.exact")
            manager.desiredAccuracy = e ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyKilometer
            lastSent = nil
            if on { manager.requestLocation() }
        }
        if let t = b["refreshToken"] as? String, !t.isEmpty { IPodSecrets.set("friends.refresh", t); idToken = nil }
        if let want = b["on"] as? Bool {
            d.set(want, forKey: "ipod.loc.on")
            if want {
                UIDevice.current.isBatteryMonitoringEnabled = true
                if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
                else if manager.authorizationStatus == .authorizedWhenInUse { manager.requestAlwaysAuthorization() }
                resume(); lastSent = nil; manager.requestLocation()
            } else {
                manager.stopMonitoringSignificantLocationChanges(); manager.stopMonitoringVisits()
                foregroundTimer?.invalidate(); foregroundTimer = nil
            }
        }
        reply(status(), nil)
    }

    func status() -> [String: Any] {
        let a: String
        switch manager.authorizationStatus {
        case .authorizedAlways: a = "always"
        case .authorizedWhenInUse: a = "whenInUse"
        case .denied, .restricted: a = "denied"
        default: a = "notDetermined"
        }
        var r: [String: Any] = ["on": on, "auth": a, "alerts": alerts, "exact": exact]
        if let l = lastSent { r["lastSent"] = l.at.timeIntervalSince1970 * 1000 }
        return r
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        guard on else { return }
        if m.authorizationStatus == .authorizedWhenInUse { m.requestAlwaysAuthorization() }   // ask for "Always" next, so it works when closed
        if m.authorizationStatus == .authorizedWhenInUse || m.authorizationStatus == .authorizedAlways { m.requestLocation() }
    }
    func locationManager(_ m: CLLocationManager, didUpdateLocations l: [CLLocation]) { if let x = l.last { handle(x) } }
    func locationManager(_ m: CLLocationManager, didVisit v: CLVisit) {
        handle(CLLocation(latitude: v.coordinate.latitude, longitude: v.coordinate.longitude))
    }
    func locationManager(_ m: CLLocationManager, didFailWithError e: Error) {}

    private func handle(_ loc: CLLocation) {
        guard on, !uid.isEmpty else { return }
        // approximate: snap to a ~1 km grid before it ever leaves the phone
        let lat = (loc.coordinate.latitude * 100).rounded() / 100, lng = (loc.coordinate.longitude * 100).rounded() / 100
        let exLat = (loc.coordinate.latitude * 100_000).rounded() / 100_000, exLng = (loc.coordinate.longitude * 100_000).rounded() / 100_000
        let keyLat = exact ? exLat : lat, keyLng = exact ? exLng : lng
        if let s = lastSent, Date().timeIntervalSince(s.at) < 90, s.lat == keyLat, s.lng == keyLng { return }
        lastSent = (Date(), keyLat, keyLng)
        let sendExact = exact
        var task: UIBackgroundTaskIdentifier = .invalid
        task = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(task) }
        Task {
            defer { Task { @MainActor in UIApplication.shared.endBackgroundTask(task) } }
            do {
                let token = try await self.token()
                try await self.upload(lat: lat, lng: lng, token: token)
                if sendExact { try await self.uploadExact(lat: exLat, lng: exLng, token: token) }
                if self.alerts { try? await self.checkNearby(lat: lat, lng: lng, token: token) }
            } catch { IPodCrashLog.shared.log("location share: \(error.localizedDescription)") }
        }
    }

    private func request(_ url: String, body: Data, contentType: String, token: String? = nil) async throws -> Any {
        var r = URLRequest(url: URL(string: url)!, timeoutInterval: 30)
        r.httpMethod = "POST"; r.httpBody = body
        r.setValue(contentType, forHTTPHeaderField: "Content-Type")
        r.setValue(referer, forHTTPHeaderField: "Referer")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw NSError(domain: "loc", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code): \(String(decoding: data.prefix(300), as: UTF8.self))"])
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// A fresh Firebase sign-in token from the saved refresh token (the same anonymous Friends account).
    private func token() async throws -> String {
        if let t = idToken, t.until > Date() { return t.token }
        guard let refresh = IPodSecrets.get("friends.refresh"), !refresh.isEmpty else {
            throw NSError(domain: "loc", code: 1, userInfo: [NSLocalizedDescriptionKey: "no Friends sign-in yet (open Friends once)"])
        }
        let body = "grant_type=refresh_token&refresh_token=\(refresh.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")"
        let j = try await request("https://securetoken.googleapis.com/v1/token?key=\(apiKey)", body: Data(body.utf8),
                                  contentType: "application/x-www-form-urlencoded") as? [String: Any] ?? [:]
        guard let t = j["id_token"] as? String else { throw NSError(domain: "loc", code: 2, userInfo: [NSLocalizedDescriptionKey: "no token"]) }
        if let r = j["refresh_token"] as? String { IPodSecrets.set("friends.refresh", r) }
        let ttl = Double(j["expires_in"] as? String ?? "3600") ?? 3600
        idToken = (t, Date().addingTimeInterval(ttl - 120))
        return t
    }

    private var docBase: String { "projects/\(project)/databases/(default)/documents" }

    private func upload(lat: Double, lng: Double, token: String) async throws {
        let (battery, charging, playing) = await MainActor.run { () -> (Int, Bool, (title: String, artist: String)?) in
            let dev = UIDevice.current
            return (dev.batteryLevel < 0 ? -1 : Int((dev.batteryLevel * 100).rounded()),
                    dev.batteryState == .charging || dev.batteryState == .full, IPodPlayer.shared.nowPlayingForFriends())
        }
        var fields: [String: Any] = [
            "uid": ["stringValue": uid], "name": ["stringValue": name],
            "lat": ["doubleValue": lat], "lng": ["doubleValue": lng],
            "battery": ["integerValue": String(battery)], "charging": ["booleanValue": charging],
        ]
        var mask = ["uid", "name", "lat", "lng", "battery", "charging"]
        if let t = playing {
            fields["song"] = ["mapValue": ["fields": ["title": ["stringValue": t.title], "artist": ["stringValue": t.artist]]]]
            mask.append("song")
        }
        let write: [String: Any] = [
            "update": ["name": "\(docBase)/locations/\(uid)", "fields": fields],
            "updateMask": ["fieldPaths": mask],
            "updateTransforms": [["fieldPath": "at", "setToServerValue": "REQUEST_TIME"]],
        ]
        let body = try JSONSerialization.data(withJSONObject: ["writes": [write]])
        _ = try await request("https://firestore.googleapis.com/v1/\(docBase):commit", body: body, contentType: "application/json", token: token)
    }

    /// Your exact spot, in locationsExact/{uid}: only the close friends listed there can read it.
    private func uploadExact(lat: Double, lng: Double, token: String) async throws {
        let write: [String: Any] = [
            "update": ["name": "\(docBase)/locationsExact/\(uid)",
                       "fields": ["uid": ["stringValue": uid], "lat": ["doubleValue": lat], "lng": ["doubleValue": lng]]],
            "updateMask": ["fieldPaths": ["uid", "lat", "lng"]],
            "updateTransforms": [["fieldPath": "at", "setToServerValue": "REQUEST_TIME"]],
        ]
        _ = try await request("https://firestore.googleapis.com/v1/\(docBase):commit",
                              body: try JSONSerialization.data(withJSONObject: ["writes": [write]]), contentType: "application/json", token: token)
    }

    /// Friends who share with you and are within ~2 km in the last 30 min: one alert per friend every 3 hours.
    private func checkNearby(lat: Double, lng: Double, token: String) async throws {
        let q: [String: Any] = ["structuredQuery": ["from": [["collectionId": "locations"]],
            "where": ["fieldFilter": ["field": ["fieldPath": "viewers"], "op": "ARRAY_CONTAINS", "value": ["stringValue": uid]]]]]
        let res = try await request("https://firestore.googleapis.com/v1/\(docBase):runQuery",
                                    body: try JSONSerialization.data(withJSONObject: q), contentType: "application/json", token: token) as? [[String: Any]] ?? []
        let me = CLLocation(latitude: lat, longitude: lng)
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for row in res {
            guard let doc = row["document"] as? [String: Any], let f = doc["fields"] as? [String: Any] else { continue }
            func num(_ k: String) -> Double? { let v = f[k] as? [String: Any]; return (v?["doubleValue"] as? Double) ?? Double(v?["integerValue"] as? String ?? "") }
            guard let flat = num("lat"), let flng = num("lng"),
                  let fuid = (f["uid"] as? [String: Any])?["stringValue"] as? String, fuid != uid else { continue }
            let fname = (f["name"] as? [String: Any])?["stringValue"] as? String ?? "A friend"
            if let at = (f["at"] as? [String: Any])?["timestampValue"] as? String,
               let when = iso.date(from: at) ?? ISO8601DateFormatter().date(from: at), Date().timeIntervalSince(when) > 1800 { continue }
            guard CLLocation(latitude: flat, longitude: flng).distance(from: me) < 2000 else { continue }
            let key = "ipod.loc.alerted.\(fuid)"
            if Date().timeIntervalSince1970 - d.double(forKey: key) < 3 * 3600 { continue }
            d.set(Date().timeIntervalSince1970, forKey: key)
            let c = UNMutableNotificationContent()
            c.title = "@\(fname) is nearby"
            c.body = "You're in the same area. Open the iPod to see what they're playing."
            c.sound = .default
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "near-\(fuid)", content: c, trigger: nil))
        }
    }
}


// MARK: - Living Covers: the cover itself, brought to life on the Lock Screen


/// Makes a still cover move, all on the iPhone:
/// - depth: Vision cuts the subject out of the cover; the background drifts one way while the subject floats
///   slightly forward the other way (2.5D parallax),
/// - the song's own feel (tempo and energy, measured from the file): energetic songs pulse on the beat,
///   calm ones breathe slowly,
/// - effects picked from the cover: stars on dark covers, dust and a light leak in its own colours on calm songs,
///   and a glint sweeping across. Every motion completes a whole number of cycles in the loop, so it loops seamlessly.
@available(iOS 26.0, *)
enum IPodLiving {
    /// Settings › Lock Screen Art › Living: how much it moves and which effects are on.
    struct Prefs {
        var motion = 1.0        // 0.5 subtle, 1 normal, 1.8 strong
        var depth = true, beat = true, particles = true, light = true
        static var current: Prefs {
            let d = UserDefaults.standard.dictionary(forKey: "ipod.living") ?? [:]
            var p = Prefs()
            p.motion = d["motion"] as? Double ?? 1
            p.depth = d["depth"] as? Bool ?? true; p.beat = d["beat"] as? Bool ?? true
            p.particles = d["particles"] as? Bool ?? true; p.light = d["light"] as? Bool ?? true
            return p
        }
        var tag: String { "m\(Int(motion * 10))\(depth ? "d" : "")\(beat ? "b" : "")\(particles ? "p" : "")\(light ? "l" : "")" }
    }

    final class Layers {
        let back: CGImage, plain: CGImage, subject: CGImage?, energy: Double, beats: Int, dark: Bool, tint: UIColor, tone: UIColor
        init(back: CGImage, plain: CGImage, subject: CGImage?, energy: Double, beats: Int, dark: Bool, tint: UIColor, tone: UIColor) {
            self.back = back; self.plain = plain; self.subject = subject; self.energy = energy; self.beats = beats; self.dark = dark; self.tint = tint; self.tone = tone
        }
    }
    private static var cache: (key: String, layers: Layers)?
    private static let lock = NSLock()
    static let loopSeconds = 8.0

    static func layers(_ src: CGImage, id: String) -> Layers {
        let key = "\(id)|\(src.width)x\(src.height)|\(src.hashValue)"
        lock.lock(); defer { lock.unlock() }
        if let c = cache, c.key == key { return c.layers }
        // subject cut-out: a person first (most covers), else any foreground object, else what draws the eye
        let started = Date()
        let (subjectFull, backFull, how) = separate(src)
        // pre-draw both layers once at about the video's size (the subject with its shadow baked in), so each
        // frame only moves two ready-made pictures instead of re-scaling and re-shadowing full-size art
        let back = scaled(backFull, maxSide: 1300) ?? backFull
        let subject = subjectFull.flatMap { shadowed(scaled($0, maxSide: 1300) ?? $0) }
        IPodCrashLog.shared.log("living cover \(id.prefix(24)): subject = \(how), layers in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        // the song's feel
        var energy = 0.45, bpm = 100.0
        if let url = IPodMusicStore.shared.fileURL(for: id), let m = IPodMood.analyze(url) {
            let rms = m["rms"] as? Double ?? 0.12, b = m["bpm"] as? Double ?? 0, punch = m["punch"] as? Double ?? 0.3
            energy = min(1, max(0, (rms - 0.05) / 0.2 * 0.6 + min(1, punch) * 0.4))
            if b > 60 { bpm = b }
        }
        let beats = max(4, Int((bpm * loopSeconds / 60).rounded()))   // whole beats per loop: the pulse loops cleanly
        let (lum, tint) = palette(src)
        let l = Layers(back: back, plain: scaled(src, maxSide: 1300) ?? src, subject: subject, energy: energy, beats: beats, dark: lum < 0.28, tint: tint, tone: IPodMotionArt.deepTone(src))
        cache = (key, l)
        return l
    }

    /// Splits the cover into a subject (with soft edges) and a background where the subject is replaced by a
    /// heavy blur of itself, so when the two layers move apart there's no sharp double, just depth.
    static func separate(_ src: CGImage) -> (CGImage?, CGImage, String) {
        let ci = CIImage(cgImage: src), ctx = IPodMotionArt.ciContext
        let handler = VNImageRequestHandler(cgImage: src, options: [:])
        var mask: CIImage?, how = "none"
        // 1. people
        let person = VNGeneratePersonSegmentationRequest(); person.qualityLevel = .balanced   // accurate uses much more memory
        if (try? handler.perform([person])) != nil, let pb = person.results?.first?.pixelBuffer {
            let m = CIImage(cvPixelBuffer: pb)
            if let c = maskCoverage(m, ctx), c > 0.03, c < 0.85 { mask = m; how = "person" }
        }
        // 2. any foreground object
        if mask == nil {
            let fg = VNGenerateForegroundInstanceMaskRequest()
            if (try? handler.perform([fg])) != nil, let obs = fg.results?.first, !obs.allInstances.isEmpty,
               let pb = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) {
                let m = CIImage(cvPixelBuffer: pb)
                if let c = maskCoverage(m, ctx), c > 0.03, c < 0.85 { mask = m; how = "object" }
            }
        }
        // 3. what draws the eye (works on graphic and text covers too)
        if mask == nil {
            let sal = VNGenerateObjectnessBasedSaliencyImageRequest()
            if (try? handler.perform([sal])) != nil, let pb = sal.results?.first?.pixelBuffer {
                let m = CIImage(cvPixelBuffer: pb).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 2.2])
                if let c = maskCoverage(m, ctx), c > 0.04, c < 0.8 { mask = m; how = "salient area" }
            }
        }
        guard let rawMask = mask else { return (nil, src, how) }
        // fit the mask to the cover, soften its edge slightly
        let sx = ci.extent.width / rawMask.extent.width, sy = ci.extent.height / rawMask.extent.height
        let fitted = rawMask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2]).cropped(to: ci.extent)
        let clear = CIImage(color: .clear).cropped(to: ci.extent)
        let subjectCI = ci.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: fitted])
        // background: where the subject was (mask grown a little), a strong blur of the cover
        let grown = rawMask.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: 18])
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 14]).cropped(to: ci.extent)
        let blurred = ci.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 36]).cropped(to: ci.extent)
        let backCI = blurred.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: ci, kCIInputMaskImageKey: grown])
        guard let subj = ctx.createCGImage(subjectCI, from: ci.extent), let back = ctx.createCGImage(backCI, from: ci.extent) else { return (nil, src, "failed") }
        return (subj, back, how)
    }

    private static func scaled(_ img: CGImage, maxSide: CGFloat) -> CGImage? {
        let k = min(1, maxSide / CGFloat(max(img.width, img.height)))
        if k >= 1 { return img }
        let w = Int(CGFloat(img.width) * k), h = Int(CGFloat(img.height) * k)
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.interpolationQuality = .high; c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage()
    }

    /// The subject with its soft shadow drawn in, same size as the subject image.
    private static func shadowed(_ img: CGImage) -> CGImage? {
        let w = img.width, h = img.height
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return img }
        c.setShadow(offset: CGSize(width: 0, height: -CGFloat(h) * 0.012), blur: CGFloat(h) * 0.03, color: UIColor(white: 0, alpha: 0.55).cgColor)
        c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return c.makeImage() ?? img
    }

    /// Share of the mask that is "on" (0...1), from a small copy.
    private static func maskCoverage(_ m: CIImage, _ ctx: CIContext) -> Double? {
        let small = m.transformed(by: CGAffineTransform(scaleX: 32 / max(m.extent.width, 1), y: 32 / max(m.extent.height, 1)))
        guard let cg = ctx.createCGImage(small, from: CGRect(x: 0, y: 0, width: 32, height: 32)) else { return nil }
        let w = 32, h = 32
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let d = c.data else { return nil }
        c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = d.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var n = 0; for i in 0..<(w * h) where p[i * 4] > 127 { n += 1 }
        return Double(n) / Double(w * h)
    }

    private static func coverage(_ img: CGImage) -> Double {
        let w = 32, h = 32
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return 0 }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var n = 0; for i in 0..<(w * h) where p[i * 4 + 3] > 128 { n += 1 }
        return Double(n) / Double(w * h)
    }

    /// Average brightness and the cover's most colourful tone (for the light leak).
    private static func palette(_ img: CGImage) -> (Double, UIColor) {
        let w = 16, h = 16
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return (0.5, .white) }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let p = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var lum = 0.0, best = UIColor.white, bestSat: CGFloat = -1
        for i in 0..<(w * h) {
            let r = CGFloat(p[i * 4]) / 255, g = CGFloat(p[i * 4 + 1]) / 255, b = CGFloat(p[i * 4 + 2]) / 255
            lum += Double(0.2126 * r + 0.7152 * g + 0.0722 * b)
            let c = UIColor(red: r, green: g, blue: b, alpha: 1)
            var hh: CGFloat = 0, ss: CGFloat = 0, bb: CGFloat = 0, aa: CGFloat = 0
            c.getHue(&hh, saturation: &ss, brightness: &bb, alpha: &aa)
            if ss * bb > bestSat { bestSat = ss * bb; best = UIColor(hue: hh, saturation: max(ss, 0.5), brightness: 1, alpha: 1) }
        }
        if bestSat < 0.12 { best = UIColor(white: 1, alpha: 1) }   // black & white covers get white light
        return (lum / Double(w * h), best)
    }

    /// Image drawn filling `rect` (top-left coordinates), cropped.
    private static func fill(_ img: CGImage, _ rect: CGRect, in cg: CGContext) {
        let k = max(rect.width / CGFloat(img.width), rect.height / CGFloat(img.height))
        let w = CGFloat(img.width) * k, h = CGFloat(img.height) * k
        let r = CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
        cg.saveGState(); cg.translateBy(x: 0, y: r.maxY + r.minY); cg.scaleBy(x: 1, y: -1); cg.draw(img, in: r); cg.restoreGState()
    }

    /// One frame at loop position t (0..<1), into a top-left (y down) context.
    static func draw(_ src: CGImage, id: String, in cg: CGContext, size: CGSize, t: Double) {
        let L = layers(src, id: id), P = Prefs.current
        cg.interpolationQuality = .medium
        let W = size.width, H = size.height, tau = 2 * Double.pi
        let s1 = sin(tau * t), c1 = cos(tau * t)
        let calm = 1 - L.energy
        // beat: a quick swell that fades, on each beat; strength from the song's energy
        let beatPhase = (t * Double(L.beats)).truncatingRemainder(dividingBy: 1)
        let beat = P.beat && L.energy > 0.35 ? exp(-beatPhase * 6) * (L.energy - 0.3) : 0
        let breathe = (1 - cos(tau * t)) / 2   // one slow breath per loop

        // 1. background: drifts and breathes (more drift on calm songs, a kick on the beat)
        let k = CGFloat(P.motion)
        let amp = CGFloat(0.010 + 0.006 * calm) * k   // gentle: a few pixels of drift, not a warp
        let bgScale = 1.02 + CGFloat(0.02 + 0.012 * breathe + 0.006 * beat) * k
        let bgRect = CGRect(x: 0, y: 0, width: W, height: H).applying(
            CGAffineTransform(translationX: -W * (bgScale - 1) / 2 + W * amp * CGFloat(s1), y: -H * (bgScale - 1) / 2 + H * amp * 0.6 * CGFloat(c1)))
        fill(P.depth && L.subject != nil ? L.back : L.plain, CGRect(origin: bgRect.origin, size: CGSize(width: W * bgScale, height: H * bgScale)), in: cg)

        // 2. subject: floats forward, moving against the background for depth, with a soft shadow behind it
        if P.depth, let subj = L.subject {
            let fgScale = 1.02 + CGFloat(0.03 + 0.018 * breathe + 0.01 * beat) * k   // only a touch more than the background: reads as closer without warping
            let off = CGPoint(x: -W * amp * 0.8 * CGFloat(s1), y: -H * amp * 0.4 * CGFloat(c1))
            let r = CGRect(x: -W * (fgScale - 1) / 2 + off.x, y: -H * (fgScale - 1) / 2 + off.y, width: W * fgScale, height: H * fgScale)
            fill(subj, r, in: cg)   // its shadow is already drawn in
        }

        // 3. light: a leak in the cover's own colour circling the frame (calm songs), a flash on the beat (energetic)
        let space = CGColorSpaceCreateDeviceRGB()
        cg.saveGState(); cg.setBlendMode(.screen)
        if P.light && calm > 0.3 {
            let p = CGPoint(x: W * (0.5 + 0.45 * CGFloat(c1)), y: H * (0.35 + 0.3 * CGFloat(s1)))
            if let g = CGGradient(colorsSpace: space, colors: [L.tint.withAlphaComponent(CGFloat(0.22 * calm)).cgColor,
                                                                L.tint.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) {
                cg.drawRadialGradient(g, startCenter: p, startRadius: 0, endCenter: p, endRadius: W * 0.7, options: [])
            }
        }
        if beat > 0.01 {
            cg.setFillColor(L.tint.withAlphaComponent(CGFloat(beat * 0.12)).cgColor); cg.fill(CGRect(origin: .zero, size: size))
        }
        // a glint sweeping across once per loop
        let gx = W * CGFloat(-0.4 + 1.8 * t)
        if P.light, let g = CGGradient(colorsSpace: space, colors: [UIColor(white: 1, alpha: 0).cgColor, UIColor(white: 1, alpha: 0.10).cgColor,
                                                            UIColor(white: 1, alpha: 0).cgColor] as CFArray, locations: [0, 0.5, 1]) {
            cg.drawLinearGradient(g, start: CGPoint(x: gx - W * 0.25, y: 0), end: CGPoint(x: gx + W * 0.25, y: H * 0.35), options: [])
        }
        cg.restoreGState()

        // 4. particles: stars twinkling on dark covers, else dust rising slowly (more on calm songs)
        var seed: UInt64 = 0x9E3779B97F4A7C15 &* UInt64(truncatingIfNeeded: id.hashValue | 1)
        func rnd() -> Double { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Double(seed % 10_000) / 10_000 }
        let count = !P.particles ? 0 : L.dark ? 70 : Int(20 + 40 * calm)
        for _ in 0..<count {
            let x0 = rnd(), y0 = rnd(), size0 = 1.5 + rnd() * 3.5, phase = rnd(), speed = Double(1 + Int(rnd() * 3))
            if L.dark {
                let a = 0.25 + 0.75 * (0.5 + 0.5 * sin(tau * (t * speed + phase)))
                cg.setFillColor(UIColor(white: 1, alpha: CGFloat(a * 0.9)).cgColor)
                let r = CGFloat(size0 * 0.8)
                cg.fillEllipse(in: CGRect(x: W * CGFloat(x0) - r, y: H * CGFloat(y0) * 0.75 - r, width: r * 2, height: r * 2))
            } else {
                let y = (y0 - t * speed * 0.25).truncatingRemainder(dividingBy: 1)
                let yy = y < 0 ? y + 1 : y
                let x = x0 + 0.02 * sin(tau * (t + phase))
                cg.setFillColor(UIColor(white: 1, alpha: CGFloat(0.12 + 0.25 * calm) * CGFloat(0.5 + 0.5 * sin(.pi * yy))).cgColor)
                let r = CGFloat(size0)
                cg.fillEllipse(in: CGRect(x: W * CGFloat(x) - r, y: H * CGFloat(yy) - r, width: r * 2, height: r * 2))
            }
        }

        // 5. the bottom fades into the cover's own deep tone, so the see-through player shows just its buttons
        IPodMotionArt.bottomFade(cg, size: size, tone: L.tone)
    }
}

// MARK: - Clap to Play: a double clap while the app is open starts your most-played mix

/// Listens to the microphone only while the app is open and the setting is on. Two sharp claps
/// 0.15–0.7 s apart call `window.ipodClap()` in the page. Nothing is recorded or saved.
final class IPodClap {
    static let shared = IPodClap()
    var onDoubleClap: (() -> Void)?
    private(set) var enabled = UserDefaults.standard.bool(forKey: "ipod.clap")
    private let engine = AVAudioEngine()
    private var running = false
    private var floor: Float = 0.01          // background loudness (music, room noise), tracked slowly
    private var lastClap: TimeInterval = 0, quietSince: TimeInterval = 0, cooldown: TimeInterval = 0

    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.sync() }
        nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.stop() }
        // CarPlay / Bluetooth / headphones switching changes the mic's format under a running tap, which crashes:
        // stop first, then only listen again on the phone's own speaker or wired/AirPods-free headphones
        nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stop(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self?.sync() } }
        nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] _ in self?.stop() }
    }

    /// Never listen in the car or over Bluetooth/AirPlay: CarPlay owns the mic and audio there.
    static var routeAllowsListening: Bool {
        let outs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType }
        let bad: Set<AVAudioSession.Port> = [.carAudio, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .airPlay, .HDMI, .usbAudio]
        return !outs.contains { bad.contains($0) }
    }

    /// The audio session the player should use: playback normally, play-and-record while listening for claps.
    static func applySession() {
        let s = AVAudioSession.sharedInstance()
        if shared.enabled && UIApplication.shared.applicationState == .active && routeAllowsListening {
            if s.category != .playAndRecord { try? s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowAirPlay]) }
        } else {
            if s.category != .playback { try? s.setCategory(.playback, mode: .default) }
        }
    }

    func set(_ on: Bool, done: @escaping (Bool) -> Void) {
        if !on { enabled = false; UserDefaults.standard.set(false, forKey: "ipod.clap"); stop(); done(false); return }
        AVAudioApplication.requestRecordPermission { ok in
            DispatchQueue.main.async {
                self.enabled = ok; UserDefaults.standard.set(ok, forKey: "ipod.clap")
                self.sync(); done(ok)
            }
        }
    }

    func sync() { enabled && UIApplication.shared.applicationState == .active && IPodClap.routeAllowsListening ? start() : stop() }

    private func start() {
        guard !running else { return }
        IPodClap.applySession(); try? AVAudioSession.sharedInstance().setActive(true)
        let input = engine.inputNode, fmt = input.inputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0, AVAudioSession.sharedInstance().isInputAvailable else { return }
        // format nil = use whatever the hardware gives right now, so a mismatch can't throw
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, _ in self?.listen(buf, rate: buf.format.sampleRate) }
        do { try engine.start(); running = true } catch { input.removeTap(onBus: 0) }
    }

    private func stop() {
        guard running else { if enabled { IPodClap.applySession() }; return }
        engine.inputNode.removeTap(onBus: 0); engine.stop(); engine.reset(); running = false
        IPodClap.applySession(); try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func listen(_ buf: AVAudioPCMBuffer, rate: Double) {
        guard let d = buf.floatChannelData?[0] else { return }
        let n = Int(buf.frameLength); if n == 0 { return }
        var peak: Float = 0, sum: Float = 0
        for i in 0..<n { let v = abs(d[i]); sum += v * v; if v > peak { peak = v } }
        let rms = (sum / Float(n)).squareRoot()
        let now = Date().timeIntervalSince1970
        // a clap: a very sharp peak far above the background, with a spiky (not sustained) shape
        let sharp = peak > 0.3 && peak > floor * 9 && peak > rms * 4.5
        if sharp && now - quietSince > 0.06 && now > cooldown {
            if now - lastClap > 0.15 && now - lastClap < 0.7 {
                lastClap = 0; cooldown = now + 3
                DispatchQueue.main.async { self.onDoubleClap?() }
            } else { lastClap = now }
            quietSince = now
        } else {
            floor = floor * 0.97 + rms * 0.03
        }
    }
}
