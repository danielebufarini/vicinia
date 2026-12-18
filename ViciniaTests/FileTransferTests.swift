// Vicinia tests — native file copy: wire grammar and parser bounds, local
// staging and publication policy, the streaming engine against a scripted
// port, the per-session owner's lifetime rules, and the move of diagnostics
// out of Documents. Fixtures are synthetic; these tests prove the client's
// own behavior, never native Mac support.
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
import zlib
@testable import Vicinia

enum FileCopyFixture {
    /// One 0x22 message with any command and body, as either side frames it.
    static func message(_ command: UInt16, transfer: UInt32, body: [UInt8] = [], version: UInt16 = 1) -> [UInt8] {
        var w = ByteWriter()
        w.u8(0x22); w.u8(0); w.u32(UInt32(8 + body.count)); w.u16(version); w.u16(command); w.u32(transfer)
        w.append(body)
        return w.bytes
    }

    static func receiverDone(transfer: UInt32, status: Int16, name: String) -> [UInt8] {
        var w = ByteWriter()
        w.u16(UInt16(bitPattern: status)); w.u16(UInt16(name.utf8.count)); w.append(Array(name.utf8))
        return message(200, transfer: transfer, body: w.bytes)
    }

    static func data(transfer: UInt32, _ bytes: [UInt8]) -> [UInt8] {
        var w = ByteWriter()
        w.u32(UInt32(bytes.count)); w.append(bytes)
        return message(102, transfer: transfer, body: w.bytes)
    }

    static func compressed(transfer: UInt32, inflated: Int, _ bytes: [UInt8], method: UInt16 = 1) -> [UInt8] {
        var w = ByteWriter()
        w.u16(method); w.u32(UInt32(inflated)); w.u32(UInt32(bytes.count)); w.append(bytes)
        return message(103, transfer: transfer, body: w.bytes)
    }

    /// The Mac's item record of one file; `kind` 2 is a folder.
    static func newItem(transfer: UInt32, name: String, dataBytes: UInt64, forkBytes: UInt64 = 0, kind: UInt8 = 1,
                        level: UInt16 = 0) -> [UInt8] {
        var body = Array(try! FileCopyWire.newFile(transfer: transfer, name: name, size: dataBytes,
                                                   modified: Date(timeIntervalSince1970: 1_700_000_000)).dropFirst(14))
        body[0] = kind
        body.replaceSubrange(34..<42, with: withUnsafeBytes(of: forkBytes.bigEndian, Array.init))
        body.replaceSubrange(92..<94, with: [UInt8(level >> 8), UInt8(level & 0xFF)])
        return message(101, transfer: transfer, body: body)
    }

    static func itemInfo(transfer: UInt32, files: UInt64 = 1, folders: UInt64 = 0) -> [UInt8] {
        var w = ByteWriter()
        w.u32(folders == 0 ? 1 : 0); w.u32(0); w.u64(10); w.u64(4096); w.u64(files); w.u64(0); w.u64(folders); w.u32(0)
        return message(100, transfer: transfer, body: w.bytes)
    }

    static func end(transfer: UInt32, status: Int32) -> [UInt8] {
        message(104, transfer: transfer, body: withUnsafeBytes(of: UInt32(bitPattern: status).littleEndian, Array.init))
    }

    /// The Mac's drag of these file URLs (a trailing slash marks a folder).
    static func drag(_ id: UInt32, urls: [String]) -> [UInt8] {
        let archive = ClipboardFixture.archive(urls.map { url in
            [ClipboardFixture.Flavor(type: "public.file-url", tags: [("com.apple.ostype", "furl")], data: Array(url.utf8))]
        })
        let compressed = ClipboardFixture.deflate(archive)
        var w = ByteWriter()
        w.u8(0x20); w.zeros(3); w.u32(id); w.u32(UInt32(archive.count)); w.u32(UInt32(compressed.count)); w.append(compressed)
        return w.bytes
    }

    /// The Mac's report that drag `id` ended: the header alone, with empty lengths.
    static func dragEnd(_ id: UInt32) -> [UInt8] {
        var w = ByteWriter()
        w.u8(0x20); w.zeros(3); w.u32(id); w.u32(0); w.u32(0)
        return w.bytes
    }

    static func bytes(_ count: Int, seed: UInt8 = 7) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) } }

    /// A temporary regular file standing for the picker's copy.
    static func pickedFile(_ name: String, _ bytes: [UInt8]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "picked-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name)
        try Data(bytes).write(to: url)
        return url
    }

    static func storage() throws -> (FileTransferStorage, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "transfer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (FileTransferStorage(stagingRoot: root.appending(path: "Transfers"), downloads: root.appending(path: "Documents/Download")), root)
    }
}

/// One zlib stream, sync-flushed per message (the Mac's framing of compressed data).
final class StreamDeflater {
    private var stream = z_stream()
    init() { _ = deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) }
    deinit { deflateEnd(&stream) }
    func chunk(_ input: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(input.count))) + 64)
        var input = input
        let before = stream.total_out
        input.withUnsafeMutableBufferPointer { inp in
            out.withUnsafeMutableBufferPointer { o in
                stream.next_in = inp.baseAddress; stream.avail_in = uInt(inp.count)
                stream.next_out = o.baseAddress; stream.avail_out = uInt(o.count)
                _ = zlib.deflate(&stream, Z_SYNC_FLUSH)
            }
        }
        return Array(out.prefix(Int(stream.total_out - before)))
    }
}

// MARK: wire grammar and parser bounds

