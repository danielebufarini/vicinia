// Vicinia — native file copy between this device and the current Mac: the
// per-session transfer queue (main actor) and the streaming engine (its own actor).
// SPDX-License-Identifier: MIT
//
// Ownership: one `FileTransfers` per live session, registered with its
// `SessionLifetime` like the clipboard. Each transfer keeps the grant in force
// when it was queued. A revocation interrupts the active transfer and every
// waiting one; nothing of theirs is published or sent afterwards.
//
// Transfer policy:
// - Explicit selection only: uploads come from the system document picker;
//   downloads come from the files of the Mac's latest drag (0x20), which the
//   user then asks to copy. Regular files only: folders, packages and links
//   are refused. One file at a time, at most `queueLimit` waiting.
// - Uploads go to the Mac's Desktop. Success is only the Mac's own report
//   that it saved the item, with the name it used. Handing bytes to the
//   network confirms nothing: anything else is a failure, a cancellation or an
//   unconfirmed outcome.
// - Downloads are staged privately and published into Download only after
//   the Mac's end of transfer with every announced byte, closed and synced.
//   A name already in Download is never overwritten silently: the user keeps
//   both, replaces the file or cancels.
// - Cancellation and revocation send the native stop, which the Mac does not
//   answer: what it kept of a stopped upload is unknown and reported as such.
//   Late messages of a stopped transfer are ignored. Nothing is retried.
// - Bytes stream one message at a time off the main actor; each upload chunk
//   is one accessory write that fits one record, awaited before the next.

import Foundation
import Observation

enum TransferDirection: Equatable, Sendable { case toMac, fromMac }

enum TransferIssue: Equatable, Sendable {
    /// The Mac did not declare file copy for this session (or it is observe-only).
    case unavailable
    case notRegularFile
    case invalidName
    /// The Mac's receiver reported this status instead of saving the item.
    case macCouldNotSave(Int16)
    /// The Mac's sender ended the transfer with this OSStatus.
    case macCouldNotSend(Int32)
    case incomplete
    case protocolError
    case storage(Int32)
    case insufficientSpace
    case cannotReplace
    case busy
    case noResponse
}

enum TransferOutcome: Equatable, Sendable {
    /// Confirmed: the Mac reported the upload saved, or the download is in Download, under this name.
    case completed(savedName: String)
    case failed(TransferIssue)
    /// Cancelled before anything was saved.
    case cancelled
    /// Interrupted by the session (lock, background, close) before anything was saved.
    case interrupted
    /// An upload stopped after the Mac began receiving and before it confirmed: its result is unknown.
    case unconfirmed(cancelled: Bool)
}

struct FileTransfer: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case waiting, active
        /// Every byte is sent (awaiting the Mac's answer) or received (being saved).
        case finishing
        /// A completed download waits for the user's choice about a taken name.
        case deciding
        case done(TransferOutcome)
    }
    let id: UUID
    let direction: TransferDirection
    var name: String
    var total: UInt64?
    var transferred: UInt64 = 0
    var state: State = .waiting

    var isFinished: Bool { if case .done = state { true } else { false } }
}

// MARK: engine

/// The session as the engine uses it.
struct FileCopyPort: Sendable {
    var accepts: @Sendable () async -> Bool
    var send: @Sendable ([UInt8], AccessoryToken) async -> AccessoryOutcome
    var stop: @Sendable (UInt32) async -> Void

    static func session(_ session: HPSSSession) -> FileCopyPort {
        FileCopyPort(
            accepts: { [weak session] in await session?.acceptsFileCopy ?? false },
            send: { [weak session] message, token in
                await session?.sendAccessory(message, token: token, producer: .files) ?? .unavailable
            },
            stop: { [weak session] transfer in await session?.stopFileCopy(transfer: transfer) })
    }
}

/// A received file, closed and synced in private staging.
struct StagedDownload: Equatable, Sendable {
    let url: URL
    let name: String
    /// Its verified length: the announced data fork.
    let size: UInt64
}

enum EngineResult: Equatable, Sendable {
    case uploaded(savedName: String)
    case downloaded(StagedDownload)
    case ended(TransferOutcome)
}

