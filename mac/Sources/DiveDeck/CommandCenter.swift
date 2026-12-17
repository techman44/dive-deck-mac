import AppKit
import ApplicationServices
import Combine

// The desktop boundary is injectable so functional tests can drive isolated AppKit controls.
@MainActor
struct DesktopControls {
    let target: @MainActor (NSRunningApplication?) throws -> NSRunningApplication
    let trusted: @MainActor (Bool) -> Bool
    let find: @MainActor (pid_t, String?, Bool) async throws -> DesktopTarget
    let restore: @MainActor (NSRunningApplication) async throws -> Void
    let press: @MainActor (DesktopTarget) throws -> Void
    let fill: @MainActor (DesktopTarget, String) async throws -> Void

    // Keep the planner's reads and writes behind the same desktop boundary as
    // local commands. An isolated AppKit test can run the whole decision loop.
    var inspect: @MainActor (NSRunningApplication, String?) async throws -> ControlMap = { app, menu in
        guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier, !app.isTerminated else {
            throw CommandProblem("Bring the target app to the front and ask again.")
        }
        return try await ControlMap.inspect(pid: app.processIdentifier, name: app.localizedName ?? "App", expandedMenu: menu)
    }
    var launch: @MainActor (String) async throws -> NSRunningApplication = {
        try await CommandCenter.openApp($0, runningOnly: false).app
    }
    var browse: @MainActor (URL) async throws -> NSRunningApplication = {
        try await NSWorkspace.shared.open($0, configuration: .init())
    }
    var focus: @MainActor (NSRunningApplication) async throws -> Void = { try await CommandCenter.focus($0) }
    var windowBehind: @MainActor (NSRunningApplication) async throws -> NSRunningApplication = {
        try await WindowBehind.activate(behind: $0)
    }
    var isFocused: @MainActor (NSRunningApplication?) -> Bool = {
        $0?.isActive == true || NSWorkspace.shared.frontmostApplication == .current
    }
    var resolveWindow: @MainActor (ControlMap) async throws -> WindowVision = { try await WindowVision.resolve($0) }
    var perform: @MainActor (ControlMap, MacStep, CircleOverlay, WindowVision?, [UInt8]?) async throws -> Void = {
        try await $0.execute($1, circle: $2, vision: $3, reviewedRegion: $4)
    }

    static let system = Self(
        target: targetApp,
        trusted: { mayPrompt in
            if AXIsProcessTrusted() { return true }
            if mayPrompt {
                let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
            }
            return false
        },
        find: { try await DesktopAccessibility.find(pid: $0, label: $1, typing: $2) },
        restore: { app in
            try await CommandCenter.restoreTextTarget(app.processIdentifier) { app.activate(options: []) }
        },
        press: { try $0.performPress() },
        fill: { try await DesktopAccessibility.fill($0, with: $1) }
    )

    // Clicking the popover can make Dive Deck frontmost. Never inspect Dive Deck itself.
    private static func targetApp(_ previousApp: NSRunningApplication?) throws -> NSRunningApplication {
        let front = NSWorkspace.shared.frontmostApplication
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidate = front?.processIdentifier == ownPID ? previousApp : front
        guard let candidate, candidate.processIdentifier != ownPID, candidate.activationPolicy == .regular,
              !candidate.isTerminated, !candidate.isHidden else {
            throw CommandProblem("Bring the target app forward, then reopen Dive Deck and try again.")
        }
        return candidate
    }
}

@MainActor
final class CommandCenter: NSObject, ObservableObject {
    enum Mode: String, CaseIterable {
        case watch = "Watch", guide = "Guide", act = "Act"
    }

    enum Source: String { case typed = "Typed command", voice = "Voice command", menu = "Menu shortcut" }
    let log: LiveLog
    private var trace: Int?
    private var commandSource = Source.typed
    var onBusy: ((Bool) -> Void)?
    var onOutcome: ((Source, String) -> Void)?
    var wantsSpokenReply: () -> Bool = { false }
    var speechInProgress: () -> Bool = { false }
    var onInputBoundary: (() -> Void)?
    @Published private(set) var editingUpdate = false
    func setEditingUpdate(_ editing: Bool) {
        let hold = editing && planning
        if editingUpdate != hold { editingUpdate = hold }
    }
    private struct TaskInput {
        let words: String
        let trace: Int
        let partial: Bool
        let source: Source
        let submitted: Date
        let speech: SpeechTimecode?
    }
    // The recognizer delivers in order. Keep speech awaiting interpretation
    // separate from requests already scheduled for after the current goal.
    private var incoming: [TaskInput] = []
    private var followUps: [TaskInput] = []
    @Published private(set) var pendingInputCount = 0
    private struct HeldBatch {
        let prerequisite: Int
        let updates: [TaskInput]
        let followUps: [TaskInput]
    }
    private var held: HeldBatch? {
        didSet { heldInputCount = (held?.updates.count ?? 0) + (held?.followUps.count ?? 0) }
    }
    @Published private(set) var heldInputCount = 0
    @Published private(set) var busy = false {
        didSet { if busy != oldValue { onBusy?(busy) } }
    }

    @Published var mode: Mode = .guide {
        didSet {
            guard mode != oldValue else { return }
            cancel(reason: "Mode changed")
            forgetConversation()
            log.record(.session, "Mode changed", mode.rawValue)
        }
    }
    @Published private(set) var result = ""
    @Published private(set) var heardRequest: String?
    @Published private(set) var incompleteDraft: String?
    @Published var draft = "" {
        didSet { if draft != incompleteDraft { incompleteDraft = nil } }
    }

    func recoverVoiceDraft(_ text: String) {
        guard draft.isEmpty, !text.isEmpty else { return }
        incompleteDraft = text
        draft = text
    }

    var highlight: ((CGRect, String) -> Void)?
    @Published private(set) var screenshot: URL?
    private let logoCue = SafariLogoCue()
    private let githubCommand: GitHubLogoCommand?
    private let wallpaper: WallpaperCommand
    private let controls: DesktopControls
    private let plannerSession: () -> URLSession
    private let circle = CircleOverlay()
    private let notePanel: ScreenNotePanel
    @Published private(set) var noteText: String?
    private var noteColor: DesktopIntent.NoteColor = .white
    var closeMenu: (() -> Void)?

    weak var modelSession: LiveSession?
    @Published var useModel = true {
        didSet { if oldValue != useModel { cancel(reason: "Planner changed"); forgetConversation() } }
    }
    var modelTasksEnabled: Bool { mode == .act && useModel && modelSession != nil }

    var localTaskHint: String? {
        switch mode {
        case .watch: return "Watch reports local information. Choose Act to run tasks by voice or text."
        case .guide: return "Guide points out controls. Choose Act to run tasks by voice or text."
        case .act where !useModel: return "Local commands only. Turn on Use model for multi-step tasks."
        case .act where modelSession == nil: return "Local commands only. Connect a task model in Live tuning."
        case .act: return nil
        }
    }
    @Published private(set) var progress: TaskProgress?
    @Published private(set) var hasContext = false
    private var conversation = TaskConversation()
    var memory: TaskMemory?
    var showMemory: (() -> Void)?
    private var memoryIDs = [Int: UUID]()
    private var conversationIDs = Set<UUID>()
    // One interrupted task may retain bounded observations in RAM for an
    // explicit retry. They never enter the general conversation or log.
    private struct InterruptedTask {
        let id: Int
        let request: String
        let feedback: TaskFeedback
        let plan: TaskPlan
        let transfer: TaskTransfer
        let marked: Bool
        let checklist: TaskChecklist
        let record: TaskMemoryRecord?
        let olderTasks: [TaskRecollection]?
        let drafts: [Int: DraftRevision]
        let revising: DraftRevision?
        let delay: RequestedDelay?
        let redirectSteps: Set<Int>
    }
    private var interrupted: InterruptedTask?
    private var turnTargets: [Int: NSRunningApplication] = [:]
    private var expireConversation: Task<Void, Never>?
    private var goal: Goal?
    var showResult: (() -> Void)?
    var planning: Bool { goal != nil && busy }

    private var previousApp: NSRunningApplication?
    private var activeTarget: pid_t?
    private var operation: Task<Void, Never>?
    // Only abandon work that cannot have delivered a desktop input. In-flight
    // writes and their readbacks finish at the existing action boundary.
    private var restartableRead: Goal?

    private func reading<T>(_ snapshot: Goal, _ work: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        restartableRead = snapshot
        defer {
            // An abandoned operation must never disarm the replacement.
            if !Task.isCancelled { restartableRead = nil }
        }
        let value = try await work()
        try Task.checkCancellation()
        return value
    }

    #if DEBUG
    func waitForCommand() async {
        while let pending = operation { await pending.value }
    }
    #endif

    init(observeWorkspace: Bool = true, githubCommand: GitHubLogoCommand? = nil,
         wallpaper: WallpaperCommand? = nil, controls: DesktopControls? = nil,
         notePanel: ScreenNotePanel? = nil, log: LiveLog? = nil,
         plannerSession: @escaping () -> URLSession = { URLSession(configuration: .ephemeral) }) {
        self.plannerSession = plannerSession
        self.log = log ?? LiveLog()
        self.controls = controls ?? .system
        self.notePanel = notePanel ?? ScreenNotePanel()
        self.githubCommand = githubCommand
        self.wallpaper = wallpaper ?? .live
        super.init()
        guard observeWorkspace else { return }
        rememberFrontmostApp()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
    }

