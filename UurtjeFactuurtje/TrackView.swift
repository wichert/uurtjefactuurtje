import LibraryStore
import SwiftUI

struct TrackView: View {
    @Bindable var presentation: TrackPresentation
    let openReport: (UUID, UUID?) -> Void
    @FocusState private var tableFocused: Bool
    @State private var mountedRows: Set<TrackRowID> = []
    private var model: WorkspaceModel { presentation.workspace }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("New project") { presentation.editProject() }
                Button("New task") { newTask() }.disabled(!canCreateTask)
                Toggle("Show archived", isOn: $presentation.showArchived)
                TextField("Search full project / task path", text: $presentation.search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search full project or task path")
            }
            if model.snapshot?.projects.isEmpty == true {
                Text("Create your first project, then create a leaf task. Selection alone never starts tracking.")
                    .foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let totals = Result { try presentation.projectTaskTotals() }
                let budgetUsage = Result { try model.budgetUsage() }
                let activeTaskID = presentation.activeTaskID
                VStack(alignment: .leading, spacing: 8) {
                    ScrollViewReader { scroll in
                        let outline = presentation.outlineRows()
                        Table(of: TrackOutlineRow.self, selection: $presentation.selectedRow) {
                            TableColumn("Title") { row in
                                let isActive = row.id == activeTaskID.map(TrackRowID.task)
                                HStack(spacing: 4) {
                                    if isActive {
                                        Image(systemName: "record.circle.fill")
                                            .foregroundStyle(.tint)
                                            .accessibilityHidden(true)
                                    }
                                    Text(row.title + (row.isArchived ? " (archived)" : ""))
                                        .lineLimit(2)
                                        .fontWeight(isActive ? .semibold : nil)
                                        .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                }
                                    .help(row.path)
                                    .accessibilityElement(children: .combine)
                                    .accessibilityLabel(isActive ? "\(row.path), running" : row.path)
                                    .id(row.id)
                                    .onAppear {
                                        mountedRows.insert(row.id)
                                        reveal(scroll)
                                    }
                                    .onDisappear { mountedRows.remove(row.id) }
                            }
                            TableColumn("Total time") { row in
                                switch totals {
                                case .success(let values):
                                    Text(ReportFormatting.totalTime(seconds: values[row.id, default: 0]))
                                        .monospacedDigit()
                                        .fontWeight(row.id == activeTaskID.map(TrackRowID.task) ? .semibold : nil)
                                case .failure:
                                    Text("Unavailable").foregroundStyle(.secondary)
                                }
                            }
                            TableColumn("Budget") { row in
                                if case .task(let id) = row.id,
                                    let limit = model.snapshot?.tasks.first(where: { $0.id == id })?.budgetMinutes {
                                    switch budgetUsage {
                                    case .success(let usage):
                                        TrackBudgetCell(used: usage[id] ?? 0, limitMinutes: limit)
                                    case .failure:
                                        Text("Unavailable").foregroundStyle(.secondary)
                                    }
                                }
                            }
                            TableColumn("Actions") { row in
                                HStack {
                                    if case .task(let id) = row.id, row.isLeafTask {
                                        if id == activeTaskID {
                                            Button("Stop") {
                                                if let stop = presentation.ownedStop { presentation.timer(stop) }
                                            }
                                            .disabled(presentation.ownedStop == nil || model.isBusy)
                                            .help(
                                                presentation.ownedStop == nil
                                                    ? "Interrupted time must be resolved before tracking continues."
                                                    : ""
                                            )
                                            .accessibilityLabel("Stop \(row.path)")
                                        } else {
                                            Button("Start") { presentation.timer(.start(taskID: id)) }
                                                .disabled(row.isArchived || model.isBusy)
                                                .accessibilityLabel("Start \(row.path)")
                                        }
                                    }
                                    Button("Edit") { edit(row.id) }
                                        .accessibilityLabel("Edit \(row.path)")
                                    Button("Report") { report(row) }
                                        .accessibilityLabel("Report for \(row.path)")
                                    if case .task(let id) = row.id, row.isLeafTask {
                                        Button("Delete") { presentation.deleteTask(id) }
                                            .disabled(row.isArchived || model.isBusy)
                                            .accessibilityLabel("Delete \(row.path)")
                                    }
                                }
                            }
                        } rows: {
                            TrackHierarchyRows(nodes: outline, presentation: presentation)
                        }
                        .focused($tableFocused)
                        .onKeyPress(.return) {
                            guard case .task(let id) = presentation.selectedRow,
                                tableFocused, presentation.isVisible(.task(id)),
                                presentation.eligible(id), !model.isBusy
                            else { return .ignored }
                            if id == presentation.activeTaskID {
                                guard let stop = presentation.ownedStop else { return .ignored }
                                presentation.timer(stop)
                            } else {
                                presentation.timer(.start(taskID: id))
                            }
                            return .handled
                        }
                        .contextMenu(forSelectionType: TrackRowID.self) { selected in
                            if let id = selected.first { contextActions(id) }
                        }
                        .onChange(of: presentation.reveal?.id, initial: true) { _, _ in reveal(scroll) }
                        .onChange(of: outline) { _, _ in reveal(scroll) }
                        .onChange(of: presentation.sheet?.id) { _, new in if new == nil { reveal(scroll) } }
                    }
                    if case .failure(let error) = totals {
                        Text("Total time unavailable: \(String(describing: error))")
                            .foregroundStyle(.red).textSelection(.enabled)
                    }
                    timerStrip
                }
            }
        }
        .padding()
        .toolbar { TrackControlCommands(presentation: presentation) }
    }

    private var canCreateTask: Bool {
        guard let row = presentation.selectedRow, presentation.isVisible(row),
            let id = presentation.selectedProjectID,
            let project = presentation.projects.first(where: { $0.id == id })
        else { return false }
        return !project.isArchived
    }
    private func newTask() {
        guard canCreateTask, let projectID = presentation.selectedProjectID else { return }
        presentation.newTask(projectID: projectID, parentID: presentation.selectedTaskID)
    }
    private func edit(_ id: TrackRowID) {
        switch id {
        case .project(let id): presentation.editProject(id)
        case .task(let id): presentation.editTask(id)
        }
    }
    private func report(_ row: TrackOutlineRow) {
        switch row.id {
        case .project: openReport(row.projectID, nil)
        case .task(let id): openReport(row.projectID, id)
        }
    }
    @ViewBuilder private func contextActions(_ id: TrackRowID) -> some View {
        switch id {
        case .project(let projectID):
            Button("Edit project") { presentation.editProject(projectID) }
            Button("Project report") { openReport(projectID, nil) }
            if presentation.projects.contains(where: { $0.id == projectID && !$0.isArchived }) {
                Button("New task") { presentation.newTask(projectID: projectID) }
            }
        case .task(let taskID):
            if let task = model.snapshot?.tasks.first(where: { $0.id == taskID }) {
                Button("Edit task") { presentation.editTask(taskID) }
                Button("Task report") { openReport(task.projectID, taskID) }
                Button("New subtask") { presentation.newTask(projectID: task.projectID, parentID: taskID) }
                    .disabled(!presentation.projects.contains { $0.id == task.projectID && !$0.isArchived })
                Button("Add time") { presentation.addTime(taskID: taskID) }
                    .disabled(!presentation.eligible(taskID))
                Button("Delete task") { presentation.deleteTask(taskID) }
                    .disabled(!presentation.eligible(taskID) || model.isBusy)
                Button("Reveal path") { presentation.revealTask(taskID) }
            }
        }
    }
    private func reveal(_ scroll: ScrollViewProxy) {
        guard presentation.destination == .track, presentation.sheet == nil,
            let request = presentation.reveal,
            presentation.selectedRow == .task(request.taskID)
        else { return }
        let target = TrackRowID.task(request.taskID)
        scroll.scrollTo(target)
        guard mountedRows.contains(target) else { return }
        tableFocused = true
        presentation.completeReveal(requestID: request.id)
    }

    @ViewBuilder private var timerStrip: some View {
        if let active = model.snapshot?.activeTimer,
            let row = model.snapshot?.entries.first(where: { $0.id == active.entryID }) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(presentation.path(row.taskID)).font(.headline)
                        .lineLimit(2).help(presentation.path(row.taskID))
                        .accessibilityLabel(presentation.path(row.taskID))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let stop = presentation.ownedStop {
                        Button("Stop") { presentation.timer(stop) }.disabled(model.isBusy)
                    } else {
                        Text("Interrupted time must be resolved before tracking continues.")
                    }
                    Button("Reveal running task") { presentation.revealTask(row.taskID) }
                }
                if case .success(let seconds?) = Result(catching: { try model.timerElapsedSeconds() }) {
                    Text("Elapsed: \(ReportFormatting.totalTime(seconds: seconds))").monospacedDigit()
                }
            }
            .accessibilityElement(children: .contain)
        } else {
            Text("No running timer.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct TrackHierarchyRows: TableRowContent {
    let nodes: [TrackOutlineRow]
    let presentation: TrackPresentation
    @TableRowBuilder<TrackOutlineRow> var tableRowBody: some TableRowContent<TrackOutlineRow> {
        ForEach(nodes) { node in
            if node.children.isEmpty {
                TableRow(node)
            } else {
                DisclosureTableRow(node, isExpanded: expansion(node.id)) {
                    TrackHierarchyRows(nodes: node.children, presentation: presentation)
                }
            }
        }
    }
    private func expansion(_ id: TrackRowID) -> Binding<Bool> {
        Binding {
            if !presentation.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
            switch id {
            case .project(let id): return presentation.expandedProjectIDs.contains(id)
            case .task(let id): return presentation.expandedTaskIDs.contains(id)
            }
        } set: { expanded in
            guard presentation.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            switch id {
            case .project(let id):
                if expanded {
                    presentation.expandedProjectIDs.insert(id)
                } else {
                    presentation.expandedProjectIDs.remove(id)
                }
            case .task(let id):
                if expanded {
                    presentation.expandedTaskIDs.insert(id)
                } else {
                    presentation.expandedTaskIDs.remove(id)
                }
            }
        }
    }
}

struct TrackControlCommands: ToolbarContent {
    @Bindable var presentation: TrackPresentation
    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Toggle("Show archived", isOn: $presentation.showArchived)
            Menu("Time and history") {
                Button("Undo time correction") { presentation.undoCorrection() }
                    .disabled(presentation.workspace.isBusy || !presentation.workspace.canUndoCorrection)
                if case .available(let receiptID) = presentation.workspace.migrationUndoAvailability {
                    Button("Undo first-child migration") { presentation.undoMigration(receiptID: receiptID) }
                        .disabled(presentation.workspace.isBusy)
                }
            }
        }
    }
}

private struct TrackBudgetCell: View {
    let used: Decimal
    let limitMinutes: Int64

    var body: some View {
        let limitSeconds = Decimal(limitMinutes) * 60
        let ratio = limitSeconds > 0 ? min(Decimal(1), max(.zero, used / limitSeconds)) : 1
        let band = BudgetRules.band(used: used, budget: limitMinutes)
        let summary =
            "\(ReportFormatting.budgetHours(seconds: used)) / \(ReportFormatting.budgetHours(seconds: limitSeconds))"
        let balance = ReportFormatting.budgetBalance(used: used, budget: limitMinutes)
        VStack(alignment: .leading, spacing: 2) {
            Text(summary)
                .monospacedDigit()
                .foregroundStyle(band == .hundred ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            ProgressView(value: NSDecimalNumber(decimal: ratio).doubleValue)
                .progressViewStyle(.linear)
                .tint(band == .hundred ? .red : band == .eighty ? .orange : .accentColor)
        }
        .help(balance)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Budget")
        .accessibilityValue("\(summary) used, \(balance)")
    }
}
