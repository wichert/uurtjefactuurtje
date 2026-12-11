import Foundation
import SQLite3
import Testing

@testable import LibraryStore

@Suite struct ProjectBudgetTests {
    private let project = UUID()

    private func snapshot(
        budget: Int64?, tasks: [TaskRecord], entries: [TimeEntry] = [], timer: ActiveTimer? = nil,
        band: WarningThreshold = .none
    ) -> LibrarySnapshot {
        LibrarySnapshot(
            schemaVersion: 4, revision: 0,
            projects: [
                Project(
                    id: project, name: "Client", hourlyRate: 1, currencyCode: "EUR",
                    budgetMinutes: budget, lastWarnedThreshold: band)
            ],
            tasks: tasks, entries: entries, activeTimer: timer, pendingSleepInterval: nil)
    }

    private func task(_ id: UUID, parent: UUID? = nil, budget: Int64? = nil) -> TaskRecord {
        TaskRecord(id: id, projectID: project, parentTaskID: parent, name: id.uuidString, budgetMinutes: budget)
    }

    @Test func taskBudgetsMustFitInTheProjectBudget() throws {
        let root = UUID(), child = UUID(), other = UUID()
        // The unbudgeted root passes its child's budget up to the project.
        let tasks = [task(root), task(child, parent: root, budget: 60), task(other, budget: 40)]
        let value = snapshot(budget: 100, tasks: tasks)
        #expect(SnapshotValidator.violations(in: value).isEmpty)
        #expect(
            try BudgetRules.allocations(in: value).first { $0.owner == .project(project) }?.allocatedMinutes == 100)
        #expect(
            SnapshotValidator.violations(in: snapshot(budget: 99, tasks: tasks))
                == [Violation(.allocation, project)])

        let edited = try BudgetRules.allowance(
            in: value, projectID: project, parentTaskID: root, editingTaskID: child)
        #expect(edited.limitingOwner == .project(project))
        #expect(edited.maximumMinutes == 60 && edited.minimumMinutes == 0)
        let fresh = try BudgetRules.allowance(in: value, projectID: project, parentTaskID: nil, editingTaskID: nil)
        #expect(fresh.limitingOwner == .project(project) && fresh.maximumMinutes == 0)
        let own = try BudgetRules.allowance(in: value, projectID: project)
        #expect(own == BudgetAllowance(limitingOwner: nil, maximumMinutes: nil, minimumMinutes: 100))

        // A budgeted ancestor is closer than the project, and already counted in it.
        let nested = snapshot(
            budget: 100, tasks: [task(root, budget: 100), task(child, parent: root, budget: 100)])
        #expect(SnapshotValidator.violations(in: nested).isEmpty)
        #expect(
            try BudgetRules.allowance(in: nested, projectID: project, parentTaskID: root, editingTaskID: child)
                .limitingOwner == .task(root))
    }

    @Test func projectUsageCountsEveryEntryOnce() throws {
        let root = UUID(), child = UUID(), other = UUID()
        let tasks = [task(root), task(child, parent: root), task(other)]
        let entries = [
            TimeEntry(id: UUID(), taskID: child, startAt: 0, endAt: 100),
            TimeEntry(id: UUID(), taskID: other, startAt: 100, endAt: 120)
        ]
        let value = snapshot(budget: 2, tasks: tasks, entries: entries, band: .hundred)
        let usage = BudgetRules.projectUsage(in: value, taskUsage: try BudgetRules.usage(in: value))
        #expect(usage == [project: 120])
        #expect(SnapshotValidator.violations(in: value).isEmpty)
        let stale = snapshot(budget: 2, tasks: tasks, entries: entries, band: .eighty)
        #expect(SnapshotValidator.violations(in: stale) == [Violation(.warning, project)])
        #expect(stale.editorRelevantEquals(value))
        #expect(!snapshot(budget: 3, tasks: tasks).editorRelevantEquals(snapshot(budget: 2, tasks: tasks)))
    }

    @Test(arguments: [0, -1]) func projectBudgetMustBePositive(minutes: Int64) {
        let errors = SnapshotValidator.violations(in: snapshot(budget: minutes, tasks: []))
        #expect(errors.contains(Violation(.project, project)))
    }

    // Reviewing an interrupted timer previews the library without that timer's time.
    @Test func interruptedTimeIsExcludedFromTheProjectWarning() throws {
        let leaf = UUID(), entry = UUID()
        let value = snapshot(
            budget: 1, tasks: [task(leaf)],
            entries: [TimeEntry(id: entry, taskID: leaf, startAt: 0, endAt: nil)],
            timer: ActiveTimer(entryID: entry, checkpointAt: 60), band: .hundred)
        try SnapshotValidator.validate(value)
        let preview = try SleepPlanner.withoutInterruption(value, entryID: entry)
        try SnapshotValidator.validate(preview)
        #expect(preview.projects.first?.budgetMinutes == 1)
        #expect(preview.projects.first?.lastWarnedThreshold == WarningThreshold.none)
    }

    @Test @MainActor func savingSamplesTheTimerAndWarnsOncePerCrossing() async throws {
        let fixture = try await TimerFixture.make()
        do {
            let model = fixture.model
            func edit(_ budget: Int64?, name: String = "Client") async throws -> Project {
                let revision = try #require(model.snapshot).revision
                let saved = try await model.submit(
                    .updateProject(
                        id: fixture.project, name: name, rate: 1, currency: "EUR", budgetMinutes: budget,
                        confirmedPreviousCurrency: nil), expectedRevision: revision)
                return try #require(saved.projects.first)
            }
            fixture.clock.set(1000)
            _ = try await model.enqueueTimer(.start(taskID: fixture.first)).value
            fixture.clock.set(5800)
            #expect(try await edit(100).lastWarnedThreshold == .eighty)
            #expect(model.snapshot?.activeTimer?.checkpointAt == 5800)
            let eighty = BudgetWarning(owner: .project(fixture.project), threshold: .eighty)
            #expect(model.budgetWarnings.map(\.warnings) == [[eighty]])
            _ = try await model.enqueueTimer(.checkpoint).value
            #expect(model.budgetWarnings.count == 1)

            fixture.clock.set(7000)
            _ = try await model.enqueueTimer(.checkpoint).value
            let hundred = BudgetWarning(owner: .project(fixture.project), threshold: .hundred)
            #expect(model.budgetWarnings.map(\.warnings) == [[eighty], [hundred]])

            // Raising the budget re-arms the warning, and clearing it removes the warning.
            #expect(try await edit(200).lastWarnedThreshold == WarningThreshold.none)
            #expect(try await edit(100).lastWarnedThreshold == .hundred)
            #expect(model.budgetWarnings.count == 3)
            let cleared = try await edit(nil)
            #expect(cleared.budgetMinutes == nil && cleared.lastWarnedThreshold == WarningThreshold.none)
            await fixture.dispose()
        } catch {
            await fixture.dispose()
            throw error
        }
    }

    @Test @MainActor func commandsRejectAllocationsThatDoNotFit() async throws {
        let fixture = try await TimerFixture.make()
        do {
            let model = fixture.model
            let created = UUID()
            var saved = try await model.submit(
                .createProject(id: created, name: "Fixed price", rate: 1, currency: "EUR", budgetMinutes: 100),
                expectedRevision: #require(model.snapshot).revision)
            #expect(saved.projects.first { $0.id == created }?.budgetMinutes == 100)
            let task = UUID()
            saved = try await model.submit(
                .createTask(id: task, projectID: created, parentID: nil, name: "Work", budgetMinutes: 100),
                expectedRevision: saved.revision)
            await #expect(
                throws: CommandError.budgetAllocation(
                    owner: .project(created),
                    allowance: BudgetAllowance(limitingOwner: nil, maximumMinutes: nil, minimumMinutes: 100))
            ) {
                try await model.submit(
                    .updateProject(
                        id: created, name: "Fixed price", rate: 1, currency: "EUR", budgetMinutes: 99,
                        confirmedPreviousCurrency: nil), expectedRevision: saved.revision)
            }
            await #expect(
                throws: CommandError.budgetAllocation(
                    owner: .task(task),
                    allowance: BudgetAllowance(
                        limitingOwner: .project(created), maximumMinutes: 100, minimumMinutes: 0))
            ) {
                try await model.submit(
                    .editTask(id: task, name: "Work", budgetMinutes: 101), expectedRevision: saved.revision)
            }
            let request = TaskCreationRequest(
                id: UUID(), projectID: created, parentID: nil, name: "More", budgetMinutes: 1,
                confirmMigration: false, start: false)
            await #expect(
                throws: CommandError.budgetAllocation(
                    owner: .task(request.id),
                    allowance: BudgetAllowance(
                        limitingOwner: .project(created), maximumMinutes: 0, minimumMinutes: 0))
            ) {
                try await model.enqueueTaskCreation(request, expectedRevision: saved.revision).value
            }
            #expect(model.snapshot == saved)

            await model.close()
            try await model.open()
            #expect(model.snapshot == saved)
            await fixture.dispose()
        } catch {
            await fixture.dispose()
            throw error
        }
    }

    // The library as shipped before project budgets, including comments and a running timer.
    @Test func upgradeKeepsEveryRecordAndAddsNoBudgets() async throws {
        let root = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path)
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("library.sqlite")
        try createProductionV3(url)
        let task = UUID(), closed = UUID(), open = UUID()
        func key(_ id: UUID) -> String { id.uuidString.lowercased() }
        var database: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let inserted = sqlite3_exec(
            database,
            """
            INSERT INTO projects VALUES ('\(key(project))','Client','12.5','EUR',1);
            INSERT INTO projects VALUES ('\(key(UUID()))','Other','1','EUR',0);
            INSERT INTO tasks VALUES ('\(key(task))',(SELECT id FROM projects WHERE is_archived=0),NULL,'Work',90,80);
            INSERT INTO time_entries VALUES ('\(key(closed))','\(key(task))',0,4320,'Note');
            INSERT INTO time_entries VALUES ('\(key(open))','\(key(task))',5000,NULL,'');
            INSERT INTO active_timer VALUES (1,'\(key(open))',5001);
            """, nil, nil, nil)
        sqlite3_close_v2(database)
        #expect(inserted == SQLITE_OK)

        let library = try await Library.open(at: root)
        let state = try await library.snapshot()
        #expect(state.schemaVersion == 4 && state.revision == 7)
        #expect(state.projects.count == 2)
        #expect(
            state.projects.allSatisfy {
                $0.budgetMinutes == nil && $0.lastWarnedThreshold == WarningThreshold.none
            })
        let client = try #require(state.projects.first { $0.id == project })
        #expect(client.isArchived && client.hourlyRate == Decimal(string: "12.5"))
        #expect(state.tasks.first?.budgetMinutes == 90 && state.tasks.first?.lastWarnedThreshold == .eighty)
        #expect(state.entries.first { $0.id == closed }?.comment == "Note")
        #expect(state.activeTimer == ActiveTimer(entryID: open, checkpointAt: 5001))
        await library.close()
        let reopened = try await Library.open(at: root)
        #expect(try await reopened.snapshot() == state)
        await reopened.close()
    }
}
