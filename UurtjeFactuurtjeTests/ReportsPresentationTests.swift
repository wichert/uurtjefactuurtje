import AppKit
import Foundation
@testable import LibraryStore
import SwiftUI
import Testing

@testable import UurtjeFactuurtje

@MainActor private func withReports(
    _ body: (WorkspaceModel, TrackPresentation, ReportsPresentation) async throws -> Void
) async throws {
    try await withTrack { track, _ in
        try await body(track.workspace, track, ReportsPresentation(track: track))
    }
}

@MainActor struct ReportsPresentationTests {
    private func addProject(
        _ workspace: WorkspaceModel, _ name: String, currency: String = "EUR"
    ) async throws -> UUID {
        let id = UUID()
        let snapshot = try #require(workspace.snapshot)
        _ = try await workspace.submit(
            .createProject(id: id, name: name, rate: 60, currency: currency),
            expectedRevision: snapshot.revision)
        return id
    }

    private func addTask(_ workspace: WorkspaceModel, projectID: UUID, name: String) async throws -> UUID {
        let id = UUID()
        let snapshot = try #require(workspace.snapshot)
        _ = try await workspace.submit(
            .createTask(id: id, projectID: projectID, parentID: nil, name: name),
            expectedRevision: snapshot.revision)
        return id
    }

