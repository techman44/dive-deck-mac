#if os(macOS) && DEBUG
import AppKit
import XCTest
@testable import DiveDeck

final class TaskUpdateTests: XCTestCase {
    func testStructuralEditKeepsEvidenceAndRenumbersPendingWork() throws {
        var progress = TaskProgress(steps: ["Read", "Write", "Retry", "Mark", "Review", "Open draft"],
                                    checks: ["read", "write", "result", "highlight", "result", "launch"])
        progress.checklist.confirm(1, with: .source)
        progress.checklist.confirm(2, with: .textReadBack)
        progress.begin(3)
        progress.needsRepair()
        let update = try XCTUnwrap(TaskUpdate.parse(
            #"{"intent":"revise","removeSteps":[3,4],"changes":[{"step":7,"title":"Open other document","check":"launch"}],"order":[1,2,7,6,5]}"#,
            count: 6, verified: [1, 2]))
        let edit = try XCTUnwrap(progress.reconcile(update))
        XCTAssertEqual(progress.steps, ["Read", "Write", "Open other document", "Open draft", "Review"])
        XCTAssertEqual(progress.checklist.items.map(\.check), [.read, .write, .launch, .launch, .result])
        XCTAssertEqual(progress.checklist.items.map(\.proof), [.source, .textReadBack, nil, nil, nil])
        XCTAssertEqual(progress.index, 2)
        XCTAssertEqual(edit.numbers[6], 4)
        XCTAssertNil(edit.numbers[3])
        var outline = TaskPlan(intent: .act, steps: [], needsWindow: true, continuePrevious: false,
                               needsOverlay: true, transferText: true, checks: ["read", "write", "result", "highlight", "result", "launch"])
        outline.apply(progress)
        XCTAssertEqual(outline.needsOverlay, false)
        XCTAssertEqual(outline.transferText, true)
        XCTAssertEqual(outline.steps, progress.steps)
    }

