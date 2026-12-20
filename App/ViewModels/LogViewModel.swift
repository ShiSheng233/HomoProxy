import Foundation

struct LogViewModel {
    enum Level: Int, CaseIterable {
        case all, warning, error

        func includes(_ level: String) -> Bool {
            switch self {
            case .all: return true
            case .warning: return level == "warn" || level == "warning" || level == "error"
            case .error: return level == "error"
            }
        }
    }

    struct Entry: Equatable {
        let time: Int64
        let lastTime: Int64
        let level: String
        let category: String
        let message: String
        let repeats: Int
    }

    var levelFilter: Level = .all { didSet { if levelFilter != oldValue { filter() } } }
    var query = "" { didSet { if query != oldValue { filter() } } }
    var paused = false {
        didSet {
            if !paused, let pending {
                self.pending = nil
                update(events: pending)
            }
        }
    }
    private(set) var entries: [Entry] = []
    private(set) var levelCounts: [Level: Int] = [.all: 0, .warning: 0, .error: 0]
    private var snapshot: [HP_Event] = []
    private var pending: [HP_Event]?
    private var folded: [Entry] = []

    mutating func update(events: [HP_Event]) {
        if paused {
            pending = events
            return
        }
        guard events != snapshot else { return }
        snapshot = events
        folded.removeAll(keepingCapacity: true)
        var warnings = 0, errors = 0
        // The gateway prepends events. Preserve that order and fold before
        // filtering so a hidden event still separates two runs.
        var start = 0
        while start < events.count {
            let first = events[start]
            var end = start + 1
            while end < events.count, events[end].level == first.level,
                  events[end].category == first.category, events[end].message == first.message {
                end += 1
            }
            let repeats = end - start
            if Level.warning.includes(first.level) { warnings += repeats }
            if Level.error.includes(first.level) { errors += repeats }
            folded.append(Entry(time: events[end - 1].time, lastTime: first.time, level: first.level,
                                category: first.category, message: first.message, repeats: repeats))
            start = end
        }
        levelCounts = [.all: events.count, .warning: warnings, .error: errors]
        filter()
    }

    private mutating func filter() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if levelFilter == .all && text.isEmpty {
            entries = folded
            return
        }
        entries = folded.filter { entry in
            levelFilter.includes(entry.level) && (text.isEmpty || entry.message.localizedCaseInsensitiveContains(text) ||
                entry.category.localizedCaseInsensitiveContains(text) || entry.level.localizedCaseInsensitiveContains(text))
        }
    }
}