/// Runs one transfer at a time over the session's control channel.
actor FileCopyEngine {
    /// Where uploads go on the Mac.
    static let uploadFolder = "~/Desktop"
    /// Largest inflated size of one compressed data message: the native sender's own bound.
    static let maximumInflated = 16 << 20
    /// Progress is reported at most once per this many bytes (and at the end).
    static let progressStep: UInt64 = 256 << 10

    private let port: FileCopyPort
    private let responseTimeout: Duration
    private var lastTransfer: UInt32 = 0
    private var active: Active?
    /// A cancellation that arrived before its transfer began.
    private var cancelledEarly: UUID?
    /// Messages of transfers that are not active (stopped, ended or unknown), ignored.
    private(set) var ignoredMessages = 0

    private enum Ending: Sendable {
        case macSaved(Int16, String?), macEnded(Int32), cancelled, interrupted, failed(TransferIssue), timedOut
    }

    /// Where this side's End of an upload stands. It is marked as submitting
    /// before the send is awaited: the Mac can answer the sealed End before the
    /// send returns here.
    private enum EndState: Sendable { case notSubmitted, submitting, submitted }

    /// What a submitted message marks once it may have reached the Mac.
    private enum Mark { case none, start, end }

    private struct Active {
        let id: UUID
        let transfer: UInt32
        let direction: TransferDirection
        let token: AccessoryToken
        let progress: @Sendable (UInt64, UInt64?) -> Void
        var total: UInt64?
        var reported: UInt64 = 0
        /// The start may have reached the Mac: stopping it is then needed.
        var startSubmitted = false
        /// The Mac's success counts only for an End that was sealed.
        var end: EndState = .notSubmitted
        /// A success the Mac reported while End was being submitted: decided once that submission
        /// returns, and discarded if that attempt was never sealed.
        var heldSave: FileCopyWire.ReceiverResult?
        var lastActivity = ContinuousClock.now
        var ending: Ending?
        var waiter: CheckedContinuation<Ending, Never>?
        var file: FileHandle?
        var fileURL: URL?
        var item: FileCopyWire.ItemRecord?
        /// Data and resource fork bytes received.
        var received: UInt64 = 0
        var inflater: StreamInflater?
    }

    init(port: FileCopyPort, responseTimeout: Duration = .seconds(60)) {
        self.port = port
        self.responseTimeout = responseTimeout
    }

    var isIdle: Bool { active == nil }

    func cancel(_ id: UUID) {
        if active?.id == id { end(.cancelled) } else { cancelledEarly = id }
    }

    /// Revocation: ends the active transfer, whichever it is.
    func interrupt() { end(.interrupted) }

    /// Sends one staged file to the Mac's Desktop, reading it from its open handle.
    func upload(_ id: UUID, _ file: StagedUpload, token: AccessoryToken,
                progress: @escaping @Sendable (UInt64, UInt64?) -> Void) async -> EngineResult {
        guard active == nil else { return .ended(.failed(.busy)) }
        guard await port.accepts() else { return .ended(.failed(.unavailable)) }
        guard active == nil else { return .ended(.failed(.busy)) }
        let transfer = begin(id, .toMac, token, total: file.size, progress)
        let watchdog = Task { await watch(transfer) }
        defer { watchdog.cancel(); active = nil }
        guard let start = try? FileCopyWire.start(.startReceive, transfer: transfer, path: Self.uploadFolder),
              let record = try? FileCopyWire.newFile(transfer: transfer, name: file.name, size: file.size, modified: file.modified) else {
            return .ended(.failed(.invalidName))
        }
        let handle = file.handle
        guard (try? handle.seek(toOffset: 0)) != nil else { return .ended(.failed(.storage(EIO))) }
        if await submit(start, marking: .start),
           await submit(FileCopyWire.itemInfo(transfer: transfer, fileBytes: file.size)),
           await submit(record) {
            var sent: UInt64 = 0
            while sent < file.size, active?.ending == nil {
                let count = Int(min(UInt64(FileCopyWire.chunkSize), file.size - sent))
                let chunk = (try? handle.read(upToCount: count)) ?? nil
                guard let chunk, chunk.count == count else { end(.failed(.storage(EIO))); break }
                guard await submit(FileCopyWire.data(transfer: transfer, chunk)) else { break }
                sent += UInt64(count)
                report(sent)
            }
            if active?.ending == nil {
                _ = await submit(FileCopyWire.end(transfer: transfer, status: 0), marking: .end)
            }
        }
        // A success that arrived while End was being submitted counts once End is sealed.
        if let current = active, current.end == .submitted, let held = current.heldSave, current.ending == nil {
            end(.macSaved(held.status, held.name))
        }
        var ending = await awaitEnding()
        let started = active?.startSubmitted == true
        if let current = active, let held = current.heldSave {
            if current.end == .submitted {
                // The Mac's report for the sealed item: a fact even if a cancellation came meanwhile.
                ending = .macSaved(held.status, held.name)
            } else {
                // The Mac reported a save while End's delivery became unknown: not a confirmed
                // result for this item, and what the Mac keeps is unknown.
                if started { await port.stop(transfer) }
                if case .cancelled = ending { return .ended(.unconfirmed(cancelled: true)) }
                return .ended(.unconfirmed(cancelled: false))
            }
        }
        switch ending {
        case .macSaved(0, let name):
            return .uploaded(savedName: name.flatMap { FileTransferStorage.isValidName($0) ? $0 : nil } ?? file.name)
        case .macSaved(let status, _):
            return .ended(.failed(.macCouldNotSave(status)))
        case .cancelled:
            if started { await port.stop(transfer) }
            return .ended(started ? .unconfirmed(cancelled: true) : .cancelled)
        case .interrupted:
            if started { await port.stop(transfer) }
            return .ended(started ? .unconfirmed(cancelled: false) : .interrupted)
        case .timedOut:
            if started { await port.stop(transfer) }
            return .ended(started ? .unconfirmed(cancelled: false) : .failed(.noResponse))
        case .failed(let issue):
            if started { await port.stop(transfer) }
            return .ended(.failed(issue))
        case .macEnded:
            if started { await port.stop(transfer) }
            return .ended(.failed(.protocolError))
        }
    }

    /// Receives the file at `path` on the Mac into `file` (empty, private staging).
    func download(_ id: UUID, path: String, into file: URL, token: AccessoryToken,
                  progress: @escaping @Sendable (UInt64, UInt64?) -> Void) async -> EngineResult {
        guard active == nil else { return .ended(.failed(.busy)) }
        guard await port.accepts() else { return .ended(.failed(.unavailable)) }
        guard active == nil else { return .ended(.failed(.busy)) }
        let transfer = begin(id, .fromMac, token, total: nil, progress)
        let watchdog = Task { await watch(transfer) }
        defer { watchdog.cancel(); active = nil }
        guard let start = try? FileCopyWire.start(.startSend, transfer: transfer, path: path) else {
            return .ended(.failed(.invalidName))
        }
        guard let handle = try? FileHandle(forWritingTo: file) else { return .ended(.failed(.storage(EIO))) }
        active?.file = handle
        active?.fileURL = file
        _ = await submit(start, marking: .start)
        let ending = await awaitEnding()
        let started = active?.startSubmitted == true
        let item = active?.item, received = active?.received ?? 0
        active?.file = nil
        switch ending {
        case .macEnded(0):
            // Complete only with every announced byte (data and resource fork) received and
            // exactly the data fork on disk, closed and synced.
            guard let item, received == item.dataBytes + item.resourceForkBytes else {
                try? handle.close()
                return .ended(.failed(.incomplete))
            }
            let length: UInt64
            do {
                try handle.synchronize()
                length = try handle.seekToEnd()
                try handle.close()
            } catch {
                try? handle.close()
                return .ended(.failed(Self.issue(error)))
            }
            guard length == item.dataBytes else { return .ended(.failed(.incomplete)) }
            if let modified = item.modified {
                try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path(percentEncoded: false))
            }
            return .downloaded(StagedDownload(url: file, name: item.name, size: length))
        case .macEnded(let status):
            try? handle.close()
            return .ended(.failed(.macCouldNotSend(status)))
        case .cancelled, .interrupted, .timedOut, .failed, .macSaved:
            try? handle.close()
            if started { await port.stop(transfer) }
            switch ending {
            case .cancelled: return .ended(.cancelled)
            case .interrupted: return .ended(.interrupted)
            case .timedOut: return .ended(.failed(.noResponse))
            case .failed(let issue): return .ended(.failed(issue))
            default: return .ended(.failed(.protocolError))
            }
        }
    }

    /// One 0x22 message from the control reader. Messages of any other than
    /// the active transfer are ignored, so a stopped transfer's late records
    /// never fail anything.
    func receive(_ message: FileCopyWire.Message) {
        guard let current = active, current.transfer == message.transfer, current.ending == nil else {
            ignoredMessages += 1
            return
        }
        guard message.version == FileCopyWire.version else { end(.failed(.protocolError)); return }
        let command = FileCopyWire.Command(rawValue: message.command)
        let expected = switch (command, current.direction) {
        case (.receiverDone, .toMac), (.end, .fromMac), (.itemInfo, .fromMac), (.newItem, .fromMac),
             (.data, .fromMac), (.compressedData, .fromMac): true
        default: false
        }
        // Only this direction's exchange counts as activity: other chatter never
        // keeps a silent transfer from timing out.
        guard expected else { ignoredMessages += 1; return }
        active?.lastActivity = .now
        switch (command, current.direction) {
        case (.receiverDone, .toMac):
            guard let result = try? FileCopyWire.ReceiverResult(message.body) else { end(.failed(.protocolError)); return }
            guard result.status == 0 else { end(.macSaved(result.status, result.name)); return }
            switch current.end {
            case .submitted: end(.macSaved(0, result.name))
            case .submitting: if current.heldSave == nil { active?.heldSave = result }   // decided when End's send returns
            case .notSubmitted: end(.failed(.protocolError))     // before this side ended the item: not its result
            }
        case (.end, .fromMac):
            guard let status = try? FileCopyWire.endStatus(message.body) else { end(.failed(.protocolError)); return }
            end(.macEnded(status))
        case (.itemInfo, .fromMac):
            guard let info = try? FileCopyWire.ItemInfo(message.body) else { end(.failed(.protocolError)); return }
            if info.folders != 0 || info.files > 1 { end(.failed(.notRegularFile)) }
        case (.newItem, .fromMac):
            guard current.item == nil else { end(.failed(.notRegularFile)); return }     // a second item
            guard let item = try? FileCopyWire.ItemRecord(message.body) else { end(.failed(.protocolError)); return }
            guard item.kind == .file, item.level == 0 else { end(.failed(.notRegularFile)); return }
            guard FileTransferStorage.isValidName(item.name) else { end(.failed(.invalidName)); return }
            guard item.resourceForkBytes <= UInt64.max - item.dataBytes else { end(.failed(.protocolError)); return }
            if let url = current.fileURL, !FileTransferStorage.hasSpace(for: item.dataBytes, near: url) {
                end(.failed(.insufficientSpace)); return
            }
            active?.item = item
            active?.total = item.dataBytes
            current.progress(0, item.dataBytes)
        case (.data, .fromMac):
            guard let payload = try? FileCopyWire.dataPayload(message.body) else { end(.failed(.protocolError)); return }
            write(payload)
        case (.compressedData, .fromMac):
            guard let chunk = try? FileCopyWire.CompressedChunk(message.body), let item = current.item else {
                end(.failed(.protocolError)); return
            }
            let remaining = item.dataBytes + item.resourceForkBytes - current.received
            guard chunk.inflatedLength <= Self.maximumInflated, UInt64(chunk.inflatedLength) <= remaining else {
                end(.failed(.protocolError)); return
            }
            if current.inflater == nil { active?.inflater = try? StreamInflater() }
            guard let inflater = active?.inflater,
                  let bytes = try? inflater.inflate(chunk.compressed, exactly: chunk.inflatedLength) else {
                end(.failed(.protocolError)); return
            }
            write(bytes[...])
        default:
            break                                   // excluded above
        }
    }

    // MARK: private

    private func begin(_ id: UUID, _ direction: TransferDirection, _ token: AccessoryToken, total: UInt64?,
                       _ progress: @escaping @Sendable (UInt64, UInt64?) -> Void) -> UInt32 {
        lastTransfer = lastTransfer == .max ? 1 : lastTransfer + 1     // nonzero, distinct among open transfers
        active = Active(id: id, transfer: lastTransfer, direction: direction, token: token, progress: progress, total: total)
        if cancelledEarly == id { cancelledEarly = nil; end(.cancelled) }
        return lastTransfer
    }

    private func end(_ ending: Ending) {
        guard active != nil, active?.ending == nil else { return }
        active?.ending = ending
        let waiter = active?.waiter
        active?.waiter = nil
        waiter?.resume(returning: ending)
    }

    private func awaitEnding() async -> Ending {
        if let ending = active?.ending { return ending }
        return await withCheckedContinuation { continuation in
            if active == nil { continuation.resume(returning: .interrupted) } else { active?.waiter = continuation }
        }
    }

    /// Ends the transfer once nothing has moved for the response timeout.
    private func watch(_ transfer: UInt32) async {
        let tick = min(responseTimeout / 4, .seconds(1))
        while !Task.isCancelled {
            try? await Task.sleep(for: tick)
            guard let current = active, current.transfer == transfer, current.ending == nil else { return }
            if ContinuousClock.now - current.lastActivity > responseTimeout { end(.timedOut) }
        }
    }

    /// One accessory write of the active transfer; false once the transfer has ended.
    /// A full accessory budget is waited out (bounded by the response timeout), never queued.
    /// A marked message is marked before the send is awaited (the Mac may act on it
    /// before the send returns) and unmarked only when it was certainly never sealed.
    private func submit(_ message: [UInt8], marking mark: Mark = .none) async -> Bool {
        guard let token = active?.token else { return false }
        let deadline = ContinuousClock.now + responseTimeout
        while active?.ending == nil {
            switch mark {
            case .start: active?.startSubmitted = true
            case .end: active?.end = .submitting
            case .none: break
            }
            let outcome = await port.send(message, token)
            if outcome != .submitted, outcome != .failed {          // never sealed
                switch mark {
                case .start: active?.startSubmitted = false
                case .end:
                    active?.end = .notSubmitted
                    // A success reported during an attempt that was never sealed answers no End of
                    // this item, neither this attempt nor a later one: it is discarded, and instead
                    // of retrying End after `.busy` the exchange ends as a protocol failure.
                    if active?.heldSave != nil {
                        active?.heldSave = nil
                        if outcome == .busy { end(.failed(.protocolError)); return false }
                    }
                case .none: break
                }
            }
            switch outcome {
            case .submitted:
                if mark == .end { active?.end = .submitted }
                active?.lastActivity = .now
                return active?.ending == nil
            case .busy where ContinuousClock.now < deadline:
                try? await Task.sleep(for: .milliseconds(10))
            case .busy:
                end(.failed(.busy))
                return false
            case .tooLarge:
                end(.failed(.protocolError))
                return false
            case .cancelled, .unavailable:
                end(.interrupted)                   // revoked or the session ended
                return false
            case .failed:
                end(.interrupted)                   // the session fails; delivery is unknown
                return false
            }
        }
        return false
    }

    /// Writes the data fork part of `payload`; resource fork bytes, which follow it, are counted and dropped.
    private func write(_ payload: ArraySlice<UInt8>) {
        guard let current = active, let item = current.item, let file = current.file else {
            end(.failed(.protocolError)); return
        }
        let total = item.dataBytes + item.resourceForkBytes
        guard UInt64(payload.count) <= total - current.received else { end(.failed(.protocolError)); return }
        let dataLeft = item.dataBytes > current.received ? item.dataBytes - current.received : 0
        let keep = Int(min(UInt64(payload.count), dataLeft))
        if keep > 0 {
            do { try file.write(contentsOf: Data(payload.prefix(keep))) } catch {
                end(.failed(Self.issue(error))); return
            }
        }
        active?.received = current.received + UInt64(payload.count)
        report(min(current.received + UInt64(payload.count), item.dataBytes))
    }

    private func report(_ done: UInt64) {
        guard let current = active else { return }
        guard done == current.total || done >= current.reported + Self.progressStep else { return }
        active?.reported = done
        current.progress(done, current.total)
    }

    static func issue(_ error: any Error) -> TransferIssue {
        if let storage = error as? TransferStorageError {
            switch storage {
            case .invalidName: return .invalidName
            case .notRegularFile: return .notRegularFile
            case .unavailableFolder: return .storage(ENOTDIR)
            case .cannotReplace: return .cannotReplace
            case .insufficientSpace: return .insufficientSpace
            case .io(let code): return code == ENOSPC ? .insufficientSpace : .storage(code)
            }
        }
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileWriteOutOfSpace.rawValue { return .insufficientSpace }
        if error.domain == NSPOSIXErrorDomain { return error.code == Int(ENOSPC) ? .insufficientSpace : .storage(Int32(error.code)) }
        return .storage(EIO)
    }
}

