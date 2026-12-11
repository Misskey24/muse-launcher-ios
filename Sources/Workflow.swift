import Foundation

// MARK: - Workflow models (clean-room, FEATURES.md section 1.7)
//
// A workflow is a local, deterministic state machine. The app never
// calls a model API: after the user explicitly starts a run, it fills
// a prompt into the chosen account's muse.ai composer, sends it,
// waits in the foreground for the reply, and archives the extracted
// text. Every step is visible and cancellable, and any failure stops
// the run at that step for a retry / skip / abort decision.

enum WorkflowCapability: String, Codable, CaseIterable, Equatable {
    case research
    case browser
    case writing
    case code
    case imageGen = "image_gen"
    case videoGen = "video_gen"

    /// Tolerant mapping for planner output aliases.
    static func from(_ raw: String?) -> WorkflowCapability {
        let value = (raw ?? "")
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        switch value {
        case "research", "search", "analysis", "investigation":
            return .research
        case "browser", "web", "browsing":
            return .browser
        case "code", "coding", "programming", "development":
            return .code
        case "image_gen", "image", "image_generation", "picture":
            return .imageGen
        case "video_gen", "video", "video_generation":
            return .videoGen
        default:
            return .writing
        }
    }

    var localizationKey: String { "workflow_capability_\(rawValue)" }
}

enum WorkflowNodeStatus: String, Codable, Equatable {
    case pending
    case ready
    case running
    case verifying
    case committed
    case rework
    case failed
    case skipped

    var isTerminal: Bool {
        self == .committed || self == .skipped || self == .failed
    }

    /// A dependency in this state no longer blocks downstream nodes.
    /// Failed is deliberately not satisfying: the user must retry,
    /// skip, or replan first.
    var satisfiesDependency: Bool {
        self == .committed || self == .skipped
    }

    var localizationKey: String { "workflow_node_\(rawValue)" }
}

enum WorkflowRunStatus: String, Codable, Equatable {
    case draft
    case planning
    case planReview
    case running
    case paused
    case needsAttention
    case completed
    case failed
    case cancelled

    var isActive: Bool {
        switch self {
        case .planning, .planReview, .running, .paused, .needsAttention:
            return true
        case .draft, .completed, .failed, .cancelled:
            return false
        }
    }

    var localizationKey: String { "workflow_status_\(rawValue)" }
}

/// Which automated step the engine is currently performing. Persisted
/// so a run interrupted by relaunch can resume at the right place
/// instead of re-sending a message blindly.
enum WorkflowPhase: String, Codable, Equatable {
    case planning
    case executing
    case reviewing
    case replanning
}

enum WorkflowVerdict: String, Codable, Equatable {
    case pass
    case rework
    case replan
}

struct WorkflowNode: Identifiable, Codable, Equatable {
    /// Planner-supplied stable id (sanitized, unique within the run).
    var id: String
    var title: String
    var instructions: String
    var acceptance: String
    var capability: WorkflowCapability
    var dependencies: [String]
    /// Free-text role hint from the planner (display only).
    var suggestedRole: String
    /// User-pinned executor; nil lets the engine rotate.
    var assignedAccountID: UUID?
    var status: WorkflowNodeStatus = .pending
    var attempts: Int = 0
    var reworkCount: Int = 0
    /// Accounts that already failed this node (avoid immediate reuse).
    var failedAccountIDs: [UUID] = []
    /// Accounts whose capability breaker tripped on this node.
    /// Two distinct accounts => poison node (see engine).
    var breakerAccountIDs: [UUID] = []
    var executorAccountID: UUID?
    var criticAccountID: UUID?
    var output: String = ""
    var outputSummary: String = ""
    var reviewVerdict: WorkflowVerdict?
    var reviewReason: String = ""
    /// Critic feedback fed back into the next attempt.
    var reworkFeedback: String = ""
    var lastError: String = ""
    var poisoned: Bool = false
    var poisonReason: String = ""
    var startedAt: Date?
    var finishedAt: Date?
    /// Claim lease; an expired lease on resume returns the node to
    /// the pool instead of assuming the step is still running.
    var leaseExpiresAt: Date?
    /// Assistant-message baseline captured before dispatch, so a
    /// retry after timeout/relaunch waits for the same reply instead
    /// of sending the prompt twice.
    var baselineAssistantCount: Int = 0
    var baselineAssistantText: String = ""
}

