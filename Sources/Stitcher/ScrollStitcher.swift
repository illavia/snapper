import Foundation

/// One captured frame, RGBA or BGRA, 4 bytes per pixel, tightly packed rows.
public struct PixelFrame: Equatable {
    public let width: Int
    public let height: Int
    public var data: [UInt8]

    public init(width: Int, height: Int, data: [UInt8]) {
        precondition(data.count == width * height * 4, "frame data must be width * height * 4 bytes")
        self.width = width
        self.height = height
        self.data = data
    }
}

/// Builds one tall image from frames of the same region taken while the content scrolls.
///
/// Each new frame is compared with the last accepted one to find how many rows the content moved.
/// Rows that never change at the top or bottom (sticky headers and footers) are left out of the
/// comparison, kept once, and the footer always ends up at the very bottom.
public final class ScrollStitcher {
    public enum Outcome: Equatable {
        case first
        /// Nothing moved.
        case unchanged
        /// Content moved and this many new rows were added.
        case appended(rows: Int)
        /// Content moved (for example back up) but nothing new was revealed.
        case moved(offset: Int)
        /// Nothing moved, but part of the content changed where it sits (an image finished loading).
        /// The stitched picture was brought up to date.
        case updated
        /// Could not line this frame up with the previous one; it was ignored.
        case noMatch
    }

    public private(set) var width = 0
    public private(set) var totalHeight = 0
    /// Why the last frame did or did not line up, for the log.
    public private(set) var diagnostic = ""

    private var frameHeight = 0
    private var canvas: [UInt8] = []
    private var previous: [Int32] = []
    /// Canvas row where the top of the previous frame sits.
    private var position = 0
    /// Rows at the bottom of the canvas that may be a sticky footer.
    private var tailFooter = 0
    private var misses = 0
    private let restartAfterMisses = 8

    private let blocks = 16
    /// Mean luminance difference per pixel under which two rows count as the same.
    private let rowTolerance = 0.5
    /// Mean luminance difference per pixel under which two cells (one block of one row) count as the same.
    private let cellTolerance = 1.5
    /// Share of the compared cells that must agree for an offset to be accepted.
    private let matchShare = 0.85
    /// When no offset reaches `matchShare`: the least share accepted, and how far it must stand above
    /// the best offset elsewhere.
    private let looseShare = 0.35
    private let peakMargin = 0.2
    /// The same two limits for the forgiving comparison used last (`softOffset`).
    private let softShare = 0.7
    private let softMargin = 0.3

    public init() {}

    public func result() -> PixelFrame? {
        guard totalHeight > 0 else { return nil }
        return PixelFrame(width: width, height: totalHeight, data: canvas)
    }

