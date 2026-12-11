import Combine
import Foundation

/// What the user chose at a workflow attention stop.
enum WorkflowResolutionAction: Equatable {
    case retry
    case skip
    case abort
    case acceptOutput
    case manualText
    case verdictPass
    case verdictRework
    case verdictReplan
    case requestReplan
}

struct WorkflowResolution: Equatable {
    var action: WorkflowResolutionAction
    var text: String = ""
}

/// Workflow store + foreground execution engine.
///
/// One run executes at a time. The engine is a deterministic state
/// machine over the persisted run record: every transition is saved
/// (atomic write + .bak rotation, same as accounts/shared spaces),
/// so pausing, backgrounding, or relaunching resumes from the record
/// instead of from memory. Messages are only ever sent after the
/// user explicitly starts a run, each step is shown in the banner /
/// detail view, and every wait is bounded by a timeout plus the
/// pause/cancel controls. No quota probing, no account switching for
/// quota reasons, no background keep-alive.
@MainActor
final class WorkflowStore: ObservableObject {
    @Published private(set) var templates: [WorkflowTemplate] = []
    @Published private(set) var runs: [WorkflowRun] = []
    @Published private(set) var breakers: [WorkflowBreaker] = []
    @Published private(set) var activeRunID: UUID?
    @Published private(set) var isEngineRunning = false
    @Published private(set) var foregroundPaused = false
    @Published var saveError: String?

    // Wired by ContentView once the other stores exist.
    private weak var accountStore: AccountStore?
    private weak var webViewStore: WebViewStore?
    var onActivateAccounts: (([UUID]) -> Void)?
    var onSelectAccount: ((UUID) -> Void)?

    private var engineTask: Task<Void, Never>?
    private var engineGeneration = 0
    private var pauseRequested = false
    private var cancelRequested = false
    private var isForeground = true
    private var pendingResolution: WorkflowResolution?
    /// Consecutive failures per "accountID|capability" for breakers.
    private var consecutiveFailures: [String: Int] = [:]

    static let maxTemplates = 50
    static let maxRuns = 50
    static let stepTimeoutSeconds: TimeInterval = 600
    static let approvalWaitSeconds: TimeInterval = 90
    static let breakerCooldownSeconds: TimeInterval = 12 * 60 * 60
    static let leaseSeconds: TimeInterval = 30 * 60
    static let maxRework = 3
    static let maxReplans = 3

    private let fileManager = FileManager.default
    private var fileURL: URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let dir = base.appendingPathComponent("Workflows", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("workflows.json")
    }

    init() {
        load()
    }

    func configure(
        accountStore: AccountStore,
        webViewStore: WebViewStore,
        onActivateAccounts: @escaping ([UUID]) -> Void,
        onSelectAccount: @escaping (UUID) -> Void
    ) {
        self.accountStore = accountStore
        self.webViewStore = webViewStore
        self.onActivateAccounts = onActivateAccounts
        self.onSelectAccount = onSelectAccount
    }

    // MARK: - Lookup helpers

    var activeRun: WorkflowRun? {
        guard let activeRunID else {
            return runs.first { $0.status.isActive }
        }
        return runs.first { $0.id == activeRunID }
    }

    func run(id: UUID) -> WorkflowRun? {
        runs.first { $0.id == id }
    }

    func accountName(_ id: UUID?) -> String {
        guard let id,
              let account = accountStore?.accounts.first(where: { $0.id == id }) else {
            return "—"
        }
        return account.displayName
    }

    private var chinese: Bool {
        guard let accountStore else { return true }
        return L10n.resolvedLanguage(accountStore.languageMode) == .zh
    }

    private func t(_ key: String) -> String {
        accountStore?.t(key) ?? L10n.text(key, language: .zh)
    }

    func isBreakerActive(accountID: UUID, capability: WorkflowCapability) -> Bool {
        breakers.contains {
            $0.accountID == accountID
                && $0.capability == capability
                && $0.cooldownUntil > Date()
        }
    }

    func clearBreakers(accountID: UUID? = nil) {
        if let accountID {
            breakers.removeAll { $0.accountID == accountID }
            consecutiveFailures = consecutiveFailures.filter {
                !$0.key.hasPrefix(accountID.uuidString)
            }
        } else {
            breakers = []
            consecutiveFailures = [:]
        }
        persist()
    }

    // MARK: - Creation / templates

    @discardableResult
    func createRun(
        title: String,
        task: String,
        participantIDs: [UUID],
        plannerAccountID: UUID,
        saveAsTemplateName: String?
    ) -> UUID? {
        let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
        let participants = Array(NSOrderedSet(array: participantIDs)) as? [UUID] ?? participantIDs
        guard !trimmedTask.isEmpty,
              participants.count >= 2,
              participants.contains(plannerAccountID) else {
            return nil
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let run = WorkflowRun(
            title: trimmedTitle.isEmpty
                ? String(trimmedTask.prefix(40))
                : String(trimmedTitle.prefix(80)),
            task: String(trimmedTask.prefix(20_000)),
            participantIDs: participants,
            plannerAccountID: plannerAccountID
        )
        runs.insert(run, at: 0)
        trimHistory()
        if let saveAsTemplateName {
            let name = saveAsTemplateName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                templates.insert(WorkflowTemplate(
                    name: String(name.prefix(60)),
                    task: run.task,
                    participantIDs: participants,
                    plannerAccountID: plannerAccountID
                ), at: 0)
                templates = Array(templates.prefix(Self.maxTemplates))
            }
        }
        persist()
        return run.id
    }

    func deleteTemplate(id: UUID) {
        templates.removeAll { $0.id == id }
        persist()
    }

    func deleteRun(id: UUID) {
        if activeRunID == id, isEngineRunning {
            cancelRun(id: id)
        }
        runs.removeAll { $0.id == id }
        if activeRunID == id {
            activeRunID = nil
        }
        persist()
    }