/// A point where the engine stopped and needs a user decision.
/// Persisted with the run so the decision survives relaunch.
struct WorkflowAttention: Codable, Equatable {
    enum Kind: String, Codable, Equatable {
        /// Planner reply could not be parsed into a DAG.
        case planParseFailed
        /// Composer already holds an unrelated draft.
        case composerDraft
        /// Sending the message could not be confirmed.
        case sendFailed
        /// Reply did not finish within the step timeout.
        case replyTimeout
        /// Page is waiting for a permission approval.
        case waitingApproval
        /// Reply finished but no assistant text could be extracted.
        case outputMissing
        /// Output looks anomalous (empty / oversized / error-like).
        case poisonOutput
        /// Critic reply could not be parsed into a verdict.
        case verdictParseFailed
        /// No eligible account (all breakers / deleted / logged out).
        case noEligibleAccount
        /// Generic step failure.
        case stepFailed
    }

    var kind: Kind
    var nodeID: String?
    var accountID: UUID?
    var message: String
    /// Raw text the user may want to inspect or edit (planner reply,
    /// extracted output, critic reply).
    var rawText: String = ""
    var createdAt: Date = Date()
}

struct WorkflowRun: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var title: String
    var task: String
    var participantIDs: [UUID]
    var plannerAccountID: UUID
    var status: WorkflowRunStatus = .draft
    var phase: WorkflowPhase = .planning
    var nodes: [WorkflowNode] = []
    var graphVersion: Int = 1
    var replanCount: Int = 0
    var currentNodeID: String?
    var currentAccountID: UUID?
    /// Human-readable current step for the banner / detail header.
    var currentStepText: String = ""
    var attention: WorkflowAttention?
    /// Baseline for planner/replan replies (node baselines live on
    /// the node itself).
    var baselineAssistantCount: Int = 0
    var baselineAssistantText: String = ""
    var summary: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
    var startedAt: Date?
    var finishedAt: Date?

    var committedCount: Int {
        nodes.filter { $0.status == .committed }.count
    }

    var progressText: String {
        "\(committedCount)/\(nodes.count)"
    }

    func node(id: String?) -> WorkflowNode? {
        guard let id else { return nil }
        return nodes.first { $0.id == id }
    }
}

struct WorkflowTemplate: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var task: String
    var participantIDs: [UUID]
    var plannerAccountID: UUID?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

/// Capability circuit breaker: after repeated failures the same
/// account stops receiving nodes of that capability for a cooldown;
/// the node itself returns to the pool with no penalty.
struct WorkflowBreaker: Codable, Equatable {
    var accountID: UUID
    var capability: WorkflowCapability
    var cooldownUntil: Date
    var reason: String
    var trippedAt: Date = Date()
}

// MARK: - Planner / critic output parsing (tolerant, bounded)

enum WorkflowPlanParser {
    static let maxNodes = 30
    static let maxTextLength = 8_000

    struct ParseFailure: Error, Equatable {
        var message: String
    }

