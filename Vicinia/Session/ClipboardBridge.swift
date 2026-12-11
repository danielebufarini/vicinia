// Vicinia — shared clipboard between this device and the current Mac,
// over the native Screen Sharing pasteboard messages of `ClipboardWire`.
// SPDX-License-Identifier: MIT
//
// Ownership: one bridge per live session, registered with its
// `SessionLifetime`; every effect needs the current `FeatureAuthorization`
// and is re-checked after each suspension, before the network write and
// before the pasteboard write. State is serial on the main actor.
//
// Clipboard policy:
// - Nothing leaves this device unless the user asks: Send Clipboard to Mac
//   (the system paste control), or a paste on the desktop while automatic
//   sync is on. The bridge never reads the pasteboard on its own: the read
//   behind a paste is the one the system's paste action or paste control
//   allows, and it is made only when the content is needed.
// - Automatic sync is opt-in. While it is on, the Mac's clipboard is fetched
//   whenever the Mac announces a change, and a paste first brings this
//   device's clipboard to the Mac when it may be the newer copy. Manual Send
//   and Receive always work.
// - A paste brings nothing over, and the Mac pastes what it has, when this
//   device cannot hold a newer copy: the clipboard still carries the mark of
//   content the app wrote from a Mac, it holds nothing shareable, or its
//   change count equals the one noted when the Mac last announced a copy of
//   its own, when content was last sent, written or refused, or when a copy
//   shortcut last went to the Mac. Only equal counts are evidence: the count
//   also advances without a copy, so an advance leads to a read, never to a
//   send by itself.
// - Otherwise the paste reads the clipboard. Content the bridge already read
//   for the Mac, and then sent or kept back, is not newer: the Mac pastes
//   what it has. Other content is sent, and the Mac's paste follows only once
//   the message is handed to the network. At the first paste of a session the
//   content is therefore taken as the newer copy: nothing tells it from an
//   older one.
// - The exception is a clipboard the Mac announced and this device does not
//   hold (unsupported, too large, not applied). Content is then sent only
//   when it is certainly a later copy: it differs from what the device held
//   at the announcement (the app's mark, or content the bridge had read at
//   that same change count) or from what the bridge has read since.
//   Otherwise which copy is newer cannot be told: the paste sends nothing,
//   pastes nothing and says so, once; explicit Send still sends.
// - A paste whose content is not sent pastes nothing, so the Mac never
//   pastes other content in its place unannounced. Once the user was told
//   why, a paste repeated on the unchanged clipboard pastes what the Mac has.
// - Automatic receive protects newer local copies. Explicit receive may
//   replace a copy made while waiting. Both keep local content if a send
//   intervened or is active, and request again if the Mac announced a newer
//   copy. Messages travel in one ordered stream, so an answer can reflect
//   only this bridge's sends that precede its request. The answer resolves
//   those outstanding echoes (bounded). An echo is never applied
//   automatically, whatever was copied since; a resolved echo never
//   suppresses a later identical Mac copy.
// - Ordering: a send's place in wire order and its local work are fixed
//   together, when it is queued. Its outcome is recorded in the step that
//   learns it, before any later message or anything awaiting the send resumes.
//   Any answer that can reflect the send therefore finds it recorded. A
//   submitted send stays an expected echo across a background revocation; a
//   memory reset (lock, end) discards it.
// - Answers: the Mac's answers carry no request identity. A fetch takes
//   one only once its own request is dispatched: every earlier message is done
//   and the request is handed to the session writer next. An answer before
//   then may be unsolicited or stale and is ignored. A request
//   that is not submitted ends the fetch in the step that learns it. A request
//   whose fetch was abandoned while it waited is never sent.
// - Each session starts from nothing: no count, content, fingerprint or
//   pending operation crosses sessions. Only the mark on the pasteboard
//   itself outlives one, and it says nothing but "written from a Mac".
// - Empty, unsupported, malformed or oversize content never replaces a
//   valid clipboard. Nothing is persisted or logged; fingerprints live in memory only.

import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

/// The local pasteboard as the bridge uses it (the general pasteboard in the app).
@MainActor protocol LocalPasteboard: AnyObject {
    /// Readable without a paste prompt.
    var changeCount: Int { get }
    /// Whether shareable content may be present, checked without a paste prompt.
    var mayHaveShareableContent: Bool { get }
    /// Whether the content is still what `write` put there, checked without a
    /// paste prompt: anything copied since removes the mark.
    var holdsMacContent: Bool { get }
    /// Reads the items. Outside the system's paste action the system may ask
    /// the user; empty when not allowed.
    func itemProviders() -> [NSItemProvider]
    /// Replaces the pasteboard with these items, marked as written from a
    /// Mac, on this device only.
    func write(_ items: [ClipboardItem])
}

