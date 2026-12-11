import AppKit
import LibraryStore

@MainActor private enum QuitConfirmation {
    static func present(host: NativeHost, sleeping: Bool) async -> Bool {
        let snapshot = host.workspace.snapshot
        let uncertain = host.hasUncertainPublication
        let unavailable = !host.available || snapshot == nil
        let running: Bool
        if case .running = host.workspace.timerStatus {
            running = !sleeping && !host.sleeping && host.track.ownedStop != nil
        } else {
            running = false
        }
        let draft: Bool
        if !host.track.acceptedWork {
            switch host.track.sheet {
            case .project, .task, .correction: draft = true
            default:
                draft = host.track.suspendedTaskDraft != nil
            }
        } else {
            draft = false
        }
        var details = stateDetails(
            snapshot: snapshot,
            uncertain: uncertain,
            unavailable: unavailable,
            running: running,
            sleeping: sleeping || host.sleeping,
        )
        if draft {
            details.append(
                "The open unsent editor draft, including any suspended task draft, "
                    + "will be discarded only if Quit succeeds. Cancel keeps the draft and window open. "
                    + "Accepted operations are not discarded.")
        }
        let alert = NSAlert()
        alert.messageText = draft ? "Discard unsent draft and quit?" : "Quit UurtjeFactuurtje?"
        alert.informativeText = details.joined(separator: "\n\n")
        alert.addButton(
            withTitle: draft ? "Discard Draft & Quit" : (running && !uncertain && !unavailable ? "Stop & Quit" : "Quit")
        )
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func stateDetails(
        snapshot: LibrarySnapshot?,
        uncertain: Bool,
        unavailable: Bool,
        running: Bool,
        sleeping: Bool,
    ) -> [String] {
        var details: [String] = []
        if uncertain {
            details.append(
                "The last change may or may not have been saved. "
                    + "Quit will close the library without another write. On next launch, "
                    + "inspect entries and the timer before deciding on another action; "
                    + "do not repeat the uncertain change.")
        } else if unavailable {
            details.append(
                "The library is unavailable. Quit will close its resources without another write. "
                    + "No additional save or Stop is confirmed; inspect the library when it can be opened again.")
        } else if running {
            details.append("Your running timer will be stopped once before closing the library.")
        } else if snapshot?.activeTimer != nil || sleeping {
            details.append(
                "Interrupted or sleeping tracking will be left unchanged for review on next launch. "
                    + "Quit will not invent an end or wake time.")
        }
        return details
    }
}

@MainActor final class Lifecycle: NSObject, NSApplicationDelegate {
    private struct QuitReview {
        let snapshot: LibrarySnapshot?
        let availability: WorkspaceAvailability
        let uncertain: Bool
        let generation: UInt64
        let wasSleeping: Bool
    }

    enum IdleReason { case sleep, screenLock }

    let host: NativeHost
    private var quitReview: QuitReview?
    static let checkpointInterval: TimeInterval = 15
    static let budgetInterval: TimeInterval = 1
    private var checkpoint: Timer?
    private var budget: Timer?
    private var observers: [NSObjectProtocol] = []
    private var sleepGeneration: UInt64?
    private var idleReasons: Set<IdleReason> = []
    var sleeping: Bool { !idleReasons.isEmpty }
    private var menu: MenuBarController?
    private var notifications: BudgetNotifications?
    private var closingResources = false
    private var droppedCloseObservation = false
    private var reviewOnReturn = false
    lazy var confirmQuit: () async -> Bool = { @MainActor [weak self] in
        guard let self else { return false }
        return await QuitConfirmation.present(host: host, sleeping: sleeping || host.sleeping)
    }
    var reply: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }
    // The production close is infallible today; this seam also tests a future throwing adapter.
    var close: (WorkspaceModel) async throws -> Void = { await $0.enqueueClose().value }

    override convenience init() {
        self.init(host: NativeHost())
    }

