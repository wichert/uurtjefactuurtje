import Foundation
import Testing

@testable import LibraryStore
@testable import UurtjeFactuurtje

@Suite @MainActor struct EditorDateTests {
    private static let day: Int64 = 86_400

    private func zone(_ identifier: String) throws -> TimeZone {
        try #require(TimeZone(identifier: identifier))
    }

    /// An instant at a local wall-clock time.
    private func at(
        _ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0, _ second: Int = 0,
        in zone: TimeZone
    ) throws -> Int64 {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let date = try #require(
            calendar.date(
                from: DateComponents(
                    year: year, month: month, day: day, hour: hour, minute: minute, second: second)))
        return Int64(date.timeIntervalSince1970)
    }

    private func addEntry(_ track: TrackPresentation, _ task: UUID, _ start: Int64, _ end: Int64) async throws -> UUID {
        let id = UUID()
        let preview = try CorrectionPlanner.preview(
            .add(id: id, taskID: task, startAt: start, endAt: end), in: #require(track.workspace.snapshot))
        _ = try await track.workspace.enqueueCorrection(.apply(preview)).value
        return id
    }

    private func editForm(_ track: TrackPresentation, _ id: UUID, _ zone: TimeZone) throws -> CorrectionForm {
        try CorrectionForm(
            route: CorrectionRoute(id: UUID(), mode: .edit(entryID: id)),
            snapshot: #require(track.workspace.snapshot), now: Date(), timeZone: zone)
    }

    /// The value of the date field for a date.
    private func date(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
        try #require(
            CorrectionForm.pickerCalendar.date(
                from: DateComponents(year: year, month: month, day: day, hour: 12)))
    }

    /// Picks a time the way the time fields do: the date stays the same.
    private func picking(_ hour: Int, _ minute: Int = 0, for value: LocalCorrectionTime) throws -> LocalCorrectionTime {
        let calendar = CorrectionForm.pickerCalendar
        var components = calendar.dateComponents([.year, .month, .day], from: CorrectionForm.pickerDate(for: value))
        components.hour = hour
        components.minute = minute
        return CorrectionForm.applyingPickerDate(try #require(calendar.date(from: components)), to: value)
    }

    private func save(_ form: CorrectionForm, _ track: TrackPresentation) async throws {
        try form.review(in: #require(track.workspace.snapshot))
        _ = try await track.workspace.enqueueCorrection(.apply(#require(form.preview))).value
    }

    private func entry(_ track: TrackPresentation, _ id: UUID) throws -> TimeEntry {
        try #require(track.workspace.snapshot?.entries.first { $0.id == id })
    }

    @Test func addingFromTheTimesheetSavesOnTheChosenDate() async throws {
        try await withTrack { track, _ in
            let utc = try zone("UTC")
            let reports = ReportsPresentation(track: track)
            #expect(!reports.canAddTimesheetEntry)
            let projectID = try await project(track)
            #expect(!reports.canAddTimesheetEntry)
            let leaf = try await task(track, project: projectID)
            #expect(reports.canAddTimesheetEntry)

            reports.addTimesheetEntry()
            guard case .correction(let route) = track.sheet, case .add(let preselected) = route.mode else {
                Issue.record("Expected the add sheet")
                return
            }
            #expect(preselected == nil)
            let form = try CorrectionForm(
                route: route, snapshot: #require(track.workspace.snapshot),
                now: Date(timeIntervalSince1970: TimeInterval(at(2025, 6, 20, 15, in: utc))), timeZone: utc)
            form.changeDate(to: try date(2025, 6, 12))
            #expect(throws: (any Error).self) { try form.review(in: #require(track.workspace.snapshot)) }
            form.taskID = leaf
            try await save(form, track)

            let saved = try entry(track, form.entryID)
            #expect(saved.taskID == leaf)
            #expect(try saved.startAt == at(2025, 6, 12, 14, in: utc))
            #expect(try saved.endAt == at(2025, 6, 12, 15, in: utc))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = utc
            reports.refresh(now: try at(2025, 6, 20, 15, in: utc), calendar: calendar)
            #expect(reports.timesheetRows.map(\.id) == [form.entryID])
        }
    }

    @Test func addingFromTheTimesheetPreselectsTheFilteredTaskOnlyIfItCanHoldTime() async throws {
        try await withTrack { track, _ in
            let projectID = try await project(track)
            let parent = try await task(track, project: projectID, name: "Parent")
            let child = try await task(track, project: projectID, parent: parent, name: "Child")
            let reports = ReportsPresentation(track: track)
            for (filter, expected) in [(child, child), (parent, nil)] as [(UUID, UUID?)] {
                reports.selectTaskFilter(filter)
                reports.addTimesheetEntry()
                if case .correction(let route) = track.sheet, case .add(let taskID) = route.mode {
                    #expect(taskID == expected)
                } else {
                    Issue.record("Expected the add sheet")
                }
                track.cancelSheet()
            }
            _ = try await track.workspace.submit(
                .setArchived(id: projectID, archived: true),
                expectedRevision: #require(track.workspace.snapshot).revision)
            #expect(!reports.canAddTimesheetEntry)
        }
    }

    @Test func movingAnEntryToAnotherDateKeepsItsTimesAndCanBeUndone() async throws {
        try await withTrack { track, _ in
            let utc = try zone("UTC")
            let leaf = try await task(track, project: try await project(track))
            // Less than a minute long: dropping the hidden seconds would make it empty.
            let start = try at(2025, 6, 10, 9, 0, 17, in: utc)
            let id = try await addEntry(track, leaf, start, start + 36)
            let form = try editForm(track, id, utc)
            form.changeDate(to: try date(2025, 5, 28))
            try await save(form, track)

            let moved = try entry(track, id)
            #expect(moved.startAt == start - 13 * Self.day)
            #expect(moved.endAt == start - 13 * Self.day + 36)
            #expect(track.workspace.snapshot?.entries.count == 1)
            _ = try await track.workspace.enqueueCorrection(.undo).value
            #expect(try entry(track, id).startAt == start)
        }
    }

    @Test func midnightCrossingFollowsTheDateAndTheTimes() async throws {
        try await withTrack { track, _ in
            let utc = try zone("UTC")
            let leaf = try await task(track, project: try await project(track))
            let id = try await addEntry(
                track, leaf, try at(2025, 6, 10, 23, in: utc), try at(2025, 6, 11, 1, in: utc))
            let form = try editForm(track, id, utc)
            #expect(form.endDayOffset == 1)
            form.changeDate(to: try date(2025, 6, 30))
            #expect(try form.end.resolve(calendar: form.calendar) == at(2025, 7, 1, 1, in: utc))
            form.changeEnd(to: try picking(1, 30, for: form.end))
            form.changeDate(to: try date(2025, 6, 5))
            #expect(form.endDayOffset == 1)
            try await save(form, track)
            #expect(try entry(track, id).startAt == at(2025, 6, 5, 23, in: utc))
            #expect(try entry(track, id).endAt == at(2025, 6, 6, 1, 30, in: utc))

            // The end is on the start date unless its time is earlier than the start time.
            let times = try editForm(track, id, utc)
            times.changeEnd(to: try picking(23, 45, for: times.end))
            #expect(times.endDayOffset == 0)
            times.changeEnd(to: try picking(0, for: times.end))
            #expect(times.endDayOffset == 1)
            times.changeEnd(to: try picking(21, for: times.end))
            #expect(times.endDayOffset == 1)
            times.changeStart(to: try picking(20, for: times.start))
            #expect(times.endDayOffset == 0)
            times.changeEnd(to: try picking(20, for: times.end))
            #expect(times.endDayOffset == 0)
            #expect(throws: (any Error).self) { try times.review(in: #require(track.workspace.snapshot)) }
            times.changeEnd(to: try picking(21, for: times.end))
            try await save(times, track)
            #expect(try entry(track, id).startAt == at(2025, 6, 5, 20, in: utc))
            #expect(try entry(track, id).endAt == at(2025, 6, 5, 21, in: utc))
        }
    }

    @Test func entriesLongerThanADayKeepTheirLengthUntilTheEndTimeChanges() async throws {
        try await withTrack { track, _ in
            let utc = try zone("UTC")
            let leaf = try await task(track, project: try await project(track))
            let id = try await addEntry(
                track, leaf, try at(2025, 6, 10, 9, in: utc), try at(2025, 6, 12, 10, in: utc))
            let form = try editForm(track, id, utc)
            form.changeDate(to: try date(2025, 6, 9))
            form.changeStart(to: try picking(9, 30, for: form.start))
            #expect(form.endDayOffset == 2)
            form.changeStart(to: try picking(11, for: form.start))
            #expect(form.endDayOffset == 3)
            form.changeStart(to: try picking(9, for: form.start))
            #expect(form.endDayOffset == 2)
            form.changeEnd(to: try picking(17, for: form.end))
            try await save(form, track)
            #expect(try entry(track, id).startAt == at(2025, 6, 9, 9, in: utc))
            #expect(try entry(track, id).endAt == at(2025, 6, 9, 17, in: utc))
        }
    }

    @Test func movingAcrossDaylightSavingKeepsLocalTimesAndRequiresExplicitChoices() async throws {
        try await withTrack { track, _ in
            let amsterdam = try zone("Europe/Amsterdam")
            let leaf = try await task(track, project: try await project(track))
            let start = try at(2025, 10, 20, 2, 30, in: amsterdam)
            let end = try at(2025, 10, 20, 5, in: amsterdam)
            let id = try await addEntry(track, leaf, start, end)

            // 02:30 does not exist on 30 March 2025.
            let gap = try editForm(track, id, amsterdam)
            gap.changeDate(to: try date(2025, 3, 30))
            #expect(CorrectionClock.resolve(gap.start.components, calendar: gap.calendar) == .nonexistent)
            #expect(throws: CorrectionError.invalidInterval) {
                try gap.review(in: #require(track.workspace.snapshot))
            }

            // 02:30 occurs twice on 26 October 2025.
            let repeated = try editForm(track, id, amsterdam)
            repeated.changeDate(to: try date(2025, 10, 26))
            #expect(throws: CorrectionError.invalidInterval) {
                try repeated.review(in: #require(track.workspace.snapshot))
            }
            guard
                case .ambiguous(let earlier, _, _, _) = CorrectionClock.resolve(
                    repeated.start.components, calendar: repeated.calendar)
            else {
                Issue.record("Expected a repeated local time")
                return
            }
            repeated.changeStart(
                to: CorrectionForm.choosingOccurrence(
                    earlier, for: repeated.start, calendar: repeated.calendar))
            try await save(repeated, track)
            #expect(try entry(track, id).startAt == earlier)
            #expect(try entry(track, id).endAt == at(2025, 10, 26, 5, in: amsterdam))
            #expect(try #require(entry(track, id).endAt) - earlier == 12_600)

            // Moving away from the repeated hour needs no choice anymore.
            let back = try editForm(track, id, amsterdam)
            back.changeDate(to: try date(2025, 10, 20))
            try await save(back, track)
            #expect(try entry(track, id).startAt == start)
            #expect(try entry(track, id).endAt == end)
        }
    }

    @Test func movedEntriesStillFollowTheExistingRules() async throws {
        try await withTrack { track, _ in
            let utc = try zone("UTC")
            let clock = NativeClock()
            clock.set(try at(2025, 6, 20, 12, in: utc))
            track.workspace.configureTimer(clock: { clock.read() })
            let leaf = try await task(track, project: try await project(track))
            let other = try await addEntry(
                track, leaf, try at(2025, 6, 12, 9, in: utc), try at(2025, 6, 12, 11, in: utc))
            let id = try await addEntry(
                track, leaf, try at(2025, 6, 13, 10, in: utc), try at(2025, 6, 13, 12, in: utc))

            let future = try editForm(track, id, utc)
            future.changeDate(to: try date(2025, 6, 21))
            let before = try #require(track.workspace.snapshot)
            try future.review(in: before)
            let preview = try #require(future.preview)
            await #expect(throws: (any Error).self) {
                _ = try await track.workspace.enqueueCorrection(.apply(preview)).value
            }
            #expect(track.workspace.snapshot?.entries == before.entries)

            // Moved onto 12 June, 10:00–12:00 takes priority over 09:00–11:00.
            let overlapping = try editForm(track, id, utc)
            overlapping.changeDate(to: try date(2025, 6, 12))
            try await save(overlapping, track)
            #expect(try entry(track, id).startAt == at(2025, 6, 12, 10, in: utc))
            #expect(try entry(track, other).endAt == at(2025, 6, 12, 10, in: utc))
        }
    }
}
