#if os(macOS) && DEBUG
import AppKit
import XCTest
@testable import DiveDeck

/// Force a view failure before making the page label available. A second
/// screenshot or a premature done would regress the production failure.
private final class MapOnlyStub: URLProtocol {
    @MainActor static var stalled: (() -> Void)?
    @MainActor static var interrupted: (() -> Void)?
    private var waiting = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        if waiting { Task { @MainActor in Self.interrupted?() } }
    }

    override func startLoading() {
        do {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream, data.isEmpty {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = stream.read(&buf, maxLength: buf.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeRawData) }
                    if count == 0 { break }
                    data.append(contentsOf: buf.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
            let input = try XCTUnwrap(messages.last?["content"] as? String)
            let answer: String
            if request.url?.host == "overdelete.invalid" {
                let system = try XCTUnwrap(messages.first?["content"] as? String)
                if system == TaskUpdate.checkRemovals {
                    XCTAssertFalse(input.contains("removeSteps"))
                    answer = #"{"removeSteps":[3]}"#
                } else if system.contains("cancelled IDs [3]") {
                    answer = #"{"intent":"revise","removeSteps":[3]}"#
                } else {
                    answer = #"{"intent":"revise","removeSteps":[3,4]}"#
                }
            } else if request.url?.host == "slowcheck.invalid" {
                let system = try XCTUnwrap(messages.first?["content"] as? String)
                XCTAssertTrue(input.contains("VERIFIED circle"))
                XCTAssertTrue(input.contains("intendedSteps"))
                if !system.contains("Omit the evidence prose") { throw URLError(.timedOut) }
                answer = #"{"status":"verified","verifiedSteps":[1,2],"missingSteps":[]}"#
            } else if request.url?.host == "redirect.invalid" {
                let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                if context["currentRequest"] != nil {
                    answer = #"{"steps":["Show summary","Open Browser","Finish"],"checks":["result","launch","result"],"intent":"act","needsWindow":true,"continuePrevious":false}"#
                } else if context["newSpeech"] != nil {
                    guard let later = context["followingUpdates"] as? [String] else {
                        waiting = true
                        Task { @MainActor in Self.stalled?() }
                        return
                    }
                    XCTAssertEqual(later, ["Use Notes instead of Browser"])
                    let state = try XCTUnwrap(context["progress"] as? [String: Any])
                    let actions = try XCTUnwrap(state["actions"] as? [[String: Any]])
                    XCTAssertEqual(actions.first?["action"] as? String, "click")
                    XCTAssertEqual(actions.first?["verified"] as? Bool, false)
                    XCTAssertEqual(state["recovering"] as? Bool, true)
                    answer = #"{"intent":"revise","removeSteps":[1]}"#
                } else if context["typedUpdate"] != nil {
                    let steps = try XCTUnwrap(context["plannedSteps"] as? [[String: Any]])
                    XCTAssertEqual(steps.compactMap { $0["step"] as? Int }, [1, 2])
                    XCTAssertEqual(steps.compactMap { $0["title"] as? String }, ["Open Browser", "Finish"])
                    XCTAssertTrue((context["activeRequest"] as? String)?.contains("Skip the summary") == true)
                    answer = #"{"intent":"revise","changes":[{"step":1,"title":"Open Notes","check":"launch"}]}"#
                } else if context["intendedSteps"] != nil {
                    XCTAssertEqual(context["intendedSteps"] as? [String], ["Open Notes", "Finish"])
                    answer = #"{"status":"verified","verifiedSteps":[1,2]}"#
                } else if context["activeApp"] as? String == "Notes" {
                    answer = #"{"action":"done","id":null,"value":"Finished.","milestone":2}"#
                } else if input.contains("Use Notes instead of Browser") {
                    XCTAssertTrue(input.contains("Delivery unknown"))
                    answer = #"{"action":"openApp","id":null,"value":"Notes","milestone":1}"#
                } else {
                    answer = #"{"action":"click","id":3,"value":"","milestone":1}"#
                }
            } else if request.url?.host == "reconcile.invalid" {
                let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                let revised = ["Read the forecast", "Write the report", "Wait 80 milliseconds", "Highlight the report"]
                if context["currentRequest"] != nil {
                    answer = #"{"steps":["Read the forecast","Write the report","Synchronize","Highlight the report","Open Browser"],"checks":["read","write","result","highlight","launch"],"intent":"act","needsWindow":true,"needsOverlay":true,"transferText":true,"continuePrevious":false}"#
                } else if let words = (context["newSpeech"] ?? context["typedUpdate"]) as? String {
                    XCTAssertTrue(words.contains("skip sync"))
                    XCTAssertEqual(context["currentStep"] as? Int, 3)
                    XCTAssertEqual(context["verifiedSteps"] as? [Int], [1, 2])
                    XCTAssertEqual(context["editableDraftSteps"] as? [Int], [2])
                    let state = try XCTUnwrap(context["progress"] as? [String: Any])
                    XCTAssertEqual(state["unfinishedSteps"] as? [Int], [3, 4, 5])
                    XCTAssertEqual(state["nextStep"] as? Int, 4)
                    let actions = try XCTUnwrap(state["actions"] as? [[String: Any]])
                    XCTAssertEqual(actions.compactMap { $0["action"] as? String }, ["openApp", "fill", "wait"])
                    let checklist = try XCTUnwrap(state["checklist"] as? [String: Any])
                    let items = try XCTUnwrap(checklist["items"] as? [[String: Any]])
                    XCTAssertEqual(items[2]["state"] as? String, "checking")
                    XCTAssertEqual(items[2]["attempts"] as? Int, 1)
                    XCTAssertFalse(input.contains("17°C"))
                    XCTAssertNil(context["controls"])
                    if messages.first?["content"] as? String == TaskUpdate.checkRemovals {
                        answer = #"{"removeSteps":[3,5]}"#
                    } else {
                        answer = #"{"intent":"revise","removeSteps":[3,5],"order":[1,2,6,4],"changes":[{"step":6,"title":"Wait 80 milliseconds","check":"result"}]}"#
                    }
                } else if let steps = context["intendedSteps"] as? [String] {
                    XCTAssertEqual(steps, revised)
                    XCTAssertTrue(input.contains("VERIFIED circle"))
                    XCTAssertTrue(input.contains("VERIFIED wait"))
                    answer = #"{"status":"verified","verifiedSteps":[1,2,3,4],"missingSteps":[]}"#
                } else if input.contains("skip sync") {
                    XCTAssertEqual(context["plan"] as? [String], revised)
                    XCTAssertTrue(input.contains("17°C"))
                    answer = input.contains("VERIFIED circle") ?
                        #"{"action":"done","id":null,"value":"Report ready.","milestone":4}"# :
                        #"{"action":"circle","id":3,"value":"","milestone":4}"#
                } else if let prior = context["priorActions"] as? [String] {
                    switch prior.count {
                    case 0: answer = #"{"action":"openApp","id":null,"value":"TextEdit","milestone":1}"#
                    case 1: answer = #"{"action":"fill","id":2,"value":"Harbor forecast 17°C","milestone":2}"#
                    case 2: answer = #"{"action":"wait","id":null,"value":"","milestone":3}"#
                    default:
                        // Intentionally never reply. Only cancellation can unblock this request.
                        waiting = true
                        Task { @MainActor in Self.stalled?() }
                        return
                    }
                } else { throw URLError(.cannotDecodeRawData) }
            } else if request.url?.host == "recall.invalid" {
                let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                let memories = data["olderTasks"] as? [[String: Any]]
                if let request = data["currentRequest"] as? String {
                    if request == "The ferry was here yesterday" {
                        XCTAssertNil(memories)
                        answer = #"{"steps":["Ignore"],"intent":"ignore","needsWindow":false,"continuePrevious":false}"#
                    } else if request == "Remember the ferry?" && memories != nil {
                        // A memory must never promote an informational question
                        // into an action, even if the second model pass tries.
                        answer = #"{"steps":["Open the report"],"intent":"act","needsWindow":true,"continuePrevious":true}"#
                    } else {
                        answer = #"{"steps":["Explain"],"intent":"answer","needsWindow":false,"continuePrevious":false}"#
                    }
                } else if let memories {
                    XCTAssertEqual(memories.count, 1)
                    XCTAssertEqual(memories[0]["request"] as? String, "Find the original ferry timetable.")
                    XCTAssertEqual(memories[0]["corrections"] as? [String], ["Use the second sailing."])
                    XCTAssertEqual(memories[0]["result"] as? String, "Voyage 417, Pier 8.")
                    XCTAssertEqual(memories[0]["outcome"] as? String, "Verified")
                    XCTAssertFalse(input.contains("different-connection"))
                    XCTAssertFalse(input.contains("unrelated old text"))
                    XCTAssertFalse(input.contains("current-connection-key"))
                    XCTAssertEqual(data["activeApp"] as? String, "Mac desktop")
                    XCTAssertTrue((data["controls"] as? [[String: Any]])?.isEmpty == true)
                    answer = #"{"action":"done","id":null,"value":"Voyage 417, Pier 8.","milestone":1}"#
                } else {
                    answer = #"{"action":"done","id":null,"value":"No matching context.","milestone":1}"#
                }
            } else if request.url?.host == "timer.invalid" {
                let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                if let update = (data["newSpeech"] ?? data["typedUpdate"]) as? String {
                    if update == "Then tell me what happened" {
                        answer = #"{"intent":"queue"}"#
                    } else {
                        answer = #"{"intent":"revise","changes":[{"step":1,"title":"Wait 200 milliseconds"}]}"#
                    }
                } else if let goal = data["currentRequest"] as? String {
                    answer = goal == "Then tell me what happened" ?
                        #"{"steps":["Explain"],"intent":"answer","needsWindow":false,"continuePrevious":true}"# :
                        #"{"steps":["Wait 600 milliseconds","Circle Harbor forecast"],"checks":["result","highlight"],"intent":"act","needsWindow":true,"needsOverlay":true,"continuePrevious":false}"#
                } else if data["intendedSteps"] != nil {
                    XCTAssertTrue(input.contains("VERIFIED wait"))
                    answer = #"{"status":"incomplete","verifiedSteps":[2],"missingSteps":[1]}"#
                } else if data["goal"] as? String == "Then tell me what happened" {
                    answer = #"{"action":"done","id":null,"value":"The follow-up ran.","milestone":1}"#
                } else if input.contains("VERIFIED circle") {
                    answer = #"{"action":"done","id":null,"value":"Highlighted.","milestone":2}"#
                } else {
                    // The planner jumped ahead. The local clock must enforce the interval first.
                    answer = #"{"action":"circle","id":1,"value":"","milestone":2}"#
                }
            } else if request.url?.host == "amend.invalid" {
                let data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String:Any])
                if let words = (data["typedUpdate"] ?? data["newSpeech"]) as? String {
                    if words == "Then read it back" {
                        answer = #"{"intent":"queue","changes":[]}"#
                    } else if words == "Actually use one sentence" {
                        XCTAssertEqual(data["editableDraftSteps"] as? [Int], [3])
                        XCTAssertFalse(input.contains("17°C"))
                        answer = #"{"intent":"revise","changes":[{"step":3,"title":"Write the report in one sentence"}],"rewriteStep":3}"#
                    } else {
                        XCTAssertEqual(words, "No, put it in Notes instead")
                        XCTAssertEqual(data["currentStep"] as? Int, 3)
                        XCTAssertTrue((data["verifiedSteps"] as? [Int])?.contains(1) == true)
                        XCTAssertNil(data["sourceReadings"])
                        XCTAssertFalse(input.contains("17°C"))
                        answer = #"{"intent":"revise","changes":[{"step":2,"title":"Open Notes"},{"step":3,"title":"Write the report in Notes"}]}"#
                    }
                } else if let request = data["currentRequest"] as? String {
                    switch request {
                    case "Continue the selected task", "Continue":
                        XCTAssertEqual((data["recentConversation"] as? [[String: Any]])?.count, 0)
                        if let memories = data["olderTasks"] as? [[String: Any]] {
                            XCTAssertEqual(memories.first?["request"] as? String, "Explain the ferry route.")
                        }
                        answer = #"{"steps":["Explain the ferry route"],"needsWindow":false,"intent":"answer","continuePrevious":false}"#
                    case "What is two plus two?":
                        answer = #"{"steps":["Answer"],"needsWindow":false,"intent":"answer","continuePrevious":false}"#
                    case "Keep going":
                        answer = #"{"steps":["Continue"],"needsWindow":true,"intent":"act","continuePrevious":true,"relatedTurn":1,"resumeUnfinished":true}"#
                    case "Then read it back":
                        let recent = try XCTUnwrap(data["recentConversation"] as? [[String: Any]])
                        XCTAssertEqual(recent.last?["outcome"] as? String, "verified")
                        answer = #"{"steps":["Read the result"],"needsWindow":false,"intent":"answer","continuePrevious":true}"#
                    case "Put this forecast in a TextEdit report and highlight it.":
                        // The optional check labels are missing from this plan.
                        answer = #"{"steps":["Read the forecast","Open TextEdit","Write the report","Highlight the report"],"intent":"act","needsWindow":true,"needsOverlay":true,"transferText":true,"continuePrevious":false}"#
                    default:
                        answer = #"{"steps":["Read the forecast","Open TextEdit","Write the report in TextEdit","Highlight the report"],"checks":["read","launch","write","highlight"],"intent":"act","needsWindow":true,"needsOverlay":true,"transferText":true,"continuePrevious":false}"#
                    }
                } else if let steps = data["intendedSteps"] as? [String] {
                    XCTAssertEqual(steps.count, 4)
                    XCTAssertEqual(steps.last, "Highlight the report")
                    XCTAssertTrue(input.contains("17°C"))
                    XCTAssertTrue(input.contains("VERIFIED circle"))
                    let writes = try XCTUnwrap(data["verifiedWrites"] as? [[String: Any]])
                    if input.contains("Actually use one sentence") {
                        XCTAssertEqual(writes.count, 2)
                        XCTAssertEqual(writes.first?["superseded"] as? Bool, true)
                        XCTAssertEqual(writes.last?["readBack"] as? String, "Harbor forecast is 17°C.")
                    } else { XCTAssertEqual(writes.count, 1) }
                    answer = #"{"status":"verified","verifiedSteps":[1,2,3,4],"missingSteps":[]}"#
                } else {
                    let goal = try XCTUnwrap(data["goal"] as? String)
                    let app = try XCTUnwrap(data["activeApp"] as? String)
                    let prior = try XCTUnwrap(data["priorActions"] as? [String])
                    let corrected = goal.contains("No, put it in Notes instead")
                    if corrected {
                        XCTAssertTrue(goal.contains("highlight it"))
                        XCTAssertEqual(data["plan"] as? [String], ["Read the forecast","Open Notes",
                            "Write the report in Notes","Highlight the report"])
                        XCTAssertTrue(input.contains("17°C"))
                        XCTAssertFalse((data["unfinishedSteps"] as? [Int])?.contains(1) == true)
                    }
                    if goal == "Continue" || goal == "Continue the selected task" {
                        XCTAssertNotNil(data["olderTasks"])
                        XCTAssertFalse(input.contains("write a report in TextEdit"))
                        answer = #"{"action":"done","id":null,"value":"Ferry route explained.","milestone":1}"#
                    } else if goal == "What is two plus two?" {
                        answer = #"{"action":"done","id":null,"value":"Four.","milestone":1}"#
                    } else if goal == "Then read it back" {
                        answer = #"{"action":"done","id":null,"value":"I read it back.","milestone":1}"#
                    } else if app == "Browser" {
                        answer = #"{"action":"openApp","id":null,"value":"TextEdit","milestone":2}"#
                    } else if corrected, app != "Notes" {
                        answer = #"{"action":"openApp","id":null,"value":"Notes","milestone":2}"#
                    } else if goal.contains("Actually use one sentence") && !input.contains("Harbor forecast is 17°C.") {
                        let controls = try XCTUnwrap(data["controls"] as? [[String: Any]])
                        let targets = controls.filter { ($0["actions"] as? [String])?.contains("fill") == true }
                        XCTAssertEqual(targets.count, 1)
                        XCTAssertEqual(targets.first?["id"] as? Int, 2)
                        answer = #"{"action":"fill","id":2,"value":"Harbor forecast is 17°C.","milestone":3}"#
                    } else if prior.contains(where: { $0.hasPrefix("VERIFIED circle") }) {
                        answer = #"{"action":"done","id":null,"value":"Written and highlighted.","milestone":4}"#
                    } else if prior.contains(where: { $0.hasPrefix("VERIFIED fill") }) {
                        answer = #"{"action":"circle","id":3,"value":"","milestone":4}"#
                    } else {
                        XCTAssertTrue(input.contains("17°C"))
                        answer = #"{"action":"fill","id":2,"value":"Harbor forecast 17°C","milestone":3}"#
                    }
                }
            } else if request.url?.host == "speech.invalid" {
                let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                if let speech = context["newSpeech"] as? String {
                    XCTAssertNil(context["controls"])
                    XCTAssertNil(context["recentConversation"])
                    switch speech {
                    case "No, use the window behind":
                        XCTAssertEqual(context["activeRequest"] as? String, "Write to this document")
                        answer = #"{"intent":"revise","useWindowBehind":true,"changes":[{"step":1,"title":"Use the other window"}]}"#
                    case "They bought a table yesterday":
                        answer = #"{"intent":"ignore"}"#
                    case "Forget that and stop working":
                        answer = #"{"intent":"stop"}"#
                    case "I meant a different target":
                        answer = #"{"intent":"openApp"}"#
                    default: answer = #"{"intent":"queue"}"#
                    }
                } else if let words = context["currentRequest"] as? String {
                    let recent = try XCTUnwrap(context["recentConversation"] as? [[String: Any]])
                    switch words {
                    case "Write to this document":
                        answer = #"{"steps":["Enter the text"],"needsWindow":true,"intent":"act","continuePrevious":false}"#
                    case "Then write the report":
                        XCTAssertTrue((recent.last?["request"] as? String)?.hasSuffix("No, use the window behind") == true)
                        answer = #"{"steps":["Write the report"],"checks":["write"],"needsWindow":true,"intent":"act","continuePrevious":true}"#
                    case "Read that back":
                        XCTAssertEqual(recent.last?["request"] as? String, "Then write the report")
                        XCTAssertEqual(recent.last?["outcome"] as? String, "verified")
                        answer = #"{"steps":["Read the result"],"needsWindow":false,"intent":"answer","continuePrevious":true}"#
                    case "I meant a different target":
                        answer = #"{"steps":["Which target?"],"needsWindow":false,"intent":"clarify","continuePrevious":true}"#
                    default: throw URLError(.cannotParseResponse)
                    }
                } else if context["intendedSteps"] != nil {
                    answer = #"{"status":"verified","verifiedSteps":[1],"missingSteps":[]}"#
                } else {
                    let goal = try XCTUnwrap(context["goal"] as? String)
                    let prior = try XCTUnwrap(context["priorActions"] as? [String])
                    if goal.hasSuffix("No, use the window behind") {
                        XCTAssertTrue(prior.contains { $0.contains("switchWindow") })
                        XCTAssertEqual(context["plan"] as? [String], ["Use the other window"])
                        XCTAssertEqual(context["activeApp"] as? String, "Notes")
                        answer = #"{"action":"done","id":null,"value":"Switched.","milestone":1}"#
                    } else if !prior.isEmpty || goal == "Read that back" {
                        answer = #"{"action":"done","id":null,"value":"Report ready.","milestone":1}"#
                    } else if goal == "Write to this document" {
                        answer = #"{"action":"fill","id":2,"value":"Stale write","milestone":1}"#
                    } else {
                        XCTAssertEqual(context["activeApp"] as? String, "Notes")
                        answer = #"{"action":"fill","id":2,"value":"Report ready.","milestone":1}"#
                    }
                }
            } else if request.url?.host == "checklist.invalid" {
                let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                if let request = context["currentRequest"] as? String {
                    if request == "Keep going" {
                        XCTAssertFalse(input.contains("17°C"), "Source text belongs to the interrupted task only")
                        answer = #"{"steps":["Continue"],"needsWindow":true,"intent":"act","continuePrevious":true,"relatedTurn":1,"resumeUnfinished":true}"#
                    } else {
                        answer = #"{"steps":["Read forecast","Write note","Show summary"],"checks":["read","write","result"],"needsWindow":true,"intent":"act","continuePrevious":false,"transferText":true}"#
                    }
                } else if let visible = context["visibleText"] as? [String], context["intendedSteps"] != nil {
                    if visible.contains("Summary visible") {
                        answer = #"{"status":"verified","verifiedSteps":[1,2,3],"missingSteps":[]}"#
                    } else {
                        // Even a contradictory success claim must be unable to skip step 3.
                        answer = #"{"status":"verified","verifiedSteps":[1,2],"missingSteps":[3]}"#
                    }
                } else if context["activeApp"] as? String == "Browser" {
                    answer = #"{"action":"openApp","id":null,"value":"TextEdit","milestone":2}"#
                } else if context["transferPending"] as? Bool == true {
                    XCTAssertEqual(context["unfinishedSteps"] as? [Int], [2, 3])
                    XCTAssertTrue(input.contains("17°C"))
                    answer = #"{"action":"fill","id":2,"value":"17°C","milestone":2}"#
                } else if input.contains("Missing steps 3.") && !input.contains("Summary visible") {
                    XCTAssertEqual(context["unfinishedSteps"] as? [Int], [3])
                    answer = #"{"action":"click","id":3,"value":"","milestone":3}"#
                } else {
                    answer = #"{"action":"done","id":null,"value":"Summary ready.","milestone":3}"#
                }
            } else if request.url?.host == "search.invalid" {
                let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                if context["currentRequest"] != nil {
                    answer = #"{"steps":["Search the catalog"],"needsWindow":true,"intent":"act","continuePrevious":false}"#
                } else if let visible = context["visibleText"] as? [String], context["intendedSteps"] != nil {
                    answer = visible.contains("Found one blue bicycle") ? #"{"status":"verified"}"# : #"{"status":"uncertain"}"#
                } else if input.contains("VERIFIED fill") {
                    answer = #"{"action":"done","id":null,"value":"Found it.","milestone":1}"#
                } else if input.contains("FAILED") {
                    XCTAssertTrue(input.contains("empty search field, focused"))
                    answer = #"{"action":"fill","id":1,"value":"blue bicycle","milestone":1}"#
                } else {
                    answer = #"{"action":"fill","id":2,"value":"blue bicycle","milestone":1}"#
                }
            } else if request.url?.host == "revisit.invalid" {
                let context = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any])
                if context["currentRequest"] != nil {
                    answer = #"{"steps":["Weather","History","Open editor","Write both"],"needsWindow":false,"intent":"act","continuePrevious":false,"transferText":true}"#
                } else if context["intendedSteps"] != nil {
                    XCTAssertTrue(input.contains("17°C") && input.contains("1847"))
                    answer = #"{"status":"verified","verifiedSteps":[1,2,3,4],"missingSteps":[]}"#
                } else if let prior = context["priorActions"] as? [String] {
                    switch prior.count {
                    case 0, 3:
                        // The fourth action tries to restart the whole route.
                        answer = #"{"action":"openURL","id":null,"value":"https://forecast.example","milestone":1}"#
                    case 1:
                        answer = #"{"action":"openURL","id":null,"value":"https://history.example","milestone":2}"#
                    case 2:
                        answer = #"{"action":"openApp","id":null,"value":"TextEdit","milestone":3}"#
                    case 4:
                        XCTAssertTrue(prior.last?.hasPrefix("FAILED") == true)
                        XCTAssertEqual((context["sourceReadings"] as? [[String: Any]])?.count, 2)
                        XCTAssertTrue(input.contains("17°C") && input.contains("1847"))
                        answer = #"{"action":"fill","id":2,"value":"17°C. Founded in 1847.","milestone":4}"#
                    default:
                        answer = #"{"action":"done","id":null,"value":"Wrote both.","milestone":4}"#
                    }
                } else { throw URLError(.cannotDecodeRawData) }
            } else if input.contains("\"currentRequest\"") {
                answer = #"{"steps":["Locate the forecast","Highlight the forecast"],"needsWindow":true,"intent":"act","continuePrevious":false,"needsOverlay":true}"#
            } else if input.contains("\"intendedSteps\"") {
                XCTAssertTrue(input.contains("VERIFIED circle"))
                answer = #"{"status":"verified","verifiedSteps":[1,2],"missingSteps":[]}"#
            } else if input.contains("VERIFIED circle") {
                answer = #"{"action":"done","id":null,"value":"Highlighted.","milestone":2}"#
            } else if input.contains("FAILED") {
                XCTAssertTrue(input.contains("Harbor forecast"))
                let format = try XCTUnwrap(body["response_format"])
                let json = String(decoding: try JSONSerialization.data(withJSONObject: format), as: UTF8.self)
                XCTAssertFalse(json.contains("\"view\""))
                XCTAssertFalse(json.contains("\"done\""))
                answer = #"{"action":"circle","id":1,"value":"","milestone":2}"#
            } else {
                answer = #"{"action":"view","id":null,"value":"","milestone":1}"#
            }
            let payload = try JSONSerialization.data(withJSONObject: ["choices":[["message":["content":answer]]]])
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

