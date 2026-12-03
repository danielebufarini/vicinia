// Vicinia — private place of diagnostic output, and the move of earlier
// diagnostic output out of the Files-visible Documents folder.
// SPDX-License-Identifier: MIT
//
// Documents is shown in the Files app. Only `Documents/Download`, the
// completed downloads the user asked for, belongs there. Evidence, traces and
// developer sample clips live in `Library/Application Support/Diagnostics`:
// excluded from backup, never shown in Files, collected from the app
// container. Earlier builds wrote them to Documents.
//
// At each launch, before any scene, the items recognized as this app's own
// earlier diagnostic output are moved out; everything else in Documents (a
// user's file, an unknown item, Download) stays where it is. The move is
// idempotent and keeps no completion state: an item it could not move, or a
// Documents folder it could not read, is tried again at the next launch, and
// output written by an older build after a downgrade is moved once the app is
// upgraded again. Nothing is deleted or replaced.

import Darwin
import Foundation

enum DiagnosticsStorage {
    static let folderName = "Diagnostics"

    static var directory: URL {
        URL.applicationSupportDirectory.appending(path: folderName, directoryHint: .isDirectory)
    }

    /// The diagnostics folder, created (excluded from backup) when missing.
    @discardableResult
    static func prepare(_ folder: URL = directory) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var url = folder
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return folder
    }

    /// Diagnostic output that earlier builds wrote to Documents, recognized by name:
    /// - evidence of instrumented builds, `evidence-<label>-<UTC time>.json` and the
    ///   traces beside it (`….trace.csv`, `….<suffix>.csv`), the time written
    ///   `yyyy-MM-ddTHHmmssZ`;
    /// - developer sample clips, `<name>.vclip`.
    static func isEarlierOutput(_ name: String) -> Bool {
        if name.wholeMatch(of: #/evidence-.+-[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{6}Z(\.json|\.[A-Za-z0-9_-]+\.csv)/#) != nil {
            return true
        }
        let clip = ".vclip"
        return name.count > clip.count && name.lowercased().hasSuffix(clip)
    }

    struct MoveResult: Equatable {
        var moved: [String] = []
        /// Recognized items left in place, tried again at the next launch.
        var failed: [String] = []
        /// Documents could not be read (other than being absent): tried again at the next launch.
        var unreadable = false
    }

    /// Moves the recognized earlier output (regular files only) from Documents
    /// into the diagnostics folder, each by one atomic rename under a free name.
    /// `Download` is never touched, in any case or composition.
    @discardableResult
    static func moveEarlierOutput(from documents: URL = .documentsDirectory, to destination: URL = directory) -> MoveResult {
        var result = MoveResult()
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: documents.path(percentEncoded: false))
        } catch CocoaError.fileReadNoSuchFile {
            return result
        } catch {
            result.unreadable = true
            return result
        }
        let download = FileTransferStorage.collisionKey("Download")
        let earlier = names.filter { name in
            FileTransferStorage.collisionKey(name) != download && isEarlierOutput(name)
                && isRegularFile(documents.appending(path: name))
        }.sorted()
        guard !earlier.isEmpty else { return result }
        do { try prepare(destination) } catch {
            result.failed = earlier
            return result
        }
        for name in earlier {
            if move(documents.appending(path: name), into: destination, name: name) { result.moved.append(name) }
            else { result.failed.append(name) }
        }
        return result
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path(percentEncoded: false), &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// One atomic rename; never replaces an existing item.
    private static func move(_ item: URL, into folder: URL, name: String) -> Bool {
        for number in 1...1_000 {
            guard let candidate = FileTransferStorage.candidate(name, number: number) else { return false }
            if renamex_np(item.path(percentEncoded: false), folder.appending(path: candidate).path(percentEncoded: false),
                          UInt32(RENAME_EXCL)) == 0 {
                return true
            }
            guard errno == EEXIST else { return false }
        }
        return false
    }
}
