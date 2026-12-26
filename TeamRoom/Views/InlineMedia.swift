import SwiftUI
import UIKit
import AVFoundation
import AVKit
import ImageIO

/// Pictures and sound named in a message or a note (1.4). Kewz, team chat, Nov 7: "Can you update the team room app so I can view
/// and listen to audios?" A markdown link or a bare path to a png, jpg, webp, gif, mp3, ogg or wav file of the project's
/// workspace/shared folder shows the picture (tap: the large viewer) or a play button labelled with the link text. The files come
/// through the room's signed-in /api/file route, which serves nothing outside workspace/shared.
/// 1.5 (Kewz, team chat, Dec 12: "I can't play videos or gifs they do not play"): an animated GIF plays (AnimatedImage), in the
/// message and in the large viewer, and an mp4, m4v or mov file plays in iOS's own player with its controls (InlineVideo).
struct MediaItem: Identifiable, Hashable {
    let path: String
    let label: String
    let isSound: Bool
    var isVideo: Bool = false
    var id: String { path.lowercased() }
}

@MainActor
enum MediaLinks {
    nonisolated static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    nonisolated static let soundExtensions: Set<String> = ["mp3", "ogg", "wav"]
    nonisolated static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "webm"]
    // The web room's four forms (public/app.js MEDIA_RE): [label](<path>), [label](path), `path` and a bare path. A bare path may
    // have spaces in its folders ("Kenneth Rodas") but not in its file name, so a sentence after a folder is never taken for one.
    private static let regex = try? NSRegularExpression(pattern:
        #"\[([^\]\n]*)\]\(<([^>\n]+?\.(?:png|jpe?g|webp|gif|mp3|ogg|wav|mp4|m4v|mov|webm))>\)"#
        + #"|\[([^\]\n]*)\]\(((?:/?[A-Za-z]:[\\/]|\.?/?workspace/)[^)\n]+?\.(?:png|jpe?g|webp|gif|mp3|ogg|wav|mp4|m4v|mov|webm))\)"#
        + #"|`((?:/?[A-Za-z]:[\\/]|\.?[\\/]?workspace[\\/]shared[\\/])[^`\n]+?\.(?:png|jpe?g|webp|gif|mp3|ogg|wav|mp4|m4v|mov|webm))`"#
        + #"|((?:[A-Za-z]:[\\/]|\.?[\\/]?workspace[\\/]shared[\\/])(?:[^<>()\[\]"'`\n|*?;]*?[\\/])?[^\s<>()\[\]"'`\\/|*?;]+\.(?:png|jpe?g|webp|gif|mp3|ogg|wav|mp4|m4v|mov|webm))(?![A-Za-z0-9])"#,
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
                out.append(MediaItem(path: path, label: label, isSound: soundExtensions.contains(ext), isVideo: videoExtensions.contains(ext)))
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
                    if item.isSound { InlineSound(item: item) } else if item.isVideo { InlineVideo(item: item) } else { InlineImage(item: item) }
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
    /// 1.5: an animated picture keeps its file (it plays from the file), so it plays again without a second download.
    static let animations: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    static func animation(_ path: String) -> Data? { animations.object(forKey: path.lowercased() as NSString) as Data? }
    static func storeAnimation(_ data: Data, _ path: String) {
        animations.setObject(data as NSData, forKey: path.lowercased() as NSString, cost: data.count)
    }
}

/// A picture named in a message: shown small, tap opens it large (the same viewer as a report's picture).
struct InlineImage: View {
    @Environment(AppModel.self) private var model
    let item: MediaItem
    @State private var image: UIImage?
    @State private var animation: Data?
    @State private var failed = false

