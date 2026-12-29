import XCTest
@testable import Stitcher

final class ScrollStitcherTests: XCTestCase {
    /// Deterministic noise so every row is distinct.
    private func makePage(width: Int, height: Int, seed: UInt64) -> PixelFrame {
        var state = seed
        var data = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let v = UInt8(truncatingIfNeeded: state >> 33)
            data[i * 4] = v
            data[i * 4 + 1] = UInt8(truncatingIfNeeded: state >> 41)
            data[i * 4 + 2] = UInt8(truncatingIfNeeded: state >> 49)
        }
        return PixelFrame(width: width, height: height, data: data)
    }

    private func rows(_ frame: PixelFrame, _ range: Range<Int>) -> [UInt8] {
        Array(frame.data[(range.lowerBound * frame.width * 4)..<(range.upperBound * frame.width * 4)])
    }

    /// What a viewport of `viewHeight` rows shows at scroll position `offset`,
    /// with optional sticky header and footer bars painted over the content.
    private func view(_ page: PixelFrame, offset: Int, viewHeight: Int,
                      header: PixelFrame? = nil, footer: PixelFrame? = nil) -> PixelFrame {
        var data = rows(page, offset..<(offset + viewHeight))
        let rowBytes = page.width * 4
        if let header { data.replaceSubrange(0..<(header.height * rowBytes), with: header.data) }
        if let footer {
            data.replaceSubrange(((viewHeight - footer.height) * rowBytes)..<(viewHeight * rowBytes), with: footer.data)
        }
        return PixelFrame(width: page.width, height: viewHeight, data: data)
    }

    func testPlainScrollRebuildsThePageExactly() {
        let page = makePage(width: 200, height: 3000, seed: 1)
        let stitcher = ScrollStitcher()
        var offset = 0
        let steps = [37, 120, 5, 260, 1, 199, 88, 300, 310, 42, 150, 275, 64, 290, 231, 228]
        XCTAssertEqual(stitcher.add(view(page, offset: 0, viewHeight: 400)), .first)
        for step in steps {
            offset += step
            XCTAssertEqual(stitcher.add(view(page, offset: offset, viewHeight: 400)), .appended(rows: step))
        }
        XCTAssertEqual(offset + 400, 3000)
        XCTAssertTrue(stitcher.result() == page, "stitched image differs from the page")
    }

    func testStickyHeaderAndFooterAreKeptOnce() {
        let page = makePage(width: 240, height: 2400, seed: 2)
        let header = makePage(width: 240, height: 50, seed: 3)
        let footer = makePage(width: 240, height: 30, seed: 4)
        let viewHeight = 500
        let stitcher = ScrollStitcher()
        var offset = 0
        stitcher.add(view(page, offset: 0, viewHeight: viewHeight, header: header, footer: footer))
        for step in [90, 210, 15, 300, 333, 127, 280, 199, 346] {
            offset += step
            let outcome = stitcher.add(view(page, offset: offset, viewHeight: viewHeight, header: header, footer: footer))
            XCTAssertEqual(outcome, .appended(rows: step))
        }
        XCTAssertEqual(offset + viewHeight, 2400)

        var expected = page.data
        let rowBytes = 240 * 4
        expected.replaceSubrange(0..<(50 * rowBytes), with: header.data)
        expected.replaceSubrange(((2400 - 30) * rowBytes)..<(2400 * rowBytes), with: footer.data)
        XCTAssertTrue(stitcher.result() == PixelFrame(width: 240, height: 2400, data: expected), "stitched image differs")
    }

    func testRepeatedFramesAndScrollingBackUpAreHarmless() {
        let page = makePage(width: 160, height: 1500, seed: 5)
        let stitcher = ScrollStitcher()
        let positions = [0, 0, 100, 100, 250, 180, 60, 250, 400, 400, 650, 500, 750, 950, 1200]
        var furthest = 0
        for (index, offset) in positions.enumerated() {
            let outcome = stitcher.add(view(page, offset: offset, viewHeight: 300))
            if index == 0 { XCTAssertEqual(outcome, .first); continue }
            let previous = positions[index - 1]
            if offset == previous {
                XCTAssertEqual(outcome, .unchanged)
            } else if offset > furthest {
                XCTAssertEqual(outcome, .appended(rows: offset - furthest))
            } else {
                XCTAssertEqual(outcome, .moved(offset: offset - previous))
            }
            furthest = max(furthest, offset)
        }
        XCTAssertTrue(stitcher.result() == page, "stitched image differs from the page")
    }

    func testUnrelatedFrameIsIgnored() {
        let page = makePage(width: 160, height: 900, seed: 6)
        let other = makePage(width: 160, height: 300, seed: 7)
        let stitcher = ScrollStitcher()
        stitcher.add(view(page, offset: 0, viewHeight: 300))
        XCTAssertEqual(stitcher.add(other), .noMatch)
        XCTAssertEqual(stitcher.add(view(page, offset: 150, viewHeight: 300)), .appended(rows: 150))
        XCTAssertEqual(stitcher.totalHeight, 450)
    }

    func testBlankContentIsNotGuessed() {
        let blank = PixelFrame(width: 100, height: 200, data: [UInt8](repeating: 255, count: 100 * 200 * 4))
        var changed = blank
        changed.data[0] = 0 // one pixel differs, no detail to align on
        for i in 0..<(100 * 4 * 3) { changed.data[i] = 0 }
        let stitcher = ScrollStitcher()
        stitcher.add(blank)
        // Taken as a change in place: the picture is refreshed, and no scroll distance is made up.
        XCTAssertEqual(stitcher.add(changed), .updated)
        XCTAssertEqual(stitcher.totalHeight, 200)
    }

    func testBadFirstFrameIsReplacedBeforeAnythingIsStitched() {
        let stale = makePage(width: 160, height: 300, seed: 8)
        let page = makePage(width: 160, height: 900, seed: 9)
        let stitcher = ScrollStitcher()
        stitcher.add(stale)
        var outcomes: [ScrollStitcher.Outcome] = []
        for _ in 0..<8 { outcomes.append(stitcher.add(view(page, offset: 0, viewHeight: 300))) }
        XCTAssertEqual(outcomes.last, .first)
        XCTAssertEqual(stitcher.add(view(page, offset: 200, viewHeight: 300)), .appended(rows: 200))
        XCTAssertEqual(stitcher.add(view(page, offset: 400, viewHeight: 300)), .appended(rows: 200))
        XCTAssertEqual(stitcher.add(view(page, offset: 600, viewHeight: 300)), .appended(rows: 200))
        XCTAssertTrue(stitcher.result() == page, "stitched image differs from the page")
    }

    /// Paints `patch` over `frame` with its top-left corner at (`x`, `y`).
    private func paint(_ patch: PixelFrame, over frame: PixelFrame, x: Int, y: Int) -> PixelFrame {
        var data = frame.data
        for row in 0..<patch.height {
            let from = row * patch.width * 4
            let to = ((y + row) * frame.width + x) * 4
            data.replaceSubrange(to..<(to + patch.width * 4), with: patch.data[from..<(from + patch.width * 4)])
        }
        return PixelFrame(width: frame.width, height: frame.height, data: data)
    }

    func testSidePanelThatDoesNotScrollIsTolerated() {
        // A browser side panel: the right eighth of the area stays put while the page scrolls.
        let page = makePage(width: 320, height: 2600, seed: 11)
        let panel = makePage(width: 40, height: 400, seed: 12)
        let stitcher = ScrollStitcher()
        var offset = 0
        XCTAssertEqual(stitcher.add(paint(panel, over: view(page, offset: 0, viewHeight: 400), x: 280, y: 0)), .first)
        for step in [60, 140, 9, 250, 301, 77, 190, 233, 120, 310, 200, 310] {
            offset += step
            let frame = paint(panel, over: view(page, offset: offset, viewHeight: 400), x: 280, y: 0)
            XCTAssertEqual(stitcher.add(frame), .appended(rows: step), "step \(step)")
        }
        XCTAssertEqual(stitcher.totalHeight, offset + 400)
    }

    func testFloatingBarOverPartOfTheAreaIsTolerated() {
        // Something that floats over the page near the bottom, across half the width.
        let page = makePage(width: 320, height: 2600, seed: 21)
        let bar = makePage(width: 160, height: 40, seed: 22)
        let stitcher = ScrollStitcher()
        var offset = 0
        XCTAssertEqual(stitcher.add(paint(bar, over: view(page, offset: 0, viewHeight: 400), x: 80, y: 340)), .first)
        for step in [60, 140, 9, 250, 301, 77, 190, 233, 120, 310, 200, 310] {
            offset += step
            let frame = paint(bar, over: view(page, offset: offset, viewHeight: 400), x: 80, y: 340)
            XCTAssertEqual(stitcher.add(frame), .appended(rows: step), "step \(step)")
        }
        XCTAssertEqual(stitcher.totalHeight, offset + 400)
    }

    func testSmallAreaThatChangesByItselfIsTolerated() {
        // A video or a loading image: a patch that scrolls with the page but looks different in every frame.
        let page = makePage(width: 320, height: 2600, seed: 31)
        let stitcher = ScrollStitcher()
        var offset = 0
        XCTAssertEqual(stitcher.add(view(page, offset: 0, viewHeight: 400)), .first)
        for (index, step) in [60, 140, 9, 250, 201, 77, 190, 233, 120, 210, 200, 310].enumerated() {
            offset += step
            // The patch sits at page row 900 and is only painted while fully in view.
            var frame = view(page, offset: offset, viewHeight: 400)
            let y = 900 - offset
            if y >= 0, y + 60 <= 400 {
                frame = paint(makePage(width: 60, height: 60, seed: UInt64(100 + index)), over: frame, x: 20, y: y)
            }
            XCTAssertEqual(stitcher.add(frame), .appended(rows: step), "step \(step)")
        }
        XCTAssertEqual(stitcher.totalHeight, offset + 400)
    }

    func testImageThatLoadsLateIsPickedUp() {
        // A news page: pictures appear a moment after their part of the page scrolls into view.
        let page = makePage(width: 320, height: 2600, seed: 41)
        var blank = page
        // Until loaded, every picture (60 rows in each 200, left half) is flat grey.
        func grey(_ frame: PixelFrame, from firstRow: Int, pageOffset: Int) -> PixelFrame {
            var data = frame.data
            for y in 0..<frame.height where (y + pageOffset) >= firstRow && (y + pageOffset) % 200 < 60 {
                for x in 0..<160 { let p = (y * frame.width + x) * 4; data[p] = 200; data[p + 1] = 200; data[p + 2] = 200 }
            }
            return PixelFrame(width: frame.width, height: frame.height, data: data)
        }
        blank = grey(page, from: 0, pageOffset: 0)
        _ = blank
        let stitcher = ScrollStitcher()
        var offset = 0
        XCTAssertEqual(stitcher.add(view(page, offset: 0, viewHeight: 400)), .first)
        for step in [130, 130, 130, 130, 130, 130, 130, 130] {
            offset += step
            // First the frame arrives with the newly revealed pictures still grey...
            let loaded = view(page, offset: offset, viewHeight: 400)
            let early = grey(loaded, from: offset + 400 - step, pageOffset: offset)
            XCTAssertEqual(stitcher.add(early), .appended(rows: step), "step to \(offset)")
            // ...then the pictures load without anything moving.
            if early != loaded { XCTAssertEqual(stitcher.add(loaded), .updated, "load at \(offset)") }
        }
        XCTAssertEqual(stitcher.result(), view(page, offset: 0, viewHeight: offset + 400))
    }
}

