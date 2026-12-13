import Foundation
/// Submission outcomes describe delivery, not whether the resumed task finished.
/// GUI submission remains blocked when exact targeting cannot be independently verified.
@MainActor
final class AutoContinueEngine {
    let codexHome: String
    var onLog: ((String, String) -> Void)?
    private(set) var activeTurns: [String: String] = [:]
    private var uncertainTurns: [String: String] = [:]
    private var completedTurns: Set<String> = []
    private var busyThreads: Set<String> = []
    var hasOutstandingTurns: Bool { !activeTurns.isEmpty || !uncertainTurns.isEmpty }

    init(codexHome: String) { self.codexHome = codexHome }

    static func accountId(from response: [String: Any]) -> String? {
        guard let account = response["account"] as? [String: Any], account["type"] as? String == "chatgpt",
              let routing = response["workspaceRouting"] as? [String: Any],
              let id = routing["chatgptAccountId"] as? String, !id.isEmpty else { return nil }
        return id
    }

    static func userId(from response: [String: Any]) -> String? {
        guard let id = response["userId"] as? String, !id.isEmpty else { return nil }
        return id
    }

    static func quotaAllowsRecovery(_ response: [String: Any], now: Date = Date()) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: response),
              let snapshot = try? JSONDecoder().decode(AccountRateLimits.self, from: data) else { return false }
        return quotaAllowsRecovery(snapshot, now: now)
    }

    static func quotaAllowsRecovery(_ snapshot: AccountRateLimits, now: Date = Date()) -> Bool {
        snapshot.availability == .available && !snapshot.hasExpiredWindow(at: now)
    }

    func submit(client: AppServerRPC?, candidate: RecoveryCandidate, command: String, accountId: String, userId: String,
                manual: Bool = false, allowed: @escaping () -> Bool) async -> RecoveryOutcome {
        guard let client else {
            log("协议连接不可用；GUI 目标无法验证", "Protocol unavailable; GUI targeting cannot be verified")
            return .notDelivered(retryable: true)
        }
        let id = candidate.episode.threadId
        guard busyThreads.insert(id).inserted else { return .deferred }
        defer { busyThreads.remove(id) }
        let generation = client.submissionGeneration
        var loaded = false
        do {
            guard allowed() else { return .deferred }
            let read = try await client.call("thread/read", ["threadId": id])
            guard let thread = read["thread"] as? [String: Any], matches(thread, candidate),
                  let status = thread["status"] as? [String: Any],
                  ["idle", "notLoaded"].contains(status["type"] as? String ?? "") else {
                log("对话身份或空闲状态未确认", "Thread identity or idle state is unverified")
                return .notDelivered(retryable: false)
            }
            guard allowed() else { return .deferred }
            loaded = true
            let resumed = try await client.call("thread/resume", ["threadId": id])
            guard let thread = resumed["thread"] as? [String: Any], matches(thread, candidate),
                  (thread["status"] as? [String: Any])?["type"] as? String == "idle",
                  thread["canAcceptDirectInput"] as? Bool == true else {
                await release(client, id)
                log("协议不支持安全的对话输入", "Protocol cannot confirm safe direct input")
                return .notDelivered(retryable: false)
            }
            guard try await latestMatches(client, candidate, manual: manual) else {
                await release(client, id)
                log("中断已被后续轮次取代或状态未知", "Interruption superseded or turn state unverified")
                return .notDelivered(retryable: false)
            }
            let account = try await client.call("account/read")
            guard Self.accountId(from: account) == accountId, Self.userId(from: account) == userId else {
                await release(client, id)
                log("账户或用户身份已变化或未确认", "Account or user identity changed or is unverified; recovery deferred")
                return .deferred
            }
            let quota = try await client.call("account/rateLimits/read")
            guard Self.quotaAllowsRecovery(quota), allowed() else {
                await release(client, id)
                return .deferred
            }
            // Re-read runtime state after asynchronous account/quota reads. Do not
            // steer an active turn or alter stored permissions, cwd or worktree.
            let finalRead = try await client.call("thread/read", ["threadId": id])
            guard let finalThread = finalRead["thread"] as? [String: Any], matches(finalThread, candidate),
                  (finalThread["status"] as? [String: Any])?["type"] as? String == "idle",
                  finalThread["canAcceptDirectInput"] as? Bool == true,
                  try await latestMatches(client, candidate, manual: manual), allowed() else {
                await release(client, id)
                return .deferred
            }
        } catch is AppServerSubmissionCancelled {
            if loaded { await release(client, id) }
            return .deferred
        } catch {
            if loaded { await release(client, id) }
            log("提交前协议检查失败；未发送指令", "Protocol preflight failed; no command submitted")
            return .notDelivered(retryable: !(error is JSONRPCError))
        }

        guard allowed(), generation == client.submissionGeneration else { await release(client, id); return .deferred }
        uncertainTurns[id] = candidate.episode.failedTurnId
        do {
            let result = try await client.startTurn(params: ["threadId": id, "input": [["type": "text", "text": command]]], generation: generation)
            guard let turn = result["turn"] as? [String: Any], let turnId = turn["id"] as? String,
                  !turnId.isEmpty, turnId != candidate.episode.failedTurnId,
                  let status = turn["status"] as? String,
                  ["inProgress", "completed", "failed", "interrupted"].contains(status) else {
                log("提交结果未知；不会自动重发", "Submission outcome uncertain; automatic resend blocked")
                return .uncertain
            }
            uncertainTurns.removeValue(forKey: id)
            if status == "inProgress" && !completedTurns.contains(turnId) { activeTurns[id] = turnId }
            else { await release(client, id) }
            log("已确认接受新的轮次", "New turn acceptance confirmed")
            return .accepted(turnId: turnId)
        } catch is AppServerSubmissionCancelled {
            uncertainTurns.removeValue(forKey: id)
            await release(client, id)
            return .deferred
        } catch let error as JSONRPCError where [-32600, -32601, -32602].contains(error.code) {
            uncertainTurns.removeValue(forKey: id)
            await release(client, id)
            log("协议拒绝提交；请检查版本兼容性", "Protocol rejected submission; check version compatibility")
            return .notDelivered(retryable: false)
        } catch {
            // No alternate transport after a possibly delivered submission. Leave
            // ownership intact until a completion notification or shutdown.
            log("提交结果未知；请检查原对话，禁止盲目重试", "Submission outcome uncertain; inspect the original chat before any retry")
            return .uncertain
        }
    }

    func observe(method: String, params: [String: Any], client: AppServerRPC) async {
        guard method == "turn/completed", let id = params["threadId"] as? String,
              let turn = params["turn"] as? [String: Any], let turnId = turn["id"] as? String else { return }
        if busyThreads.contains(id) {
            completedTurns.insert(turnId)
            if completedTurns.count > 500 { completedTurns = [turnId] }
            return
        }
        if activeTurns[id] == turnId {
            busyThreads.insert(id)
            defer { busyThreads.remove(id) }
            completedTurns.insert(turnId)
            if completedTurns.count > 500 { completedTurns = [turnId] }
            activeTurns.removeValue(forKey: id)
            await release(client, id)
            log("继续轮次已结束", "Resumed turn ended")
        } else if uncertainTurns[id] != nil {
            // A delayed notification is not proof that this submission completed.
            await reconcileOutstanding(client: client)
        }
    }

    /// Reuses the existing usage refresh cadence; no independent polling loop.
    func reconcileOutstanding(client: AppServerRPC) async {
        for (id, accepted) in activeTurns {
            guard busyThreads.insert(id).inserted else { continue }
            defer { busyThreads.remove(id) }
            guard let response = try? await client.call("thread/turns/list", ["threadId": id, "limit": 100, "sortDirection": "desc"]),
                  let turns = response["data"] as? [[String: Any]],
                  let turn = turns.first(where: { $0["id"] as? String == accepted }),
                  let status = turn["status"] as? String, ["completed", "failed", "interrupted"].contains(status),
                  activeTurns[id] == accepted else { continue }
            activeTurns.removeValue(forKey: id)
            await release(client, id)
            log("已核对继续轮次结束", "Reconciled resumed turn completion")
        }
        // A changed latest turn establishes supersession, not attribution to our
        // command. Keep the durable episode uncertain and never automatically resend.
        for (id, failed) in uncertainTurns {
            guard busyThreads.insert(id).inserted else { continue }
            defer { busyThreads.remove(id) }
            guard let response = try? await client.call("thread/turns/list", ["threadId": id, "limit": 1, "sortDirection": "desc"]),
                  let latest = (response["data"] as? [[String: Any]])?.first,
                  let turnId = latest["id"] as? String, turnId != failed,
                  let status = latest["status"] as? String, ["completed", "failed", "interrupted"].contains(status),
                  uncertainTurns[id] == failed else { continue }
            completedTurns.insert(turnId)
            if completedTurns.count > 500 { completedTurns = [turnId] }
            uncertainTurns.removeValue(forKey: id)
            await release(client, id)
            log("已观察到后续轮次；未知提交仍需手动核对", "Observed a subsequent turn; uncertain submission still requires manual inspection")
        }
    }

    private func latestMatches(_ client: AppServerRPC, _ candidate: RecoveryCandidate, manual: Bool) async throws -> Bool {
        let response = try await client.call("thread/turns/list", ["threadId": candidate.episode.threadId, "limit": 1, "sortDirection": "desc"])
        guard let latest = (response["data"] as? [[String: Any]])?.first,
              latest["id"] as? String == candidate.episode.failedTurnId,
              let status = latest["status"] as? String else { return false }
        return (manual && ["completed", "failed", "interrupted"].contains(status)) ||
            (status == "failed" && (latest["error"] as? [String: Any])?["codexErrorInfo"] as? String == "usageLimitExceeded")
    }

    private func matches(_ thread: [String: Any], _ candidate: RecoveryCandidate) -> Bool {
        thread["id"] as? String == candidate.episode.threadId && thread["cwd"] as? String == candidate.cwd &&
        thread["modelProvider"] as? String == "openai" && (thread["parentThreadId"] == nil || thread["parentThreadId"] is NSNull) &&
        (thread["attachedToThreadId"] == nil || thread["attachedToThreadId"] is NSNull)
    }

    private func release(_ client: AppServerRPC, _ id: String) async {
        let cleanup = Task { _ = try? await client.call("thread/unsubscribe", ["threadId": id]) }
        await cleanup.value
    }

    private func log(_ zh: String, _ en: String) { onLog?(zh, en) }
}
