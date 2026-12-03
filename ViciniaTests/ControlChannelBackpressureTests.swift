// Vicinia tests — receive backpressure of the control channel over real
// loopback TCP: the channel stops receiving above its high-water mark, resumes
// as the reader drains it or needs more, keeps byte order, still sees the
// peer's close, and keeps its hard buffer limit.
// SPDX-License-Identifier: MIT

import Foundation
import Network
import Testing
@testable import Vicinia

/// A loopback peer that sends a byte pattern as fast as TCP accepts it.
final class BulkPeer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "bulk-peer")
    private var listener: NWListener?
    private var connection: NWConnection?

    static func pattern(_ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 11) } }

    /// Listens, then sends `bytes` to the first client (closing afterwards if `close`).
    func start(sending bytes: [UInt8], close: Bool) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: params)
        listener = l
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            nonisolated(unsafe) var resumed = false     // only touched on `queue`
            l.stateUpdateHandler = { state in
                guard !resumed else { return }
                if case .ready = state, let port = l.port { resumed = true; c.resume(returning: port.rawValue) }
                if case .failed(let e) = state { resumed = true; c.resume(throwing: e) }
            }
            l.newConnectionHandler = { [self] conn in
                connection = conn
                conn.start(queue: queue)
                conn.send(content: Data(bytes), isComplete: false, completion: .contentProcessed { _ in
                    if close { conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent) }
                })
            }
            l.start(queue: queue)
        }
    }

    func stop() { queue.sync { connection?.cancel(); listener?.cancel() } }
}

@Suite("Control receive backpressure", .serialized)
struct ControlChannelBackpressureTests {
    private func eventually(_ timeout: Duration = .seconds(10), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func connect(_ bytes: [UInt8], close: Bool = false) async throws -> (ControlChannel, BulkPeer) {
        let peer = BulkPeer()
        let port = try await peer.start(sending: bytes, close: close)
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        try await channel.open(timeout: .seconds(5))
        return (channel, peer)
    }

    @Test func receivingPausesAboveTheHighWaterMarkAndResumesInOrderAsTheReaderDrains() async throws {
        let sent = BulkPeer.pattern(ControlChannel.highWater * 2 + 12_345)
        let (channel, peer) = try await connect(sent)
        defer { peer.stop() }
        // Nobody reads: the buffer fills to the high-water mark and stops there (at most one receive beyond).
        #expect(await eventually { await channel.available >= ControlChannel.highWater })
        try await Task.sleep(for: .milliseconds(300))
        let held = await channel.available
        #expect(held >= ControlChannel.highWater && held < ControlChannel.highWater + 65_536)
        // Reading one record at a time drains it; receiving resumes and every byte arrives in order.
        var received: [UInt8] = []
        while received.count < sent.count {
            received += try await channel.readAvailable(max: min(65_536, sent.count - received.count), timeout: .seconds(5))
        }
        #expect(received == sent)
    }

    @Test func aReadNeedingMoreThanIsBufferedResumesAtOnceAndThePeersCloseIsStillSeen() async throws {
        let sent = BulkPeer.pattern(ControlChannel.highWater + (2 << 20))
        let (channel, peer) = try await connect(sent, close: true)
        defer { peer.stop() }
        #expect(await eventually { await channel.available >= ControlChannel.highWater })
        // A bounded read larger than the paused buffer completes: a pause never stalls a read.
        let whole = try await channel.read(sent.count, timeout: .seconds(10), "bulk")
        #expect(whole == sent)
        await #expect(throws: ChannelError.self) { try await channel.read(1, timeout: .seconds(5), "after close") }
    }

    @Test func theHardBufferLimitStillEndsTheConnection() async throws {
        let sent = BulkPeer.pattern(ControlChannel.maxBuffered + (1 << 20))
        let (channel, peer) = try await connect(sent)
        defer { peer.stop() }
        // Only a read asking for more than the hard limit can fill the buffer past it.
        _ = try? await channel.read(ControlChannel.maxBuffered + 2, timeout: .seconds(10), "oversized")
        // The connection is ended: bytes already buffered can be drained, then every read fails with the overflow.
        while await channel.available > 0 { _ = try await channel.readAvailable(max: 1 << 20, timeout: .milliseconds(10)) }
        do {
            _ = try await channel.read(1, timeout: .seconds(1), "after overflow")
            Issue.record("the channel stayed open past its hard limit")
        } catch let error as ChannelError {
            #expect(error == .closed("buffer overflow"))
        }
    }

    @Test func closingWhilePausedEndsAPendingRead() async throws {
        let sent = BulkPeer.pattern(ControlChannel.highWater + (1 << 20))
        let (channel, peer) = try await connect(sent)
        defer { peer.stop() }
        #expect(await eventually { await channel.available >= ControlChannel.highWater })
        let pending = Task { try await channel.read(ControlChannel.maxBuffered, timeout: .seconds(10), "pending") }
        try await Task.sleep(for: .milliseconds(100))
        await channel.close()
        await #expect(throws: ChannelError.self) { try await pending.value }
    }
}