    init(host: NativeHost) {
        self.host = host
        super.init()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        menu = MenuBarController(host: host)
        notifications = BudgetNotifications(
            path: { [weak host] owner in host?.track.path(owner) ?? "" },
            reveal: { [weak host] owner in
                switch owner {
                case .project(let id): host?.revealNotificationProject(id)
                case .task(let id): host?.revealNotificationTask(id)
                }
            },
        )
        host.information = { [weak self] id, message in
            self?.notifications?.notify(id: id, title: "UurtjeFactuurtje", body: message)
        }
        host.publication = { [weak self] in
            guard let self else { return }
            self.menu?.refresh(at: Date())
            let snapshot = self.host.available ? self.host.workspace.snapshot : nil
            self.notifications?.consume(
                snapshot: snapshot,
                batches: self.host.workspace.budgetWarnings,
                acknowledge: { self.host.workspace.dismissBudgetWarning($0) },
            )
        }
        schedule()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(
            center.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                // AppKit posts on the main queue: latch before any asynchronous hop.
                MainActor.assumeIsolated { self?.willSleep() }
            })
        observers.append(
            center.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.didWake(at: Date()) }
            })
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(
            self, selector: #selector(screenDidLock(_:)), name: Notification.Name("com.apple.screenIsLocked"),
            object: nil, suspensionBehavior: .deliverImmediately)
        distributed.addObserver(
            self, selector: #selector(screenDidUnlock(_:)), name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil, suspensionBehavior: .deliverImmediately)
        host.reopen()
        host.requestAutoReviewIfNeeded()
    }
    @objc private func screenDidLock(_ notification: Notification) {
        willSleep(.screenLock)
    }
    @objc private func screenDidUnlock(_ notification: Notification) {
        didWake(at: Date(), .screenLock)
    }
    private func schedule() {
        checkpoint = Self.scheduler(every: Self.checkpointInterval) { [weak self] in
            self?.checkpointTick()
        }
        budget = Self.scheduler(every: Self.budgetInterval) { [weak self] in
            self?.budgetTick()
        }
    }
    static func scheduler(
        every interval: TimeInterval,
        action: @escaping @MainActor () -> Void,
    ) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }
    func checkpointTick() {
        guard host.acceptingMutations, !sleeping, case .running = host.workspace.timerStatus else { return }
        host.submitTimer(.checkpoint)
    }

    func budgetTick() {
        guard host.acceptingMutations, !sleeping, case .running = host.workspace.timerStatus,
            let usage = try? host.workspace.budgetUsage(),
            let snapshot = host.workspace.snapshot
        else { return }
        // A crossing must be committed before it can become a notification.
        func crossed(_ budget: Int64?, used: Decimal?, warned: WarningThreshold) -> Bool {
            guard let budget, let used else { return false }
            return BudgetRules.band(used: used, budget: budget).rawValue > warned.rawValue
        }
        let projectUsage = BudgetRules.projectUsage(in: snapshot, taskUsage: usage)
        if snapshot.tasks.contains(where: {
            crossed($0.budgetMinutes, used: usage[$0.id], warned: $0.lastWarnedThreshold)
        })
            || snapshot.projects.contains(where: {
                crossed($0.budgetMinutes, used: projectUsage[$0.id], warned: $0.lastWarnedThreshold)
            }) {
            host.submitTimer(.checkpoint)
        }
    }
    func applicationDidResignActive(_ notification: Notification) {
        checkpointTick()
    }
    func willSleep(_ reason: IdleReason = .sleep) {
        guard idleReasons.insert(reason).inserted, idleReasons.count == 1 else { return }
        host.sleeping = true
        let generation = host.workspace.timerLifecycleGate.latchSleep()
        sleepGeneration = generation
        guard !closingResources else {
            droppedCloseObservation = true
            return
        }
        if host.recoveryPresented {
            // A second absence cannot replace the one saved interval or be billed automatically.
            reviewOnReturn = true
        } else {
            host.retain(host.workspace.enqueueSleepObservation(generation: generation))
        }
        menu?.refresh(at: Date())
    }
    static func wholeSecond(_ date: Date) -> Int64? {
        let value = floor(date.timeIntervalSince1970)
        guard value.isFinite, value >= Double(Int64.min),
            value < Double(Int64.max)
        else { return nil }
        return Int64(value)
    }
    func didWake(at date: Date, _ reason: IdleReason = .sleep) {
        guard idleReasons.remove(reason) != nil, idleReasons.isEmpty else { return }
        host.sleeping = false
        guard !closingResources else {
            droppedCloseObservation = true
            sleepGeneration = nil
            return
        }
        if reviewOnReturn {
            reviewOnReturn = false
            host.workspace.requireInterruptedTimerReview(sleeping: false)
            host.requestAutoReviewIfNeeded()
        } else if let generation = sleepGeneration, let instant = Self.wholeSecond(date) {
            let observation = host.workspace.enqueueWakeObservation(generation: generation, observedAt: instant)
            host.retain(Task { @MainActor [host] in
                await observation.value
                if host.workspace.timerLifecycleGate.currentGeneration == generation,
                    case .paused = host.workspace.timerStatus {
                    // Without a durable continuation, do not let an owned timer bill past a failed observation.
                    host.workspace.requireInterruptedTimerReview(sleeping: false)
                }
            })
        }
        sleepGeneration = nil
        menu?.refresh(at: date)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(
        _ sender: NSApplication,
    ) -> NSApplication.TerminateReply {
        requestQuit()
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        checkpoint?.invalidate()
        budget?.invalidate()
        for observer in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
        DistributedNotificationCenter.default().removeObserver(self)
        menu?.invalidate()
        host.invalidate()
    }

}