@Suite("File copy wire")
struct FileCopyWireTests {
    @Test func startMessagesHaveTheDocumentedLayout() throws {
        #expect(try FileCopyWire.start(.startReceive, transfer: 7, path: "~/Desktop") == [
            0x22, 0x00, 0x00, 0x00, 0x00, 0x1C,             // type, pad, length of the rest (28)
            0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x07, // version 1, start receive, transfer 7
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // flags 0, reserved
            0x00, 0x09] + Array("~/Desktop".utf8) + [0x00])
        let send = try FileCopyWire.start(.startSend, transfer: 1, path: "/a")
        #expect(Array(send[8..<10]) == [0x00, 0x01] && Array(send[14..<18]) == [0, 0, 0, 1])     // start send, at once
        #expect(throws: WireError.self) { try FileCopyWire.start(.startSend, transfer: 1, path: "") }
        #expect(throws: WireError.self) { try FileCopyWire.start(.startSend, transfer: 1, path: "/a\u{0}b") }
        #expect(throws: WireError.self) { try FileCopyWire.start(.startSend, transfer: 1, path: "/" + String(repeating: "x", count: 1023)) }
        #expect(FileCopyWire.stop(transfer: 3) == [0x22, 0, 0, 0, 0, 8, 0, 1, 0, 5, 0, 0, 0, 3])
        #expect(FileCopyWire.end(transfer: 3, status: 1).suffix(4) == [1, 0, 0, 0])            // little-endian status
        #expect(try FileCopyWire.endStatus([0xD5, 0xFF, 0xFF, 0xFF]) == -43)
        #expect(try FileCopyWire.endStatus([0, 0, 0, 0]) == 0)
        // A truncated or overlong status is malformed, never read as success.
        for body in [[], [0xD5], [0xD5, 0xFF], [0, 0, 0], [0, 0, 0, 0, 0]] as [[UInt8]] {
            #expect(throws: WireError.self, "\(body)") { try FileCopyWire.endStatus(body) }
        }
    }

    @Test func oneDataChunkFillsAtMostOneRecord() {
        let chunk = FileCopyWire.data(transfer: 1, [UInt8](repeating: 0xAB, count: FileCopyWire.chunkSize))
        #expect(chunk.count == RecordLayer.maxRecordBody)
        #expect(Array(chunk[14..<18]) == [0, 0, 0xFF, 0xC8])                                   // 65,480
    }

    @Test func itemRecordsRoundTripWithHFSNames() throws {
        let modified = Date(timeIntervalSince1970: 1_700_000_000.5)
        let message = try FileCopyWire.newFile(transfer: 9, name: "a:b/c.pdf", size: 1 << 33, modified: modified)
        #expect(message.count == 14 + 104 + 9 + 1)
        #expect(Array(message[(14 + 104)...]) == Array("a/b:c.pdf".utf8) + [0])                // ':' and '/' exchanged
        let parsed = try FileCopyWire.Message(message)
        #expect(parsed.command == 101 && parsed.transfer == 9 && parsed.version == 1)
        let record = try FileCopyWire.ItemRecord(parsed.body)
        #expect(record.kind == .file && record.level == 0 && record.dataBytes == 1 << 33 && record.resourceForkBytes == 0)
        #expect(record.name == "a:b/c.pdf")
        #expect(abs(try #require(record.modified).timeIntervalSince(modified)) < 0.001)
        let info = try FileCopyWire.ItemInfo(Array(FileCopyWire.itemInfo(transfer: 9, fileBytes: 4097).dropFirst(14)))
        #expect(info.singleFile && info.logicalBytes == 4097 && info.files == 1 && info.folders == 0)
        #expect(Array(FileCopyWire.itemInfo(transfer: 9, fileBytes: 4097)[30..<38]) == [0, 0, 0, 0, 0, 0, 0x20, 0x00])
        #expect(throws: WireError.self) { try FileCopyWire.newFile(transfer: 1, name: "", size: 0, modified: modified) }
        #expect(throws: WireError.self) { try FileCopyWire.newFile(transfer: 1, name: String(repeating: "é", count: 128), size: 0, modified: modified) }
    }

    @Test func malformedMacBodiesAreRejected() throws {
        let good = Array(FileCopyFixture.newItem(transfer: 1, name: "x", dataBytes: 1).dropFirst(14))
        #expect(throws: WireError.self) { try FileCopyWire.ItemRecord(Array(good.prefix(104))) }     // no name
        var noTerminator = good; noTerminator[noTerminator.count - 1] = 0x41
        #expect(throws: WireError.self) { try FileCopyWire.ItemRecord(noTerminator) }
        var overlong = good; overlong[100] = 0x7F
        #expect(throws: WireError.self) { try FileCopyWire.ItemRecord(overlong) }
        var empty = good; empty[100] = 0; empty[101] = 0
        #expect(throws: WireError.self) { try FileCopyWire.ItemRecord(empty) }
        var invalid = good; invalid[104] = 0xFF
        #expect(throws: WireError.self) { try FileCopyWire.ItemRecord(invalid) }
        #expect(throws: WireError.self) { try FileCopyWire.ReceiverResult([0, 0, 0, 5, 0x41]) }
        #expect(throws: WireError.self) { try FileCopyWire.dataPayload([0, 0, 0, 3, 1, 2]) }
        #expect(throws: WireError.self) { try FileCopyWire.CompressedChunk([0, 2, 0, 0, 0, 1, 0, 0, 0, 0]) }
        #expect(throws: WireError.self) { try FileCopyWire.CompressedChunk([0, 1, 0, 0, 0, 1, 0, 0, 0, 9, 0]) }
        #expect(throws: WireError.self) { try FileCopyWire.ItemInfo([UInt8](repeating: 0, count: 51)) }
        let done = try FileCopyWire.ReceiverResult(Array(FileCopyFixture.receiverDone(transfer: 1, status: 3, name: "a/b").dropFirst(14)))
        #expect(done.status == 3 && done.name == "a:b")
    }

    private func needsMore(_ bytes: [UInt8]) throws -> Bool {
        if case .needMore = try ServerMessageParser.parse(bytes) { true } else { false }
    }

    @Test func theParserDelimitsFileCopyMessagesAcrossRecordsAndBoundsTheirLength() throws {
        let message = FileCopyFixture.data(transfer: 4, FileCopyFixture.bytes(100_000))
        #expect(try needsMore(Array(message.prefix(5))))
        #expect(try needsMore(Array(message.prefix(70_000))))
        guard case .complete(.fileCopy(let parsed), let consumed) = try ServerMessageParser.parse(message + [0x02]) else {
            Issue.record("not delimited"); return
        }
        #expect(consumed == message.count && parsed.transfer == 4 && parsed.body.count == 100_004)
        // Outside the native length range the message is a protocol violation.
        #expect(throws: WireError.self) { try ServerMessageParser.parse([0x22, 0, 0, 0, 0, 7] + [UInt8](repeating: 0, count: 7)) }
        #expect(throws: WireError.self) { try ServerMessageParser.parse([0x22, 0, 0, 0x40, 0, 1]) }
        let largest = FileCopyFixture.message(102, transfer: 1, body: [UInt8](repeating: 0, count: (4 << 20) - 8))
        guard case .complete(.fileCopy, _) = try ServerMessageParser.parse(largest) else { Issue.record("4 MiB refused"); return }
    }

    @Test func dragAndDropDestinationMessagesAreBoundedAndNeverFatal() throws {
        let drag = FileCopyFixture.drag(5, urls: ["file:///Users/x/Report%20A.pdf", "file:///Users/x/Folder/"])
        guard case .complete(.remoteDrag(let bytes), drag.count) = try ServerMessageParser.parse(drag) else {
            Issue.record("drag not delimited"); return
        }
        #expect(DragWire.decode(bytes) == .items(drag: 5, [.init(path: "/Users/x/Report A.pdf", isFolder: false),
                                                          .init(path: "/Users/x/Folder", isFolder: true)]))
        #expect(DragWire.decode(FileCopyFixture.drag(0, urls: ["file:///a"])) == .ignored)
        #expect(DragWire.decode([0x20, 0, 0, 0, 0, 0, 0, 5, 0, 0, 0, 0, 0, 0, 0, 0]) == .ended(drag: 5))
        #expect(DragWire.decode(FileCopyFixture.drag(6, urls: ["https://example.com/a", "file:///ok"])) ==
                .items(drag: 6, [.init(path: "/ok", isFolder: false)]))
        // Unreadable content names no files: the drag's selection is empty, not kept from before.
        var unreadable = FileCopyFixture.drag(7, urls: ["file:///a"])
        unreadable[unreadable.count - 1] ^= 0xFF
        #expect(DragWire.decode(unreadable) == .items(drag: 7, []))
        // Beyond the inbound bound: skipped unread, never buffered.
        let huge: [UInt8] = [0x20, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0x00, 0x50, 0x00, 0x00]
        guard case .discard(.remoteDragOversize(let compressed), 16, let skip) = try ServerMessageParser.parse(huge) else {
            Issue.record("oversize drag not discarded"); return
        }
        #expect(compressed == 0x50_0000 && skip == 0x50_0000)
        let drop: [UInt8] = [0x1E, 0, 0, 0, 0, 0, 0, 9, 0, 0, 0, 3] + Array("/tm".utf8)
        guard case .complete(.dropDestination(9, let path), 15) = try ServerMessageParser.parse(drop) else {
            Issue.record("drop destination not delimited"); return
        }
        #expect(path == Array("/tm".utf8))
        guard case .discard(.dropDestination(9, nil), 12, 1024) = try ServerMessageParser.parse([0x1E, 0, 0, 0, 0, 0, 0, 9, 0, 0, 4, 0]) else {
            Issue.record("overlong drop path not skipped"); return
        }
        // Beyond the framing sanity bounds a length can only be a desynchronized
        // stream: a violation, never a silent skip of the control traffic behind it.
        guard case .discard(.dropDestination(9, nil), 12, 65_536) = try ServerMessageParser.parse([0x1E, 0, 0, 0, 0, 0, 0, 9, 0, 1, 0, 0]) else {
            Issue.record("drop path at the bound not skipped"); return
        }
        #expect(throws: WireError.self) { try ServerMessageParser.parse([0x1E, 0, 0, 0, 0, 0, 0, 9, 0, 1, 0, 1]) }
        #expect(throws: WireError.self) { try ServerMessageParser.parse([0x1E, 0, 0, 0, 0, 0, 0, 9, 0xFF, 0xFF, 0xFF, 0xFF]) }
        guard case .discard(.remoteDragOversize, 16, 100 << 20) =
                try ServerMessageParser.parse([0x20, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0x06, 0x40, 0x00, 0x00]) else {
            Issue.record("drag at the native bound not skipped"); return
        }
        #expect(throws: WireError.self) { try ServerMessageParser.parse([0x20, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0x06, 0x40, 0x00, 0x01]) }
        #expect(throws: WireError.self) { try ServerMessageParser.parse([0x20, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF]) }
    }

    @Test func oneStreamInflatesSyncFlushedMessagesExactly() throws {
        let deflater = StreamDeflater(), inflater = try StreamInflater()
        let a = FileCopyFixture.bytes(70_000, seed: 1), b = FileCopyFixture.bytes(5, seed: 2)
        #expect(try inflater.inflate(deflater.chunk(a)[...], exactly: a.count) == a)
        #expect(try inflater.inflate(deflater.chunk(b)[...], exactly: b.count) == b)
        let c = FileCopyFixture.bytes(100, seed: 3)
        #expect(throws: WireError.self) { try inflater.inflate(deflater.chunk(c)[...], exactly: 99) }   // more than declared
    }
}

// MARK: storage policy

@Suite("File transfer storage")
struct FileTransferStorageTests {
    @Test func namesAreOneValidatedComponent() {
        for name in ["", ".", "..", "a/b", "a\u{0}b", String(repeating: "x", count: 256)] {
            #expect(!FileTransferStorage.isValidName(name), "\(name.debugDescription)")
        }
        for name in ["a:b", ".hidden", "é.txt", String(repeating: "x", count: 255), "..."] {
            #expect(FileTransferStorage.isValidName(name))
        }
        #expect(FileTransferStorage.collisionKey("Report.PDF") == FileTransferStorage.collisionKey("report.pdf"))
        #expect(FileTransferStorage.collisionKey("e\u{301}te\u{301}") == FileTransferStorage.collisionKey("ÉTÉ"))
        #expect(FileTransferStorage.candidate("a.pdf", number: 2) == "a 2.pdf")
        #expect(FileTransferStorage.candidate("a.tar.gz", number: 3) == "a.tar 3.gz")
        #expect(FileTransferStorage.candidate(".bashrc", number: 2) == ".bashrc 2")
        #expect(FileTransferStorage.candidate("noext", number: 2) == "noext 2")
        #expect(FileTransferStorage.candidate(String(repeating: "x", count: 255), number: 2) == nil)
    }