@MainActor final class SystemPasteboard: LocalPasteboard {
    private let board: UIPasteboard
    /// The general pasteboard in the app; a test uses one of its own.
    init(_ board: UIPasteboard = .general) { self.board = board }
    var changeCount: Int { board.changeCount }
    var mayHaveShareableContent: Bool {
        board.hasStrings || board.hasURLs || board.hasImages
            || board.contains(pasteboardTypes: [ClipboardFormats.rtf, ClipboardFormats.html])
    }
    var holdsMacContent: Bool { board.contains(pasteboardTypes: [ClipboardFormats.fromMac]) }
    func itemProviders() -> [NSItemProvider] { board.itemProviders }
    func write(_ items: [ClipboardItem]) {
        var objects = items.map(Self.objects)
        // The mark is one more representation of the first item: it carries
        // nothing and goes with the content when anything else is copied.
        if !objects.isEmpty { objects[0][ClipboardFormats.fromMac] = Data([1]) }
        // Local only: content of the Mac is not handed on to Universal Clipboard.
        board.setItems(objects, options: [.localOnly: true])
    }

    private static func objects(_ item: ClipboardItem) -> [String: Any] {
        item.reduce(into: [:]) { out, entry in
            switch entry.key {
            case ClipboardFormats.text: out[entry.key] = String(data: entry.value, encoding: .utf8)
            case ClipboardFormats.url: out[entry.key] = String(data: entry.value, encoding: .utf8).flatMap(URL.init(string:))
            default: out[entry.key] = entry.value
            }
        }
    }
}

/// Loads, per local item, one representation of each kind: one text
/// spelling, the link, RTF, HTML and one image — the provider's
/// highest-fidelity compressed type (its own bytes), TIFF only without one.
/// Equivalent spellings are never all loaded: each load may make UIKit
/// convert. An image is checked from its file (size, then header) before its
/// bytes are read; one that does not fit is left out and the rest of the item
/// is kept. A representation that fails to load is reported, never taken for
/// an empty clipboard. The item providers stay on the main actor; their data
/// arrives on their own queues.
@MainActor
enum LocalClipboardReader {
    struct Loaded: Sendable {
        var items: [ClipboardItem]
        /// Bytes of the largest image left out because it did not fit (nil: none).
        var omittedImage: Int?
    }

    static func load(_ providers: [NSItemProvider], limits: ClipboardLimits, deadline: ClipboardReadDeadline)
        async throws(ClipboardReadStop) -> Result<Loaded, ClipboardIssue> {
        try deadline.check()
        guard providers.count <= limits.items else { return .failure(.tooManyItems(limit: limits.items)) }
        var loaded = Loaded(items: [], omittedImage: nil)
        var total = 0, failures = 0
        for provider in providers {
            let registered = provider.registeredTypeIdentifiers
            var item = ClipboardItem()
            text: for type in ClipboardFormats.localText where registered.contains(type) {
                guard let data = try await data(of: provider, type: type, deadline: deadline) else { failures += 1; continue }
                guard String(data: data, encoding: .utf8) != nil else { continue }
                item[type] = data                                // one spelling only
                break text
            }
            for type in [ClipboardFormats.url, ClipboardFormats.rtf, ClipboardFormats.html] where registered.contains(type) {
                guard let data = try await data(of: provider, type: type, deadline: deadline) else { failures += 1; continue }
                item[type] = data
            }
            total += item.values.reduce(0) { $0 + $1.count }
            // Bounded by what is kept: the local pasteboard gives no size before loading text.
            guard total <= limits.archive else { return .failure(.tooLarge(bytes: total, limit: limits.archive)) }
            if let type = registered.first(where: ClipboardFormats.compressedImages.contains)
                ?? registered.first(where: ClipboardFormats.images.contains) {
                switch try await image(of: provider, type: type, budget: limits.archive - total, limits: limits, deadline: deadline) {
                case .loaded(let data): item[type] = data; total += data.count
                case .tooLarge(let bytes): loaded.omittedImage = max(loaded.omittedImage ?? 0, bytes)
                case .invalid: break                             // not what it claims, or beyond the decoded-image bounds
                case .failed: failures += 1
                }
            }
            loaded.items.append(item)
        }
        try deadline.check()
        if loaded.omittedImage == nil, loaded.items.allSatisfy(\.isEmpty) {
            if failures > 0 { return .failure(.unreadable) }               // never taken for an empty clipboard
            if providers.contains(where: { !$0.registeredTypeIdentifiers.isEmpty }) { return .failure(.unsupported) }
        }
        return .success(loaded)
    }

    /// nil: the representation could not be loaded.
    private static func data(of provider: NSItemProvider, type: String, deadline: ClipboardReadDeadline)
        async throws(ClipboardReadStop) -> Data? {
        try deadline.check()
        return try await ClipboardProviderRead<Data?>(deadline: deadline).value { read in
            if type == ClipboardFormats.url, provider.canLoadObject(ofClass: NSURL.self) {
                return provider.loadObject(ofClass: NSURL.self) { @Sendable [weak read] object, _ in
                    read?.complete { (object as? NSURL)?.absoluteString.map { Data($0.utf8) } }
                }
            }
            return provider.loadDataRepresentation(forTypeIdentifier: type) { @Sendable [weak read] data, _ in
                read?.complete { data }
            }
        }
    }

