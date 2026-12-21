import XCTest
@testable import PlaybackStreaming
import PlaybackStreamingTestSupport

/// The session's one file through the adapter (ADR-0014): what the server is asked for, what the
/// cache ends up with, and what stays on disk.
extension GrowingFileByteSourceTests {

    private func ranges(_ server: LoopbackMediaServer) -> [String] {
        server.requestHeads.compactMap { head in
            head.split(separator: "\r\n").first { $0.lowercased().hasPrefix("range:") }.map { String($0.dropFirst("range: ".count)) }
        }
    }

    func testAResumedPlayThatSeeksToZeroIsPromotedWithNoByteFetchedTwice() throws {
        let body = makeBody(256 * 1024)
        let server = try startServer(body: body)
        let source = makeSource(server.url, clock: ManualGrowingFileClock())
        try source.seek(to: 128 * 1024)
        XCTAssertEqual(try read(source, 1000), body[(128 * 1024)..<(128 * 1024 + 1000)])
        XCTAssertTrue(waitUntil { source.snapshot.isComplete }, "the resumed body never reached the end")

        try source.seek(to: 0)
        XCTAssertEqual(try readToEnd(source), body)
        // The reader's end comes from bytes already on disk, before the hole's request has reached
        // the far seam, and promotion waits for that comparison.
        let store = GrowingFileStore(directory: directory)
        XCTAssertTrue(waitUntil { store.completedFile(for: server.url) != nil }, "the file was never promoted")
        // The hole's request runs 64 KiB into the range after it, to compare the seam.
        XCTAssertEqual(ranges(server), ["bytes=131072-", "bytes=0-196607"])
        XCTAssertEqual(server.servedBytes, 327_680, "a byte past the overlap was fetched twice")
        let cached = try XCTUnwrap(store.completedFile(for: server.url))
        XCTAssertEqual(source.snapshot.fileURL, cached)
        XCTAssertEqual(try Data(contentsOf: cached), body)
        source.cancel()
        XCTAssertEqual(partials(), [])
        XCTAssertNotNil(GrowingFileStore(directory: directory).completedFile(for: server.url))
    }

    /// The first request is held after 20000 bytes; a read at 200 KiB opens a second transaction
    /// into the hole, answered under `etags[1]`. Returns the snapshot once that read is served.
    private func headAcrossAHole(etags: [String], body: Data) throws -> (GrowingFileSnapshot, GrowingFileByteSource) {
        let server = try startServer(body: body)
        server.etags = etags
        server.heldBodyAfterBytesForRangeStartingAt = [0: 20000]
        let source = makeSource(server.url, clock: ManualGrowingFileClock())
        XCTAssertEqual(try read(source, 1000), body[0..<1000])
        try source.seek(to: 200 * 1024)
        XCTAssertEqual(try read(source, 1000), body[(200 * 1024)..<(200 * 1024 + 1000)])
        return (source.snapshot, source)
    }

    func testTheBytesBelowHeadEndAreTheBodysAcrossARealHole() throws {
        let body = makeBody(256 * 1024)
        let (snapshot, source) = try headAcrossAHole(etags: ["W/\"a\""], body: body)
        defer { source.cancel() }
        XCTAssertEqual(snapshot.transactionGeneration, 2)
        XCTAssertEqual(snapshot.base, 200 * 1024)
        XCTAssertGreaterThan(snapshot.headEnd, 0)
        XCTAssertLessThan(snapshot.headEnd, snapshot.base)
        let file = try FileHandle(forReadingFrom: XCTUnwrap(snapshot.fileURL))
        defer { try? file.close() }
        XCTAssertEqual(try file.read(upToCount: Int(snapshot.headEnd)), body[0..<Int(snapshot.headEnd)])
    }

    func testAWeakTagThatChangesAcrossARealHoleReportsNoHead() throws {
        let (snapshot, source) = try headAcrossAHole(etags: ["W/\"a\"", "W/\"b\""], body: makeBody(256 * 1024))
        defer { source.cancel() }
        XCTAssertEqual(snapshot.transactionGeneration, 2)
        XCTAssertEqual(snapshot.headEnd, 0)
    }

    func testAChangedETagOnALaterTransactionDiscardsTheFile() throws {
        let first = makeBody(256 * 1024), second = makeBody(256 * 1024, seed: 7)
        let server = try startServer(body: first)
        server.bodies = [first, second]
        server.etags = ["\"v1\"", "\"v2\""]
        let source = makeSource(server.url, clock: ManualGrowingFileClock())
        try source.seek(to: 128 * 1024)
        XCTAssertEqual(try read(source, 1000), first[(128 * 1024)..<(128 * 1024 + 1000)])
        XCTAssertTrue(waitUntil { source.snapshot.isComplete })
        let firstFile = try XCTUnwrap(source.snapshot.fileURL)

        try source.seek(to: 0)
        XCTAssertEqual(try readToEnd(source), second, "a byte of the old resource was read")
        XCTAssertEqual(ranges(server), ["bytes=131072-", "bytes=0-196607", "bytes=0-"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstFile.path), "the old resource's file was kept")
        let cached = try XCTUnwrap(GrowingFileStore(directory: directory).completedFile(for: server.url))
        XCTAssertEqual(try Data(contentsOf: cached), second)
    }

    func testAStreamOfUnknownLengthKeepsOnlyTheWindowBehindTheReaderOnDisk() throws {
        let window: Int64 = 64 * 1024
        let body = makeBody(1024 * 1024)
        let server = try startServer(body: body)
        server.respondsWholeBodyIgnoringRange = true
        server.omitsContentLength = true
        // The body never ends, so its length stays unknown.
        server.stallsAfterBodyBytes = 768 * 1024
        let source = makeSource(server.url, clock: ManualGrowingFileClock(), unknownLengthWindow: window)
        XCTAssertEqual(try read(source, 768 * 1024), body.prefix(768 * 1024))
        XCTAssertEqual(source.snapshot.frontier, 768 * 1024)
        XCTAssertNil(source.snapshot.totalLength)
        let file = try XCTUnwrap(source.snapshot.fileURL)
        var info = stat()
        XCTAssertEqual(stat(file.path, &info), 0)
        let allocated = Int64(info.st_blocks) * 512
        // The last read began one 16 KiB buffer back; a punch keeps the block it shares with kept bytes.
        XCTAssertLessThanOrEqual(allocated, window + 16 * 1024 + Int64(info.st_blksize), "\(allocated) bytes on disk")

        // A seek back behind the window fetches again.
        try source.seek(to: 0)
        let pending = readAsync(source, 1000)
        XCTAssertTrue(waitUntil { server.requestHeads.count == 2 }, "the dropped bytes were not asked for again")
        XCTAssertTrue(pending.finished(within: 20))
        XCTAssertEqual(try pending.result.get(), body.prefix(1000))
        XCTAssertNil(GrowingFileStore(directory: directory).completedFile(for: server.url))
    }
}
