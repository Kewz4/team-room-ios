import SwiftUI
import UIKit
import AVFoundation

/// Pictures and sound named in a message or a note (1.4). Kewz, team chat, Nov 7: "Can you update the team room app so I can view
/// and listen to audios?" A markdown link or a bare path to a png, jpg, webp, gif, mp3, ogg or wav file of the project's
/// workspace/shared folder shows the picture (tap: the large viewer) or a play button labelled with the link text. The files come
/// through the room's signed-in /api/file route, which serves nothing outside workspace/shared.
struct MediaItem: Identifiable, Hashable {
    let path: String
    let label: String
    let isSound: Bool
    var id: String { path.lowercased() }
}

@MainActor
enum MediaLinks {
    nonisolated static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    nonisolated static let soundExtensions: Set<String> = ["mp3", "ogg", "wav"]
    // The web room's four forms (public/app.js MEDIA_RE): [label](<path>), [label](path), `path` and a bare path. A bare path may
    // have spaces in its folders ("Kenneth Rodas") but not in its file name, so a sentence after a folder is never taken for one.
    private static let regex = try? NSRegularExpression(pattern:
        #"\[([^\]\n]*)\]\(<([^>\n]+?\.(?:png|jpe?g|webp|gif|mp3|ogg|wav))>\)"#
        + #"|\[([^\]\n]*)\]\(((?:/?[A-Za-z]:[\\/]|\.?/?workspace/)[^)\n]+?\.(?:png|jpe?g|webp|gif|mp3|ogg|wav))\)"#
        + #"|`((?:/?[A-Za-z]:[\\/]|\.?[\\/]?workspace[\\/]shared[\\/])[^`\n]+?\.(?:png|jpe?g|webp|gif|mp3|ogg|wav))`"#
        + #"|((?:[A-Za-z]:[\\/]|\.?[\\/]?workspace[\\/]shared[\\/])(?:[^<>()\[\]"'`\n|*?;]*?[\\/])?[^\s<>()\[\]"'`\\/|*?;]+\.(?:png|jpe?g|webp|gif|mp3|ogg|wav))(?![A-Za-z0-9])"#,
        options: [.caseInsensitive])
    private static var cache: [String: [MediaItem]] = [:]

    static func find(_ text: String) -> [MediaItem] {
        if let hit = cache[text] { return hit }
        var out: [MediaItem] = []
        var seen = Set<String>()
        if let regex, text.contains(".") {
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                func group(_ i: Int) -> String? {
                    let r = match.range(at: i)
                    return r.location == NSNotFound ? nil : ns.substring(with: r)
                }
                guard var path = group(2) ?? group(4) ?? group(5) ?? group(6) else { continue }
                path = path.replacingOccurrences(of: "\\", with: "/")
                if path.hasPrefix("/"), path.dropFirst(2).first == ":" { path.removeFirst() }
                guard seen.insert(path.lowercased()).inserted else { continue }
                var label = (group(1) ?? group(3) ?? "").trimmingCharacters(in: .whitespaces)
                if label.isEmpty { label = (path as NSString).lastPathComponent }
                let ext = (path as NSString).pathExtension.lowercased()
                out.append(MediaItem(path: path, label: label, isSound: soundExtensions.contains(ext)))
                if out.count >= 8 { break }
            }
        }
        if cache.count > 300 { cache.removeAll() }
        cache[text] = out
        return out
    }
}

/// The pictures and players for one text: under a message (vertical) or along the bottom of a note (horizontal).
struct InlineMedia: View {
    let text: String
    var horizontal = false

    var body: some View {
        let items = MediaLinks.find(text)
        if !items.isEmpty {
            let layout = horizontal
                ? AnyLayout(HStackLayout(alignment: .top, spacing: Tokens.Space.s))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: Tokens.Space.s))
            layout {
                ForEach(items) { item in
                    if item.isSound { InlineSound(item: item) } else { InlineImage(item: item) }
                }
            }
        }
    }
}

@MainActor
private enum SharedImageCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 48 * 1024 * 1024
        return cache
    }()
    static func image(_ path: String) -> UIImage? { images.object(forKey: path.lowercased() as NSString) }
    static func store(_ image: UIImage, _ path: String) {
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        images.setObject(image, forKey: path.lowercased() as NSString, cost: cost)
    }
}

