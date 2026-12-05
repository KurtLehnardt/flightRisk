import Foundation
import MissionCore

/// Writes the reducer's `Log` commands through the `MissionLogStore`, on a serial queue of its own so the runner
/// never waits for the disk. Entries before the first plan wait for it. A land is never lost: `land_all`, `land`
/// and `external` open a log of their own when no plan has.
final class RunnerLog: @unchecked Sendable {
    private static let opensLog: Set<String> = ["land_all", "land", "external"]
    private static let maxPending = 200

    private let store: MissionLogStore?
    private let queue = DispatchQueue(label: "mission-log")
    private var log: MissionLogFile?
    private var pending: [MissionLogEntry] = []

    init(store: MissionLogStore?) {
        self.store = store
    }

    /// Opens (or reopens) the log of `mission` and writes what waited.
    func open(_ mission: String) {
        queue.async { [self] in
            log = openFile(mission)
            drain()
        }
    }

    func append(_ entry: MissionLogEntry) {
        queue.async { [self] in
            if log == nil, store != nil, Self.opensLog.contains(entry.kind) {
                log = openFile(UUID().uuidString)
                drain()
            }
            if let log {
                write(entry, to: log)
            } else {
                if pending.count >= Self.maxPending { pending.removeFirst() }
                pending.append(entry)
            }
        }
    }

    /// Returns once every line decided so far is written.
    func flush() {
        queue.sync {}
    }

    private func drain() {
        guard let log else { return }
        let waiting = pending
        pending.removeAll()
        for entry in waiting { write(entry, to: log) }
    }

    private func write(_ entry: MissionLogEntry, to log: MissionLogFile) {
        do {
            try log.append(entry)
        } catch {
            Diag.e(error: error, ["what": "log_write"])
        }
    }

    private func openFile(_ mission: String) -> MissionLogFile? {
        do {
            return try store?.log(mission: mission)
        } catch {
            Diag.e(error: error, ["what": "open_log"])
            return nil
        }
    }
}
