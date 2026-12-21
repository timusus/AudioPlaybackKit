import Foundation
import PlaybackDecode
import Testing
@testable import PlaybackStreaming

/// The snapshot's `entityTag`/`lastModified` belong to its `transactionGeneration`: an app compares
/// them when the generation changes, so a new generation never shows the previous one's.
extension GrowingFileDownloadTests {

    private static let firstDate = "Wed, 21 Oct 2015 07:28:00 GMT"
    private static let secondDate = "Thu, 22 Oct 2015 07:28:00 GMT"

    /// Generation 1 answered as `"v1"` of a 100000-byte resource, 100 bytes read, dropped, and the
    /// decoder sought to `position`: the retry restarts there as generation 2, its request out.
    private static func restarted(at position: Int64) throws -> Harness {
        let h = Harness()
        h.read()
        h.respond(206, range: "bytes 0-99999/100000", etag: "\"v1\"", lastModified: firstDate)
        h.body(100)
        h.read(100)
        h.end(error: -1005)
        try h.machine.seek(to: position)
        h.clock.advance(by: 0.1)
        #expect(h.requests.last == h.request(2, from: position))
        return h
    }

    private static func expectIdentity(
        _ h: Harness, generation: Int, etag: String?, lastModified: String?,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let snapshot = h.machine.snapshot(fileURL: nil, now: h.now)
        #expect(snapshot.transactionGeneration == generation, sourceLocation: sourceLocation)
        #expect(snapshot.entityTag == etag, sourceLocation: sourceLocation)
        #expect(snapshot.lastModified == lastModified, sourceLocation: sourceLocation)
    }

    @Test("a restart's generation has no identity from its open until its response is accepted")
    func aRestartHasNoIdentityUntilItsResponse() throws {
        let h = try Self.restarted(at: 50000)
        Self.expectIdentity(h, generation: 2, etag: nil, lastModified: nil)

        #expect(h.respond(206, range: "bytes 50000-99999/100000", etag: "W/\"v2\"", lastModified: Self.secondDate))
        Self.expectIdentity(h, generation: 2, etag: "W/\"v2\"", lastModified: Self.secondDate)
    }

    @Test("a restart whose response is refused leaves its generation without identity")
    func aRefusedRestartHasNoIdentity() throws {
        let error = try Self.restarted(at: 50000)
        #expect(!error.respond(503, etag: "\"v2\"", lastModified: Self.secondDate))
        Self.expectIdentity(error, generation: 2, etag: nil, lastModified: nil)

        let page = try Self.restarted(at: 50000)
        #expect(!page.respond(206, range: "bytes 50000-99999/100000", etag: "\"v1\"", mimeType: "text/html"))
        Self.expectIdentity(page, generation: 2, etag: nil, lastModified: nil)

        let outOfRange = try Self.restarted(at: 50000)
        #expect(!outOfRange.respond(416, range: "bytes */40000", etag: "\"v2\""))
        Self.expectIdentity(outOfRange, generation: 2, etag: nil, lastModified: nil)

        // The range ignored bumps the generation inside the response; the page then refuses it.
        let ignored = try Self.restarted(at: 50000)
        #expect(!ignored.respond(200, length: 100000, etag: "\"v1\"", mimeType: "text/html"))
        Self.expectIdentity(ignored, generation: 3, etag: nil, lastModified: nil)
    }

    @Test("a restart answered 416 at the resource's end carries that response's identity")
    func aRestartOpenAtTheEndCarriesItsIdentity() throws {
        let h = try Self.restarted(at: 100000)
        #expect(!h.respond(416, range: "bytes */100000", etag: "W/\"v2\"", lastModified: Self.secondDate))
        #expect(h.machine.current?.isComplete == true, "the open at the end was accepted")
        Self.expectIdentity(h, generation: 2, etag: "W/\"v2\"", lastModified: Self.secondDate)
    }

    @Test("a restart whose total changed opens another generation, without identity until it is answered")
    func aChangedTotalRestartHasNoIdentityUntilAnswered() throws {
        let h = try Self.restarted(at: 50000)
        #expect(!h.respond(206, range: "bytes 50000-199999/200000", etag: "\"v2\"", lastModified: Self.secondDate))
        #expect(h.requests.last == h.request(3, from: 50000))
        Self.expectIdentity(h, generation: 3, etag: nil, lastModified: nil)

        #expect(h.respond(206, range: "bytes 50000-199999/200000", etag: "\"v2\"", lastModified: Self.secondDate))
        Self.expectIdentity(h, generation: 3, etag: "\"v2\"", lastModified: Self.secondDate)
    }

