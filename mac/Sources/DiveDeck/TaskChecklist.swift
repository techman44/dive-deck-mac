import Foundation

/// A milestone is an outcome, not a command. Keep its proof separate from
/// the current pointer so a proposed jump to step 4 cannot tick off steps 1–3.
struct TaskChecklist: Codable, Equatable {
    enum Check: String, Codable, CaseIterable { case launch, read, write, highlight, result }
    enum State: String, Codable { case pending, working, checking, verified, blocked }
    enum Proof: String, Codable {
        case foreground, source, textReadBack, overlay, elapsed, outcome

        var label: String {
            switch self {
            case .foreground: "App opened"
            case .source: "Source captured"
            case .textReadBack: "Text read back"
            case .overlay: "Highlight displayed"
            case .elapsed: "Time elapsed"
            case .outcome: "Outcome checked"
            }
        }
    }
    struct Item: Codable, Equatable {
        let step: Int
        let check: Check
        var state: State = .pending
        var proof: Proof?
        var attempts = 0

        var symbol: String {
            switch state {
            case .pending: "circle"
            case .working: "arrow.right.circle.fill"
            case .checking: "clock"
            case .verified: "checkmark.circle.fill"
            case .blocked: "exclamationmark.circle.fill"
            }
        }

        var description: String {
            switch state {
            case .pending: "Pending"
            case .working: "In progress"
            case .checking: "Checking result"
            case .verified: proof?.label ?? "Verified"
            case .blocked: "Needs attention"
            }
        }

        var marker: String {
            switch state {
            case .pending: "○"
            case .working: "→"
            case .checking: "◷"
            case .verified: "✓"
            case .blocked: "!"
            }
        }
    }

    private(set) var items: [Item]

    init(count: Int, checks: [String]? = nil) {
        items = (0..<count).map { index in
            let kind = checks?.count == count ? checks.flatMap { Check(rawValue: $0[index]) } : nil
            return Item(step: index + 1, check: kind ?? .result)
        }
    }

    var completed: Int { items.filter { $0.state == .verified }.count }
    var unfinished: [Int] { items.filter { $0.state != .verified }.map(\.step) }
    var next: Int? { items.first(where: { $0.state == .blocked })?.step ?? unfinished.first }
    var summary: String { "\(completed) of \(items.count) verified" }

    /// A number can change, but proof must stay with its original outcome.
    mutating func align(_ order: [Int], edits: [Int: TaskUpdate.Change]) {
        let old = items
        items = order.enumerated().map { index, id in
            let prior = old.indices.contains(id - 1) ? old[id - 1] : nil
            let check = edits[id]?.check ?? prior?.check ?? .result
            var item = Item(step: index + 1, check: check)
            if let prior {
                item.attempts = prior.attempts
                item.state = prior.state == .blocked || prior.state == .working ? .pending : prior.state
                item.proof = prior.proof
            }
            return item
        }
    }

    func lines(_ steps: [String]) -> [String] {
        zip(items, steps).map { item, title in
            "\(item.marker) \(item.step). \(title) · \(item.description)"
        }
    }

    mutating func begin(_ number: Int) {
        guard items.indices.contains(number - 1) else { return }
        for i in items.indices where items[i].state == .working { items[i].state = .checking }
        guard items[number - 1].state != .verified else { return }
        items[number - 1].state = .working
        items[number - 1].attempts += 1
    }

    mutating func needsCheck(_ number: Int) {
        guard items.indices.contains(number - 1), items[number - 1].state == .working else { return }
        items[number - 1].state = .checking
    }

    mutating func block(_ number: Int) {
        guard items.indices.contains(number - 1), items[number - 1].state != .verified else { return }
        items[number - 1].state = .blocked
    }

    mutating func reopen(_ number: Int) {
        guard number > 0, number <= items.count else { return }
        items[number - 1].state = .pending
        items[number - 1].proof = nil
    }

    /// Locally verifiable, single-purpose milestones only. A query readback
    /// does not prove that a result was found. A click does not prove success.
    @discardableResult
    mutating func confirm(_ number: Int, with proof: Proof) -> Bool {
        let i = number - 1
        guard items.indices.contains(i), items[i].state != .verified else { return false }
        switch (items[i].check, proof) {
        case (.launch, .foreground), (.read, .source), (.write, .textReadBack),
             (.highlight, .overlay), (.result, .elapsed), (_, .outcome): break
        default: return false
        }
        items[i].proof = proof
        items[i].state = .verified
        return true
    }

    /// Evidence from the separate outcome check can reopen a mistaken
    /// intermediate result. Never use these numbers as control identifiers.
    mutating func apply(_ review: TaskReview) {
        for number in review.verified { confirm(number, with: .outcome) }
        for number in review.missing where items.indices.contains(number - 1) {
            items[number - 1].state = .blocked
            items[number - 1].proof = nil
        }
        if review.status == .verified {
            for i in items.indices { confirm(i + 1, with: .outcome) }
        }
    }
}

struct TaskReview: Equatable {
    let status: VideoEndpoint.Outcome
    var verified = [Int]()
    var missing = [Int]()