    /// Replaces the node list after user editing. Refused while the
    /// engine is actively executing (pause or wait for an attention
    /// stop first). Returns a localization key on validation failure.
    func updateNodes(runID: UUID, nodes: [WorkflowNode]) -> String? {
        guard let run = self.run(id: runID) else { return "workflow_invalid_run" }
        if isEngineRunning, activeRunID == runID,
           run.status == .running || run.status == .planning {
            return "workflow_edit_while_running"
        }
        let committedIDs = Set(run.nodes.filter { $0.status == .committed }.map(\.id))
        // Committed nodes are locked and must survive editing verbatim.
        for committed in run.nodes where committed.status == .committed {
            guard nodes.contains(where: { $0.id == committed.id }) else {
                return "workflow_committed_locked"
            }
        }
        let editable = nodes.filter { !committedIDs.contains($0.id) }
        if let error = WorkflowPlanParser.validate(
            nodes: editable,
            allowedExternalIDs: committedIDs
        ) {
            return "workflow_parse_\(error)"
        }
        mutateRun(runID) { run in
            let locked = run.nodes.filter { $0.status == .committed }
            run.nodes = locked + editable.map { node in
                var node = node
                if node.status == .running || node.status == .verifying {
                    node.status = .pending
                }
                node.leaseExpiresAt = nil
                return node
            }
            run.graphVersion += 1
        }
        return nil
    }

    // MARK: - Engine control

    /// Explicit user start/resume. Only one run executes at a time.
    @discardableResult
    func startRun(id: UUID) -> Bool {
        guard let run = self.run(id: id) else { return false }
        if let activeRunID, activeRunID != id, isEngineRunning {
            saveError = "workflow_another_running"
            return false
        }
        guard run.participantIDs.count >= 2,
              run.participantIDs.contains(run.plannerAccountID) else {
            saveError = "workflow_invalid_run"
            return false
        }
        activeRunID = id
        pauseRequested = false
        cancelRequested = false
        onActivateAccounts?(run.participantIDs)
        if run.status == .planReview {
            // User confirmed the plan: move to execution.
            mutateRun(id) { run in
                run.status = .running
                run.phase = .executing
                if run.startedAt == nil { run.startedAt = Date() }
            }
        } else if run.status == .draft || run.status == .cancelled || run.status == .failed {
            mutateRun(id) { run in
                run.status = run.nodes.isEmpty ? .planning : .running
                run.phase = run.nodes.isEmpty ? .planning : .executing
                run.attention = nil
                run.finishedAt = nil
                if run.startedAt == nil { run.startedAt = Date() }
            }
        } else {
            mutateRun(id) { run in
                if run.status == .paused {
                    run.status = run.attention == nil ? .running : .needsAttention
                }
                if run.startedAt == nil { run.startedAt = Date() }
            }
        }
        launchEngine(runID: id)
        return true
    }

    func pauseRun(id: UUID) {
        guard activeRunID == id else { return }
        pauseRequested = true
        mutateRun(id) { run in
            if run.status == .running || run.status == .planning {
                run.status = .paused
            }
            run.currentStepText = t("workflow_paused")
        }
    }

    func cancelRun(id: UUID) {
        if activeRunID == id, isEngineRunning {
            cancelRequested = true
            pauseRequested = false
            // The loop observes the flag in every wait and finalizes.
        } else {
            finalizeCancelled(runID: id)
        }
    }

    func resolveAttention(runID: UUID, resolution: WorkflowResolution) {
        guard self.run(id: runID)?.attention != nil else { return }
        if resolution.action == .abort {
            pendingResolution = resolution
            cancelRequested = true
            pauseRequested = false
            if !isEngineRunning {
                finalizeCancelled(runID: runID)
            }
            return
        }
        pendingResolution = resolution
        pauseRequested = false
        if !isEngineRunning {
            // Relaunched with a pending stop: restart the loop, which
            // consumes the resolution at its attention gate.
            activeRunID = runID
            if let run = self.run(id: runID) {
                onActivateAccounts?(run.participantIDs)
            }
            launchEngine(runID: runID)
        }
    }

    /// Scene-phase hook from ContentView. Backgrounding pauses
    /// scheduling; returning to foreground resumes automatically.
    func setForeground(_ foreground: Bool) {
        isForeground = foreground
        foregroundPaused = !foreground && isEngineRunning
        if foreground {
            foregroundPaused = false
        }
    }

    private func launchEngine(runID: UUID) {
        guard !isEngineRunning else { return }
        isEngineRunning = true
        engineGeneration += 1
        let generation = engineGeneration
        engineTask = Task { @MainActor [weak self] in
            await self?.runLoop(runID: runID, generation: generation)
            guard let self, self.engineGeneration == generation else { return }
            self.isEngineRunning = false
            self.engineTask = nil
            self.foregroundPaused = false
            if self.activeRun?.status.isActive != true {
                self.activeRunID = nil
            }
        }
    }

    private func finalizeCancelled(runID: UUID) {
        mutateRun(runID) { run in
            run.status = .cancelled
            run.attention = nil
            run.finishedAt = Date()
            run.currentStepText = t("workflow_cancelled")
            for index in run.nodes.indices
            where run.nodes[index].status == .running
                || run.nodes[index].status == .verifying {
                run.nodes[index].status = run.nodes[index].output.isEmpty ? .pending : .rework
                run.nodes[index].leaseExpiresAt = nil
            }
            run.summary = WorkflowPrompts.summaryText(
                run: run,
                accountName: { [weak self] id in self?.accountName(id) ?? "—" },
                chinese: chinese
            )
        }
        pendingResolution = nil
        cancelRequested = false
        pauseRequested = false
    }

    // MARK: - Persistence (atomic write + .bak rotation)

    private struct StoreFile: Codable {
        var version: Int
        var templates: [WorkflowTemplate]
        var runs: [WorkflowRun]
        var breakers: [WorkflowBreaker]
    }