    // MARK: headEnd

    private func headEnd(_ h: Harness) -> Int64 {
        h.machine.snapshot(fileURL: nil, now: h.now).headEnd
    }

    /// Generation 1 wrote `[0, 100)` under `range`, then dropped; the decoder seeks to `position`.
    private static func headThenHole(
        range: String = "bytes 0-99999/100000", etag: String? = "\"v1\"", lastModified: String? = firstDate, at position: Int64 = 50000
    ) throws -> Harness {
        let h = Harness()
        h.read()
        h.respond(206, range: range, etag: etag, lastModified: lastModified)
        h.body(100)
        h.read(100)
        h.end(error: -1005)
        try h.machine.seek(to: position)
        h.clock.advance(by: 0.1)
        return h
    }

    @Test("a hole after a skipped tag reports the first run's end once the restart is answered")
    func aHoleKeepsTheHead() throws {
        let h = try Self.headThenHole()
        #expect(headEnd(h) == 0, "the restart's response is not accepted yet")
        #expect(h.respond(206, range: "bytes 50000-99999/100000", etag: "\"v1\"", lastModified: Self.firstDate))
        #expect(headEnd(h) == 100)
    }

    @Test("a head of one generation is reported while it is the current one")
    func theWritingGenerationReportsItsHead() {
        let h = Harness()
        h.read()
        h.respond(206, range: "bytes 0-99999/100000", etag: "\"v1\"")
        #expect(headEnd(h) == 0, "nothing on disk yet")
        h.body(100)
        #expect(headEnd(h) == 100)
    }

    @Test("a head whose bytes the unknown-length window dropped is not reported")
    func aDroppedHeadIsNotReported() {
        let h = Harness(unknownLengthWindow: 1000)
        h.read()
        h.respond(206, range: "bytes 0-99999/*", etag: "\"v1\"")
        h.body(5000)
        h.read(100)
        #expect(headEnd(h) == 5000)
        h.read(4000)
        h.read(900)
        #expect(headEnd(h) == 0)
    }

    @Test("a deleted file reports no head")
    func aDeletedFileHasNoHead() {
        let h = Harness()
        h.read()
        h.respond(206, range: "bytes 0-9999/10000", etag: "\"v1\"")
        h.body(4000)
        h.read(4000)
        h.run(h.machine.certificateRejected(attempt: h.requests.last!.attempt, now: h.now))
        #expect(headEnd(h) == 0)
    }

    @Test("a restart answered with a different strong tag, weak tag or Last-Modified reports no head")
    func aChangedIdentityHasNoHead() throws {
        let answers: [(String?, String?)] = [
            ("\"v2\"", Self.firstDate), ("W/\"v2\"", Self.firstDate), ("\"v1\"", Self.secondDate), (nil, Self.firstDate), ("\"v1\"", nil),
        ]
        for (etag, lastModified) in answers {
            let h = try Self.headThenHole()
            h.respond(206, range: "bytes 50000-99999/100000", etag: etag, lastModified: lastModified)
            #expect(headEnd(h) == 0, "\(etag ?? "-") \(lastModified ?? "-")")
        }
    }

    @Test("a weak tag verbatim the same keeps the head")
    func aSameWeakTagKeepsTheHead() throws {
        let h = try Self.headThenHole(etag: "W/\"v1\"", lastModified: nil)
        h.respond(206, range: "bytes 50000-99999/100000", etag: "W/\"v1\"")
        #expect(headEnd(h) == 100)
    }

    @Test("without validators the same total keeps the head")
    func theSameTotalKeepsAnUnvalidatedHead() throws {
        let h = try Self.headThenHole(etag: nil, lastModified: nil)
        h.respond(206, range: "bytes 50000-99999/100000")
        #expect(headEnd(h) == 100)
    }

    @Test("without validators or a total nothing proves the head")
    func noTotalLeavesAnUnvalidatedHeadUnproven() throws {
        let h = try Self.headThenHole(range: "bytes 0-99999/*", etag: nil, lastModified: nil)
        h.respond(206, range: "bytes 50000-99999/*")
        #expect(headEnd(h) == 0)
    }

    @Test("an identity that changed and changed back stays without a head")
    func aChangeIsNotUndone() throws {
        let h = try Self.headThenHole()
        h.respond(206, range: "bytes 50000-99999/100000", etag: "W/\"v2\"", lastModified: Self.firstDate)
        #expect(headEnd(h) == 0)
        h.body(100)
        h.read(100)
        h.end(error: -1005)
        try h.machine.seek(to: 80000)
        h.clock.advance(by: 0.1)
        h.respond(206, range: "bytes 80000-99999/100000", etag: "\"v1\"", lastModified: Self.firstDate)
        #expect(headEnd(h) == 0)
    }

