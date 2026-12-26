import Foundation
import Observation
import UniformTypeIdentifiers

/// A file that waits below a message field (1.6, Kewz, Dec 26 2026: "allow me to upload files of all types").
struct UploadItem: Identifiable, Codable, Equatable {
    enum State: String, Codable { case waiting, up, offline, done, failed }

    let id: String
    var name: String
    var size: Int64
    var type: String
    var state: State = .waiting
    /// How much the PC has said it holds.
    var received: Int64 = 0
    var path: String?
    var error: String?

    var percent: Int {
        if state == .done || size <= 0 { return 100 }
        return min(99, Int(100 * received / size))
    }
    var isMoving: Bool { state == .waiting || state == .up || state == .offline }
}

/// What the PC answers about an upload.
struct UploadAnswer: Decodable, Equatable, Sendable {
    var state: String
    var received: Int64
    var path: String?
    var type: String?
}

/// The PC says no, with a sentence; `received` tells which part of the file it wants next.
struct UploadRefusal: LocalizedError {
    var status: Int
    var message: String
    var received: Int64?

    var errorDescription: String? { message }
    /// Waiting would change nothing.
    var isFinal: Bool { [400, 401, 403, 413, 415, 429, 507].contains(status) || (status == 409 && received == nil) }
}

private struct UnreadableFile: Error {}

/// The files below every message field: one list ("tray") for the team chat and one for each teammate. The app keeps its own
/// copy of a chosen file until the message is out, sends it in pieces and goes on where it stopped: after a broken connection,
/// after the phone slept, and after the app was closed. The PC's side is team-console/lib/uploads.mjs.
@MainActor
@Observable
final class UploadStore {
    static let room = "room"
    static func agent(_ id: String) -> String { "agent:" + id }

    private(set) var trays: [String: [UploadItem]] = [:]
    /// Pictures and videos the phone is still getting ready (from iCloud, or into a format everybody can open).
    private(set) var preparing: [String: Int] = [:]
    /// Trays whose message goes out by itself as soon as everything is up.
    private(set) var armed: Set<String> = []

    @ObservationIgnored var begin: @MainActor (UploadItem) async throws -> UploadAnswer = { _ in throw UploadRefusal(status: 400, message: "Not connected.") }
    @ObservationIgnored var piece: @MainActor (String, Int64, Data) async throws -> UploadAnswer = { _, _, _ in throw UploadRefusal(status: 400, message: "Not connected.") }
    @ObservationIgnored var cancel: @MainActor (String) async -> Void = { _ in }
    @ObservationIgnored var pause: @MainActor (Double) async -> Void = { seconds in try? await Task.sleep(for: .seconds(seconds)) }
    /// A tray that was to go out has settled: everything is up, or something did not get through.
    @ObservationIgnored var settled: @MainActor (String) -> Void = { _ in }

    @ObservationIgnored private let folder: URL
    @ObservationIgnored private var running: [String: Task<Void, Never>] = [:]

    init(folder: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        self.folder = folder ?? base.appendingPathComponent("Uploads", isDirectory: true)
    }

    // MARK: - What a view asks

    func items(_ key: String) -> [UploadItem] { trays[key] ?? [] }
    func done(_ key: String) -> [UploadItem] { items(key).filter { $0.state == .done } }
    func isMoving(_ key: String) -> Bool { (preparing[key] ?? 0) > 0 || items(key).contains { $0.isMoving } }
    func isStuck(_ key: String) -> Bool { items(key).contains { $0.state == .failed } }
    var anyMoving: Bool { trays.keys.contains { isMoving($0) } }
    func isEmpty(_ key: String) -> Bool { items(key).isEmpty && (preparing[key] ?? 0) == 0 }
    func lines(_ key: String) -> [String] { done(key).compactMap { item in item.path.map { Attachments.line(path: $0, type: item.type, size: item.size) } } }
    /// The app's own copy of a chosen file.
    func copy(of item: UploadItem) -> URL { folder.appendingPathComponent(item.id, isDirectory: true).appendingPathComponent(item.name) }

    // MARK: - Files come and go

    func expect(_ count: Int, in key: String) { preparing[key, default: 0] += count }
    func arrived(in key: String) {
        preparing[key] = max(0, (preparing[key] ?? 1) - 1)
        settle(key)
    }

