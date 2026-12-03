import Foundation

public enum WorkspaceCommand: Sendable {
    case createProject(id: UUID, name: String, rate: Decimal, currency: String)
    case updateProject(
        id: UUID, name: String, rate: Decimal, currency: String,
        confirmedPreviousCurrency: String?)
    case setArchived(id: UUID, archived: Bool)
    case createTask(id: UUID, projectID: UUID, parentID: UUID?, name: String, budgetMinutes: Int64? = nil)
    case renameTask(id: UUID, name: String)
    case editTask(id: UUID, name: String, budgetMinutes: Int64?)
    case deleteTask(id: UUID, moveTimeToTaskID: UUID? = nil)

    var changesBudget: Bool {
        switch self {
        case .createTask, .editTask, .deleteTask: true
        default: false
        }
    }
}

public enum CommandError: Error, Equatable, Sendable {
    case missingRecord, alreadyExists, archivedProject, migrationRequired, recoveryRequired
    case migrationConfirmationRequired, genericNameConflict, undoUnavailable
    case currencyConfirmationRequired(String)
    case currencyChanged
    case budgetAllocation(taskID: UUID, allowance: BudgetAllowance)
}

func taskForInsertion(
    id: UUID, projectID: UUID, parentID: UUID?, name: String,
    in snapshot: LibrarySnapshot
) throws -> TaskRecord {
    guard !snapshot.tasks.contains(where: { $0.id == id }) else { throw CommandError.alreadyExists }
    guard let project = snapshot.projects.first(where: { $0.id == projectID }) else { throw CommandError.missingRecord }
    guard !project.isArchived else { throw CommandError.archivedProject }
    if let parentID, !snapshot.tasks.contains(where: { $0.id == parentID && $0.projectID == projectID }) {
        throw CommandError.missingRecord
    }
    return TaskRecord(
        id: id, projectID: projectID, parentTaskID: parentID,
        name: name.trimmingCharacters(in: .whitespacesAndNewlines))
}

extension Library {
    public func perform(_ command: WorkspaceCommand, expectedRevision: Int64) async throws -> LibrarySnapshot {
        return try await performOwned(command, expectedRevision: expectedRevision, ownedTimerEntryID: nil)
    }

