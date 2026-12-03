// Vicinia — local storage of file transfers: private per-operation staging,
// the Files-visible Download folder, names, collisions and atomic publication.
// SPDX-License-Identifier: MIT
//
// Invariants:
// - Bytes are staged only in this process's private staging folder (Caches,
//   excluded from backup, never shown in Files), one folder per operation.
//   A staged name is generated here, never taken from the wire or a provider.
// - Only a complete, closed download is published, by one atomic rename into
//   `Documents/Download`: no partial file is ever visible there, and a
//   replaced file stays intact until its replacement is in place.
// - A received name is one validated path component; the Download folder and
//   staging folders are real folders (never followed through a link).
// - Nothing is overwritten unless the user chose Replace for that item, and
//   only a regular file is replaced. Cleanup only removes staging folders.

import Darwin
import Foundation

enum TransferStorageError: Error, Equatable {
    case invalidName
    case notRegularFile
    case unavailableFolder
    case cannotReplace
    case insufficientSpace
    case io(Int32)
}

/// What the user chose for an item whose name is already taken in Download.
enum CollisionChoice: Equatable, Sendable {
    /// Publish under the next free name ("name 2.ext").
    case keepBoth
    /// Atomically replace the existing regular file.
    case replace
}

/// A file picked for upload, held open for reading. The open descriptor pins
/// the file: it stays readable whatever later happens to its path, including the
/// system's removal of its temporary copy. Closed when the last copy is released.
struct StagedUpload: Equatable, Sendable {
    let handle: FileHandle
    /// The original name, sent to the Mac.
    let name: String
    let size: UInt64
    let modified: Date
    /// Moved into private staging; otherwise read in place from the system's copy.
    let moved: Bool
}

struct FileTransferStorage: Sendable {
    /// Private staging root; each process stages in its own subfolder.
    let stagingRoot: URL
    /// The Files-visible folder that receives completed downloads.
    let downloads: URL
    let processFolder: URL

    static let shared = FileTransferStorage(
        stagingRoot: URL.cachesDirectory.appending(path: "Transfers", directoryHint: .isDirectory),
        downloads: URL.documentsDirectory.appending(path: "Download", directoryHint: .isDirectory))

    init(stagingRoot: URL, downloads: URL, process: UUID = UUID()) {
        self.stagingRoot = stagingRoot
        self.downloads = downloads
        processFolder = stagingRoot.appending(path: process.uuidString, directoryHint: .isDirectory)
    }

    // MARK: names

    /// One path component: not empty, not `.` or `..`, no `/` or NUL, at most 255 UTF-8 bytes.
    static func isValidName(_ name: String) -> Bool {
        let bytes = name.utf8
        return !bytes.isEmpty && bytes.count <= FileCopyWire.maximumName && name != "." && name != ".."
            && !bytes.contains(0x2F) && !bytes.contains(0)
    }

    /// Names that are the same to a user (and to a case-insensitive Mac volume):
    /// canonical composition, then case folding.
    static func collisionKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    /// "name.ext" → "name 2.ext", "name 3.ext", …; nil once past 255 bytes.
    static func candidate(_ name: String, number: Int) -> String? {
        guard number > 1 else { return name }
        let path = name as NSString
        let ext = path.pathExtension
        let result = ext.isEmpty ? "\(name) \(number)" : "\(path.deletingPathExtension) \(number).\(ext)"
        return isValidName(result) ? result : nil
    }

    // MARK: staging

