import ApplicationServices
import Foundation

/// A receipt for one read-back-verified document body, kept only in the
/// running goal. No AX handles survive completion or enter a model request.
struct DraftRevision {
    struct Target: Equatable {
        let id: Int
        let step: Int
    }

    var step: Int
    let originalText: String
    private let pid: pid_t
    private let window: AXUIElement
    private let field: AXUIElement
    private let label: String

    init?(verified write: MacStep, step: Int, in map: ControlMap) {
        guard write.action == "fill", !write.value.isEmpty, step > 0,
              let id = write.id, map.nodes.indices.contains(id),
              map.nodes[id].info.role == "AXTextArea",
              map.nodes[id].info.actions.contains("fill") || map.revision?.target.id == id,
              let window = map.window, !map.hasProtectedFields, map.dialog == nil else { return nil }
        self.step = step
        self.window = window
        pid = map.pid
        field = map.nodes[id].element
        label = map.nodes[id].info.label
        originalText = write.value
    }

    static var changed: CommandProblem {
        CommandProblem("I couldn’t verify the original draft. I left the current text untouched.")
    }

    func target(in map: ControlMap) throws -> Target {
        guard map.pid == pid, let current = map.window, CFEqual(window, current),
              !map.hasProtectedFields, map.dialog == nil else { throw Self.changed }
        let matches = map.nodes.filter {
            $0.info.role == "AXTextArea" && $0.info.label == label && CFEqual($0.element, field)
        }
        guard matches.count == 1, let node = matches.first, !node.info.actions.contains("fill"),
              map.nodes.indices.contains(node.info.id), CFEqual(map.nodes[node.info.id].element, field)
        else { throw Self.changed }
        return Target(id: node.info.id, step: step)
    }
}

extension ControlMap {
    /// A revision has one destination. It cannot launch another app or choose
    /// a newly created blank field, even if the model proposes one.
    var planningControls: [ControlInfo] {
        guard let revision else { return nodes.map(\.info) }
        return nodes.map { node in
            let info = node.info
            let editable = info.id == revision.target.id
            return ControlInfo(id: info.id, role: info.role, label: info.label, rect: info.rect,
                               actions: editable ? ["fill"] : [],
                               state: editable ? "Revise this task's draft" : info.state)
        }
    }
}