    private func calendar(_ zone: String) -> Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: zone)!
        return value
    }

    @Test func testWeekDrilldownBackAndIndependentState() async throws {
        try await withReports { workspace, _, reports in
            let project = try await addProject(workspace, "Alpha")
            let task = try await addTask(workspace, projectID: project, name: "Task")
            let now: Int64 = 1_710_000_000
            let cal = calendar("Europe/Amsterdam")
            reports.weekAnchor = now
            reports.includeArchived = true
            reports.refresh(now: now, calendar: cal)
            let week = try #require(reports.week)
            #expect(week.days.count == 7)
            #expect(week.days.allSatisfy { ($0.projects[project]?.totalSeconds ?? 0) == 0 })
            let day = week.days[0]
            reports.openDay(projectID: project, day: day)
            #expect(reports.selectedProjectID == project)
            let dayStart = try #require(day.bounds?.start)
            #expect(reports.period == .day(containing: dayStart))
            reports.expandedTaskIDs.insert(task)
            reports.selectedLeafID = task
            reports.period = .thisWeek
            reports.refresh(now: now, calendar: cal)
            #expect(reports.selectedLeafID == task)
            #expect(reports.expandedTaskIDs.contains(task))
            reports.backToWeek()
            #expect(reports.weekAnchor == now)
            #expect(reports.includeArchived)
            #expect(reports.mode == .week)
        }
    }

    @Test func testCalendarPreferenceAndZoneRefreshWithoutWrites() async throws {
        try await withReports { workspace, _, reports in
            _ = try await addProject(workspace, "Alpha")
            let revision = try #require(workspace.snapshot).revision
            let now: Int64 = 1_711_849_200
            try await workspace.setFirstWeekday(2)
            reports.refresh(now: now, calendar: calendar("Europe/Amsterdam"))
            let monday = try #require(reports.week)
            #expect(monday.days.count == 7)
            #expect(monday.timeZoneIdentifier == "Europe/Amsterdam")
            try await workspace.setFirstWeekday(1)
            reports.refresh(now: now, calendar: calendar("Europe/Amsterdam"))
            let sunday = try #require(reports.week)
            #expect(monday.bounds.start != sunday.bounds.start)
            reports.refresh(now: now, calendar: calendar("Pacific/Apia"))
            #expect(reports.week?.timeZoneIdentifier == "Pacific/Apia")
            #expect(workspace.snapshot?.revision == revision)
        }
    }

    @Test func testArchiveSwitchAndSharedRoutes() async throws {
        try await withReports { workspace, track, reports in
            let first = try await addProject(workspace, "Alpha")
            let second = try await addProject(workspace, "Beta")
            let task = try await addTask(workspace, projectID: first, name: "Leaf")
            reports.openProject(first)
            reports.period = .thisMonth
            reports.expandedTaskIDs.insert(task)
            reports.selectedLeafID = task
            reports.openProject(second)
            #expect(reports.period == .allTime)
            #expect(reports.expandedTaskIDs.isEmpty)
            #expect(reports.selectedLeafID == nil)
            _ = try await workspace.submit(
                .setArchived(id: second, archived: true),
                expectedRevision: try #require(workspace.snapshot).revision)
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            #expect(reports.selectedProjectID == second)
            reports.openProject(first)
            reports.addTime(taskID: task)
            let sheet = try #require(track.sheet?.id)
            reports.restoreProject(first)
            #expect(track.sheet?.id == sheet, "Restore must not replace an existing draft")
        }
    }

    @Test func testExactCurrencyAndDuration() throws {
        let locale = Locale(identifier: "en_US_POSIX")
        let project = Project(id: UUID(), name: "P", hourlyRate: 1, currencyCode: "JPY")
        let yen = try ReportProjection.amount(seconds: 3600, project: project)
        #expect(ReportFormatting.amount(yen, locale: locale) == "JPY 1")
        #expect(ReportFormatting.duration(seconds: 3661) == "01:01")
        let kwd = Project(id: UUID(), name: "P", hourlyRate: 1, currencyCode: "KWD")
        #expect(
            ReportFormatting.amount(try ReportProjection.amount(seconds: 3600, project: kwd), locale: locale)
                == "KWD 1.000")
        let huge = Project(
            id: UUID(), name: "P", hourlyRate: Decimal(string: "1000000000000000000000000000000000000")!,
            currencyCode: "EUR")
        let amount = try ReportProjection.amount(seconds: Int64.max, project: huge)
        #expect(
            ReportFormatting.amount(amount, locale: locale)
                == "EUR 2562047788015215501944444444444444444444444444444444.44")
    }

    @Test func testClippedRowKeepsOriginalEntryAndPeriodBudgetSeparation() async throws {
        try await withReports { workspace, track, reports in
            let project = try await addProject(workspace, "Alpha")
            let task = try await addTask(workspace, projectID: project, name: "Leaf")
            let id = UUID()
            let start: Int64 = 1_704_063_000
            let end: Int64 = 1_704_070_200
            let preview = try CorrectionPlanner.preview(
                .add(id: id, taskID: task, startAt: start, endAt: end),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview)).value
            reports.openProject(project)
            reports.period = .day(containing: 1_704_067_200)
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            let report = try #require(reports.project)
            let row = try #require(report.entriesByLeaf[task]?.first)
            #expect(row.entry.id == id)
            #expect(row.entry.startAt == start)
            #expect(row.entry.endAt == end)
            #expect(row.seconds < end - start)
            #expect(report.lifetimeUsage[task] == Decimal(end - start))
            #expect(report.taskTotals[task]?.totalSeconds == row.seconds)
            reports.addTime(taskID: task)
            let existingSheet = try #require(track.sheet?.id)
            reports.editEntry(row)
            #expect(track.sheet?.id == existingSheet, "Edit must not replace an existing draft")
            track.cancelSheet()
            reports.editEntry(row)
            #expect(reports.selectedEntryID == id)
            if case .correction(let route) = track.sheet {
                if case .edit(let entryID) = route.mode {
                    #expect(entryID == id)
                } else {
                    Issue.record("Expected edit route")
                }
            } else {
                Issue.record("Expected correction sheet")
            }
        }
    }

    @Test func testSkippedCivilDayCannotDrillDown() async throws {
        try await withReports { workspace, _, reports in
            let project = try await addProject(workspace, "Apia")
            var cal = calendar("Pacific/Apia")
            cal.firstWeekday = 2
            let date = try #require(cal.date(from: DateComponents(year: 2011, month: 12, day: 29, hour: 12)))
            reports.refresh(now: Int64(date.timeIntervalSince1970), calendar: cal)
            let week = try #require(reports.week)
            let skipped = try #require(week.days.first(where: { $0.bounds == nil }))
            reports.openDay(projectID: project, day: skipped)
            #expect(reports.mode == .week)
            #expect(reports.selectedProjectID == nil)
        }
    }

    @Test func testInvalidCustomPeriodClearsProjection() async throws {
        try await withReports { workspace, _, reports in
            let id = try await addProject(workspace, "Alpha")
            reports.openProject(id)
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            #expect(reports.project != nil)
            reports.applyCustom(
                first: DateComponents(year: 2024, month: 2, day: 31),
                last: DateComponents(year: 2024, month: 3, day: 2))
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            #expect(reports.project == nil)
            #expect(reports.error != nil)
        }
    }

    @Test func testDSTWeekAndLiveRefreshDoNotWrite() async throws {
        try await withReports { workspace, _, reports in
            let project = try await addProject(workspace, "Clock")
            let task = try await addTask(workspace, projectID: project, name: "Timer")
            _ = try await workspace.enqueueTimer(.start(taskID: task)).value
            let revision = try #require(workspace.snapshot).revision
            reports.refresh(now: 1_711_849_200, calendar: calendar("Europe/Amsterdam"))
            let week = try #require(reports.week)
            #expect(week.days.count == 7)
            #expect(week.days.compactMap(\.bounds).contains { $0.end - $0.start == 23 * 3600 })
            let label = reports.openLabel(entryID: workspace.snapshot?.activeTimer?.entryID)
            #expect(label.contains("Provisional"))
            reports.refresh(now: 1_711_849_201, calendar: calendar("Europe/Amsterdam"))
            #expect(workspace.snapshot?.revision == revision)
            #expect(reports.openLabel(entryID: UUID()).contains("saved checkpoint"))
        }
    }

    @Test func testDuplicateNamesAndZeroCellDrilldown() async throws {
        try await withReports { workspace, _, reports in
            let first = try await addProject(workspace, "Identical")
            let second = try await addProject(workspace, "Identical")
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            let week = try #require(reports.week)
            #expect(Set(week.projects.map(\.id)) == Set([first, second]))
            let day = week.days[0]
            #expect(day.projects[second]?.totalSeconds ?? 0 == 0)
            reports.openDay(projectID: second, day: day)
            #expect(reports.selectedProjectID == second)
            let dayStart = try #require(day.bounds?.start)
            #expect(reports.period == .day(containing: dayStart))
        }
    }

    @Test func testUnavailableClearsResults() async throws {
        try await withReports { workspace, _, reports in
            _ = try await addProject(workspace, "Alpha")
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            #expect(reports.week != nil)
            try await workspace.close()
            reports.refresh(now: 1_710_000_000, calendar: calendar("UTC"))
            #expect(reports.week == nil)
            #expect(reports.error != nil)
        }
    }
}