// MARK: per-session owner

@MainActor @Observable
final class FileTransfers {
    /// Operations that may wait behind the active one: queued transfers and a
    /// received file waiting for the user's choice, together.
    static let queueLimit = 32
    /// Finished transfers kept in the list.
    static let historyLimit = 64
    static let noticeDuration: Duration = .seconds(4)

    struct Conflict: Identifiable, Equatable {
        let id: UUID
        let name: String
        let canReplace: Bool
    }

    /// The files of one Mac drag as the user is shown them: the explicit selection a download starts from.
    struct MacSelection: Equatable, Sendable {
        let drag: UInt32
        let items: [DragWire.Item]
        /// The drag ended on the Mac; the selection stays for an explicit copy.
        var ended = false
    }

    private(set) var transfers: [FileTransfer] = []
    private(set) var isAuthorized = false
    /// Whether the Mac accepts native file copy in this session (nil: not known yet).
    private(set) var macAccepts: Bool?
    /// The Mac's latest drag of files under the current grant (nil: none, or dismissed).
    private(set) var macSelection: MacSelection?
    /// A received file whose name is taken in Download, waiting for the user's choice.
    /// While it waits, no further transfer starts.
    private(set) var conflict: Conflict?
    private(set) var notice: String?

    @ObservationIgnored nonisolated let engine: FileCopyEngine
    @ObservationIgnored private let storage: FileTransferStorage
    @ObservationIgnored private let accepts: @Sendable () async -> Bool
    @ObservationIgnored private var authorization: FeatureAuthorization?
    @ObservationIgnored private var ended = false
    @ObservationIgnored private var jobs: [Job] = []
    @ObservationIgnored private var running: UUID?
    @ObservationIgnored private var undecided: [Undecided] = []
    /// A drag the user dismissed or copied while it lasted: its repeated reports stay
    /// hidden until it ends. The Mac can give each of its drags the same number, so
    /// a drag's end, not its number, separates it from the next one.
    @ObservationIgnored private var dismissedDrag: UInt32?
    @ObservationIgnored private var noticeSerial: UInt64 = 0
    /// Transfers that ended while the features were revoked (the person was
    /// away): how many, and the line of the latest. Told at the next grant.
    @ObservationIgnored private var untold: (count: Int, line: String)?

