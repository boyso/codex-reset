import Foundation
import Darwin

struct RecoveryEpisode: Codable, Hashable {
    let context: String
    let threadId: String
    let failedTurnId: String
}

enum RecoveryPhase: String, Codable {
    case pending, waiting, eligible, inFlight, confirmed, retryable, uncertain, terminal
}

struct RecoveryRecord: Codable {
    var phase: RecoveryPhase
    var attempts = 0
    var retryAt: Date?
    var acceptedTurnId: String?
}

/// The journal is separate from Codex metadata. A process lock covers reconciliation
/// and dispatch; an atomic write records intent before any submission is attempted.
final class RecoveryJournal {
    private let url: URL
    private var descriptor: Int32 = -1
    private(set) var records: [RecoveryEpisode: RecoveryRecord] = [:]

    init(url: URL) { self.url = url }

    func acquire() throws -> Bool {
        guard descriptor < 0 else { return false }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        descriptor = Darwin.open(url.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(descriptor)
            descriptor = -1
            return false
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let saved = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))
                records = Dictionary(saved.map { ($0.episode, $0.record) }, uniquingKeysWith: { _, last in last })
            }
            return true
        } catch {
            release()
            throw error
        }
    }

    func release() {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        Darwin.close(descriptor)
        descriptor = -1
    }

    func set(_ record: RecoveryRecord, for episode: RecoveryEpisode) throws {
        guard descriptor >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var updated = records
        updated[episode] = record
        let entries = updated.map { Entry(episode: $0.key, record: $0.value) }
        try writeAtomically(JSONEncoder().encode(entries))
        records = updated
    }

    private func writeAtomically(_ data: Data) throws {
        let staging = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".tmp")
        let fd = Darwin.open(staging.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: staging)
        }
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0, Darwin.rename(staging.path, url.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private struct Entry: Codable {
        let episode: RecoveryEpisode
        let record: RecoveryRecord
    }

    deinit { release() }
}

struct RecoveryCandidate: Equatable {
    let episode: RecoveryEpisode
    let cwd: String
}

enum RecoveryOutcome: Equatable {
    case accepted(turnId: String)
    case deferred
    case notDelivered(retryable: Bool)
    case uncertain
}

/// All triggers enter here, including startup, wake, reconnect and manual action.
/// There is no timestamp-based permission to send and no retry of uncertain delivery.
@MainActor
final class RecoveryCoordinator {
    private let journal: RecoveryJournal
    private let now: () -> Date
    private var running = false
    var onStatus: ((RecoveryPhase) -> Void)?

    init(journal: RecoveryJournal, now: @escaping () -> Date = Date.init) {
        self.journal = journal
        self.now = now
    }

    func reconcile(candidates: [RecoveryCandidate],
                   enabled: @escaping () -> Bool,
                   selected: @escaping () -> Set<String>,
                   command: @escaping () -> String,
                   eligible: @escaping (RecoveryCandidate) -> Bool,
                   quota: () async -> Bool,
                   submit: (RecoveryCandidate, String, @escaping () -> Bool) async -> RecoveryOutcome) async {
        guard !running, !Task.isCancelled else { return }
        running = true
        defer { running = false }
        do {
            guard try journal.acquire() else { return }
            defer { journal.release() }
            var seen = Set<RecoveryEpisode>()
            for candidate in candidates where seen.insert(candidate.episode).inserted {
                let episode = candidate.episode
                guard !Task.isCancelled else { return }
                guard enabled(), selected().contains(episode.threadId), eligible(candidate) else { continue }
                var record = journal.records[episode] ?? RecoveryRecord(phase: .pending)
                // A crash after durable intent is an unknown outcome, even if local
                // metadata still shows the old failure. Delayed metadata is not proof
                // of non-delivery. Keep this episode blocked for manual inspection.
                if record.phase == .inFlight {
                    record.phase = .uncertain
                    try journal.set(record, for: episode)
                }
                if record.phase == .confirmed { continue }
                if [.uncertain, .terminal].contains(record.phase) {
                    onStatus?(record.phase)
                    continue
                }
                if let retryAt = record.retryAt, retryAt > now() { continue }
                guard await quota() else {
                    record.phase = .waiting
                    try journal.set(record, for: episode)
                    onStatus?(.waiting)
                    return
                }
                guard !Task.isCancelled else { return }
                guard enabled(), selected().contains(episode.threadId), eligible(candidate), !command().isEmpty else { continue }
                let submittedCommand = command()
                record.phase = .eligible
                onStatus?(.eligible)
                record.phase = .inFlight
                record.attempts += 1
                try journal.set(record, for: episode)
                onStatus?(.inFlight)
                let allowed = { !Task.isCancelled && enabled() && selected().contains(episode.threadId) && eligible(candidate) && command() == submittedCommand }
                let outcome = await submit(candidate, submittedCommand, allowed)
                switch outcome {
                case .accepted(let id):
                    record.phase = .confirmed
                    record.acceptedTurnId = id
                    record.retryAt = nil
                case .deferred:
                    record.attempts -= 1
                    record.phase = .waiting
                case .notDelivered(let retryable):
                    record.phase = retryable && record.attempts < 3 ? .retryable : .terminal
                    record.retryAt = record.phase == .retryable ? now().addingTimeInterval(record.attempts == 1 ? 30 : 120) : nil
                case .uncertain:
                    record.phase = .uncertain
                }
                try journal.set(record, for: episode)
                onStatus?(record.phase)
            }
        } catch {
            // Journal failures must never turn an unrecorded attempt into a retry.
            onStatus?(.uncertain)
        }
    }
}
