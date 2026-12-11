import AppKit
import Foundation
@testable import LibraryStore
import SwiftUI
import Testing

@testable import UurtjeFactuurtje

@MainActor struct EntryCommentTests {
    private func addEntry(
        _ track: TrackPresentation, _ task: UUID, _ start: Int64, _ end: Int64, comment: String
    ) async throws -> UUID {
        let id = UUID()
        let preview = try CorrectionPlanner.preview(
            .add(id: id, taskID: task, startAt: start, endAt: end), comment: comment,
            in: #require(track.workspace.snapshot))
        _ = try await track.workspace.enqueueCorrection(.apply(preview)).value
        return id
    }

    private func save(_ form: CorrectionForm, _ track: TrackPresentation) async throws {
        try form.review(in: #require(track.workspace.snapshot))
        _ = try await track.workspace.enqueueCorrection(.apply(#require(form.preview))).value
    }

    @Test func theFormAddsShowsAndChangesComments() async throws {
        try await withTrack { track, _ in
            let owner = try await task(track, project: project(track))
            let added = try CorrectionForm(
                route: CorrectionRoute(id: UUID(), mode: .add(taskID: owner)),
                snapshot: #require(track.workspace.snapshot), now: Date())
            #expect(added.comment.isEmpty)
            added.comment = "Fixed the export\n\nCSV only for now.\n"
            try await save(added, track)
            let entry = try #require(track.workspace.snapshot?.entries.first)
            #expect(entry.comment == "Fixed the export\n\nCSV only for now.")

            // Only the comment changes: still a change worth saving.
            let edited = try CorrectionForm(
                route: CorrectionRoute(id: UUID(), mode: .edit(entryID: entry.id)),
                snapshot: #require(track.workspace.snapshot), now: Date())
            #expect(edited.comment == entry.comment)
            edited.comment = "Fixed the export"
            try await save(edited, track)
            let saved = try #require(track.workspace.snapshot?.entries.first)
            #expect(saved.comment == "Fixed the export" && saved.startAt == entry.startAt)
        }
    }

    @Test func reportsCarryTheComment() async throws {
        try await withTrack { track, _ in
            let owner = try await task(track, project: project(track))
            // Wednesday 2024-01-03, 10:00 to 12:00 UTC
            _ = try await addEntry(track, owner, 1_704_276_000, 1_704_283_200, comment: "Planning\nwith Jan")
            let reports = ReportsPresentation(track: track)
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = try #require(TimeZone(identifier: "UTC"))
            reports.weekAnchor = 1_704_067_200
            reports.refresh(now: 1_704_067_200, calendar: utc)
            #expect(reports.weekDayBlocks.flatMap { $0 }.map(\.comment) == ["Planning\nwith Jan"])
            reports.mode = .project
            reports.refresh(now: 1_704_300_000, calendar: utc)
            #expect(reports.timesheetRows.map(\.entry.comment) == ["Planning\nwith Jan"])
            #expect(reports.timesheetRows.map(\.commentFirstLine) == ["Planning"])
        }
    }

    @Test func returnStartsANewLineInTheCommentAndTabMovesOn() async throws {
        try await withTrack { track, _ in
            let owner = try await task(track, project: project(track))
            let route = CorrectionRoute(id: UUID(), mode: .add(taskID: owner))
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 480), styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: CorrectionSheet(presentation: track, route: route, token: UUID()))
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(500))
            let content = try #require(window.contentView)
            let editor = try #require(textViews(in: content).first)
            #expect(window.makeFirstResponder(editor))

            @MainActor func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) async throws {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: characters, charactersIgnoringModifiers: characters,
                        isARepeat: false, keyCode: code)
                    window.sendEvent(try #require(event))
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            try await key("a", code: 0)
            try await key("\r", code: 36)
            try await key("b", code: 11)
            #expect(editor.string == "a\nb")
            #expect(track.workspace.snapshot?.entries.isEmpty == true && !track.acceptedWork)
            try await key("\t", code: 48)
            #expect(editor.string == "a\nb" && window.firstResponder !== editor)
            #expect(window.makeFirstResponder(editor))
            try await key("\u{19}", code: 48, flags: .shift)
            #expect(editor.string == "a\nb" && window.firstResponder !== editor)
        }
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
    }
}