    enum ImageLoad: Equatable, Sendable { case loaded(Data), tooLarge(Int), invalid, failed }

    /// The file exists only during the callback: size and header are checked
    /// there, then the bytes are read. A provider that cannot produce a file is
    /// read as data instead, with the same bounds checked right after loading.
    static func image(of provider: NSItemProvider, type: String, budget: Int, limits: ClipboardLimits,
                      deadline: ClipboardReadDeadline = .init()) async throws(ClipboardReadStop) -> ImageLoad {
        try deadline.check()
        let fromFile = try await ClipboardProviderRead<ImageLoad>(deadline: deadline).value { read in
            provider.loadFileRepresentation(forTypeIdentifier: type) { @Sendable [weak read] url, _ in
                read?.complete {
                    guard let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return .failed }
                    guard size <= budget else { return .tooLarge(size) }
                    guard ClipboardFormats.validImage(at: url, type: type, limits: limits) else { return .invalid }
                    guard let data = try? Data(contentsOf: url), data.count == size else { return .failed }
                    return .loaded(data)
                }
            }
        }
        guard fromFile == .failed,
              let data = try await data(of: provider, type: type, deadline: deadline) else { return fromFile }
        guard data.count <= budget else { return .tooLarge(data.count) }
        return ClipboardFormats.validImage(data, type: type, limits: limits) ? .loaded(data) : .invalid
    }
}

@MainActor
@Observable
final class ClipboardBridge {
    /// Off until the user enables it for this Mac.
    static let defaultAutomaticSync = false
    static let noticeDuration: Duration = .seconds(4)
    static let answerTimeout: Duration = .seconds(10)
    /// Sends whose echo may still come back: older ones are forgotten first.
    static let outstandingEchoLimit = 8

    /// Outcome shown to the user; never contains clipboard content.
    enum Notice: Equatable, Sendable {
        case sentToMac, sentWithoutImages, copiedFromMac, alreadyHere
        case nothingToSend, macEmpty
        case unsupportedToSend, unsupportedFromMac, unreadableFromMac, unreadableLocal
        case tooLargeToSend(bytes: Int, limit: Int), tooLargeToReceive(bytes: Int, limit: Int)
        case tooManyItemsToSend(limit: Int), tooManyItemsFromMac(limit: Int)
        case localWorkChanged, macMayBeNewer, busy, noAnswer, unavailable

        @MainActor var message: String {
            let device = UIDevice.current.userInterfaceIdiom == .pad ? String(localized: "iPad") : String(localized: "iPhone")
            func size(_ bytes: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
            return switch self {
            // Sent: handed to the network. The Mac does not acknowledge a pasteboard.
            case .sentToMac: String(localized: "Clipboard sent to the Mac.")
            case .sentWithoutImages:
                String(localized: "Sent to the Mac without its images: they are too large for the Mac session.")
            case .copiedFromMac: String(localized: "Mac clipboard copied to this \(device).")
            case .alreadyHere: String(localized: "This \(device) already has the Mac clipboard.")
            case .nothingToSend: String(localized: "Nothing to send: the clipboard has no text, link, formatted text or image.")
            case .macEmpty: String(localized: "The Mac clipboard is empty. The clipboard of this \(device) was kept.")
            case .unsupportedToSend:
                String(localized: "Not sent: only text, links, formatted text and images can be shared with the Mac.")
            case .unsupportedFromMac:
                String(localized: "The Mac clipboard has no text, link, formatted text or image. The clipboard of this \(device) was kept.")
            case .unreadableFromMac: String(localized: "The Mac clipboard could not be read. The clipboard of this \(device) was kept.")
            case .unreadableLocal: String(localized: "Not sent: the clipboard of this \(device) could not be read.")
            case .tooLargeToSend(let bytes, let limit):
                String(localized: "Not sent: too large for the Mac session (\(size(bytes)); limit \(size(limit))).")
            case .tooLargeToReceive(let bytes, let limit):
                String(localized: "Not copied: the Mac clipboard is too large (\(size(bytes)); limit \(size(limit))).")
            case .tooManyItemsToSend(let limit):
                String(localized: "Not sent: more than \(limit) items were copied.")
            case .tooManyItemsFromMac(let limit):
                String(localized: "Not copied: the Mac clipboard has more than \(limit) items. The clipboard of this \(device) was kept.")
            case .localWorkChanged: String(localized: "Another clipboard operation occurred while receiving. Your clipboard was kept.")
            case .macMayBeNewer:
                String(localized: "Not pasted: the Mac clipboard may be newer than the clipboard of this \(device). Paste again for the Mac clipboard, or use Send Clipboard to Mac from Clipboard in session controls.")
            case .busy: String(localized: "The clipboard is busy. Try again in a moment.")
            case .noAnswer: String(localized: "The Mac did not send its clipboard.")
            case .unavailable: String(localized: "The clipboard is available while the session is active.")
            }
        }
    }