@MainActor extension Lifecycle {
    func requestQuit() {
        guard host.quitAttempt == nil else { return }
        guard let token = host.beginQuit() else {
            reply(false)
            return
        }
        Task { @MainActor in
            var permitted = false
            quitReview = nil
            defer {
                if !permitted { closingResources = false }
                host.finishQuit(token, cancelled: !permitted)
                reply(permitted)
            }
            await host.drain()
            guard !host.track.acceptedWork else {
                host.track.failure = """
                    Finish the accepted editor operation before quitting. It has not been discarded.
                    """
                return
            }
            guard await confirmQuitIfNeeded() else { return }
            await host.drain()
            // Consent cannot authorize new rows, a new sleep generation or a newly unknown save.
            guard stateMatchesQuitReview() else {
                host.track.failure = """
                    Time or library state changed during Quit. Inspect it, then choose Quit again. No Stop was repeated.
                    """
                return
            }
            guard await stopRunningTimerForQuit() else { return }
            permitted = await closeForQuit()
        }
    }

    private func confirmQuitIfNeeded() async -> Bool {
        let review = QuitReview(
            snapshot: host.workspace.snapshot,
            availability: host.workspace.availability,
            uncertain: host.hasUncertainPublication,
            generation: host.workspace.timerLifecycleGate.currentGeneration,
            wasSleeping: sleeping || host.sleeping,
        )
        quitReview = review
        let needsConfirmation =
            host.track.sheet != nil
            || host.track.suspendedTaskDraft != nil
            || review.snapshot?.activeTimer != nil
            || !host.available || review.snapshot == nil
            || review.uncertain || review.wasSleeping
        guard needsConfirmation else { return true }
        return await confirmQuit()
    }

    private func stateMatchesQuitReview() -> Bool {
        guard let review = quitReview else { return false }
        return !host.track.acceptedWork
            && host.workspace.snapshot == review.snapshot
            && host.workspace.availability == review.availability
            && host.hasUncertainPublication == review.uncertain
            && host.workspace.timerLifecycleGate.currentGeneration == review.generation
            && (sleeping || host.sleeping) == review.wasSleeping
    }

    private func stopRunningTimerForQuit() async -> Bool {
        guard let review = quitReview else { return false }
        guard !review.uncertain, host.available, !review.wasSleeping,
            case .running = host.workspace.timerStatus
        else { return true }
        guard let stop = host.track.ownedStop else {
            host.track.failure = """
                The running timer could not be safely identified. Inspect it before trying Quit again.
                """
            return false
        }
        let result = host.workspace.enqueueTimer(stop)
        do {
            _ = try await result.value
        } catch {
            host.track.failure = """
                Stop was not confirmed. Quit was cancelled; no Stop was repeated. Inspect the timer \
                and library feedback. Choose Quit again only if you want to close in the state then \
                shown. Details: \(error)
                """
            return false
        }
        await host.drain()
        guard !host.track.acceptedWork, host.available,
            !host.hasUncertainPublication, !sleeping, !host.sleeping,
            host.workspace.timerLifecycleGate.currentGeneration == review.generation,
            host.workspace.snapshot?.activeTimer == nil,
            host.workspace.snapshot?.pendingSleepInterval
                == review.snapshot?.pendingSleepInterval
        else {
            host.track.failure = """
                Time or library state changed while stopping. Inspect it before choosing Quit again; \
                no Stop was repeated.
                """
            return false
        }
        return true
    }

    private func closeForQuit() async -> Bool {
        // No actor suspension between this seal and submitting resource close.
        droppedCloseObservation = false
        closingResources = true
        do {
            try await close(host.workspace)
            guard host.workspace.availability == .closed else {
                throw LibraryAccessError.unavailable
            }
            return true
        } catch {
            // Reconcile before finishQuit releases admission, without replaying observations.
            if droppedCloseObservation {
                reviewOnReturn = sleeping || host.sleeping
                host.workspace.requireInterruptedTimerReview(sleeping: reviewOnReturn)
                host.requestAutoReviewIfNeeded()
            }
            host.track.failure = """
                Close failed. Reopen and inspect; interrupted tracking requires review. No Stop \
                or write was replayed. \(error)
                """
            host.openTrack()
            return false
        }
    }

}