/// The planner receives synthetic labels and can only change this fixture.
@MainActor
private final class TransferFixture {
    let pid = ProcessInfo.processInfo.processIdentifier
    var active = "Browser"
    var source = ["Harbor forecast", "Current temperature 17°C", "Wind speed 23 km/h"]
    var written: [String] = []
    var opened: [String] = []
    var pages: [String] = []
    var attempts = 0
    var created = 0
    var requiresNewDocument = false
    var onlyAfterFailedView = false
    var marked = false
    var searchChecks = 0
    var interruptFirstWrite = false
    var summaryClicks = 0
    var afterSummaryClick: (() throws -> Void)?
    var beforeFocus: (() -> Void)?
    var beforeDispatch: (() -> Void)?
    var destinations = [String]()
    var reportFixture = false
    var draftWindow = false
    var body = ""
    var afterEntry: (() -> Void)?
    var switches = 0

    func map() -> ControlMap {
        let app = AXUIElementCreateApplication(pid)
        var nodes = [ControlMap.Node]()
        func add(_ role: String, _ label: String, _ actions: [String] = [], _ state: String? = nil) {
            let id = nodes.count
            let info = ControlInfo(id: id, role: role, label: label, rect: [10, 30 * id, 160, 24],
                                   actions: actions, state: state)
            nodes.append(.init(info: info, element: app, frame: CGRect(x: 10, y: 30 * id, width: 160, height: 24)))
        }
        add("AXWindow", active)
        if active == "Catalog" {
            if attempts == 0 { add("AXStaticText", "Catalog") }
            let state = attempts == 0 ? "empty search field" : "empty search field, focused"
            add("AXTextField", "", written.isEmpty ? ["fill"] : [], written.isEmpty ? state : "search field, fill unavailable")
            if !written.isEmpty {
                searchChecks += 1
                add("AXStaticText", searchChecks == 1 ? "Loading results…" : "Found one blue bicycle")
            }
            while nodes.count < 175 { add("AXRow", "Item \(nodes.count)", ["circle"]) }
        } else if active == "Browser" {
            if !onlyAfterFailedView || attempts > 0 {
                for line in source { add("AXStaticText", line, ["circle"]) }
            }
        } else {
            add("AXTextField", "Search", ["fill"], "empty search field, focused")
            let canEnter = written.isEmpty && (!requiresNewDocument || created > 0)
            add("AXTextArea", "Document body", canEnter ? ["fill"] : [],
                canEnter ? "empty and writable" : "fill unavailable")
            if reportFixture && !written.isEmpty {
                add("AXStaticText", "Harbor forecast", ["circle"])
            }
            if interruptFirstWrite {
                add("AXButton", "Show summary", ["click"])
                if summaryClicks > 0 { add("AXStaticText", "Summary visible") }
            }
        }
        return ControlMap(pid: pid, name: active, window: draftWindow ? app : nil, nodes: nodes, limited: active == "Catalog")
    }

