import Foundation
import AVFoundation
import Accelerate
import CoreLocation
import MapKit
import UserNotifications
import MediaPlayer
import UIKit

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
    private static let fps: Int32 = 24, seconds = 12
    private static let queue = DispatchQueue(label: "ipod.motionart", qos: .utility)

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MotionArt")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func make(id: String, image: UIImage, square: Bool) -> MPMediaItemAnimatedArtwork {
        // the cover file's save time marks its version, so a new cover gets a new video
        let stamp = IPodMusicStore.shared.artURL(for: id)
            .flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .map { Int($0.timeIntervalSince1970) } ?? 0
        let key = "\(IPodMusicStore.safe(id))-\(square ? "1x1" : "3x4")-\(Int(image.size.width))-\(stamp)"
        let size = square ? CGSize(width: 1080, height: 1080) : CGSize(width: 900, height: 1200)
        return MPMediaItemAnimatedArtwork(artworkID: key, previewImageRequestHandler: { _ in
            frame(image, size: size, t: 0)
        }, videoAssetFileURLRequestHandler: { _ in
            await video(key: key, image: image, size: size)
        })
    }

    /// One frame: the cover filling the whole frame (cropped, never letterboxed), drifting and breathing.
    private static func frame(_ image: UIImage, size: CGSize, t: Double) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            draw(image, in: ctx.cgContext, size: size, t: t, flipped: false)
        }
    }

    private static func draw(_ image: UIImage, in cg: CGContext, size: CGSize, t: Double, flipped: Bool) {
        guard let src = image.cgImage else { return }
        let wave = (1 - cos(2 * .pi * t)) / 2                       // 0 → 1 → 0 over the loop: seamless
        let fill = max(size.width / CGFloat(src.width), size.height / CGFloat(src.height))
        let k = fill * (1.04 + 0.10 * CGFloat(wave))
        let w = CGFloat(src.width) * k, h = CGFloat(src.height) * k
        let slackX = max(0, w - size.width), slackY = max(0, h - size.height)
        let x = -slackX / 2 + slackX * 0.4 * CGFloat(sin(2 * .pi * t))
        let y = -slackY / 2 + slackY * 0.3 * CGFloat(wave - 0.5)
        cg.interpolationQuality = .high
        if flipped { cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: 1, y: -1) }
        // UIKit-space drawing: CGContext.draw puts the image upright in Core Graphics space
        cg.saveGState()
        cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: 1, y: -1)
        cg.draw(src, in: CGRect(x: x, y: size.height - y - h, width: w, height: h))
        cg.restoreGState()
    }

    private static func video(key: String, image: UIImage, size: CGSize) async -> URL? {
        let url = dir.appendingPathComponent(key + ".mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        return await withCheckedContinuation { done in
            queue.async {
                if FileManager.default.fileExists(atPath: url.path) { done.resume(returning: url); return }
                done.resume(returning: render(image, size: size, to: url) ? url : nil)
            }
        }
    }

    private static func render(_ image: UIImage, size: CGSize, to url: URL) -> Bool {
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
                autoreleasepool { draw(image, in: ctx, size: size, t: Double(i) / Double(frames), flipped: true) }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            if !adaptor.append(buf, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps)) { writer.cancelWriting(); return false }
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