    private struct Job {
        enum Kind { case upload(StagedUpload), download(path: String) }
        let id: UUID
        let kind: Kind
        let folder: URL
        let authorization: FeatureAuthorization
    }

    private struct Undecided {
        let id: UUID
        let staged: StagedDownload
        let folder: URL
        let authorization: FeatureAuthorization
    }

    init(port: FileCopyPort, storage: FileTransferStorage = .shared, responseTimeout: Duration = .seconds(60)) {
        engine = FileCopyEngine(port: port, responseTimeout: responseTimeout)
        self.storage = storage
        accepts = port.accepts
    }

    // MARK: lifetime

    func grant(_ granted: FeatureAuthorization) {
        guard !ended else { return }
        authorization = granted
        isAuthorized = true
        if let untold {
            self.untold = nil
            post(untold.count == 1 ? untold.line
                 : String(localized: "\(untold.count) transfers ended while Vicinia was in the background. Open Files › Transfers for each one."))
        }
        let accepts = self.accepts
        Task { [weak self] in
            let value = await accepts()
            guard let self, self.authorization == granted else { return }
            self.macAccepts = value
        }
    }

    func revoke(_ reason: RevocationReason) { stopAll() }

    func end() {
        ended = true
        stopAll()
    }

    /// Nothing waiting survives a revocation, and nothing of it is published.
    private func stopAll() {
        authorization = nil
        isAuthorized = false
        macSelection = nil
        dismissedDrag = nil                             // its end would come under the revoked grant, ignored
        conflict = nil
        for job in jobs {
            storage.discard(job.folder)
            finish(job.id, .interrupted)
        }
        jobs.removeAll()
        for pending in undecided {
            storage.discard(pending.folder)
            finish(pending.id, .interrupted)
        }
        undecided.removeAll()
        if running != nil {
            let engine = self.engine
            Task { await engine.interrupt() }
        }
    }

