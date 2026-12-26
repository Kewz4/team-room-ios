import SwiftUI
import UIKit
import PhotosUI
import QuickLook
import ImageIO
import CoreTransferable
import UniformTypeIdentifiers

/// A picture or video chosen in the photo library, copied out of the library's temporary place.
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try PickedFile(received: $0) }
        FileRepresentation(importedContentType: .image) { try PickedFile(received: $0) }
        FileRepresentation(importedContentType: .data) { try PickedFile(received: $0) }
    }

    init(received: ReceivedTransferredFile) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("picked-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        url = folder.appendingPathComponent(received.file.lastPathComponent)
        try FileManager.default.copyItem(at: received.file, to: url)
    }
}

/// The plus beside a message field (1.6): the photo library, the Files app, or a picture from the clipboard.
struct AddFilesButton: View {
    let key: String
    @Environment(AppModel.self) private var model
    @State private var picked: [PhotosPickerItem] = []
    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var canPaste = false
    @Environment(\.scenePhase) private var scene

    var body: some View {
        Menu {
            Button { showPhotos = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
            Button { showFiles = true } label: { Label("Choose Files", systemImage: "folder") }
            if canPaste {
                Button { paste() } label: { Label("Paste Picture", systemImage: "doc.on.clipboard") }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Tokens.textSecondary)
                .frame(width: 42, height: 42)
                .glassEffect(.regular, in: Circle())
        }
        .accessibilityLabel("Add files")
        .accessibilityIdentifier("add-files")
        // A picture copied in another app is there when the phone comes back to this one; looking does not ask for permission.
        .onAppear { canPaste = UIPasteboard.general.hasImages }
        .onChange(of: scene) { _, now in if now == .active { canPaste = UIPasteboard.general.hasImages } }
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in canPaste = UIPasteboard.general.hasImages }
        // Pictures come as JPEG and videos as H.264, so that every teammate and every browser can open them.
        .photosPicker(isPresented: $showPhotos, selection: $picked, maxSelectionCount: 20, matching: .any(of: [.images, .videos]), preferredItemEncoding: .compatible)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            Task { await take(items) }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await model.addFiles(urls, to: key) }
            case .failure(let error): model.actionError = error.localizedDescription
            }
        }
    }

    private func take(_ items: [PhotosPickerItem]) async {
        model.uploads.expect(items.count, in: key)
        for item in items {
            do {
                if let file = try await item.loadTransferable(type: PickedFile.self) {
                    await model.addFiles([file.url], to: key)
                    try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
                } else {
                    model.actionError = "One of the pictures could not be read from the library."
                }
            } catch {
                model.actionError = "One of the pictures could not be read: \(error.localizedDescription)"
            }
            model.uploads.arrived(in: key)
        }
    }

    private func paste() {
        guard let image = UIPasteboard.general.image, let data = image.pngData() else { return }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "HHmmss"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("screenshot-\(stamp.string(from: Date())).png")
        guard (try? data.write(to: file)) != nil else { return }
        Task {
            await model.addFiles([file], to: key)
            try? FileManager.default.removeItem(at: file)
        }
    }
}

/// The files that wait below the words, each with its state and a cross; below them, what Send is waiting for.
struct UploadTray: View {
    let key: String
    @Environment(AppModel.self) private var model

    var body: some View {
        let items = model.uploads.items(key)
        let preparing = model.uploads.preparing[key] ?? 0
        if !items.isEmpty || preparing > 0 {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Tokens.Space.s) {
                        ForEach(items) { item in UploadChip(item: item, key: key) }
                        if preparing > 0 {
                            HStack(spacing: Tokens.Space.s) {
                                ProgressView().controlSize(.small)
                                Text(preparing == 1 ? "Getting a file ready…" : "Getting \(preparing) files ready…")
                                    .font(TypeScale.caption)
                                    .foregroundStyle(Tokens.textSecondary)
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 54)
                            .background(Tokens.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.m, style: .continuous))
                        }
                    }
                    .padding(.horizontal, Tokens.Space.m)
                }
                .padding(.horizontal, -Tokens.Space.m)
                if let hint {
                    Text(hint)
                        .font(TypeScale.caption)
                        .foregroundStyle(model.uploads.armed.contains(key) ? Tokens.working : Tokens.textSecondary)
                        .accessibilityIdentifier("upload-hint")
                        // The page's own colour: unseen until a long chat scrolls underneath, and then the words stay readable.
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Tokens.background.opacity(0.92), in: Capsule())
                        .padding(.horizontal, -8)
                }
            }
            .padding(.bottom, Tokens.Space.s)
        }
    }

    private var hint: String? {
        if model.uploads.armed.contains(key) { return "Goes out as soon as the files are up. Tap again to hold it." }
        return model.uploads.isMoving(key) ? "Send waits until the files are up." : nil
    }
}

