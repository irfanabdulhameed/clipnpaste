import AppKit
import Carbon
import ClipnpasteCore

/// `--self-test` and `--scene`: drive the panel's own event router with synthetic keys, wheel
/// notches, clicks and drags, and log a PASS or FAIL for each step. Nothing is posted to the
/// system, nothing is pasted or copied (a paste is recorded instead), and no drag session is
/// started, so the clipboard, the real mouse and other apps are untouched.
extension PanelController {
    private final class Results {
        var passed = 0
        var failed = 0
    }

    func runSelfTest() async {
        let r = Results()
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { r.passed += 1 } else { r.failed += 1 }
            debugLog("self-test \(ok ? "PASS" : "FAIL") \(name)\(ok ? "" : " — \(detail())")")
        }
        func key(_ code: Int, _ flags: NSEvent.ModifierFlags = [], _ chars: String = "") {
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                        windowNumber: panel.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code)) {
                panel.sendEvent(e)
            }
        }
        var clock = ProcessInfo.processInfo.systemUptime
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint, after ms: Double = 16) {
            clock += ms / 1000
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: clock,
                                          windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 1, pressure: 1) {
                panel.sendEvent(e)
            }
        }
        func click(_ p: NSPoint) {
            mouse(.leftMouseDown, p)
            mouse(.leftMouseUp, p)
        }
        func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        /// Until nothing moves (at most 2 s).
        func settle() async {
            let start = CACurrentMediaTime()
            await wait(40)
            while !MotionClock.shared.isIdle && CACurrentMediaTime() - start < 2 { await wait(16) }
            await wait(30)
            clock = max(clock, ProcessInfo.processInfo.systemUptime)
        }
        /// The middle of a card in window coordinates, from where it rests.
        func cardPoint(_ index: Int, dx: CGFloat = 0, dy: CGFloat = 0) -> NSPoint {
            let id = model.clips[index].id
            let rect = board.restingRect(id) ?? .zero
            let s = screenRect(ofContent: rect)
            return panel.convertPoint(fromScreen: NSPoint(x: s.midX + dx, y: s.midY + dy))
        }
        func pillPoint() -> NSPoint {
            let f = surface.frame
            return NSPoint(x: f.midX, y: f.maxY - 12)
        }
        // The glass height never passes its target: the highest and lowest value seen.
        var seenMax = -Double.infinity, seenMin = Double.infinity
        glass.h.probe = { v in seenMax = max(seenMax, v); seenMin = min(seenMin, v) }
        func resetProbe() { seenMax = -.infinity; seenMin = .infinity }
        func noOvershoot(_ name: String, from: Double, to: Double) {
            let over = to >= from ? seenMax - to : to - seenMin
            check("\(name): settles at \(Int(to)) pt with no overshoot", over <= 0.01 && abs(glass.h.v - to) < 0.01,
                  "overshoot \(String(format: "%.3f", over)) pt, now \(glass.h.v)")
        }

        let g = model.geometry
        let grid = g.grid
        await settle()
        check("opened", isOpen && model.selectedIndex == 0, "open \(isOpen), selected \(model.selectedIndex ?? -1)")

        // Day 1 steps, unchanged in what they check.
        for _ in 0..<3 { key(kVK_RightArrow) }
        check("→ ×3 selects 3", model.selectedIndex == 3)
        key(kVK_RightArrow, .command); await settle()
        let maxX = g.maxScroll(count: model.clips.count)
        check("⌘→ selects the last and scrolls to the end", model.selectedIndex == model.clips.count - 1 && abs(board.viewport.minX - maxX) < 1,
              "selected \(model.selectedIndex ?? -1), scroll \(board.viewport.minX) of \(maxX)")
        key(kVK_LeftArrow, .command); await settle()
        check("⌘← selects 0 and scrolls back", model.selectedIndex == 0 && board.viewport.minX == 0, "scroll \(board.viewport.minX)")
        let firstID = model.clips.first?.id
        key(kVK_RightArrow, [.command, .option]); await settle()
        check("⌥⌘→ moves the card one place", model.selectedIndex == 1 && model.clips.firstIndex { $0.id == firstID } == 1)
        if model.selectedID.flatMap(clip)?.kind == .image {
            key(kVK_Tab); check("Tab → save (an image card)", model.focus == .save)
        }
        key(kVK_Tab); check("Tab → preview", model.focus == .preview)
        key(kVK_Tab); check("Tab → copy", model.focus == .copy)
        key(kVK_Tab); check("Tab → remove", model.focus == .remove)
        key(kVK_Tab); check("Tab → History button", model.focus == .history && content.topBar.history.focused)
        key(kVK_Tab); check("Tab → card", model.focus == .card)
        key(kVK_Tab, .shift); check("⇧Tab → History button", model.focus == .history)
        key(kVK_Tab, .shift); check("⇧Tab → remove", model.focus == .remove)
        var count = model.clips.count
        key(kVK_Return); await settle()
        check("Return on Remove removes it", model.clips.count == count - 1 && model.selectedIndex == 1 && model.focus == .card)
        key(kVK_Delete); await settle()
        check("plain Delete removes nothing", model.clips.count == count - 1 && model.selectedIndex == 1)
        key(kVK_Delete, .command); await settle()
        check("⌘⌫ removes the selected card", model.clips.count == count - 2 && model.selectedIndex == 1)
        if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0),
           let wheel = NSEvent(cgEvent: cg) {
            _ = route(wheel)
            await wait(600)
            check("a mouse wheel's notches scroll the row sideways", board.viewport.minX > 0, "scroll \(board.viewport.minX)")
        }
        board.scroll(to: .zero, instant: true); await settle()
        let removePoint = NSPoint(x: surface.frame.minX + CGFloat(g.sidePadding + g.cardWidth - 16),
                                  y: surface.frame.maxY - CGFloat(g.cardTop + 17))
        click(removePoint); await settle()
        check("a click on card 0's Remove removes it", model.clips.count == count - 3)
        count = model.clips.count

        // The preview modal: the eye button, Space, selecting and copying part of the text, Esc.
        func previewKey(_ code: Int, _ flags: NSEvent.ModifierFlags = [], _ chars: String = "") -> Bool {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: preview.window.windowNumber, context: nil, characters: chars,
                                           charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code))
            else { return false }
            return preview.key(e)
        }
        if let ti = model.clips.firstIndex(where: { $0.kind == .text && ($0.plainText?.count ?? 0) > 4 }) {
            let tid = model.clips[ti].id
            let cardRect = board.restingRect(tid) ?? .zero
            click(cardPoint(ti, dx: cardRect.width / 2 - 84, dy: cardRect.height / 2 - 17)); await settle()
            check("the eye button opens the preview of its card", preview.isShown && preview.clipID == tid && model.selectedID == tid,
                  "shown \(preview.isShown), clip \(String(describing: preview.clipID))")
            check("the preview shows the whole text, not editable", preview.textView?.string == model.clips[ti].plainText
                  && preview.textView?.isEditable == false && preview.textView?.isSelectable == true)
            check("the preview grows out of its card and rests sharp", preview.fx.grow.v == 1 && preview.fx.op.v == 1 && preview.fx.blur.v == 0)
            var copiedFromPreview: UUID?
            copyInterceptor = { copiedFromPreview = $0 }
            preview.textView?.setSelectedRange(NSRange(location: 0, length: 3))
            let want = String((model.clips[ti].plainText ?? "").utf16.prefix(3)) ?? ""
            _ = previewKey(kVK_ANSI_C, .command, "c")
            check("⌘C copies only the selected text", preview.selectedText() == want && copiedFromPreview == tid && preview.model.mark == .done,
                  "selected \(preview.selectedText() ?? "nil")")
            copiedFromPreview = nil
            preview.textView?.setSelectedRange(NSRange(location: 0, length: 0))
            _ = previewKey(kVK_ANSI_C, .command, "c")
            check("⌘C with nothing selected copies the whole clip", copiedFromPreview == tid && model.marks[tid] == .done)
            copyInterceptor = nil
            _ = previewKey(kVK_ANSI_A, .command, "a")
            check("⌘A selects all the text", preview.selectedText() == model.clips[ti].plainText)
            check("text has no save button", !preview.model.canSave)
            _ = previewKey(kVK_Escape); await settle()
            check("Esc closes the preview; the panel stays open", !preview.holdsPanel && isOpen && !preview.window.isVisible)
            key(kVK_Space); await settle()
            check("Space opens the preview of the selected card", preview.isShown && preview.clipID == model.selectedID)
            _ = previewKey(kVK_Space, [], " "); await settle()
            check("Space closes it again", !preview.holdsPanel && isOpen)
        } else {
            check("a text clip to preview", false, "none in the demo clips")
        }
        if let ii = model.clips.firstIndex(where: { $0.kind == .image && !model.missing.contains($0.id) }) {
            select(model.clips[ii].id)
            key(kVK_Space); await settle()
            check("an image opens in the preview", preview.isShown && preview.textView == nil && preview.model.image != nil)
            // Save to Downloads (a temporary folder here): the button, then ⌘S, never overwriting.
            let fm = FileManager.default
            let saveDir = fm.temporaryDirectory.appendingPathComponent("Clipnpaste self-test saves \(UUID().uuidString)")
            try? fm.createDirectory(at: saveDir, withIntermediateDirectories: true)
            saveFolder = saveDir
            preview.model.onSave()
            check("the card shows the save mark too", model.saveMarks[model.clips[ii].id] == .done)
            let saved1 = (try? fm.contentsOfDirectory(atPath: saveDir.path)) ?? []
            check("the save button copies the image into Downloads", saved1.count == 1 && preview.model.saveMark == .done, "\(saved1)")
            _ = previewKey(kVK_ANSI_S, .command, "s")
            let saved2 = (try? fm.contentsOfDirectory(atPath: saveDir.path)) ?? []
            check("⌘S saves it again under a new name", saved2.count == 2, "\(saved2)")
            _ = previewKey(kVK_Escape); await settle()
            // The card's own save button, reached with Tab and pressed with Return.
            model.focus = .card
            key(kVK_Tab)
            check("Tab on an image card reaches its save button first", model.focus == .save)
            key(kVK_Return); await settle()
            let saved3 = (try? fm.contentsOfDirectory(atPath: saveDir.path)) ?? []
            check("the card's save button saves the image, the panel stays open", saved3.count == 3 && isOpen, "\(saved3)")
            model.focus = .card
            try? fm.removeItem(at: saveDir)
            saveFolder = ImageSaver.downloads
        }

        // A click pastes; a press that moves less than 4 pt is still a click.
        var pasted: UUID?
        pasteInterceptor = { pasted = $0 }
        let ci = model.clips.firstIndex { $0.kind == .text } ?? 1
        let clickTarget = model.clips[ci].id
        mouse(.leftMouseDown, cardPoint(ci))
        mouse(.leftMouseDragged, cardPoint(ci, dx: 3))
        mouse(.leftMouseUp, cardPoint(ci, dx: 3))
        check("a press that moves 3 pt still pastes, with no drag", pasted == clickTarget && drag == nil)

        // Drag to reorder in the row.
        let moving = model.clips[0].id
        let order0 = model.clips.map(\.id)
        // The card's slot moves as the others part, so the path is fixed from where it started.
        let a0 = cardPoint(0)
        func from(_ p: NSPoint, dx: CGFloat, dy: CGFloat = 0) -> NSPoint { NSPoint(x: p.x + dx, y: p.y + dy) }
        mouse(.leftMouseDown, a0)
        mouse(.leftMouseDragged, from(a0, dx: 2))
        check("2 pt is not a drag yet", drag == nil)
        let steps = 14
        for i in 1...steps {
            mouse(.leftMouseDragged, from(a0, dx: CGFloat(grid.pitchX) * 2.4 * CGFloat(i) / CGFloat(steps), dy: 6))
            await wait(16)
        }
        await wait(120)
        let pv = drag?.preview
        check("lift: a drag with its preview window", drag != nil && pv?.window.isVisible == true)
        check("lift: the preview window ignores the mouse", pv?.window.ignoresMouseEvents == true)
        check("lift: the card is a ghost in its slot", board.ghostID == moving)
        if Motion.reduce {
            check("lift under Reduce Motion: shadow only, no scale or tilt",
                  pv?.sc.v == 1 && pv?.rot.v == 0 && pv?.lift.v == 1, "scale \(pv?.sc.v ?? 0), tilt \(pv?.rot.v ?? 0)")
        } else {
            check("lift: the preview is scaled 1.04 and tilted within −14…+2°",
                  abs((pv?.sc.v ?? 0) - 1.04) < 0.01 && (pv.map { $0.rot.v >= -14 && $0.rot.v <= 2 } ?? false),
                  "scale \(pv?.sc.v ?? 0), tilt \(pv?.rot.v ?? 0)")
        }
        check("the slot under the pointer is 2", drag?.slot == 2, "slot \(drag?.slot ?? -1)")
        await wait(600)
        let neighbour = order0[1]
        let x0 = CGFloat(grid.rowOrigin(0).x)
        check("the others part on settle: card 1 slid to place 0",
              board.restingRect(neighbour)?.minX == x0 && abs((board.currentRect(neighbour)?.minX ?? -99) - x0) < 0.5,
              "at \(board.currentRect(neighbour)?.minX ?? -1)")
        mouse(.leftMouseUp, from(a0, dx: CGFloat(grid.pitchX) * 2.4, dy: 6))
        await settle()
        check("release places it at 2 in the panel and the store",
              model.clips.firstIndex { $0.id == moving } == 2 && store.ordered(Self.clipLimit).firstIndex { $0.id == moving } == 2)
        check("the preview window is gone and the ghost is back", drag == nil && pv?.window.isVisible == false && board.ghostID == nil)
        check("nothing was pasted by the drag", pasted == clickTarget)

        // Esc drops it back where it was.
        let order1 = model.clips.map(\.id)
        let t1 = model.clips.firstIndex { $0.kind == .text } ?? 0
        let a1 = cardPoint(t1)
        mouse(.leftMouseDown, a1)
        for i in 1...10 {
            mouse(.leftMouseDragged, from(a1, dx: CGFloat(grid.pitchX) * 3.2 * CGFloat(i) / 10))
            await wait(16)
        }
        check("dragging over slot \(t1 + 3) opens it", drag?.slot == t1 + 3, "slot \(drag?.slot ?? -1)")
        key(kVK_Escape); await settle()
        check("Esc flies it back: order unchanged, panel open", model.clips.map(\.id) == order1 && drag == nil && isOpen)
        mouse(.leftMouseUp, a1)

        // ⌥↑ / ⌥↓ snap to whole rows on settle, with no overshoot.
        resetProbe()
        let h1 = glass.h.v
        key(kVK_UpArrow, .option); key(kVK_UpArrow, .option); await settle()
        check("⌥↑ ×2 → 3 rows, grid", rows == 3 && model.mode == .grid)
        noOvershoot("⌥↑", from: h1, to: Double(grid.height(rows: 3)))
        key(kVK_UpArrow, .option); await settle()
        check("⌥↑ stops at 3 rows", rows == 3 && grid.maxRows == 3 && abs(glass.h.v - Double(grid.height(rows: 3))) < 0.01)
        check("the window fits the glass again", abs(panel.frame.height - CGFloat(PanelGeometry.inset + grid.height(rows: 3) + PanelGeometry.shadowRoom)) < 1,
              "window \(panel.frame.height)")

        // ↑ and ↓ move between rows. The expectations come from the grid itself, so they hold on any
        // screen: with 8 columns the demo clips left by now fill only one row and a card.
        await gridNavigationChecks { check($0, $1, $2) }

        resetProbe()
        let h3 = glass.h.v
        key(kVK_DownArrow, .option); key(kVK_DownArrow, .option); await settle()
        check("⌥↓ ×2 → 1 row, row mode", rows == 1 && model.mode == .row)
        noOvershoot("⌥↓", from: h3, to: Double(grid.height(rows: 1)))

        // The pill: 1:1 tracking, a slow release snaps to the nearest row.
        resetProbe()
        let p0 = pillPoint()
        mouse(.leftMouseDown, p0)
        check("pill pressed", pill != nil && content.topBar.pill.look == .pressed)
        let lift = CGFloat(grid.pitchY) * 1.3
        var tracked = true
        for i in 1...20 {
            let dy = lift * CGFloat(i) / 20
            mouse(.leftMouseDragged, NSPoint(x: p0.x, y: p0.y + dy), after: 16)
            if abs(glass.h.v - (Double(grid.minHeight) + Double(dy))) > 0.01 { tracked = false }
            await wait(16)
        }
        check("pill: the height follows the pointer 1:1", tracked)
        check("pill: the second row came in", board.rowsShown == 2 && model.mode == .grid)
        await wait(150)
        resetProbe()
        mouse(.leftMouseUp, NSPoint(x: p0.x, y: p0.y + lift), after: 150)
        await settle()
        check("pill: a still release snaps to 2 rows", rows == 2 && abs(glass.h.v - Double(grid.height(rows: 2))) < 0.01, "rows \(rows), h \(glass.h.v)")
        noOvershoot("pill snap", from: Double(grid.minHeight) + Double(lift), to: Double(grid.height(rows: 2)))

        // Below one row the whole panel follows the pointer down; a short pull slides back up.
        let p1 = pillPoint()
        mouse(.leftMouseDown, p1)
        let short = min(30, pullToClose / 2)
        let pull = CGFloat(grid.height(rows: 2) - grid.minHeight) + CGFloat(short)
        for i in 1...12 {
            mouse(.leftMouseDragged, NSPoint(x: p1.x, y: p1.y - pull * CGFloat(i) / 12))
            await wait(16)
        }
        check("pill: \(Int(short)) pt below one row the panel follows down 1:1 at one row's height",
              abs(rise.y.v - short) < 0.1 && glass.h.v == Double(grid.minHeight), "drop \(rise.y.v), h \(glass.h.v)")
        await wait(150)
        resetProbe()
        mouse(.leftMouseUp, NSPoint(x: p1.x, y: p1.y - pull), after: 150)
        await settle()
        check("pill: a short pull slides back up and stays open at 1 row",
              phase == .open && rise.y.v == 0 && rows == 1 && model.mode == .row, "phase \(phase), drop \(rise.y.v), rows \(rows)")

        // A fast flick up past 3 rows rubber-bands and settles at 3.
        let p2 = pillPoint()
        mouse(.leftMouseDown, p2)
        let flick = CGFloat(grid.maxHeight - grid.minHeight) + 60
        for i in 1...6 {
            mouse(.leftMouseDragged, NSPoint(x: p2.x, y: p2.y + flick * CGFloat(i) / 6), after: 12)
        }
        if Motion.reduce {
            check("pill under Reduce Motion: a hard stop at 3 rows", glass.h.v == Double(grid.maxHeight))
        } else {
            check("pill: past the top it rubber-bands", glass.h.v > Double(grid.maxHeight) && glass.h.v < Double(grid.maxHeight) + RubberBand.reach)
        }
        resetProbe()
        mouse(.leftMouseUp, NSPoint(x: p2.x, y: p2.y + flick), after: 12)
        await settle()
        check("pill: settles at 3 rows, the most", rows == 3 && grid.maxRows == 3)
        noOvershoot("rubber band top", from: Double(grid.maxHeight) + 30, to: Double(grid.maxHeight))
        check("rows are remembered", savedRows() == grid.maxRows)
        for _ in 1..<grid.maxRows { key(kVK_DownArrow, .option) }
        await settle()
        check("⌥↓ back to 1 row", rows == 1)

        // Pulled down far enough below one row, the panel closes; then it opens again for the rest.
        let p3 = pillPoint()
        mouse(.leftMouseDown, p3)
        let far = CGFloat(pullToClose) + 20
        for i in 1...12 {
            mouse(.leftMouseDragged, NSPoint(x: p3.x, y: p3.y - far * CGFloat(i) / 12))
            await wait(16)
        }
        await wait(150)
        mouse(.leftMouseUp, NSPoint(x: p3.x, y: p3.y - far), after: 150)
        check("pill: pulled \(Int(far)) pt down, the panel closes", phase == .closing && rise.y.dest > Double(far), "phase \(phase)")
        // Re-aimed mid-exit (the shortcut again), so it stays on this screen for the checks below.
        await wait(60)
        open()
        await settle()
        check("pill: re-opened mid-exit, back at rest at 1 row", phase == .open && rows == 1 && rise.y.v == 0 && rise.op.v == 1,
              "phase \(phase), drop \(rise.y.v)")

        // History: ⌘Y in, paging older clips as you scroll, ⌘Y out.
        let now = Date()
        for i in 0..<300 {
            let text = "Older clip \(i + 1): notes from the archive, item \(300 - i)."
            store.insertOrBump(Clip(kind: .text, plainText: text, sourceBundleID: "com.apple.Notes", sourceAppName: "Notes",
                                    createdAt: now.addingTimeInterval(-86_400 * (2 + Double(i / 30)) - Double(i) * 60),
                                    contentHash: DemoClips.hash(text)))
        }
        await settle()
        // With 2–3 rows, the clips past what fits scroll down inside the panel.
        key(kVK_UpArrow, .option); key(kVK_UpArrow, .option); await settle()
        key(kVK_RightArrow, .command); await settle()
        let lastRect = model.selectedID.flatMap { board.restingRect($0) } ?? .zero
        let view = board.viewport
        check("3 rows: ⌘→ scrolls the grid down to the last card", rows == 3 && view.minY > 0 && view.contains(lastRect),
              "rows \(rows), scroll \(view.minY), card \(lastRect)")
        check("3 rows: the grid scrolls down, not sideways", view.minX == 0 && board.contentSize.width == CGFloat(g.width))
        key(kVK_LeftArrow, .command); await settle()
        check("3 rows: ⌘← scrolls back to the top", board.viewport.minY == 0)
        key(kVK_DownArrow, .option); key(kVK_DownArrow, .option); await settle()
        let total = store.count
        resetProbe()
        let hRow = glass.h.v
        key(kVK_ANSI_Y, .command, "y")
        await settle()
        check("⌘Y enters history", model.mode == .history && content.topBar.history.selected && content.topBar.pill.isHidden)
        noOvershoot("history entry (3 rows tall)", from: hRow, to: Double(grid.height(rows: 3)))
        check("history is by copy date, newest first",
              zip(model.clips, model.clips.dropFirst()).allSatisfy { $0.createdAt >= $1.createdAt })
        let firstLoad = history.loaded.count
        check("history pages \(Self.historyPage) at a time (\(firstLoad) loaded of \(total))",
              firstLoad >= Self.historyPage && firstLoad < total && firstLoad % Self.historyPage == 0)
        var pages = 0
        while history.loaded.count < total && pages < 20 {
            let before = history.loaded.count
            board.scroll(to: CGPoint(x: 0, y: board.maxScroll.y), instant: true)
            await wait(120)
            await settle()
            if history.loaded.count == before { break }
            pages += 1
        }
        check("scrolling to the end pages in every older clip (\(pages) pages)", history.loaded.count == total && !history.hasMore,
              "\(history.loaded.count) of \(total)")
        board.scroll(to: .zero, instant: true)
        selectIndex(0)
        key(kVK_DownArrow)
        check("↓ in history goes to the next row", (model.selectedIndex ?? 0) > 0)
        let a2 = cardPoint(model.clips.firstIndex { $0.kind == .text } ?? 0)
        mouse(.leftMouseDown, a2)
        for i in 1...8 {
            mouse(.leftMouseDragged, from(a2, dx: CGFloat(grid.pitchX) * 2 * CGFloat(i) / 8))
            await wait(16)
        }
        check("history: a card lifts but no slot opens", drag != nil && drag?.reorderable == false && drag?.slot == drag?.from)
        let historyOrder = model.clips.map(\.id)
        mouse(.leftMouseUp, from(a2, dx: CGFloat(grid.pitchX) * 2))
        await settle()
        check("history: released, nothing reorders", model.clips.map(\.id) == historyOrder && drag == nil)
        resetProbe()
        let hHist = glass.h.v
        key(kVK_ANSI_Y, .command, "y")
        await settle()
        check("⌘Y leaves history, back to the row", model.mode == .row && rows == 1 && !content.topBar.pill.isHidden && !content.topBar.history.selected)
        noOvershoot("history exit", from: hHist, to: Double(grid.height(rows: 1)))
        // Card motion: the sliding ring, pop and dip, remove, insert, thumbnail, copy, crispness.
        await cardMotionChecks { check($0, $1, $2) }
        key(kVK_ANSI_Y, .command, "y"); await settle()
        key(kVK_Escape); await settle()
        check("Esc in history closes the panel", !isOpen)
        pasteInterceptor = nil
        glass.h.probe = nil

        // Panel-level motion: rise, interruption, exit after a paste, history, toast (Diagnostics.swift).
        await runPanelMotionChecks { check($0, $1, $2) }

        // Settings apply live: height, glass, card buttons, pop, selection, tilt, drag-out, after
        // a drop, entrance, Reduce Motion, slow motion, screen, appearance (SelfTestPreferences.swift).
        await preferencesChecks { check($0, $1, $2) }

        debugLog("self-test done: \(r.passed) passed, \(r.failed) failed")
        showToast(on: screen)
        debugLog("toast shown at \(toast.frame) on visible \(screen?.visibleFrame ?? .zero)")
        // Unattended checks: the exit code is the verdict.
        DemoExtras.cleanUp()
        DragPasteboard.cleanUp()
        exit(r.failed == 0 ? 0 : 1)
    }

    /// `--scene NAME`: holds the panel in one state for a screenshot.
    func showScene(_ name: String) async {
        func wait(_ ms: Int) async { try? await Task.sleep(for: .milliseconds(ms)) }
        var clock = ProcessInfo.processInfo.systemUptime
        func mouse(_ type: NSEvent.EventType, _ p: NSPoint) {
            clock += 0.016
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: clock,
                                          windowNumber: panel.windowNumber, context: nil, eventNumber: 0,
                                          clickCount: 1, pressure: 1) {
                panel.sendEvent(e)
            }
        }
        func cardPoint(_ index: Int, dx: CGFloat = 0, dy: CGFloat = 0) -> NSPoint {
            let s = screenRect(ofContent: board.restingRect(model.clips[index].id) ?? .zero)
            return panel.convertPoint(fromScreen: NSPoint(x: s.midX + dx, y: s.midY + dy))
        }
        await wait(300)
        let grid = model.geometry.grid
        let f = surface.frame
        switch name {
        case "pill-hover":
            content.topBar.pill.setLook(.hover)
        case "pill-press":
            content.topBar.pill.setLook(.pressed)
        case "pill-limit":
            let p = NSPoint(x: f.midX, y: f.maxY - 12)
            mouse(.leftMouseDown, p)
            let up = CGFloat(grid.maxHeight - grid.minHeight) + 140
            for i in 1...20 { mouse(.leftMouseDragged, NSPoint(x: p.x, y: p.y + up * CGFloat(i) / 20)); await wait(16) }
        case "grid3":
            stepRows(1); await wait(400); stepRows(1)
        case "preview-text", "preview-select", "preview-long", "preview-image":
            // The preview modal, for screenshots: a short text, a selection with the copy
            // checkmark, the long text or an image (add --slow-motion 10 to catch the grow).
            let wantImage = name == "preview-image"
            let pick = model.clips.firstIndex { c in
                guard !model.missing.contains(c.id) else { return false }
                if wantImage { return c.kind == .image }
                let n = c.plainText?.count ?? 0
                return c.kind == .text && (name == "preview-long" ? n > 1500 : n > 60 && n < 600)
            } ?? 0
            select(model.clips[pick].id); await wait(300)
            showPreview(model.clips[pick].id)
            await wait(500)
            if name == "preview-select", let tv = preview.textView {
                tv.setSelectedRange(NSRange(location: 0, length: min(48, (tv.string as NSString).length)))
                preview.model.mark = .done
                preview.model.hovered = .copy
                await wait(300)
            }
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "--shot"), args.indices.contains(i + 1) { preview.snapshot(to: args[i + 1]) }
            debugLog("scene \(name) ready: modal \(preview.modalScreenRect)")
        case "history":
            toggleHistory()
        case "measure":
            await runMeasureScene()
        case "reopen":
            for _ in 0..<3 {
                close(); await wait(300)
                open(); await wait(300)
            }
        case "drag", "strip":
            let a = cardPoint(1)
            mouse(.leftMouseDown, a)
            let dy: CGFloat = name == "strip" ? CGFloat(grid.cardHeight) + 80 : 10
            for i in 1...16 {
                let k = CGFloat(i) / 16
                mouse(.leftMouseDragged, NSPoint(x: a.x + CGFloat(grid.pitchX) * 1.6 * k, y: a.y + dy * k))
                await wait(16)
            }
        default:
            if !(await showCardScene(name)) { debugLog("unknown scene \(name)") }
        }
        await wait(700)
        debugLog("scene \(name) ready: glass \(glassScreenRect), rows \(rows), mode \(model.mode), strip \(strip), drag \(drag != nil)")
    }
}