extension ScrollStitcherTests {
    /// A zoomed page lands between pixels when it scrolls, so each frame is a blend of two rows.
    func testPageThatLandsBetweenPixelsStillLinesUp() {
        let page = makeTextPage(width: 320, height: 2400)
        func view(_ offset: Int, blend: Int) -> PixelFrame {
            let rowBytes = page.width * 4, viewHeight = 400
            var data = [UInt8](repeating: 0, count: viewHeight * rowBytes)
            for i in 0..<data.count {
                let a = Int(page.data[offset * rowBytes + i]), b = Int(page.data[(offset + 1) * rowBytes + i])
                data[i] = UInt8((a * (100 - blend) + b * blend) / 100)
            }
            return PixelFrame(width: page.width, height: viewHeight, data: data)
        }
        let stitcher = ScrollStitcher()
        XCTAssertEqual(stitcher.add(view(0, blend: 0)), .first)
        var offset = 0
        for (step, blend) in [(130, 30), (97, 45), (160, 10), (121, 40), (143, 25)] {
            offset += step
            guard case .appended(let rows) = stitcher.add(view(offset, blend: blend)) else {
                return XCTFail("lost its place at \(offset): \(stitcher.diagnostic)")
            }
            XCTAssertLessThanOrEqual(abs(rows - step), 2)
        }
        XCTAssertLessThanOrEqual(abs(stitcher.totalHeight - (offset + 400)), 3)
    }

    /// White page with lines of dark "text" in blocks of different sizes, like a news page.
    private func makeTextPage(width: Int, height: Int) -> PixelFrame {
        var data = [UInt8](repeating: 255, count: width * height * 4)
        var state: UInt64 = 7
        func next() -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int(state >> 40) }
        var y = 10
        while y < height - 40 {
            let lineHeight = 8 + next() % 14, start = 10 + next() % 40, end = width - 10 - next() % 120
            for row in y..<(y + lineHeight) {
                var x = start
                while x < end {
                    let run = 2 + next() % 6
                    if next() % 3 != 0 {
                        for px in x..<min(x + run, end) {
                            let i = (row * width + px) * 4
                            let v = UInt8(20 + next() % 60)
                            data[i] = v; data[i + 1] = v; data[i + 2] = v
                        }
                    }
                    x += run + next() % 4
                }
            }
            y += lineHeight + 6 + next() % 40
        }
        return PixelFrame(width: width, height: height, data: data)
    }
}
