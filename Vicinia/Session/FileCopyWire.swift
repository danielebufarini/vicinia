// Vicinia — native Apple Screen Sharing file copy and drag messages (wire grammar only).
// SPDX-License-Identifier: MIT
//
// File copy, message 0x22, in both directions over the encrypted control channel:
//   u8 0x22 | u8 0 | u32 length of what follows | u16 version (1) | u16 command | u32 transfer | body
// The client numbers each transfer (nonzero, distinct among its open transfers).
//   client → Mac  1 start send     the Mac sends the item at an absolute path
//                 2 start receive  the Mac receives one item into a folder path
//                 body: u32 flags | u32 0 | u16 path length | path | NUL
//                 5 stop           header only; the Mac answers nothing
//   sender        100 item info    u32 flags (bit 0: one file) | u32 0 | u64 logical bytes
//                                  | u64 allocated bytes | u64 files | u64 0 | u64 folders | u32 0
//                 101 new item     fixed 104-byte record, the name and its NUL, then optional
//                                  extended data (see `ItemRecord`)
//                 102 data         u32 length | bytes: the data fork, then the resource fork
//                 103 compressed   u16 method (1 = zlib) | u32 inflated length | u32 length | bytes;
//                                  one zlib stream per transfer, sync-flushed per message
//                 104 end          u32 status, little-endian (0: complete)
//   receiver      200 done         i16 status | u16 name length | name: the saved name
// Item names travel in their HFS form: ':' and '/' are exchanged with the POSIX name.
// Dates are HFS UTCDateTime: u16 high and u32 low seconds since 1904, u16 fraction.
// Drag, message 0x20 (Mac → client, a drag in progress on the Mac):
//   u8 0x20 | 3 × u8 0 | u32 drag | u32 inflated length | u32 length | zlib pasteboard archive
// carrying `public.file-url` flavors; drag 0 is ignored, an empty archive ends the drag.
// Drop destination, message 0x1e (Mac → client, answering a drag this client started):
//   u8 0x1e | 3 × u8 0 | u32 drag | u32 path length | path (no terminator)
// Open Screen Sharing's published interoperability research informed these layouts;
// this implementation and its test vectors were developed independently.

import Foundation
import zlib

enum FileCopyWire {
    static let messageType: UInt8 = 0x22
    static let version: UInt16 = 1
    /// Type, padding and the u32 length.
    static let prefixLength = 6
    /// Through the transfer number.
    static let headerLength = 14
    /// Range of the Mac's length field that Apple's viewer accepts; outside it
    /// the message is a protocol violation here too (the session fails).
    static let minimumLength = 8
    static let maximumLength = 4 << 20

    /// One data message fills, at most, one encrypted record (`RecordLayer.maxRecordBody`).
    static let chunkSize = RecordLayer.maxRecordBody - headerLength - 4
    /// POSIX limits for one path and one name component.
    static let maximumPath = 1023
    static let maximumName = 255

    enum Command: UInt16, Sendable {
        case startSend = 1, startReceive = 2, stop = 5
        case itemInfo = 100, newItem = 101, data = 102, compressedData = 103, end = 104
        case receiverDone = 200
    }

    /// One 0x22 message, delimited by its length field (header fields decoded).
    struct Message: Equatable, Sendable {
        let version: UInt16
        let command: UInt16
        let transfer: UInt32
        let body: [UInt8]

        /// `bytes` holds exactly one message.
        init(_ bytes: [UInt8]) throws {
            guard bytes.count >= FileCopyWire.headerLength, bytes[0] == FileCopyWire.messageType else {
                throw WireError.invalid("file copy header")
            }
            var r = ByteReader(bytes, offset: 2)
            let length = Int(try r.u32())
            guard length + FileCopyWire.prefixLength == bytes.count else { throw WireError.invalid("file copy length") }
            version = try r.u16(); command = try r.u16(); transfer = try r.u32()
            body = Array(bytes[FileCopyWire.headerLength...])
        }
    }

    // MARK: client → Mac

    private static func message(_ command: Command, transfer: UInt32, body: [UInt8] = []) -> [UInt8] {
        var w = ByteWriter(capacity: headerLength + body.count)
        w.u8(messageType); w.u8(0)
        w.u32(UInt32(headerLength - prefixLength + body.count))
        w.u16(version); w.u16(command.rawValue); w.u32(transfer)
        w.append(body)
        return w.bytes
    }