    // MARK: commands

    /// Called inside the picker callback: the system's copies last only until it returns.
    func upload(_ picked: [URL]) {
        guard let authorization, !ended, !picked.isEmpty, admit(picked.count) else { return }
        for url in picked {
            var entry = FileTransfer(id: UUID(), direction: .toMac, name: url.lastPathComponent)
            do {
                let folder = try storage.makeOperationFolder()
                do {
                    let staged = try storage.stageUpload(url, in: folder)
                    entry.total = staged.size
                    jobs.append(Job(id: entry.id, kind: .upload(staged), folder: folder, authorization: authorization))
                } catch {
                    storage.discard(folder)
                    throw error
                }
            } catch {
                entry.state = .done(.failed(FileCopyEngine.issue(error)))
            }
            add(entry)
        }
        pump()
    }

    /// Copies into Download exactly the selection the user was shown; refused when
    /// that selection was replaced or withdrawn meanwhile. Returns whether it was queued.
    @discardableResult
    func downloadMacSelection(_ shown: MacSelection) -> Bool {
        guard let authorization, !ended else { return false }
        guard let current = macSelection, current.drag == shown.drag, current.items == shown.items else {
            post(String(localized: "The selection on the Mac changed. Check it and try again."))
            return false
        }
        guard admit(current.items.count) else { return false }
        macSelection = nil
        dismissedDrag = current.ended ? nil : current.drag  // copied: not offered again while it lasts
        for item in current.items {
            var entry = FileTransfer(id: UUID(), direction: .fromMac, name: item.name)
            if item.isFolder {
                entry.state = .done(.failed(.notRegularFile))
            } else {
                do {
                    jobs.append(Job(id: entry.id, kind: .download(path: item.path), folder: try storage.makeOperationFolder(),
                                    authorization: authorization))
                } catch {
                    entry.state = .done(.failed(FileCopyEngine.issue(error)))
                }
            }
            add(entry)
        }
        pump()
        return true
    }