    /// What a paste on the desktop does next.
    enum Paste {
        /// Nothing to bring over: the Mac pastes what it has.
        case now
        /// This device's clipboard is read for the Mac. True: the Mac may
        /// paste, because the content was handed to the network or the Mac
        /// needs none of it. False: nothing is pasted, and a notice says why
        /// unless the session itself is going.
        case after(Task<Bool, Never>)
        /// Nothing is pasted; a notice says why.
        case declined
    }

    private(set) var automaticSync: Bool
    private(set) var isAuthorized = false
    private(set) var notice: Notice?
    /// A paste on the desktop first brings this device's clipboard to the Mac.
    var pasteBringsClipboard: Bool { automaticSync && isAuthorized }

    @ObservationIgnored private var authorization: FeatureAuthorization?
    @ObservationIgnored private var ended = false
    @ObservationIgnored private let pasteboard: any LocalPasteboard
    @ObservationIgnored private let send: @MainActor ([UInt8], FeatureAuthorization) async -> AccessoryOutcome
    @ObservationIgnored private let saveAutomaticSync: @MainActor (Bool) -> Void
    typealias OutboundEncoder = @Sendable ([ClipboardItem], ClipboardLimits, Int) async
        -> Result<ClipboardFormats.Outbound, ClipboardIssue>
    @ObservationIgnored private let encodeOutbound: OutboundEncoder
    @ObservationIgnored private let readDeadline: @MainActor () -> ClipboardReadDeadline
    @ObservationIgnored let limits: ClipboardLimits
    @ObservationIgnored let maxMessage: Int

    /// One copy this bridge handed to the network, at `serial` in wire order.
    private struct SentCopy {
        let fingerprint: ClipboardFingerprint
        let changeCount: Int
        let serial: UInt64
    }

    // Session dedup and freshness memory: in memory only, reset by a device lock.
    @ObservationIgnored private var ownWriteChangeCount: Int?
    /// The change count at which this device's clipboard was last known not
    /// to be newer than the Mac's (nil: not known). Equal counts prove that
    /// nothing was copied here since; any other count proves nothing.
    @ObservationIgnored private var settledCount: Int?
    /// The change count at which the bridge last read this device's clipboard
    /// for the Mac, or wrote it, and what it read then (nil: nothing that can
    /// be sent, or the Mac's content, which is recognised by its mark).
    @ObservationIgnored private var identifiedCount: Int?
    @ObservationIgnored private var identifiedContent: ClipboardFingerprint?
    /// How the Mac's clipboard stands to this device's.
    private enum Remote: Equatable {
        /// Nothing announced that this device does not hold or has not replaced.
        case level
        /// Announced, and not held here. `overKnown`: the bridge could
        /// identify what this device held then, so different content found
        /// later is a later copy. False: it cannot tell.
        case ahead(overKnown: Bool)
    }
    /// Not content: a device lock keeps it, and only forgets what was identified.
    @ObservationIgnored private var remote = Remote.level
    /// Sends not yet resolved by an answer to a later request (bounded, oldest first).
    @ObservationIgnored private var outstandingEchoes: [SentCopy] = []
    @ObservationIgnored private var lastApplied: ClipboardFingerprint?
    @ObservationIgnored private var remoteRevision: UInt64 = 0
    /// The Mac announced a copy while nothing was granted (the session was
    /// kept with its scene in the background): this device's clipboard is not
    /// looked at then, and the announcement is taken up at the next grant.
    @ObservationIgnored private var announcedWhileRevoked = false
    /// Advances when a local send starts and when it is queued for the wire.
    @ObservationIgnored private var localWork: UInt64 = 0
    @ObservationIgnored private var wireSerial: UInt64 = 0
    /// Advances at every memory reset: a send from an earlier epoch is never recorded.
    @ObservationIgnored private var memoryEpoch: UInt64 = 0
    private enum Monitoring { case off, pending, on }
    @ObservationIgnored private var monitoring = Monitoring.off
    private struct LocalSend {
        let id: UInt64
        var task: Task<Bool, Never>?
        var queuedPayload: ClipboardFormats.Outbound?
    }
    @ObservationIgnored private var localSend: LocalSend?
    @ObservationIgnored private var lastLocalSendID: UInt64 = 0
    @ObservationIgnored private var wireTail: Task<AccessoryOutcome, Never>?
    @ObservationIgnored private var noticeSerial: UInt64 = 0

    private struct Fetch {
        let id: UInt64
        var manual: Bool
        let authorization: FeatureAuthorization
        let localChangeCount: Int
        let localWork: UInt64
        let remoteRevision: UInt64
        /// The request's place in wire order.
        let serial: UInt64
        /// Replies are eligible only after this request is dispatched.
        var dispatched = false
    }
    @ObservationIgnored private var fetch: Fetch?
    @ObservationIgnored private var lastFetchID: UInt64 = 0

