// Vicinia — TCP control channel (Network.framework) with bounded, deadline-
// based reads. Exactly one receive is outstanding; the next is issued only
// after the previous chunk has been appended, so byte order is preserved.
// SPDX-License-Identifier: MIT
//
// Receive backpressure: once `highWater` unread bytes are buffered, no further
// receive is issued, so TCP's window holds the sender back while the reader
// catches up; receiving resumes when reads drain the buffer below `lowWater`,
// or at once when a read waits for more bytes than are buffered. A pause
// therefore never stalls a read, and `maxBuffered` remains the hard limit.

import Foundation
import Network

enum ChannelError: Error, Equatable, CustomStringConvertible {
    case closed(String)
    case timeout(String)
    case overflow
    /// The connection could not be established.
    case connectFailed(ConnectFailure)

    var description: String {
        switch self {
        case .closed(let w): "connection closed (\(w))"
        case .timeout(let w): "timed out waiting for \(w)"
        case .overflow: "control receive buffer limit exceeded"
        case .connectFailed(let f): "connection not established (\(f))"
        }
    }
}

/// Why the control connection was not established, as Network.framework
/// reported it; kept typed for classification, never shown as text.
struct ConnectFailure: Equatable, Sendable, CustomStringConvertible {
    /// The error the connection failed with.
    var error: NWError?
    /// The last reason it was waiting, e.g. a name that was not found or a refused connection.
    var waiting: NWError?
    /// The path reported that local network access is not allowed.
    var localNetworkDenied = false
    /// The deadline passed first.
    var timedOut = false

    var description: String {
        [error.map { "failed: \($0)" }, waiting.map { "waiting: \($0)" },
         localNetworkDenied ? "local network denied" : nil, timedOut ? "deadline" : nil].compactMap(\.self).joined(separator: ", ")
    }
}