    @Test func publicationNeverOverwritesWithoutAChoiceAndReplacesOnlyAFileAtomically() throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        func staged(_ text: String) throws -> URL {
            let url = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
            try Data(text.utf8).write(to: url)
            return url
        }
        let download = try storage.downloadFolder()
        #expect(try storage.publish(try staged("one"), as: "Report.pdf", choice: nil) == "Report.pdf")
        // Same name, other case or composition: never overwritten silently.
        #expect(try storage.publish(try staged("two"), as: "report.PDF", choice: nil) == "report 2.PDF")
        #expect(try storage.publish(try staged("three"), as: "Report.pdf", choice: .keepBoth) == "Report 3.pdf")
        #expect(try String(contentsOf: download.appending(path: "Report.pdf"), encoding: .utf8) == "one")
        // Replace: the existing file's own name, the new bytes, nothing else touched.
        #expect(try storage.publish(try staged("four"), as: "REPORT.pdf", choice: .replace) == "Report.pdf")
        #expect(try String(contentsOf: download.appending(path: "Report.pdf"), encoding: .utf8) == "four")
        #expect(try String(contentsOf: download.appending(path: "report 2.PDF"), encoding: .utf8) == "two")
        // A folder in the way is never replaced; the staged file stays for its owner to discard.
        try FileManager.default.createDirectory(at: download.appending(path: "Folder"), withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: download.appending(path: "Folder/inside.txt"))
        let blocked = try staged("five")
        #expect(throws: TransferStorageError.cannotReplace) { try storage.publish(blocked, as: "folder", choice: .replace) }
        #expect(FileManager.default.fileExists(atPath: blocked.path(percentEncoded: false)))
        #expect(try String(contentsOf: download.appending(path: "Folder/inside.txt"), encoding: .utf8) == "keep")
        #expect(throws: TransferStorageError.invalidName) { try storage.publish(blocked, as: "../escape", choice: nil) }
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: download.path(percentEncoded: false))) ==
                ["Report.pdf", "report 2.PDF", "Report 3.pdf", "Folder"])
    }

    @Test func aLinkInPlaceOfTheDownloadFolderIsRefusedAndNothingIsWrittenThroughIt() throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = root.appending(path: "elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appending(path: "Documents"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: storage.downloads, withDestinationURL: elsewhere)
        let staged = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        #expect(throws: TransferStorageError.unavailableFolder) { try storage.publish(staged, as: "a.txt", choice: nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path(percentEncoded: false)).isEmpty)
    }

    @Test func onlyRegularFilesAreStagedForUploadUnderTheirOriginalName() throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let picked = try FileCopyFixture.pickedFile("Résumé 2026.pdf", FileCopyFixture.bytes(1000))
        let folder = try storage.makeOperationFolder()
        let staged = try storage.stageUpload(picked, in: folder)
        #expect(staged.name == "Résumé 2026.pdf" && staged.size == 1000 && staged.moved)     // the same-volume rename
        #expect(try staged.handle.readToEnd() == Data(FileCopyFixture.bytes(1000)))
        let inStaging = folder.appending(path: "upload")
        #expect(FileManager.default.fileExists(atPath: inStaging.path(percentEncoded: false)))
        #expect(!FileManager.default.fileExists(atPath: picked.path(percentEncoded: false)))
        let link = picked.deletingLastPathComponent().appending(path: "link.pdf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inStaging)
        #expect(throws: TransferStorageError.notRegularFile) { try storage.stageUpload(link, in: try storage.makeOperationFolder()) }
        let package = picked.deletingLastPathComponent().appending(path: "Doc.pages")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        #expect(throws: TransferStorageError.notRegularFile) { try storage.stageUpload(package, in: try storage.makeOperationFolder()) }
        #expect(FileManager.default.fileExists(atPath: package.path(percentEncoded: false)))
    }

    @Test func aFileThatCannotBeMovedIsReadInPlaceWithoutACopyAndStaysReadable() throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = FileCopyFixture.bytes(3 * FileCopyWire.chunkSize + 5)
        let picked = try FileCopyFixture.pickedFile("locked.bin", bytes)
        let parent = picked.deletingLastPathComponent()
        // A folder this app may read but not change: the rename fails, as across volumes.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path(percentEncoded: false)) }
        let folder = try storage.makeOperationFolder()
        let staged = try storage.stageUpload(picked, in: folder)
        #expect(!staged.moved && staged.size == UInt64(bytes.count))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)).isEmpty)   // nothing copied
        #expect(try Data(contentsOf: picked) == Data(bytes))                                                    // the source untouched
        // The open descriptor pins the file even once the system removes its copy.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path(percentEncoded: false))
        try FileManager.default.removeItem(at: picked)
        #expect(try staged.handle.readToEnd() == Data(bytes))
    }

    @Test func aStagedDownloadIsPublishedOnlyAtItsVerifiedLength() throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let staged = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        try Data("12345".utf8).write(to: staged)
        #expect(throws: TransferStorageError.io(EIO)) { try storage.publish(staged, as: "a.txt", size: 4, choice: nil) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: try storage.downloadFolder().path(percentEncoded: false)).isEmpty)
        #expect(try storage.publish(staged, as: "a.txt", size: 5, choice: nil) == "a.txt")
    }

    @Test func restartCleanupRemovesOnlyEarlierStaging() throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = FileTransferStorage(stagingRoot: storage.stagingRoot, downloads: storage.downloads)
        let stale = try earlier.makeDownloadFile(in: try earlier.makeOperationFolder())
        let current = try storage.makeOperationFolder()
        let published = try storage.downloadFolder().appending(path: "kept.txt")
        try Data("kept".utf8).write(to: published)
        storage.removeEarlierStaging()
        #expect(!FileManager.default.fileExists(atPath: stale.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: current.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: published.path(percentEncoded: false)))
        // Discard is idempotent and confined to this process's staging.
        storage.discard(current); storage.discard(current)
        #expect(!FileManager.default.fileExists(atPath: current.path(percentEncoded: false)))
        storage.discard(storage.downloads)
        #expect(FileManager.default.fileExists(atPath: published.path(percentEncoded: false)))
        let backup = try storage.stagingRoot.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(backup == true)
    }
}

// MARK: engine

/// A scripted session: records what the engine sends and stops, and can hold
/// a send (`gate`) or answer it with a scripted outcome.
final class FakeFilePort: Sendable {
    private struct State {
        var sent: [[UInt8]] = []
        /// Every send attempt, whatever its outcome.
        var attempted: [[UInt8]] = []
        var stops: [UInt32] = []
        var outcomes: [AccessoryOutcome] = []
        var holdAt: Int?
    }
    private let state = Mutex(State())
    let gate = SendGate()
    let accepts: Bool
    init(accepts: Bool = true) { self.accepts = accepts }

    var sent: [[UInt8]] { state.withLock { $0.sent } }
    var stops: [UInt32] { state.withLock { $0.stops } }
    /// How often a message with `command` was offered to the port, sealed or not.
    func attempts(_ command: UInt16) -> Int {
        state.withLock { $0.attempted }.filter { (try? FileCopyWire.Message($0))?.command == command }.count
    }
    func script(_ outcomes: AccessoryOutcome...) { state.withLock { $0.outcomes += outcomes } }
    /// Holds every send once `count` messages were sent.
    func hold(after count: Int) { state.withLock { $0.holdAt = count } }
    var messages: [FileCopyWire.Message] { sent.compactMap { try? FileCopyWire.Message($0) } }
    var lastTransfer: UInt32? { messages.last?.transfer }

    var port: FileCopyPort {
        FileCopyPort(accepts: { [accepts] in accepts }, send: { [self] message, _ in
            state.withLock { $0.attempted.append(message) }
            if state.withLock({ s in s.holdAt.map { s.sent.count >= $0 } ?? false }) { gate.close() }
            await gate.pass()
            return state.withLock { s in
                let outcome = s.outcomes.isEmpty ? .submitted : s.outcomes.removeFirst()
                if outcome == .submitted { s.sent.append(message) }
                return outcome
            }
        }, stop: { [self] transfer in state.withLock { $0.stops.append(transfer) } })
    }
}

@Suite("File copy engine")
struct FileCopyEngineTests {
    static let token = AccessoryToken(generation: 1, operation: 1)

    private func eventually(_ timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }

    private func staged(_ bytes: [UInt8], name: String = "data.bin") throws -> StagedUpload {
        let url = try FileCopyFixture.pickedFile(name, bytes)
        return StagedUpload(handle: try FileHandle(forReadingFrom: url), name: name, size: UInt64(bytes.count),
                            modified: Date(timeIntervalSince1970: 1_700_000_000), moved: false)
    }

    enum EndInterval: String, CaseIterable, CustomTestStringConvertible {
        case sealed, sealedAfterCancel, neverSealed, deliveryUnknown, revokedBeforeSeal
        var testDescription: String { rawValue }
    }