    /// Start send (download: the Mac sends `path`) or start receive (upload into folder `path`).
    static func start(_ command: Command, transfer: UInt32, path: String) throws -> [UInt8] {
        precondition(command == .startSend || command == .startReceive)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count <= maximumPath, !bytes.contains(0) else { throw WireError.invalid("transfer path") }
        var w = ByteWriter(capacity: 11 + bytes.count)
        w.u32(command == .startSend ? 1 : 0)       // start send: begin at once
        w.u32(0)
        w.u16(UInt16(bytes.count)); w.append(bytes); w.u8(0)
        return message(command, transfer: transfer, body: w.bytes)
    }

    static func stop(transfer: UInt32) -> [UInt8] { message(.stop, transfer: transfer) }

    /// Totals of an upload of one regular file.
    static func itemInfo(transfer: UInt32, fileBytes: UInt64) -> [UInt8] {
        var w = ByteWriter(capacity: 52)
        w.u32(1); w.u32(0)                          // one file
        w.u64(fileBytes)
        let (rounded, overflow) = fileBytes.addingReportingOverflow(4095)
        w.u64(overflow ? fileBytes : rounded & ~4095) // allocated: whole 4 KiB blocks
        w.u64(1); w.u64(0); w.u64(0); w.u32(0)
        return message(.itemInfo, transfer: transfer, body: w.bytes)
    }

    /// The record of one top-level regular file (no resource fork, no Finder data).
    static func newFile(transfer: UInt32, name: String, size: UInt64, modified: Date) throws -> [UInt8] {
        let wireName = Array(hfsName(name).utf8)
        guard !wireName.isEmpty, wireName.count <= maximumName else { throw WireError.invalid("item name") }
        var w = ByteWriter(capacity: ItemRecord.fixedLength + wireName.count + 1)
        w.u8(ItemRecord.Kind.file.rawValue); w.u8(0)
        w.zeros(32)                                 // Finder and extended Finder information
        w.u64(0); w.u64(size)                       // resource fork, data fork
        for date in [modified, modified, modified, modified] { w.append(utcDateTime(date)) }
        w.zeros(8)                                  // backup date: never
        w.u16(0); w.u16(0)                          // node flags, level 0
        w.u16(0o100644)                             // regular file, rw-r--r--
        w.u32(0)                                    // text encoding
        w.u16(UInt16(wireName.count)); w.u16(0)
        w.append(wireName); w.u8(0)
        return message(.newItem, transfer: transfer, body: w.bytes)
    }

    static func data(transfer: UInt32, _ chunk: some Collection<UInt8>) -> [UInt8] {
        precondition(chunk.count <= chunkSize)
        var w = ByteWriter(capacity: headerLength + 4 + chunk.count)
        w.u32(UInt32(chunk.count)); w.append(chunk)
        return message(.data, transfer: transfer, body: w.bytes)
    }

    /// End of what this client sent; status 0 is complete, nonzero abandons the item.
    static func end(transfer: UInt32, status: UInt32) -> [UInt8] {
        message(.end, transfer: transfer, body: withUnsafeBytes(of: status.littleEndian, Array.init))
    }

    // MARK: Mac → client bodies

    struct ItemInfo: Equatable, Sendable {
        let singleFile: Bool
        let logicalBytes: UInt64
        let files: UInt64
        let folders: UInt64

        init(_ body: [UInt8]) throws {
            guard body.count >= 52 else { throw WireError.truncated("item info") }
            var r = ByteReader(body)
            singleFile = try r.u32() & 1 != 0
            try r.skip(4)
            logicalBytes = try r.u64()
            try r.skip(8)
            files = try r.u64()
            try r.skip(8)
            folders = try r.u64()
        }
    }

    /// One item of a transfer, as the sender describes it.
    struct ItemRecord: Equatable, Sendable {
        static let fixedLength = 104
        enum Kind: UInt8, Sendable { case file = 1, folder = 2, link = 3 }

        let kind: Kind?
        let rawKind: UInt8
        let resourceForkBytes: UInt64
        let dataBytes: UInt64
        let modified: Date?
        let level: UInt16
        /// POSIX name (HFS form converted back); validated by the receiver, not here.
        let name: String