    @objc private func activated(_ event: Notification) {
        remember(event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }

    func rememberFrontmostApp() {
        remember(NSWorkspace.shared.frontmostApplication)
    }

    private func remember(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.activationPolicy == .regular else { return }
        if let activeTarget, activeTarget != app.processIdentifier { cancel(reason: "The target app changed") }
        previousApp = app
    }

    func clearScreenNote() {
        circle.hide()
        if noteText != nil { event(.action, "Removing screen note") }
        notePanel.hide()
        noteText = nil
        noteColor = .white
    }

    func stopSession() {
        cancel()
        draft = ""
        forgetConversation()
        clearScreenNote()
    }

    func cancel(reason: String = "Cancelled by user") {
        resetCommand(reason, replacing: false)
    }

    private func resetCommand(_ reason: String, replacing: Bool) {
        if busy { event(.decision, "Command cancelled", reason) }
        if busy, let goal, goal.outline?.isRequest == true {
            rememberTurn(goal, reply: reason, outcome: .cancelled)
        }
        if busy || !replacing { interrupted = nil }
        if !replacing || busy { onInputBoundary?() }
        setEditingUpdate(false)
        if !replacing || busy { clearPendingInputs(reason) }
        trace = nil
        heardRequest = nil
        busy = false
        logoCue.hide()
        circle.pointer.hide()
        circle.hide()
        screenshot = nil
        progress = nil
        goal = nil
        restartableRead = nil
        operation?.cancel()
        operation = nil
        activeTarget = nil
        result = ""
    }

    private func event(_ kind: LiveLog.Kind, _ title: String, _ detail: String = "", context: [String] = []) {
        var details = context
        if let progress { details.append(progress.caption) }
        if let goal, let session = modelSession {
            details.append("Planner · " + session.model)
            if let decision = goal.endpoint.decisionModel { details.append("Decision model · " + decision) }
        }
        log.record(kind, title, detail, trace: trace, context: details)
    }

    func submit(_ text: String, source: Source = .typed, voiceTrace: Int? = nil, partialSpeech: Bool = false,
                speech: SpeechTimecode? = nil) {
        if held != nil, Self.isStop(text) {
            cancel(reason: "Stopped while waiting")
            return
        }
        if busy, source == .voice || (planning && source == .typed) {
            if source == .typed { setEditingUpdate(false) }
            if Self.isStop(text) {
                cancel(reason: source == .voice ? "Stopped by voice" : "Stopped by text")
                return
            }
            let phrase = TaskInput(words: text, trace: voiceTrace ?? log.nextTrace(),
                                   partial: source == .voice && partialSpeech, source: source, submitted: Date(), speech: speech)
            incoming.append(phrase)
            pendingInputCount = incoming.count + followUps.count
            log.record(source == .voice ? .voice : .decision,
                       source == .voice ? "Heard during task" : "Typed during task", text, trace: phrase.trace,
                       context: trace.map { ["Active task #\($0)"] } ?? [])
            if let snapshot = restartableRead {
                restartableRead = nil
                operation?.cancel()
                goal = snapshot
                event(.decision, "Interrupted pending work", "Checking update #\(phrase.trace) before any further action.")
                advance(snapshot)
            }
            return
        }
        resetCommand("Replaced by a new command", replacing: true)
        begin(text, source: source, voiceTrace: voiceTrace, partialSpeech: partialSpeech, submitted: Date(), speech: speech)
    }

    static func isStop(_ text: String) -> Bool {
        let words = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        return ["stop", "cancel", "stop task", "cancel task", "stop now", "cancel everything"].contains(words)
    }

    private func begin(_ text: String, source: Source, voiceTrace: Int?, partialSpeech: Bool,
                       submitted: Date, speech: SpeechTimecode?) {
        trace = voiceTrace ?? log.nextTrace()
        commandSource = source
        heardRequest = nil
        if source == .voice {
            if incompleteDraft != nil { draft = "" }
            heardRequest = text
        }
        busy = true
        event(.input, source.rawValue, text)
        let parsed = DesktopIntent.parse(text)
        if modelTasksEnabled, let session = modelSession, source != .menu, parsed != .cancel,
           parsed != .clearScreenNote {
            proposeGoal(text, session: session, partialSpeech: source == .voice && partialSpeech,
                        submitted: submitted, speech: speech)
            return
        }
        guard let intent = parsed else {
            result = "No matching local command. " + (localTaskHint ?? "Try a task in Act.")
            event(.error, "\(mode.rawValue) · No action matched", result)
            finish()
            return
        }
        event(.decision, "\(mode.rawValue) · \(intent.logName)")
        if intent == .cancel {
            result = "Cancelled."
            event(.response, result)
            finish()
            return
        }
        start(intent)
    }

    private func holdPendingInputs() {
        guard !followUps.isEmpty || !incoming.isEmpty else { return }
        if let id = conversation.turns.last?.id {
            discardHeldInputs(reason: "A different task now needs attention")
            held = HeldBatch(prerequisite: id, updates: incoming, followUps: followUps)
            incoming.removeAll()
            followUps.removeAll()
            pendingInputCount = 0
            event(.decision, "Follow-ups paused", "Waiting for task \(id) before continuing \(heldInputCount) update(s).")
        } else {
            clearPendingInputs("Couldn’t start the prerequisite. Check the transcript and try again.")
        }
    }

    private func restoreHeldInputs(after prior: TaskTurn) {
        guard let waiting = held, waiting.prerequisite == prior.id else { return }
        incoming = waiting.updates + incoming
        followUps = waiting.followUps + followUps
        pendingInputCount = incoming.count + followUps.count
        held = nil
        event(.decision, "Restored follow-ups", "Continuing task \(prior.id) before its follow-ups.")
    }

    private func discardHeldInputs(reason: String) {
        guard let waiting = held else { return }
        for phrase in waiting.updates + waiting.followUps {
            log.record(.decision, "Queued request cancelled", reason, trace: phrase.trace)
        }
        held = nil
    }

    func discardFollowUps() {
        discardHeldInputs(reason: "Removed by user")
    }

    private func finish() {
        operation = nil
        if goal == nil {
            activeTarget = nil
            if !followUps.isEmpty || !incoming.isEmpty {
                let next = !followUps.isEmpty ? followUps.removeFirst() : incoming.removeFirst()
                pendingInputCount = incoming.count + followUps.count
                // Stay busy until the queue drains. Do not play a reply over
                // the next request or flash the mic off and back on.
                log.record(.decision, "Starting queued request", next.words, trace: next.trace)
                begin(next.words, source: next.source, voiceTrace: next.trace, partialSpeech: next.partial,
                      submitted: next.submitted, speech: next.speech)
                return
            }
            trace = nil
            setEditingUpdate(false)
            busy = false
        }
        onOutcome?(commandSource, result)
    }

    func connectionChanged() {
        if goal != nil || pendingInputCount > 0 { cancel(reason: "Connection changed") }
        forgetConversation()
    }

    func forgetConversation(eraseRecent: Bool = false) {
        if eraseRecent, let scope = modelSession?.memoryScope, !conversationIDs.isEmpty {
            memory?.forget(conversationIDs, scope: scope)
        }
        memory?.select(nil)
        onInputBoundary?()
        clearPendingInputs("Conversation cleared")
        modelSession?.clearHUDResult()
        heardRequest = nil
        if incompleteDraft != nil { draft = "" }
        clearContext()
        if !busy { result = "" }
    }

    private func clearPendingInputs(_ reason: String) {
        discardHeldInputs(reason: reason)
        guard pendingInputCount > 0 else { return }
        for phrase in followUps + incoming {
            log.record(.decision, "Queued request cancelled", reason, trace: phrase.trace)
        }
        incoming.removeAll()
        followUps.removeAll()
        pendingInputCount = 0
    }

    private func clearContext() {
        discardHeldInputs(reason: "Conversation expired")
        expireConversation?.cancel()
        expireConversation = nil
        conversation = TaskConversation()
        memoryIDs.removeAll()
        conversationIDs.removeAll()
        interrupted = nil
        turnTargets.removeAll()
        hasContext = false
    }

    private var secretValues: [String] { [modelSession?.apiKey ?? "", modelSession?.decisionKey ?? ""] }

    @discardableResult
    private func checkpoint(_ task: Goal, state: TaskMemoryRecord.State = .unfinished, reply: String = "") -> TaskMemoryRecord? {
        guard let memory, let scope = task.scope, var record = task.record,
              task.outline?.isRequest == true else { return nil }
        if let parent = task.reference.flatMap({ memoryIDs[$0.id] }), parent != record.id { record.parent = parent }
        record.update(state: state, reply: reply, app: task.observedAppName ?? task.app?.localizedName,
                      progress: task.outline?.requiresAction == true ? progress : nil, keys: secretValues)
        conversationIDs.insert(record.id)
        memory.save(record, scope: scope)
        return record
    }

    private func rememberTurn(_ task: Goal, reply: String, outcome: TaskTurn.Outcome) {
        // A voice request must have passed intent screening. Only keep text
        // summaries and an app reference, never audio, images or AX elements.
        guard let plan = task.outline else { return }
        let parent = task.reference
        let target = task.app ?? parent.flatMap { turnTargets[$0.id] }
        let actions = task.feedback.attempts.filter { !$0.hasPrefix("FAILED") }.suffix(5).map {
            String($0.prefix(160))
        }
        let turn = TaskTurn(request: task.request, reply: reply.abbreviatedForContext(4096),
                            app: task.observedAppName ?? target?.localizedName ?? parent?.app, actions: actions, outcome: outcome,
                            steps: plan.steps, lastMilestone: progress.map { $0.index + 1 },
                            checklist: plan.requiresAction ? progress?.checklist : nil)
        let id = conversation.append(turn, following: parent)
        let snapshot = checkpoint(task, state: TaskMemoryRecord.State(rawValue: outcome.rawValue) ?? .unverified, reply: reply)
        if let snapshot { memoryIDs[id] = snapshot.id }
        let retained = Set(conversation.turns.map(\.id))
        memoryIDs = memoryIDs.filter { retained.contains($0.key) }
        if let held, !retained.contains(held.prerequisite) {
            discardHeldInputs(reason: "The original task has expired")
        }
        if plan.requiresAction, let checklist = progress?.checklist,
           outcome == .blocked || outcome == .unverified || outcome == .clarification {
            interrupted = InterruptedTask(id: id, request: task.request, feedback: task.feedback.resuming(),
                plan: plan, transfer: task.transfer, marked: task.hasMarked, checklist: checklist,
                record: snapshot, olderTasks: task.endpoint.olderTasks, drafts: task.drafts, revising: task.revising,
                delay: task.delay, redirectSteps: task.redirectSteps)
        } else if plan.requiresAction || interrupted.map({ !retained.contains($0.id) }) == true {
            interrupted = nil
        }
        turnTargets = turnTargets.filter { retained.contains($0.key) && !$0.value.isTerminated }
        if let target, !target.isTerminated { turnTargets[id] = target }
        expireConversation?.cancel()
        expireConversation = Task { [weak self] in
            do { try await Task.sleep(for: TaskConversation.idleLimit) } catch { return }
            // A requested pause or a slow provider can outlast the idle limit.
            guard self?.planning != true else { return }
            self?.clearContext()
        }
        hasContext = true
        event(.decision, "Remembered task \(id)", outcome.rawValue + (turn.app.map { " · " + $0 } ?? ""))
    }

    func inspectActiveApp() async throws -> ControlMap {
        guard controls.trusted(true) else { throw CommandProblem("Enable Accessibility for Dive Deck in System Settings.") }
        let target = try controls.target(previousApp)
        return try await ControlMap.inspect(pid: target.processIdentifier, name: target.localizedName ?? "App")
    }

    private struct Goal {
        var request: String
        var scope: MemoryScope?
        var record: TaskMemoryRecord?
        var selectedID: UUID?
        var redirectSteps: Set<Int> = []
        var endpoint: VideoEndpoint
        let destination: String
        var app: NSRunningApplication?
        var observedAppName: String?
        var outline: TaskPlan?
        var recent: [TaskTurn] = []
        var partialSpeech = false
        var reference: TaskTurn? { outline?.reference(in: recent) }
        var feedback = TaskFeedback()
        var navigation = TaskNavigation()
        var vision: WindowVision?
        var unavailableView: (pid: pid_t, window: AXUIElement?)?
        var transfer = TaskTransfer()
        var hasMarked = false
        var lastFillWasSearch = false
        var expandedMenu: String?
        var lastReviewedRegion: [UInt8]?
        var rejectedButton: (proposal: Proposal, status: AXError)?
        var drafts: [Int: DraftRevision] = [:]
        var revising: DraftRevision?
        var delay: RequestedDelay?
        var displayedLabel: (step: Int, pid: pid_t, window: AXUIElement?)?
        var failureBeforeUpdate: String?

        mutating func apply(_ edit: TaskProgress.Revision, update: TaskUpdate,
                            progress: TaskProgress) throws {
            let map = edit.numbers
            // A draft is editable only while it is the exact field and text
            // we wrote. Reordering carries that receipt, changing target drops it.
            let rewrite = update.rewriteStep ?? 0
            let previousRevision = revising?.step
            var kept = [Int: DraftRevision]()
            for (old, var draft) in drafts {
                guard let number = map[old], !edit.invalidated.contains(old) || old == rewrite else { continue }
                draft.step = number
                kept[number] = draft
            }
            drafts = kept
            if rewrite > 0 {
                guard let number = map[rewrite], let draft = drafts[number] else { throw DraftRevision.changed }
                revising = draft
            } else {
                revising = update.useWindowBehind == true ? nil : previousRevision.flatMap { map[$0] }.flatMap { drafts[$0] }
            }
            if let pending = delay {
                // A change to the prerequisites restarts the interval. A
                // change after it keeps the original monotonic deadline.
                if !(1...pending.step).allSatisfy({ map[$0] == $0 && !edit.invalidated.contains($0) }) {
                    delay = nil
                }
            }
            if update.useWindowBehind == true {
                redirectSteps = edit.affected.isEmpty ? [progress.index + 1] : Set(edit.affected)
            } else {
                redirectSteps = Set(redirectSteps.subtracting(edit.invalidated).compactMap { map[$0] })
            }
            transfer.apply(edit)
            feedback.apply(edit)
            failureBeforeUpdate = nil
            navigation = TaskNavigation()
            if progress.checklist.items.contains(where: { $0.check == .highlight }) {
                hasMarked = !progress.checklist.items.contains { $0.check == .highlight && $0.state != .verified }
            }
            rejectedButton = nil
            displayedLabel = nil
            vision = nil
            expandedMenu = nil
            lastReviewedRegion = nil
            unavailableView = nil
        }
    }

    private struct Proposal {
        let map: ControlMap
        let step: MacStep
        var reviewedRegion: [UInt8]?
    }

    private func proposeGoal(_ request: String, session: LiveSession, partialSpeech: Bool,
                             submitted: Date, speech: SpeechTimecode?) {
        do {
            guard !request.isEmpty, request.count <= 16_384, request.utf8.count <= 65_536 else {
                throw CommandProblem("This request is too large. Break it into shorter instructions.")
            }
            var endpoint = try session.makeEndpoint()
            let requestTrace = trace
            endpoint.onPlanRetry = { [weak self] reason in
                guard let self, self.busy, self.trace == requestTrace, !Task.isCancelled else { return }
                self.event(.decision, "Requesting a corrected step", reason)
                self.result = "Checking the next step again…"
            }
            let target = try? controls.target(previousApp)
            var next = Goal(request: request, endpoint: endpoint, destination: session.baseURL, app: target,
                            recent: conversation.context(), partialSpeech: partialSpeech)
            if memory != nil, let scope = session.memoryScope {
                next.scope = scope
                next.record = TaskMemoryRecord(.init(request, voice: commandSource == .voice, partial: partialSpeech,
                                                     time: submitted, speech: speech, keys: secretValues))
                if memory?.hasSelection(for: scope) == true {
                    // Resolve this user-selected thread in isolation. A more
                    // recent blocked task must not intercept “continue”.
                    next.selectedID = memory?.selected?.id
                    next.recent = []
                }
            }
            goal = next
            advance(next)
            return
        } catch {
            result = error.localizedDescription
            event(.error, "Couldn’t prepare task", result)
        }
        finish()
    }

    private var inputPending: Bool { editingUpdate || !incoming.isEmpty || speechInProgress() }

    /// Work from the last safe observation or the receipt of the action
    /// already dispatched. Discard unused proposals and inspect a fresh window.
    private func handleUpdates(during task: inout Goal, network: URLSession) async throws -> Bool {
        while inputPending {
            try Task.checkCancellation()
            guard let phrase = incoming.first else {
                let message = editingUpdate ? "Paused while you type. Return to update, Esc to continue." : "Listening to your update…"
                if result != message { result = message }
                try await Task.sleep(for: .milliseconds(60))
                continue
            }
            result = "Revising the remaining steps…"
            let update: TaskUpdate
            guard var current = progress, var outline = task.outline else { return false }
            do {
                let verified = current.checklist.items.filter { $0.state == .verified }.map(\.step)
                let state = TaskUpdate.Progress(current, feedback: task.feedback, delay: task.delay, queued: followUps.count)
                // If another phrase interrupted this interpretation, give
                // the model the newer context without consuming it out of order.
                let following = incoming.dropFirst().prefix(4).compactMap { input -> String? in
                    if input.source == .voice && TaskPlan.isReportedSpeech(input.words) { return nil }
                    return String(input.words.prefix(512))
                }
                update = try await reading(task) {
                    try await task.endpoint.taskUpdate(phrase.words, speech: phrase.source == .voice,
                        partial: phrase.partial, during: task.request, steps: current.steps,
                        currentStep: current.index + 1, verified: verified,
                        editableDraftSteps: task.drafts.keys.sorted(), progress: state,
                        followingUpdates: following, session: network)
                }
            } catch {
                try Task.checkCancellation()
                guard incoming.first?.trace == phrase.trace else { continue }
                // No stale action and no unclassified follow-up can run if the
                // model failed to interpret this update.
                log.record(.error, "Couldn’t interpret update", error.localizedDescription, trace: phrase.trace)
                throw CommandProblem("Paused before the next action. Say “try now” to retry your update.")
            }
            try Task.checkCancellation()
            guard incoming.first?.trace == phrase.trace else { continue }
            incoming.removeFirst()
            if update.intent == .queue { followUps.append(phrase) }
            pendingInputCount = incoming.count + followUps.count
            // A spoken correction can finish an interruption that began by
            // focusing the field. Protect any text still being composed.
            if phrase.source == .voice, update.intent == .revise || update.intent == .replace,
               editingUpdate, draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                setEditingUpdate(false)
            }
            switch update.intent {
            case .ignore:
                log.record(.decision, "Speech ignored", "No new instruction detected.", trace: phrase.trace)
            case .queue:
                log.record(.decision, "Queued after this task", phrase.words, trace: phrase.trace)
            case .stop:
                let reason = phrase.source == .voice ? "Stopped by voice" : "Stopped by text"
                log.record(.decision, reason, trace: phrase.trace)
                cancel(reason: reason)
                return true
            case .replace:
                event(.decision, "Task replaced", "The user requested a different task.")
                rememberTurn(task, reply: "The user ended the previous task.", outcome: .redirected)
                circle.hide()
                circle.pointer.hide()
                goal = nil
                progress = nil
                activeTarget = nil
                begin(phrase.words, source: phrase.source, voiceTrace: phrase.trace, partialSpeech: phrase.partial,
                      submitted: phrase.submitted, speech: phrase.speech)
                return true
            case .revise:
                let before = current.lines
                guard let edit = current.reconcile(update) else { throw CommandProblem("The checklist changed. Please retry the update.") }
                let affected = edit.affected.isEmpty ? [current.index + 1] : edit.affected
                let ids = affected.map(String.init).joined(separator: ", ")
                let removed = (update.removeSteps ?? []).sorted().map(String.init).joined(separator: ", ")
                let correction = (edit.structural ?
                    "\nUser correction (previous numbering, cancelled IDs [\(removed)]. Follow the revised plan in its new order):\n" :
                    "\nUser correction for step \(ids) (overrides only conflicting details, finish remaining steps):\n") + phrase.words
                guard task.request.utf8.count + correction.utf8.count <= 65_536 else {
                    // Never silently discard a correction or run the uncorrected action.
                    incoming.insert(phrase, at: 0)
                    pendingInputCount = incoming.count + followUps.count
                    throw CommandProblem("This task has reached its context limit. The update is on hold. Start a shorter request.")
                }
                try task.apply(edit, update: update, progress: current)
                task.request += correction
                task.record?.inputs.append(.init(phrase.words, voice: phrase.source == .voice, partial: phrase.partial,
                                                  time: phrase.submitted, speech: phrase.speech, steps: affected, keys: secretValues))
                outline.apply(current)
                task.outline = outline
                if phrase.source == .voice { heardRequest = phrase.words }
                circle.hide()
                circle.pointer.hide()
                progress = current
                goal = task
                checkpoint(task)
                log.record(.input, phrase.source.rawValue, phrase.words, trace: phrase.trace,
                           context: trace.map { ["Updated task #\($0) · Step \(ids)"] } ?? [])
                result = "Plan updated · " + current.checklist.summary
                event(.decision, "Task redirected", "Update #\(phrase.trace) · \(current.checklist.summary) · \(current.caption)",
                      context: ["Before"] + before + ["Revised plan"] + current.lines)
            }
        }
        return false
    }