    /// The Mac can answer the sealed End before the send of End returns here (its
    /// completion crosses several hops). That answer is held, never failed, and
    /// counts only once End is known to be sealed.
    @Test(arguments: EndInterval.allCases)
    func aSuccessArrivingWhileEndIsBeingSentCountsOnlyForASealedEnd(_ interval: EndInterval) async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let id = UUID()
        fake.hold(after: 4)                                          // start, totals, record, one chunk: End is held
        let task = Task { await engine.upload(id, try staged(FileCopyFixture.bytes(10), name: "fast.txt"), token: Self.token,
                                              progress: { _, _ in }) }
        #expect(await eventually { fake.gate.waiting == 1 })
        let t = try #require(fake.lastTransfer)
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: t, status: 0, name: "fast 2.txt")))
        #expect(await engine.ignoredMessages == 0)
        switch interval {
        case .sealed: break
        case .sealedAfterCancel: await engine.cancel(id)
        case .neverSealed: fake.script(.unavailable)                  // the session ended before sealing
        case .deliveryUnknown: fake.script(.failed)                   // the write failed: sealed or not, unknown
        case .revokedBeforeSeal: await engine.interrupt(); fake.script(.cancelled)
        }
        fake.gate.open()
        let result = try await task.value
        switch interval {
        case .sealed, .sealedAfterCancel:
            #expect(result == .uploaded(savedName: "fast 2.txt"))
            #expect(fake.stops.isEmpty && fake.messages.last?.command == 104)
        case .neverSealed, .deliveryUnknown, .revokedBeforeSeal:
            #expect(result == .ended(.unconfirmed(cancelled: false)))      // never "nothing was saved", never success
            #expect(fake.stops == [t] && !fake.messages.contains { $0.command == 104 })
        }
    }

    /// A success that arrives during an End attempt the session then refuses as busy
    /// (never sealed) answers no End: it neither confirms the upload nor survives to a
    /// retry. The exchange ends as a protocol failure with a stop, without retrying End.
    @Test func aSuccessDuringAnEndAttemptRefusedAsBusyIsNeverCarriedToARetry() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        fake.hold(after: 4)                                          // End's first attempt is held
        let task = Task { await engine.upload(UUID(), try staged(FileCopyFixture.bytes(10), name: "early.txt"),
                                              token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.gate.waiting == 1 && fake.attempts(104) == 1 })
        let t = try #require(fake.lastTransfer)
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: t, status: 0, name: "early.txt")))
        fake.script(.busy)                                           // that attempt was never sealed
        fake.hold(after: .max)                                       // a retry would pass and be sealed
        fake.gate.open()
        #expect(try await task.value == .ended(.failed(.protocolError)))
        #expect(fake.attempts(104) == 1 && !fake.messages.contains { $0.command == 104 })
        #expect(fake.stops == [t])
    }

    /// A busy End attempt without any answer is retried as before; a success arriving
    /// during the retry that is then sealed confirms the upload.
    @Test func aSuccessDuringARetriedEndThatIsSealedConfirmsTheUpload() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        fake.hold(after: 4)
        let task = Task { await engine.upload(UUID(), try staged(FileCopyFixture.bytes(10), name: "fast.txt"),
                                              token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.gate.waiting == 1 && fake.attempts(104) == 1 })
        let t = try #require(fake.lastTransfer)
        fake.script(.busy)
        fake.gate.open()                                             // the first attempt is refused as busy
        #expect(await eventually { fake.gate.waiting == 1 && fake.attempts(104) == 2 })   // the retry is held
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: t, status: 0, name: "fast 2.txt")))
        #expect(await engine.ignoredMessages == 0)
        fake.gate.open()                                             // the retry is sealed
        #expect(try await task.value == .uploaded(savedName: "fast 2.txt"))
        #expect(fake.stops.isEmpty && fake.messages.filter { $0.command == 104 }.count == 1)
    }

    @Test func aFileReadInPlaceUploadsExactlyItsBytes() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = FileCopyFixture.bytes(2 * FileCopyWire.chunkSize + 77)
        let picked = try FileCopyFixture.pickedFile("in place.bin", bytes)
        let parent = picked.deletingLastPathComponent().path(percentEncoded: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent)
        let file = try storage.stageUpload(picked, in: try storage.makeOperationFolder())
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent)
        try FileManager.default.removeItem(at: picked)                   // the system's copy is gone; the descriptor remains
        #expect(!file.moved)
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let task = Task { await engine.upload(UUID(), file, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.last?.command == 104 })
        #expect(fake.messages.filter { $0.command == 102 }.flatMap { Array($0.body.dropFirst(4)) } == bytes)
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: try #require(fake.lastTransfer),
                                                                                   status: 0, name: "in place.bin")))
        #expect(await task.value == .uploaded(savedName: "in place.bin"))
    }

    @Test func anUploadStreamsOneRecordPerChunkAndSucceedsOnlyOnTheMacsReport() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let bytes = FileCopyFixture.bytes(2 * FileCopyWire.chunkSize + 123)
        let task = Task { await engine.upload(UUID(), try staged(bytes, name: "Q3 report.pdf"), token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.last?.command == 104 })
        let messages = fake.messages
        #expect(messages.map(\.command) == [2, 100, 101, 102, 102, 102, 104])
        #expect(Set(messages.map(\.transfer)).count == 1 && messages[0].transfer != 0)
        #expect(fake.sent.allSatisfy { $0.count <= RecordLayer.maxRecordBody })
        #expect(messages.filter { $0.command == 102 }.flatMap { Array($0.body.dropFirst(4)) } == bytes)
        #expect(Array(messages[0].body.suffix(10)) == Array("~/Desktop".utf8) + [0])
        #expect(try FileCopyWire.ItemRecord(messages[2].body).name == "Q3 report.pdf")
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: messages[0].transfer, status: 0,
                                                                                   name: "Q3 report 2.pdf")))
        #expect(try await task.value == .uploaded(savedName: "Q3 report 2.pdf"))
        #expect(fake.stops.isEmpty)
    }

    @Test func theMacsRefusalOrAnEarlySuccessIsNeverReportedAsSaved() async throws {
        let refused = FakeFilePort(), engine = FileCopyEngine(port: refused.port)
        let first = Task { await engine.upload(UUID(), try staged([1, 2, 3]), token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { refused.messages.last?.command == 104 })
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: try #require(refused.lastTransfer), status: 4, name: "")))
        #expect(try await first.value == .ended(.failed(.macCouldNotSave(4))))

        // A success before this side ended the item: not the item's result.
        let early = FakeFilePort(), second = FileCopyEngine(port: early.port)
        early.hold(after: 4)                                         // start, totals, record, first chunk
        let task = Task { await second.upload(UUID(), try staged(FileCopyFixture.bytes(200_000)), token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { early.gate.waiting == 1 })
        await second.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: try #require(early.lastTransfer), status: 0, name: "x")))
        early.gate.open()
        #expect(try await task.value == .ended(.failed(.protocolError)))
        #expect(early.stops == [try #require(early.lastTransfer)])
    }

    @Test func cancellingAnUploadStopsItOnceAndReportsTheMacsStateAsUnknown() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let id = UUID()
        fake.hold(after: 4)
        let task = Task { await engine.upload(id, try staged(FileCopyFixture.bytes(5 * FileCopyWire.chunkSize)), token: Self.token,
                                              progress: { _, _ in }) }
        #expect(await eventually { fake.gate.waiting == 1 })        // the second chunk in flight, none queued behind it
        await engine.cancel(id); await engine.cancel(id)
        fake.gate.open()
        #expect(try await task.value == .ended(.unconfirmed(cancelled: true)))
        let transfer = try #require(fake.lastTransfer)
        #expect(fake.stops == [transfer])
        #expect(fake.messages.filter { $0.command == 102 }.count < 5 && !fake.messages.contains { $0.command == 104 })
        // Late records of the stopped transfer are ignored.
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: transfer, status: 0, name: "late")))
        let ignored = await engine.ignoredMessages, idle = await engine.isIdle
        #expect(ignored == 1 && idle)
    }

    @Test func aCancelBeforeTheStartOrARevokedStartSendsNothingAndNeedsNoStop() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let id = UUID()
        await engine.cancel(id)
        #expect(await engine.upload(id, try staged([1]), token: Self.token, progress: { _, _ in }) == .ended(.cancelled))
        fake.script(.unavailable)                                    // the gate was revoked before sealing
        #expect(await engine.upload(UUID(), try staged([1]), token: Self.token, progress: { _, _ in }) == .ended(.interrupted))
        #expect(fake.sent.isEmpty && fake.stops.isEmpty)
        let refusing = FakeFilePort(accepts: false)
        #expect(await FileCopyEngine(port: refusing.port).upload(UUID(), try staged([1]), token: Self.token, progress: { _, _ in })
                == .ended(.failed(.unavailable)))
        #expect(refusing.sent.isEmpty)
    }

    @Test func aMacThatNeverAnswersEndsInAnUnconfirmedOutcome() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port, responseTimeout: .milliseconds(200))
        #expect(await engine.upload(UUID(), try staged([1, 2]), token: Self.token, progress: { _, _ in })
                == .ended(.unconfirmed(cancelled: false)))
        #expect(fake.stops == [try #require(fake.lastTransfer)])
        let download = FakeFilePort(), receiver = FileCopyEngine(port: download.port, responseTimeout: .milliseconds(200))
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        #expect(await receiver.download(UUID(), path: "/a", into: file, token: Self.token, progress: { _, _ in })
                == .ended(.failed(.noResponse)))
    }

    @Test func aDownloadKeepsTheDataForkOfPlainAndCompressedMessagesExactly() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        let data = FileCopyFixture.bytes(300_000), fork = FileCopyFixture.bytes(1_000, seed: 9)
        let task = Task { await engine.download(UUID(), path: "/Users/x/Mac file.bin", into: file, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.count == 1 })
        let start = try #require(fake.messages.first)
        #expect(start.command == 1 && Array(start.body.prefix(4)) == [0, 0, 0, 1])
        let t = start.transfer
        let deflater = StreamDeflater()
        let tail = Array(data[200_000...]) + fork
        for message in [FileCopyFixture.itemInfo(transfer: t),
                        FileCopyFixture.newItem(transfer: t, name: "Mac file.bin", dataBytes: 300_000, forkBytes: 1_000),
                        FileCopyFixture.data(transfer: t, Array(data[..<200_000])),
                        FileCopyFixture.compressed(transfer: t, inflated: 50_000, deflater.chunk(Array(tail[..<50_000]))),
                        FileCopyFixture.compressed(transfer: t, inflated: tail.count - 50_000, deflater.chunk(Array(tail[50_000...]))),
                        FileCopyFixture.end(transfer: t, status: 0)] {
            await engine.receive(try FileCopyWire.Message(message))
        }
        let result = await task.value
        #expect(result == .downloaded(StagedDownload(url: file, name: "Mac file.bin", size: 300_000)))
        #expect(try Data(contentsOf: file) == Data(data))                       // the resource fork is not kept
        #expect(fake.stops.isEmpty)
    }

    @Test(arguments: [
        ("folder", [FileCopyFixture.newItem(transfer: 0, name: "F", dataBytes: 0, kind: 2)], TransferOutcome.failed(.notRegularFile)),
        ("folder totals", [FileCopyFixture.itemInfo(transfer: 0, files: 3, folders: 1)], .failed(.notRegularFile)),
        ("nested", [FileCopyFixture.newItem(transfer: 0, name: "x", dataBytes: 1, level: 1)], .failed(.notRegularFile)),
        ("second item", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 0),
                         FileCopyFixture.newItem(transfer: 0, name: "b", dataBytes: 0)], .failed(.notRegularFile)),
        ("bad name", [FileCopyFixture.newItem(transfer: 0, name: "..", dataBytes: 1)], .failed(.invalidName)),
        ("overlong data", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 2),
                           FileCopyFixture.data(transfer: 0, [1, 2, 3])], .failed(.protocolError)),
        ("data first", [FileCopyFixture.data(transfer: 0, [1])], .failed(.protocolError)),
        ("inflate bound", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 10),
                           FileCopyFixture.compressed(transfer: 0, inflated: 11, [0])], .failed(.protocolError)),
        ("short", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 10),
                   FileCopyFixture.data(transfer: 0, [1]), FileCopyFixture.end(transfer: 0, status: 0)], .failed(.incomplete)),
        ("not found", [FileCopyFixture.end(transfer: 0, status: -43)], .failed(.macCouldNotSend(-43))),
        ("version", [FileCopyFixture.message(100, transfer: 0, body: [], version: 2)], .failed(.protocolError)),
        ("empty end", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 0), FileCopyFixture.message(104, transfer: 0)],
         .failed(.protocolError)),
        ("short end", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 0),
                       FileCopyFixture.message(104, transfer: 0, body: [0xD5, 0xFF])], .failed(.protocolError)),
        ("missing fork", [FileCopyFixture.newItem(transfer: 0, name: "a", dataBytes: 2, forkBytes: 3),
                          FileCopyFixture.data(transfer: 0, [1, 2]), FileCopyFixture.end(transfer: 0, status: 0)], .failed(.incomplete)),
    ])
    func aDownloadThatIsNotOneCompleteRegularFileIsNeverStaged(_ label: String, _ script: [[UInt8]], _ expected: TransferOutcome) async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        let task = Task { await engine.download(UUID(), path: "/a", into: file, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.count == 1 })
        let t = try #require(fake.lastTransfer)
        for var message in script {
            message.replaceSubrange(10..<14, with: [UInt8(t >> 24), UInt8((t >> 16) & 0xFF), UInt8((t >> 8) & 0xFF), UInt8(t & 0xFF)])
            await engine.receive(try FileCopyWire.Message(message))
        }
        #expect(await task.value == .ended(expected), "\(label)")
        // The Mac's own end needs no stop; every refusal here stops the transfer.
        if case .failed(.macCouldNotSend) = expected { #expect(fake.stops.isEmpty) }
        else if expected != .failed(.incomplete) { #expect(fake.stops == [t]) }
    }

    @Test func aStagedFileShorterThanItsDataForkIsNeverComplete() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        let task = Task { await engine.download(UUID(), path: "/a", into: file, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.count == 1 })
        let t = try #require(fake.lastTransfer)
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.newItem(transfer: t, name: "a", dataBytes: 4)))
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.data(transfer: t, [1, 2, 3, 4])))
        #expect(truncate(file.path(percentEncoded: false), 2) == 0)       // the staged file lost bytes
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.end(transfer: t, status: 0)))
        #expect(await task.value == .ended(.failed(.incomplete)))
    }

    @Test func chatterOutsideTheExchangeNeverKeepsASilentTransferAlive() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port, responseTimeout: .milliseconds(300))
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        let task = Task { await engine.download(UUID(), path: "/a", into: file, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.count == 1 })
        let t = try #require(fake.lastTransfer)
        let wrongDirection = try FileCopyWire.Message(FileCopyFixture.receiverDone(transfer: t, status: 0, name: "x"))
        let unknown = try FileCopyWire.Message(FileCopyFixture.message(999, transfer: t))
        let chatter = Task {
            while !Task.isCancelled {
                await engine.receive(wrongDirection)
                await engine.receive(unknown)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { chatter.cancel() }
        #expect(await task.value == .ended(.failed(.noResponse)))
        #expect(fake.stops == [t])
    }

    @Test func aCancelledDownloadStopsAndItsLateRecordsNeverReachTheNextTransfer() async throws {
        let fake = FakeFilePort(), engine = FileCopyEngine(port: fake.port)
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let first = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        let task = Task { await engine.download(id, path: "/a", into: first, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.count == 1 })
        let old = try #require(fake.lastTransfer)
        await engine.receive(try FileCopyWire.Message(FileCopyFixture.newItem(transfer: old, name: "a", dataBytes: 4)))
        await engine.cancel(id)
        #expect(await task.value == .ended(.cancelled))
        #expect(fake.stops == [old])
        let second = try storage.makeDownloadFile(in: try storage.makeOperationFolder())
        let next = Task { await engine.download(UUID(), path: "/b", into: second, token: Self.token, progress: { _, _ in }) }
        #expect(await eventually { fake.messages.count == 2 })
        let new = try #require(fake.lastTransfer)
        #expect(new != old)
        for message in [FileCopyFixture.data(transfer: old, [9, 9, 9, 9]), FileCopyFixture.end(transfer: old, status: 0),
                        FileCopyFixture.newItem(transfer: new, name: "b", dataBytes: 2), FileCopyFixture.data(transfer: new, [1, 2]),
                        FileCopyFixture.end(transfer: new, status: 0)] {
            await engine.receive(try FileCopyWire.Message(message))
        }
        #expect(await next.value == .downloaded(StagedDownload(url: second, name: "b", size: 2)))
        #expect(try Data(contentsOf: second) == Data([1, 2]))
        #expect(await engine.ignoredMessages == 2)
    }
}