extension ReportsPresentationTests {
    @Test func compactBudgetHoursAreLocalizedAndMarkRounding() {
        let englishLocale = Locale(identifier: "en_US_POSIX")
        let dutchLocale = Locale(identifier: "nl_NL")
        #expect(ReportFormatting.budgetHours(seconds: 0, locale: englishLocale) == "0 h")
        #expect(ReportFormatting.budgetHours(seconds: 1, locale: englishLocale) == "<0.01 h")
        #expect(ReportFormatting.budgetHours(seconds: 18, locale: englishLocale) == "≈0.01 h")
        #expect(ReportFormatting.budgetHours(seconds: 36, locale: englishLocale) == "0.01 h")
        #expect(ReportFormatting.budgetHours(seconds: 3599, locale: englishLocale) == "≈1 h")
        #expect(ReportFormatting.budgetHours(seconds: 3600, locale: englishLocale) == "1 h")
        #expect(ReportFormatting.budgetHours(seconds: 3601, locale: englishLocale) == "≈1 h")
        #expect(ReportFormatting.budgetHours(seconds: 4500, locale: dutchLocale) == "1,25 h")
        #expect(ReportFormatting.budgetHours(seconds: 1, locale: dutchLocale) == "<0,01 h")
        #expect(ReportFormatting.duration(seconds: 3661) == "01:01")
    }

    @Test func compactBudgetStatesUseExactSecondsNotRoundedHours() {
        let locale = Locale(identifier: "en_US_POSIX")
        #expect(ReportFormatting.budgetBalance(used: 3599, budget: 60, locale: locale) == "<0.01 h remaining")
        #expect(ReportFormatting.budgetBalance(used: 3600, budget: 60, locale: locale) == "Budget reached")
        #expect(ReportFormatting.budgetBalance(used: 3601, budget: 60, locale: locale) == "<0.01 h overrun")
        for (used, band) in [
            (Decimal(2879), WarningThreshold.none), (2880, .eighty), (3599, .eighty),
            (
                3600,
                .hundred
            ), (3601, .hundred)
        ] {
            #expect(BudgetRules.band(used: used, budget: 60) == band)
        }
        let max = Decimal(Int64.max)
        #expect(ReportFormatting.budgetHours(seconds: max, locale: locale) == "≈2562047788015215.5 h")
        #expect(ReportFormatting.budgetHours(seconds: max * 2, locale: locale) == "≈5124095576030431 h")
        #expect(ReportFormatting.budgetBalance(used: max * 60 + 1, budget: .max, locale: locale) == "<0.01 h overrun")
        #expect(ReportFormatting.budgetBalance(used: max * 60 - 1, budget: .max, locale: locale) == "<0.01 h remaining")
        let expected = "Allocated ≈307445734561825860.23 h / ≈153722867280912930.12 h; " +
            "≈153722867280912930.12 h overallocated"
        #expect(ReportFormatting.budgetAllocation(allocated: max * 2, budget: .max, locale: locale) == expected)
    }