    func testSkipAndReorderAreNotImplicitRetriesOfTheCurrentStep() throws {
        var progress = TaskProgress(steps: ["Open", "Wait", "Draft", "Check"])
        progress.checklist.confirm(1, with: .outcome)
        progress.begin(2)
        let skip = try XCTUnwrap(TaskUpdate.parse(#"{"intent":"revise","removeSteps":[2]}"#, count: 4))
        XCTAssertTrue(try XCTUnwrap(progress.reconcile(skip)).affected.isEmpty)
        XCTAssertEqual(progress.title, "Draft")
        progress.begin(2)
        let move = try XCTUnwrap(TaskUpdate.parse(#"{"intent":"revise","order":[1,3,2]}"#, count: 3))
        XCTAssertNotNil(progress.reconcile(move))
        XCTAssertEqual(progress.title, "Check")
        XCTAssertEqual(progress.checklist.items[2].attempts, 1)
        XCTAssertEqual(progress.checklist.items.first?.proof, .outcome)
    }

    func testStructuralUpdateRequiresExplicitCompleteAndConsistentIDs() {
        for invalid in [
            #"{"intent":"revise","order":[1,3]}"#,
            #"{"intent":"revise","order":[1,2,2,3]}"#,
            #"{"intent":"revise","removeSteps":[1]}"#,
            #"{"intent":"revise","removeSteps":[3,3]}"#,
            #"{"intent":"revise","removeSteps":[3],"changes":[{"step":3,"title":"Conflicting change"}]}"#,
            #"{"intent":"revise","order":[1,2,3,4],"changes":[{"step":4,"title":"Missing type"}]}"#,
            #"{"intent":"revise","order":[1,2,3,7],"changes":[{"step":7,"title":"Gap","check":"write"}]}"#,
            #"{"intent":"queue","removeSteps":[2]}"#,
            #"{"intent":"stop","order":[1,2,3]}"#,
            #"{"intent":"revise","changes":[{"step":2,"title":"Invalid type","check":"click"}]}"#
        ] { XCTAssertNil(TaskUpdate.parse(invalid, count: 3, verified: [1]), invalid) }
        let tooMany = TaskUpdate(intent: .revise, changes: [.init(step: 13, title: "Extra", check: .result)],
                                 order: Array(1...13))
        XCTAssertNil(tooMany.layout(count: 12))
    }

    func testDirectRetryOnlyBindsAnUnqualifiedRequestToTheLatestInterruptedTurn() {
        var previous = TaskTurn(request: "Open the report and wait for me.", reply: "Blocked",
                                app: "Editor", actions: [], id: 2, outcome: .blocked, steps: ["Open the report"],
                                checklist: TaskChecklist(count: 1))
        func match(_ words: String, partial: Bool = false, id: Int = 2) -> TaskPlan? {
            TaskPlan.directRetry(words, partial: partial, recent: [previous], interruptedID: id)
        }
        for words in ["Try now.", "Please, try it again", "Keep going", "Retry that!"] {
            XCTAssertTrue(match(words)?.canResumeChecklist(from: previous) == true)
        }
        for words in ["Try now but use the other window", "Don't continue", "They said try now", "Try now?", "Go ahead"] {
            XCTAssertNil(match(words))
        }
        XCTAssertNil(match("Try now", partial: true))
        XCTAssertNil(match("Try now", id: 1))
        previous.outcome = .verified
        XCTAssertNil(match("Try now"))
    }

    func testReportedSpeechAndPauseConstraintsRemainDistinctFromDirectRequests() {
        XCTAssertTrue(TaskPlan.isReportedSpeech("I was saying he asked me to open his messages yesterday"))
        XCTAssertTrue(TaskPlan.isReportedSpeech("She just told us to send it"))
        XCTAssertFalse(TaskPlan.isReportedSpeech("I asked you to open the other window"))
        XCTAssertFalse(TaskPlan.isReportedSpeech("They told me to open the report. Can you do it?"))
        XCTAssertTrue(TaskPlan.asksToPause("Open the report and wait for me before submitting."))
        XCTAssertFalse(TaskPlan.asksToPause("Don't wait for me to read it."))
        XCTAssertFalse(TaskPlan.asksToPause("Wait for the window to load, then continue."))
        let plan = TaskPlan(intent: .act, steps: ["Open the app", "Wait for the user before continuing"],
                            needsWindow: true, continuePrevious: false)
        XCTAssertTrue(plan.isWaitingStep(2))
        XCTAssertFalse(plan.isWaitingStep(1))
        XCTAssertFalse(plan.isWaitingStep(nil))
        var withChecks = plan
        withChecks.checks = ["launch", "result"]
        let limited = withChecks.applyingStopPoint(in: "Open an app and wait for me")
        XCTAssertEqual(limited.steps, ["Open the app"])
        XCTAssertEqual(limited.checks, ["launch"])
        XCTAssertEqual(withChecks.applyingStopPoint(in: "Don't wait for me"), withChecks)
    }

    func testCorrectedQuantitiesRecheckOnlyTheAffectedLimit() {
        let item = ControlInfo(id: 0, role: "AXButton", label: "Next", rect: [5, 5, 40, 30],
                               actions: ["AXPress", "click"], state: nil)
        var feedback = TaskFeedback()
        let changed = ControlPresses.Target(item, pid: 1)
        let kept = ControlPresses.Target(item, pid: 2)
        feedback.presses.setLimit(2, for: changed, step: 2)
        feedback.presses.setLimit(1, for: kept, step: 1)
        feedback.presses.record(changed)
        feedback.presses.record(changed)
        XCTAssertEqual(feedback.presses.annotated([item], pid: 1).first?.actions, [])
        feedback.redirected(steps: [2])
        XCTAssertNil(feedback.presses.limit(changed))
        XCTAssertEqual(feedback.presses.limit(kept), 1)
        XCTAssertEqual(feedback.presses.count(changed), 2)
        feedback.presses.setLimit(3, for: changed, step: 2)
        XCTAssertEqual(feedback.presses.annotated([item], pid: 1).first?.actions, item.actions)
        feedback.presses.record(changed)
        XCTAssertEqual(feedback.presses.annotated([item], pid: 1).first?.actions, [])
    }

    func testOnlyChangedMilestonesLoseProofAndPromptTailSurvives() throws {
        var progress = TaskProgress(steps: ["Read source", "Open editor", "Write report", "Highlight"],
                                    checks: ["read", "launch", "write", "highlight"])
        progress.checklist.confirm(1, with: .source)
        progress.checklist.confirm(2, with: .foreground)
        progress.begin(3)
        let update = try XCTUnwrap(TaskUpdate.parse(
            #"{"intent":"revise","changes":[{"step":2,"title":"Open the other editor"}]}"#, count: 4))
        XCTAssertEqual(progress.revise(update), [2])
        XCTAssertEqual(progress.steps, ["Read source", "Open the other editor", "Write report", "Highlight"])
        XCTAssertEqual(progress.checklist.items.first?.proof, .source)
        XCTAssertNil(progress.checklist.items[1].proof)
        XCTAssertEqual(progress.checklist.unfinished, [2, 3, 4])
        XCTAssertEqual(progress.index, 1)
        XCTAssertEqual(progress.checklist.items[2].attempts, 1)
    }

    func testInvalidUpdatesCannotRenameUnrelatedStepsOrIssueActions() {
        for invalid in [
            #"{"intent":"queue","rewriteStep":1}"#,
            #"{"intent":"revise","rewriteStep":1,"changes":[{"step":2,"title":"Change document"}]}"#,
            #"{"intent":"revise","rewriteStep":1,"useWindowBehind":true,"changes":[{"step":1,"title":"Redirect"}]}"#,
            #"{"intent":"openApp","value":"Other"}"#,
            #"{"intent":"revise","changes":[{"step":0,"title":"Invalid"}]}"#,
            #"{"intent":"revise","changes":[{"step":3,"title":"Outside plan"}]}"#,
            #"{"intent":"revise","changes":[{"step":1,"title":"A"},{"step":1,"title":"B"}]}"#,
            #"{"intent":"revise","changes":[{"step":1,"title":"Hidden\nvalue"}]}"#,
            #"{"intent":"queue","changes":[{"step":2,"title":"Change existing task"}]}"#
        ] { XCTAssertNil(TaskUpdate.parse(invalid, count: 2)) }
    }

    func testDraftRevisionBelongsToTheSameUnchangedDocument() throws {
        let original = AXUIElementCreateApplication(1)
        let other = AXUIElementCreateApplication(2)
        let body = "A short draft with an é and a 🌲."
        let step = MacStep(action: "fill", id: 0, value: body, milestone: 2)
        func document(window: AXUIElement?, pid: pid_t = 1, field: AXUIElement? = nil, empty: Bool = false,
                      protected: Bool = false, role: String = "AXTextArea", copies: Int = 1) -> ControlMap {
            let nodes = (0..<copies).map { id in
                let info = ControlInfo(id: id, role: role, label: "Body", rect: [0, 2, 200, 200],
                                       actions: empty ? ["fill"] : ["circle"], state: nil)
                return ControlMap.Node(info: info, element: field ?? original, frame: .zero)
            }
            return ControlMap(pid: pid, name: "Editor", window: window, nodes: nodes,
                              limited: false, hasProtectedFields: protected)
        }
        let draft = try XCTUnwrap(DraftRevision(verified: step, step: 2, in: document(window: original, empty: true)))
        XCTAssertNil(DraftRevision(verified: step, step: 2, in: document(window: original, empty: true, role: "AXTextField")))
        XCTAssertNil(DraftRevision(verified: step, step: 2, in: document(window: nil, empty: true)))
        XCTAssertNil(DraftRevision(verified: step, step: 2, in: document(window: original)))
        XCTAssertEqual(try draft.target(in: document(window: original)), .init(id: 0, step: 2))
        for changed in [document(window: nil), document(window: other), document(window: original, pid: 2),
                        document(window: original, field: other), document(window: original, empty: true),
                        document(window: original, protected: true), document(window: original, copies: 2),
                        document(window: original, role: "AXTextField")] {
            XCTAssertThrowsError(try draft.target(in: changed))
        }
        XCTAssertTrue(DesktopAccessibility.matchesDraft(body, expected: body))
        XCTAssertFalse(DesktopAccessibility.matchesDraft(body + " ", expected: body))
        XCTAssertFalse(DesktopAccessibility.matchesDraft(body.decomposedStringWithCanonicalMapping, expected: body))
        XCTAssertFalse(DesktopAccessibility.matchesDraft("", expected: ""))
    }

    func testLongerPlansAndActionsUseTheSameMilestoneLimit() throws {
        var plan = TaskPlan(intent: .act, steps: (1...12).map { "Outcome \($0)" }, needsWindow: true, continuePrevious: false)
        func parse() throws -> TaskPlan {
            try TaskPlan.parse(String(decoding: JSONEncoder().encode(plan), as: UTF8.self))
        }
        XCTAssertEqual(try parse().steps.count, 12)
        XCTAssertEqual(try MacStep.parse(#"{"action":"wait","id":null,"value":"","milestone":12}"#, controls: []).milestone, 12)
        plan.steps.append("Invalid")
        XCTAssertThrowsError(try parse())
        XCTAssertThrowsError(try MacStep.parse(#"{"action":"wait","id":null,"value":"","milestone":13}"#, controls: []))
    }

    @MainActor
    func testLateFinalAfterExplicitCancelOrChangingRecipientCannotRun() throws {
        let voice = VoiceSession()
        let center = CommandCenter(observeWorkspace: false)
        let session = LiveSession()
        center.modelSession = session
        let suite = "DiveDeckTests." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let controller = InputController(voice: voice, commands: center,
            defaults: try XCTUnwrap(UserDefaults(suiteName: suite)), listen: {})
        controller.setMicrophone(true)
        defer { controller.setMicrophone(false) }
        for stop in [{ center.cancel() }, { center.connectionChanged() }, { center.forgetConversation() }] {
            let first = voice.beginSimulatedStream()
            voice.receive("Change the target", final: false, id: first)
            voice.finish()
            stop()
            voice.receive("Change the target", final: true, id: first)
            voice.receive("Late continuation", final: true, id: first + 1)
            XCTAssertFalse(center.busy)
            XCTAssertTrue(controller.microphone)
            XCTAssertNil(center.heardRequest)
            XCTAssertTrue(voice.transcript.isEmpty)
        }
    }

    @MainActor
    func testDistinctReportDestinationsKeepIndependentProof() throws {
        let handle = AXUIElementCreateApplication(1)
        let nodes = ["AXTextField", "AXTextArea"].enumerated().map { id, role in
            ControlMap.Node(info: ControlInfo(id: id, role: role, label: id == 0 ? "Title" : "Body",
                rect: [1, 2, 3, 4], actions: ["fill"], state: nil), element: handle, frame: .zero)
        }
        let map = ControlMap(pid: 1, name: "Editor", window: nil, nodes: nodes, limited: false)
        var transfer = TaskTransfer()
        var checks = TaskChecklist(count: 2, checks: ["write", "write"])
        let title = MacStep(action: "fill", id: 0, value: "Report", milestone: 1)
        let first = MacStep(action: "fill", id: 1, value: "Body", milestone: 1)
        let second = MacStep(action: "fill", id: 1, value: "Body", milestone: 2)
        XCTAssertFalse(transfer.verifiedEntry(in: map, step: title, checklist: checks, requiresSource: false))
        XCTAssertTrue(transfer.verifiedEntry(in: map, step: first, checklist: checks, requiresSource: false))
        checks.confirm(1, with: .textReadBack)
        XCTAssertTrue(transfer.pendingWrites(checks))
        XCTAssertTrue(transfer.alreadyWritten(first, in: map.name, checklist: checks))
        XCTAssertFalse(transfer.alreadyWritten(second, in: map.name, checklist: checks))
        XCTAssertTrue(transfer.verifiedEntry(in: map, step: second, checklist: checks, requiresSource: false))
        XCTAssertFalse(transfer.pendingWrites(checks))
        transfer.redirectWrite(step: 2)
        XCTAssertTrue(transfer.pendingWrites(checks))
        XCTAssertTrue(transfer.alreadyWritten(second, in: map.name, checklist: checks))
        XCTAssertEqual(transfer.entries.filter(\.superseded).count, 1)
        var progress = TaskProgress(steps: ["Write body", "Write copy"], resuming: checks)
        let insert = TaskUpdate(intent: .revise, changes: [.init(step: 3, title: "Review", check: .result)],
                                order: [3, 1, 2])
        let edit = try XCTUnwrap(progress.reconcile(insert))
        transfer.createdDocument(in: map.name, step: 1)
        transfer.apply(edit)
        XCTAssertEqual(transfer.entries.map(\.step), [2, 3])
        XCTAssertEqual(transfer.entries.map(\.superseded), [false, true])
        XCTAssertEqual(progress.checklist.items[1].proof, .textReadBack)
        XCTAssertTrue(transfer.alreadyWritten(second, in: map.name, checklist: progress.checklist))
        XCTAssertTrue(transfer.alreadyWritten(MacStep(action: "shortcut", id: nil, value: "cmd+n", milestone: 2),
                                              in: map.name, checklist: progress.checklist))
    }
}
#endif