    /// Hides the selection; further reports of the same drag stay hidden until it ends.
    func dismissMacSelection() {
        if let selection = macSelection { dismissedDrag = selection.ended ? nil : selection.drag }
        macSelection = nil
    }

    /// Idempotent; a finished transfer is unchanged.
    func cancel(_ id: UUID) {
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            let job = jobs.remove(at: index)
            storage.discard(job.folder)
            finish(id, .cancelled)
        } else if undecided.contains(where: { $0.id == id }) {
            decide(id, nil)
        } else if running == id {
            let engine = self.engine
            Task { await engine.cancel(id) }
        }
    }

    /// The user's choice for the pending conflict; nil cancels (nothing is saved).
    func resolveConflict(_ choice: CollisionChoice?) {
        guard let conflict else { return }
        decide(conflict.id, choice)
    }

    func clearFinished() { transfers.removeAll { $0.isFinished } }

    /// One drag report, decoded off the main actor, with the accessory grant that
    /// was current when it arrived: a report from before a revocation never
    /// reaches a later grant. A report without usable files withdraws the selection.
    func macDragged(_ decoded: DragWire.Decoded, under token: AccessoryToken?) {
        guard let authorization, token == authorization.accessoryToken else { return }
        switch decoded {
        case .items(let drag, let items):
            guard drag != dismissedDrag else { return }
            macSelection = items.isEmpty ? nil : MacSelection(drag: drag, items: items)
        case .ended(let drag):
            if macSelection?.drag == drag { macSelection?.ended = true }
            if dismissedDrag == drag { dismissedDrag = nil }   // over: a later report is a new drag
        case .ignored:
            break
        }
    }

    /// A drag report too large to read: its files are unknown, so the earlier selection is withdrawn.
    func macDragDiscarded(under token: AccessoryToken?) {
        guard let authorization, token == authorization.accessoryToken else { return }
        macSelection = nil
    }

    // MARK: private

    private func admit(_ count: Int) -> Bool {
        guard jobs.count + undecided.count + count <= Self.queueLimit else {
            post(String(localized: "Up to \(Self.queueLimit) files can wait to be copied."))
            return false
        }
        return true
    }

    /// Starts the next transfer of the current grant; paused while a received file waits for a choice.
    private func pump() {
        guard running == nil, conflict == nil, let authorization, !ended,
              let index = jobs.firstIndex(where: { $0.authorization == authorization }) else { return }
        let job = jobs.remove(at: index)
        running = job.id
        update(job.id) { $0.state = .active }
        let id = job.id, engine = self.engine
        let progress: @Sendable (UInt64, UInt64?) -> Void = { [weak self] done, total in
            Task { @MainActor in self?.progress(id, done, total) }
        }
        let token = job.authorization.accessoryToken
        let run: @Sendable () async -> EngineResult
        switch job.kind {
        case .upload(let file):
            run = { await engine.upload(id, file, token: token, progress: progress) }
        case .download(let path):
            let file: URL
            do { file = try storage.makeDownloadFile(in: job.folder) } catch {
                running = nil
                storage.discard(job.folder)
                finish(id, .failed(FileCopyEngine.issue(error)))
                pump()
                return
            }
            run = { await engine.download(id, path: path, into: file, token: token, progress: progress) }
        }
        let storage = self.storage
        Task { [weak self] in
            let result = await run()
            // The session view, and this owner with it, can be gone before the
            // engine returns: nothing is published then, and only this
            // operation's staging is removed.
            guard let self else { return storage.discard(job.folder) }
            complete(job, result)
        }
    }

    private func complete(_ job: Job, _ result: EngineResult) {
        running = nil
        switch result {
        case .uploaded(let name):
            storage.discard(job.folder)
            finish(job.id, .completed(savedName: name))         // the Mac's report: a fact even if revoked since
        case .downloaded(let staged):
            if authorization == job.authorization {
                undecided.append(Undecided(id: job.id, staged: staged, folder: job.folder, authorization: job.authorization))
                presentNextConflict()
            } else {
                storage.discard(job.folder)
                finish(job.id, .interrupted)
            }
        case .ended(let outcome):
            storage.discard(job.folder)
            finish(job.id, outcome)
        }
        pump()
    }

    /// Publishes received files in order; a taken name waits for the user.
    private func presentNextConflict() {
        while conflict == nil, let pending = undecided.first {
            let existing: (name: String, isRegularFile: Bool)?
            do { existing = try storage.existing(pending.staged.name) } catch {
                undecided.removeFirst()
                storage.discard(pending.folder)
                finish(pending.id, .failed(FileCopyEngine.issue(error)))
                continue
            }
            if let existing {
                conflict = Conflict(id: pending.id, name: pending.staged.name, canReplace: existing.isRegularFile)
                update(pending.id) { $0.state = .deciding }
            } else {
                undecided.removeFirst()
                publish(pending, choice: nil)
            }
        }
    }

    private func decide(_ id: UUID, _ choice: CollisionChoice?) {
        guard let index = undecided.firstIndex(where: { $0.id == id }) else { return }
        let pending = undecided.remove(at: index)
        if conflict?.id == id { conflict = nil }
        if let choice, authorization == pending.authorization {
            publish(pending, choice: choice)
        } else {
            storage.discard(pending.folder)
            finish(id, authorization == pending.authorization ? .cancelled : .interrupted)
        }
        presentNextConflict()
        pump()                                          // the queue resumes once the choice is made
    }

    /// The effect boundary of a download: only under the grant it was queued with.
    private func publish(_ pending: Undecided, choice: CollisionChoice?) {
        defer { storage.discard(pending.folder) }
        guard authorization == pending.authorization else { finish(pending.id, .interrupted); return }
        do {
            finish(pending.id, .completed(savedName: try storage.publish(pending.staged.url, as: pending.staged.name,
                                                                         size: pending.staged.size, choice: choice)))
        } catch {
            finish(pending.id, .failed(FileCopyEngine.issue(error)))
        }
    }

    private func progress(_ id: UUID, _ done: UInt64, _ total: UInt64?) {
        update(id) { transfer in
            guard !transfer.isFinished, transfer.state != .deciding else { return }
            if let total { transfer.total = total }
            transfer.transferred = max(transfer.transferred, done)
            if let total = transfer.total, transfer.transferred >= total, transfer.state == .active { transfer.state = .finishing }
        }
    }

    private func add(_ transfer: FileTransfer) {
        if transfer.isFinished { tell(transfer) }       // refused before it started
        transfers.append(transfer)
        if transfers.count > Self.historyLimit, let index = transfers.firstIndex(where: \.isFinished) {
            transfers.remove(at: index)
        }
    }

    private func finish(_ id: UUID, _ outcome: TransferOutcome) {
        guard let index = transfers.firstIndex(where: { $0.id == id }), !transfers[index].isFinished else { return }
        transfers[index].state = .done(outcome)
        tell(transfers[index])
    }

    /// How a transfer ended, as a notice: the list of transfers is shown only
    /// when the person asks for it, so every outcome is told where they are
    /// looking. Not a transfer the person cancelled or chose not to save:
    /// that is their own choice, made where its result shows. One that ends
    /// while the features are revoked is told at the next grant of the same
    /// session; nothing is told once the session ended.
    private func tell(_ transfer: FileTransfer) {
        guard !ended, transfer.state != .done(.cancelled) else { return }
        // A saved file's status names it already.
        let line: String = if case .done(.completed) = transfer.state { transfer.status }
                           else { "\(transfer.name) — \(transfer.status)" }
        guard isAuthorized else {
            untold = ((untold?.count ?? 0) + 1, line)
            return
        }
        post(line)
    }

    private func update(_ id: UUID, _ change: (inout FileTransfer) -> Void) {
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[index])
    }

    private func post(_ text: String) {
        noticeSerial &+= 1
        let serial = noticeSerial
        notice = text
        Task { [weak self] in
            try? await Task.sleep(for: Self.noticeDuration)
            if let self, self.noticeSerial == serial { self.notice = nil }
        }
    }
}