    /// Extracts a DAG from a planner reply. Accepts a JSON code block,
    /// bare JSON, or JSON embedded in prose; field names have aliases.
    /// `allowedExternalIDs` are already-committed node ids a replanned
    /// graph may depend on without redefining them.
    static func parsePlan(
        from text: String,
        allowedExternalIDs: Set<String> = []
    ) -> Result<[WorkflowNode], ParseFailure> {
        guard let jsonText = extractJSONText(from: text),
              let data = jsonText.data(using: .utf8),
              data.count <= 512 * 1024,
              let root = try? JSONSerialization.jsonObject(with: data) else {
            return .failure(ParseFailure(message: "no_json"))
        }
        let rawNodes: [[String: Any]]
        if let array = root as? [[String: Any]] {
            rawNodes = array
        } else if let object = root as? [String: Any] {
            var found: [[String: Any]]?
            for key in ["nodes", "tasks", "subtasks", "steps", "plan", "items"] {
                if let array = object[key] as? [[String: Any]] {
                    found = array
                    break
                }
            }
            guard let found else {
                return .failure(ParseFailure(message: "no_nodes"))
            }
            rawNodes = found
        } else {
            return .failure(ParseFailure(message: "no_nodes"))
        }
        guard !rawNodes.isEmpty, rawNodes.count <= maxNodes else {
            return .failure(ParseFailure(message: "node_count"))
        }

        var nodes: [WorkflowNode] = []
        var seenIDs = Set<String>()
        for (index, raw) in rawNodes.enumerated() {
            let rawID = stringValue(raw, keys: ["id", "key", "node_id", "nodeId"])
            let id = sanitizeID(rawID) ?? "node_\(index + 1)"
            guard !seenIDs.contains(id), !allowedExternalIDs.contains(id) else {
                return .failure(ParseFailure(message: "duplicate_id"))
            }
            seenIDs.insert(id)
            let title = stringValue(raw, keys: ["title", "name", "summary"]) ?? ""
            let instructions = stringValue(
                raw,
                keys: ["instructions", "instruction", "description", "task", "prompt", "detail", "details"]
            ) ?? ""
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(ParseFailure(message: "empty_node"))
            }
            let acceptance = stringValue(
                raw,
                keys: ["acceptance", "acceptance_criteria", "acceptanceCriteria", "criteria", "done_when", "doneWhen"]
            ) ?? ""
            let capability = WorkflowCapability.from(
                stringValue(raw, keys: ["capability", "skill", "type", "kind"])
            )
            let role = stringValue(
                raw,
                keys: ["suggested_role", "suggestedRole", "role", "assignee_role", "owner_role"]
            ) ?? ""
            var dependencies: [String] = []
            for key in ["dependencies", "deps", "depends_on", "dependsOn", "after", "requires"] {
                if let list = raw[key] as? [Any] {
                    dependencies = list.compactMap { item in
                        (item as? String).flatMap { sanitizeID($0) }
                    }
                    break
                }
                if let single = raw[key] as? String, let dep = sanitizeID(single) {
                    dependencies = [dep]
                    break
                }
            }
            dependencies = Array(NSOrderedSet(array: dependencies)) as? [String] ?? dependencies
            nodes.append(WorkflowNode(
                id: id,
                title: String(title.prefix(200)),
                instructions: String(instructions.prefix(maxTextLength)),
                acceptance: String(acceptance.prefix(2_000)),
                capability: capability,
                dependencies: dependencies,
                suggestedRole: String(role.prefix(80))
            ))
        }

