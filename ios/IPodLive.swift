import Foundation
import ActivityKit
import WidgetKit
import UIKit

/// Takes what the page is playing and keeps the CarPlay widget and the Live Activity up to date.
@MainActor
final class IPodLive {
    static let shared = IPodLive()

    private var activity: Activity<IPodActivityAttributes>?
    private var current = IPodNowPlaying.load() ?? IPodNowPlaying()
    private var lastActivityState: IPodActivityAttributes.ContentState?

    private var lastLive = true

    /// The native player moved to another song (possibly while the page is asleep): refresh the widget.
    func nativeChanged(title: String, artist: String, album: String, playing: Bool, artFile: URL?) {
        var body: [String: Any] = ["title": title, "artist": artist, "album": album, "playing": playing,
                                   "tone": current.tone, "lyric": "", "live": lastLive]
        if let artFile, let data = try? Data(contentsOf: artFile) {
            body["art"] = "data:image/jpeg;base64," + data.base64EncodedString()
        }
        update(from: body)
    }

    /// `body` is the message the page posts to `ipodNowPlaying`.
    func update(from body: [String: Any]) {
        if let live = body["live"] as? Bool { lastLive = live }
        var next = current
        next.title = body["title"] as? String ?? ""
        next.artist = body["artist"] as? String ?? ""
        next.album = body["album"] as? String ?? ""
        next.playing = body["playing"] as? Bool ?? false
        next.duration = (body["duration"] as? NSNumber)?.doubleValue ?? 0
        next.elapsed = (body["elapsed"] as? NSNumber)?.doubleValue ?? 0
        next.tone = body["tone"] as? String ?? next.tone
        next.lyric = body["lyric"] as? String ?? ""
        next.updatedAt = Date()

        if let art = body["art"] as? String, let name = saveImage(dataURL: art, name: "art") {
            next.art = name
        } else if next.title.isEmpty {
            next.art = nil
        }
        if let flow = body["flow"] as? [[String: Any]] {
            next.flow = flow.enumerated().map { k, f in
                IPodFlowAlbum(album: f["album"] as? String ?? "",
                              artist: f["artist"] as? String ?? "",
                              art: saveImage(dataURL: f["art"] as? String ?? "", name: "flow\(k)"),
                              current: f["current"] as? Bool ?? false,
                              index: (f["index"] as? NSNumber)?.intValue ?? 0)
            }
        }

        let songChanged = next.title != current.title || next.artist != current.artist
        let playChanged = next.playing != current.playing
        let flowChanged = next.flow != current.flow
        if songChanged || playChanged { next.spin += songChanged ? 720 : 180 }
        let widgetChanged = songChanged || playChanged || flowChanged || next.art != current.art || next.tone != current.tone
        current = next
        current.save()
        if widgetChanged { WidgetCenter.shared.reloadAllTimelines() }

        let live = body["live"] as? Bool ?? true
        updateActivity(enabled: live && !current.title.isEmpty)
    }

    private func updateActivity(enabled: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if activity == nil { activity = Activity<IPodActivityAttributes>.activities.first }
        guard enabled else {
            if let a = activity {
                activity = nil
                lastActivityState = nil
                Task { await a.end(nil, dismissalPolicy: .immediate) }
            }
            return
        }
        let state = IPodActivityAttributes.ContentState(title: current.title, artist: current.artist,
                                                        lyric: current.lyric, playing: current.playing,
                                                        tone: current.tone, art: current.art)
        guard state != lastActivityState else { return }
        lastActivityState = state
        let content = ActivityContent(state: state, staleDate: nil)
        if let a = activity {
            Task { await a.update(content) }
        } else {
            activity = try? Activity.request(attributes: IPodActivityAttributes(), content: content, pushType: nil)
        }
    }

    static func shrink(_ data: Data, to px: CGFloat) -> Data {
        guard let img = UIImage(data: data), max(img.size.width, img.size.height) * img.scale > px else { return data }
        let k = px / max(img.size.width, img.size.height)
        let size = CGSize(width: (img.size.width * k).rounded(), height: (img.size.height * k).rounded())
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        return out.jpegData(compressionQuality: 0.85) ?? data
    }

    /// Writes a `data:image/jpeg;base64,…` URL into the shared folder and returns its file name.
    /// Each write gets a fresh name so the widget never shows a cached old picture.
    private func saveImage(dataURL: String, name: String) -> String? {
        guard let comma = dataURL.firstIndex(of: ","), dataURL.hasPrefix("data:image"),
              let raw = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let dir = IPodShared.container else { return nil }
        // Widgets refuse images over ~1.3 MP, and the Lock Screen cover is now 1200 px: keep a small copy here.
        let data = Self.shrink(raw, to: 600)
        let file = "\(name)-\(abs(data.hashValue) % 1_000_000).jpg"
        let url = dir.appendingPathComponent(file)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? data.write(to: url, options: .atomic)
            // tidy up older copies of this image
            if let old = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                for f in old where f.hasPrefix(name + "-") && f != file {
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
                }
            }
        }
        return file
    }
}