    private func load() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func read(_ url: URL) -> StoreFile? {
            guard let data = try? Data(contentsOf: url),
                  data.count <= 32 * 1024 * 1024 else {
                return nil
            }
            return try? decoder.decode(StoreFile.self, from: data)
        }
        guard let file = read(fileURL)
            ?? read(fileURL.appendingPathExtension("bak")) else {
            return
        }
        templates = Array(file.templates.prefix(Self.maxTemplates))
        breakers = file.breakers.filter { $0.cooldownUntil > Date() }
        runs = Array(file.runs.prefix(Self.maxRuns)).map { run in
            var run = run
            // A run that was mid-step when the app died resumes as
            // paused; expired leases return nodes to the pool.
            if run.status == .running || run.status == .planning {
                run.status = .paused
            }
            for index in run.nodes.indices {
                let node = run.nodes[index]
                if (node.status == .running || node.status == .verifying),
                   let lease = node.leaseExpiresAt, lease < Date() {
                    run.nodes[index].status = node.output.isEmpty ? .pending : .rework
                    run.nodes[index].leaseExpiresAt = nil
                }
            }
            return run
        }
        activeRunID = runs.first { $0.status.isActive }?.id
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = StoreFile(
            version: 1,
            templates: templates,
            runs: runs,
            breakers: breakers
        )
        guard let data = try? encoder.encode(file) else {
            saveError = "save_failed"
            return
        }
        do {
            if fileManager.fileExists(atPath: fileURL.path),
               let committed = try? Data(contentsOf: fileURL) {
                try atomicWrite(committed, to: fileURL.appendingPathExtension("bak"))
            }
            try atomicWrite(data, to: fileURL)
        } catch {
            saveError = "save_failed"
        }
    }

    private func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            try data.write(to: tmp, options: [])
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.synchronize()
            try handle.close()
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fileManager.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: tmp)
            throw error
        }
    }

    private func trimHistory() {
        guard runs.count > Self.maxRuns else { return }
        var kept: [WorkflowRun] = []
        var terminalKept = 0
        for run in runs {
            if run.status.isActive {
                kept.append(run)
            } else if terminalKept < Self.maxRuns {
                kept.append(run)
                terminalKept += 1
            }
        }
        runs = Array(kept.prefix(Self.maxRuns + 5))
    }

    @discardableResult
    private func mutateRun(_ runID: UUID, _ change: (inout WorkflowRun) -> Void) -> WorkflowRun? {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return nil }
        change(&runs[index])
        runs[index].updatedAt = Date()
        persist()
        return runs[index]
    }

    private func mutateNode(
        runID: UUID,
        nodeID: String,
        _ change: (inout WorkflowNode) -> Void
    ) {
        mutateRun(runID) { run in
            guard let index = run.nodes.firstIndex(where: { $0.id == nodeID }) else { return }
            change(&run.nodes[index])
        }
    }
}

// MARK: - Execution loop

extension WorkflowStore {
    private enum ReplyOutcome {
        case reply(text: String, codeText: String)
        case attention(WorkflowAttention)
        case cancelled
    }

    private func runLoop(runID: UUID, generation: Int) async {
        while !cancelRequested {
            guard let run = self.run(id: runID), run.status.isActive else { return }
            if !(await waitWhilePaused(runID: runID)) { break }

            // Attention gate: every stop is resolved here, including
            // stops restored after relaunch.
            if run.attention != nil {
                guard let resolution = await awaitResolution(runID: runID) else { break }
                if resolution.action == .abort { break }
                await handleAttention(runID: runID, resolution: resolution)
                continue
            }

            switch run.phase {
            case .planning:
                await doPlanning(runID: runID, replanning: false)
                if self.run(id: runID)?.status == .planReview { return }
            case .replanning:
                await doPlanning(runID: runID, replanning: true)
                if self.run(id: runID)?.status == .planReview { return }
            case .executing, .reviewing:
                if await executeNextNode(runID: runID) == .finished {
                    return
                }
            }
        }
        if cancelRequested {
            finalizeCancelled(runID: runID)
        }
    }

    private enum NodeStepResult {
        case progressed
        case finished
    }