    func withElapsedTimes(_ checklist: TaskChecklist) -> Self {
        guard status == .incomplete else { return self }
        let elapsed = Set(checklist.items.filter { $0.proof == .elapsed }.map(\.step))
        guard !elapsed.isDisjoint(with: missing) else { return self }
        let pending = missing.filter { !elapsed.contains($0) }
        let done = Set(verified).union(elapsed)
        let result: VideoEndpoint.Outcome = pending.isEmpty ?
            (done.count == checklist.items.count ? .verified : .uncertain) : .incomplete
        return Self(status: result, verified: done.sorted(), missing: pending)
    }

    /// A native overlay is deliberately excluded from the target's controls
    /// and images. Only settle an exact match when all other work is verified.
    func confirmingDisplayedLabel(_ step: Int, checklist: TaskChecklist) -> Self {
        guard status == .incomplete, missing == [step],
              checklist.items.contains(where: {
                  $0.step == step && $0.state == .verified && $0.check == .highlight && $0.proof == .overlay
              }),
              Set(verified).union([step]) == Set(checklist.items.map(\.step)) else { return self }
        return Self(status: .verified, verified: checklist.items.map(\.step))
    }

    static func requestedLabel(_ label: String, in title: String) -> Bool {
        let value = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (2...100).contains(value.count) else { return false }
        let literal = NSRegularExpression.escapedPattern(for: value)
        return title.range(of: #"(?<![\p{L}\d])"# + literal + #"(?![\p{L}\d])"#,
                           options: [.caseInsensitive, .regularExpression]) != nil
    }

    static func parse(_ text: String, count: Int) -> Self {
        struct Report: Decodable {
            let status: VideoEndpoint.Outcome
            let verifiedSteps: [Int]?
            let missingSteps: [Int]?
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let json = trimmed.hasPrefix("```json") && trimmed.hasSuffix("```") ?
            String(trimmed.dropFirst(7).dropLast(3)) : trimmed
        let unknown = Self(status: .uncertain)
        guard let report = try? JSONDecoder().decode(Report.self, from: Data(json.utf8)) else { return unknown }
        let verified = Set(report.verifiedSteps ?? [])
        let missing = Set(report.missingSteps ?? [])
        guard verified.union(missing).allSatisfy({ $0 > 0 && $0 <= count }),
              verified.isDisjoint(with: missing) else { return unknown }
        var status = report.status
        if !missing.isEmpty { status = .incomplete }
        // Preserve compatibility with models returning status only. If a
        // detailed report is provided it must account for every milestone.
        if status == .verified, report.verifiedSteps != nil, verified.count != count { status = .uncertain }
        if status != .verified, verified.count == count, count > 0 { return unknown }
        return Self(status: status, verified: verified.sorted(), missing: missing.sorted())
    }
}

struct TaskProgress: Equatable {
    private(set) var steps: [String]
    var index: Int
    var recovering = false
    var checklist: TaskChecklist

    init(steps: [String], index: Int = 0, checks: [String]? = nil, resuming prior: TaskChecklist? = nil) {
        self.steps = steps
        checklist = prior.flatMap { $0.items.count == steps.count ? $0 : nil } ??
            TaskChecklist(count: steps.count, checks: checks)
        self.index = prior != nil ? (checklist.next ?? 1) - 1 : index
    }

    var title: String { steps[index] }
    var caption: String { "Step \(index + 1) of \(steps.count) · " + title }
    var lines: [String] { checklist.lines(steps) }

    mutating func begin(_ number: Int?) {
        if let n = number, steps.indices.contains(n - 1) { index = n - 1 }
        checklist.begin(index + 1)
    }

    mutating func needsRepair() {
        if checklist.items[index].state == .verified, let number = checklist.next { index = number - 1 }
        checklist.block(index + 1)
    }

    /// The old-to-new map is shared by the checklist and all execution receipts.
    struct Revision {
        let numbers: [Int: Int]
        let invalidated: Set<Int>
        let affected: [Int]
        let structural: Bool
    }

    mutating func reconcile(_ update: TaskUpdate) -> Revision? {
        let verified = checklist.items.filter { $0.state == .verified }.map(\.step)
        guard let order = update.layout(count: steps.count, verified: verified) else { return nil }
        let edits = Dictionary(uniqueKeysWithValues: (update.changes ?? []).map { ($0.step, $0) })
        let numbers = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0 + 1) })
        let structural = order != Array(1...steps.count)
        var changed = Set(edits.keys)
        if !structural && changed.isEmpty { changed.insert(index + 1) }
        for item in checklist.items {
            if item.proof == .elapsed, let position = numbers[item.step], position > 1,
               order[position - 2] != item.step - 1 || changed.contains(item.step - 1) {
                changed.insert(item.step)
            }
            if let draft = update.rewriteStep, draft > 0, item.step > draft, item.check == .highlight {
                changed.insert(item.step)
            }
        }
        let invalidated = changed.union(update.removeSteps ?? [])
        let affected = changed.compactMap { numbers[$0] }.sorted()
        steps = order.map { edits[$0]?.title ?? steps[$0 - 1] }
        checklist.align(order, edits: edits)
        for number in affected { checklist.reopen(number) }
        index = (checklist.next ?? steps.count) - 1
        recovering = false
        return Revision(numbers: numbers, invalidated: invalidated, affected: affected, structural: structural)
    }

    @discardableResult
    mutating func revise(_ update: TaskUpdate) -> [Int] {
        reconcile(update)?.affected ?? []
    }
}