    /// Restart cleanup: removes staging left by earlier processes (never this
    /// one's, never anything outside the staging root).
    func removeEarlierStaging() {
        let fm = FileManager.default
        guard (try? Self.isRealFolder(stagingRoot)) == true,
              let entries = try? fm.contentsOfDirectory(at: stagingRoot, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent != processFolder.lastPathComponent {
            try? fm.removeItem(at: entry)
        }
    }

    /// A new private folder for one operation.
    func makeOperationFolder() throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: processFolder, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        guard try Self.isRealFolder(stagingRoot), try Self.isRealFolder(processFolder) else {
            throw TransferStorageError.unavailableFolder
        }
        var root = stagingRoot
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        let folder = processFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                               attributes: [.protectionKey: FileProtectionType.completeUnlessOpen])
        return folder
    }

    /// Idempotent: removes one operation folder, only if it is inside this process's staging.
    func discard(_ folder: URL) {
        guard folder.deletingLastPathComponent().standardizedFileURL == processFolder.standardizedFileURL else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Creates the empty file a download is written to.
    func makeDownloadFile(in folder: URL) throws -> URL {
        let url = folder.appending(path: "download")
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.completeUnlessOpen]) else {
            throw TransferStorageError.io(EIO)
        }
        return url
    }

    /// Takes a file the system picker copied for this app. Call within the picker
    /// callback, where the system copy is still there; constant time, so the main
    /// actor never waits on the file's size:
    /// - one atomic rename into `folder` when it is on the same volume and movable;
    /// - otherwise the system's copy is opened in place (never copied here), and
    ///   the engine later streams it from that descriptor off the main actor.
    /// Either way the file is opened without following a link and must be a
    /// regular file (not a link, folder or package); nothing else is touched.
    func stageUpload(_ picked: URL, in folder: URL) throws -> StagedUpload {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let name = picked.lastPathComponent
        guard Self.isValidName(name) else { throw TransferStorageError.invalidName }
        let source = picked.path(percentEncoded: false)
        var info = stat()
        guard lstat(source, &info) == 0 else { throw TransferStorageError.io(errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw TransferStorageError.notRegularFile }
        let staged = folder.appending(path: "upload").path(percentEncoded: false)
        let moved = renamex_np(source, staged, UInt32(RENAME_EXCL)) == 0
        let descriptor = open(moved ? staged : source, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == ELOOP ? TransferStorageError.notRegularFile : TransferStorageError.io(errno)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard fstat(descriptor, &info) == 0 else { throw TransferStorageError.io(errno) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw TransferStorageError.notRegularFile }
        let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
        return StagedUpload(handle: handle, name: name, size: UInt64(info.st_size), modified: modified, moved: moved)
    }

    // MARK: Download folder

    /// The Download folder, created if missing; a link or file in its place is refused.
    func downloadFolder() throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: downloads.path(percentEncoded: false)) {
            do { try fm.createDirectory(at: downloads, withIntermediateDirectories: true) }
            catch CocoaError.fileWriteFileExists {}
        }
        guard try Self.isRealFolder(downloads) else { throw TransferStorageError.unavailableFolder }
        return downloads
    }

    /// The existing Download entry a new item named `name` would collide with.
    func existing(_ name: String) throws -> (name: String, isRegularFile: Bool)? {
        let key = Self.collisionKey(name)
        for entry in try FileManager.default.contentsOfDirectory(atPath: try downloadFolder().path(percentEncoded: false))
        where Self.collisionKey(entry) == key {
            var info = stat()
            let regular = lstat(downloads.appending(path: entry).path(percentEncoded: false), &info) == 0
                && info.st_mode & S_IFMT == S_IFREG
            return (entry, regular)
        }
        return nil
    }

    /// Publishes a closed, validated download; returns the name it was saved under.
    /// Without a choice an existing name is never replaced: the next free name is used.
    /// With `size`, the staged file must still be exactly that regular file.
    func publish(_ staged: URL, as name: String, size: UInt64? = nil, choice: CollisionChoice?) throws -> String {
        guard Self.isValidName(name) else { throw TransferStorageError.invalidName }
        if let size {
            var info = stat()
            guard lstat(staged.path(percentEncoded: false), &info) == 0 else { throw TransferStorageError.io(errno) }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, UInt64(info.st_size) == size else {
                throw TransferStorageError.io(EIO)
            }
        }
        let folder = try downloadFolder()
        if choice == .replace, let current = try existing(name) {
            guard current.isRegularFile else { throw TransferStorageError.cannotReplace }
            // rename(2) replaces atomically: the previous file stays until the new one is in place.
            guard rename(staged.path(percentEncoded: false), folder.appending(path: current.name).path(percentEncoded: false)) == 0 else {
                throw TransferStorageError.io(errno)
            }
            return current.name
        }
        let taken = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).map(Self.collisionKey))
        for number in 1...10_000 {
            guard let candidate = Self.candidate(name, number: number) else { break }
            if taken.contains(Self.collisionKey(candidate)) { continue }
            if renamex_np(staged.path(percentEncoded: false), folder.appending(path: candidate).path(percentEncoded: false),
                          UInt32(RENAME_EXCL)) == 0 {
                return candidate
            }
            guard errno == EEXIST else { throw TransferStorageError.io(errno) }
        }
        throw TransferStorageError.invalidName
    }

    /// Room for `bytes` more on the volume that holds `url`.
    static func hasSpace(for bytes: UInt64, near url: URL) -> Bool {
        guard let available = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage else { return true }  // unknown: the write itself reports a full disk
        return available >= 0 && UInt64(available) >= bytes
    }

    /// The path names a folder itself, not a link to one.
    static func isRealFolder(_ url: URL) throws -> Bool {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { throw TransferStorageError.io(errno) }
        return info.st_mode & S_IFMT == S_IFDIR
    }
}