    init(automaticSync: Bool, pasteboard: any LocalPasteboard, limits: ClipboardLimits = .standard,
         maxMessage: Int = HPSSSession.accessoryBudget,
         send: @escaping @MainActor ([UInt8], FeatureAuthorization) async -> AccessoryOutcome,
         saveAutomaticSync: @escaping @MainActor (Bool) -> Void,
         readDeadline: @escaping @MainActor () -> ClipboardReadDeadline = { .init() },
         encodeOutbound: @escaping OutboundEncoder = ClipboardBridge.encode) {
        self.automaticSync = automaticSync
        self.pasteboard = pasteboard
        self.limits = limits
        self.maxMessage = maxMessage
        self.send = send
        self.saveAutomaticSync = saveAutomaticSync
        self.readDeadline = readDeadline
        self.encodeOutbound = encodeOutbound
    }

    var hasRequestInFlight: Bool { fetch != nil }
    /// Read-only, for tests: sends whose echo may still come back.
    var outstandingEchoCount: Int { outstandingEchoes.count }
    /// Read-only, for tests: a local send is being read, encoded or written.
    var isSending: Bool { localSend != nil }
    /// Read-only, for tests: messages put in wire order so far.
    var messagesQueued: UInt64 { wireSerial }

    // MARK: lifetime

    func grant(_ granted: FeatureAuthorization) {
        guard !ended else { return }
        authorization = granted
        isAuthorized = true
        enableMonitoring()
        if announcedWhileRevoked {
            announcedWhileRevoked = false
            remoteAnnounced(late: true, granted)
        }
    }

    /// Invalidates every pending operation; a device lock also clears the dedup memory.
    func revoke(_ reason: RevocationReason) {
        authorization = nil
        cancelLocalSend()
        isAuthorized = false
        fetch = nil
        if reason == .deviceLock { resetMemory() }
    }

    func end() {
        revoke(.sessionEnded)
        ended = true
        resetMemory()
        notice = nil
    }

    private func resetMemory() {
        memoryEpoch &+= 1
        ownWriteChangeCount = nil
        settledCount = nil
        identifiedCount = nil
        identifiedContent = nil
        if remote != .level { remote = .ahead(overKnown: false) }
        outstandingEchoes.removeAll()
        lastApplied = nil
    }

    /// 0x15 once per session, under the grant in force when it is sent: a
    /// request cancelled by a revocation is made again under the newer grant.
    private func enableMonitoring() {
        guard monitoring == .off, let granted = authorization else { return }
        monitoring = .pending
        let done = enqueue(ClipboardWire.autoPasteboardEnable, granted).done
        Task { @MainActor in
            let outcome = await done.value
            guard !ended, monitoring == .pending else { return }
            monitoring = outcome == .submitted ? .on : .off
            if monitoring == .off, let current = authorization, current != granted { enableMonitoring() }
        }
    }

    // MARK: commands

    func setAutomaticSync(_ on: Bool) {
        guard !ended, on != automaticSync else { return }
        automaticSync = on
        saveAutomaticSync(on)
        if !on, fetch?.manual == false { fetch = nil }
    }

    /// Send local: items from the system paste control.
    func sendManual(_ providers: [NSItemProvider]) {
        guard let current = authorization else { return post(.unavailable) }
        guard !providers.isEmpty else { return post(.nothingToSend) }
        guard !isSending else { return post(.busy) }
        sendLocal(pasting: false, authorization: current) { providers }
    }

    /// Receive current Mac.
    func receiveManual() {
        guard let current = authorization else { return post(.unavailable) }
        if fetch != nil { fetch?.manual = true; return }
        startFetch(manual: true, current)
    }

    /// A paste on the desktop, asked through the system's paste action or
    /// paste control. `read` gives the clipboard's items; it is called at
    /// once, inside this call, and only when the content is needed.
    func paste(_ read: () -> [NSItemProvider]) -> Paste {
        guard let current = authorization, automaticSync else { return .now }
        // Equal counts: nothing was copied here since the clipboard was
        // settled. The mark: the content is what the app wrote from a Mac.
        if pasteboard.changeCount == settledCount || pasteboard.holdsMacContent
            || !pasteboard.mayHaveShareableContent { return .now }
        guard !isSending else { post(.busy); return .declined }
        return sendLocal(pasting: true, authorization: current, readProviders: read).map(Paste.after) ?? .declined
    }

    /// A copy or cut shortcut went to the Mac: its clipboard is about to
    /// change, and the announcement can only arrive later. What this device
    /// holds now is older than that copy. Only the count is noted: a shortcut
    /// that copied nothing must not hold back a later copy made here.
    func copyingOnMac() {
        guard !ended else { return }
        settledCount = pasteboard.changeCount
    }

