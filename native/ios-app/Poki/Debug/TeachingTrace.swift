#if DEBUG
import Foundation
import PokiCore

struct TeachingTrace {
    enum Interruption { case secureField, unsupportedChange, readFailed, system }
    enum Poll { case waiting, sampled, leftTarget, interrupted, stopped, paused }
    struct Control: Hashable {
        let type: String
        let name: String
        var field: Bool { type != "Switch" }
    }

    struct Change: Identifiable {
        let id = UUID()
        let control: Control
        let second: Int
        var replacement = ""
    }

    let bundle: String
    private var previous = [Control: Int]()
    private var unsupported: [Int]?
    var changes = [Change]()
    private(set) var interruption: Interruption?

    init(bundle: String) { self.bundle = bundle }

    mutating func finish() {
        previous.removeAll()
        unsupported = nil
    }

    mutating func interrupt(_ reason: Interruption) {
        changes.removeAll()
        finish()
        interruption = reason
    }

    mutating func receive(_ nodes: [PKElementNode]?, second: Int) -> Poll {
        guard let nodes, !nodes.isEmpty else {
            interrupt(.readFailed)
            return .interrupted
        }
        sample(nodes, second: second)
        return interruption == nil ? .sampled : .interrupted
    }

    mutating func sample(_ nodes: [PKElementNode], second: Int) {
        guard interruption == nil else { return }
        if nodes.contains(where: { $0.type == "SecureTextField" }) {
            interrupt(.secureField)
            return
        }
        var current = [Control: Int]()
        var other = [Int]()
        var duplicates = Set<Control>()
        for node in nodes where node.enabled && !node.frame.isEmpty {
            let key: Control
            let state: Int
            switch node.type {
            case "Switch":
                guard let label = node.label, !label.isEmpty, label.count <= 80,
                      let value = node.value, ["0", "1"].contains(value) else { continue }
                key = Control(type: node.type, name: label)
                state = value == "1" ? 1 : 0
            case "TextField", "SearchField":
                guard let identifier = node.identifier, !identifier.isEmpty, identifier.count <= 80 else { continue }
                key = Control(type: node.type, name: identifier)
                state = node.value?.hashValue ?? 0
            case "Slider", "Stepper", "PickerWheel", "SegmentedControl", "NavigationBar":
                var hash = Hasher()
                hash.combine(node.type)
                hash.combine(node.label)
                hash.combine(node.value)
                hash.combine(node.selected)
                other.append(hash.finalize())
                continue
            default: continue
            }
            if current.updateValue(state, forKey: key) != nil { duplicates.insert(key) }
        }
        for key in duplicates { current[key] = nil }
        let changed = current.keys.filter { previous[$0] != nil && previous[$0] != current[$0] }
        if let unsupported, unsupported != other || changed.count > 1 || (!changed.isEmpty && changes.count >= 20) {
            interrupt(.unsupportedChange)
            return
        }
        unsupported = other
        previous = current
        guard let control = changed.first else { return }
        if control.field && changes.last?.control == control { return }
        changes.append(Change(control: control, second: second))
    }

    func skill(named name: String) -> Skill? {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard interruption == nil, !title.isEmpty, title.count <= 80, !changes.isEmpty else { return nil }
        var params = [String: String]()
        var steps = [SkillStep]()
        for change in changes {
            let c = change.control
            let target = SkillTarget(type: c.type, label: c.field ? nil : c.name,
                                     identifier: c.field ? c.name : nil, x: -1, y: -1)
            if c.field {
                guard !change.replacement.isEmpty else { return nil }
                let key = "text_\(params.count + 1)"
                params[key] = change.replacement
                steps.append(SkillStep(action: ["type": .string("{{\(key)}}"), "ref": "@", "clear": true],
                                       target: target, app: bundle))
            } else {
                steps.append(SkillStep(action: ["tap": "@"], target: target, app: bundle, expect: [c.name]))
            }
        }
        return Skill(name: title, description: "", app: bundle, steps: steps, params: params, expect: [],
                     read: [], runs: 0, ok: 0, failuresInARow: 0, lastStop: nil, lastMs: nil,
                     savedBy: SkillStore.owner, created: .now, updated: .now, locked: true)
    }
}
#endif