extension FileTransfers {
    /// The control reader's handler. Every event is awaited: copy messages keep
    /// the reader at the pace of the local writes, and drag reports reach the
    /// owner in the order the Mac sent them. Drags are decoded off the main actor
    /// and carry the accessory grant current when they arrived.
    nonisolated static func reader(engine: FileCopyEngine, owner: FileTransfers, gate: AccessoryGate)
        -> @Sendable (FileEvent) async -> Void {
        { [weak owner] event in
            switch event {
            case .copy(let message):
                await engine.receive(message)
            case .drag(let bytes):
                let token = gate.token
                let decoded = DragWire.decode(bytes)
                await owner?.macDragged(decoded, under: token)
            case .dragOversize:
                let token = gate.token
                await owner?.macDragDiscarded(under: token)
            case .dropDestination:
                break                               // this client starts no drag
            }
        }
    }
}

// MARK: text

extension FileTransfer {
    /// Short, truthful status for the transfer list.
    var status: String {
        switch state {
        case .waiting: String(localized: "Waiting")
        case .active: direction == .toMac ? String(localized: "Sending to the Mac…") : String(localized: "Receiving from the Mac…")
        case .finishing: direction == .toMac ? String(localized: "Waiting for the Mac to confirm…") : String(localized: "Saving…")
        case .deciding: String(localized: "A file with this name is already in Download")
        case .done(let outcome): outcome.message(direction)
        }
    }
}