    // MARK: local → Mac

    /// The bridge read this device's clipboard for the Mac at `changeCount`
    /// and found `content` (nil: nothing that can be sent). Until the count
    /// moves nothing here is newer than that, and different content found
    /// later is a later copy: later, too, than a clipboard the Mac announced
    /// before this read.
    private func identified(_ content: ClipboardFingerprint?, at changeCount: Int) {
        settledCount = changeCount
        identifiedCount = changeCount
        identifiedContent = content
        if remote != .level { remote = .ahead(overKnown: true) }
    }

    /// Nothing could be read, and the user is told: a paste repeated on the
    /// unchanged clipboard pastes what the Mac has. What the clipboard holds
    /// stays unknown.
    private func unreadable(at changeCount: Int) {
        settledCount = changeCount
        post(.unreadableLocal)
    }

    private static func notice(notSending issue: ClipboardIssue) -> Notice {
        switch issue {
        case .empty, .malformed: .nothingToSend
        case .unsupported: .unsupportedToSend
        case .tooLarge(let bytes, let limit): .tooLargeToSend(bytes: bytes, limit: limit)
        case .tooManyItems(let limit): .tooManyItemsToSend(limit: limit)
        case .unreadable: .unreadableLocal
        }
    }

    /// Reads, encodes and queues this device's clipboard: always for the
    /// user, by Send or by a paste. nil: nothing could be read, and a notice
    /// says so. The task's value is what a paste waits for: whether the Mac
    /// may paste now.
    @discardableResult
    private func sendLocal(pasting: Bool, authorization granted: FeatureAuthorization,
                           readProviders: () -> [NSItemProvider]) -> Task<Bool, Never>? {
        lastLocalSendID &+= 1
        let id = lastLocalSendID
        let changeCount = pasteboard.changeCount
        localSend = LocalSend(id: id)
        localWork &+= 1                                    // an answer requested before this is older
        let providers = readProviders()
        guard localSend?.id == id else { return nil }
        guard !providers.isEmpty else {
            unreadable(at: changeCount)                    // shareable by its metadata, yet nothing was handed over
            sendEnded(id)
            return nil
        }
        let deadline = readDeadline()
        let limits = self.limits, maxMessage = self.maxMessage, epoch = memoryEpoch
        let task = Task { @MainActor in
            var queued = false
            defer { if !queued { sendEnded(id) } }
            let loaded: Result<LocalClipboardReader.Loaded, ClipboardIssue>
            do throws(ClipboardReadStop) {
                loaded = try await LocalClipboardReader.load(providers, limits: limits, deadline: deadline)
            } catch {
                guard error == .timedOut, localSend?.id == id else { return false }
                unreadable(at: changeCount)
                return false
            }
            guard localSend?.id == id, authorization == granted else { return false }
            let encoded: Result<ClipboardFormats.Outbound, ClipboardIssue>
            switch loaded {
            case .failure(let issue): encoded = .failure(issue)
            case .success(let local) where local.items.allSatisfy(\.isEmpty) && local.omittedImage != nil:
                encoded = .failure(.tooLarge(bytes: local.omittedImage ?? 0, limit: maxMessage))
            case .success(let local):
                let result = await encodeOutbound(local.items, limits, maxMessage)
                encoded = result.map { .init(message: $0.message, fingerprint: $0.fingerprint,
                                             omittedImages: $0.omittedImages || local.omittedImage != nil) }
            }
            guard localSend?.id == id, authorization == granted else { return false }
            let payload: ClipboardFormats.Outbound
            switch encoded {
            case .success(let value): payload = value
            case .failure(.unreadable):
                unreadable(at: changeCount)
                return false
            case .failure(let issue):
                // Not sent, and the user is told why: a paste repeated on the
                // unchanged clipboard pastes what the Mac has.
                identified(nil, at: changeCount)
                post(Self.notice(notSending: issue))
                return false
            }
            if pasting {
                // Read before, and then sent or kept back: it is not newer now.
                if payload.fingerprint == identifiedContent {
                    identified(payload.fingerprint, at: changeCount)
                    return true
                }
                // The Mac holds a copy this device never saw, and nothing
                // tells whether this content was copied before or after it.
                if remote == .ahead(overKnown: false) {
                    identified(payload.fingerprint, at: changeCount)
                    post(.macMayBeNewer)
                    return false
                }
            }
            // Its local work and its place in wire order are fixed together, in
            // this step: an answer to an earlier request is older than this send.
            localWork &+= 1
            queued = true
            localSend?.task = nil
            localSend?.queuedPayload = payload
            var dispatched: ClipboardFormats.Outbound?
            let done = enqueue(granted, message: { [self] in
                guard localSend?.id == id else { return nil }
                dispatched = localSend?.queuedPayload
                localSend?.queuedPayload = nil
                return dispatched?.message
            }, completion: { [self] serial, outcome in
                if let dispatched {
                    record(outcome, of: dispatched, pasting: pasting, serial: serial, changeCount: changeCount,
                           granted: granted, epoch: epoch)
                }
                sendEnded(id)
            }).done
            // A write already on its way completes across a revocation or the
            // session's end: the Mac may paste only under the grant the paste
            // was made with.
            return await done.value == .submitted && authorization == granted
        }
        localSend?.task = task
        return task
    }