        // Dependencies must exist (in-graph or committed external),
        // never self, and the graph must be acyclic.
        let knownIDs = seenIDs.union(allowedExternalIDs)
        for node in nodes {
            for dep in node.dependencies {
                guard dep != node.id, knownIDs.contains(dep) else {
                    return .failure(ParseFailure(message: "bad_dependency"))
                }
            }
        }
        if hasCycle(nodes: nodes) {
            return .failure(ParseFailure(message: "cycle"))
        }
        return .success(nodes)
    }

    /// Three-colour DFS cycle check over in-graph edges.
    static func hasCycle(nodes: [WorkflowNode]) -> Bool {
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var state: [String: Int] = [:] // 0 unvisited, 1 in stack, 2 done
        func visit(_ id: String) -> Bool {
            state[id] = 1
            for dep in byID[id]?.dependencies ?? [] where byID[dep] != nil {
                if state[dep] == 1 { return true }
                if state[dep] == nil, visit(dep) { return true }
            }
            state[id] = 2
            return false
        }
        for node in nodes where state[node.id] == nil {
            if visit(node.id) { return true }
        }
        return false
    }

    /// Validates a user-edited node list with the same rules.
    static func validate(
        nodes: [WorkflowNode],
        allowedExternalIDs: Set<String> = []
    ) -> String? {
        guard !nodes.isEmpty, nodes.count <= maxNodes else { return "node_count" }
        var seen = Set<String>()
        for node in nodes {
            guard sanitizeID(node.id) == node.id,
                  !seen.contains(node.id),
                  !allowedExternalIDs.contains(node.id) else {
                return "duplicate_id"
            }
            seen.insert(node.id)
            if node.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || node.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "empty_node"
            }
        }
        let known = seen.union(allowedExternalIDs)
        for node in nodes {
            for dep in node.dependencies where dep == node.id || !known.contains(dep) {
                return "bad_dependency"
            }
        }
        if hasCycle(nodes: nodes) { return "cycle" }
        return nil
    }

    struct CriticVerdict {
        var verdict: WorkflowVerdict
        var reason: String
    }

    /// Parses a blind-review reply: JSON block preferred, then a
    /// leading PASS / REWORK / REPLAN keyword as a tolerant fallback.
    static func parseVerdict(from text: String) -> CriticVerdict? {
        if let jsonText = extractJSONText(from: text),
           let data = jsonText.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let raw = (stringValue(object, keys: ["verdict", "decision", "result", "conclusion"]) ?? "")
                .uppercased()
            let reason = stringValue(object, keys: ["reason", "reasons", "feedback", "comment", "explanation"]) ?? ""
            if raw.contains("REPLAN") {
                return CriticVerdict(verdict: .replan, reason: String(reason.prefix(2_000)))
            }
            if raw.contains("REWORK") || raw.contains("FAIL") || raw.contains("REJECT") {
                return CriticVerdict(verdict: .rework, reason: String(reason.prefix(2_000)))
            }
            if raw.contains("PASS") || raw.contains("APPROVE") || raw.contains("OK") {
                return CriticVerdict(verdict: .pass, reason: String(reason.prefix(2_000)))
            }
        }
        let head = String(text.prefix(400)).uppercased()
        if head.contains("REPLAN") {
            return CriticVerdict(verdict: .replan, reason: String(text.prefix(2_000)))
        }
        if head.contains("REWORK") {
            return CriticVerdict(verdict: .rework, reason: String(text.prefix(2_000)))
        }
        if head.contains("PASS") {
            return CriticVerdict(verdict: .pass, reason: String(text.prefix(2_000)))
        }
        return nil
    }

    /// Delivery block a worker may append; plain text is also accepted.
    struct Delivery {
        var summary: String
        var result: String
    }

    static func parseDelivery(from text: String) -> Delivery? {
        guard let jsonText = extractJSONText(from: text),
              let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let result = stringValue(object, keys: ["result", "output", "deliverable", "content"])
        let summary = stringValue(object, keys: ["summary", "abstract", "tldr"])
        guard result != nil || summary != nil else { return nil }
        return Delivery(
            summary: String((summary ?? "").prefix(1_000)),
            result: String((result ?? summary ?? "").prefix(60_000))
        )
    }

    /// Finds the most plausible JSON payload: fenced code blocks first
    /// (last one wins, replies often end with the payload), then the
    /// outermost brace/bracket span.
    static func extractJSONText(from text: String) -> String? {
        let capped = String(text.prefix(200_000))
        var blocks: [String] = []
        var searchStart = capped.startIndex
        while let open = capped.range(of: "```", range: searchStart..<capped.endIndex) {
            let afterOpen = open.upperBound
            guard let close = capped.range(of: "```", range: afterOpen..<capped.endIndex) else {
                break
            }
            var block = String(capped[afterOpen..<close.lowerBound])
            // Drop a language tag line such as "json".
            if let newline = block.firstIndex(of: "\n") {
                let firstLine = block[..<newline]
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                if firstLine == "json" || firstLine.isEmpty {
                    block = String(block[block.index(after: newline)...])
                }
            }
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
                blocks.append(trimmed)
            }
            searchStart = close.upperBound
        }
        if let last = blocks.last {
            return last
        }
        // Bare JSON embedded in prose: outermost span.
        let firstBrace = capped.firstIndex(of: "{")
        let firstBracket = capped.firstIndex(of: "[")
        let start: String.Index?
        switch (firstBrace, firstBracket) {
        case let (brace?, bracket?): start = min(brace, bracket)
        case let (brace?, nil): start = brace
        case let (nil, bracket?): start = bracket
        case (nil, nil): start = nil
        }
        guard let start else { return nil }
        let lastBrace = capped.lastIndex(of: "}")
        let lastBracket = capped.lastIndex(of: "]")
        let end: String.Index?
        switch (lastBrace, lastBracket) {
        case let (brace?, bracket?): end = max(brace, bracket)
        case let (brace?, nil): end = brace
        case let (nil, bracket?): end = bracket
        case (nil, nil): end = nil
        }
        guard let end, end > start else { return nil }
        return String(capped[start...end])
    }

    static func sanitizeID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .map { ch -> Character in
                if ch.isLetter || ch.isNumber || ch == "_" || ch == "-" {
                    return ch
                }
                return "_"
            }
        let id = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        guard !id.isEmpty, id.count <= 64 else { return nil }
        return id
    }

    private static func stringValue(_ object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
            if let number = object[key] as? NSNumber {
                return number.stringValue
            }
        }
        return nil
    }
}

