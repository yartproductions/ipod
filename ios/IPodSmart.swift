import Foundation
import AVFoundation
import Accelerate
import CoreLocation
import MapKit
import UserNotifications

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
