import Foundation
import SQLite3
import Testing

@testable import LibraryStore

@Suite struct CommentTests {
    private let fixture = CorrectionFixture()

    private func row(_ start: Int64, _ end: Int64?, _ comment: String, task: UUID? = nil) -> TimeEntry {
        TimeEntry(id: UUID(), taskID: task ?? fixture.leaf, startAt: start, endAt: end, comment: comment)
    }

    private func withDirectory(_ body: (URL) async throws -> Void) async throws {
        let root = URL(fileURLWithPath: "/private" + FileManager.default.temporaryDirectory.path)
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    private func raw(_ url: URL, _ sql: String) throws {
        var database: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close_v2(database) }
        #expect(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }

    // The library as shipped before comments, including a timer that is still running.
    @Test func upgradeKeepsEveryRecordAndAddsEmptyComments() async throws {
        try await withDirectory { root in
            let url = root.appendingPathComponent("library.sqlite")
            try createProductionV2(url)
            let project = UUID(), task = UUID(), closed = UUID(), open = UUID()
            func key(_ id: UUID) -> String { id.uuidString.lowercased() }
            try raw(
                url,
                """
                INSERT INTO projects VALUES ('\(key(project))','Client','12.5','EUR',0);
                INSERT INTO tasks VALUES ('\(key(task))','\(key(project))',NULL,'Work',90,80);
                INSERT INTO time_entries VALUES ('\(key(closed))','\(key(task))',0,4320);
                INSERT INTO time_entries VALUES ('\(key(open))','\(key(task))',5000,NULL);
                INSERT INTO active_timer VALUES (1,'\(key(open))',5001);
                """)
            let library = try await Library.open(at: root)
            let state = try await library.snapshot()
            #expect(state.schemaVersion == 3 && state.revision == 7)
            #expect(state.tasks.first?.budgetMinutes == 90)
            #expect(
                Set(state.entries.map(\.id)) == [closed, open] && state.entries.allSatisfy { $0.comment.isEmpty })
            #expect(state.entries.first { $0.id == closed }?.endAt == 4320)
            #expect(state.activeTimer == ActiveTimer(entryID: open, checkpointAt: 5001))
            await library.close()
            let reopened = try await Library.open(at: root)
            #expect(try await reopened.snapshot() == state)
            await reopened.close()
        }
    }