extension TransferOutcome {
    func message(_ direction: TransferDirection) -> String {
        switch self {
        case .completed(let name):
            direction == .toMac ? String(localized: "Saved on the Mac's Desktop as “\(name)”")
                : String(localized: "Saved in Files › Vicinia › Download as “\(name)”")
        case .failed(let issue): issue.message(direction)
        case .cancelled: String(localized: "Cancelled; nothing was saved")
        case .interrupted: String(localized: "Interrupted; nothing was saved")
        case .unconfirmed(let cancelled):
            cancelled ? String(localized: "Cancelled; the Mac may keep part of the file")
                : String(localized: "Not confirmed; check the Mac's Desktop")
        }
    }
}

extension TransferIssue {
    /// Never claims that nothing was saved where the Mac may have saved something:
    /// an upload's failure after its start may have left a file on the Mac.
    func message(_ direction: TransferDirection) -> String {
        switch self {
        case .protocolError where direction == .toMac:
            String(localized: "The Mac's answer wasn't understood; check the Mac's Desktop")
        case .unavailable: String(localized: "This Mac doesn't accept file copy in this session")
        case .notRegularFile: String(localized: "Only files can be copied, not folders, packages or links")
        case .invalidName: String(localized: "The file name can't be used")
        case .macCouldNotSave(let status): String(localized: "The Mac couldn't save the file (status \(Int(status)))")
        case .macCouldNotSend(-43): String(localized: "The file is no longer there on the Mac")
        case .macCouldNotSend(let status) where [-54, -61, -5000].contains(status):
            String(localized: "The Mac doesn't allow reading this file")
        case .macCouldNotSend(let status): String(localized: "The Mac couldn't send the file (error \(Int(status)))")
        case .incomplete: String(localized: "The file arrived incomplete; nothing was saved")
        case .protocolError: String(localized: "The Mac's answer wasn't understood; nothing was saved")
        case .storage(let code): String(localized: "This device couldn't store the file (error \(Int(code)))")
        case .insufficientSpace: String(localized: "Not enough storage on this device")
        case .cannotReplace: String(localized: "Only a file can be replaced")
        case .busy: String(localized: "The connection stayed busy; try again")
        case .noResponse: String(localized: "The Mac didn't respond")
        }
    }
}