// MARK: per-session owner

@Suite("File transfers of a session", .serialized)
@MainActor
struct FileTransfersTests {
    static func authorization(_ operation: UInt64) -> FeatureAuthorization {
        FeatureAuthorization(session: SessionToken(profileID: UUID(), generation: 1), operation: operation)
    }

    private func eventually(_ timeout: Duration = .seconds(5), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }

    private func state(_ files: FileTransfers, _ index: Int) -> FileTransfer.State? {
        files.transfers.indices.contains(index) ? files.transfers[index].state : nil
    }

    static let grant1 = authorization(1).accessoryToken

    /// Runs one Mac file through the owner up to its publication decision.
    private func receive(_ files: FileTransfers, _ fake: FakeFilePort, name: String, bytes: [UInt8], sent: Int) async throws {
        files.macDragged(.items(drag: UInt32(sent), [.init(path: "/Users/x/\(name)", isFolder: false)]), under: Self.grant1)
        #expect(files.downloadMacSelection(try #require(files.macSelection)))
        #expect(await eventually { fake.messages.count == sent })
        let t = try #require(fake.lastTransfer)
        for message in [FileCopyFixture.newItem(transfer: t, name: name, dataBytes: UInt64(bytes.count)),
                        FileCopyFixture.data(transfer: t, bytes), FileCopyFixture.end(transfer: t, status: 0)] {
            await files.engine.receive(try FileCopyWire.Message(message))
        }
    }