struct UploadChip: View {
    let item: UploadItem
    let key: String
    @Environment(AppModel.self) private var model
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 10) {
            face
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(TypeScale.captionMedium)
                    .foregroundStyle(Tokens.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(words)
                    .font(TypeScale.caption)
                    .monospacedDigit()
                    .foregroundStyle(item.state == .failed ? Tokens.failure : item.state == .offline ? Tokens.working : Tokens.textSecondary)
                    .lineLimit(item.state == .failed ? 3 : 1)
                if item.isMoving {
                    ProgressView(value: Double(item.percent), total: 100)
                        .progressViewStyle(.linear)
                        .tint(item.state == .offline ? Tokens.working : Tokens.accent)
                }
            }
            .frame(width: 148, alignment: .leading)
            if item.state == .failed {
                Button("Retry") { model.uploads.retry(item.id, in: key) }
                    .font(TypeScale.captionMedium)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button { model.uploads.remove(item.id, from: key) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Tokens.textSecondary)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Take out \(item.name)")
        }
        .padding(.leading, 8)
        .padding(.vertical, 6)
        .frame(minHeight: 54)
        .background(Tokens.surface, in: RoundedRectangle(cornerRadius: Tokens.Radius.m, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Tokens.Radius.m, style: .continuous).stroke(Tokens.hairline, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("upload-chip")
        .task(id: item.id) { await loadThumbnail() }
    }

    private var words: String {
        let size = Attachments.sizeText(item.size)
        switch item.state {
        case .waiting: return "\(size) · waiting"
        case .up: return "\(item.percent) % of \(size)"
        case .offline: return "\(item.percent) % · " + (item.error ?? "waiting for the PC")
        case .done: return size
        case .failed: return item.error ?? "This file did not get through."
        }
    }

    private var face: some View {
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFill()
            } else {
                FileFace(name: item.name)
            }
        }
        .frame(width: 38, height: 38)
        .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.s, style: .continuous))
    }

    private func loadThumbnail() async {
        guard thumbnail == nil, MediaLinks.imageExtensions.contains((item.name as NSString).pathExtension.lowercased()) else { return }
        #if DEBUG
        if model.isUITesting { thumbnail = TestFixtures.image; return }
        #endif
        let file = model.uploads.copy(of: item)
        thumbnail = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 120]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
        }.value
    }
}

/// The small square of a file: ZIP, PDF, JAR, or a film or a note for video and sound.
struct FileFace: View {
    let name: String

    var body: some View {
        let ext = (name as NSString).pathExtension.lowercased()
        ZStack {
            Tokens.surfaceAlt
            if MediaLinks.videoExtensions.contains(ext) { Image(systemName: "film").foregroundStyle(Tokens.textSecondary) }
            else if MediaLinks.soundExtensions.contains(ext) { Image(systemName: "waveform").foregroundStyle(Tokens.textSecondary) }
            else if ext.isEmpty || ext.count > 5 { Image(systemName: "doc").foregroundStyle(Tokens.textSecondary) }
            else {
                Text(ext.uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Tokens.textSecondary)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 2)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The files of a sent message: pictures, sound and video in place, everything else as a card.
struct AttachmentList: View {
    let files: [Attachment]

    var body: some View {
        VStack(alignment: .trailing, spacing: Tokens.Space.s) {
            ForEach(files) { file in
                if MediaLinks.imageExtensions.contains(file.ext) {
                    InlineImage(item: MediaItem(path: file.path, label: file.name, isSound: false))
                } else if MediaLinks.soundExtensions.contains(file.ext) {
                    InlineSound(item: MediaItem(path: file.path, label: file.name, isSound: true))
                } else if MediaLinks.videoExtensions.contains(file.ext) {
                    InlineVideo(item: MediaItem(path: file.path, label: file.name, isSound: false, isVideo: true))
                } else {
                    FileCard(file: file)
                }
            }
        }
    }
}

/// A file as a card: a tap fetches it from the PC and opens it in the phone's own viewer, which can also save or share it.
struct FileCard: View {
    let file: Attachment
    @Environment(AppModel.self) private var model
    @State private var opened: URL?
    @State private var loading = false

    var body: some View {
        Button { Task { await open() } } label: {
            HStack(spacing: 11) {
                FileFace(name: file.name)
                    .frame(width: 38, height: 38)
                    .clipShape(RoundedRectangle(cornerRadius: Tokens.Radius.s, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(file.name)
                        .font(TypeScale.subhead)
                        .foregroundStyle(Tokens.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(file.size)
                        .font(TypeScale.caption)
                        .foregroundStyle(Tokens.textSecondary)
                }
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
                else { Image(systemName: "arrow.down.circle").foregroundStyle(Tokens.textSecondary) }
            }
            .padding(10)
            .frame(maxWidth: 280)
            .background(Tokens.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Tokens.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .accessibilityLabel("File: \(file.name), \(file.size)")
        .accessibilityHint("Fetches it from the PC and opens it")
        .accessibilityIdentifier("file-card")
        .quickLookPreview($opened)
    }

    private func open() async {
        loading = true
        defer { loading = false }
        do {
            opened = try await model.client.uploadedFile(path: file.path, name: file.name)
        } catch {
            model.actionError = (error as? ClientError)?.message ?? error.localizedDescription
        }
    }
}