    /// Picks the next ready node and runs worker + blind review.
    /// Returns .finished when the run completed or must stop for
    /// plan confirmation; attention stops return .progressed and are
    /// handled at the loop's attention gate.
    private func executeNextNode(runID: UUID) async -> NodeStepResult {
        guard var run = self.run(id: runID) else { return .finished }
        refreshReadyStates(runID: runID)
        run = self.run(id: runID) ?? run

        if run.nodes.allSatisfy({ $0.status.satisfiesDependency }) {
            completeRun(runID: runID)
            return .finished
        }
        guard let node = run.nodes.first(where: {
            $0.status == .ready || $0.status == .rework
        }) else {
            // Nothing ready but not complete: a failed dependency or
            // a cycle introduced by editing. Stop and ask.
            let failed = run.nodes.first { $0.status == .failed }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .stepFailed,
                nodeID: failed?.id,
                message: t("workflow_blocked")
            ))
            return .progressed
        }

        // A node already holding output goes straight to review
        // (resume after relaunch / manual output / accepted poison).
        if !node.output.isEmpty, node.reviewVerdict == nil,
           node.status == .verifying {
            await reviewNode(runID: runID, nodeID: node.id)
            return .progressed
        }
        await dispatchNode(runID: runID, nodeID: node.id)
        return .progressed
    }

    private func refreshReadyStates(runID: UUID) {
        mutateRun(runID) { run in
            let satisfied = Set(run.nodes.filter { $0.status.satisfiesDependency }.map(\.id))
            for index in run.nodes.indices {
                let node = run.nodes[index]
                if node.status == .pending || node.status == .ready {
                    let ready = node.dependencies.allSatisfy { satisfied.contains($0) }
                    run.nodes[index].status = ready ? .ready : .pending
                }
            }
        }
    }

    private func completeRun(runID: UUID) {
        mutateRun(runID) { run in
            run.status = .completed
            run.finishedAt = Date()
            run.currentNodeID = nil
            run.currentAccountID = nil
            run.currentStepText = t("workflow_completed")
            run.summary = WorkflowPrompts.summaryText(
                run: run,
                accountName: { [weak self] id in self?.accountName(id) ?? "—" },
                chinese: chinese
            )
        }
    }

    // MARK: Planning / replanning

    private func doPlanning(runID: UUID, replanning: Bool) async {
        guard let run = self.run(id: runID) else { return }
        let plannerID = run.plannerAccountID
        guard accountExists(plannerID) else {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .noEligibleAccount,
                accountID: plannerID,
                message: t("workflow_planner_missing")
            ))
            return
        }
        let problemNode = run.node(id: run.currentNodeID)
        let prompt: String
        if replanning, let problemNode {
            prompt = WorkflowPrompts.replanPrompt(
                task: run.task,
                committed: run.nodes.filter { $0.status == .committed },
                problemNode: problemNode,
                criticReason: problemNode.reviewReason.isEmpty
                    ? problemNode.poisonReason
                    : problemNode.reviewReason,
                chinese: chinese
            )
        } else {
            prompt = WorkflowPrompts.plannerPrompt(task: run.task, chinese: chinese)
        }
        mutateRun(runID) { run in
            run.status = .planning
            run.currentAccountID = plannerID
            run.currentStepText = String(
                format: t(replanning ? "workflow_step_replanning" : "workflow_step_planning"),
                accountName(plannerID)
            )
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: plannerID,
            prompt: prompt,
            nodeID: replanning ? problemNode?.id : nil,
            capability: .writing,
            baselineCount: run.baselineAssistantCount,
            baselineText: run.baselineAssistantText,
            saveBaseline: { [weak self] count, text in
                self?.mutateRun(runID) { run in
                    run.baselineAssistantCount = count
                    run.baselineAssistantText = text
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            setAttention(runID: runID, attention: attention)
        case .reply(let text, let codeText):
            applyPlanReply(runID: runID, text: text, codeText: codeText, replanning: replanning)
        }
    }

    private func applyPlanReply(runID: UUID, text: String, codeText: String, replanning: Bool) {
        guard let run = self.run(id: runID) else { return }
        let committed = run.nodes.filter { $0.status == .committed }
        let externalIDs = replanning ? Set(committed.map(\.id)) : []
        let source = text.isEmpty ? codeText : text
        switch WorkflowPlanParser.parsePlan(from: source, allowedExternalIDs: externalIDs) {
        case .success(let nodes):
            mutateRun(runID) { run in
                run.nodes = replanning ? committed + nodes : nodes
                run.graphVersion += replanning ? 1 : 0
                if replanning { run.replanCount += 1 }
                run.status = .planReview
                run.phase = .executing
                run.currentNodeID = nil
                run.currentStepText = t("workflow_plan_review")
                run.baselineAssistantCount = 0
                run.baselineAssistantText = ""
            }
        case .failure(let failure):
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .planParseFailed,
                nodeID: run.currentNodeID,
                accountID: run.plannerAccountID,
                message: t("workflow_parse_\(failure.message)"),
                rawText: String(source.prefix(20_000))
            ))
        }
    }

    // MARK: Worker dispatch

    private func dispatchNode(runID: UUID, nodeID: String) async {
        guard let run = self.run(id: runID), let node = run.node(id: nodeID) else { return }
        guard let workerID = chooseWorker(run: run, node: node) else {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .noEligibleAccount,
                nodeID: nodeID,
                message: t("workflow_no_worker")
            ))
            return
        }
        let upstream: [(title: String, summary: String, output: String)] =
            node.dependencies.compactMap { depID in
                guard let dep = run.node(id: depID) else { return nil }
                return (dep.title, dep.outputSummary, dep.output)
            }
        let prompt = WorkflowPrompts.workerPrompt(
            task: run.task,
            node: node,
            upstream: upstream,
            chinese: chinese
        )
        mutateRun(runID) { run in
            run.phase = .executing
            run.currentNodeID = nodeID
            run.currentAccountID = workerID
            run.currentStepText = String(
                format: t("workflow_step_executing"),
                node.title,
                accountName(workerID)
            )
        }
        mutateNode(runID: runID, nodeID: nodeID) { node in
            node.status = .running
            node.executorAccountID = workerID
            node.attempts += 1
            node.startedAt = Date()
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
            node.lastError = ""
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: workerID,
            prompt: prompt,
            nodeID: nodeID,
            capability: node.capability,
            baselineCount: node.baselineAssistantCount,
            baselineText: node.baselineAssistantText,
            saveBaseline: { [weak self] count, text in
                self?.mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.baselineAssistantCount = count
                    node.baselineAssistantText = text
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            recordStepFailure(
                runID: runID, nodeID: nodeID,
                accountID: workerID, capability: node.capability,
                attention: attention
            )
        case .reply(let text, let codeText):
            await acceptWorkerOutput(
                runID: runID, nodeID: nodeID,
                rawText: text.isEmpty ? codeText : text,
                acceptedByUser: false
            )
        }
    }

    /// Stores worker output (contract gate + poison check), then
    /// hands the node to blind review.
    private func acceptWorkerOutput(
        runID: UUID,
        nodeID: String,
        rawText: String,
        acceptedByUser: Bool
    ) async {
        let delivery = WorkflowPlanParser.parseDelivery(from: rawText)
        let output = String((delivery?.result ?? rawText).prefix(60_000))
        let summary = delivery?.summary ?? String(output.prefix(200))
        mutateNode(runID: runID, nodeID: nodeID) { node in
            node.output = output
            node.outputSummary = summary
            node.status = .verifying
            node.reviewVerdict = nil
            node.reviewReason = ""
            node.baselineAssistantCount = 0
            node.baselineAssistantText = ""
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
        }
        if !acceptedByUser, let reason = WorkflowPrompts.poisonReason(output: output) {
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.poisoned = true
                node.poisonReason = reason
            }
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                message: t("workflow_poison_\(reason)"),
                rawText: String(output.prefix(20_000))
            ))
            return
        }
        await reviewNode(runID: runID, nodeID: nodeID)
    }

    // MARK: Blind review

    private func reviewNode(runID: UUID, nodeID: String) async {
        guard let run = self.run(id: runID), let node = run.node(id: nodeID) else { return }
        guard let criticID = chooseCritic(run: run, node: node) else {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .noEligibleAccount,
                nodeID: nodeID,
                message: t("workflow_no_critic")
            ))
            return
        }
        let prompt = WorkflowPrompts.criticPrompt(node: node, chinese: chinese)
        mutateRun(runID) { run in
            run.phase = .reviewing
            run.currentNodeID = nodeID
            run.currentAccountID = criticID
            run.currentStepText = String(
                format: t("workflow_step_reviewing"),
                node.title,
                accountName(criticID)
            )
        }
        mutateNode(runID: runID, nodeID: nodeID) { node in
            node.status = .verifying
            node.criticAccountID = criticID
            node.leaseExpiresAt = Date().addingTimeInterval(Self.leaseSeconds)
        }
        let outcome = await sendAndWait(
            runID: runID,
            accountID: criticID,
            prompt: prompt,
            nodeID: nodeID,
            capability: node.capability,
            baselineCount: node.baselineAssistantCount,
            baselineText: node.baselineAssistantText,
            saveBaseline: { [weak self] count, text in
                self?.mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.baselineAssistantCount = count
                    node.baselineAssistantText = text
                }
            }
        )
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            recordStepFailure(
                runID: runID, nodeID: nodeID,
                accountID: criticID, capability: node.capability,
                attention: attention
            )
        case .reply(let text, let codeText):
            let source = text.isEmpty ? codeText : text
            guard let verdict = WorkflowPlanParser.parseVerdict(from: source) else {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .verdictParseFailed,
                    nodeID: nodeID,
                    accountID: criticID,
                    message: t("workflow_verdict_unparsed"),
                    rawText: String(source.prefix(20_000))
                ))
                return
            }
            await applyVerdict(
                runID: runID, nodeID: nodeID,
                verdict: verdict.verdict, reason: verdict.reason
            )
        }
    }

    private func applyVerdict(
        runID: UUID,
        nodeID: String,
        verdict: WorkflowVerdict,
        reason: String
    ) async {
        guard let run = self.run(id: runID), let node = run.node(id: nodeID) else { return }
        switch verdict {
        case .pass:
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.status = .committed
                node.reviewVerdict = .pass
                node.reviewReason = reason
                node.reworkFeedback = ""
                node.poisoned = false
                node.finishedAt = Date()
                node.leaseExpiresAt = nil
                node.baselineAssistantCount = 0
                node.baselineAssistantText = ""
            }
            if let executor = node.executorAccountID {
                resetFailures(accountID: executor, capability: node.capability)
            }
            mutateRun(runID) { run in
                run.phase = .executing
                run.summary = WorkflowPrompts.summaryText(
                    run: run,
                    accountName: { [weak self] id in self?.accountName(id) ?? "—" },
                    chinese: chinese
                )
            }
        case .rework:
            let newCount = node.reworkCount + 1
            if newCount > Self.maxRework {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.status = .failed
                    node.reviewVerdict = .rework
                    node.reviewReason = reason
                    node.reworkCount = newCount
                    node.leaseExpiresAt = nil
                }
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .stepFailed,
                    nodeID: nodeID,
                    message: t("workflow_rework_exhausted"),
                    rawText: reason
                ))
                return
            }
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.status = .rework
                node.reviewVerdict = .rework
                node.reviewReason = reason
                node.reworkFeedback = reason
                node.reworkCount = newCount
                node.output = ""
                node.outputSummary = ""
                node.leaseExpiresAt = nil
                node.baselineAssistantCount = 0
                node.baselineAssistantText = ""
            }
            mutateRun(runID) { $0.phase = .executing }
        case .replan:
            mutateNode(runID: runID, nodeID: nodeID) { node in
                node.reviewVerdict = .replan
                node.reviewReason = reason
                node.leaseExpiresAt = nil
                node.baselineAssistantCount = 0
                node.baselineAssistantText = ""
            }
            if run.replanCount >= Self.maxReplans {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .stepFailed,
                    nodeID: nodeID,
                    message: t("workflow_replan_exhausted"),
                    rawText: reason
                ))
                return
            }
            mutateRun(runID) { run in
                run.phase = .replanning
                run.currentNodeID = nodeID
                run.baselineAssistantCount = 0
                run.baselineAssistantText = ""
            }
        }
    }

    // MARK: Account choice + breakers

    private func accountExists(_ id: UUID) -> Bool {
        accountStore?.accounts.contains { $0.id == id } ?? false
    }

    private func chooseWorker(run: WorkflowRun, node: WorkflowNode) -> UUID? {
        let participants = run.participantIDs.filter { accountExists($0) }
        if let pinned = node.assignedAccountID {
            guard participants.contains(pinned),
                  !isBreakerActive(accountID: pinned, capability: node.capability) else {
                return nil
            }
            return pinned
        }
        let eligible = participants.filter {
            !isBreakerActive(accountID: $0, capability: node.capability)
        }
        guard !eligible.isEmpty else { return nil }
        // Prefer accounts that have not failed this node, then the
        // least loaded, then participant order. Planner is a valid
        // worker but yields to others when there is a choice.
        func load(_ id: UUID) -> Int {
            run.nodes.filter { $0.executorAccountID == id }.count
        }
        return eligible.sorted { a, b in
            let aFailed = node.failedAccountIDs.contains(a)
            let bFailed = node.failedAccountIDs.contains(b)
            if aFailed != bFailed { return !aFailed }
            let aPlanner = a == run.plannerAccountID
            let bPlanner = b == run.plannerAccountID
            if aPlanner != bPlanner { return !aPlanner }
            if load(a) != load(b) { return load(a) < load(b) }
            return (participants.firstIndex(of: a) ?? 0) < (participants.firstIndex(of: b) ?? 0)
        }.first
    }

    private func chooseCritic(run: WorkflowRun, node: WorkflowNode) -> UUID? {
        let eligible = run.participantIDs.filter {
            accountExists($0)
                && $0 != node.executorAccountID
                && !isBreakerActive(accountID: $0, capability: node.capability)
        }
        guard !eligible.isEmpty else { return nil }
        func load(_ id: UUID) -> Int {
            run.nodes.filter { $0.criticAccountID == id }.count
        }
        return eligible.sorted { load($0) < load($1) }.first
    }

    private func failureKey(accountID: UUID, capability: WorkflowCapability) -> String {
        "\(accountID.uuidString)|\(capability.rawValue)"
    }

    private func resetFailures(accountID: UUID, capability: WorkflowCapability) {
        consecutiveFailures[failureKey(accountID: accountID, capability: capability)] = 0
    }

    /// Records a step failure. Two consecutive failures trip the
    /// capability breaker (12h cooldown); the node then returns to
    /// the pool for another account with no penalty, unless no other
    /// account can take it — then the run stops for the user. The
    /// same node tripping breakers on two accounts is a poison node.
    private func recordStepFailure(
        runID: UUID,
        nodeID: String,
        accountID: UUID,
        capability: WorkflowCapability,
        attention: WorkflowAttention
    ) {
        let penalised: [WorkflowAttention.Kind] = [
            .sendFailed, .replyTimeout, .outputMissing, .stepFailed
        ]
        guard penalised.contains(attention.kind) else {
            setAttention(runID: runID, attention: attention)
            return
        }
        let key = failureKey(accountID: accountID, capability: capability)
        let count = (consecutiveFailures[key] ?? 0) + 1
        consecutiveFailures[key] = count
        mutateNode(runID: runID, nodeID: nodeID) { node in
            if !node.failedAccountIDs.contains(accountID) {
                node.failedAccountIDs.append(accountID)
            }
            node.lastError = attention.message
            node.leaseExpiresAt = nil
            if node.status == .running || node.status == .verifying {
                node.status = node.output.isEmpty ? .ready : .verifying
            }
        }
        guard count >= 2 else {
            setAttention(runID: runID, attention: attention)
            return
        }
        // Trip the breaker.
        breakers.removeAll {
            $0.accountID == accountID && $0.capability == capability
        }
        breakers.append(WorkflowBreaker(
            accountID: accountID,
            capability: capability,
            cooldownUntil: Date().addingTimeInterval(Self.breakerCooldownSeconds),
            reason: attention.message
        ))
        consecutiveFailures[key] = 0
        var poisoned = false
        mutateNode(runID: runID, nodeID: nodeID) { node in
            if !node.breakerAccountIDs.contains(accountID) {
                node.breakerAccountIDs.append(accountID)
            }
            if node.breakerAccountIDs.count >= 2 {
                node.poisoned = true
                node.poisonReason = "breaker"
                poisoned = true
            }
        }
        persist()
        if poisoned {
            setAttention(runID: runID, attention: WorkflowAttention(
                kind: .poisonOutput,
                nodeID: nodeID,
                accountID: accountID,
                message: t("workflow_poison_breaker"),
                rawText: attention.rawText
            ))
            return
        }
        // Another account may still take the node: keep going.
        if let run = self.run(id: runID), let node = run.node(id: nodeID),
           chooseWorker(run: run, node: node) != nil || !node.output.isEmpty {
            mutateRun(runID) { run in
                run.currentStepText = String(
                    format: t("workflow_breaker_tripped"),
                    accountName(accountID)
                )
            }
            return
        }
        setAttention(runID: runID, attention: attention)
    }

    // MARK: Send + wait

    /// Activates/selects the account, sends the prompt, and waits for
    /// the reply. All waits honour pause, background, cancel, and the
    /// per-step timeout.
    private func sendAndWait(
        runID: UUID,
        accountID: UUID,
        prompt: String,
        nodeID: String?,
        capability: WorkflowCapability,
        baselineCount: Int,
        baselineText: String,
        saveBaseline: @escaping (Int, String) -> Void
    ) async -> ReplyOutcome {
        guard let webViewStore else {
            return .attention(WorkflowAttention(
                kind: .stepFailed, nodeID: nodeID, accountID: accountID,
                message: t("workflow_not_ready")
            ))
        }
        onActivateAccounts?([accountID])
        onSelectAccount?(accountID)
        if !(await sleepSeconds(0.8, runID: runID)) { return .cancelled }

        // Capture a fresh baseline unless a previous attempt already
        // sent the prompt (baseline persisted + marker in history).
        var baselineCount = baselineCount
        var baselineText = baselineText
        let alreadySent = baselineCount > 0 || !baselineText.isEmpty
        if !alreadySent, let snapshot = await webViewStore.workflowSnapshot(accountID: accountID) {
            baselineCount = snapshot.assistantCount
            baselineText = snapshot.assistantText
            saveBaseline(baselineCount, baselineText)
        }

        if !alreadySent {
            let outcome = await webViewStore.workflowSend(accountID: accountID, text: prompt)
            switch outcome {
            case .sent:
                break
            case .composerDraft:
                return .attention(WorkflowAttention(
                    kind: .composerDraft, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_composer_draft")
                ))
            case .notActivated, .composerNotFound:
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_composer_missing")
                ))
            case .notMusePage:
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_not_muse_page")
                ))
            case .sendNotConfirmed:
                return .attention(WorkflowAttention(
                    kind: .sendFailed, nodeID: nodeID, accountID: accountID,
                    message: t("workflow_send_unconfirmed")
                ))
            }
        }
        return await waitForReply(
            runID: runID,
            accountID: accountID,
            nodeID: nodeID,
            baselineCount: baselineCount,
            baselineText: baselineText
        )
    }

    private func waitForReply(
        runID: UUID,
        accountID: UUID,
        nodeID: String?,
        baselineCount: Int,
        baselineText: String
    ) async -> ReplyOutcome {
        guard let webViewStore else {
            return .attention(WorkflowAttention(
                kind: .stepFailed, nodeID: nodeID, accountID: accountID,
                message: t("workflow_not_ready")
            ))
        }
        var deadline = Date().addingTimeInterval(Self.stepTimeoutSeconds)
        var sawActivity = false
        var lastText = ""
        var lastChangeAt = Date()
        var waitingSince: Date?
        while Date() < deadline {
            // Paused/background time must not eat the step timeout:
            // sleepSeconds blocks while paused, so extend the
            // deadline by however long the sleep overran.
            let sleepStart = Date()
            if !(await sleepSeconds(3, runID: runID)) { return .cancelled }
            let slept = Date().timeIntervalSince(sleepStart)
            if slept > 3.5 {
                deadline = deadline.addingTimeInterval(slept - 3)
                lastChangeAt = lastChangeAt.addingTimeInterval(slept - 3)
                if let since = waitingSince {
                    waitingSince = since.addingTimeInterval(slept - 3)
                }
            }
            guard let snapshot = await webViewStore.workflowSnapshot(accountID: accountID) else {
                continue
            }
            let changed = snapshot.assistantCount > baselineCount
                || (!snapshot.assistantText.isEmpty
                    && snapshot.assistantText != baselineText)
            if snapshot.status == .running || changed {
                sawActivity = true
            }
            if snapshot.assistantText != lastText {
                lastText = snapshot.assistantText
                lastChangeAt = Date()
            }
            if snapshot.status == .waitingApproval {
                if waitingSince == nil { waitingSince = Date() }
                if let waitingSince,
                   Date().timeIntervalSince(waitingSince) > Self.approvalWaitSeconds {
                    return .attention(WorkflowAttention(
                        kind: .waitingApproval, nodeID: nodeID, accountID: accountID,
                        message: t("workflow_waiting_approval")
                    ))
                }
                continue
            }
            waitingSince = nil
            let stableFor = Date().timeIntervalSince(lastChangeAt)
            let finished = changed && !snapshot.assistantText.isEmpty && (
                (snapshot.status == .idle && stableFor >= 6)
                    || (snapshot.status == .unknown && stableFor >= 12)
                    || (sawActivity && snapshot.status == .idle && stableFor >= 3)
            )
            if finished {
                return .reply(text: snapshot.assistantText, codeText: snapshot.lastCodeText)
            }
        }
        // Timeout: if a changed reply is sitting there, take it;
        // otherwise stop for the user (retry extends the wait).
        if let snapshot = await webViewStore.workflowSnapshot(accountID: accountID),
           !snapshot.assistantText.isEmpty,
           snapshot.assistantText != baselineText {
            return .reply(text: snapshot.assistantText, codeText: snapshot.lastCodeText)
        }
        return .attention(WorkflowAttention(
            kind: .replyTimeout, nodeID: nodeID, accountID: accountID,
            message: t("workflow_reply_timeout")
        ))
    }

    // MARK: Attention handling

    private func setAttention(runID: UUID, attention: WorkflowAttention) {
        mutateRun(runID) { run in
            run.attention = attention
            run.status = .needsAttention
            run.currentStepText = attention.message
            if let nodeID = attention.nodeID {
                run.currentNodeID = nodeID
            }
            if let accountID = attention.accountID {
                run.currentAccountID = accountID
            }
        }
    }

    private func awaitResolution(runID: UUID) async -> WorkflowResolution? {
        while true {
            if cancelRequested { return WorkflowResolution(action: .abort) }
            if let resolution = pendingResolution {
                pendingResolution = nil
                return resolution
            }
            if self.run(id: runID)?.attention == nil {
                return WorkflowResolution(action: .retry)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func handleAttention(runID: UUID, resolution: WorkflowResolution) async {
        guard let run = self.run(id: runID), let attention = run.attention else { return }
        let nodeID = attention.nodeID ?? run.currentNodeID
        mutateRun(runID) { run in
            run.attention = nil
            run.status = .running
        }
        switch resolution.action {
        case .abort:
            cancelRequested = true
        case .skip:
            await handleSkip(runID: runID, attention: attention, nodeID: nodeID)
        case .acceptOutput:
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.poisoned = false
                    node.poisonReason = ""
                }
                await reviewNode(runID: runID, nodeID: nodeID)
            }
        case .manualText:
            await handleManualText(
                runID: runID, attention: attention,
                nodeID: nodeID, text: resolution.text
            )
        case .verdictPass, .verdictRework, .verdictReplan:
            guard let nodeID else { return }
            let verdict: WorkflowVerdict = resolution.action == .verdictPass
                ? .pass
                : (resolution.action == .verdictRework ? .rework : .replan)
            await applyVerdict(
                runID: runID, nodeID: nodeID,
                verdict: verdict,
                reason: resolution.text.isEmpty
                    ? t("workflow_manual_verdict")
                    : resolution.text
            )
        case .requestReplan:
            mutateRun(runID) { run in
                run.phase = .replanning
                run.currentNodeID = nodeID
                run.baselineAssistantCount = 0
                run.baselineAssistantText = ""
            }
        case .retry:
            await handleRetry(runID: runID, attention: attention, nodeID: nodeID)
        }
    }

    private func handleSkip(
        runID: UUID,
        attention: WorkflowAttention,
        nodeID: String?
    ) async {
        switch attention.kind {
        case .planParseFailed:
            // Skip planning: empty graph for manual node editing.
            mutateRun(runID) { run in
                if run.phase == .planning {
                    run.nodes = []
                }
                run.status = .planReview
                run.phase = .executing
                run.currentStepText = t("workflow_plan_review")
            }
        case .verdictParseFailed, .noEligibleAccount where self.run(id: runID)?.phase == .reviewing:
            // Skipping review accepts the output as-is.
            if let nodeID {
                await applyVerdict(
                    runID: runID, nodeID: nodeID,
                    verdict: .pass, reason: t("workflow_review_skipped")
                )
            }
        default:
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.status = .skipped
                    node.finishedAt = Date()
                    node.leaseExpiresAt = nil
                    node.baselineAssistantCount = 0
                    node.baselineAssistantText = ""
                }
                mutateRun(runID) { $0.phase = .executing }
            }
        }
    }

    private func handleManualText(
        runID: UUID,
        attention: WorkflowAttention,
        nodeID: String?,
        text: String
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch attention.kind {
        case .planParseFailed:
            let replanning = self.run(id: runID)?.phase == .replanning
            applyPlanReply(runID: runID, text: trimmed, codeText: "", replanning: replanning)
        case .verdictParseFailed:
            guard let nodeID else { return }
            if let verdict = WorkflowPlanParser.parseVerdict(from: trimmed) {
                await applyVerdict(
                    runID: runID, nodeID: nodeID,
                    verdict: verdict.verdict, reason: verdict.reason
                )
            } else {
                setAttention(runID: runID, attention: WorkflowAttention(
                    kind: .verdictParseFailed,
                    nodeID: nodeID,
                    message: t("workflow_verdict_unparsed"),
                    rawText: trimmed
                ))
            }
        default:
            // Manual worker output.
            guard let nodeID, !trimmed.isEmpty else {
                setAttention(runID: runID, attention: attention)
                return
            }
            await acceptWorkerOutput(
                runID: runID, nodeID: nodeID,
                rawText: trimmed, acceptedByUser: true
            )
        }
    }

    private func handleRetry(
        runID: UUID,
        attention: WorkflowAttention,
        nodeID: String?
    ) async {
        guard let run = self.run(id: runID) else { return }
        switch attention.kind {
        case .planParseFailed:
            // Resend the planning prompt from scratch.
            mutateRun(runID) { run in
                run.baselineAssistantCount = 0
                run.baselineAssistantText = ""
                run.status = .planning
            }
            await doPlanning(runID: runID, replanning: run.phase == .replanning)
        case .replyTimeout, .waitingApproval, .outputMissing:
            // The prompt was already sent: keep waiting for the same
            // reply instead of sending a duplicate.
            guard let accountID = attention.accountID ?? run.currentAccountID else {
                setAttention(runID: runID, attention: attention)
                return
            }
            let node = nodeID.flatMap { run.node(id: $0) }
            let outcome = await waitForReply(
                runID: runID,
                accountID: accountID,
                nodeID: nodeID,
                baselineCount: node?.baselineAssistantCount ?? run.baselineAssistantCount,
                baselineText: node?.baselineAssistantText ?? run.baselineAssistantText
            )
            await routeReplyOutcome(
                runID: runID, nodeID: nodeID,
                accountID: accountID, outcome: outcome
            )
        case .verdictParseFailed:
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.baselineAssistantCount = 0
                    node.baselineAssistantText = ""
                }
                await reviewNode(runID: runID, nodeID: nodeID)
            }
        case .poisonOutput:
            // Redispatch the node (poison flag cleared, new attempt).
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.poisoned = false
                    node.poisonReason = ""
                    node.breakerAccountIDs = []
                    node.output = ""
                    node.outputSummary = ""
                    node.status = .ready
                    node.baselineAssistantCount = 0
                    node.baselineAssistantText = ""
                }
                mutateRun(runID) { $0.phase = .executing }
            }
        case .stepFailed where nodeID != nil
            && run.node(id: nodeID ?? "")?.status == .failed:
            // Rework-exhausted node: user grants another round.
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.status = .rework
                    node.reworkCount = 0
                    node.output = ""
                    node.outputSummary = ""
                    node.baselineAssistantCount = 0
                    node.baselineAssistantText = ""
                }
                mutateRun(runID) { $0.phase = .executing }
            }
        default:
            // Composer draft / send failure / no eligible account:
            // clear baselines and let the loop redispatch.
            if let nodeID {
                mutateNode(runID: runID, nodeID: nodeID) { node in
                    node.baselineAssistantCount = 0
                    node.baselineAssistantText = ""
                    if node.status == .running {
                        node.status = .ready
                    }
                }
            } else {
                mutateRun(runID) { run in
                    run.baselineAssistantCount = 0
                    run.baselineAssistantText = ""
                }
            }
        }
    }

    /// Routes a waited-for reply back to whichever phase asked.
    private func routeReplyOutcome(
        runID: UUID,
        nodeID: String?,
        accountID: UUID,
        outcome: ReplyOutcome
    ) async {
        guard let run = self.run(id: runID) else { return }
        switch outcome {
        case .cancelled:
            return
        case .attention(let attention):
            if let nodeID, let node = run.node(id: nodeID) {
                recordStepFailure(
                    runID: runID, nodeID: nodeID,
                    accountID: accountID, capability: node.capability,
                    attention: attention
                )
            } else {
                setAttention(runID: runID, attention: attention)
            }
        case .reply(let text, let codeText):
            switch run.phase {
            case .planning:
                applyPlanReply(runID: runID, text: text, codeText: codeText, replanning: false)
            case .replanning:
                applyPlanReply(runID: runID, text: text, codeText: codeText, replanning: true)
            case .reviewing:
                guard let nodeID else { return }
                let source = text.isEmpty ? codeText : text
                if let verdict = WorkflowPlanParser.parseVerdict(from: source) {
                    await applyVerdict(
                        runID: runID, nodeID: nodeID,
                        verdict: verdict.verdict, reason: verdict.reason
                    )
                } else {
                    setAttention(runID: runID, attention: WorkflowAttention(
                        kind: .verdictParseFailed,
                        nodeID: nodeID,
                        accountID: accountID,
                        message: t("workflow_verdict_unparsed"),
                        rawText: String(source.prefix(20_000))
                    ))
                }
            case .executing:
                guard let nodeID else { return }
                await acceptWorkerOutput(
                    runID: runID, nodeID: nodeID,
                    rawText: text.isEmpty ? codeText : text,
                    acceptedByUser: false
                )
            }
        }
    }

    // MARK: Wait helpers

    /// Sleeps in small slices honouring pause/background/cancel.
    /// Returns false when the run was cancelled.
    private func sleepSeconds(_ seconds: TimeInterval, runID: UUID) async -> Bool {
        var remaining = seconds
        while remaining > 0 {
            if cancelRequested { return false }
            if !(await waitWhilePaused(runID: runID)) { return false }
            let slice = min(remaining, 0.5)
            try? await Task.sleep(nanoseconds: UInt64(slice * 1_000_000_000))
            remaining -= slice
        }
        return !cancelRequested
    }

    private func waitWhilePaused(runID: UUID) async -> Bool {
        var announcedPause = false
        while pauseRequested || !isForeground {
            if cancelRequested { return false }
            if !announcedPause {
                announcedPause = true
                foregroundPaused = !isForeground
                mutateRun(runID) { run in
                    if run.status == .running || run.status == .planning {
                        run.status = .paused
                    }
                    run.currentStepText = t(
                        isForeground ? "workflow_paused" : "workflow_background_paused"
                    )
                }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if announcedPause {
            foregroundPaused = false
            mutateRun(runID) { run in
                if run.status == .paused {
                    run.status = run.attention == nil ? .running : .needsAttention
                }
            }
        }
        return !cancelRequested
    }
}