    @concurrent private static func encode(_ items: [ClipboardItem], _ limits: ClipboardLimits, _ maxMessage: Int)
        async -> Result<ClipboardFormats.Outbound, ClipboardIssue> {
        ClipboardFormats.encodeOutbound(items, limits: limits, maxMessage: maxMessage)
    }

    /// Record the outcome before another clipboard message can be dispatched.
    private func record(_ outcome: AccessoryOutcome, of payload: ClipboardFormats.Outbound, pasting: Bool, serial: UInt64,
                        changeCount: Int, granted: FeatureAuthorization, epoch: UInt64) {
        if outcome == .submitted {
            remote = .level                                   // the Mac now has this copy
            // Handed to the network: its echo may still come back, even after a
            // background revocation. Never recorded across a memory reset (lock, end).
            if epoch == memoryEpoch {
                outstandingEchoes.append(SentCopy(fingerprint: payload.fingerprint, changeCount: changeCount, serial: serial))
                if outstandingEchoes.count > Self.outstandingEchoLimit { outstandingEchoes.removeFirst() }
                identified(payload.fingerprint, at: changeCount)
            }
        }
        guard authorization == granted else { return }    // notices only under the grant it was sent with
        switch outcome {
        case .submitted:
            // A paste that brought everything over shows on the Mac: only
            // Send, which pastes nothing, is confirmed. What was left out is
            // always said.
            if payload.omittedImages { post(.sentWithoutImages) } else if !pasting { post(.sentToMac) }
        case .tooLarge(let limit): post(.tooLargeToSend(bytes: payload.message.count, limit: limit))
        case .busy: post(.busy)
        case .unavailable: post(.unavailable)
        case .cancelled, .failed: break                   // revoked or ending: nothing to report
        }
    }

    private func cancelLocalSend() {
        let task = localSend?.task
        localSend = nil
        task?.cancel()
    }

    private func sendEnded(_ id: UInt64) {
        guard localSend?.id == id else { return }
        localSend = nil
    }

    // MARK: Mac → local

    func handle(_ event: ClipboardEvent) {
        guard !ended else { return }
        switch event {
        case .remoteChanged:
            remoteRevision &+= 1
            guard let current = authorization else { announcedWhileRevoked = true; return }
            remoteAnnounced(late: false, current)
        case .oversize(let compressed):
            guard let request = fetch, request.dispatched, request.authorization == authorization else { return }
            fetch = nil
            post(.tooLargeToReceive(bytes: compressed, limit: limits.inboundCompressed))
        case .content(let message):
            // Unsolicited, early or late answers (no dispatched request of this grant) are ignored.
            guard let request = fetch, request.dispatched, request.authorization == authorization else { return }
            let limits = self.limits
            Task { @MainActor in
                let decoded = await Task.detached(priority: .userInitiated) {
                    ClipboardFormats.decodeInbound(message, limits: limits)
                }.value
                apply(decoded, answering: request.id)
            }
        }
    }

    /// The Mac announced a new copy. `late`: it did so while nothing was
    /// granted, and this is the grant that followed.
    private func remoteAnnounced(late: Bool, _ granted: FeatureAuthorization) {
        let count = pasteboard.changeCount
        let known = pasteboard.holdsMacContent || count == identifiedCount
        remote = .ahead(overKnown: known)
        // The Mac's copy is newer than whatever this device held when it was
        // announced. Late, something may have been copied here since, in
        // another app: only the mark or a count that has not moved says that
        // nothing was. Without either the order is not known, so nothing is
        // settled and the Mac's copy is not fetched over a copy that may be
        // newer: the next paste finds the Mac ahead and says so.
        guard !late || known || count == settledCount else { return }
        // Unless the Mac is reporting a copy this device sent: while one may
        // still be reported, a count that has moved since stays open.
        if outstandingEchoes.isEmpty { settledCount = count }
        guard automaticSync, fetch == nil else { return }
        startFetch(manual: false, granted)
    }