    @discardableResult
    public func add(_ frame: PixelFrame) -> Outcome {
        if totalHeight == 0 {
            width = frame.width
            frameHeight = frame.height
            canvas = frame.data
            totalHeight = frame.height
            previous = signature(of: frame)
            position = 0
            tailFooter = 0
            return .first
        }
        guard frame.width == width, frame.height == frameHeight else { return .noMatch }

        let current = signature(of: frame)
        let h = frameHeight

        var top = 0
        while top < h, rowDistance(previous, top, current, top) <= rowTolerance { top += 1 }
        if top == h { return .unchanged }
        var bottom = 0
        while bottom < h - top, rowDistance(previous, h - 1 - bottom, current, h - 1 - bottom) <= rowTolerance {
            bottom += 1
        }

        /// Same place, newer content. Keep the newer pixels, otherwise every later frame is compared
        /// with a picture the page no longer shows and nothing lines up again.
        func refreshInPlace() -> Outcome {
            misses = 0
            previous = current
            let rowBytes = width * 4
            let first = top, last = min(h - bottom, totalHeight - position)
            if first < last {
                canvas.replaceSubrange(((position + first) * rowBytes)..<((position + last) * rowBytes),
                                       with: frame.data[(first * rowBytes)..<(last * rowBytes)])
            }
            return .updated
        }
        if changedInPlace(previous: previous, current: current, top: top, bottom: bottom) { return refreshInPlace() }

        guard let offset = findOffset(previous: previous, current: current, top: top, bottom: bottom) else {
            // Most of the frame is exactly where it was, so the page did not scroll: something in the
            // rest changed by itself (a picture fading in).
            if (top + bottom) * 2 >= h { return refreshInPlace() }
            // If nothing has been stitched yet and the view keeps disagreeing with the first frame,
            // the first frame was probably taken mid-change (page still loading). Start again from here.
            misses += 1
            if totalHeight == frameHeight, misses >= restartAfterMisses {
                totalHeight = 0
                misses = 0
                return add(frame)
            }
            return .noMatch
        }
        misses = 0

        previous = current
        position += offset
        let newEnd = position + h
        guard newEnd > totalHeight else { return .moved(offset: offset) }

        // Rewrite the part of the canvas that may be a footer, then extend.
        let footer = max(tailFooter, bottom)
        var startRow = totalHeight - footer
        var frameRow = startRow - position
        if frameRow < top {
            frameRow = min(top, h)
            startRow = position + frameRow
        }
        if startRow > totalHeight {
            // Scrolled further than one frame of overlap allows; cannot fill the gap.
            position -= offset
            return .noMatch
        }
        let rowBytes = width * 4
        canvas.removeSubrange((startRow * rowBytes)...)
        canvas.append(contentsOf: frame.data[(frameRow * rowBytes)...])
        let added = newEnd - totalHeight
        totalHeight = newEnd
        tailFooter = bottom
        return .appended(rows: added)
    }

    // MARK: Matching

    /// Per row, `blocks` sums of luminance. The right edge is left out so a moving scroll bar is ignored.
    private func signature(of frame: PixelFrame) -> [Int32] {
        let usable = max(blocks, frame.width - max(frame.width / 25, 0))
        let blockWidth = max(usable / blocks, 1)
        var out = [Int32](repeating: 0, count: frame.height * blocks)
        frame.data.withUnsafeBufferPointer { pixels in
            for y in 0..<frame.height {
                let rowStart = y * frame.width * 4
                for b in 0..<blocks {
                    var sum: Int32 = 0
                    let x0 = b * blockWidth
                    let x1 = min(x0 + blockWidth, frame.width)
                    var i = rowStart + x0 * 4
                    for _ in x0..<x1 {
                        sum += Int32(pixels[i]) + 2 * Int32(pixels[i + 1]) + Int32(pixels[i + 2])
                        i += 4
                    }
                    out[y * blocks + b] = sum
                }
            }
        }
        signatureScale = Double(blockWidth * blocks * 4)
        return out
    }

    private var signatureScale = 1.0

    private func rowDistance(_ a: [Int32], _ rowA: Int, _ b: [Int32], _ rowB: Int) -> Double {
        var total: Int32 = 0
        let ia = rowA * blocks, ib = rowB * blocks
        for k in 0..<blocks { total += abs(a[ia + k] - b[ib + k]) }
        return Double(total) / signatureScale
    }

    /// True when the content has not scrolled but some of it changed where it sits.
    ///
    /// Judged on the cells that carry detail (text, edges): when the page scrolls, almost none of them
    /// stay the same in place; when an image loads late, most of them do.
    private func changedInPlace(previous: [Int32], current: [Int32], top: Int, bottom: Int) -> Bool {
        let h = frameHeight
        let start = top + 1, end = h - bottom
        // Only a thin strip differs: a scroll would have changed far more than that.
        guard end - start >= 24 else { return true }
        let cellScale = signatureScale / Double(blocks)
        let detailLimit = Int32(cellTolerance * cellScale)
        let sameLimit = Int32(rowTolerance * cellScale)
        var detail = 0, same = 0
        for i in (start * blocks)..<(end * blocks) where abs(previous[i] - previous[i - blocks]) > detailLimit {
            detail += 1
            if abs(previous[i] - current[i]) <= sameLimit { same += 1 }
        }
        diagnostic = "in place: \(same) of \(detail) detail cells the same, band \(start)-\(end)"
        return detail >= blocks * 6 && Double(same) >= Double(detail) * 0.6
    }