        init(_ body: [UInt8]) throws {
            guard body.count > Self.fixedLength else { throw WireError.truncated("item record") }
            var r = ByteReader(body)
            rawKind = try r.u8()
            kind = Kind(rawValue: rawKind)
            try r.skip(1 + 32)
            resourceForkBytes = try r.u64()
            dataBytes = try r.u64()
            try r.skip(8)                                       // created
            modified = FileCopyWire.date(try r.take(8))
            try r.skip(24 + 2)                                  // three more dates, node flags
            level = try r.u16()
            try r.skip(2 + 4)                                   // mode, text encoding
            let nameLength = Int(try r.u16())
            try r.skip(2)                                       // link length
            // The name and its NUL must lie inside the record; what follows
            // (a link target or extended data) is not used for regular files.
            guard nameLength > 0, nameLength < r.remaining, body[r.offset + nameLength] == 0,
                  let decoded = String(validating: try r.take(nameLength), as: UTF8.self) else {
                throw WireError.invalid("item name")
            }
            name = FileCopyWire.hfsName(decoded)
        }
    }

    /// Payload of one data message.
    static func dataPayload(_ body: [UInt8]) throws -> ArraySlice<UInt8> {
        var r = ByteReader(body)
        let length = Int(try r.u32())
        guard length <= r.remaining else { throw WireError.invalid("data length") }
        return body[4 ..< 4 + length]
    }

    struct CompressedChunk: Equatable, Sendable {
        let inflatedLength: Int
        let compressed: ArraySlice<UInt8>

        init(_ body: [UInt8]) throws {
            var r = ByteReader(body)
            guard try r.u16() == 1 else { throw WireError.invalid("compression method") }
            inflatedLength = Int(try r.u32())
            let length = Int(try r.u32())
            guard length <= r.remaining else { throw WireError.invalid("compressed length") }
            compressed = body[10 ..< 10 + length]
        }
    }

    /// The sender's end status: one OSStatus, little-endian on the wire. Any other
    /// body length is malformed and is never read as a status (least of all success).
    static func endStatus(_ body: [UInt8]) throws -> Int32 {
        guard body.count == 4 else { throw WireError.invalid("end status") }
        return Int32(bitPattern: UInt32(body[0]) | UInt32(body[1]) << 8 | UInt32(body[2]) << 16 | UInt32(body[3]) << 24)
    }

    struct ReceiverResult: Equatable, Sendable {
        let status: Int16
        /// The name the Mac saved the item under (POSIX form), when it reports one.
        let name: String?

        init(_ body: [UInt8]) throws {
            var r = ByteReader(body)
            status = Int16(bitPattern: try r.u16())
            let length = Int(try r.u16())
            guard length <= r.remaining else { throw WireError.invalid("receiver result") }
            let bytes = try r.take(length)
            name = bytes.isEmpty ? nil : String(validating: bytes, as: UTF8.self).map(FileCopyWire.hfsName)
        }
    }

    // MARK: names and dates

    /// HFS name ⇄ POSIX name: the two path separators are exchanged (an involution).
    static func hfsName(_ name: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in name.unicodeScalars { scalars.append(scalar == ":" ? "/" : scalar == "/" ? ":" : scalar) }
        return String(scalars)
    }

    private static let hfsEpoch: TimeInterval = -2_082_844_800  // 1904-01-01 in Unix time

    static func utcDateTime(_ date: Date) -> [UInt8] {
        let unix = date.timeIntervalSince1970
        guard unix.isFinite, unix > hfsEpoch, unix - hfsEpoch < 281_474_976_710_656 else { return [UInt8](repeating: 0, count: 8) }
        let seconds = (unix - hfsEpoch).rounded(.down)
        let whole = UInt64(seconds)
        let fraction = UInt16(min(65_535, ((unix - hfsEpoch) - seconds) * 65_536))
        var w = ByteWriter(capacity: 8)
        w.u16(UInt16(whole >> 32)); w.u32(UInt32(whole & 0xFFFF_FFFF)); w.u16(fraction)
        return w.bytes
    }

    static func date(_ bytes: [UInt8]) -> Date? {
        guard bytes.count == 8, bytes.contains(where: { $0 != 0 }) else { return nil }
        let seconds = UInt64(bytes[0]) << 40 | UInt64(bytes[1]) << 32 | UInt64(bytes[2]) << 24
            | UInt64(bytes[3]) << 16 | UInt64(bytes[4]) << 8 | UInt64(bytes[5])
        let fraction = Double(UInt16(bytes[6]) << 8 | UInt16(bytes[7])) / 65_536
        return Date(timeIntervalSince1970: Double(seconds) + hfsEpoch + fraction)
    }
}