    @Test func aTakenNameWaitsForTheUsersChoiceAndNothingIsOverwrittenSilently() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        let download = try storage.downloadFolder()
        try Data("original".utf8).write(to: download.appending(path: "Plan.key"))

        try await receive(files, fake, name: "Plan.key", bytes: Array("first".utf8), sent: 1)
        #expect(await eventually { files.conflict?.name == "Plan.key" })
        #expect(files.conflict?.canReplace == true && state(files, 0) == .deciding)
        files.resolveConflict(.keepBoth)
        #expect(state(files, 0) == .done(.completed(savedName: "Plan 2.key")))

        try await receive(files, fake, name: "plan.KEY", bytes: Array("second".utf8), sent: 2)
        #expect(await eventually { files.conflict != nil })
        files.resolveConflict(nil)
        #expect(state(files, 1) == .done(.cancelled))

        try await receive(files, fake, name: "Plan.key", bytes: Array("third".utf8), sent: 3)
        #expect(await eventually { files.conflict != nil })
        files.resolveConflict(.replace)
        #expect(state(files, 2) == .done(.completed(savedName: "Plan.key")))
        #expect(try String(contentsOf: download.appending(path: "Plan.key"), encoding: .utf8) == "third")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: download.path(percentEncoded: false))) == ["Plan.key", "Plan 2.key"])
        // Every operation's staging is gone.
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.processFolder.path(percentEncoded: false)).isEmpty)
    }

    /// The copy starts on the explicit command alone: nothing has to be
    /// presented for it. How it ended is told as a notice, never before it is
    /// true: a taken name still waits for the person's choice, with nothing
    /// saved and nothing claimed meanwhile.
    @Test func aCopyStartsOnItsCommandAloneAndItsOutcomeIsToldOnlyOnceTrue() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        let download = try storage.downloadFolder()

        try await receive(files, fake, name: "Report.pdf", bytes: Array("one".utf8), sent: 1)
        #expect(await eventually { state(files, 0) == .done(.completed(savedName: "Report.pdf")) })
        #expect(files.conflict == nil)                                             // no decision was needed, none was asked
        #expect(files.notice == "Saved in Files › Vicinia › Download as “Report.pdf”")
        #expect(try String(contentsOf: download.appending(path: "Report.pdf"), encoding: .utf8) == "one")

        // The same name again: the choice is asked, and until it is made nothing says the file was saved.
        try await receive(files, fake, name: "Report.pdf", bytes: Array("two".utf8), sent: 2)
        #expect(await eventually { files.conflict?.name == "Report.pdf" })
        #expect(state(files, 1) == .deciding && files.notice?.contains("Report 2.pdf") != true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: download.path(percentEncoded: false)) == ["Report.pdf"])
        files.resolveConflict(.keepBoth)
        #expect(files.notice == "Saved in Files › Vicinia › Download as “Report 2.pdf”")
        // Declined: the person's own choice is not announced back to them.
        try await receive(files, fake, name: "Report.pdf", bytes: Array("three".utf8), sent: 3)
        #expect(await eventually { files.conflict != nil })
        files.resolveConflict(nil)
        #expect(state(files, 2) == .done(.cancelled) && files.notice == "Saved in Files › Vicinia › Download as “Report 2.pdf”")

        // A folder is refused before any request: told with its name.
        files.macDragged(.items(drag: 9, [.init(path: "/Users/x/Folder", isFolder: true)]), under: Self.grant1)
        #expect(files.downloadMacSelection(try #require(files.macSelection)))
        #expect(state(files, 3) == .done(.failed(.notRegularFile)))
        #expect(files.notice == "Folder — \(TransferIssue.notRegularFile.message(.fromMac))")
        #expect(fake.messages.count == 3)
    }

    /// A transfer that ends while the person is away is told when they are
    /// back in the same session; nothing is told once the session has ended.
    @Test func anOutcomeReachedWhileRevokedIsToldAtTheNextGrantAndNeverAfterTheEnd() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        files.macDragged(.items(drag: 1, [.init(path: "/a/one", isFolder: false)]), under: Self.grant1)
        files.downloadMacSelection(try #require(files.macSelection))
        #expect(await eventually { fake.messages.count == 1 })
        files.revoke(.background)
        #expect(await eventually { state(files, 0) == .done(.interrupted) })
        #expect(files.notice == nil)                                               // nobody is looking
        files.grant(Self.authorization(2))
        #expect(files.notice == "one — \(TransferOutcome.interrupted.message(.fromMac))")

        // Several: one line that says how many and where each one is.
        let grant2 = Self.authorization(2).accessoryToken
        files.macDragged(.items(drag: 2, [.init(path: "/a/two", isFolder: false), .init(path: "/a/three", isFolder: false)]), under: grant2)
        files.downloadMacSelection(try #require(files.macSelection))
        files.revoke(.deviceLock)
        #expect(await eventually { files.transfers.allSatisfy(\.isFinished) })
        files.grant(Self.authorization(3))
        #expect(files.notice?.hasPrefix("2 transfers ended") == true)

        // The session ends: its interrupted transfers are in no notice.
        let grant3 = Self.authorization(3).accessoryToken
        files.macDragged(.items(drag: 3, [.init(path: "/a/four", isFolder: false)]), under: grant3)
        files.downloadMacSelection(try #require(files.macSelection))
        let before = files.notice
        files.end()
        #expect(await eventually { files.transfers.allSatisfy(\.isFinished) })
        files.grant(Self.authorization(4))
        #expect(files.notice == before)
    }

    @Test func revocationInterruptsEverythingAndAStaleDownloadIsNeverPublished() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        files.macDragged(.items(drag: 1, [.init(path: "/a/one", isFolder: false), .init(path: "/a/two", isFolder: false),
                                          .init(path: "/a/Folder", isFolder: true)]), under: Self.grant1)
        files.downloadMacSelection(try #require(files.macSelection))
        #expect(state(files, 2) == .done(.failed(.notRegularFile)))                // refused without a request
        #expect(await eventually { fake.messages.count == 1 })
        let t = try #require(fake.lastTransfer)
        await files.engine.receive(try FileCopyWire.Message(FileCopyFixture.newItem(transfer: t, name: "one", dataBytes: 1)))
        await files.engine.receive(try FileCopyWire.Message(FileCopyFixture.data(transfer: t, [1])))

        files.revoke(.deviceLock)
        #expect(state(files, 1) == .done(.interrupted))                            // waiting: never started
        #expect(await eventually { state(files, 0) == .done(.interrupted) })
        #expect(fake.stops == [t])
        #expect(files.macSelection == nil && !files.isAuthorized)
        // The Mac's late end arrives after the new grant: it is never published.
        files.grant(Self.authorization(2))
        await files.engine.receive(try FileCopyWire.Message(FileCopyFixture.end(transfer: t, status: 0)))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fake.messages.count == 1)                                          // nothing restarted or retried
        #expect((try? FileManager.default.contentsOfDirectory(atPath: storage.downloads.path(percentEncoded: false)))?.isEmpty ?? true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.processFolder.path(percentEncoded: false)).isEmpty)
    }

    @Test func aReceivedFileWaitingForAChoiceIsDiscardedOnRevocation() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        let download = try storage.downloadFolder()
        try Data("original".utf8).write(to: download.appending(path: "a.txt"))
        try await receive(files, fake, name: "a.txt", bytes: Array("new".utf8), sent: 1)
        #expect(await eventually { files.conflict != nil })
        files.revoke(.background)
        files.grant(Self.authorization(2))
        files.resolveConflict(.replace)                                            // the prompt is gone: no effect
        #expect(files.conflict == nil && state(files, 0) == .done(.interrupted))
        #expect(try String(contentsOf: download.appending(path: "a.txt"), encoding: .utf8) == "original")
        #expect(try FileManager.default.contentsOfDirectory(atPath: download.path(percentEncoded: false)) == ["a.txt"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.processFolder.path(percentEncoded: false)).isEmpty)
    }

    /// A transfer still in flight when its session ends can outlast the
    /// owner of its list, which goes with the session view. Whatever the
    /// transfer then comes to, its staging is removed in this run, nothing is
    /// published, and another operation's staging is left alone.
    @Test(arguments: [TransferDirection.toMac, .fromMac])
    func aTransferThatOutlastsItsOwnerLeavesNoStagingBehind(_ direction: TransferDirection) async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let neighbour = try storage.makeOperationFolder()
        let fake = FakeFilePort()
        var files: FileTransfers? = FileTransfers(port: fake.port, storage: storage)
        weak let owner = files
        let engine = try #require(files).engine
        files?.grant(Self.authorization(1))
        fake.hold(after: 0)                                                    // its first message is held in flight
        switch direction {
        case .toMac:
            files?.upload([try FileCopyFixture.pickedFile("a.bin", FileCopyFixture.bytes(1_000))])
        case .fromMac:
            files?.macDragged(.items(drag: 1, [.init(path: "/a/one", isFolder: false)]), under: Self.grant1)
            let selection = try #require(files?.macSelection)
            #expect(files?.downloadMacSelection(selection) == true)
        }
        #expect(await eventually { fake.gate.waiting == 1 })
        let staging = storage.processFolder.path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: staging).count == 2)
        files?.end()                                                           // the session ended: the transfer is interrupted
        files = nil                                                            // and its view is gone before the send returns
        #expect(owner == nil)
        fake.hold(after: .max)                                                 // whatever it still sends passes
        fake.gate.open()
        #expect(await eventually { await engine.isIdle })
        #expect(await eventually {
            (try? FileManager.default.contentsOfDirectory(atPath: staging)) == [neighbour.lastPathComponent]
        })
        #expect((try? FileManager.default.contentsOfDirectory(atPath: storage.downloads.path(percentEncoded: false)))?.isEmpty ?? true)
    }

    @Test func waitingTransfersAreBoundedAndCancellationIsIdempotent() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        fake.gate.close()
        let picked = try (0..<3).map { try FileCopyFixture.pickedFile("f\($0).bin", [UInt8($0)]) }
        files.upload(picked)
        #expect(await eventually { fake.gate.waiting == 1 })                      // the first start, held
        #expect(picked.allSatisfy { !FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) })   // moved into staging
        let waiting = files.transfers[2].id
        files.cancel(waiting); files.cancel(waiting)
        #expect(state(files, 2) == .done(.cancelled))
        let many = try (0..<(FileTransfers.queueLimit + 1)).map { try FileCopyFixture.pickedFile("m\($0)", [1]) }
        files.upload(many)
        #expect(files.transfers.count == 3 && files.notice != nil)                  // refused as a whole, nothing staged
        #expect(many.allSatisfy { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) })
        files.cancel(files.transfers[0].id)
        fake.gate.open()
        #expect(await eventually { state(files, 0) == .done(.cancelled) || state(files, 0) == .done(.unconfirmed(cancelled: true)) })
        files.end()
        #expect(await eventually { files.transfers.allSatisfy(\.isFinished) })
    }

    @Test func aPendingChoicePausesTheQueueCountsTowardItsBoundAndNeverMarksOtherFiles() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        files.grant(Self.authorization(1))
        let download = try storage.downloadFolder()
        try Data("original".utf8).write(to: download.appending(path: "a.txt"))
        files.macDragged(.items(drag: 1, ["a.txt", "b.txt", "c.txt"].map { .init(path: "/m/\($0)", isFolder: false) }),
                         under: Self.grant1)
        #expect(files.downloadMacSelection(try #require(files.macSelection)))
        #expect(await eventually { fake.messages.count == 1 })
        let t = try #require(fake.lastTransfer)
        for message in [FileCopyFixture.newItem(transfer: t, name: "a.txt", dataBytes: 3), FileCopyFixture.data(transfer: t, [1, 2, 3]),
                        FileCopyFixture.end(transfer: t, status: 0)] {
            await files.engine.receive(try FileCopyWire.Message(message))
        }
        #expect(await eventually { files.conflict?.name == "a.txt" })
        // Paused: the next file does not start, and only the colliding file awaits a choice.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fake.messages.count == 1)
        #expect(state(files, 0) == .deciding && state(files, 1) == .waiting && state(files, 2) == .waiting)
        // Two waiting and one undecided: 29 more fit the bound of 32, 30 do not.
        let tooMany = try (0..<30).map { try FileCopyFixture.pickedFile("u\($0)", [1]) }
        files.upload(tooMany)
        #expect(files.transfers.count == 3 && files.notice != nil)
        let fitting = try (0..<29).map { try FileCopyFixture.pickedFile("v\($0)", [1]) }
        files.upload(fitting)
        #expect(files.transfers.count == 32 && files.transfers.dropFirst().allSatisfy { $0.state == .waiting })
        // A waiting transfer can still be cancelled while the choice is pending.
        files.cancel(files.transfers[31].id)
        #expect(state(files, 31) == .done(.cancelled))
        // The choice resumes the queue with the next file.
        files.resolveConflict(.keepBoth)
        #expect(state(files, 0) == .done(.completed(savedName: "a 2.txt")))
        #expect(await eventually { fake.messages.count == 2 && state(files, 1) == .active })
        // Revocation interrupts the active and every waiting transfer; nothing more starts.
        files.revoke(.deviceLock)
        #expect(await eventually { files.transfers.allSatisfy(\.isFinished) })
        #expect(files.transfers[2...30].allSatisfy { $0.state == .done(.interrupted) })
        #expect(try FileManager.default.contentsOfDirectory(atPath: storage.processFolder.path(percentEncoded: false)).isEmpty)
    }

    @Test func dragReportsAreBoundToTheirGrantOrderAndIdentity() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        let gate = AccessoryGate()
        let reader = FileTransfers.reader(engine: files.engine, owner: files, gate: gate)
        func item(_ name: String) -> DragWire.Item { .init(path: "/m/\(name)", isFolder: false) }
        gate.grant(Self.grant1); files.grant(Self.authorization(1))

        // Delivered in the order the Mac sent them: the later drag replaces the earlier.
        await reader(.drag(FileCopyFixture.drag(2, urls: ["file:///m/a"])))
        await reader(.drag(FileCopyFixture.drag(3, urls: ["file:///m/b"])))
        #expect(files.macSelection == .init(drag: 3, items: [item("b")]))
        // The drag's end keeps its selection for an explicit copy; a drag without files withdraws it.
        files.macDragged(.ended(drag: 3), under: Self.grant1)
        #expect(files.macSelection == .init(drag: 3, items: [item("b")], ended: true))
        files.macDragged(.items(drag: 4, []), under: Self.grant1)
        #expect(files.macSelection == nil)
        // An unreadable (oversize) report withdraws the earlier selection.
        await reader(.drag(FileCopyFixture.drag(5, urls: ["file:///m/c"])))
        #expect(files.macSelection != nil)
        await reader(.dragOversize(compressed: 5 << 20))
        #expect(files.macSelection == nil)
        // A dismissed drag stays hidden when the Mac repeats it; another drag is shown.
        files.macDragged(.items(drag: 6, [item("d")]), under: Self.grant1)
        files.dismissMacSelection()
        files.macDragged(.items(drag: 6, [item("d")]), under: Self.grant1)
        #expect(files.macSelection == nil)
        files.macDragged(.items(drag: 7, [item("e")]), under: Self.grant1)
        let shown = try #require(files.macSelection)
        // The copy acts on the selection shown, or on nothing once it was replaced.
        files.macDragged(.items(drag: 8, [item("f")]), under: Self.grant1)
        #expect(!files.downloadMacSelection(shown) && files.notice != nil && files.transfers.isEmpty)
        // A report from before a revocation never reaches the next grant.
        files.revoke(.deviceLock); gate.revoke()
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.drag(9, urls: ["file:///m/g"])))       // arrives while revoked
        let grant2 = Self.authorization(2)
        gate.grant(grant2.accessoryToken); files.grant(grant2)
        files.macDragged(.items(drag: 10, [item("h")]), under: Self.grant1)       // decoded under the old grant
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.drag(11, urls: ["file:///m/i"])))
        #expect(files.macSelection == .init(drag: 11, items: [item("i")]))
        #expect(fake.messages.isEmpty)                                            // reports alone request nothing
    }

    /// The Mac may give every drag of its own the same number, so the number alone
    /// never tells one drag from the next. Copies, an upload and a cleared list in
    /// between leave each later drag offered in the same session.
    @Test func everyLaterDragIsOfferedInTheSameSessionEvenUnderTheSameNumber() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        let gate = AccessoryGate()
        let reader = FileTransfers.reader(engine: files.engine, owner: files, gate: gate)
        gate.grant(Self.grant1); files.grant(Self.authorization(1))
        let download = try storage.downloadFolder()

        /// One Finder drag of `name` under number 1, released on the Mac, then copied and received.
        func dragAndCopy(_ name: String, _ bytes: [UInt8]) async throws {
            await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///Users/x/\(name)"])))
            await reader(.drag(FileCopyFixture.dragEnd(1)))
            let shown = try #require(files.macSelection)
            #expect(shown == .init(drag: 1, items: [.init(path: "/Users/x/\(name)", isFolder: false)], ended: true))
            let before = fake.messages.count
            #expect(files.downloadMacSelection(shown))
            #expect(files.macSelection == nil)
            #expect(await eventually { fake.messages.count == before + 1 })
            let t = try #require(fake.lastTransfer)
            for message in [FileCopyFixture.newItem(transfer: t, name: name, dataBytes: UInt64(bytes.count)),
                            FileCopyFixture.data(transfer: t, bytes), FileCopyFixture.end(transfer: t, status: 0)] {
                await files.engine.receive(try FileCopyWire.Message(message))
            }
        }

        try await dragAndCopy("one.pdf", Array("one".utf8))
        #expect(await eventually { files.transfers.last?.state == .done(.completed(savedName: "one.pdf")) })
        try await dragAndCopy("two.pdf", Array("two".utf8))
        #expect(await eventually { files.transfers.last?.state == .done(.completed(savedName: "two.pdf")) })
        // An upload in between, then a cleared list: the next drag is still offered.
        files.upload([try FileCopyFixture.pickedFile("notes.txt", Array("up".utf8))])
        #expect(await eventually { fake.messages.last?.command == 104 })
        await files.engine.receive(try FileCopyWire.Message(
            FileCopyFixture.receiverDone(transfer: try #require(fake.lastTransfer), status: 0, name: "notes.txt")))
        #expect(await eventually { files.transfers.last?.state == .done(.completed(savedName: "notes.txt")) })
        files.clearFinished()
        #expect(files.transfers.isEmpty)
        try await dragAndCopy("three.pdf", Array("three".utf8))
        #expect(await eventually { files.transfers.last?.state == .done(.completed(savedName: "three.pdf")) })
        // The same file dragged again is a new drag: offered, and the name taken is never overwritten silently.
        try await dragAndCopy("three.pdf", Array("again".utf8))
        #expect(await eventually { files.conflict?.name == "three.pdf" })
        files.resolveConflict(.keepBoth)
        #expect(files.transfers.last?.state == .done(.completed(savedName: "three 2.pdf")))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: download.path(percentEncoded: false)))
                == ["one.pdf", "two.pdf", "three.pdf", "three 2.pdf"])
        #expect(try String(contentsOf: download.appending(path: "three.pdf"), encoding: .utf8) == "three")
        #expect(fake.stops.isEmpty)
    }

    /// Reports repeating a drag the user copied or dismissed stay hidden while that
    /// drag lasts. Its end, or a revocation (no report of the earlier grant reaches
    /// the next), lets the next drag be offered.
    @Test func aCopiedOrDismissedDragStaysHiddenOnlyUntilItEndsOrTheGrantIsRevoked() async throws {
        let (storage, root) = try FileCopyFixture.storage()
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeFilePort(), files = FileTransfers(port: fake.port, storage: storage)
        let gate = AccessoryGate()
        let reader = FileTransfers.reader(engine: files.engine, owner: files, gate: gate)
        gate.grant(Self.grant1); files.grant(Self.authorization(1))
        let a = [DragWire.Item(path: "/m/a", isFolder: false)], b = [DragWire.Item(path: "/m/b", isFolder: false)]

        // Copied while the drag lasts: its repeated reports stay hidden until it ends.
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/a"])))
        #expect(files.downloadMacSelection(try #require(files.macSelection)))
        #expect(await eventually { fake.messages.count == 1 })
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/a"])))
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.dragEnd(1)))
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/a"])))       // the same file, dragged again
        #expect(files.macSelection == .init(drag: 1, items: a))
        // Dismissed while the drag lasts: the same rule.
        files.dismissMacSelection()
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/a"])))
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.dragEnd(1)))
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/b"])))
        #expect(files.macSelection == .init(drag: 1, items: b))
        // Dismissed after the drag ended: nothing of it can repeat, so the next drag is offered.
        await reader(.drag(FileCopyFixture.dragEnd(1)))
        files.dismissMacSelection()
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/a"])))
        #expect(files.macSelection == .init(drag: 1, items: a))
        // Dismissed, then revoked before the drag's end could arrive: that end is never
        // delivered, and the next grant offers the next drag.
        files.dismissMacSelection()
        files.revoke(.background); gate.revoke()
        await reader(.drag(FileCopyFixture.dragEnd(1)))                             // arrives while revoked
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/b"])))         // arrives while revoked
        #expect(files.macSelection == nil)
        let grant2 = Self.authorization(2)
        gate.grant(grant2.accessoryToken); files.grant(grant2)
        files.macDragged(.items(drag: 1, a), under: Self.grant1)                    // decoded under the old grant
        #expect(files.macSelection == nil)
        await reader(.drag(FileCopyFixture.drag(1, urls: ["file:///m/b"])))
        #expect(files.macSelection == .init(drag: 1, items: b))
        #expect(fake.messages.count == 1)                                           // only the one copy requested anything
    }
}