// MARK: - Prompt envelopes (self-written wording)

enum WorkflowPrompts {
    /// Marker line so the app can recognise its own composer draft on
    /// a retry instead of mistaking it for a user draft.
    static let marker = "[ML-WORKFLOW]"

    static func plannerPrompt(task: String, chinese: Bool) -> String {
        if chinese {
            return """
            \(marker) 规划请求
            请把下面的总任务拆解成一个可执行的子任务图。每个子任务之后会由不同的执行者独立完成，并由另一位审查者按验收标准盲审，所以每个子任务的说明必须自包含、验收标准必须可核查。

            总任务：
            \(task)

            输出要求（务必遵守）：
            1. 只输出一个 JSON 代码块，不要输出任何其他文字。
            2. 结构：{"nodes":[{"id":"research_1","title":"子任务标题","instructions":"自包含的执行说明","acceptance":"可核查的验收标准","capability":"research","dependencies":[],"suggested_role":"研究"}]}
            3. 节点数量 2–8 个；id 用小写英文、数字和下划线，全图唯一。
            4. dependencies 只能引用本图中其他节点的 id，无依赖填 []，不要形成环。
            5. capability 只能取：research、browser、writing、code、image_gen、video_gen。
            6. 能并行的子任务不要互相依赖；只有确实需要上游产出时才写依赖。
            """
        }
        return """
        \(marker) Planning request
        Break the overall task below into an executable graph of subtasks. Each subtask will later be done independently by a different executor and blind-reviewed by another reviewer against its acceptance criteria, so every subtask description must be self-contained and every acceptance criterion must be checkable.

        Overall task:
        \(task)

        Output rules (follow exactly):
        1. Output exactly one JSON code block and nothing else.
        2. Shape: {"nodes":[{"id":"research_1","title":"Subtask title","instructions":"Self-contained execution instructions","acceptance":"Checkable acceptance criteria","capability":"research","dependencies":[],"suggested_role":"Research"}]}
        3. Use 2-8 nodes; ids are lowercase letters, digits and underscores, unique across the graph.
        4. dependencies may only reference other node ids in this graph; use [] when there is no dependency; never create a cycle.
        5. capability must be one of: research, browser, writing, code, image_gen, video_gen.
        6. Do not add dependencies between subtasks that can run in parallel; only depend on upstream output that is truly required.
        """
    }

