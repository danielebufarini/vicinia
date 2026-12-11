// Vicinia — one still picture of each saved Mac's desktop, for the catalog.
// A preview is a small JPEG in the app's private Application Support, in a
// directory excluded from backups, named by its profile's UUID alone (never
// a name or an address) and written in one step. Nothing here leaves the
// device or is written to a log.
// SPDX-License-Identifier: MIT

import ImageIO
import Observation
import UIKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class MacPreviewStore {
    static let shared = MacPreviewStore(directory: URL.applicationSupportDirectory.appending(path: "MacPreviews"))

    /// Longest side of a stored preview, in pixels.
    nonisolated static let maximumSide = 960
    /// Largest stored preview, in bytes.
    nonisolated static let maximumBytes = 1 << 20

    /// The profiles that have a preview, each with a number that changes whenever its picture does.
    private(set) var revisions: [UUID: Int] = [:]
    @ObservationIgnored private var lastRevision = 0
    /// The newest capture begun for each profile, in this run.
    @ObservationIgnored private var captures: [UUID: Int] = [:]
    @ObservationIgnored private var swept = false
    @ObservationIgnored private let directory: URL

    init(directory: URL) {
        self.directory = directory
        for url in contents where url.pathExtension == "jpg" {
            if let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { revisions[id] = 0 }
        }
    }

    private func preview(_ id: UUID) -> URL { directory.appending(path: "\(id.uuidString).jpg") }
    private func remove(_ url: URL) { try? FileManager.default.removeItem(at: url) }
    private var contents: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }

    /// The directory exists and is excluded from backups, with all it holds.
    private func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var directory = directory, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }

    /// A JPEG of `image` no longer than `maximumSide`; nil when it cannot be made within `maximumBytes`.
    nonisolated static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.8]
        if max(image.width, image.height) > maximumSide { options[kCGImageDestinationImageMaxPixelSize] = maximumSide }   // never enlarged
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length <= maximumBytes else { return nil }
        return data as Data
    }

    /// A capture of `id`'s desktop begins. Its picture is kept only while it
    /// is the newest begun for the profile and the profile's preview was not
    /// given up since: whatever is ready later than that is obsolete.
    func beginCapture(of id: UUID) -> Int {
        captures[id, default: 0] += 1
        return captures[id, default: 0]
    }

    /// Keeps `image`, taken by `capture`, as the preview of `id`, in place of
    /// any earlier one: encoded off the main actor, then written in one step
    /// only if that capture is not obsolete by then. True only when the
    /// picture is in place; a failure leaves what was there.
    @discardableResult
    func save(_ image: CGImage, for id: UUID, capture: Int) async -> Bool {
        let picture = Picture(image: image)
        let data = await Task.detached(priority: .utility) { Self.jpeg(picture.image) }.value
        guard let data, captures[id] == capture else { return false }
        do {
            try prepare()
            try data.write(to: preview(id), options: .atomic)
        } catch {
            return false
        }
        lastRevision += 1
        revisions[id] = lastRevision
        return true
    }

    /// The profile was removed, names another Mac or account now, or its
    /// Mac's saved identity was forgotten: its picture is not kept.
    func revoke(_ id: UUID) {
        captures[id, default: 0] += 1                   // a capture under way is of what was given up
        remove(preview(id))
        revisions[id] = nil
    }

    /// The stored picture, decoded off the main actor; nil when there is none.
    func image(for id: UUID) async -> UIImage? {
        await UIImage(contentsOfFile: preview(id).path(percentEncoded: false))?.byPreparingForDisplay()
    }

    /// Once per launch, and only when the saved Macs were read reliably:
    /// removes whatever the directory holds that is not a saved Mac's picture.
    func sweep(keeping profiles: Set<UUID>) {
        guard !swept else { return }
        swept = true
        for url in contents {
            let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)
            guard url.pathExtension != "jpg" || id.map(profiles.contains) != true else { continue }
            remove(url)
            if let id, url.pathExtension == "jpg" { revisions[id] = nil }
        }
    }

    /// A picture on its way to be encoded. Invariant (why @unchecked
    /// Sendable is sound): a CGImage is immutable.
    private struct Picture: @unchecked Sendable { let image: CGImage }
}