// MARK: diagnostics out of Documents

@Suite("Diagnostics storage")
struct DiagnosticsStorageTests {
    private static func folders() throws -> (root: URL, documents: URL, destination: URL) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "diagnostics-tests-\(UUID().uuidString)")
        let documents = root.appending(path: "Documents"), destination = root.appending(path: "Diagnostics")
        try fm.createDirectory(at: documents.appending(path: "Download"), withIntermediateDirectories: true)
        return (root, documents, destination)
    }

    private static func names(_ folder: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false)))
    }

    @Test func onlyRecognizedEarlierOutputLeavesDocumentsAndNothingIsDeleted() throws {
        let fm = FileManager.default
        let (root, documents, destination) = try Self.folders()
        defer { try? fm.removeItem(at: root) }
        let evidence = ["evidence-live-mac.local-2026-11-25T101112Z.json", "evidence-live-mac.local-2026-11-25T101112Z.trace.csv",
                        "evidence-live-mac.local-2026-11-25T101112Z.ack.csv", "sample.vclip", "Run.VCLIP"]
        let kept = ["mine.txt", "evidence-notes.json", "evidence-x-2026-11-25.json", "Download/kept.pdf", ".hidden"]
        try fm.createDirectory(at: documents.appending(path: "Old Notes"), withIntermediateDirectories: true)
        for name in evidence + kept + ["Old Notes/raw.bin"] { try Data(name.utf8).write(to: documents.appending(path: name)) }
        try fm.createSymbolicLink(at: documents.appending(path: "link.vclip"), withDestinationURL: documents.appending(path: "mine.txt"))
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("already here".utf8).write(to: destination.appending(path: "sample.vclip"))

        let result = DiagnosticsStorage.moveEarlierOutput(from: documents, to: destination)
        #expect(result == .init(moved: evidence.sorted()))
        // Unrecognized items (a user's file, a folder, a link, Download) stay where they are.
        #expect(try Self.names(documents) == ["Download", "Old Notes", "mine.txt", "evidence-notes.json",
                                              "evidence-x-2026-11-25.json", ".hidden", "link.vclip"])
        #expect(try String(contentsOf: destination.appending(path: "sample.vclip"), encoding: .utf8) == "already here")
        #expect(try String(contentsOf: destination.appending(path: "sample 2.vclip"), encoding: .utf8) == "sample.vclip")
        #expect(try String(contentsOf: documents.appending(path: "Download/kept.pdf"), encoding: .utf8) == "Download/kept.pdf")
        #expect(try destination.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        // No completion state: output an older build writes later (after a downgrade) moves at the next launch.
        try Data("later".utf8).write(to: documents.appending(path: "evidence-viewport-2026-12-01T080000Z.json"))
        #expect(DiagnosticsStorage.moveEarlierOutput(from: documents, to: destination).moved == ["evidence-viewport-2026-12-01T080000Z.json"])
        #expect(DiagnosticsStorage.moveEarlierOutput(from: documents, to: destination) == .init())
        #expect(fm.fileExists(atPath: documents.appending(path: "mine.txt").path(percentEncoded: false)))
    }

    @Test func failuresLeaveEverythingInPlaceForTheNextLaunch() throws {
        let fm = FileManager.default
        let (root, documents, destination) = try Self.folders()
        defer { try? fm.removeItem(at: root) }
        let name = "evidence-live-1-2026-11-25T101112Z.json"
        try Data("e".utf8).write(to: documents.appending(path: name))
        // The destination cannot take the item: it stays, and is moved once it can.
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: destination.path(percentEncoded: false))
        #expect(DiagnosticsStorage.moveEarlierOutput(from: documents, to: destination) == .init(failed: [name]))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path(percentEncoded: false))
        #expect(DiagnosticsStorage.moveEarlierOutput(from: documents, to: destination) == .init(moved: [name]))
        // Documents unreadable: nothing is assumed, nothing recorded as done; absent Documents is simply nothing to do.
        let notAFolder = root.appending(path: "file")
        try Data().write(to: notAFolder)
        #expect(DiagnosticsStorage.moveEarlierOutput(from: notAFolder, to: destination).unreadable)
        #expect(DiagnosticsStorage.moveEarlierOutput(from: root.appending(path: "absent"), to: destination) == .init())
    }

    @Test func theAppDeclaresFilesAccessAndLeavesNoneOfItsOwnOutputInDocuments() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        #expect(info["UIFileSharingEnabled"] as? Bool == true)
        #expect(info["LSSupportsOpeningDocumentsInPlace"] as? Bool == true)
        #expect(FileTransferStorage.shared.downloads == URL.documentsDirectory.appending(path: "Download", directoryHint: .isDirectory))
        #expect(!FileTransferStorage.shared.stagingRoot.path().hasPrefix(URL.documentsDirectory.path()))
        #expect(!DiagnosticsStorage.directory.path().hasPrefix(URL.documentsDirectory.path()))
        // The launch move ran in this host app: none of the app's own output remains exposed.
        let exposed = (try? FileManager.default.contentsOfDirectory(atPath: URL.documentsDirectory.path(percentEncoded: false))) ?? []
        #expect(exposed.filter(DiagnosticsStorage.isEarlierOutput).isEmpty, "\(exposed)")
    }
}