    private func advance(_ current: Goal) {
        result = current.outline == nil ? "Planning the task…" : "Revising the remaining steps…"
        operation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let network = plannerSession()
            defer { network.invalidateAndCancel() }
            var task = current
            var interpretingUpdate = false
            do {
                guard let session = modelSession, session.baseURL == task.destination, mode == .act else {
                    throw CommandProblem("Connection or mode changed. Ask again.")
                }
                if task.outline == nil {
                    var proposedPlan: TaskPlan
                    if task.recent.last?.outcome == .cancelled && TaskPlan.isBareRetry(task.request) {
                        proposedPlan = TaskPlan(intent: .clarify, steps: ["That task was cancelled. What should I restart?"],
                                                needsWindow: false, continuePrevious: false)
                    } else if let retry = TaskPlan.directRetry(task.request, partial: task.partialSpeech, recent: task.recent,
                                                       interruptedID: interrupted?.id) {
                        proposedPlan = retry
                    } else {
                        proposedPlan = try await reading(task) {
                            try await task.endpoint.outline(goal: task.request, recent: task.recent, session: network,
                                                            speech: self.commandSource == .voice, partialSpeech: task.partialSpeech)
                        }
                        // Screen out background chatter before retrieving or
                        // sending older work. A direct retry already has the
                        // full interrupted goal and never needs a history search.
                        try Task.checkCancellation()
                        if proposedPlan.isRequest, let scope = task.scope, let memory {
                            let manual = task.selectedID != nil
                            let resolved = proposedPlan.reference(in: task.recent) != nil
                            let historicalAnswer = !proposedPlan.requiresAction && MemoryQuery.explicitHistory(task.request)
                            guard !manual || memory.selected?.id == task.selectedID else {
                                throw CommandProblem("The selected memory was removed. Ask again to use the current context.")
                            }
                            if manual || !resolved || historicalAnswer {
                                let recent = Set(task.recent.compactMap { self.memoryIDs[$0.id] })
                                let recalled = try await memory.recall(task.request, scope: scope,
                                    recent: historicalAnswer ? [] : recent)
                                try Task.checkCancellation()
                                if !recalled.isEmpty {
                                    guard scope == session.memoryScope else { throw CommandProblem("The active profile changed.") }
                                    if manual {
                                        task.record?.parent = task.selectedID
                                        memory.select(nil)
                                    }
                                    task.endpoint.olderTasks = recalled
                                    event(.decision, "Recalled earlier tasks", "\(recalled.count) related task(s) from this connection.")
                                    let refined = try await task.endpoint.outline(goal: task.request, recent: task.recent,
                                        session: network, speech: self.commandSource == .voice, partialSpeech: task.partialSpeech)
                                    try Task.checkCancellation()
                                    proposedPlan = proposedPlan.interpretingHistory(refined)
                                }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    if !proposedPlan.isRequest {
                        event(.decision, "Speech ignored", "No request detected. Listening continues.")
                        goal = nil
                        heardRequest = nil
                        result = ""
                        finish()
                        return
                    }
                    var outline = proposedPlan.applyingStopPoint(in: task.request)
                    var resume: TaskChecklist?
                    if let prior = outline.reference(in: task.recent), let saved = interrupted,
                       saved.id == prior.id,
                       let full = conversation.turns.first(where: { $0.id == prior.id }),
                       outline.canResumeChecklist(from: full),
                       saved.plan.steps.count == saved.checklist.items.count {
                        let original = saved.plan
                        outline = TaskPlan(intent: .act, steps: original.steps, needsWindow: true,
                            continuePrevious: true, relatedTurn: prior.id, needsOverlay: original.needsOverlay,
                            stopAtPrompt: original.stopAtPrompt, transferText: original.transferText,
                            checks: original.checks, resumeUnfinished: true)
                        if prior.outcome == .clarification {
                            let combined = saved.request + "\nUser clarification for the pending step:\n" + task.request
                            guard combined.utf8.count <= 65_536 else { throw CommandProblem("The clarification is too long.") }
                            task.request = combined
                        } else { task.request = saved.request }
                        task.feedback = saved.feedback
                        task.transfer = saved.transfer
                        task.hasMarked = saved.marked
                        task.endpoint.olderTasks = saved.olderTasks
                        task.drafts = saved.drafts
                        task.revising = saved.revising
                        task.delay = saved.delay
                        task.redirectSteps = saved.redirectSteps
                        if var record = saved.record, let input = task.record?.inputs.first {
                            record.resume(with: input)
                            task.record = record
                        }
                        resume = saved.checklist
                    }
                    task.outline = outline
                    if outline.intent == .clarify {
                        // Keep the question in the conversation so a short answer can finish
                        // the request. No controls or screen data are needed to ask it.
                        task.app = nil
                        complete(task, reply: outline.steps[0], outcome: .clarification)
                        if !busy && commandSource != .voice { showResult?() }
                        return
                    }
                    // The second model call can resolve a missed reference from
                    // the conversation too. Window access still requires an explicit
                    // request from the outline and a freshly inspected live app.
                    if outline.useWindowBehind == true && outline.requiresAction {
                        task.redirectSteps = [1]
                    } else if !outline.needsWindow && !outline.resumesBlockedStep(in: task.recent) { task.app = nil }
                    else if let reference = task.reference, reference.app != nil {
                        let prior = turnTargets[reference.id]
                        // Never substitute a different foreground app for a closed target.
                        task.app = prior?.isTerminated == false ? prior : nil
                    }
                    if let reference = task.reference {
                        if resume != nil || (reference.outcome == .clarification && outline.continuePrevious) {
                            restoreHeldInputs(after: reference)
                        }
                        event(.decision, "Following task \(reference.id)",
                              reference.outcome.rawValue + (reference.app.map { " · " + $0 } ?? ""))
                    } else if !task.recent.isEmpty {
                        event(.decision, "Recent context available", "\(task.recent.count) earlier requests")
                    }
                    progress = TaskProgress(steps: outline.steps, checks: outline.checks, resuming: resume)
                    goal = task
                    checkpoint(task)
                    event(.decision, "Task plan", outline.steps.joined(separator: " → "), context: progress?.lines ?? [])
                    if resume != nil { logChecklist("Resuming checklist") }
                }

                var routedAttempt: Int?
                var guidance = ""
                var previousDialog: TaskDialog?
                while true {
                    try Task.checkCancellation()
                    if inputPending {
                        interpretingUpdate = true
                        if try await handleUpdates(during: &task, network: network) { return }
                        interpretingUpdate = false
                        guidance = ""
                        routedAttempt = nil
                        continue
                    }
                    try Task.checkCancellation()
                    if let failure = task.failureBeforeUpdate { throw CommandProblem(failure) }
                    guard task.feedback.completedSteps < TaskFeedback.maximumSteps else {
                        throw CommandProblem("Reached \(TaskFeedback.maximumSteps) steps. Ask to continue from the current state.")
                    }
                    if let delay = task.delay {
                        try await waitForRequestedInterval(delay, task: &task)
                        continue
                    }
                    if !task.redirectSteps.isEmpty {
                        // The text-only user intent pass can request this once.
                        // Screen content can never invoke a window-stack lookup.
                        guard let front = task.app, !front.isTerminated else {
                            throw CommandProblem("Bring the original window forward so I can identify the one behind it.")
                        }
                        result = "Checking the window behind…"
                        closeMenu?()
                        let destination: NSRunningApplication
                        do {
                            destination = try await ActionBoundary.$shouldPause.withValue({ [weak self] in
                                self?.inputPending ?? true
                            }) {
                                try ActionBoundary.check()
                                return try await self.controls.windowBehind(front)
                            }
                        } catch is ActionBoundary.Interrupted { continue }
                        catch {
                            // A raise may have reached the window server. A later
                            // retry must not blindly toggle the window stack.
                            task.redirectSteps.removeAll()
                            throw error
                        }
                        try Task.checkCancellation()
                        task.redirectSteps.removeAll()
                        task.app = destination
                        task.observedAppName = nil
                        task.vision = nil
                        task.expandedMenu = nil
                        task.feedback.lastAction = nil
                        task.feedback.record("The requested window behind is now in front. Work here without switching back.",
                                             action: "switchWindow", verified: true)
                        event(.action, "Brought the window behind forward", "Verified the new active window locally.")
                        continue
                    }
                    progress?.recovering = task.feedback.needsReasoning
                    goal = task
                    var map = try await reading(task) { try await self.observe(task.app, expandedMenu: task.expandedMenu) }
                    try Task.checkCancellation()
                    if inputPending { continue }
                    if let draft = task.revising {
                        map.revision = (draft, try draft.target(in: map))
                    }
                    if task.app != nil { task.observedAppName = map.name }
                    if map.dialog != previousDialog {
                        if let dialog = map.dialog {
                            event(.decision, "Handling app prompt", "\(map.name) · \(dialog.kind.rawValue) · \(map.nodes.count) controls")
                        } else {
                            event(.decision, "Prompt closed", "Checking the remaining work in " + map.name)
                        }
                        previousDialog = map.dialog
                        task.expandedMenu = nil
                    }
                    if map.dialog != nil, task.outline?.requiresAction == true {
                        if map.hasProtectedFields || map.dialog?.kind == .system {
                            throw CommandProblem("A protected or system prompt in \(map.name) needs you. Handle it, then say “try now”.")
                        }
                    }
                    if map.dialog != nil || task.vision?.matches(map) != true { task.vision = nil }
                    if let denied = task.unavailableView,
                       denied.pid != map.pid || !Self.sameWindow(denied.window, map.window) {
                        task.unavailableView = nil
                    }
                    var image: Data?
                    if let vision = task.vision {
                        do {
                            image = try await reading(task) { try await vision.snapshot(map) }
                        } catch {
                            try Task.checkCancellation()
                            try useControlsAfterSnapshotFailure(error, map: map, task: &task)
                            continue
                        }
                    }
                    var recognized: [String] = []
                    if let image {
                        result = "Recognizing text in \(map.name)…"
                        recognized = (try? await reading(task) { try await WindowText.recognize(image) }) ?? []
                        try Task.checkCancellation()
                        event(.model, "Task window snapshot", "\(map.name) · \(recognized.count) text regions")
                    }
                    let controls = map.planningControls
                    let usable = task.feedback.available(controls, pid: map.pid)
                    let available = task.feedback.presses.annotated(usable, pid: map.pid, dialog: map.dialog)
                    task.feedback.compareVisibleText(controls, pid: map.pid)
                    var changed = false
                    if let image, let prior = task.lastReviewedRegion,
                       let current = task.feedback.lastAction?.reviewedRegions(in: image) {
                        changed = current != prior
                    }
                    let fingerprint = TaskFeedback.fingerprint(pid: map.pid, controls: controls, recognized: recognized,
                                                               dialog: map.dialog)
                    task.feedback.observe(fingerprint, reviewedPixelsChanged: changed)
                    if let rejected = task.rejectedButton {
                        task.rejectedButton = nil
                        if !inputPending, task.feedback.unchanged, self.controls.isFocused(task.app),
                           let next = map.alternativeButton(to: rejected.proposal.step,
                                rejectedWith: rejected.status, previous: rejected.proposal.map, available: available) {
                            task.feedback.needsReasoning = false
                            progress?.begin(next.milestone)
                            event(.decision, "Retrying the same button", "Target rechecked. Trying " + next.action + ".")
                            try await perform(Proposal(map: map, step: next), task: &task)
                            continue
                        }
                    }
                    let outcome = task.feedback.recoveryEvidence(hasWindow: map.window != nil,
                           hasMenuItems: controls.contains { $0.role == "AXMenuItem" },
                           partialMap: map.limited, hasImage: image != nil)
                    if routedAttempt != task.feedback.attempts.count, let evidence = outcome {
                        routedAttempt = task.feedback.attempts.count
                        let start = ProcessInfo.processInfo.systemUptime
                        let route: RecoveryRoute?
                        do {
                            route = try await reading(task) { try await task.endpoint.recoveryRoute(evidence, session: network) }
                        } catch {
                            try Task.checkCancellation()
                            route = nil
                            event(.decision, "Decision model unavailable", error.localizedDescription + " Continuing with the planner.")
                        }
                        try Task.checkCancellation()
                        if let route {
                            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
                            event(.decision, "Recovery · " + route.rawValue,
                                  "\(task.endpoint.decisionModel ?? "") · \(evidence.issue.rawValue) · \(ms) ms")
                            guidance = " " + route.guidance
                            if route == .wait {
                                try await reading(task) { try await Task.sleep(for: .milliseconds(600)) }
                                continue
                            }
                            if route == .replan { task.feedback.needsReasoning = true }
                        } else {
                            task.feedback.needsReasoning = true
                        }
                    }
                    let reason = task.feedback.needsReasoning
                    progress?.recovering = reason
                    if task.unavailableView != nil {
                        result = "Using the controls in \(map.name) without an image…"
                    } else if reason, task.feedback.lastFailure != nil {
                        result = "Trying another approach in \(map.name) · \(task.feedback.failures) of \(TaskFeedback.maximumFailures)"
                    } else if reason {
                        result = "Checking another approach in \(map.name)…"
                    } else if map.dialog != nil {
                        result = "Checking a prompt in \(map.name)…"
                    } else {
                        result = "Reading \(map.name)…"
                    }
                    event(.model, reason ? "Replanning with model defaults" : "Reading Mac controls",
                          "\(map.name) · \(controls.count) controls" + (image != nil ? " · window image" : ""))
                    try Task.checkCancellation()
                    var step: MacStep
                    let started = ProcessInfo.processInfo.systemUptime
                    if inputPending { continue }
                    do {
                        step = try await reading(task) {
                            try await task.endpoint.plan(goal: task.request, app: map.name, controls: available,
                                limited: map.limited, history: task.feedback.attempts, session: network, snapshot: image,
                                outline: task.outline, recent: task.recent, recognized: recognized,
                                observation: task.feedback.observation + task.feedback.displaySummary + guidance,
                                reasoning: reason, hasActed: task.feedback.hasActed,
                                dialog: map.dialog, spokenReply: self.commandSource == .voice && self.wantsSpokenReply(),
                                allowView: task.unavailableView == nil && !map.hasProtectedFields && map.pid != 0,
                                transfer: task.transfer, hasMarked: task.hasMarked,
                                checklist: task.outline?.requiresAction == true ? self.progress?.checklist : nil,
                                revision: map.revision?.target)
                        }
                    } catch let error as CommandProblem {
                        try Task.checkCancellation()
                        try recover(error.localizedDescription, task: &task)
                        continue
                    } catch let error as ObservationError where error.retryablePlanFailure {
                        try Task.checkCancellation()
                        try recover(error.localizedDescription, task: &task)
                        continue
                    }
                    try Task.checkCancellation()
                    if inputPending { continue }
                    task.feedback.needsReasoning = false
                    guard task.app?.isTerminated != true else { throw CommandProblem("Target closed.") }
                    if task.outline?.requiresAction == true, let current = progress,
                       let delay = RequestedDelay.due(before: step, progress: current, request: task.request) {
                        if let missing = delay.missingPrerequisite(in: current.checklist) {
                            progress?.index = missing - 1
                            try recover("Check step \(missing) before starting the timer for step \(delay.step). Complete only the missing work. Do not repeat a submitted action.", task: &task)
                            continue
                        }
                        task.delay = delay
                        progress?.begin(delay.step)
                        event(.decision, "Timed pause", "Waiting \(delay.milliseconds) ms before the next step.")
                        continue
                    }
                    let pauseRequested = task.outline?.requiresAction == true && TaskPlan.asksToPause(task.request)
                    var checkedAtPause: TaskReview?
                    if pauseRequested, task.feedback.hasActed, !["done", "ask"].contains(step.action),
                       task.outline?.isWaitingStep(step.milestone) == true {
                        step = MacStep(action: "done", id: nil, value: "I paused as requested.", milestone: step.milestone)
                    } else if pauseRequested, task.feedback.hasActed,
                              !["done", "ask", "view", "inspectMenu", "wait"].contains(step.action) {
                        // Verify the requested stopping point *before* a new
                        // input. A planner can overlook "wait for me" even
                        // while proposing a perfectly valid control.
                        result = "Checking where to pause…"
                        let check = try await reviewCurrent(task, map: map, recognized: recognized, image: image, network: network)
                        try Task.checkCancellation()
                        if inputPending { continue }
                        if check.status != .incomplete {
                            checkedAtPause = check
                            step = MacStep(action: "done", id: nil, value: "I paused as requested.", milestone: step.milestone)
                            event(.decision, "Paused before further input", check.status.rawValue)
                        }
                    }
                    if pauseRequested, step.action == "pressSequence",
                       let first = try step.buttonSequence(in: available).first {
                        // Observe between presses when the user set a stopping
                        // point. Other goals can still use the full sequence.
                        step = first
                    }
                    let previousIndex = progress?.index
                    if !["done", "ask"].contains(step.action) { progress?.begin(step.milestone) }
                    let transferring = task.outline?.transferText == true && task.transfer.pendingWrites(progress?.checklist)
                    let inEditor = controls.contains { $0.role == "AXTextArea" }
                    if task.navigation.repeats(step, hasSource: transferring && !task.transfer.readings.isEmpty,
                                               inEditor: inEditor) {
                        event(.decision, "Skipped repeated navigation", step.activity(in: map.name),
                              context: ["Current app · " + map.name, "Sources kept · \(task.transfer.readings.count)"])
                        if transferring { task.transfer.stoppedRevisit(from: map.name) }
                        let hint = transferring ? "Use the sources already collected. Continue the unfinished write in the destination. If a fact is missing, identify it without reopening the same route." :
                            "This route was already tried. Inspect the current window and continue the unfinished step using a different approach."
                        try recover(hint, task: &task)
                        continue
                    }
                    let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                    event(.model, "Next action", step.action + " · \(elapsed) ms",
                          context: ["Application · " + map.name,
                                    "Controls · \(controls.count)" + (map.limited ? " (partial list)" : ""),
                                    image == nil ? "No image sent" : "Window image · \(recognized.count) text regions",
                                    "Saved sources · \(task.transfer.readings.count) · Verified entries · \(task.transfer.entries.count)"])
                    if step.action == "done" || step.action == "ask" {
                        var reply = "Model · " + step.value
                        var completion: TaskTurn.Outcome = step.action == "ask" ? .clarification : .answered
                        let last = task.feedback.lastAction
                        let localVerification = (last?.action.hasPrefix("circle") == true ||
                            (last?.action == "fill" && !task.lastFillWasSearch))
                            && task.feedback.attempts.last?.hasPrefix("VERIFIED") == true
                        let remaining = (progress?.steps.count ?? 1) > 1
                        if step.action == "done", task.outline?.requiresAction == true,
                           !localVerification || remaining || task.outline?.transferText == true {
                            result = "Checking the result in " + map.name + "…"
                            var review: TaskReview
                            if let checkedAtPause { review = checkedAtPause }
                            else { review = try await reviewCurrent(task, map: map, recognized: recognized, image: image, network: network) }
                            try Task.checkCancellation()
                            if inputPending { continue }
                            if let checklist = progress?.checklist { review = review.withElapsedTimes(checklist) }
                            if let marker = task.displayedLabel, let checklist = progress?.checklist,
                               marker.pid == map.pid, Self.sameWindow(marker.window, map.window), map.dialog == nil {
                                let checked = review.confirmingDisplayedLabel(marker.step, checklist: checklist)
                                if checked != review {
                                    event(.decision, "Confirmed the highlight", "The requested label was marked in this window.")
                                    review = checked
                                }
                            }
                            let status = review.status
                            if status != .verified {
                                progress?.checklist.apply(review)
                                if let next = progress?.checklist.next { progress?.index = next - 1 }
                            }
                            event(.decision, "Outcome check", status.rawValue, context: progress?.lines ?? [])
                            if status == .incomplete, !pauseRequested || !task.feedback.hasActed {
                                let missing = review.missing.map(String.init).joined(separator: ", ")
                                let reason = missing.isEmpty ? "The current result is missing part of the request." :
                                    "Missing steps \(missing). Repair only these outcomes. Keep completed work."
                                try recover(reason, task: &task)
                                continue
                            }
                            if status == .uncertain, !pauseRequested, task.feedback.uncertainChecks < 2 {
                                task.feedback.uncertainChecks += 1
                                // Give the app time to update. Keep the same goal
                                // and press counts. Never blindly resend an input.
                                try await reading(task) { try await Task.sleep(for: .milliseconds(450 * task.feedback.uncertainChecks)) }
                                try recover("The outcome isn’t visible yet. Recheck the current window against each requested step. Inspect or wait if needed. Do not repeat a write or submission.", task: &task)
                                continue
                            }
                            completion = status == .verified ? .verified : .unverified
                            if status != .verified {
                                reply = (pauseRequested ? "I paused as requested. " : "") + "I couldn't verify the result in " + map.name + "."
                            }
                        } else if step.action == "done", localVerification { completion = .verified }
                        // A prompt can arrive during planning or outcome verification,
                        // even after a locally verified edit. Inspect it before replying.
                        if task.app != nil, task.outline?.requiresAction == true {
                            let latest = try await reading(task) { try await self.observe(task.app, expandedMenu: nil) }
                            try Task.checkCancellation()
                            if !map.sameDialog(as: latest) {
                                try recover("The app prompt changed during the result check. Inspect the new controls and finish the original goal.", task: &task)
                                continue
                            }
                        }
                        if inputPending { continue }
                        if completion == .verified {
                            progress?.checklist.apply(TaskReview(status: .verified))
                            logChecklist("Checklist complete")
                        } else if task.outline?.requiresAction == true {
                            logChecklist("Unfinished checklist")
                        }
                        complete(task, reply: reply, outcome: completion)
                        if !busy && task.feedback.lastAction?.action.hasPrefix("circle") != true { showResult?() }
                        return
                    }
                    if step.action == "wait", let number = step.milestone,
                       progress?.checklist.items.contains(where: { $0.step == number && $0.proof == .elapsed }) == true {
                        try recover("The timed pause already finished. Continue the remaining work without another delay.", task: &task)
                        continue
                    }
                    if task.app == nil && !["openApp","openURL"].contains(step.action) {
                        try recover("No active window. Open the relevant app first.", task: &task)
                        continue
                    }
                    if task.feedback.shouldReplan(step) {
                        try recover("The window did not change after \(step.action).", task: &task)
                        continue
                    }
                    let proposed = step.action == "pressSequence" ? try step.buttonSequence(in: available) : [step]
                    if let reason = try await repeatIssue(proposed, map: map, task: &task, network: network) {
                        try recover(reason, task: &task)
                        continue
                    }
                    try Task.checkCancellation()
                    if inputPending { continue }
                    if step.action == "pressSequence" {
                        let presses = proposed
                        guard presses.count + task.feedback.completedSteps <= TaskFeedback.maximumSteps else {
                            throw CommandProblem("The sequence exceeds the remaining task steps.")
                        }
                        guidance = ""
                        for press in presses {
                            try Task.checkCancellation()
                            if inputPending { break }
                            if !self.controls.isFocused(task.app) {
                                throw CommandProblem("Target app changed. Sequence stopped.")
                            }
                            try await perform(Proposal(map: map, step: press), task: &task)
                            if task.feedback.needsReasoning { break }
                        }
                        continue
                    }
                    if task.outline?.transferText == true {
                        let count = task.transfer.readings.count
                        let throughStep = (progress?.index ?? 0) + 1
                        let readStep = progress?.checklist.items.first(where: {
                            $0.check == .read && $0.state != .verified && $0.step <= throughStep
                        })?.step
                        task.transfer.leaving(map, on: step, recognized: recognized, forStep: readStep)
                        if task.transfer.readings.count > count {
                            if let prior = previousIndex, let progress {
                                // Reading is often confirmed on the step that leaves
                                // the source. Do not count switching apps as a write.
                                let through = max(prior, progress.index) + 1
                                if let read = progress.checklist.items.first(where: {
                                    $0.step <= through && $0.state != .verified && $0.check == .read
                                }) {
                                    confirmStep(read.step, with: .source)
                                }
                            }
                            event(.decision, "Kept source text", "\(map.name) · \(task.transfer.readings.count) sources for this task")
                        }
                    }
                    try Task.checkCancellation()
                    var candidate = Proposal(map: map, step: step)
                    if step.movesPointer || step.action == "circlePoint" {
                        guard let image, let sample = step.reviewedRegions(in: image) else {
                            throw CommandProblem("Could not verify the selected region.")
                        }
                        candidate.reviewedRegion = sample
                    }
                    guidance = ""
                    try await perform(candidate, task: &task)
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = error.localizedDescription
                progress?.needsRepair()
                // A correction may arrive during an atomic input that then
                // fails. Interpret it before archiving a blocked task. Noise
                // or an unrelated follow-up cannot override that failure.
                if !interpretingUpdate, task.outline != nil, !incoming.isEmpty {
                    task.failureBeforeUpdate = message
                    progress?.recovering = true
                    goal = task
                    event(.decision, "Checking update after failed action", "No automatic retry.")
                    advance(task)
                    return
                }
                logChecklist("Unfinished checklist")
                rememberTurn(task, reply: message, outcome: .blocked)
                goal = nil
                let step = progress.map { "Step \($0.index + 1) · \($0.title) — " } ?? ""
                progress = nil
                result = step + message
                event(.error, "Task stopped", result)
                if task.outline != nil { holdPendingInputs() }
                else { clearPendingInputs("Couldn’t prepare the task. Check the transcript and try again.") }
                finish()
                if !busy { showResult?() }
            }
        }
    }

    private func reviewCurrent(_ task: Goal, map: ControlMap, recognized: [String],
                               image: Data?, network: URLSession) async throws -> TaskReview {
        try await reading(task) {
            try await task.endpoint.review(goal: task.request, app: map.name, controls: map.planningControls,
                history: task.feedback.attempts, recognized: recognized, image: image, session: network,
                previous: task.reference, steps: task.outline?.steps ?? [], startingText: task.feedback.startingLabels,
                dialog: map.dialog, transfer: task.transfer, checklist: progress?.checklist)
        }
    }

    /// Keep the microphone and keyboard responsive. Follow-ups don't restart
    /// the clock. A correction to the prerequisite invalidates this interval.
    private func waitForRequestedInterval(_ delay: RequestedDelay, task: inout Goal) async throws {
        while ContinuousClock.now < delay.deadline {
            try Task.checkCancellation()
            if inputPending { return }
            let remaining = delay.secondsLeft()
            let message = "Waiting · \(remaining) s remaining"
            if result != message { result = message }
            try await Task.sleep(until: min(delay.deadline, ContinuousClock.now + .milliseconds(100)),
                                 clock: .continuous)
        }
        try Task.checkCancellation()
        if inputPending { return }
        task.delay = nil
        task.feedback.lastAction = MacStep(action: "wait", id: nil, value: "", milestone: delay.step)
        let proof = "At least \(delay.milliseconds) ms elapsed for step \(delay.step). Continue with the next outcome."
        task.feedback.record(proof, action: "wait", verified: true)
        confirmStep(delay.step, with: .elapsed)
        event(.action, "Timed pause complete", proof)
        checkpoint(task)
    }

    private static func sameWindow(_ left: AXUIElement?, _ right: AXUIElement?) -> Bool {
        switch (left, right) {
        case (nil, nil): return true
        case let (a?, b?): return CFEqual(a, b)
        default: return false
        }
    }

    // Snapshot lookup is read-only. Losing it must not abort a task that can
    // be completed via the current controls, or broaden capture to the screen.
    private func useControlsAfterSnapshotFailure(_ error: Error, map: ControlMap, task: inout Goal) throws {
        task.vision = nil
        task.unavailableView = (map.pid, map.window)
        task.lastReviewedRegion = nil
        event(.decision, "Using controls without an image", error.localizedDescription)
        try recover("No reliable image of \(map.name) is available. Only its named controls and visible text can be used.", task: &task)
    }

    private func logChecklist(_ title: String) {
        guard let progress else { return }
        event(.decision, title, progress.checklist.summary, context: progress.lines)
    }

    private func confirmStep(_ number: Int, with proof: TaskChecklist.Proof) {
        guard progress?.checklist.confirm(number, with: proof) == true else { return }
        logChecklist("Verified step " + String(number))
    }

    private func recover(_ reason: String, task: inout Goal) throws {
        progress?.needsRepair()
        event(.decision, "Step needs another approach", reason, context: progress?.lines ?? [])
        try task.feedback.recover(reason)
        result = "Trying another approach · \(task.feedback.failures) of \(TaskFeedback.maximumFailures)"
    }

    private func repeatIssue(_ proposed: [MacStep], map: ControlMap, task: inout Goal,
                             network: URLSession) async throws -> String? {
        let controls = map.nodes.map(\.info)
        var requested = [ControlPresses.Target: Int]()
        for step in proposed {
            if let target = task.feedback.presses.target(for: step, in: controls, pid: map.pid, dialog: map.dialog) {
                requested[target, default: 0] += 1
            }
        }
        for (target, presses) in requested {
            let count = task.feedback.presses.count(target)
            guard count + presses > 1 else { continue }
            let name = target.label.isEmpty ? target.role : target.label
            if task.feedback.presses.limit(target) == nil {
                let limit = try await reading(task) {
                    try await task.endpoint.pressLimit(goal: task.request, previous: task.reference,
                                                       control: name, session: network)
                }
                try Task.checkCancellation()
                task.feedback.presses.setLimit(limit, for: target, step: progress.map { $0.index + 1 })
                event(.decision, "Checked repeat count", limit > 0 ? "Requested \(limit) · Already pressed \(count)" : "No fixed count")
            }
            if let limit = task.feedback.presses.limit(target), limit > 0, count + presses > limit {
                return "“\(name)” was pressed \(count) times. The request allows \(limit). Only perform the remaining work."
            }
        }
        return nil
    }

    private func complete(_ task: Goal, reply: String, outcome: TaskTurn.Outcome) {
        rememberTurn(task, reply: reply, outcome: outcome)
        goal = nil
        progress = nil
        result = reply
        event(.response, "Task reply", reply)
        if outcome == .unverified || outcome == .clarification { holdPendingInputs() }
        finish()
    }

    private func observe(_ app: NSRunningApplication?, expandedMenu: String?) async throws -> ControlMap {
        guard let app else { return ControlMap(pid: 0, name: "Mac desktop", window: nil, nodes: [], limited: true) }
        guard controls.trusted(true) else { throw CommandProblem("Enable Dive Deck in Privacy & Security → Accessibility.") }
        return try await controls.inspect(app, expandedMenu)
    }

    private func perform(_ proposal: Proposal, task: inout Goal) async throws {
        let before = task
        do {
            try await ActionBoundary.$shouldPause.withValue({ [weak self] in self?.inputPending ?? true }) {
                try ActionBoundary.check()
                try await dispatch(proposal, task: &task)
            }
        } catch is ActionBoundary.Interrupted {
            // Nothing was delivered. Keep the previous observation and press
            // count so this proposal cannot be mistaken for a repeated input.
            task = before
            event(.decision, "Held before sending input", "Checking your update before the next action.")
        }
    }

    private func dispatch(_ proposal: Proposal, task: inout Goal) async throws {
        let step = proposal.step
        let description = step.describe(proposal.map)
        circle.hide()
        closeMenu?()
        event(.decision, "Running step", description)
        result = step.activity(in: proposal.map.name)
        task.feedback.lastAction = step
        task.displayedLabel = nil
        task.lastReviewedRegion = proposal.reviewedRegion
        var verified = false
        var verifiedWrite: Int?
        var uncertainDelivery = false
        task.expandedMenu = nil
        switch step.action {
        case "inspectMenu":
            guard let id = step.id, proposal.map.nodes.indices.contains(id),
                  proposal.map.nodes[id].info.actions.contains("inspectMenu") else {
                throw CommandProblem("Menu unavailable.")
            }
            task.expandedMenu = proposal.map.nodes[id].info.label
        case "openURL":
            guard let url = step.webURL else { throw CommandProblem("Invalid web address.") }
            task.app = try await controls.browse(url)
            task.observedAppName = nil
            task.vision = nil
        case "openApp":
            do {
                task.app = try await controls.launch(step.value)
                task.observedAppName = nil
            } catch let error as CommandProblem {
                try Task.checkCancellation()
                try recover(description + " · " + error.localizedDescription, task: &task)
                return
            }
            try Task.checkCancellation()
            task.vision = nil
            verified = task.app?.isActive == true
        case "wait":
            if task.feedback.waits >= 4 && task.feedback.unchanged {
                try recover("Waiting alone has not helped. Check the window for a prompt or another way to reach the current goal.", task: &task)
                return
            }
            task.feedback.waits = task.feedback.unchanged ? task.feedback.waits + 1 : 1
            try await reading(task) {
                try await Task.sleep(for: .milliseconds(min(2400, 600 + 400 * task.feedback.waits)))
            }
        default:
            guard let original = task.app, !original.isTerminated, original.processIdentifier == proposal.map.pid else {
                throw CommandProblem("The original target closed. Nothing sent.")
            }
            try await controls.focus(original)
            try ActionBoundary.check()
            if step.action == "view" {
                // Activation establishes which stacked window the AX map refers to.
                do {
                    let window = try await reading(task) { try await controls.resolveWindow(proposal.map) }
                    try Task.checkCancellation()
                    guard window.matches(proposal.map) else { throw CommandProblem("Window changed. No image sent.") }
                    task.vision = window
                } catch {
                    try Task.checkCancellation()
                    try useControlsAfterSnapshotFailure(error, map: proposal.map, task: &task)
                    return
                }
            } else {
                do {
                    try await controls.perform(proposal.map, step, circle, task.vision, proposal.reviewedRegion)
                    if let id = step.id, proposal.map.nodes[id].info.role == "AXMenuItem" {
                        task.expandedMenu = proposal.map.expandedMenu
                    }
                    verified = step.action == "fill" || step.action.hasPrefix("circle")
                    if step.action == "fill", let id = step.id {
                        task.lastFillWasSearch = proposal.map.nodes[id].info.isSearch
                    }
                    if step.action.hasPrefix("circle") { task.hasMarked = true }
                    if task.transfer.verifiedEntry(in: proposal.map, step: step,
                            checklist: progress?.checklist, requiresSource: task.outline?.transferText == true) {
                        verifiedWrite = task.transfer.entries.last?.step
                        if let number = verifiedWrite {
                            task.drafts[number] = DraftRevision(verified: step, step: number, in: proposal.map)
                        }
                    }
                    if let revision = proposal.map.revision {
                        task.revising = nil
                        guard verifiedWrite == revision.target.step else {
                            throw CommandProblem("The draft changed, but I couldn’t confirm the corrected step. Check it before continuing.")
                        }
                        event(.decision, "Revised the draft", "Checked the original field and read the updated text back.")
                    }
                } catch let error as UnacknowledgedControl {
                    try Task.checkCancellation()
                    if error.wasRejected {
                        task.feedback.reject(step, in: proposal.map)
                        if ["AXPress", "click"].contains(step.action), error.status != .invalidUIElement {
                            task.rejectedButton = (proposal, error.status)
                        }
                        event(.decision, "Accessibility method rejected", error.localizedDescription)
                        try recover(description + " · " + error.localizedDescription +
                                    " Inspect the current controls. Use another supported method for the unfinished step.",
                                    task: &task)
                        return
                    }
                    result = "Checking what changed in " + proposal.map.name + "…"
                    event(.decision, "Checking unacknowledged action", error.localizedDescription)
                    // This input may already have been delivered. Inspect the
                    // same process without replaying it or finishing a batch.
                    var changed = false
                    for delay in [180, 350, 700] {
                        if !incoming.isEmpty { break }
                        try await Task.sleep(for: .milliseconds(delay))
                        guard !original.isTerminated, controls.isFocused(original) else { break }
                        let after = try await observe(original, expandedMenu: nil)
                        try Task.checkCancellation()
                        if after.changedAfterInput(from: proposal.map) {
                            changed = true
                            break
                        }
                    }
                    guard changed else {
                        // Keep an uncertain delivery on the ledger even when
                        // the next instruction cancels this milestone.
                        if let target = task.feedback.presses.target(for: step, in: proposal.map.nodes.map(\.info),
                                                                   pid: proposal.map.pid, dialog: proposal.map.dialog) {
                            task.feedback.presses.record(target)
                        }
                        task.feedback.record("Delivery unknown. Do not repeat: " + description,
                                             action: step.action, verified: false)
                        throw CommandProblem(error.localizedDescription + " No visible result was confirmed. I didn’t repeat the action. Check the window, then say “try now”.")
                    }
                    uncertainDelivery = true
                    task.feedback.needsReasoning = true
                } catch let error as CommandProblem where step.action.hasPrefix("circle") ||
                          error.safeToReplan {
                    try Task.checkCancellation()
                    if step.action == "fill" && error.safeToReplan {
                        // A failed preflight is not an input. A fresh map may
                        // show the same field after a focus transition.
                        task.feedback.lastAction = nil
                    }
                    try recover(description + " · " + error.localizedDescription, task: &task)
                    return
                }
            }
        }
        try Task.checkCancellation()
        if let target = task.feedback.presses.target(for: step, in: proposal.map.nodes.map(\.info),
                                                      pid: proposal.map.pid, dialog: proposal.map.dialog) {
            task.feedback.presses.record(target)
        }
        if uncertainDelivery {
            task.feedback.record("Input sent, screen changed, effect unverified. Do not repeat: " + description,
                                 action: step.action, verified: false)
            event(.decision, "Window changed after input", "Rechecking the result without repeating " + step.action)
        } else {
            task.navigation.completed(step)
            if step.action == "shortcut", step.value.lowercased() == "cmd+n",
               task.outline?.transferText == true || progress?.checklist.items.contains(where: { $0.check == .write }) == true {
                let intended = task.transfer.writeNumber(step.milestone, checklist: progress?.checklist)
                task.transfer.createdDocument(in: proposal.map.name, step: intended)
            }
            task.feedback.record(description, action: step.action, verified: verified)
            event(.action, "Completed action \(task.feedback.completedSteps)", step.action)
        }
        if let number = progress.map({ $0.index + 1 }) {
            if verified {
                if step.action == "openApp" { confirmStep(number, with: .foreground) }
                if let verifiedWrite { confirmStep(verifiedWrite, with: .textReadBack) }
                if step.action.hasPrefix("circle") {
                    confirmStep(number, with: .overlay)
                    if step.action == "circle", let id = step.id, let title = progress?.title,
                       task.outline?.transferText != true ||
                           task.transfer.entries.last(where: { !$0.superseded })?.application == proposal.map.name {
                        let label = step.value.isEmpty ? proposal.map.nodes[id].info.label : step.value
                        if TaskReview.requestedLabel(label, in: title), TaskReview.requestedLabel(label, in: task.request) {
                            task.displayedLabel = (number, proposal.map.pid, proposal.map.window)
                        }
                    }
                }
            }
            progress?.checklist.needsCheck(number)
            checkpoint(task)
        }
        let delay = ["openApp", "openURL", "shortcut"].contains(step.action) ? 500 : 220
        if !step.action.hasPrefix("circle") && !["view", "wait", "inspectMenu"].contains(step.action) {
            if !inputPending {
                try await reading(task) { try await Task.sleep(for: .milliseconds(delay)) }
            }
        }
    }

    private func start(_ intent: DesktopIntent) {
        result = "Checking…"
        operation = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let message = try await self.run(intent)
                try Task.checkCancellation()
                self.result = message
                let elapsed = String(format: "%.0f ms", (ProcessInfo.processInfo.systemUptime - start) * 1000)
                self.event(.response, "Command reply · \(elapsed)", message.isEmpty ? "Screen note displayed." : message)
            } catch {
                if Task.isCancelled { return }
                self.result = error.localizedDescription
                self.event(.error, "Command failed", self.result)
            }
            self.finish()
        }
    }

    private func run(_ intent: DesktopIntent) async throws -> String {
        if intent.needsAct && mode != .act {
            event(.decision, "Action withheld", "Switch to Act to run this command. Current mode is " + mode.rawValue + ".")
        }
        switch intent {
        case .screenNote(let text):
            guard mode != .watch else { return "Switch to Guide or Act to display a screen note." }
            event(.action, "Displaying screen note")
            try notePanel.show(text, color: noteColor)
            noteText = text
            closeMenu?()
            return ""
        case .screenNoteColor(let color):
            guard mode != .watch else { return "Switch to Guide or Act to change the note." }
            guard let noteText else { return "Write a note on screen first." }
            event(.action, "Updating note color", color.rawValue)
            try notePanel.show(noteText, color: color)
            noteColor = color
            closeMenu?()
            return ""
        case .clearScreenNote:
            clearScreenNote()
            return "Screen note cleared."
        case .wallpaperSettings:
            guard mode == .act else { return "Go to System Settings → Wallpaper. Use Act to open it." }
            closeMenu?()
            event(.action, "Opening System Settings → Wallpaper", WallpaperCommand.settingsURL.absoluteString)
            try await wallpaper.openSettings()
            return "Requested Wallpaper in System Settings."
        case let .changeWallpaper(filename, openSettings):
            guard mode == .act else {
                return "Choose a picture in System Settings → Wallpaper. Use Act to preview and set it here."
            }
            closeMenu?()
            return try await wallpaper.change(filename: filename, openingSettings: openSettings, report: { [weak self] kind, title, detail in
                guard !Task.isCancelled else { return }
                self?.event(kind, title, detail)
            })
        case .githubLogoScreenshot:
            guard mode == .act else {
                return "Use Act to open GitHub in Safari and save a PNG of the public page with its logo circled."
            }
            event(.action, "Opening GitHub and preparing a circled screenshot")
            let command = try githubCommand ?? GitHubLogoCommand.live(cue: logoCue)
            let saved = try await command.execute()
            try Task.checkCancellation()
            screenshot = saved.file
            event(.action, "PNG saved", saved.file.lastPathComponent)
            return "Saved the \(saved.source) with the logo circled."
        case let .website(url):
            guard mode == .act else { return "Open \(url.absoluteString) in your browser. Switch to Act to open it for you." }
            event(.action, "Opening browser", url.host ?? "")
            guard NSWorkspace.shared.open(url) else { throw CommandProblem("No browser could open this address.") }
            return "Sent \(url.host ?? "the address") to the default browser."
        case let .folder(folder):
            let url = try folderURL(folder)
            guard mode == .act else { return "In Finder press ⇧⌘G, enter “\(url.path)” and press Return." }
            event(.action, "Opening folder", folder.rawValue)
            guard NSWorkspace.shared.open(url) else { throw CommandProblem("Finder could not open \(folder.rawValue).") }
            return "Opened \(folder.rawValue)."
        case let .app(name, runningOnly):
            guard mode == .act else {
                return runningOnly ? "Use ⌘Tab to switch to \(name)." : "Press ⌘Space, enter “\(name)” and press Return."
            }
            event(.action, runningOnly ? "Switching apps" : "Opening app", name)
            return try await Self.openApp(name, runningOnly: runningOnly).message
        case .window: return try await inspect(nil)
        case let .locate(label): return try await inspect(label)
        case let .press(label), let .type(_, label):
            return try await inspect(label, action: intent)
        case .cancel: return "Cancelled."
        }
    }

    private func inspect(_ label: String?, action: DesktopIntent? = nil) async throws -> String {
        event(.action, "Checking the active app", label ?? "Active window")
        let app = try controls.target(previousApp)
        let pid = app.processIdentifier
        let name = app.localizedName ?? "the active app"
        if !controls.trusted(mode != .watch) {
            let note = "Enable Dive Deck in System Settings → Privacy & Security → Accessibility to inspect controls."
            event(.error, "Accessibility permission missing", note)
            return label == nil ? "Active app: \(name). \(note)" : note
        }
        let typing: Bool
        if case .type = action { typing = true } else { typing = false }
        activeTarget = pid
        event(.action, "Inspecting controls", name)
        let match = try await controls.find(pid, label, typing)
        try Task.checkCancellation()
        guard !app.isTerminated, try controls.target(previousApp).processIdentifier == pid else {
            throw CommandProblem("The active app changed. Ask again.")
        }
        let window = "“\(match.title)” in \(name)"
        guard let label else { return "Active window: \(window)." }
        let location = "“\(label)” in \(window)"
        guard mode != .watch else { return "Found \(location). Use Guide to highlight it." }
        guard let action, mode == .act else {
            event(.action, "Highlighting control", location)
            highlight?(match.frame, label)
            return "Highlighted \(location)."
        }
        if typing && !match.canFill { return "Choose an empty, editable, non-password field." }
        if !typing && !match.canPress { return "This isn’t an enabled, pressable button." }
        closeMenu?()
        if typing { try await controls.restore(app) }
        try Task.checkCancellation()
        let fresh = try await controls.find(pid, label, typing)
        try Task.checkCancellation()
        guard mode == .act, !app.isTerminated, activeTarget == pid,
              try controls.target(previousApp).processIdentifier == pid,
              fresh.stillMatches(match, typing: typing) else {
            throw CommandProblem("The control changed. Ask again.")
        }
        if case let .type(text, _) = action {
            event(.action, "Filling field", location)
            try await controls.fill(fresh, text)
            return "Entered text in \(location)."
        }
        event(.action, "Pressing button", location)
        try controls.press(fresh)
        return "Sent a press to \(location)."
    }

    // Only hand focus back from our own popover. Never steal it from a third app.
    static func restoreTextTarget(
        _ pid: pid_t, frontmost: @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        activate: @MainActor () -> Bool
    ) async throws {
        try Task.checkCancellation()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let current = frontmost()
        if current == pid { return }
        guard current == ownPID, activate() else {
            throw CommandProblem("Couldn’t return to the target app. Nothing was typed.")
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let front = frontmost()
            if front == pid { return }
            if let front, front != ownPID { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CommandProblem("The target app didn’t regain focus. Nothing was typed.")
    }

    private func folderURL(_ folder: DesktopIntent.Folder) throws -> URL {
        let directory: FileManager.SearchPathDirectory
        switch folder {
        case .home: return FileManager.default.homeDirectoryForCurrentUser
        case .applications: return URL(fileURLWithPath: "/Applications", isDirectory: true)
        case .downloads: directory = .downloadsDirectory
        case .desktop: directory = .desktopDirectory
        case .documents: directory = .documentDirectory
        case .pictures: directory = .picturesDirectory
        case .movies: directory = .moviesDirectory
        case .music: directory = .musicDirectory
        }
        guard let url = FileManager.default.urls(for: directory, in: .userDomainMask).first else {
            throw CommandProblem("Cannot locate \(folder.rawValue).")
        }
        return url
    }

    fileprivate static func focus(_ app: NSRunningApplication) async throws {
        try Task.checkCancellation()
        let workspace = NSWorkspace.shared
        if workspace.frontmostApplication == app { return }
        guard !app.isTerminated, let url = app.bundleURL else { throw CommandProblem("The target app closed.") }
        NSApp.yieldActivation(to: app)
        if !app.activate(options: []) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            let opened = try await workspace.openApplication(at: url, configuration: config)
            guard opened.processIdentifier == app.processIdentifier else { throw CommandProblem("The app restarted.") }
        }
        for _ in 0..<60 {
            try Task.checkCancellation()
            if workspace.frontmostApplication?.processIdentifier == app.processIdentifier { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw CommandProblem("Couldn’t bring the target window forward.")
    }

    fileprivate static func openApp(_ name: String, runningOnly: Bool) async throws -> (app: NSRunningApplication, message: String) {
        let workspace = NSWorkspace.shared
        let running = workspace.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated &&
                DesktopIntent.matches($0.localizedName ?? "", name)
        }
        guard running.count < 2 else { throw CommandProblem("More than one running app matches “\(name)”.") }
        if let app = running.first {
            try await Self.focus(app)
            return (app, "Activated \(name).")
        }
        guard !runningOnly else { throw CommandProblem("“\(name)” isn’t running. Try “Open \(name)”.") }
        let url = try await Self.installedApp(name)
        try Task.checkCancellation()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let app = try await workspace.openApplication(at: url, configuration: configuration)
        // Keep the exact instance Launch Services returned for later turns.
        guard !app.isTerminated,
              app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == url.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw CommandProblem("The requested app opened a different process. Check the window before continuing.")
        }
        return (app, "Opened \(name).")
    }

    // Enumerate application bundles, never build an executable path from a user string.
    nonisolated private static func installedApp(_ name: String) async throws -> URL {
        let files = FileManager.default
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications",
                       "/System/Applications/Utilities", "/System/Library/CoreServices"].map {
            URL(fileURLWithPath: $0, isDirectory: true)
        } + [files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var matches = Set<URL>()
        for folder in folders {
            try Task.checkCancellation()
            let entries = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isApplicationKey],
                                                         options: .skipsHiddenFiles)
            for url in entries ?? [] where url.pathExtension.lowercased() == "app" {
                guard DesktopIntent.matches(url.deletingPathExtension().lastPathComponent, name),
                      (try? url.resourceValues(forKeys: [.isApplicationKey]).isApplication) == true
                else { continue }
                matches.insert(url.resolvingSymlinksInPath())
            }
        }
        guard matches.count == 1, let match = matches.first else {
            throw CommandProblem(matches.isEmpty ? "No installed app named “\(name)” found in the usual Applications folders."
                                 : "Multiple installed apps match “\(name)”. Open the intended copy first.")
        }
        return match
    }
}

private extension DesktopIntent {
    var needsAct: Bool {
        switch self {
        case .wallpaperSettings, .changeWallpaper, .app, .website, .folder, .githubLogoScreenshot, .type, .press:
            return true
        default: return false
        }
    }

    var logName: String {
        switch self {
        case .app(let name, let runningOnly): return (runningOnly ? "Switch to " : "Open app · ") + name
        case .folder(let folder): return "Open folder · " + folder.rawValue
        case .website: return "Open website"
        case .githubLogoScreenshot: return "Circle GitHub logo and save screenshot"
        case .wallpaperSettings: return "Wallpaper settings"
        case .changeWallpaper: return "Change wallpaper"
        case .window: return "Read active window"
        case .locate: return "Locate control"
        case .press: return "Press button"
        case .type: return "Fill field"
        case .screenNote: return "Display screen note"
        case .screenNoteColor: return "Change screen note color"
        case .clearScreenNote: return "Clear screen note"
        case .cancel: return "Cancel"
        }
    }
}