    @Test func compactAllocationsKeepNearestFrontierAndLargeDecimalTotals() throws {
        let projectID = UUID()
        let root = UUID()
        let bridge = UUID()
        let child = UUID()
        let grandchild = UUID()
        let sibling = UUID()
        func snapshot(_ limit: Int64, _ first: Int64, _ second: Int64) -> LibrarySnapshot {
            LibrarySnapshot(
                schemaVersion: 4, revision: 0,
                projects: [Project(id: projectID, name: "Client", hourlyRate: 60, currencyCode: "EUR")],
                tasks: [
                    TaskRecord(id: root, projectID: projectID, name: "Root", budgetMinutes: limit),
                    TaskRecord(id: bridge, projectID: projectID, parentTaskID: root, name: "Bridge"),
                    TaskRecord(
                        id: child, projectID: projectID, parentTaskID: bridge, name: "Child", budgetMinutes: first),
                    TaskRecord(
                        id: grandchild, projectID: projectID, parentTaskID: child,
                        name: "Grandchild", budgetMinutes: 1),
                    TaskRecord(
                        id: sibling, projectID: projectID, parentTaskID: root, name: "Sibling", budgetMinutes: second)
                ], entries: [], activeTimer: nil, pendingSleepInterval: nil)
        }
        let locale = Locale(identifier: "en_US_POSIX")
        let exact = try BudgetRules.allocations(in: snapshot(60, 30, 30))
        let allocation = try #require(exact.first { $0.owner == .task(root) })
        #expect(allocation.allocatedMinutes == 60, "Do not double-count the grandchild through its budgeted parent")
        #expect(
            ReportFormatting.budgetAllocation(
                allocated: allocation.allocatedMinutes,
                budget: allocation.limitMinutes, locale: locale)
                == "Allocated 1 h / 1 h; 0 h unallocated")
        let nearly = try BudgetRules.allocations(in: snapshot(60, 30, 29))
        let near = try #require(nearly.first { $0.owner == .task(root) })
        #expect(
            ReportFormatting.budgetAllocation(
                allocated: near.allocatedMinutes, budget: near.limitMinutes,
                locale: locale)
                == "Allocated ≈0.98 h / 1 h; ≈0.02 h unallocated")
        let excessive = snapshot(.max, .max, .max)
        let huge = try #require(try BudgetRules.allocations(in: excessive).first { $0.owner == .task(root) })
        #expect(huge.allocatedMinutes == Decimal(Int64.max) * 2)
        #expect(SnapshotValidator.violations(in: excessive).contains { $0.code == .allocation && $0.recordID == root })
        #expect(
            ReportFormatting.budgetAllocation(
                allocated: huge.allocatedMinutes, budget: huge.limitMinutes, locale: locale
            ).hasSuffix("overallocated"))
    }

    @Test func budgetDisplayDoesNotChangeMixedCurrencyReportsOrWrite() async throws {
        try await withReports { workspace, _, reports in
            let euro = try await addProject(workspace, "Euro", currency: "EUR")
            let yen = try await addProject(workspace, "Yen", currency: "JPY")
            let euroTask = try await addTask(workspace, projectID: euro, name: "Euro work")
            let yenTask = try await addTask(workspace, projectID: yen, name: "Yen work")
            for (taskID, start, end) in [
                (euroTask, Int64(1_704_067_200), Int64(1_704_070_800)),
                (yenTask, Int64(1_704_070_800), Int64(1_704_074_400))
            ] {
                let preview = try CorrectionPlanner.preview(
                    .add(
                        id: UUID(), taskID: taskID, startAt: start,
                        endAt: end),
                    in: #require(workspace.snapshot))
                _ = try await workspace.enqueueCorrection(.apply(preview)).value
                _ = try await workspace.submit(
                    .editTask(id: taskID, name: taskID == euroTask ? "Euro work" : "Yen work", budgetMinutes: 60),
                    expectedRevision: try #require(workspace.snapshot).revision)
            }
            let before = try #require(workspace.snapshot)
            let warnings = workspace.budgetWarnings.map(\.id)
            let locale = Locale(identifier: "en_US_POSIX")
            reports.refresh(now: 1_704_110_400, calendar: calendar("UTC"))
            let weekBefore = try #require(reports.week)
            let amountsBefore = reports.weeklyAmounts
            #expect(
                Set(amountsBefore.map { ReportFormatting.amount($0, locale: locale) }) == Set(["EUR 60.00", "JPY 60"]))
            for allocation in try BudgetRules.allocations(in: before) {
                let used = try workspace.budgetUsage()[allocation.owner.id] ?? 0
                _ = ReportFormatting.budgetHours(seconds: used, locale: locale)
                _ = ReportFormatting.budgetBalance(used: used, budget: allocation.limitMinutes, locale: locale)
                _ = ReportFormatting.budgetAllocation(
                    allocated: allocation.allocatedMinutes,
                    budget: allocation.limitMinutes, locale: locale)
            }
            for (projectID, expected) in [(euro, "EUR 60.00"), (yen, "JPY 60")] {
                reports.openProject(projectID)
                reports.refresh(now: 1_704_110_400, calendar: calendar("UTC"))
                let report = try #require(reports.project)
                #expect(report.total.totalSeconds == 3600)
                let amount = try #require(reports.projectAmount)
                #expect(ReportFormatting.amount(amount, locale: locale) == expected)
            }
            reports.backToWeek()
            reports.refresh(now: 1_704_110_400, calendar: calendar("UTC"))
            #expect(reports.week == weekBefore)
            #expect(reports.weeklyAmounts == amountsBefore)
            #expect(workspace.snapshot == before)
            #expect(workspace.budgetWarnings.map(\.id) == warnings)
        }
    }

    @Test func summaryWeekTimelineYAxisBoundsAndProjectFilter() async throws {
        try await withReports { workspace, _, reports in
            let alpha = try await addProject(workspace, "Alpha")
            let beta = try await addProject(workspace, "Beta")
            let alphaTask = try await addTask(workspace, projectID: alpha, name: "Design")
            let betaTask = try await addTask(workspace, projectID: beta, name: "Build")
            var cal = calendar("UTC")
            cal.firstWeekday = 2

            // Monday 2024-01-01 10:00 to 12:00 UTC -> within 09:00..17:00
            let mon10 = Int64(1_704_103_200)
            let mon12 = Int64(1_704_110_400)
            let preview1 = try CorrectionPlanner.preview(
                .add(id: UUID(), taskID: alphaTask, startAt: mon10, endAt: mon12),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview1)).value

            reports.refresh(now: mon10, calendar: cal)
            #expect(reports.weekPlotHourRange == 9...17)
            #expect(reports.weekTotalSeconds == 7200)
            #expect(reports.weekDayBlocks[0].count == 1)

            // Tuesday 2024-01-02 07:30 to 19:15 UTC -> expands Y-axis to 7...20
            let tue0730 = Int64(1_704_180_600)
            let tue1915 = Int64(1_704_222_900)
            let preview2 = try CorrectionPlanner.preview(
                .add(id: UUID(), taskID: betaTask, startAt: tue0730, endAt: tue1915),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview2)).value

            reports.refresh(now: mon10, calendar: cal)
            #expect(reports.weekPlotHourRange == 7...20)
            #expect(reports.weekDayBlocks[1].count == 1)

            // Filter by project Alpha -> only Monday 10:00-12:00 remains, bounds return to 9...17
            reports.selectProjectFilter(alpha)
            reports.refresh(now: mon10, calendar: cal)
            #expect(reports.weekPlotHourRange == 9...17)
            #expect(reports.weekTotalSeconds == 7200)
            #expect(reports.weekDayBlocks[0].count == 1)
            #expect(reports.weekDayBlocks[1].isEmpty)
        }
    }

    @Test func dynamicTaskColorFormulaAndProjectColorSpaces() async throws {
        try await withReports { workspace, _, reports in
            let proj1 = try await addProject(workspace, "Project 1")
            let proj2 = try await addProject(workspace, "Project 2")
            let proj3 = try await addProject(workspace, "Project 3")
            let task1 = try await addTask(workspace, projectID: proj1, name: "T1")
            let task2 = try await addTask(workspace, projectID: proj1, name: "T2")
            let p2Task = try await addTask(workspace, projectID: proj2, name: "Only")
            let p3Task = try await addTask(workspace, projectID: proj3, name: "Only3")

            // Single task in project uses midpoint ratio t = 0.45
            let singleStyle = reports.blockVisualStyle(projectID: proj2, taskID: p2Task)
            let p2Space = ProjectColorSpace.forProjectIndex(1)
            #expect(abs(singleStyle.brightness - p2Space.brightness(at: 0.45)) < 0.0001)
            #expect(singleStyle.accentStyle == .dashed)

            // Two tasks in Project 1 span endpoints t = 0.0 and t = 1.0
            let firstOfTwo = reports.blockVisualStyle(projectID: proj1, taskID: task1)
            let secondOfTwo = reports.blockVisualStyle(projectID: proj1, taskID: task2)
            let p1Space = ProjectColorSpace.forProjectIndex(0)
            #expect(abs(firstOfTwo.brightness - p1Space.brightnessStart) < 0.0001)
            #expect(abs(secondOfTwo.brightness - p1Space.brightnessEnd) < 0.0001)
            #expect(firstOfTwo.accentStyle == .solid)

            // Add 4 more tasks to Project 1 (total N = 6) -> step is 1/5 = 0.2
            var sixTasks = [task1, task2]
            for idx in 3...6 {
                sixTasks.append(try await addTask(workspace, projectID: proj1, name: "T\(idx)"))
            }
            let styles = sixTasks.map { reports.blockVisualStyle(projectID: proj1, taskID: $0) }
            #expect(Set(styles.map { Int(($0.brightness * 1000).rounded()) }).count == 6)

            // Project 3 has doubleBar accent style and distinct hue family
            let p3Style = reports.blockVisualStyle(projectID: proj3, taskID: p3Task)
            #expect(p3Style.accentStyle == .doubleBar)
            #expect(firstOfTwo.projectFamilyIndex != singleStyle.projectFamilyIndex)
            #expect(singleStyle.projectFamilyIndex != p3Style.projectFamilyIndex)
        }
    }

    @Test func archivedProjectsWithTrackedTimeAlwaysShowInReports() async throws {
        try await withReports { workspace, _, reports in
            let archivedID = try await addProject(workspace, "Legacy Client")
            let taskID = try await addTask(workspace, projectID: archivedID, name: "Maintenance")
            let start = Int64(1_704_103_200)
            let end = Int64(1_704_106_800)
            let preview = try CorrectionPlanner.preview(
                .add(id: UUID(), taskID: taskID, startAt: start, endAt: end),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview)).value
            _ = try await workspace.submit(
                .setArchived(id: archivedID, archived: true),
                expectedRevision: try #require(workspace.snapshot).revision)

            reports.includeArchived = false
            reports.refresh(now: start, calendar: calendar("UTC"))
            #expect(reports.visibleProjects.contains { $0.id == archivedID })
            #expect(reports.weekTotalSeconds == 3600)
            #expect(reports.timesheetRows.count == 1)
            #expect(reports.timesheetRows.first?.projectID == archivedID)
        }
    }

    @Test func timesheetOrderingFilteringAndEditRouting() async throws {
        try await withReports { workspace, track, reports in
            let alpha = try await addProject(workspace, "Alpha")
            let beta = try await addProject(workspace, "Beta")
            let parentTask = try await addTask(workspace, projectID: alpha, name: "Parent")
            let childID = UUID()
            _ = try await workspace.submit(
                .createTask(id: childID, projectID: alpha, parentID: parentTask, name: "Child"),
                expectedRevision: try #require(workspace.snapshot).revision)
            let betaTask = try await addTask(workspace, projectID: beta, name: "Other")

            let secondID = UUID()
            let firstID = UUID()
            let preview1 = try CorrectionPlanner.preview(
                .add(id: secondID, taskID: betaTask, startAt: 2_000, endAt: 3_800),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview1)).value
            let preview2 = try CorrectionPlanner.preview(
                .add(id: firstID, taskID: childID, startAt: 1_000, endAt: 1_900),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview2)).value

            reports.refresh(now: 5_000, calendar: calendar("UTC"))
            #expect(reports.timesheetRows.map(\.id) == [secondID, firstID])
            #expect(reports.timesheetRows.last?.taskName == "Parent / Child")

            // Filtering by parent task includes descendant child task entries
            reports.selectTaskFilter(parentTask)
            reports.refresh(now: 5_000, calendar: calendar("UTC"))
            #expect(reports.timesheetRows.map(\.id) == [firstID])

            // Changing project filter to Beta clears incompatible task filter
            reports.selectProjectFilter(beta)
            reports.refresh(now: 5_000, calendar: calendar("UTC"))
            #expect(reports.scopeTaskID == nil)
            #expect(reports.timesheetRows.map(\.id) == [secondID])

            // Edit routing from TimesheetRow
            let row = try #require(reports.timesheetRows.first)
            reports.editTimesheetRow(row)
            if case .correction(let route) = track.sheet, case .edit(let entryID) = route.mode {
                #expect(entryID == secondID)
            } else {
                Issue.record("Expected correction edit sheet for timesheet row")
            }

            // Delete routing from TimesheetRow
            track.cancelSheet()
            reports.deleteTimesheetRow(row)
            if case .correction(let route) = track.sheet, case .delete(let entryID) = route.mode {
                #expect(entryID == secondID)
            } else {
                Issue.record("Expected correction delete sheet for timesheet row")
            }

            // Edit and delete routing from Summary WeekTimeBlock
            track.cancelSheet()
            let weekBlock = try #require(reports.weekDayBlocks.flatMap { $0 }.first)
            let utc = calendar("UTC")
            let locale = Locale(identifier: "nl_NL")
            #expect(weekBlock.timeRangeText(calendar: utc, locale: locale) == "00:33 – 01:03")

            let runningBlock = WeekTimeBlock(
                id: "running",
                entryID: UUID(),
                dayIndex: 0,
                projectID: beta,
                taskID: betaTask,
                projectName: "Beta",
                taskName: "Other",
                startAt: 4_400,
                endAt: 4_700,
                durationSeconds: 300,
                startMinuteOfDay: 73,
                endMinuteOfDay: 78,
                style: weekBlock.style,
                isEditable: false,
                comment: ""
            )
            #expect(runningBlock.timeRangeText(calendar: utc, locale: locale) == "01:13 - running")

            reports.editWeekBlock(weekBlock)
            if case .correction(let route) = track.sheet, case .edit(let entryID) = route.mode {
                #expect(entryID == secondID)
            } else {
                Issue.record("Expected correction edit sheet for week block")
            }

            track.cancelSheet()
            reports.deleteWeekBlock(weekBlock)
            if case .correction(let route) = track.sheet, case .delete(let entryID) = route.mode {
                #expect(entryID == secondID)
                let snapshot = try #require(workspace.snapshot)
                let form = try CorrectionForm(route: route, snapshot: snapshot, now: Date())
                #expect(form.deletion?.entry.id == secondID)
            } else {
                Issue.record("Expected correction delete sheet for week block")
            }
        }
    }

    @Test func timeAndDateFormattingNeverContainsSecondsOrTimezone() {
        var cal = calendar("Europe/Amsterdam")
        cal.firstWeekday = 2
        let locale = Locale(identifier: "nl_NL")
        let instant: Int64 = 1_704_103_845 // 2024-01-01 11:10:45 CET

        let timeText = ReportFormatting.timeOfDay(instant, calendar: cal, locale: locale)
        #expect(timeText.contains("11"))
        #expect(timeText.contains("10"))
        #expect(!timeText.contains("45"))
        #expect(!timeText.contains("CET"))
        #expect(!timeText.contains("GMT"))
        #expect(!timeText.contains("Europe"))

        let dateText = ReportFormatting.date(instant, calendar: cal, locale: locale)
        #expect(!dateText.contains("CET"))
        #expect(!dateText.contains("GMT"))
        #expect(!dateText.contains("11:10"))

        let durationText = ReportFormatting.duration(seconds: 5445)
        #expect(durationText == "01:30")
    }

    @Test func runningTimerRefreshOnlyMutatesActiveDayAndActiveEntryProperties() async throws {
        try await withReports { workspace, _, reports in
            let projectID = try await addProject(workspace, "Client")
            let closedTaskID = try await addTask(workspace, projectID: projectID, name: "Monday Closed")
            let runningTaskID = try await addTask(workspace, projectID: projectID, name: "Tuesday Running")

            // Monday 2024-01-01 10:00..11:00 UTC
            let monStart = Int64(1_704_103_200)
            let monEnd = Int64(1_704_106_800)
            let preview = try CorrectionPlanner.preview(
                .add(id: UUID(), taskID: closedTaskID, startAt: monStart, endAt: monEnd),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview)).value

            // Start active timer on Tuesday 2024-01-02 10:00 UTC
            let tueStart = Int64(1_704_189_600)
            let clock = NativeClock()
            clock.set(tueStart)
            workspace.configureTimer(clock: { clock.read() })
            _ = try await workspace.enqueueTimer(.start(taskID: runningTaskID)).value

            var cal = calendar("UTC")
            cal.firstWeekday = 2

            clock.set(tueStart + 60)
            reports.refresh(now: clock.read(), calendar: cal)

            let flagBox = LockedBox(false)
            withObservationTracking {
                _ = reports.weekDayHeaders
                _ = reports.weekPlotHourRange
                _ = reports.weekProjectLegend
                _ = reports.visibleProjects
                _ = reports.blocksForDay(0)
                _ = reports.totalForDay(0)
            } onChange: {
                flagBox.set(true)
            }

            let activeDayChanged = LockedBox(false)
            withObservationTracking {
                _ = reports.blocksForDay(1)
            } onChange: {
                activeDayChanged.set(true)
            }

            // Advance 14 seconds and checkpoint (simulating periodic 15s checkpoint + tick)
            clock.set(tueStart + 74)
            _ = try await workspace.enqueueTimer(.checkpoint).value
            reports.refresh(now: clock.read(), calendar: cal)

            #expect(!flagBox.get(), "Unchanged days, headers, legend, and Y-axis must not trigger observation")
            #expect(activeDayChanged.get(), "Active day blocks must update when the running timer advances")
        }
    }

    @Test func timelineDragSnapsAndKeepsToTheFreeTimeItStartedIn() {
        func drag(_ anchor: Double, _ current: Double, busy: [Range<Int>] = []) -> Range<Int>? {
            TimelineDrag.range(from: anchor, to: current, within: 540...1020, busy: busy)
        }
        #expect(drag(603, 694) == 600..<690)
        #expect(drag(694, 603) == 600..<690)
        // A short drag still selects one step, in the direction of the drag.
        #expect(drag(601, 604) == 600..<615)
        #expect(drag(604, 601) == 585..<600)
        #expect(drag(1000, 2000) == 1005..<1020)
        #expect(drag(560, -50) == 540..<555)
        // Stops at neighbouring entries, in either direction, and never jumps over one.
        let busy = [720..<780, 607..<660]
        #expect(drag(665, 900, busy: busy) == 660..<720)
        #expect(drag(715, 550, busy: busy) == 660..<720)
        #expect(drag(790, 900, busy: busy) == 795..<900)
        #expect(drag(604, 700, busy: busy) == 600..<607)
        // Starting on taken time uses the nearest free time that was dragged over.
        #expect(drag(730, 900, busy: busy) == 780..<900)
        #expect(drag(725, 770, busy: busy) == nil)
    }

    @Test func draggingInTheSummaryOpensThePrefilledAddSheet() async throws {
        try await withReports { workspace, track, reports in
            let monday = Int64(1_704_067_200)  // 2024-01-01 00:00 UTC
            let now = monday + 2 * 86_400 + 12 * 3600 + 20 * 60 + 5  // Wednesday 12:20:05
            let cal = calendar("UTC")
            reports.weekAnchor = monday
            reports.refresh(now: now, calendar: cal)
            let first = reports.weekDayHeaders.firstIndex { $0.bounds?.start == monday }
            let mon = try #require(first)
            #expect(reports.draggedTime(dayIndex: mon, from: 600, to: 660, now: now) == nil)

            let alpha = try await addProject(workspace, "Alpha")
            let beta = try await addProject(workspace, "Beta")
            let task = try await addTask(workspace, projectID: alpha, name: "Design")
            // Monday 10:00:20 to 11:00:20
            let preview = try CorrectionPlanner.preview(
                .add(id: UUID(), taskID: task, startAt: monday + 36_020, endAt: monday + 39_620),
                in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(preview)).value
            // Entries of a filtered-out project still take up their time.
            reports.selectProjectFilter(beta)
            reports.refresh(now: now, calendar: cal)
            #expect(reports.blocksForDay(mon).isEmpty)
            #expect(reports.draggedTime(dayIndex: mon, from: 545, to: 650, now: now) == 540..<600)
            #expect(reports.draggedTime(dayIndex: mon, from: 670, to: 600, now: now) == 661..<675)

            // Nothing in the future can be selected.
            #expect(reports.draggedTime(dayIndex: mon + 2, from: 600, to: 900, now: now) == 600..<740)
            #expect(reports.draggedTime(dayIndex: mon + 2, from: 800, to: 900, now: now) == nil)
            #expect(reports.draggedTime(dayIndex: mon + 3, from: 600, to: 900, now: now) == nil)

            reports.addTime(dayIndex: mon + 1, minutes: 615..<690)
            guard case .correction(let route) = track.sheet, case .add(let preselected) = route.mode else {
                Issue.record("Expected the add sheet")
                return
            }
            #expect(preselected == nil)
            let form = try CorrectionForm(
                route: route, snapshot: #require(workspace.snapshot),
                now: Date(timeIntervalSince1970: TimeInterval(now)), timeZone: cal.timeZone)
            #expect(try form.start.resolve(calendar: form.calendar) == monday + 86_400 + 615 * 60)
            #expect(try form.end.resolve(calendar: form.calendar) == monday + 86_400 + 690 * 60)
            form.taskID = task
            try form.review(in: #require(workspace.snapshot))
            _ = try await workspace.enqueueCorrection(.apply(#require(form.preview))).value
            let saved = try #require(workspace.snapshot?.entries.first { $0.id == form.entryID })
            #expect(saved.endAt.map { $0 - saved.startAt } == 75 * 60)
        }
    }

    @Test func dragsUntilMidnightEndOnTheNextDate() async throws {
        try await withReports { workspace, track, reports in
            let project = try await addProject(workspace, "Alpha")
            _ = try await addTask(workspace, projectID: project, name: "Design")
            let zone = calendar("Europe/Amsterdam")
            // Sunday 31 March 2024, when the clock jumps from 02:00 to 03:00.
            let sunday = try #require(zone.date(from: DateComponents(year: 2024, month: 3, day: 31)))
            let start = Int64(sunday.timeIntervalSince1970)
            reports.weekAnchor = start
            reports.refresh(now: start, calendar: zone)
            let index = try #require(reports.weekDayHeaders.firstIndex { $0.bounds?.start == start })
            reports.addTime(dayIndex: index, minutes: 23 * 60..<24 * 60)
            guard case .correction(let route) = track.sheet, let times = route.times else {
                Issue.record("Expected the add sheet")
                return
            }
            let first = times.start.components
            let last = times.end.components
            #expect([first.month, first.day, first.hour, first.minute] == [3, 31, 23, 0])
            #expect([last.month, last.day, last.hour, last.minute] == [4, 1, 0, 0])
            let seconds = try times.end.resolve(calendar: zone) - times.start.resolve(calendar: zone)
            #expect(seconds == 3600)
        }
    }

    @Test func mouseDragInTheSummaryAddsTimeButAClickDoesNot() async throws {
        try await withReports { workspace, track, reports in
            _ = try await addWednesdayEntry(workspace, reports)
            let cal = calendar("UTC")
            let size = NSSize(width: 900, height: 600)
            let window = try await showWindow(
                WeeklyReportView(reports: reports, locale: Locale(identifier: "nl")), size: size)
            defer { window.close() }
            @MainActor func send(_ type: NSEvent.EventType, _ point: NSPoint) async throws {
                NSApp.sendEvent(try mouseEvent(type, point, in: window))
                try await Task.sleep(for: .milliseconds(50))
            }
            // The third day: an hour axis of 56 points and then seven equal columns.
            let column = 56 + (size.width - 56) / 7 * 2.5
            try await send(.leftMouseDown, NSPoint(x: column, y: 200))
            try await send(.leftMouseUp, NSPoint(x: column, y: 200))
            #expect(track.sheet == nil)

            // A drag that starts on an entry leaves it alone.
            try await send(.leftMouseDown, NSPoint(x: column, y: 350))
            try await send(.leftMouseDragged, NSPoint(x: column, y: 200))
            try await send(.leftMouseUp, NSPoint(x: column, y: 200))
            #expect(track.sheet == nil)

            try await send(.leftMouseDown, NSPoint(x: column, y: 250))
            for height in stride(from: 240.0, through: 100, by: -10) {
                try await send(.leftMouseDragged, NSPoint(x: column, y: height))
            }
            #expect(track.sheet == nil)
            try await send(.leftMouseUp, NSPoint(x: column, y: 100))

            guard case .correction(let route) = track.sheet, let times = route.times else {
                Issue.record("Expected the add sheet")
                return
            }
            let third = try #require(reports.weekDayHeaders[2].bounds)
            let start = try times.start.resolve(calendar: cal)
            let end = try times.end.resolve(calendar: cal)
            #expect(start > third.start && end < third.start + 17 * 3600)
            #expect(end - start >= 3600 && (end - start) % 900 == 0)
        }
    }

    @Test func doubleClickInTheSummaryEditsTheEntry() async throws {
        try await withReports { workspace, track, reports in
            let entry = try await addWednesdayEntry(workspace, reports)
            let size = NSSize(width: 900, height: 600)
            let window = try await showWindow(
                WeeklyReportView(reports: reports, locale: Locale(identifier: "nl")), size: size)
            defer { window.close() }
            // The entry is in the third day.
            let point = NSPoint(x: 56 + (size.width - 56) / 7 * 2.5, y: 350)
            try await click(point, count: 1, in: window)
            try await Task.sleep(for: .seconds(1))
            #expect(track.sheet == nil)
            try await click(point, count: 2, in: window)
            #expect(editedEntry(track) == entry)
        }
    }

    @Test func doubleClickInTheTimesheetEditsTheEntry() async throws {
        try await withReports { workspace, track, reports in
            let entry = try await addWednesdayEntry(workspace, reports)
            let window = try await showWindow(
                ProjectReportView(reports: reports, locale: Locale(identifier: "nl")),
                size: NSSize(width: 900, height: 600))
            defer { window.close() }
            let table = try #require(tableView(in: window.contentView))
            let row = table.convert(table.rect(ofRow: 0), to: nil)
            let point = NSPoint(x: row.minX + 30, y: row.midY)
            try await click(point, count: 1, in: window)
            try await Task.sleep(for: .seconds(1))
            #expect(track.sheet == nil)
            try await click(point, count: 2, in: window)
            #expect(editedEntry(track) == entry)
        }
    }

    /// Adds an entry on Wednesday 2024-01-03, 10:00 to 12:00, and shows that week.
    private func addWednesdayEntry(_ workspace: WorkspaceModel, _ reports: ReportsPresentation) async throws -> UUID {
        let project = try await addProject(workspace, "Alpha")
        let task = try await addTask(workspace, projectID: project, name: "Design")
        let id = UUID()
        let preview = try CorrectionPlanner.preview(
            .add(id: id, taskID: task, startAt: 1_704_276_000, endAt: 1_704_283_200),
            in: #require(workspace.snapshot))
        _ = try await workspace.enqueueCorrection(.apply(preview)).value
        reports.weekAnchor = 1_704_067_200
        reports.refresh(now: 1_704_067_200, calendar: calendar("UTC"))
        return id
    }

    private func editedEntry(_ track: TrackPresentation) -> UUID? {
        guard case .correction(let route) = track.sheet, case .edit(let id) = route.mode else { return nil }
        return id
    }

    private func showWindow(_ content: some View, size: NSSize) async throws -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = FirstMouseHostingView(rootView: content)
        view.sizingOptions = []
        window.contentView = view
        window.setContentSize(size)
        window.orderFront(nil)
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        return window
    }

    private func mouseEvent(
        _ type: NSEvent.EventType, _ point: NSPoint, clickCount: Int = 1, in window: NSWindow
    ) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1))
    }

    private func click(_ point: NSPoint, count: Int, in window: NSWindow) async throws {
        // Posted rather than sent: a table handles a mouse down until it gets the mouse up.
        for number in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(try mouseEvent(type, point, clickCount: number, in: window), atStart: false)
            }
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    private func tableView(in view: NSView?) -> NSTableView? {
        guard let view else { return nil }
        if let table = view as? NSTableView { return table }
        return view.subviews.lazy.compactMap { tableView(in: $0) }.first
    }
}

/// Takes mouse events although the test window is not active.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}