    /// Takes chosen files in. Answers with a sentence for each that was left out.
    func add(_ urls: [URL], to key: String) async -> [String] {
        var left: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            guard items(key).count < Attachments.perMessage else { left.append("“\(name)” is one too many: \(Attachments.perMessage) files go with one message."); continue }
            let id = UUID().uuidString.lowercased()
            let target = folder.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name)
            do {
                let size = try await Self.takeCopy(of: url, to: target)
                let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                trays[key, default: []].append(UploadItem(id: id, name: name, size: size, type: type))
            } catch let refusal as UploadRefusal {
                left.append(refusal.message)
            } catch {
                try? FileManager.default.removeItem(at: target.deletingLastPathComponent())
                left.append("“\(name)” could not be read: \(error.localizedDescription)")
            }
        }
        save()
        pump()
        return left
    }

    func remove(_ id: String, from key: String) {
        running.removeValue(forKey: id)?.cancel()
        trays[key]?.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(id, isDirectory: true))
        save()
        Task { await cancel(id) }
        settle(key)
        pump()
    }

    func retry(_ id: String, in key: String) {
        change(id, key) { $0.state = .waiting; $0.error = nil }
        pump()
    }

    /// The message is out: its files belong to it now, and the phone's copies go.
    func clear(_ key: String) {
        for item in items(key) { try? FileManager.default.removeItem(at: folder.appendingPathComponent(item.id, isDirectory: true)) }
        trays[key] = []
        armed.remove(key)
        save()
    }

    /// Send was pressed while files are on their way: remember it, or, pressed again, hold the message back.
    func toggleArmed(_ key: String) { if armed.remove(key) == nil { armed.insert(key) } }

    // MARK: - On the way

    /// Everything that is not up yet goes on (after a start of the app, and when the phone comes back).
    func resume() { pump() }

    private func pump() {
        for (key, items) in trays {
            for item in items where item.state == .waiting && running[item.id] == nil {
                guard running.count < 2 else { return }
                running[item.id] = Task { [weak self] in
                    await self?.send(item.id, in: key)
                    self?.over(item.id, in: key)
                }
            }
        }
    }

    private func over(_ id: String, in key: String) {
        guard running.removeValue(forKey: id) != nil else { return }   // taken out meanwhile
        save()
        settle(key)
        pump()
    }

    private func settle(_ key: String) {
        guard armed.contains(key), !isMoving(key) else { return }
        armed.remove(key)
        settled(key)
    }

    private func send(_ id: String, in key: String) async {
        var wait = 1.0
        var length: Int64 = 1 << 20
        while !Task.isCancelled, let item = items(key).first(where: { $0.id == id }) {
            do {
                var there = try await begin(item)
                while !Task.isCancelled {
                    if there.state == "done" {
                        change(id, key) { $0.state = .done; $0.received = $0.size; $0.path = there.path; $0.type = there.type ?? $0.type; $0.error = nil }
                        return
                    }
                    let from = there.received
                    change(id, key) { $0.state = .up; $0.received = from; $0.error = nil }
                    let data = try await Self.read(copy(of: item), from: from, count: Int(min(length, item.size - from)))
                    let began = Date()
                    there = try await piece(id, from, data)
                    wait = 1
                    // About three seconds a piece: a slow line loses little when it breaks, a fast one is not asked all the time.
                    let perSecond = Double(data.count) / max(Date().timeIntervalSince(began), 0.05)
                    length = min(8 << 20, max(512 << 10, Int64(perSecond * 3)))
                }
            } catch is CancellationError {
                return
            } catch let refusal as UploadRefusal where refusal.isFinal {
                change(id, key) { $0.state = .failed; $0.error = refusal.message }
                return
            } catch let refusal as UploadRefusal where refusal.status == 409 {
                await pause(0.2)   // the PC wants another part: ask again
            } catch is UnreadableFile {
                change(id, key) { $0.state = .failed; $0.error = "The phone's copy of this file is gone. Take it out and add it again." }
                return
            } catch {
                guard !Task.isCancelled else { return }
                let reason = (error as? UploadRefusal)?.message
                change(id, key) { $0.state = .offline; $0.error = reason }
                await pause(wait)
                wait = min(wait * 2, 15)
            }
        }
    }

    private func change(_ id: String, _ key: String, _ edit: (inout UploadItem) -> Void) {
        guard let index = trays[key]?.firstIndex(where: { $0.id == id }) else { return }
        edit(&trays[key]![index])
    }

    // MARK: - Kept over a restart of the app

    private var list: URL { folder.appendingPathComponent("uploads.json") }

    private func save() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(trays.filter { !$0.value.isEmpty }) else { return }
        try? data.write(to: list, options: .atomic)
    }

    /// The trays as they were; what was on its way waits to go on.
    func restore() {
        guard let data = try? Data(contentsOf: list), let saved = try? JSONDecoder().decode([String: [UploadItem]].self, from: data) else { return }
        for (key, items) in saved {
            trays[key] = items.compactMap { item in
                var item = item
                if item.isMoving { item.state = .waiting; item.error = nil }
                return item.state == .done || FileManager.default.fileExists(atPath: copy(of: item).path) ? item : nil
            }
        }
    }

    func forget() {
        for task in running.values { task.cancel() }
        running = [:]
        trays = [:]
        armed = []
        preparing = [:]
        try? FileManager.default.removeItem(at: folder)
    }

    #if DEBUG
    /// For the screens with sample data: nothing is sent.
    func show(_ sample: [String: [UploadItem]]) { trays = sample }
    #endif

    // MARK: - Off the main thread

    private nonisolated static func takeCopy(of source: URL, to target: URL) async throws -> Int64 {
        try await Task.detached(priority: .userInitiated) {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            var outside: NSError?
            var inside: Error?
            // The coordinator also fetches a file that so far lies only in iCloud.
            NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &outside) { readable in
                do {
                    let values = try readable.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
                    if values.isDirectory == true { throw UploadRefusal(status: 415, message: "“\(source.lastPathComponent)” is a folder. Zip it first (hold it in Files, then Compress).") }
                    if Int64(values.fileSize ?? 0) > Attachments.largest {
                        throw UploadRefusal(status: 413, message: "“\(source.lastPathComponent)” has \(Attachments.sizeText(Int64(values.fileSize ?? 0))); files up to 1 GB go through here.")
                    }
                    try FileManager.default.copyItem(at: readable, to: target)
                } catch { inside = error }
            }
            if let inside { throw inside }
            if let outside { throw outside }
            return Int64(try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        }.value
    }

    private nonisolated static func read(_ file: URL, from: Int64, count: Int) async throws -> Data {
        try await Task.detached(priority: .utility) {
            guard let handle = try? FileHandle(forReadingFrom: file) else { throw UnreadableFile() }
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(from))
            guard let data = try handle.read(upToCount: count), !data.isEmpty else { throw UnreadableFile() }
            return data
        }.value
    }
}