/// One zlib stream inflated across the compressed data messages of one transfer.
/// Each message must inflate to exactly its declared length; the caller bounds
/// that length before calling. Owned by one transfer (not thread-safe by itself).
final class StreamInflater {
    private var stream = z_stream()
    private var ready = false

    init() throws {
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw WireError.invalid("inflate")
        }
        ready = true
    }

    deinit { if ready { inflateEnd(&stream) } }

    func inflate(_ input: ArraySlice<UInt8>, exactly size: Int) throws -> [UInt8] {
        guard size >= 0 else { throw WireError.invalid("inflated length") }
        if size == 0 && input.isEmpty { return [] }
        var out = [UInt8](repeating: 0, count: size + 1)     // one spare byte detects an overrun
        var input = Array(input)
        let before = stream.total_out
        let status: Int32 = input.withUnsafeMutableBufferPointer { inp in
            out.withUnsafeMutableBufferPointer { o in
                stream.next_in = inp.baseAddress; stream.avail_in = uInt(inp.count)
                stream.next_out = o.baseAddress; stream.avail_out = uInt(o.count)
                return zlib.inflate(&stream, Z_SYNC_FLUSH)
            }
        }
        let produced = Int(stream.total_out - before)
        guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR,
              produced == size, stream.avail_in == 0 else { throw WireError.invalid("compressed data") }
        out.removeLast()
        return out
    }
}

/// The Mac's drag messages. A drag carries the Finder selection being dragged;
/// it is metadata only: nothing is transferred until the user asks for it.
enum DragWire {
    static let dragType: UInt8 = 0x20
    static let dropDestinationType: UInt8 = 0x1E
    static let dragHeaderLength = 16
    static let dropHeaderLength = 12
    /// Framing sanity bound of a drop destination: a macOS path is at most 1,024
    /// bytes, so a longer length can only be a desynchronized stream.
    static let maximumDropLength = 64 << 10
    static let fileURLType = "public.file-url"

    /// One item of the Mac's drag: an absolute path, and whether it names a folder.
    struct Item: Equatable, Sendable {
        let path: String
        let isFolder: Bool
        var name: String { (path as NSString).lastPathComponent }
    }

    enum Decoded: Equatable, Sendable {
        /// A drag in progress with these file items (possibly none: no files dragged).
        case items(drag: UInt32, [Item])
        /// The drag ended on the Mac.
        case ended(drag: UInt32)
        /// Drag 0 or a malformed header: changes nothing.
        case ignored
    }

    /// Decodes one complete 0x20 message (header and compressed archive), bounded by `limits`.
    static func decode(_ message: [UInt8], limits: ClipboardLimits = .standard) -> Decoded {
        guard message.count >= dragHeaderLength, message[0] == dragType else { return .ignored }
        var r = ByteReader(message, offset: 4)
        guard let drag = try? r.u32(), let inflated = try? r.u32(), let compressed = try? r.u32(),
              drag != 0, message.count == dragHeaderLength + Int(compressed) else { return .ignored }
        guard compressed > 0 else { return .ended(drag: drag) }
        // Content that cannot be read names no files: the drag's selection is empty.
        guard Int(compressed) <= limits.inboundCompressed, inflated > 0, Int(inflated) <= limits.archive,
              let archive = try? ClipboardWire.inflate(Array(message[dragHeaderLength...]), exactly: Int(inflated)),
              let items = try? ClipboardWire.parseArchive(archive, limits: limits) else { return .items(drag: drag, []) }
        var out: [Item] = []
        for item in items {
            for flavor in item.flavors where flavor.type == fileURLType {
                guard let text = String(validating: flavor.data, as: UTF8.self),
                      let url = URL(string: text), url.isFileURL else { continue }
                let path = url.path(percentEncoded: false)
                guard path.hasPrefix("/"), path.utf8.count <= FileCopyWire.maximumPath, !path.utf8.contains(0) else { continue }
                let folder = path.count > 1 && path.hasSuffix("/")
                out.append(Item(path: folder ? String(path.dropLast()) : path, isFolder: folder))
            }
        }
        return .items(drag: drag, out)
    }
}