    /// Finds `d` such that current[y] == previous[y + d] inside the moving band. Positive means scrolled down.
    ///
    /// Cells that did not change in place are left out of the comparison. That covers anything that
    /// stays put while the rest scrolls (a side panel, a floating bar, blank margins), so only the
    /// part that really moved decides the offset. An offset is accepted when most of the remaining
    /// cells agree, so a small area that changes by itself (a video, an image still loading) is tolerated.
    private func findOffset(previous: [Int32], current: [Int32], top: Int, bottom: Int) -> Int? {
        let h = frameHeight
        let bandStart = top, bandEnd = h - bottom
        let band = bandEnd - bandStart
        guard band >= 24 else { return nil }

        // The band needs some detail, otherwise any offset would look right.
        var distinct = 0
        for y in (bandStart + 1)..<bandEnd where rowDistance(current, y, current, y - 1) > rowTolerance { distinct += 1 }
        guard distinct >= 6 else { return nil }

        let cellScale = signatureScale / Double(blocks)
        let stillLimit = Int32(rowTolerance * cellScale)
        let sameLimit = Int32(cellTolerance * cellScale)
        var still = [Bool](repeating: false, count: h * blocks)
        var moving = 0
        for i in (bandStart * blocks)..<(bandEnd * blocks) {
            if abs(previous[i] - current[i]) <= stillLimit { still[i] = true } else { moving += 1 }
        }
        // Too little of the band moved to judge by.
        guard moving >= blocks * 6 else { return nil }

        // Cells with something in them (text, an edge of a picture). Two blank cells agreeing says nothing:
        // on a mostly white page they made a wrong offset score nearly as well as the right one.
        let detailLimit = Int32(cellTolerance * cellScale)
        func detailMap(_ sig: [Int32]) -> [Bool] {
            var out = [Bool](repeating: false, count: h * blocks)
            for i in blocks..<(h * blocks - blocks)
            where abs(sig[i] - sig[i - blocks]) > detailLimit || abs(sig[i] - sig[i + blocks]) > detailLimit {
                out[i] = true
            }
            return out
        }
        let detailPrevious = detailMap(previous), detailCurrent = detailMap(current)

        let minOverlap = max(16, band / 10)
        let maxShift = band - minOverlap
        guard maxShift >= 1 else { return nil }
        let step = max(1, band / 240)

        /// Share of the comparable cells that agree at offset `d`, or nil if too few can be compared.
        func share(_ d: Int, step: Int, soft: Bool = false) -> Double? {
            // current rows y in [lo, hi) compare with previous rows y + d
            let lo = max(bandStart, bandStart - d)
            let hi = min(bandEnd, bandEnd - d)
            guard hi - lo >= minOverlap else { return nil }
            var compared = 0, same = 0, rows = 0
            var y = lo
            while y < hi {
                let i = y * blocks, j = (y + d) * blocks
                for k in 0..<blocks where !still[i + k] && !still[j + k] && (detailCurrent[i + k] || detailPrevious[j + k]) {
                    compared += 1
                    var limit = sameLimit
                    if soft, y > 0, y < h - 1, y + d > 0, y + d < h - 1 {
                        // Half the step to the row above or below, whichever is larger.
                        let c = current[i + k], p = previous[j + k]
                        let slope = max(max(abs(c - current[i + k - blocks]), abs(c - current[i + k + blocks])),
                                        max(abs(p - previous[j + k - blocks]), abs(p - previous[j + k + blocks])))
                        limit = max(limit, slope / 2)
                    }
                    if abs(current[i + k] - previous[j + k]) <= limit { same += 1 }
                }
                rows += 1
                y += step
            }
            // Blank cells are not counted, so a page with large type and wide margins has few cells left.
            guard compared >= max(blocks * 3, rows / 4) else { return nil }
            return Double(same) / Double(compared)
        }

        var best: (d: Int, share: Double)?
        var shares: [(d: Int, share: Double)] = []
        search: for magnitude in 1...maxShift {
            for d in [magnitude, -magnitude] {
                guard let s = share(d, step: step) else { continue }
                shares.append((d, s))
                guard s >= matchShare else { continue }
                if best == nil || s > best!.share + 0.01 { best = (d, s) }
                // As good as it gets; the smallest such shift is the one to trust.
                if s >= 0.995 { break search }
            }
        }
        if let candidate = best, let exact = share(candidate.d, step: 1), exact >= matchShare {
            return candidate.d
        }
        // Nothing agrees well enough. If part of the content changed while it moved (pictures fading
        // in on a news page), the right offset still stands clear of every other one: accept that.
        let peak0 = shares.max(by: { $0.share < $1.share })
        let rival0 = shares.filter { abs($0.d - (peak0?.d ?? 0)) > 32 }.max(by: { $0.share < $1.share })
        diagnostic += "; best offset \(peak0?.d ?? 0) agrees \(Int((peak0?.share ?? 0) * 100))%, next \(rival0?.d ?? 0) \(Int((rival0?.share ?? 0) * 100))%, moving \(moving), tried \(shares.count)"
        guard let peak = shares.max(by: { $0.share < $1.share }) else { return nil }
        let rival = shares.filter { abs($0.d - peak.d) > 32 }.map(\.share).max() ?? 0
        guard peak.share >= looseShare, peak.share - rival >= peakMargin else {
            return softOffset(shares.map(\.d), step: step, maxShift: maxShift) { share($0, step: $1, soft: $2) }
        }
        // The coarse search may be a row or two off; take the best of its neighbours.
        var exactBest = (d: peak.d, share: share(peak.d, step: 1) ?? 0)
        for d in (peak.d - step)...(peak.d + step) where d != 0 && abs(d) <= maxShift {
            if let s = share(d, step: 1), s > exactBest.share { exactBest = (d, s) }
        }
        return exactBest.share >= looseShare ? exactBest.d : nil
    }