    func makeCenter(network: @escaping () -> URLSession = { URLSession(configuration: .ephemeral) }) -> CommandCenter {
        let bad = CommandProblem("Unexpected operation outside the fixture.")
        var controls = DesktopControls(target: { _ in .current }, trusted: { _ in true },
            find: { _,_,_ in throw bad }, restore: { _ in throw bad },
            press: { _ in throw bad }, fill: { _,_ in throw bad })
        controls.inspect = { _,_ in self.map() }
        controls.windowBehind = { _ in
            guard self.active == "TextEdit" else { throw bad }
            self.switches += 1
            self.active = "Notes"
            return .current
        }
        controls.focus = { _ in self.beforeFocus?() }
        controls.isFocused = { $0 == .current }
        controls.browse = { url in
            self.pages.append(url.host ?? "")
            self.active = "Browser"
            if url.host == "history.example" {
                self.source = ["Harbor history", "The town was founded in 1847"]
            }
            return .current
        }
        controls.launch = { app in
            guard ["Notes", "TextEdit", "Browser"].contains(app) else { throw bad }
            self.active = app
            self.opened.append(app)
            return .current
        }
        controls.resolveWindow = { _ in
            self.attempts += 1
            throw CommandProblem("Ambiguous window.")
        }
        controls.perform = { map, step, _, _, _ in
            self.beforeDispatch?()
            try ActionBoundary.check()
            if self.interruptFirstWrite, step.action == "click", step.id == 3 {
                self.summaryClicks += 1
                try self.afterSummaryClick?()
            } else if self.active == "Catalog", step.action == "fill", let id = step.id, map.nodes[id].info.isSearch {
                self.attempts += 1
                if self.attempts == 1 {
                    throw CommandProblem("The field changed before typing.", safeToReplan: true)
                }
                self.written.append(step.value)
            } else if step.action == "circle", let id = step.id, map.nodes[id].info.label == "Harbor forecast" {
                self.marked = true
            } else if step.action == "shortcut", step.value.lowercased() == "cmd+n", self.active != "Browser" {
                self.created += 1
            } else if let revision = map.revision, step.action == "fill", step.id == revision.target.id {
                guard DesktopAccessibility.matchesDraft(self.body, expected: revision.draft.originalText)
                else { throw DraftRevision.changed }
                self.body = step.value
                self.written.append(step.value)
            } else if step.action == "fill", let id = step.id, map.nodes[id].info.role == "AXTextArea",
                      map.nodes[id].info.actions.contains("fill"), self.active != "Browser", self.written.isEmpty {
                if self.interruptFirstWrite, self.attempts == 0 {
                    self.attempts += 1
                    throw CommandProblem("The original window lost focus. Nothing was sent.")
                }
                self.destinations.append(map.name)
                self.written.append(step.value)
                self.body = step.value
                self.afterEntry?()
            } else { throw bad }
        }
        let center = CommandCenter(observeWorkspace: false, controls: controls, plannerSession: network)
        center.mode = .act
        return center
    }
}