    static func replanPrompt(
        task: String,
        committed: [WorkflowNode],
        problemNode: WorkflowNode,
        criticReason: String,
        chinese: Bool
    ) -> String {
        let committedText = committed.isEmpty
            ? (chinese ? "（暂无）" : "(none yet)")
            : committed.map { "- \($0.id)：\($0.title)" }.joined(separator: "\n")
        if chinese {
            return """
            \(marker) 重规划请求
            一个多账号工作流执行到一半需要调整剩余计划。已完成并固化的节点不要重做、不要在新图中重复定义；新节点可以依赖这些已完成节点的 id。

            总任务：
            \(task)

            已完成节点：
            \(committedText)

            出问题的节点：\(problemNode.id)「\(problemNode.title)」
            节点说明：\(problemNode.instructions)
            审查意见：\(criticReason.isEmpty ? "（无）" : criticReason)

            输出要求（务必遵守）：
            1. 只输出一个 JSON 代码块，不要输出任何其他文字。
            2. 结构：{"nodes":[{"id":"fix_1","title":"子任务标题","instructions":"自包含的执行说明","acceptance":"可核查的验收标准","capability":"writing","dependencies":[],"suggested_role":"执行"}]}
            3. 只包含剩余要做的节点，数量 1–8 个；id 全图唯一且不要与已完成节点重名。
            4. dependencies 可以引用新节点 id 或已完成节点 id，不要形成环。
            5. capability 只能取：research、browser、writing、code、image_gen、video_gen。
            """
        }
        return """
        \(marker) Replanning request
        A multi-account workflow needs its remaining plan revised mid-run. Completed nodes are locked: do not redo them and do not redefine them in the new graph; new nodes may depend on their ids.

        Overall task:
        \(task)

        Completed nodes:
        \(committedText)

        Problem node: \(problemNode.id) "\(problemNode.title)"
        Node instructions: \(problemNode.instructions)
        Reviewer feedback: \(criticReason.isEmpty ? "(none)" : criticReason)

        Output rules (follow exactly):
        1. Output exactly one JSON code block and nothing else.
        2. Shape: {"nodes":[{"id":"fix_1","title":"Subtask title","instructions":"Self-contained execution instructions","acceptance":"Checkable acceptance criteria","capability":"writing","dependencies":[],"suggested_role":"Executor"}]}
        3. Include only the remaining nodes, 1-8 of them; ids must be unique and must not reuse completed node ids.
        4. dependencies may reference new node ids or completed node ids; never create a cycle.
        5. capability must be one of: research, browser, writing, code, image_gen, video_gen.
        """
    }

    static func workerPrompt(
        task: String,
        node: WorkflowNode,
        upstream: [(title: String, summary: String, output: String)],
        chinese: Bool
    ) -> String {
        var upstreamText = ""
        if !upstream.isEmpty {
            let parts = upstream.map { item -> String in
                let body = item.output.isEmpty ? item.summary : item.output
                return "### \(item.title)\n\(String(body.prefix(6_000)))"
            }
            upstreamText = (chinese ? "\n上游产出（供参考，不要复述全文）：\n" : "\nUpstream output (for reference; do not repeat it in full):\n")
                + parts.joined(separator: "\n\n") + "\n"
        }
        let feedback = node.reworkFeedback.isEmpty
            ? ""
            : (chinese
                ? "\n上一版审查意见（必须逐条修正）：\n\(node.reworkFeedback)\n"
                : "\nReviewer feedback on the previous attempt (address every point):\n\(node.reworkFeedback)\n")
        if chinese {
            return """
            \(marker) 子任务执行
            你正在完成一个大任务中的一个子任务。只做这个子任务，不要扩展到其他部分。

            总任务背景：\(String(task.prefix(2_000)))

            子任务：\(node.title)
            执行说明：\(node.instructions)
            验收标准：\(node.acceptance.isEmpty ? "完整、准确地完成执行说明" : node.acceptance)
            \(upstreamText)\(feedback)
            交付要求：
            1. 先给出完整产出正文。
            2. 最后附一个 JSON 代码块：{"summary":"一句话摘要","result":"产出全文或核心结论"}
            3. 如果做不到，明确说明卡在哪里，不要编造结果。
            """
        }
        return """
        \(marker) Subtask execution
        You are completing one subtask of a larger task. Do only this subtask; do not expand into other parts.

        Overall task background: \(String(task.prefix(2_000)))

        Subtask: \(node.title)
        Instructions: \(node.instructions)
        Acceptance criteria: \(node.acceptance.isEmpty ? "Complete the instructions fully and accurately" : node.acceptance)
        \(upstreamText)\(feedback)
        Delivery rules:
        1. Give the full deliverable first.
        2. End with one JSON code block: {"summary":"One-sentence summary","result":"Full deliverable or core conclusion"}
        3. If you cannot do it, say exactly where you are stuck; do not fabricate results.
        """
    }