    var body: some View {
        Button { model.artifact = ArtifactRequest(path: item.path) } label: {
            Group {
                if let image {
                    let size = fitted(image.size)
                    if let animation {
                        AnimatedImage(data: animation, pixelated: image.size.width < 128)
                            .frame(width: size.width, height: size.height)
                    } else {
                        Image(uiImage: image)
                            .resizable()
                            .interpolation(image.size.width < 128 ? .none : .high)
                            .frame(width: size.width, height: size.height)
                    }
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
        if let data = SharedImageCache.animation(item.path), let first = UIImage(data: data) { animation = data; image = first; return }
        if let cached = SharedImageCache.image(item.path) { image = cached; return }
        #if DEBUG
        if model.isUITesting {
            if item.path.contains("/uploads/") { image = TestFixtures.image } else { failed = true }
            return
        }
        #endif
        do {
            let data = try await model.client.sharedFile(path: item.path)
            guard let full = UIImage(data: data) else { failed = true; return }
            // 1.5: an animated GIF keeps its file and plays; its first frame gives the size.
            if AnimatedImage.isAnimated(data) {
                SharedImageCache.storeAnimation(data, item.path)
                animation = data
                image = full
                return
            }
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

/// 1.5: an animated picture plays. UIImage(data:) and SwiftUI's Image keep only the first frame of a GIF, so an animated file is
/// drawn by ImageIO's own player (CGAnimateImageDataWithBlock, GIF and APNG), which decodes one frame at a time at the file's own
/// timing: no pile of decoded frames in memory, however long the clip.
struct AnimatedImage: UIViewRepresentable {
    let data: Data
    var pixelated = false

    /// More than one frame: the file animates.
    nonisolated static func isAnimated(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    final class Coordinator {
        var data: Data?
        var generation = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFit
        view.clipsToBounds = true
        for axis in [NSLayoutConstraint.Axis.horizontal, .vertical] {
            view.setContentHuggingPriority(.defaultLow, for: axis)
            view.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        play(in: view, context.coordinator)
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.layer.magnificationFilter = pixelated ? .nearest : .linear
        if context.coordinator.data != data { play(in: view, context.coordinator) }
    }

    /// The running animation ends at its next frame.
    static func dismantleUIView(_ view: UIImageView, coordinator: Coordinator) {
        coordinator.generation += 1
    }

    private func play(in view: UIImageView, _ coordinator: Coordinator) {
        coordinator.data = data
        coordinator.generation += 1
        let generation = coordinator.generation
        view.layer.magnificationFilter = pixelated ? .nearest : .linear
        view.image = UIImage(data: data)
        // ImageIO calls the block on the main queue once per frame; `stop` ends it when the view went away or got another file.
        let status = CGAnimateImageDataWithBlock(data as CFData, nil) { [weak view, weak coordinator] _, frame, stop in
            guard let view, let coordinator, coordinator.generation == generation else { stop.pointee = true; return }
            view.image = UIImage(cgImage: frame)
        }
        if status != 0 { view.image = UIImage(data: data) }
    }
}

/// 1.5: the large viewer for an animated picture, fitted to the screen and playing.
struct AnimatedImageViewer: View {
    let data: Data
    let size: CGSize
    var label: String?

    var body: some View {
        GeometryReader { proxy in
            let k = min(proxy.size.width / max(size.width, 1), proxy.size.height / max(size.height, 1), size.width < 128 ? 8 : 4)
            AnimatedImage(data: data, pixelated: size.width < 256)
                .frame(width: size.width * k, height: size.height * k)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black)
        .accessibilityElement()
        .accessibilityLabel(label.map { "Animated picture: \($0)" } ?? "Animated picture")
    }
}

/// 1.5: videos come down once per launch into the app's temporary folder (iOS clears it), then play from the file.
@MainActor
enum VideoFiles {
    private static var files: [String: URL] = [:]

    static func local(_ path: String, client: TeamRoomClient) async throws -> URL {
        let key = path.lowercased()
        if let have = files[key], FileManager.default.fileExists(atPath: have.path) { return have }
        let data = try await client.sharedFile(path: path)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("room-videos", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = (path as NSString).pathExtension.lowercased()
        let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext.isEmpty ? "mp4" : ext)
        try data.write(to: file, options: .atomic)
        files[key] = file
        return file
    }
}

/// 1.5: a video named in a message, labelled with the link text; a tap loads it and it plays in iOS's own player with its controls
/// (full screen from the player). The large viewer starts it at once. WebM has no player on iPhone, so it says so.
struct InlineVideo: View {
    @Environment(AppModel.self) private var model
    let item: MediaItem
    var large = false
    @State private var player: AVPlayer?
    @State private var loading = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.s) {
            if !large {
                Text(item.label)
                    .font(TypeScale.caption)
                    .foregroundStyle(Tokens.textTertiary)
                    .lineLimit(2)
            }
            Group {
                if let player {
                    VideoPlayer(player: player)
                } else if let failure {
                    Label(failure, systemImage: "film")
                        .font(TypeScale.caption)
                        .foregroundStyle(Tokens.failure)
                        .padding(Tokens.Space.s)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Tokens.surfaceAlt)
                } else {
                    Button { Task { await load() } } label: {
                        ZStack {
                            Rectangle().fill(Tokens.surfaceAlt)
                            if loading {
                                ProgressView()
                            } else {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 44))
                                    .foregroundStyle(Tokens.accent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(loading)
                    .accessibilityLabel("Play video: \(item.label)")
                }
            }
            .frame(maxWidth: large ? CGFloat.infinity : 300, maxHeight: large ? CGFloat.infinity : nil)
            .frame(height: large ? nil : CGFloat(170))
            .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.m))
        }
        .task(id: item.path) { if large, player == nil { await load() } }
        .onDisappear { player?.pause() }
    }

    private func load() async {
        guard !loading, player == nil else { return }
        failure = nil
        if (item.path as NSString).pathExtension.lowercased() == "webm" {
            failure = "WebM videos do not play on iPhone. Ask the team for an MP4."
            return
        }
        #if DEBUG
        if model.isUITesting { failure = "Videos do not load in UI tests."; return }
        #endif
        loading = true
        defer { loading = false }
        do {
            let file = try await VideoFiles.local(item.path, client: model.client)
            SoundPlayer.shared.stop()
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback)
            try? session.setActive(true)
            let player = AVPlayer(url: file)
            self.player = player
            player.play()
        } catch {
            failure = "This video could not be opened. \(error.localizedDescription)"
        }
    }
}