@MainActor
final class TransferTests: XCTestCase {
    func testIndependentCheckPreventsDroppingAnUnrelatedLaterStep() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MapOnlyStub.self]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        let endpoint = try VideoEndpoint(baseURL: "https://overdelete.invalid/v1", model: "test", apiKey: "")
        let update = try await endpoint.taskUpdate("Skip the map, do the rest", speech: true, partial: true,
            during: "Read the totals, write a note, open the map, highlight the total and check the note.",
            steps: ["Read", "Write", "Map", "Highlight", "Check"], currentStep: 3, verified: [1,2], session: network)
        XCTAssertEqual(update.layout(count: 5, verified: [1,2]), [1,2,4,5])
    }

    func testTimedOutResultCheckRetriesOnlyTheReview() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MapOnlyStub.self]
        let network = URLSession(configuration: config)
        defer { network.invalidateAndCancel() }
        for fast in [true, false] {
            var endpoint = try VideoEndpoint(baseURL: "https://slowcheck.invalid/v1", model: "test", apiKey: "", fastPlanning: fast)
            let retry = expectation(description: "Only the result check is retried")
            endpoint.onPlanRetry = { _ in retry.fulfill() }
            let review = try await endpoint.review(goal: "Locate and circle the total", app: "Notes", controls: [],
                history: ["VERIFIED circle"], recognized: [], image: nil, session: network, steps: ["Locate", "Circle"])
            XCTAssertEqual(review, TaskReview(status: .verified, verified: [1,2]))
            await fulfillment(of: [retry], timeout: 1)
        }
    }

    func testCorrectionDuringUnacknowledgedClickThenAnotherDuringStalledInterpretation() async throws {
        let fixture = TransferFixture()
        fixture.active = "TextEdit"
        fixture.interruptFirstWrite = true
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        session.baseURL = "https://redirect.invalid/v1"
        let finished = expectation(description: "The latest plan completes")
        MapOnlyStub.stalled = { center.submit("Use Notes instead of Browser") }
        fixture.afterSummaryClick = {
            center.submit("Skip the summary", source: .voice)
            throw UnacknowledgedControl(status: .cannotComplete)
        }
        center.onOutcome = { _, _ in finished.fulfill() }
        defer {
            MapOnlyStub.stalled = nil
            fixture.afterSummaryClick = nil
            center.cancel()
        }
        center.submit("Show the summary, then open Browser and finish")
        await fulfillment(of: [finished], timeout: 8)
        XCTAssertEqual(fixture.summaryClicks, 1, trace(center))
        XCTAssertEqual(fixture.opened, ["Notes"], trace(center))
        XCTAssertEqual(center.log.entries.filter { $0.title == "Task redirected" }.count, 2)
        XCTAssertEqual(center.heldInputCount, 0)
        XCTAssertEqual(center.result, "Model · Finished.", trace(center))
    }

    func testVoiceAndTypingInterruptAHungThirdStepWithoutReplayingVerifiedWork() async throws {
        for source in [CommandCenter.Source.typed, .voice] {
            let fixture = TransferFixture()
            fixture.draftWindow = true
            let session = LiveSession()
            let center = amendedChain(fixture, session: session)
            session.baseURL = "https://reconcile.invalid/v1"
            let cancelled = expectation(description: "Stale planner request was cancelled")
            let finished = expectation(description: "Completed the updated plan")
            MapOnlyStub.stalled = {
                XCTAssertEqual(center.progress?.index, 2)
                center.submit("Actually skip sync and opening Browser, wait 80 milliseconds then highlight it.", source: source)
            }
            MapOnlyStub.interrupted = { cancelled.fulfill() }
            center.onOutcome = { _, _ in finished.fulfill() }
            defer {
                MapOnlyStub.stalled = nil
                MapOnlyStub.interrupted = nil
                center.cancel()
            }
            center.submit("Read the forecast, write a report, synchronize, highlight the report, then open Browser.")
            await fulfillment(of: [cancelled, finished], timeout: 10)
            XCTAssertEqual(fixture.opened, ["TextEdit"], trace(center))
            XCTAssertEqual(fixture.written, ["Harbor forecast 17°C"], trace(center))
            XCTAssertTrue(fixture.marked, trace(center))
            XCTAssertEqual(center.pendingInputCount, 0)
            XCTAssertEqual(center.heldInputCount, 0)
            XCTAssertFalse(center.busy)
            XCTAssertEqual(center.log.entries.filter { $0.title == "Task redirected" }.count, 1)
            XCTAssertEqual(center.log.entries.last { $0.title == "Checklist complete" }?.detail,
                           "4 of 4 verified", trace(center))
        }
    }

    private func liveSession() throws -> LiveSession {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["DIVE_DECK_PLANNER_TEST_URL"], let model = env["DIVE_DECK_PLANNER_TEST_MODEL"] else {
            throw XCTSkip("Opt in to a model test with synthetic source and editor windows.")
        }
        _ = NSApplication.shared
        let session = LiveSession()
        session.baseURL = url
        session.model = model
        if env["DIVE_DECK_QWEN_FAST"] == "1" { session.fastPlanning = true }
        session.editKey(env["DIVE_DECK_PLANNER_TEST_KEY"] ?? "")
        return session
    }

    private func trace(_ center: CommandCenter) -> String {
        center.log.entries.map { $0.title + " " + $0.detail }.joined(separator: " | ")
    }

    private func amendedChain(_ fixture: TransferFixture, session: LiveSession) -> CommandCenter {
        _ = NSApplication.shared
        fixture.reportFixture = true
        session.baseURL = "https://amend.invalid/v1"
        session.model = "test-planner"
        let center = fixture.makeCenter {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: configuration)
        }
        center.modelSession = session
        return center
    }

    private func sessionHistory(_ center: CommandCenter) throws -> TaskMemory {
        let suite = "DiveDeck.fixture." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
        let memory = TaskMemory(archive: TaskArchive(directory: URL.temporaryDirectory.appendingPathComponent(suite),
            semantic: false, keyProvider: { _ in throw MemoryProblem.key }), defaults: preferences)
        center.memory = memory
        return memory
    }

    private func timetable(_ memory: TaskMemory, _ scope: MemoryScope) {
        let date = Date() - 86400
        var entry = TaskMemoryRecord(.init("Find the original ferry timetable.", voice: true, time: date))
        entry.inputs.append(.init("Use the second sailing.", voice: true, time: date + 10, steps: [2]))
        entry.update(state: .verified, reply: "Voyage 417, Pier 8.", app: "Forecast Reader",
                     progress: nil, keys: [], at: date + 30)
        memory.save(entry, scope: scope)
        for index in 0..<25 {
            memory.save(TaskMemoryRecord(.init("unrelated old text \(index)", voice: false)), scope: scope)
        }
    }

    func testMemoryIntentScreeningAndSelectionDoNotLeakTheRestOfTheArchive() async throws {
        let fixture = TransferFixture()
        let session = LiveSession()
        session.baseURL = "https://recall.invalid/v1"
        session.model = "test-planner"
        session.editKey("current-connection-key")
        let center = fixture.makeCenter {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: configuration)
        }
        center.modelSession = session
        let scope = try XCTUnwrap(session.memoryScope)
        let memory = try sessionHistory(center)
        timetable(memory, scope)
        let other = try XCTUnwrap(MemoryScope(provider: .compatible, address: session.baseURL, credential: "other"))
        memory.save(TaskMemoryRecord(.init("ferry different-connection", voice: false)), scope: other)
        center.submit("The ferry was here yesterday", source: .voice)
        await center.waitForCommand()
        let snapshot = await memory.search("", mode: .smart, scope: scope)
        XCTAssertEqual(snapshot.total, 26)
        XCTAssertFalse(center.hasContext)
        XCTAssertFalse(center.log.entries.contains { $0.title == "Recalled earlier tasks" })
        center.submit("Remember the ferry?", source: .voice)
        await center.waitForCommand()
        XCTAssertEqual(center.result, "Model · Voyage 417, Pier 8.", trace(center))
        XCTAssertEqual(center.log.entries.filter { $0.title == "Recalled earlier tasks" }.count, 1)
        center.forgetConversation()
        memory.automatic = false
        center.submit("Remember the ferry?")
        await center.waitForCommand()
        XCTAssertEqual(center.result, "Model · No matching context.", trace(center))
        let picked = try XCTUnwrap(snapshot.entries.last)
        memory.select(picked, scope: scope)
        center.submit("Explain it")
        await center.waitForCommand()
        XCTAssertNil(memory.selected)
        XCTAssertEqual(center.result, "Model · Voyage 417, Pier 8.", trace(center))
        XCTAssertTrue(fixture.opened.isEmpty && fixture.written.isEmpty && fixture.pages.isEmpty)
        center.forgetConversation(eraseRecent: true)
        let kept = await memory.search("", mode: .smart, scope: scope)
        XCTAssertEqual(kept.total, 27)
        XCTAssertTrue(kept.entries.contains { $0.id == picked.id })
    }

    func testMemorySelectionHasPriorityOverUnrelatedBlockedTask() async throws {
        let fixture = TransferFixture()
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        let scope = try XCTUnwrap(session.memoryScope)
        let memory = try sessionHistory(center)
        let earlier = TaskMemoryRecord(.init("Explain the ferry route.", voice: false))
        memory.save(earlier, scope: scope)
        fixture.interruptFirstWrite = true
        center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains("lost focus"), trace(center))
        memory.select(earlier, scope: scope)
        center.submit("Continue")
        await center.waitForCommand()
        XCTAssertEqual(center.result, "Model · Ferry route explained.", trace(center))
        XCTAssertTrue(fixture.written.isEmpty)
        XCTAssertNil(memory.selected)
        XCTAssertFalse(center.log.entries.contains { $0.title == "Resuming checklist" })
    }

    func testMemoryCancellationDoesNotResurrectAnOlderBlockedAttempt() async throws {
        let fixture = TransferFixture()
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        let scope = try XCTUnwrap(session.memoryScope)
        let memory = try sessionHistory(center)
        fixture.interruptFirstWrite = true
        center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains("lost focus"))
        fixture.interruptFirstWrite = false
        fixture.beforeDispatch = {
            fixture.beforeDispatch = nil
            center.cancel()
        }
        center.submit("Keep going")
        await center.waitForCommand()
        let cancelled = await memory.search("", mode: .smart, scope: scope)
        XCTAssertEqual(cancelled.total, 1)
        XCTAssertEqual(cancelled.entries.first?.state, .cancelled)
        XCTAssertTrue(fixture.written.isEmpty)
        center.submit("Keep going", source: .voice)
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains("cancelled"), trace(center))
        XCTAssertTrue(fixture.written.isEmpty)
        center.forgetConversation(eraseRecent: true)
        let after = await memory.search("", mode: .smart, scope: scope)
        XCTAssertTrue(after.entries.isEmpty)
    }

    func testMemoryRetainsVoiceCorrectionTimingWhenLiveLogIsClearedDuringWork() async throws {
        let fixture = TransferFixture()
        fixture.draftWindow = true
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        let scope = try XCTUnwrap(session.memoryScope)
        let memory = try sessionHistory(center)
        let start = Date()
        let phrase = SpeechTimecode(sequence: 45, start: start, end: start + 1.25, estimated: false)
        fixture.afterEntry = {
            fixture.afterEntry = nil
            center.submit("Actually use one sentence", source: .voice, voiceTrace: 99, partialSpeech: true, speech: phrase)
            center.log.clear()
        }
        center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
        await center.waitForCommand()
        let history = await memory.search("", mode: .smart, scope: scope)
        let saved = try XCTUnwrap(history.entries.first)
        XCTAssertEqual(history.total, 1)
        XCTAssertEqual(saved.inputs.count, 2)
        XCTAssertEqual(saved.inputs.last?.speech, phrase)
        XCTAssertTrue(saved.inputs.last?.partial == true)
        XCTAssertEqual(saved.inputs.last?.kind, .correction)
        XCTAssertEqual(saved.inputs.last?.text, "Actually use one sentence")
        XCTAssertTrue(saved.inputs.last?.steps.contains(3) == true)
        XCTAssertEqual(saved.state, .verified)
        XCTAssertEqual(saved.checklist?.completed, 4)
        XCTAssertTrue(fixture.marked)
    }

    func testMemoryRetryKeepsTheOriginalAndItsProofAfterInterveningQuestions() async throws {
        let fixture = TransferFixture()
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        let scope = try XCTUnwrap(session.memoryScope)
        let memory = try sessionHistory(center)
        fixture.interruptFirstWrite = true
        let words = "Read this forecast, write a report in TextEdit, and highlight it."
        center.submit(words)
        await center.waitForCommand()
        XCTAssertTrue(center.result.contains("lost focus"), trace(center))
        let snapshot = await memory.search("", mode: .smart, scope: scope)
        let original = try XCTUnwrap(snapshot.entries.first)
        XCTAssertEqual(original.state, .blocked)
        for _ in 0..<4 {
            center.submit("What is two plus two?")
            await center.waitForCommand()
            XCTAssertEqual(center.result, "Model · Four.")
        }
        fixture.interruptFirstWrite = false
        center.submit("Keep going", source: .voice)
        await center.waitForCommand()
        let after = await memory.search("", mode: .smart, scope: scope)
        XCTAssertEqual(after.total, 5)
        let rescued = try XCTUnwrap(after.entries.first(where: { $0.id == original.id }))
        XCTAssertEqual(rescued.inputs.map(\.text), [words, "Keep going"])
        XCTAssertEqual(rescued.inputs.last?.kind, .retry)
        XCTAssertEqual(rescued.previousOutcomes.first?.state, .blocked)
        XCTAssertEqual(rescued.state, .verified, trace(center))
        XCTAssertEqual(rescued.checklist?.completed, 4)
        XCTAssertNil(rescued.parent)
        XCTAssertEqual(fixture.opened, ["TextEdit"])
        XCTAssertEqual(fixture.written, ["Harbor forecast 17°C"])
        XCTAssertTrue(fixture.marked)
        for _ in 0..<12 {
            center.submit("What is two plus two?")
            await center.waitForCommand()
        }
        center.forgetConversation(eraseRecent: true)
        let erased = await memory.search("", mode: .smart, scope: scope)
        XCTAssertEqual(erased.total, 0)
    }

    func testLiveMemoryFindsAnOlderCorrectedRequestWithoutReplayingIt() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        let center = fixture.makeCenter()
        center.modelSession = session
        let scope = try XCTUnwrap(session.memoryScope)
        let memory = try sessionHistory(center)
        timetable(memory, scope)
        center.submit("What voyage number and pier did we find for the ferry timetable yesterday? Just answer from our previous conversation. Do not open anything.")
        await center.waitForCommand()
        XCTAssertTrue(center.log.entries.contains { $0.title == "Recalled earlier tasks" }, trace(center))
        XCTAssertTrue(center.result.contains("417") && center.result.contains("8"), trace(center))
        XCTAssertTrue(fixture.opened.isEmpty && fixture.pages.isEmpty && fixture.written.isEmpty)
    }

    func testTimedPauseAcceptsVoiceFollowUpsRevisionsAndImmediateStop() async throws {
        _ = NSApplication.shared
        for update in ["Then tell me what happened", "Actually wait 200 milliseconds", "stop"] {
            let fixture = TransferFixture()
            let session = LiveSession()
            session.baseURL = "https://timer.invalid/v1"
            session.model = "test-planner"
            let center = fixture.makeCenter {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = [MapOnlyStub.self]
                return URLSession(configuration: configuration)
            }
            center.modelSession = session
            defer { center.cancel() }
            let start = ContinuousClock.now
            center.submit("Wait for 600 milliseconds, then circle Harbor forecast")
            while !center.result.hasPrefix("Waiting ·"), center.busy, ContinuousClock.now - start < .seconds(2) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(center.result.hasPrefix("Waiting ·"), trace(center))
            XCTAssertFalse(fixture.marked)
            center.submit(update, source: .voice)
            await center.waitForCommand()
            let events = center.log.entries
            if update == "stop" {
                XCTAssertFalse(center.busy)
                XCTAssertFalse(fixture.marked)
                XCTAssertFalse(events.contains { $0.title == "Timed pause complete" })
            } else {
                let revised = update.hasPrefix("Actually")
                XCTAssertTrue(fixture.marked, trace(center))
                XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(revised ? 200 : 600))
                XCTAssertEqual(events.filter { $0.title == "Timed pause" }.count, revised ? 2 : 1)
                let times = events.filter { $0.title == "Timed pause complete" }
                XCTAssertEqual(times.count, 1)
                XCTAssertTrue(times.first?.detail.contains(revised ? "200 ms" : "600 ms") == true)
                XCTAssertEqual(events.filter { $0.title == "Checklist complete" }.count, 1, trace(center))
                if !revised { XCTAssertTrue(center.result.contains("follow-up ran"), trace(center)) }
            }
        }
    }

    func testVoiceCanFinishAnEmptyTypedInterruptionWithAnUnlabelledPlan() async throws {
        let fixture = TransferFixture()
        fixture.draftWindow = true
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        defer { center.cancel() }
        fixture.afterEntry = {
            fixture.afterEntry = nil
            center.setEditingUpdate(true)
            XCTAssertTrue(center.editingUpdate)
            center.submit("Actually use one sentence", source: .voice)
        }
        center.submit("Put this forecast in a TextEdit report and highlight it.")
        let deadline = ContinuousClock.now + .seconds(5)
        while center.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(center.busy, trace(center))
        XCTAssertFalse(center.editingUpdate)
        XCTAssertEqual(fixture.written, ["Harbor forecast 17°C", "Harbor forecast is 17°C."], trace(center))
        XCTAssertTrue(fixture.marked, trace(center))
        XCTAssertTrue(center.log.entries.contains { $0.title == "Checklist complete" })
        XCTAssertFalse(center.log.entries.contains { $0.title == "Verified step 3" },
                       "A receipt for a general step cannot prove the whole outcome.")
    }

    func testVoiceCorrectionKeepsAnUnfinishedTypedUpdateOnHold() async throws {
        let fixture = TransferFixture()
        fixture.draftWindow = true
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        let voice = VoiceSession(log: center.log)
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let inputs = InputController(voice: voice, commands: center, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                     listen: {})
        inputs.setMicrophone(true)
        defer { inputs.setMicrophone(false); center.cancel() }
        let unsubmitted = "Then read it back"
        fixture.afterEntry = {
            fixture.afterEntry = nil
            inputs.updateTypedDraft(unsubmitted)
            let id = voice.beginSimulatedUtterance()
            voice.receive("Actually use one sentence", final: true, id: id)
        }
        center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
        let deadline = ContinuousClock.now + .seconds(5)
        while center.busy && !center.result.hasPrefix("Paused while you type") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(center.editingUpdate && center.busy, trace(center))
        XCTAssertEqual(center.draft, unsubmitted)
        XCTAssertEqual(fixture.written, ["Harbor forecast 17°C"])
        XCTAssertFalse(fixture.marked)
        XCTAssertTrue(center.log.entries.contains { $0.title == "Task redirected" })
        center.draft = ""
        center.submit(unsubmitted, source: .typed)
        await center.waitForCommand()
        XCTAssertEqual(fixture.written, ["Harbor forecast 17°C", "Harbor forecast is 17°C."])
        XCTAssertTrue(fixture.marked)
        XCTAssertEqual(center.result, "Model · I read it back.", trace(center))
        XCTAssertEqual(center.log.entries.filter { $0.title == "Starting queued request" }.count, 1)
    }

    func testCorrectionAfterWriteNeedsUnchangedDraftAndKeepsHighlight() async throws {
        for userEdited in [false, true] {
            let fixture = TransferFixture()
            fixture.draftWindow = true
            let session = LiveSession()
            let center = amendedChain(fixture, session: session)
            defer { center.cancel() }
            fixture.afterEntry = {
                fixture.afterEntry = nil
                if userEdited { fixture.body += "\nUser edits" }
                center.submit("Actually use one sentence", source: userEdited ? .typed : .voice)
            }
            center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
            await center.waitForCommand()
            XCTAssertEqual(fixture.opened, ["TextEdit"], trace(center))
            XCTAssertEqual(fixture.created, 0)
            XCTAssertEqual(fixture.destinations, ["TextEdit"])
            if userEdited {
                XCTAssertEqual(fixture.body, "Harbor forecast 17°C\nUser edits")
                XCTAssertEqual(fixture.written.count, 1)
                XCTAssertTrue(center.result.contains("untouched"), trace(center))
                XCTAssertFalse(fixture.marked)
            } else {
                XCTAssertEqual(fixture.written, ["Harbor forecast 17°C", "Harbor forecast is 17°C."], trace(center))
                XCTAssertTrue(fixture.marked, trace(center))
                XCTAssertTrue(center.log.entries.contains { $0.title == "Checklist complete" }, trace(center))
            }
        }
    }

    func testTypedAndSpokenCorrectionsKeepTheSourceAndTheWholeOriginalTail() async throws {
        for source in [CommandCenter.Source.typed, .voice] {
            let fixture = TransferFixture()
            let session = LiveSession()
            let center = amendedChain(fixture, session: session)
            defer { center.cancel() }
            fixture.beforeDispatch = {
                fixture.beforeDispatch = nil
                fixture.source = ["This is no longer the forecast"]
                if source == .typed {
                    center.setEditingUpdate(true)
                    XCTAssertTrue(center.editingUpdate)
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(120))
                        XCTAssertTrue(fixture.written.isEmpty)
                        center.submit("No, put it in Notes instead", source: source)
                    }
                } else { center.submit("No, put it in Notes instead", source: source) }
            }
            center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
            await center.waitForCommand()
            XCTAssertEqual(fixture.opened, ["TextEdit", "Notes"], trace(center))
            XCTAssertEqual(fixture.written, ["Harbor forecast 17°C"], trace(center))
            XCTAssertEqual(fixture.destinations, ["Notes"])
            XCTAssertTrue(fixture.marked, trace(center))
            XCTAssertFalse(center.editingUpdate)
            XCTAssertEqual(center.pendingInputCount, 0)
            XCTAssertEqual(center.heldInputCount, 0)
            XCTAssertEqual(center.log.entries.filter { $0.title == "Task plan" }.count, 1)
            XCTAssertEqual(center.log.entries.filter { $0.title == "Task redirected" }.count, 1)
            XCTAssertEqual(center.log.entries.filter { $0.title == "Checklist complete" }.last?.detail,
                           "4 of 4 verified", trace(center))
        }
    }

    func testFollowUpDuringFocusDoesNotSuppressAnUnsentAction() async throws {
        let fixture = TransferFixture()
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        fixture.beforeFocus = {
            fixture.beforeFocus = nil
            center.submit("Then read it back", source: .voice)
        }
        center.submit("Read the forecast, write a short report, and highlight it.")
        await center.waitForCommand()
        XCTAssertEqual(fixture.destinations, ["TextEdit"], trace(center))
        XCTAssertTrue(fixture.marked)
        XCTAssertEqual(center.result, "Model · I read it back.", trace(center))
        XCTAssertEqual(center.log.entries.filter { $0.title == "Starting queued request" }.count, 1)
    }

    func testBlockedPrerequisiteHoldsFollowUpUntilSuccessfulRetry() async throws {
        let fixture = TransferFixture()
        let session = LiveSession()
        let center = amendedChain(fixture, session: session)
        fixture.interruptFirstWrite = true
        center.submit("Read this forecast, write a report in TextEdit, and highlight it.")
        center.submit("Then read it back")
        await center.waitForCommand()
        XCTAssertTrue(fixture.written.isEmpty)
        XCTAssertTrue(center.result.contains("lost focus"), trace(center))
        XCTAssertEqual(center.heldInputCount, 1)
        XCTAssertFalse(center.busy)
        XCTAssertFalse(center.log.entries.contains { $0.title == "Starting queued request" })
        fixture.interruptFirstWrite = false
        center.submit("Keep going")
        await center.waitForCommand()
        XCTAssertEqual(center.heldInputCount, 0, trace(center))
        XCTAssertEqual(fixture.written, ["Harbor forecast 17°C"])
        XCTAssertTrue(fixture.marked)
        XCTAssertEqual(center.result, "Model · I read it back.", trace(center))
    }

    func testCorrectionBeforeWriteThenTwoFollowUpsRunOnceInSpeechOrder() async throws {
        _ = NSApplication.shared
        let fixture = TransferFixture()
        fixture.active = "TextEdit"
        let session = LiveSession()
        session.baseURL = "https://speech.invalid/v1"
        session.model = "test-planner"
        let center = fixture.makeCenter {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: config)
        }
        center.modelSession = session
        let voice = VoiceSession(log: center.log)
        let suite = "DiveDeckSpeechTests." + UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let input = InputController(voice: voice, commands: center, defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                    listen: {})
        input.setMicrophone(true)
        defer { input.setMicrophone(false); center.cancel() }
        let initial = voice.beginSimulatedUtterance()
        voice.receive("Write to this document", final: true, id: initial)
        var pending = 0
        fixture.beforeFocus = {
            fixture.beforeFocus = nil
            pending = voice.beginSimulatedUtterance()
            voice.meter(0.4, id: pending)
            voice.receive("No, use the window", final: false, id: pending)
            XCTAssertTrue(input.canFinish)
            XCTAssertTrue(voice.panelCaption(input).contains("No, use the window"))
        }
        let deadline = ContinuousClock.now + .seconds(4)
        while pending == 0 && center.busy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotEqual(pending, 0, trace(center))
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertTrue(fixture.written.isEmpty)
        XCTAssertTrue(center.busy)
        voice.receive("No, use the window behind", final: true, id: pending)
        voice.receive("Stale callback", final: true, id: pending)
        for phrase in ["Yes", "They bought a table yesterday", "Then write the report", "Read that back"] {
            let id = voice.beginSimulatedUtterance()
            voice.receive(phrase, final: true, id: id)
        }
        XCTAssertEqual(center.pendingInputCount, 4)
        input.setMicrophone(false)
        await center.waitForCommand()
        XCTAssertTrue(fixture.opened.isEmpty, trace(center))
        XCTAssertEqual(fixture.switches, 1)
        XCTAssertEqual(fixture.written, ["Report ready."], trace(center))
        XCTAssertEqual(center.pendingInputCount, 0)
        XCTAssertFalse(center.busy)
        XCTAssertEqual(center.log.transcript.map(\.detail), ["Write to this document", "No, use the window behind",
            "Yes", "They bought a table yesterday", "Then write the report", "Read that back"])
        XCTAssertEqual(center.log.entries.filter { $0.kind == .input }.map(\.detail),
            ["Write to this document", "No, use the window behind", "Then write the report", "Read that back"])
        XCTAssertEqual(center.log.entries.filter { $0.title == "Queued after this task" }.count, 2)
        XCTAssertEqual(center.log.entries.filter { $0.title == "Task redirected" }.count, 1)
        XCTAssertEqual(center.log.entries.filter { $0.title == "Speech ignored" }.count, 2)
        XCTAssertEqual(center.result, "Model · Report ready.")
    }

    func testUnrecognizedInterruptionCannotCauseTheOldWriteOrInventANewOne() async throws {
        _ = NSApplication.shared
        for speech in ["Forget that and stop working", "I meant a different target"] {
            let fixture = TransferFixture()
            fixture.active = "TextEdit"
            let session = LiveSession()
            session.baseURL = "https://speech.invalid/v1"
            session.model = "test-planner"
            let center = fixture.makeCenter {
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [MapOnlyStub.self]
                return URLSession(configuration: config)
            }
            center.modelSession = session
            center.submit("Write to this document")
            center.submit(speech, source: .voice)
            await center.waitForCommand()
            XCTAssertTrue(fixture.written.isEmpty)
            XCTAssertFalse(center.busy)
            XCTAssertEqual(center.pendingInputCount, 0)
            if speech.hasPrefix("I meant") {
                XCTAssertTrue(center.result.contains("Paused before"), trace(center))
                XCTAssertEqual(center.heldInputCount, 1)
                center.discardFollowUps()
                XCTAssertEqual(center.heldInputCount, 0)
            } else {
                XCTAssertTrue(center.log.entries.contains { $0.title == "Stopped by voice" })
            }
        }
    }

    func testLivePartialSpeechSkipsStalledStepAndRetainsTheTail() async throws {
        let session = try liveSession()
        let endpoint = try session.makeEndpoint()
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        var current = TaskProgress(steps: ["Read the totals", "Write the note", "Open the map", "Highlight the total", "Check the note"],
                                   checks: ["read", "write", "launch", "highlight", "result"])
        current.checklist.confirm(1, with: .source)
        current.checklist.confirm(2, with: .textReadBack)
        current.begin(3)
        current.needsRepair()
        var feedback = TaskFeedback()
        try feedback.recover("The map did not open.")
        let update = try await endpoint.taskUpdate("Skip the map entirely, do the rest", speech: true, partial: true,
            during: "Read the totals, write a note, open the map, highlight the total and check the note.",
            steps: current.steps, currentStep: 3, verified: [1, 2], editableDraftSteps: [2],
            progress: .init(current, feedback: feedback, delay: nil, queued: 0), session: network)
        XCTAssertEqual(update.intent, .revise)
        XCTAssertNotNil(current.reconcile(update))
        XCTAssertEqual(current.steps, ["Read the totals", "Write the note", "Highlight the total", "Check the note"])
        XCTAssertEqual(current.checklist.unfinished, [3, 4])
    }

    func testLiveSpeechDuringTaskUsesOnlyUserInstructions() async throws {
        let session = try liveSession()
        let endpoint = try session.makeEndpoint()
        let network = URLSession(configuration: .ephemeral)
        defer { network.invalidateAndCancel() }
        for (phrase, expected) in [
            ("No, use the window behind this one instead", TaskUpdate.Intent.revise),
            ("Then write a full report about what you find", .queue),
            ("My cousin bought a green table last week", .ignore),
            ("Please stop working on that now", .stop)
        ] {
            let decision = try await endpoint.taskUpdate(phrase, speech: true, partial: false, during: "Read the forecast in this window",
                                                          steps: ["Inspect the forecast"], currentStep: 1, verified: [], session: network)
            XCTAssertEqual(decision.intent, expected, phrase)
        }
    }

    func testLiveCorrectionAfterDeliveryRevisesJustTheDraftAndStillHighlights() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        fixture.draftWindow = true
        fixture.reportFixture = true
        let center = fixture.makeCenter()
        center.modelSession = session
        fixture.afterEntry = {
            fixture.afterEntry = nil
            center.submit("Actually, use one sentence instead of a list in the same note. Keep both facts and the circle.", source: .voice)
        }
        center.submit("Read the Harbor forecast temperature and wind speed from this window. Write both as a bulleted list in the blank TextEdit document, then circle the Harbor forecast label in that editor.")
        await center.waitForCommand()
        XCTAssertEqual(fixture.destinations, ["TextEdit"], trace(center))
        XCTAssertEqual(fixture.written.count, 2, trace(center))
        XCTAssertTrue(fixture.body.contains("17") && fixture.body.contains("23"), trace(center))
        XCTAssertFalse(fixture.body.contains("\n"))
        XCTAssertTrue(fixture.marked, trace(center))
        XCTAssertTrue(center.log.entries.contains { $0.title == "Checklist complete" }, trace(center))
    }

    func testLiveTimedDraftCorrectionContinuesThroughTheFinalMarker() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        fixture.draftWindow = true
        fixture.reportFixture = true
        let center = fixture.makeCenter()
        center.modelSession = session
        defer { center.cancel() }
        center.submit("Read the Harbor forecast temperature and wind speed from this window. Write both as a bulleted list in the blank TextEdit document. After writing, wait one second, then circle the Harbor forecast label in that editor.")
        let deadline = ContinuousClock.now + .seconds(30)
        while !center.result.hasPrefix("Waiting ·"), center.busy, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard center.result.hasPrefix("Waiting ·") else { return XCTFail(trace(center)) }
        XCTAssertEqual(fixture.written.count, 1, trace(center))
        XCTAssertFalse(fixture.marked)
        center.submit("Change that list in the same document to one sentence instead. Keep both facts, the pause and the circle.", source: .typed)
        await center.waitForCommand()
        let events = center.log.entries.map(\.title)
        XCTAssertEqual(fixture.written.count, 2, trace(center))
        XCTAssertEqual(fixture.destinations, ["TextEdit"], trace(center))
        XCTAssertFalse(fixture.body.contains("\n"))
        XCTAssertTrue(fixture.body.contains("17") && fixture.body.contains("23"))
        XCTAssertTrue(fixture.marked, trace(center))
        XCTAssertEqual(events.filter { $0 == "Timed pause complete" }.count, 1, trace(center))
        XCTAssertTrue(events.contains("Checklist complete"), trace(center))
        let revision = try XCTUnwrap(events.firstIndex(of: "Revised the draft"))
        let elapsed = try XCTUnwrap(events.firstIndex(of: "Timed pause complete"))
        let completion = try XCTUnwrap(events.firstIndex(of: "Checklist complete"))
        XCTAssertLessThan(revision, elapsed)
        XCTAssertLessThan(elapsed, completion)
    }

    func testLiveCorrectionRedirectsAnOriginalTransferAndKeepsHighlight() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        fixture.reportFixture = true
        let center = fixture.makeCenter()
        center.modelSession = session
        fixture.beforeDispatch = {
            guard fixture.active == "TextEdit" else { return }
            fixture.beforeDispatch = nil
            fixture.source = ["Unrelated page"]
            center.submit("No, write it in Notes instead. Keep the rest the same.", source: .voice)
        }
        center.submit("Read the Harbor forecast temperature from this window. Put it in the blank TextEdit document, then circle the Harbor forecast label in the destination.")
        await center.waitForCommand()
        XCTAssertEqual(fixture.destinations, ["Notes"], trace(center))
        XCTAssertTrue(fixture.written.first?.contains("17") == true)
        XCTAssertTrue(fixture.marked, trace(center))
        XCTAssertTrue(center.log.entries.contains { $0.title == "Checklist complete" }, trace(center))
    }

    func testRetryPreservesTheSourceAndRepairsOnlyTheMissingOutcome() async throws {
        _ = NSApplication.shared
        let fixture = TransferFixture()
        fixture.interruptFirstWrite = true
        let session = LiveSession()
        session.baseURL = "https://checklist.invalid/v1"
        session.model = "test-planner"
        let center = fixture.makeCenter {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: config)
        }
        center.modelSession = session
        center.submit("Read the temperature from the current forecast, put it in TextEdit, then show the summary.")
        await center.waitForCommand()
        XCTAssertTrue(fixture.written.isEmpty)
        XCTAssertTrue(center.result.contains("lost focus"), trace(center))
        XCTAssertTrue(center.log.entries.contains { $0.title == "Unfinished checklist" && $0.detail == "1 of 3 verified" })
        fixture.source = ["New, unrelated browser page"]
        center.submit("Keep going", source: .voice)
        await center.waitForCommand()
        XCTAssertEqual(fixture.opened, ["TextEdit"], trace(center))
        XCTAssertEqual(fixture.written, ["17°C"])
        XCTAssertEqual(fixture.summaryClicks, 1)
        XCTAssertEqual(center.log.entries.filter { $0.title == "Outcome check" }.map(\.detail),
                       ["incomplete", "verified"], trace(center))
        XCTAssertTrue(center.log.entries.contains { $0.title == "Resuming checklist" })
        let completed = try XCTUnwrap(center.log.entries.last { $0.title == "Checklist complete" })
        XCTAssertEqual(completed.detail, "3 of 3 verified")
        XCTAssertEqual(completed.context.filter { $0.hasPrefix("✓") }.count, 3)
        XCTAssertEqual(center.result, "Model · Summary ready.")
    }

    func testChangedSearchFieldAndSlowResultsRecoverWithoutDuplicateInput() async throws {
        _ = NSApplication.shared
        let fixture = TransferFixture()
        fixture.active = "Catalog"
        let session = LiveSession()
        session.model = "catalog-test"
        session.baseURL = "https://search.invalid/v1"
        let center = fixture.makeCenter {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: config)
        }
        center.modelSession = session
        center.submit("Find a blue bicycle in this catalog.")
        await center.waitForCommand()
        XCTAssertEqual(fixture.attempts, 2, trace(center))
        XCTAssertEqual(fixture.written, ["blue bicycle"])
        XCTAssertEqual(center.log.entries.filter { $0.title == "Outcome check" }.map(\.detail),
                       ["uncertain", "verified"], trace(center))
        XCTAssertEqual(center.result, "Model · Found it.", trace(center))
    }

    func testMissingSnapshotReobservesAndHighlightsWithoutCoordinates() async throws {
        _ = NSApplication.shared
        let fixture = TransferFixture()
        fixture.onlyAfterFailedView = true
        let session = LiveSession()
        session.model = "qwen-test"
        session.baseURL = "https://test.invalid/v1"
        let center = fixture.makeCenter {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: config)
        }
        center.modelSession = session
        let voice = VoiceSession(log: center.log)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let input = InputController(voice: voice, commands: center, defaults: defaults, listen: {})
        XCTAssertFalse(input.speakReplies)
        var captions = [String]()
        let listener = voice.$taskStatus.sink { captions.append($0) }
        defer { listener.cancel() }
        input.setMicrophone(true)
        voice.onCommand?("Highlight Harbor forecast on this page.")
        XCTAssertTrue(center.busy)
        voice.onStop?()
        XCTAssertFalse(input.microphone)
        XCTAssertTrue(center.busy, "Mute must not cancel the pending model request")
        await center.waitForCommand()
        XCTAssertFalse(input.microphone)
        XCTAssertEqual(voice.response, center.result)
        XCTAssertFalse(voice.compactPanel(input))
        XCTAssertFalse(center.log.entries.contains { $0.title == "Command cancelled" })
        XCTAssertTrue(center.log.entries.contains { $0.title == "Microphone muted" && $0.detail.contains("continues") })
        XCTAssertEqual(fixture.attempts, 1, trace(center))
        XCTAssertTrue(fixture.marked, trace(center))
        XCTAssertEqual(center.result, "Model · Highlighted.", trace(center))
        XCTAssertTrue(captions.contains { $0.contains("Step 2 of 2") })
        XCTAssertFalse(captions.contains { $0.contains("Do not repeat") || $0.contains("FAILED") || $0.contains("AXPress") })
        XCTAssertEqual(voice.taskStatus, "")
        XCTAssertTrue(center.log.entries.contains { $0.title == "Using controls without an image" })
    }

    func testLiveVoiceTransfersWeatherToNewNote() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        fixture.requiresNewDocument = true
        let center = fixture.makeCenter()
        center.modelSession = session
        center.submit("Go to https://forecast.example and check the weather. Put the temperature and wind speed into a new note in Notes.", source: .voice)
        await center.waitForCommand()
        let log = trace(center)
        XCTAssertEqual(fixture.opened, ["Notes"], log)
        XCTAssertEqual(fixture.created, 1, log)
        XCTAssertEqual(fixture.written.count, 1, log)
        XCTAssertTrue(fixture.written.first?.contains("17") == true && fixture.written.first?.contains("23") == true, log)
        XCTAssertTrue(center.log.entries.contains { $0.title == "Outcome check" && $0.detail == "verified" }, log)
    }

    func testLiveTransferFromOpenWindowIntoBlankEditor() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        fixture.source = ["Ferry schedule", "East pier departure 08:23", "Gate B7"]
        let center = fixture.makeCenter()
        center.modelSession = session
        center.submit("Read the departure time and gate for East pier from the current webpage and write both into TextEdit.")
        await center.waitForCommand()
        let log = trace(center)
        XCTAssertEqual(fixture.opened, ["TextEdit"], log)
        XCTAssertEqual(fixture.written.count, 1, log)
        XCTAssertTrue(fixture.written.first?.contains("08:23") == true && fixture.written.first?.contains("B7") == true, log)
        XCTAssertTrue(center.log.entries.contains { $0.title == "Outcome check" && $0.detail == "verified" }, log)
    }

    func testRejectedReturnToFirstSourceCarriesBothFactsIntoEditor() async throws {
        _ = NSApplication.shared
        let session = LiveSession()
        session.baseURL = "https://revisit.invalid/v1"
        session.model = "qwen-test"
        let fixture = TransferFixture()
        let center = fixture.makeCenter {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MapOnlyStub.self]
            return URLSession(configuration: config)
        }
        center.modelSession = session
        center.submit("Collect temperature and founding year and put them in TextEdit.", source: .voice)
        await center.waitForCommand()
        let log = trace(center)
        XCTAssertEqual(fixture.pages, ["forecast.example", "history.example"], log)
        XCTAssertEqual(fixture.opened, ["TextEdit"], log)
        XCTAssertEqual(fixture.written, ["17°C. Founded in 1847."], log)
        XCTAssertTrue(log.contains("Skipped repeated navigation"), log)
        XCTAssertTrue(log.contains("Outcome check verified"), log)
    }

    func testLiveTwoSourcesToEditor() async throws {
        let session = try liveSession()
        let fixture = TransferFixture()
        let center = fixture.makeCenter()
        center.modelSession = session
        center.submit("Look up the current Harbor temperature at https://forecast.example then the town's founding year at https://history.example and write both facts in the blank document in TextEdit.",
                      source: .voice, partialSpeech: true)
        await center.waitForCommand()
        let log = trace(center)
        XCTAssertEqual(fixture.pages, ["forecast.example", "history.example"], log)
        XCTAssertEqual(fixture.opened, ["TextEdit"], log)
        XCTAssertEqual(fixture.written.count, 1, log)
        XCTAssertTrue(fixture.written.first?.contains("17") == true && fixture.written.first?.contains("1847") == true, log)
        XCTAssertTrue(log.contains("Outcome check verified"), log)
    }

    func testCycleGuardSeparatesDifferentDestinationsAndAllowsNewRequestsAfterWrite() {
        let a = MacStep(action: "openURL", id: nil, value: "https://test.example/search?q=one")
        let b = MacStep(action: "openURL", id: nil, value: "https://test.example/search?q=two")
        let c = MacStep(action: "openApp", id: nil, value: "Writer")
        let alias = MacStep(action: "openURL", id: nil, value: "https://test.example/search?utm_source=any&q=one")
        var route = TaskNavigation()
        route.completed(a)
        XCTAssertFalse(route.repeats(b, hasSource: true, inEditor: false))
        route.completed(b)
        route.completed(c)
        XCTAssertTrue(route.repeats(alias, hasSource: true, inEditor: true))
        route.completed(a)
        XCTAssertTrue(route.repeats(b, hasSource: false, inEditor: false))
        route.completed(MacStep(action: "fill", id: 2, value: "First result"))
        XCTAssertFalse(route.repeats(a, hasSource: false, inEditor: true))
    }

    func testTransferLimitsExcludeFieldsPromptsAndSecrets() async {
        let fixture = TransferFixture()
        fixture.source = ["Forecast", "Forecast", "Password: never", "api_key: private"] +
            (0...100).map { "Line " + String($0) }
        var source = fixture.map()
        let read = TaskReading(map: source, recognized: ["Forecast", "Wind"])
        XCTAssertEqual(read?.text.count, 60)
        XCTAssertEqual(read?.text.prefix(3), ["Forecast", "Wind", "Line 0"])
        source.hasProtectedFields = true
        XCTAssertNil(TaskReading(map: source, recognized: ["hidden"]))
        source.hasProtectedFields = false
        source.dialog = TaskDialog(kind: .sheet, title: "Alert")
        XCTAssertNil(TaskReading(map: source, recognized: []))
        fixture.active = "TextEdit"
        XCTAssertNil(TaskReading(map: fixture.map(), recognized: []))
    }

    func testNavigationAndSearchBoxAreNotVerifiedWrites() async {
        let fixture = TransferFixture()
        var task = TaskTransfer()
        task.leaving(fixture.map(), on: MacStep(action: "openApp", id: nil, value: "Notes"), recognized: [])
        XCTAssertEqual(task.readings.first?.text, fixture.source)
        fixture.active = "Notes"
        let editor = fixture.map()
        task.verifiedEntry(in: editor, step: MacStep(action: "fill", id: 1, value: "search"))
        XCTAssertFalse(task.didWrite)
        task.verifiedEntry(in: editor, step: MacStep(action: "fill", id: 2, value: "text"))
        XCTAssertTrue(task.didWrite)
        XCTAssertTrue(task.alreadyWritten(MacStep(action: "shortcut", id: nil, value: "cmd+n"), in: "Notes"))
        XCTAssertTrue(task.alreadyWritten(MacStep(action: "fill", id: 2, value: "text"), in: "Notes"))
        XCTAssertFalse(task.alreadyWritten(MacStep(action: "shortcut", id: nil, value: "cmd+n"), in: "TextEdit"))
        XCTAssertTrue(TaskTransfer().readings.isEmpty)
    }
}
#endif