actor ControlChannel {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "it.danielebufarini.vicinia.control")
    private var buffer: [UInt8] = []
    private var head = 0
    private var closedReason: String?
    private var waiter: (id: Int, continuation: CheckedContinuation<Void, Never>)?
    private var nextWaiterID = 0
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private(set) var lastStateDescription = "setup"
    private let invalidPort: Bool
    private var waitingError: NWError?
    private var localNetworkDenied = false
    /// The address the connection reached (family and IPv6 zone included); nil until ready.
    private(set) var remoteHost: NWEndpoint.Host?
    static let maxBuffered = 16 << 20
    static let highWater = 4 << 20
    static let lowWater = 1 << 20
    /// No receive is outstanding because the buffer is above `highWater`.
    private var paused = false

    init(host: String, port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        // Port 0 is never connected: `open` fails, nothing substitutes another port.
        invalidPort = port == 0
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any,
                                  using: NWParameters(tls: nil, tcp: tcp))
    }

    /// Wraps an already-created connection (e.g. one accepted by a listener).
    init(connection: NWConnection) {
        self.connection = connection
        invalidPort = false
    }

    var available: Int { buffer.count - head }

    /// Connects; `.waiting` (e.g. pending Local Network permission) keeps waiting until `timeout`.
    func open(timeout: Duration) async throws {
        guard !invalidPort else {
            throw ChannelError.connectFailed(ConnectFailure(error: .posix(.EINVAL)))
        }
        connection.stateUpdateHandler = { [weak self] state in
            Task { await self?.stateChanged(state) }
        }
        connection.start(queue: queue)
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.failReadyAtDeadline()
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            if closedReason != nil { c.resume(throwing: ChannelError.closed(closedReason!)) } else { readyContinuation = c }
        }
        pump()
    }

    private func stateChanged(_ state: NWConnection.State) {
        lastStateDescription = "\(state)"
        switch state {
        case .ready:
            if case .hostPort(let host, _)? = connection.currentPath?.remoteEndpoint { remoteHost = host }
            readyContinuation?.resume(); readyContinuation = nil
        case .waiting(let e):
            waitingError = e
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied { localNetworkDenied = true }
        case .failed(let e):
            if let c = readyContinuation {
                readyContinuation = nil
                c.resume(throwing: ChannelError.connectFailed(
                    ConnectFailure(error: e, waiting: waitingError, localNetworkDenied: localNetworkDenied)))
            }
            markClosed("failed: \(e)")
        case .cancelled:
            markClosed("cancelled")
        default:
            break
        }
    }

    private func failReadyAtDeadline() {
        guard let c = readyContinuation else { return }
        readyContinuation = nil
        c.resume(throwing: ChannelError.connectFailed(
            ConnectFailure(waiting: waitingError, localNetworkDenied: localNetworkDenied, timedOut: true)))
        connection.cancel()
    }

    private func markClosed(_ reason: String) {
        if closedReason == nil { closedReason = reason }
        if let c = readyContinuation { readyContinuation = nil; c.resume(throwing: ChannelError.closed(reason)) }
        wake()
    }

    private nonisolated func pumpReceive(_ deliver: @escaping @Sendable (Data?, Bool, NWError?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            deliver(data, complete, error)
        }
    }

    private func pump() {
        guard closedReason == nil else { return }
        pumpReceive { [weak self] data, complete, error in
            Task { await self?.received(data, complete: complete, error: error) }
        }
    }

    private func received(_ data: Data?, complete: Bool, error: NWError?) {
        if let data, !data.isEmpty {
            if head > 65536 { buffer.removeFirst(head); head = 0 }
            buffer += data
            if buffer.count - head > Self.maxBuffered { markClosed("buffer overflow"); connection.cancel(); return }
        }
        if let error { markClosed("receive error: \(error)"); return }
        if complete { markClosed("peer closed"); return }
        wake()
        if available >= Self.highWater { paused = true; return }
        pump()
    }

    /// Consumes `n` buffered bytes; receiving resumes once the buffer drains below `lowWater`.
    private func consume(_ n: Int) {
        head += n
        if paused, available < Self.lowWater { resume() }
    }

    private func resume() {
        guard paused else { return }
        paused = false
        pump()
    }

    private func wake() {
        if let w = waiter { waiter = nil; w.continuation.resume() }
    }

    /// Suspends until new bytes arrive, the connection closes, or `deadline`.
    private func waitForData(until deadline: ContinuousClock.Instant) async {
        guard closedReason == nil, ContinuousClock.now < deadline else { return }
        resume()                                    // a reader waits for more than is buffered
        nextWaiterID += 1
        let id = nextWaiterID
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            waiter = (id, c)
            Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                await self?.expire(id)
            }
        }
    }

    private func expire(_ id: Int) {
        if let w = waiter, w.id == id { waiter = nil; w.continuation.resume() }
    }

    func read(_ n: Int, timeout: Duration, _ what: String) async throws -> [UInt8] {
        let deadline = ContinuousClock.now + timeout
        while available < n {
            if let r = closedReason { throw ChannelError.closed(r) }
            if ContinuousClock.now >= deadline { throw ChannelError.timeout(what) }
            await waitForData(until: deadline)
        }
        let bytes = Array(buffer[head ..< head + n])
        consume(n)
        return bytes
    }

    /// Returns the next `n` bytes without consuming them, or nil if they don't arrive in time.
    func peek(_ n: Int, timeout: Duration) async throws -> [UInt8]? {
        let deadline = ContinuousClock.now + timeout
        while available < n {
            if let r = closedReason { throw ChannelError.closed(r) }
            if ContinuousClock.now >= deadline { return nil }
            await waitForData(until: deadline)
        }
        return Array(buffer[head ..< head + n])
    }

    /// Waits until at least one byte is buffered (or `timeout`); returns whether data is available.
    func awaitData(timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while available == 0 {
            if let r = closedReason { throw ChannelError.closed(r) }
            if ContinuousClock.now >= deadline { return false }
            await waitForData(until: deadline)
        }
        return true
    }

    /// Waits up to `timeout` for data, then consumes and returns at most `max` buffered bytes.
    func readAvailable(max: Int, timeout: Duration) async throws -> [UInt8] {
        let deadline = ContinuousClock.now + timeout
        while available < max, closedReason == nil, ContinuousClock.now < deadline { await waitForData(until: deadline) }
        let n = min(max, available)
        let bytes = Array(buffer[head ..< head + n])
        consume(n)
        return bytes
    }

    /// Test seam, never set by the app: awaited before every send so
    /// a session test can hold one control write in flight deterministically.
    /// It sees each send's size; a throw stands for a failed network send.
    private var sendGate: (@Sendable (Int) async throws -> Void)?
    func gateSends(_ gate: @escaping @Sendable () async throws -> Void) { sendGate = { _ in try await gate() } }
    func gateSends(bySize gate: @escaping @Sendable (Int) async throws -> Void) { sendGate = gate }

    func send(_ bytes: [UInt8]) async throws {
        if let sendGate { try await sendGate(bytes.count) }
        if let r = closedReason { throw ChannelError.closed(r) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { c.resume(throwing: ChannelError.closed("send: \(error)")) } else { c.resume() }
            })
        }
    }

    func close() {
        markClosed("closed locally")
        connection.cancel()
    }

    /// Cancels the connection at once, from any context, without waiting for
    /// this actor: a teardown out of time fails closed. `close()` still runs
    /// afterwards to fail whatever is waiting.
    nonisolated func cancelImmediately() {
        connection.cancel()
    }
}