    private func startFetch(manual: Bool, _ granted: FeatureAuthorization) {
        lastFetchID &+= 1
        let id = lastFetchID
        // Both callbacks act on this fetch only: an earlier fetch's never mark or end a newer one.
        let (serial, done) = enqueue(ClipboardWire.request, granted, completion: { [self] _, outcome in
            // Not handed to the network: ended in the step that learns it, so no
            // later message is taken for its answer.
            guard outcome != .submitted, let request = fetch, request.id == id else { return }
            fetch = nil
            if request.manual { post(outcome == .busy ? .busy : .unavailable) }
        }, dispatching: { [self] in
            // Only the live fetch's request is sent: an abandoned one is cancelled here.
            guard fetch?.id == id else { return false }
            fetch?.dispatched = true
            return true
        })
        fetch = Fetch(id: id, manual: manual, authorization: granted, localChangeCount: pasteboard.changeCount,
                      localWork: localWork, remoteRevision: remoteRevision, serial: serial)
        Task { @MainActor in
            guard await done.value == .submitted, fetch?.id == id else { return }
            try? await Task.sleep(for: Self.answerTimeout)
            guard let pending = fetch, pending.id == id else { return }
            fetch = nil
            if pending.manual { post(.noAnswer) }
        }
    }

    private func apply(_ decoded: Result<(items: [ClipboardItem], fingerprint: ClipboardFingerprint), ClipboardIssue>,
                       answering id: UInt64) {
        guard let request = fetch, request.id == id, request.authorization == authorization else { return }
        fetch = nil
        let manual = request.manual
        if remoteRevision != request.remoteRevision {
            // The Mac announced a newer copy meanwhile: this answer may predate it.
            if manual || automaticSync { startFetch(manual: manual, request.authorization) }
            return
        }
        // The Mac still holds a copy this device sent: it is not ahead,
        // whatever becomes of this answer below.
        if case .success(let content) = decoded, outstandingEchoes.contains(where: {
            $0.serial < request.serial && $0.fingerprint.isCovered(by: content.fingerprint)
        }) { remote = .level }
        let current = pasteboard.changeCount
        let freshnessOK = current == request.localChangeCount || current == ownWriteChangeCount
        guard manual || freshnessOK,
              localWork == request.localWork, !isSending else {
            if manual { post(isSending ? .busy : .localWorkChanged) }
            return
        }
        switch decoded {
        case .failure(.empty): if manual { post(.macEmpty) }
        case .failure(.unsupported): post(.unsupportedFromMac)
        case .failure(.tooLarge(let bytes, let limit)): post(.tooLargeToReceive(bytes: bytes, limit: limit))
        case .failure(.tooManyItems(let limit)): post(.tooManyItemsFromMac(limit: limit))
        case .failure(.malformed), .failure(.unreadable): post(.unreadableFromMac)
        case .success(let content):
            // The sends this answer can reflect are those before its request:
            // it resolves them, whether or not it is one of them.
            let resolved = outstandingEchoes.filter { $0.serial < request.serial }
            outstandingEchoes.removeAll { $0.serial < request.serial }
            if let echo = resolved.last(where: { $0.fingerprint.isCovered(by: content.fingerprint) }) {
                guard manual else { return }                // the Mac reports the bridge's own copy
                if echo.changeCount == current { return post(.alreadyHere) } // this device still has what it sent
            }
            if lastApplied == content.fingerprint, current == ownWriteChangeCount {
                remote = .level
                if manual { post(.alreadyHere) }            // unchanged since the bridge wrote it
                return
            }
            pasteboard.write(content.items)
            let written = pasteboard.changeCount
            ownWriteChangeCount = written
            lastApplied = content.fingerprint
            remote = .level
            identified(nil, at: written)                    // copied here again later, it is a new copy
            if manual { post(.copiedFromMac) }
        }
    }

    // MARK: helpers

    @discardableResult
    private func enqueue(_ message: [UInt8], _ granted: FeatureAuthorization,
                         completion: @escaping @MainActor (_ serial: UInt64, AccessoryOutcome) -> Void = { _, _ in },
                         dispatching: @escaping @MainActor () -> Bool = { true })
        -> (serial: UInt64, done: Task<AccessoryOutcome, Never>) {
        enqueue(granted, message: { dispatching() ? message : nil }, completion: completion)
    }

    /// Serial and queue position are assigned together. Resolve the message
    /// after all earlier writes and immediately before handing it to the
    /// session. Completion observes the outcome before the next write.
    @discardableResult
    private func enqueue(_ granted: FeatureAuthorization, message: @escaping @MainActor () -> [UInt8]?,
                         completion: @escaping @MainActor (_ serial: UInt64, AccessoryOutcome) -> Void)
        -> (serial: UInt64, done: Task<AccessoryOutcome, Never>) {
        wireSerial &+= 1
        let serial = wireSerial, previous = wireTail
        let next = Task { @MainActor in
            _ = await previous?.value
            let outcome: AccessoryOutcome
            if authorization == granted, let message = message() {
                outcome = await send(message, granted)
            } else {
                outcome = .cancelled
            }
            completion(serial, outcome)
            return outcome
        }
        wireTail = next
        return (serial, next)
    }

    private func post(_ value: Notice) {
        noticeSerial &+= 1
        let serial = noticeSerial
        notice = value
        Task { @MainActor in
            try? await Task.sleep(for: Self.noticeDuration)
            if noticeSerial == serial { notice = nil }
        }
    }
}