    func performOwned(
        _ command: WorkspaceCommand, expectedRevision: Int64,
        ownedTimerEntryID: UUID?, checkpointAt: Int64? = nil
    ) async throws -> LibrarySnapshot {
        let committed = try await transact(
            expectedRevision: expectedRevision, validationNow: checkpointAt
        ) { database, before in
            if case .createTask(_, let projectID, let parentID?, _, _) = command,
                before.tasks.contains(where: { $0.id == parentID && $0.projectID == projectID }),
                before.pendingSleepInterval?.taskID == parentID {
                throw CommandError.migrationRequired
            }
            guard before.pendingSleepInterval == nil,
                before.activeTimer == nil || before.activeTimer?.entryID == ownedTimerEntryID
            else {
                throw CommandError.recoveryRequired
            }
            if let checkpointAt {
                guard command.changesBudget, let ownedTimerEntryID,
                    before.activeTimer?.entryID == ownedTimerEntryID
                else { throw TimerError.activeEntryChanged }
                try TimerTransition.checkpoint(
                    before: before, entryID: ownedTimerEntryID,
                    instant: checkpointAt, to: database)
            }
            func key(_ id: UUID) -> SQLValue { .text(id.uuidString.lowercased()) }
            func name(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
            func validate(
                projects: [Project]? = nil, tasks: [TaskRecord]? = nil,
                entries: [TimeEntry]? = nil
            ) throws {
                let candidate = LibrarySnapshot(
                    schemaVersion: before.schemaVersion, revision: before.revision,
                    projects: projects ?? before.projects, tasks: tasks ?? before.tasks,
                    entries: entries ?? before.entries, activeTimer: before.activeTimer,
                    pendingSleepInterval: before.pendingSleepInterval)
                let errors = SnapshotValidator.violations(in: candidate).filter { $0.code != .warning }
                if errors.contains(where: { $0.code == .allocation }) {
                    let editedID: UUID?
                    switch command {
                    case .createTask(let id, _, _, _, _), .editTask(let id, _, _): editedID = id
                    default: editedID = nil
                    }
                    if let id = editedID, let task = candidate.tasks.first(where: { $0.id == id }) {
                        let allowance = try BudgetRules.allowance(
                            in: candidate, projectID: task.projectID,
                            parentTaskID: task.parentTaskID, editingTaskID: id)
                        throw CommandError.budgetAllocation(taskID: id, allowance: allowance)
                    }
                }
                guard errors.isEmpty else { throw LibraryError.invalid(errors) }
            }
            switch command {
            case .createProject(let id, let title, let rate, let currency):
                guard !before.projects.contains(where: { $0.id == id }) else { throw CommandError.alreadyExists }
                let project = Project(id: id, name: name(title), hourlyRate: rate, currencyCode: currency)
                try validate(projects: before.projects + [project])
                var value = rate
                try database.runCommand(
                    "INSERT INTO projects(id,name,hourly_rate,currency_code) VALUES (?,?,?,?)",
                    bindings: [
                        key(id), .text(project.name),
                        .text(NSDecimalString(&value, Locale(identifier: "en_US_POSIX"))),
                        .text(currency)
                    ], expectedChanges: 1)
            case .updateProject(let id, let title, let rate, let currency, let confirmed):
                guard let old = before.projects.first(where: { $0.id == id }) else { throw CommandError.missingRecord }
                if let confirmed, confirmed != old.currencyCode { throw CommandError.currencyChanged }
                if old.currencyCode != currency,
                    before.entries.contains(where: { entry in
                        before.tasks.contains { $0.id == entry.taskID && $0.projectID == id }
                    }),
                    confirmed != old.currencyCode {
                    throw CommandError.currencyConfirmationRequired(old.currencyCode)
                }
                let project = Project(
                    id: id, name: name(title), hourlyRate: rate,
                    currencyCode: currency, isArchived: old.isArchived)
                try validate(projects: before.projects.map { $0.id == id ? project : $0 })
                var value = rate
                try database.runCommand(
                    "UPDATE projects SET name=?,hourly_rate=?,currency_code=? WHERE id=?",
                    bindings: [
                        .text(project.name),
                        .text(NSDecimalString(&value, Locale(identifier: "en_US_POSIX"))),
                        .text(currency), key(id)
                    ], expectedChanges: 1)
            case .setArchived(let id, let archived):
                if archived, let active = before.activeTimer,
                    let entry = before.entries.first(where: { $0.id == active.entryID }),
                    before.tasks.contains(where: { $0.id == entry.taskID && $0.projectID == id }) {
                    throw CommandError.recoveryRequired
                }
                guard before.projects.contains(where: { $0.id == id }) else { throw CommandError.missingRecord }
                try database.runCommand(
                    "UPDATE projects SET is_archived=? WHERE id=?",
                    bindings: [.integer(archived ? 1 : 0), key(id)], expectedChanges: 1)
            case .createTask(let id, let projectID, let parentID, let title, let budgetMinutes):
                let base = try taskForInsertion(
                    id: id, projectID: projectID,
                    parentID: parentID, name: title, in: before)
                let task = TaskRecord(
                    id: base.id, projectID: base.projectID, parentTaskID: base.parentTaskID,
                    name: base.name, budgetMinutes: budgetMinutes)
                if let parentID {
                    guard !before.entries.contains(where: { $0.taskID == parentID }),
                        before.pendingSleepInterval?.taskID != parentID
                    else {
                        throw CommandError.migrationRequired
                    }
                }
                try validate(tasks: before.tasks + [task])
                try database.runCommand(
                    "INSERT INTO tasks(id,project_id,parent_task_id,name,budget_minutes) " + "VALUES (?,?,?,?,?)",
                    bindings: [
                        key(id), key(projectID), parentID.map(key) ?? .null, .text(task.name),
                        budgetMinutes.map(SQLValue.integer) ?? .null
                    ], expectedChanges: 1)
            case .editTask(let id, let title, let budgetMinutes):
                guard let old = before.tasks.first(where: { $0.id == id }),
                    let project = before.projects.first(where: { $0.id == old.projectID })
                else {
                    throw CommandError.missingRecord
                }
                guard !project.isArchived else { throw CommandError.archivedProject }
                let task = TaskRecord(
                    id: id, projectID: old.projectID, parentTaskID: old.parentTaskID,
                    name: name(title), budgetMinutes: budgetMinutes, lastWarnedThreshold: old.lastWarnedThreshold)
                try validate(tasks: before.tasks.map { $0.id == id ? task : $0 })
                try database.runCommand(
                    "UPDATE tasks SET name=?,budget_minutes=? WHERE id=?",
                    bindings: [.text(task.name), budgetMinutes.map(SQLValue.integer) ?? .null, key(id)],
                    expectedChanges: 1)
            case .renameTask(let id, let title):
                guard let old = before.tasks.first(where: { $0.id == id }),
                    let project = before.projects.first(where: { $0.id == old.projectID })
                else {
                    throw CommandError.missingRecord
                }
                guard !project.isArchived else { throw CommandError.archivedProject }
                let task = TaskRecord(
                    id: id, projectID: old.projectID, parentTaskID: old.parentTaskID,
                    name: name(title), budgetMinutes: old.budgetMinutes,
                    lastWarnedThreshold: old.lastWarnedThreshold)
                try validate(tasks: before.tasks.map { $0.id == id ? task : $0 })
                try database.runCommand(
                    "UPDATE tasks SET name=? WHERE id=?",
                    bindings: [.text(task.name), key(id)], expectedChanges: 1)
            case .deleteTask(let id, let targetID):
                guard let old = before.tasks.first(where: { $0.id == id }),
                    let project = before.projects.first(where: { $0.id == old.projectID })
                else {
                    throw CommandError.missingRecord
                }
                guard !project.isArchived else { throw CommandError.archivedProject }
                let taskEntries = before.entries.filter { $0.taskID == id }
                let updatedEntries: [TimeEntry]
                if !taskEntries.isEmpty {
                    guard let targetID else { throw CommandError.migrationRequired }
                    guard targetID != id,
                        let target = before.tasks.first(where: {
                            $0.id == targetID && $0.projectID == old.projectID
                        }),
                        !before.tasks.contains(where: { $0.parentTaskID == target.id })
                    else {
                        throw CommandError.missingRecord
                    }
                    updatedEntries = before.entries.map {
                        $0.taskID == id
                            ? TimeEntry(id: $0.id, taskID: targetID, startAt: $0.startAt, endAt: $0.endAt)
                            : $0
                    }
                } else {
                    if let targetID {
                        guard targetID != id,
                            let target = before.tasks.first(where: {
                                $0.id == targetID && $0.projectID == old.projectID
                            }),
                            !before.tasks.contains(where: { $0.parentTaskID == target.id })
                        else {
                            throw CommandError.missingRecord
                        }
                    }
                    updatedEntries = before.entries
                }
                try validate(
                    tasks: before.tasks.filter { $0.id != id },
                    entries: updatedEntries)
                if !taskEntries.isEmpty, let targetID {
                    try database.runCommand(
                        "UPDATE time_entries SET task_id=? WHERE task_id=?",
                        bindings: [key(targetID), key(id)], expectedChanges: taskEntries.count)
                }
                try database.runCommand(
                    "DELETE FROM tasks WHERE id=?",
                    bindings: [key(id)], expectedChanges: 1)
            }
        }
        return committed.snapshot
    }
}
