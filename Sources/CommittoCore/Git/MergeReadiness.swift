import Foundation

/// The "Ready to merge?" card (SPEC §7.2): provider requirements plus Committo's own gates.
public struct MergeReadiness: Equatable, Sendable {
    public enum State: Equatable, Sendable { case passed, failed, pending, notRun, info }
    public enum Gate: String, Sendable { case mergeable, checks, approvals, signatures, rules, localCI, agentReview, agentTest, security, securityCage }
    public struct Item: Equatable, Sendable, Identifiable {
        public var id: Gate { gate }
        public let gate: Gate, title: String, detail: String, state: State
        /// The provider refuses the merge until this passes; the rest is advice.
        public let required: Bool
    }
    public var items: [Item] = []
    public var blockers: [Item] { items.filter { $0.required && ($0.state == .failed || $0.state == .pending) } }
    public var warnings: [Item] { items.filter { !$0.required && $0.state == .failed } }
    public var headline: String {
        if !blockers.isEmpty { return "Not ready: \(blockers.count) requirement\(blockers.count == 1 ? "" : "s") open" }
        if !warnings.isEmpty { return "Mergeable, with \(warnings.count) warning\(warnings.count == 1 ? "" : "s")" }
        return "Ready to merge"
    }

    /// Outcomes of the gates Committo runs itself; nil = not run.
    public struct Local: Equatable, Sendable {
        public var ciPassed: Bool?
        public var reviewVerdict: String?
        public var testPassed: Bool?
        /// SecurityCage findings; the gate shows only when it is installed.
        public var cageInstalled: Bool
        public var cageFindings: [Finding]?
        public init(ciPassed: Bool? = nil, reviewVerdict: String? = nil, testPassed: Bool? = nil, cageInstalled: Bool = false, cageFindings: [Finding]? = nil) {
            self.ciPassed = ciPassed; self.reviewVerdict = reviewVerdict; self.testPassed = testPassed
            self.cageInstalled = cageInstalled; self.cageFindings = cageFindings
        }
    }

    /// The last APPROVE / REQUEST_CHANGES / COMMENT named in an agent review.
    public static func reviewVerdict(_ text: String) -> String? {
        text.split { !($0.isLetter || $0 == "_") }.last { ["APPROVE", "REQUEST_CHANGES", "COMMENT"].contains($0) }.map(String.init)
    }

    public static func evaluate(isDraft: Bool, checks: [CheckRun], context: MergeContext, findings: [Finding], local: Local = Local()) -> MergeReadiness {
        var out = MergeReadiness()
        func add(_ g: Gate, _ title: String, _ detail: String, _ state: State, required: Bool = false) {
            out.items.append(Item(gate: g, title: title, detail: detail, state: state, required: required))
        }
        let rules = context.rules
        if isDraft { add(.mergeable, "Mergeable", "Still a draft.", .failed, required: true) }
        else if context.mergeable == false { add(.mergeable, "Mergeable", "Conflicts with the base branch.", .failed, required: true) }
        else if context.behindBase { add(.mergeable, "Mergeable", "Behind the base branch; update it first.", .failed, required: true) }
        else if context.mergeable == nil { add(.mergeable, "Mergeable", "The provider hasn't said yet.", .pending) }
        else { add(.mergeable, "Mergeable", "No conflicts with the base branch.", .passed, required: true) }

        let bad: Set<String> = ["failure", "failed", "timed_out", "cancelled", "canceled", "action_required"]
        let good: Set<String> = ["success", "neutral", "skipped"]
        let needsChecks = !rules.requiredChecks.isEmpty || rules.requiresPassingChecks
        // With named required checks only those block; others are advice.
        let counted = rules.requiredChecks.isEmpty ? checks : checks.filter { rules.requiredChecks.contains($0.name) }
        let failing = counted.filter { bad.contains($0.conclusion ?? "") }.map(\.name)
        let waiting = counted.filter { !good.contains($0.conclusion ?? "") && !bad.contains($0.conclusion ?? "") }.map(\.name)
            + rules.requiredChecks.filter { n in !checks.contains { $0.name == n } }
        if !failing.isEmpty { add(.checks, "Checks", "Failing: \(failing.joined(separator: ", "))", .failed, required: needsChecks) }
        else if !waiting.isEmpty { add(.checks, "Checks", "Waiting for: \(waiting.joined(separator: ", "))", .pending, required: needsChecks) }
        else if counted.isEmpty { add(.checks, "Checks", rules.requiresPassingChecks ? "No pipeline has run." : "No checks reported.", rules.requiresPassingChecks ? .pending : .info, required: rules.requiresPassingChecks) }
        else { add(.checks, "Checks", "\(counted.count) passed.", .passed, required: needsChecks) }

        let need = rules.requiredApprovals, have = context.approvals.count
        if !context.changesRequested.isEmpty { add(.approvals, "Reviews", "Changes requested by \(context.changesRequested.joined(separator: ", ")).", .failed, required: need > 0) }
        else if need > 0 { add(.approvals, "Reviews", "\(have) of \(need) required approval\(need == 1 ? "" : "s").", have >= need ? .passed : .pending, required: true) }
        else { add(.approvals, "Reviews", have == 0 ? "No approval required." : "Approved by \(context.approvals.joined(separator: ", ")).", have == 0 ? .info : .passed) }

        if rules.requiresSignatures { add(.signatures, "Signed commits", "The ruleset requires signed commits.", .info, required: true) }
        if !context.rulesKnown { add(.rules, "Ruleset", "The branch rules could not be read; the provider may still refuse.", .info) }

        add(.localCI, "Local CI", local.ciPassed.map { $0 ? "Passed on this Mac." : "Failed on this Mac." } ?? "Not run.", state(local.ciPassed))
        let verdict = local.reviewVerdict
        add(.agentReview, "Agent review", verdict ?? "Not run.", verdict == nil ? .notRun : verdict == "APPROVE" ? .passed : verdict == "REQUEST_CHANGES" ? .failed : .info)
        add(.agentTest, "Agent test", local.testPassed.map { $0 ? "The agent's tests passed." : "The agent's tests failed." } ?? "Not run.", state(local.testPassed))
        let high = findings.filter { $0.severity >= .high }.count
        add(.security, "Security scan", high == 0 ? "No high findings in added lines." : "\(high) high or critical finding\(high == 1 ? "" : "s").", high == 0 ? .passed : .failed)
        if local.cageInstalled {
            if let cage = local.cageFindings {
                let n = cage.filter { $0.severity >= .high }.count
                add(.securityCage, "SecurityCage", n > 0 ? "\(n) high or critical item\(n == 1 ? "" : "s")." : cage.isEmpty ? "No items." : "\(cage.count) lower item\(cage.count == 1 ? "" : "s").", n > 0 ? .failed : .passed)
            } else { add(.securityCage, "SecurityCage", "Not scanned yet.", .notRun) }
        }
        return out
    }
    static func state(_ b: Bool?) -> State { b.map { $0 ? .passed : .failed } ?? .notRun }
}