    @Test("runs written under other identities than the file's first never merge into a head")
    func laterRunsOfOtherBodiesDoNotMakeAHead() throws {
        let h = try Self.headThenHole(etag: "W/\"a\"", lastModified: nil)
        h.respond(206, range: "bytes 50000-199999/200000", etag: "W/\"b\"")
        #expect(h.respond(206, range: "bytes 50000-199999/200000", etag: "W/\"b\""), "the file was discarded for the total")
        h.body(1000)
        h.read(1000)
        h.end(error: -1005)
        try h.machine.seek(to: 0)
        h.clock.advance(by: 0.1)
        h.read()
        #expect(h.respond(206, range: "bytes 0-50999/200000", etag: "W/\"c\""))
        h.body(50000)
        h.body(1000)
        #expect(headEnd(h) == 0)
    }

    @Test("a restart that states no total proves nothing for a head without validators")
    func aRestartWithoutATotalProvesNothing() throws {
        let h = try Self.headThenHole(etag: nil, lastModified: nil)
        #expect(h.respond(206, range: "bytes 50000-99999/*"))
        #expect(headEnd(h) == 0)

        let whole = try Self.headThenHole(etag: nil, lastModified: nil)
        whole.respond(200)
        #expect(headEnd(whole) == 0)
    }

    @Test("a resume answered 206 under another tag or date, or none, ends the head")
    func aResumeUnderAnotherIdentityEndsTheHead() throws {
        let answers: [(String?, String?)] = [
            ("W/\"b\"", nil), ("W/\"a\"", Self.secondDate), (nil, nil),
        ]
        for (etag, lastModified) in answers {
            let h = Harness()
            h.read()
            h.respond(206, range: "bytes 0-99999/100000", etag: "W/\"a\"")
            h.body(100)
            h.read(100)
            h.end(error: -1005)
            h.clock.advance(by: 0.1)
            #expect(h.respond(206, range: "bytes 0-99999/100000", etag: etag, lastModified: lastModified), "the resume is accepted")
            Self.expectIdentity(h, generation: 1, etag: "W/\"a\"", lastModified: nil)
            h.body(5000)
            h.end(error: -1005)
            try h.machine.seek(to: 50000)
            h.clock.advance(by: 0.3)
            h.read()
            h.respond(206, range: "bytes 50000-99999/100000", etag: "W/\"a\"")
            #expect(headEnd(h) == 0, "\(etag ?? "-") \(lastModified ?? "-")")
        }
    }

    @Test("a host with a strong tag, a date or only a total keeps its head across a hole")
    func anOrdinaryHostKeepsItsHead() throws {
        let hosts: [(String?, String?)] = [("\"v1\"", nil), (nil, Self.firstDate), (nil, nil)]
        for (etag, lastModified) in hosts {
            let h = try Self.headThenHole(etag: etag, lastModified: lastModified)
            h.respond(206, range: "bytes 50000-99999/100000", etag: etag, lastModified: lastModified)
            #expect(headEnd(h) == 100, "\(etag ?? "-") \(lastModified ?? "-")")
        }
    }

    /// A whole body from byte 0 is a new response's bytes, compared at the overlap; its base and
    /// frontier stand, so the generation does too.
    @Test("a resume answered with a whole body takes its identity; one answered 206 keeps the first")
    func aResumeTakesTheIdentityOnlyOfAWholeBody() {
        for (status, range) in [(200, nil), (206, "bytes 0-99999/100000")] {
            let h = Harness()
            h.read()
            h.respond(206, range: "bytes 0-99999/100000", etag: "\"v1\"", lastModified: Self.firstDate)
            h.body(100)
            h.read(100)
            h.end(error: -1005)
            h.clock.advance(by: 0.1)
            #expect(h.requests.last == h.request(2, from: 0, ifRange: "\"v1\""))

            #expect(h.respond(status, range: range, length: 100000, etag: "W/\"v2\"", lastModified: Self.secondDate))
            #expect(h.opens == 1, "no restart")
            if status == 200 {
                Self.expectIdentity(h, generation: 1, etag: "W/\"v2\"", lastModified: Self.secondDate)
            } else {
                Self.expectIdentity(h, generation: 1, etag: "\"v1\"", lastModified: Self.firstDate)
            }
        }
    }
}