    @Test func unfamiliarOlderLibraryIsLeftUntouched() async throws {
        try await withDirectory { root in
            let url = root.appendingPathComponent("library.sqlite")
            try createProductionV2(url)
            try raw(url, "CREATE VIEW extra AS SELECT * FROM tasks")
            let bytes = try Data(contentsOf: url)
            await #expect(throws: StorageError.invalidStorage("schema shape")) { try await Library.open(at: root) }
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test func savedCommentsSurviveReopeningAndUndo() async throws {
        try await withDirectory { root in
            let url = root.appendingPathComponent("private.sqlite")
            try Storage.createPrivateDatabase(at: url)
            let database = try Storage(privateDatabaseAt: url)
            let seeded = try await database.transact(expectedRevision: 0) { database, _ in
                try fixture.seed(database, state: fixture.state())
            }
            let id = UUID()
            let text = "Café ☕️\n\n- 'quoted'; DROP TABLE tasks"
            let added = try CorrectionPlanner.preview(
                .add(id: id, taskID: fixture.leaf, startAt: 0, endAt: 100), comment: "\n \(text)\0 \n",
                in: seeded.snapshot)
            let first = try await apply(added, to: database)
            #expect(first.snapshot.entries.map(\.comment) == [text])

            // Changing nothing but the comment is an edit in its own right, and so is clearing it.
            let edited = try CorrectionPlanner.preview(
                .edit(id: id, taskID: fixture.leaf, startAt: 0, endAt: 100), comment: "", in: first.snapshot)
            let second = try await apply(edited, to: database)
            #expect(second.snapshot.entries.map(\.comment) == [""])
            await database.close()

            let reopened = try Storage(privateDatabaseAt: url)
            let undone = try await reopened.transact(expectedRevision: second.snapshot.revision) { database, before in
                try CorrectionMutation.undo(second.value, in: before, now: 100).apply(to: database)
            }
            #expect(undone.snapshot.entries == first.snapshot.entries)
            await reopened.close()
        }
    }

    private func apply(_ shown: CorrectionPreview, to database: Storage) async throws -> Committed<CorrectionReceipt> {
        let revision = try await database.snapshot().revision
        return try await database.transact(expectedRevision: revision) { database, before in
            let mutation = try CorrectionMutation.recheck(shown, in: before, now: 1_000)
            try mutation.apply(to: database)
            return mutation.receipt
        }
    }

    @Test func splitAndTrimmedEntriesKeepTheirComments() throws {
        let whole = row(0, 100, "Long meeting")
        let state = fixture.state([whole])
        let shown = try CorrectionPlanner.preview(
            .add(id: UUID(), taskID: fixture.leaf, startAt: 40, endAt: 60), comment: "Phone call", in: state)
        let mutation = try CorrectionMutation.recheck(shown, in: state, now: 100)
        #expect(mutation.after.map(\.comment) == ["Long meeting", "Phone call", "Long meeting"])
    }

    @Test func editingTimesWithoutMentioningTheCommentKeepsIt() throws {
        let entry = row(0, 100, "Long meeting")
        let shown = try CorrectionPlanner.preview(
            .edit(id: entry.id, taskID: fixture.leaf, startAt: 0, endAt: 90), in: fixture.state([entry]))
        #expect(shown.comment == "Long meeting")
    }

    @Test func includingSleepKeepsTheCommentOfTheExtendedEntry() throws {
        let before = row(0, 20, "Writing report")
        let pending = PendingSleepInterval(id: UUID(), taskID: fixture.leaf, sleepAt: 20, wakeAt: 30)
        for resumed in [row(30, nil, ""), row(30, nil, "After lunch")] {
            let state = fixture.state(
                [before, resumed], active: ActiveTimer(entryID: resumed.id, checkpointAt: 30), pending: pending)
            let shown = try SleepPlanner.include(pending, endAt: nil, in: state)
            let plan = try TimeReviewMutation.plan(.include(shown), receipt: nil, in: state, now: 40)
            let expected = resumed.comment.isEmpty ? "Writing report" : "Writing report\nAfter lunch"
            #expect(plan.mutation.entries.after.map(\.comment) == [expected])
        }
        let stopped = fixture.state([before], pending: pending)
        let shown = try SleepPlanner.include(pending, endAt: nil, in: stopped)
        let plan = try TimeReviewMutation.plan(.include(shown), receipt: nil, in: stopped, now: 40)
        #expect(plan.mutation.entries.after.map(\.comment) == ["Writing report"])
    }

    @Test func reviewedRunningEntryIsWrittenWithItsComment() async throws {
        try await withDirectory { root in
            let url = root.appendingPathComponent("private.sqlite")
            try Storage.createPrivateDatabase(at: url)
            let database = try Storage(privateDatabaseAt: url)
            let before = row(0, 20, "Writing report")
            let resumed = row(30, nil, "")
            let pending = PendingSleepInterval(id: UUID(), taskID: fixture.leaf, sleepAt: 20, wakeAt: 30)
            let state = fixture.state(
                [before, resumed], active: ActiveTimer(entryID: resumed.id, checkpointAt: 30), pending: pending)
            let seeded = try await database.transact(expectedRevision: 0) { database, _ in
                try fixture.seed(database, state: state)
            }
            let shown = try SleepPlanner.include(pending, endAt: nil, in: seeded.snapshot)
            let included = try await database.transact(expectedRevision: 1) { database, before in
                let plan = try TimeReviewMutation.plan(.include(shown), receipt: nil, in: before, now: 40)
                try plan.mutation.apply(to: database)
            }
            #expect(included.snapshot.entries.map(\.comment) == ["Writing report"])
            #expect(included.snapshot.entries.first?.endAt == nil)
            await database.close()
        }
    }

    @Test func movingEntriesToAnotherTaskKeepsTheirComments() async throws {
        try await withDirectory { root in
            let library = try await Library.open(at: root)
            let project = UUID(), parent = UUID(), id = UUID()
            let seeded = try await library.transact(expectedRevision: 0) { database, _ in
                func key(_ id: UUID) -> SQLValue { .text(id.uuidString.lowercased()) }
                try database.runCommand(
                    "INSERT INTO projects(id,name,hourly_rate,currency_code) VALUES (?,'Client','1','EUR')",
                    bindings: [key(project)], expectedChanges: 1)
                try database.runCommand(
                    "INSERT INTO tasks(id,project_id,name) VALUES (?,?,'Work')",
                    bindings: [key(parent), key(project)], expectedChanges: 1)
                try database.runCommand(
                    "INSERT INTO time_entries(id,task_id,start_at,end_at,comment) VALUES (?,?,0,100,'Kept')",
                    bindings: [key(id), key(parent)], expectedChanges: 1)
            }.snapshot
            let created = try await library.createTask(
                TaskCreationRequest(
                    id: UUID(), projectID: project, parentID: parent, name: "Child",
                    confirmMigration: true, start: false),
                expectedRevision: seeded.revision)
            #expect(created.movedEntryCount == 1 && created.snapshot.entries.map(\.comment) == ["Kept"])
            guard case .available(let receipt) = try await library.migrationUndoAvailability() else {
                Issue.record("expected the move to be undoable")
                return
            }
            #expect(try await library.undoTaskMigration(receiptID: receipt).entries.map(\.comment) == ["Kept"])
            await library.close()
        }
    }
}