    static func criticPrompt(node: WorkflowNode, chinese: Bool) -> String {
        // Blind review: acceptance criteria + deliverable only. No
        // executor identity, no upstream process, no overall chatter.
        if chinese {
            return """
            \(marker) 独立审查
            请独立审查下面这份子任务产出是否达到验收标准。只依据验收标准和产出本身判断，不要假设执行过程。

            子任务：\(node.title)
            执行说明：\(node.instructions)
            验收标准：\(node.acceptance.isEmpty ? "完整、准确地完成执行说明" : node.acceptance)

            待审查产出：
            \(String(node.output.prefix(24_000)))

            输出要求（务必遵守）：
            1. 只输出一个 JSON 代码块，不要输出任何其他文字。
            2. 结构：{"verdict":"PASS","reason":"判定理由"}
            3. verdict 只能取 PASS（达标）、REWORK（不达标但改这个子任务能解决，reason 写清要改什么）、REPLAN（子任务拆分本身有问题，需要重新规划剩余部分，reason 写清问题所在）。
            """
        }
        return """
        \(marker) Independent review
        Independently review whether the subtask deliverable below meets its acceptance criteria. Judge only from the criteria and the deliverable itself; do not assume anything about how it was produced.

        Subtask: \(node.title)
        Instructions: \(node.instructions)
        Acceptance criteria: \(node.acceptance.isEmpty ? "Complete the instructions fully and accurately" : node.acceptance)

        Deliverable under review:
        \(String(node.output.prefix(24_000)))

        Output rules (follow exactly):
        1. Output exactly one JSON code block and nothing else.
        2. Shape: {"verdict":"PASS","reason":"Why you decided this"}
        3. verdict must be PASS (meets criteria), REWORK (does not meet criteria but fixing this subtask can solve it; reason must say what to change), or REPLAN (the subtask breakdown itself is wrong and the remaining plan must be revised; reason must explain the problem).
        """
    }

    /// Local summary document (no extra model call).
    static func summaryText(run: WorkflowRun, accountName: (UUID?) -> String, chinese: Bool) -> String {
        var lines: [String] = []
        lines.append(chinese ? "# 工作流汇总：\(run.title)" : "# Workflow summary: \(run.title)")
        lines.append("")
        lines.append(chinese ? "总任务：\(run.task)" : "Overall task: \(run.task)")
        lines.append("")
        for node in run.nodes {
            lines.append("## \(node.title)（\(node.id)）")
            let executor = accountName(node.executorAccountID)
            let critic = accountName(node.criticAccountID)
            if chinese {
                lines.append("- 状态：\(node.status.rawValue)；执行：\(executor)；审查：\(critic)；尝试：\(node.attempts) 次")
            } else {
                lines.append("- Status: \(node.status.rawValue); executor: \(executor); reviewer: \(critic); attempts: \(node.attempts)")
            }
            if let verdict = node.reviewVerdict {
                lines.append(chinese
                    ? "- 审查结论：\(verdict.rawValue.uppercased())\(node.reviewReason.isEmpty ? "" : " — \(node.reviewReason)")"
                    : "- Review: \(verdict.rawValue.uppercased())\(node.reviewReason.isEmpty ? "" : " — \(node.reviewReason)")")
            }
            if node.status == .skipped {
                lines.append(chinese ? "- 已跳过，无产出。" : "- Skipped; no deliverable.")
            }
            if !node.outputSummary.isEmpty {
                lines.append("")
                lines.append(chinese ? "摘要：\(node.outputSummary)" : "Summary: \(node.outputSummary)")
            }
            if !node.output.isEmpty {
                lines.append("")
                lines.append(node.output)
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Heuristic anomaly ("poison") check. Suspicious output is never
    /// propagated downstream until the user explicitly accepts it.
    static func poisonReason(output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "empty" }
        if trimmed.count > 60_000 { return "oversized" }
        if trimmed.count < 400 {
            let markers = [
                "i can't", "i cannot", "unable to", "something went wrong",
                "an error occurred", "无法完成", "无法处理", "出错了", "请求失败"
            ]
            let lower = trimmed.lowercased()
            if markers.contains(where: { lower.contains($0) }) {
                return "error_marker"
            }
        }
        return nil
    }
}
