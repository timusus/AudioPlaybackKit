import Foundation

// MARK: - The session's file

extension GrowingFileDownload {

    /// **The one file every transaction of a session writes into, at each byte's resource offset**
    /// (ADR-0014), and which of its bytes are there. A restart retires a transaction and keeps its
    /// bytes; only a changed resource, a failure no retry fixes, or the end of the session deletes it.
    struct SessionFile: Equatable {
        /// How far behind the reader a range of a resource with no known total is kept.
        let unknownLengthWindow: Int64
        /// The bytes on disk and readable: recorded only by the current transaction's chunks.
        private(set) var ranges = ByteRangeSet()
        /// The adapter has the file open; false before the first transaction and once deleted.
        var exists = false
        /// The file is the cache's now, renamed: complete, and never deleted with the session.
        var isCached = false
        /// The first strong ETag a response gave; a later transaction's that differs is a changed resource.
        var entityTag: String?

        /// What an accepted response says about the body behind it.
        struct ResponseIdentity: Equatable {
            var entityTag: String?
            var lastModified: String?
            var totalLength: Int64?
        }

        /// The generation whose response was accepted last, and that response's identity.
        private var acceptedGeneration: Int?
        private var latest: ResponseIdentity?
        /// The identity in force when byte 0 was written, and whether a later generation's differed.
        private var head: ResponseIdentity?
        private var headChanged = false

        init(unknownLengthWindow: Int64) {
            self.unknownLengthWindow = unknownLengthWindow
        }

        mutating func record(_ range: Range<Int64>) {
            if range.lowerBound == 0, ranges.run(containing: 0) == nil {
                head = latest
                headChanged = false
            }
            ranges.insert(range)
        }

        /// A response was accepted for `generation`: a body that may not be the one the head came from.
        mutating func accepted(generation: Int, _ identity: ResponseIdentity) {
            acceptedGeneration = generation
            latest = identity
            if let head, head.entityTag != identity.entityTag || head.lastModified != identity.lastModified {
                headChanged = true
            }
        }

        /// One past the run from byte 0 when it belongs to the body `generation` carries, else 0.
        func headEnd(generation: Int, totalLength: Int64?) -> Int64 {
            guard exists, let run = ranges.run(containing: 0), let head, !headChanged, acceptedGeneration == generation else { return 0 }
            let proven = head.entityTag != nil || head.lastModified != nil
                || (head.totalLength != nil && head.totalLength == totalLength)
            return proven ? run.upperBound : 0
        }

        /// `[0, total)` is on disk and the file is not yet the cache's.
        func isWhole(totalLength: Int64?) -> Bool {
            guard exists, !isCached, let totalLength else { return false }
            return ranges.covers(0..<totalLength)
        }

        /// With no known total, drops what lies more than ``unknownLengthWindow`` behind `offset`:
        /// the ranges whose blocks may be freed.
        mutating func dropBehind(_ offset: Int64, totalLength: Int64?) -> [Range<Int64>] {
            guard totalLength == nil, !isCached else { return [] }
            return ranges.remove(below: offset - unknownLengthWindow)
        }

        /// The file is gone: nothing of it is readable, and the next transaction opens a new one.
        mutating func deleted() {
            self = SessionFile(unknownLengthWindow: unknownLengthWindow)
        }
    }
}
