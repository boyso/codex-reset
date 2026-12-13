import Foundation

/// One window in a full account/rateLimits/read snapshot.
struct RateLimitWindow: Decodable {
    /// 已用百分比 0-100
    let usedPercent: Int
    /// 恢复时间（Unix 秒）
    let resetsAt: Int?
    /// 窗口时长（分钟）：300=5小时, 10080=1周
    let windowDurationMins: Int?

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        usedPercent = try values.decode(Int.self, forKey: .usedPercent)
        guard (0...100).contains(usedPercent) else {
            throw DecodingError.dataCorruptedError(forKey: .usedPercent, in: values, debugDescription: "Usage percentage must be 0...100")
        }
        resetsAt = try values.decodeIfPresent(Int.self, forKey: .resetsAt)
        windowDurationMins = try values.decodeIfPresent(Int.self, forKey: .windowDurationMins)
        if let reset = resetsAt, !(0...253402300799).contains(reset) {
            throw DecodingError.dataCorruptedError(forKey: .resetsAt, in: values, debugDescription: "Expected Unix seconds")
        }
        if let duration = windowDurationMins, duration <= 0 {
            throw DecodingError.dataCorruptedError(forKey: .windowDurationMins, in: values, debugDescription: "Window duration must be positive")
        }
    }

    private enum CodingKeys: String, CodingKey { case usedPercent, resetsAt, windowDurationMins }
}

/// 点数余额
struct CreditsSnapshot: Decodable {
    let hasCredits: Bool
    let unlimited: Bool
    let balance: String?
}

/// 单个限额快照
struct RateLimitSnapshot: Decodable {
    let limitId: String?
    let limitName: String?
    let primary: RateLimitWindow?
    let secondary: RateLimitWindow?
    let credits: CreditsSnapshot?
    let planType: String?
    /// rate_limit_reached / workspace_owner_usage_limit_reached 等
    let rateLimitReachedType: String?
    let spendControlReached: Bool?

    /// Slot names are protocol details; duration determines the UI label.
    var windows: [RateLimitWindow] { [primary, secondary].compactMap { $0 } }
}

/// account/rateLimits/read 响应
struct AccountRateLimits: Decodable {
    let rateLimits: RateLimitSnapshot
    let rateLimitsByLimitId: [String: RateLimitSnapshot]?

    enum Availability {
        case available, exhausted, unknown
    }

    func hasExpiredWindow(at now: Date) -> Bool {
        ([rateLimits] + Array((rateLimitsByLimitId ?? [:]).values)).contains { bucket in
            bucket.windows.contains { window in
                window.resetsAt.map { Double($0) <= now.timeIntervalSince1970 } ?? false
            }
        }
    }

    var availability: Availability {
        let buckets = [rateLimits] + Array((rateLimitsByLimitId ?? [:]).values)
        if buckets.contains(where: { bucket in
            bucket.spendControlReached == true ||
                (bucket.rateLimitReachedType != nil && bucket.rateLimitReachedType != "none") ||
                bucket.windows.contains(where: { $0.usedPercent == 100 })
        }) { return .exhausted }
        return buckets.contains(where: { $0.windows.isEmpty }) ? .unknown : .available
    }

    var exhaustedWindows: [RateLimitWindow] {
        rateLimits.windows.filter { $0.usedPercent == 100 }
    }

    func hasSameCapabilities(as other: AccountRateLimits) -> Bool {
        rateLimits.planType == other.rateLimits.planType &&
        rateLimits.limitId == other.rateLimits.limitId &&
        rateLimits.windows.map(\.windowDurationMins) == other.rateLimits.windows.map(\.windowDurationMins)
    }

    func confirmsRecovery(after previous: AccountRateLimits) -> Bool {
        hasSameCapabilities(as: previous) && previous.availability == .exhausted && availability == .available
    }
}

/// Tracks confirmed changes to the five-hour window without changing persisted history.
struct FiveHourResetTracker {
    private var previousReset: Int?

    mutating func clear() { previousReset = nil }

    mutating func observe(_ snapshot: AccountRateLimits, now: Int) -> (start: Int, next: Int, used: Double)? {
        guard let window = snapshot.rateLimits.windows.first(where: { $0.windowDurationMins == 300 }),
              let reset = window.resetsAt, reset > 0 else {
            previousReset = nil
            return nil
        }
        defer { previousReset = reset }
        guard let old = previousReset, old <= now, reset > now, reset > old else { return nil }
        return (reset - 300 * 60, reset, Double(window.usedPercent))
    }
}

// MARK: - 线程相关

/// thread/read 返回的线程信息
struct ThreadInfo: Decodable {
    let id: String
    let name: String?
    let preview: String?
    let cwd: String?
    let path: String?
    let source: String?
    let status: ThreadStatus?
    let updatedAt: Int?

    enum CodingKeys: String, CodingKey {
        case id, name, preview, cwd, path, source, status, updatedAt
    }

    struct ThreadStatus: Decodable {
        let type: String
    }
}

struct ThreadReadResult: Decodable {
    let thread: ThreadInfo
}

/// turn/start 启动结果
struct TurnStartResult: Decodable {
    struct Turn: Decodable {
        let id: String
        let status: String
        let error: TurnError?
    }
    struct TurnError: Decodable {
        let codexErrorInfo: String?
        let message: String?
    }
    let turn: Turn
}

// MARK: - 用量历史

/// 一次 5 小时用量窗口（时间线上的一个点）
struct UsageResetEvent: Codable, Identifiable {
    let id: UUID
    /// 窗口开始时间（= 上次重置点）
    let windowStart: Date
    /// 下次重置时间
    let nextResetAt: Date
    /// 记录时的用量百分比
    let usedPercent: Double
    /// 检测到的时间
    let detectedAt: Date

    init(windowStart: Date, nextResetAt: Date, usedPercent: Double, detectedAt: Date = Date()) {
        self.id = UUID()
        self.windowStart = windowStart
        self.nextResetAt = nextResetAt
        self.usedPercent = usedPercent
        self.detectedAt = detectedAt
    }
}