    /// Last resort, for a page that lands between pixels when it scrolls (a zoomed page): its text is
    /// drawn slightly differently in every frame, so cells with text in them never agree closely.
    /// Each cell is allowed to differ by half of how much it differs from the row above or below,
    /// which a true match stays within and a wrong offset does not. The bar is high and the offset
    /// must stand well clear of any other.
    private func softOffset(_ offsets: [Int], step: Int, maxShift: Int,
                            share: (_ d: Int, _ step: Int, _ soft: Bool) -> Double?) -> Int? {
        var shares: [(d: Int, share: Double)] = []
        for d in offsets { if let s = share(d, step, true) { shares.append((d, s)) } }
        guard let peak = shares.max(by: { $0.share < $1.share }) else { return nil }
        let rival = shares.filter { abs($0.d - peak.d) > 32 }.map(\.share).max() ?? 0
        diagnostic += "; soft best \(peak.d) \(Int(peak.share * 100))%, next \(Int(rival * 100))%"
        guard peak.share >= softShare, peak.share - rival >= softMargin else { return nil }
        // Among its neighbours, the one that agrees most closely by the ordinary measure is the nearest row.
        var nearest = (d: peak.d, share: share(peak.d, 1, false) ?? 0)
        for d in (peak.d - step - 1)...(peak.d + step + 1) where d != 0 && abs(d) <= maxShift {
            if let s = share(d, 1, false), s > nearest.share { nearest = (d, s) }
        }
        return (share(nearest.d, 1, true) ?? 0) >= softShare ? nearest.d : nil
    }
}