/// A picture named in a message: shown small, tap opens it large (the same viewer as a report's picture).
struct InlineImage: View {
    @Environment(AppModel.self) private var model
    let item: MediaItem
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        Button { model.artifact = ArtifactRequest(path: item.path) } label: {
            Group {
                if let image {
                    let size = fitted(image.size)
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(image.size.width < 128 ? .none : .high)
                        .frame(width: size.width, height: size.height)
                } else if failed {
                    Label("Picture not found: \(item.label)", systemImage: "photo")
                        .font(TypeScale.caption)
                        .foregroundStyle(Tokens.textTertiary)
                        .padding(Tokens.Space.s)
                } else {
                    ProgressView().frame(width: 160, height: 110)
                }
            }
            .background(Tokens.surfaceAlt)
            .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.m))
        }
        .buttonStyle(.plain)
        .disabled(failed)
        .accessibilityLabel("Picture: \(item.label)")
        .accessibilityHint("Opens the picture large")
        .task(id: item.path) { await load() }
    }

    /// Fits within 280 x 220 points; a small picture (an icon) grows at most three times, with sharp pixels.
    private func fitted(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: 160, height: 110) }
        let k = min(280 / size.width, 220 / size.height, 3)
        return CGSize(width: size.width * k, height: size.height * k)
    }

    private func load() async {
        if let cached = SharedImageCache.image(item.path) { image = cached; return }
        #if DEBUG
        if model.isUITesting { failed = true; return }
        #endif
        do {
            let data = try await model.client.sharedFile(path: item.path)
            guard let full = UIImage(data: data) else { failed = true; return }
            let k = min(1, 560 / max(full.size.width, 1), 440 / max(full.size.height, 1))
            var shown = full
            if k < 1, let small = await full.byPreparingThumbnail(ofSize: CGSize(width: full.size.width * k, height: full.size.height * k)) {
                shown = small
            }
            SharedImageCache.store(shown, item.path)
            image = shown
        } catch {
            failed = true
        }
    }
}

/// One sound at a time for the whole app: a tap plays a clip, a second tap (or another clip) stops it.
@MainActor
@Observable
final class SoundPlayer {
    static let shared = SoundPlayer()
    private(set) var playingPath: String?
    private(set) var loadingPath: String?
    private(set) var progress: Double = 0
    private(set) var failedPath: String?
    private(set) var failureMessage: String?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var clips: [String: Data] = [:]

    func toggle(_ item: MediaItem, client: TeamRoomClient) async {
        if playingPath == item.path { stop(); return }
        stop()
        failedPath = nil
        failureMessage = nil
        loadingPath = item.path
        let data: Data
        if let cached = clips[item.path] {
            data = cached
        } else {
            do { data = try await client.sharedFile(path: item.path) } catch {
                if loadingPath == item.path { fail(item.path, error.localizedDescription) }
                return
            }
            if data.count < 8 * 1024 * 1024 {
                if clips.count > 24 { clips.removeAll() }
                clips[item.path] = data
            }
        }
        // Another clip was tapped while this one downloaded: that one wins.
        guard loadingPath == item.path else { return }
        loadingPath = nil
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            let player = try AVAudioPlayer(data: data)
            player.prepareToPlay()
            guard player.play() else { fail(item.path, "This sound could not be played on iPhone."); return }
            self.player = player
            playingPath = item.path
            progress = 0
            let path = item.path
            watch = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, let current = self.player, self.playingPath == path else { return }
                    if !current.isPlaying { self.stop(); return }
                    self.progress = current.duration > 0 ? current.currentTime / current.duration : 0
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } catch {
            fail(item.path, "This sound could not be played on iPhone.")
        }
    }

    func stop() {
        watch?.cancel()
        watch = nil
        player?.stop()
        player = nil
        playingPath = nil
        progress = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func fail(_ path: String, _ message: String) {
        loadingPath = nil
        failedPath = path
        failureMessage = message
    }
}

/// A sound named in a message: a play button labelled with the link text (the file name when the path stands alone).
struct InlineSound: View {
    @Environment(AppModel.self) private var model
    let item: MediaItem

    var body: some View {
        let sounds = SoundPlayer.shared
        let playing = sounds.playingPath == item.path
        let loading = sounds.loadingPath == item.path
        Button { Task { await sounds.toggle(item, client: model.client) } } label: {
            HStack(spacing: Tokens.Space.s) {
                ZStack {
                    if loading {
                        ProgressView()
                    } else {
                        Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(Tokens.accent)
                    }
                }
                .frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.label)
                        .font(TypeScale.subhead)
                        .foregroundStyle(Tokens.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if playing {
                        ProgressView(value: sounds.progress).tint(Tokens.accent)
                    } else if sounds.failedPath == item.path, let message = sounds.failureMessage {
                        Text(message)
                            .font(TypeScale.caption)
                            .foregroundStyle(Tokens.failure)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(Tokens.Space.s)
            .frame(maxWidth: 320, alignment: .leading)
            .background(Tokens.surfaceAlt, in: RoundedRectangle(cornerRadius: Tokens.Radius.m))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(playing ? "Stop \(item.label)" : "Play \(item.label)")
    }
}
