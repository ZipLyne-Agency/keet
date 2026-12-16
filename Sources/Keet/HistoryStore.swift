import AppKit
import Foundation

/// The language a dictation was spoken in, which also picks the speech model.
enum DictationLanguage: String, Codable {
    case english = "en"
    case hebrew = "he"
}

/// One finished dictation.
struct Dictation: Codable, Identifiable, Equatable {
    enum Delivery: String, Codable {
        /// Pasted into the focused field.
        case pasted
        /// No field had focus; shown on the Copy card.
        case card
        /// Escape pressed on a long dictation: kept, not pasted.
        case cancelled
    }

    var id = UUID()
    var date: Date
    var text: String
    /// The app the text went to.
    var appName: String?
    var bundleID: String?
    var audioSeconds: Double
    /// Key release to text delivered.
    var latencyMs: Int
    var delivery: Delivery
    /// Loudest 10 ms of the recording, in dBFS. Older entries don't have it.
    var peakDb: Float?
    /// Room noise estimated for the recording, in dBFS.
    var noiseDb: Float?
    /// Listening after the key came up, before the model ran.
    var tailMs: Int?
    /// The model's own time.
    var transcribeMs: Int?
    /// What the speech model heard, when AI cleanup changed it.
    var rawText: String?
    /// Time the AI cleanup took, when it ran.
    var cleanupMs: Int?
    /// Older entries don't have it; they were all English.
    var language: DictationLanguage?

    var words: Int { text.split(whereSeparator: \.isWhitespace).count }
}

/// Every dictation, newest first, kept in ~/Library/Application Support/Keet/history.json.
@MainActor
final class HistoryStore: ObservableObject {
    @Published private(set) var entries: [Dictation] = []

    /// When off, dictations live only in memory until Keet quits.
    @Published var keepOnDisk: Bool = UserDefaults.standard.object(forKey: "keepHistory") as? Bool ?? true {
        didSet {
            preferences?.set(keepOnDisk, forKey: "keepHistory")
            if keepOnDisk {
                save()
            } else {
                pendingSave?.cancel()
                pendingSave = nil
                // Serialize deletion behind pending saves, so a queued snapshot
                // cannot recreate private history after persistence was disabled.
                let url = url
                writer.async { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    private let url: URL
    private let preferences: UserDefaults?
    private let limit = 10_000
    private let writer: DispatchQueue

    init(storageURL: URL? = nil, preferences: UserDefaults = .standard,
         writer: DispatchQueue = DispatchQueue(label: "keet.history", qos: .utility)) {
        self.preferences = preferences
        self.writer = writer
        _keepOnDisk = Published(initialValue: preferences.object(forKey: "keepHistory") as? Bool ?? true)
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Keet", isDirectory: true)
        url = storageURL ?? dir.appendingPathComponent("history.json")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        load()
        migrateLegacy()
        if !keepOnDisk {
            let url = url
            writer.async { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// In-memory store with the given entries (screenshots, previews).
    init(sample: [Dictation]) {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("keet-sample-history.json")
        preferences = nil
        writer = DispatchQueue(label: "keet.history.sample", qos: .utility)
        // Set the storage directly: going through the property would run its
        // observer and switch off saving in the real app's settings.
        _keepOnDisk = Published(initialValue: false)
        entries = sample
    }

    struct Day {
        let day: Date
        var items: [Dictation] = []
        var words = 0
    }

    // SwiftUI also asks for the feed during key-down and release. Keep the day
    // buckets and word totals between those updates, including at the 10,000 cap.
    private var calendar: Calendar?
    private var days: [Day] = []
    private var total = 0
    private var search: (query: String, days: [Day])?
    private var pendingSave: DispatchWorkItem?

    private func ensureIndex() {
        let current = Calendar.current
        guard current != calendar else { return }
        calendar = current
        search = nil
        days = []
        total = 0
        var positions: [Date: Int] = [:]
        for entry in entries {
            let day = current.startOfDay(for: entry.date)
            if positions[day] == nil {
                positions[day] = days.count
                days.append(Day(day: day))
            }
            let index = positions[day]!
            let count = entry.words
            days[index].items.append(entry)
            days[index].words += count
            total += count
        }
    }

    var totalWords: Int { ensureIndex(); return total }

    func summary(on date: Date = Date()) -> (count: Int, words: Int) {
        ensureIndex()
        let day = Calendar.current.startOfDay(for: date)
        guard let group = days.first(where: { $0.day == day }) else { return (0, 0) }
        return (group.items.count, group.words)
    }

    func groups(matching query: String) -> [Day] {
        ensureIndex()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { search = nil; return days }
        if search?.query == q, let search { return search.days }
        let result = days.compactMap { group -> Day? in
            let matches = group.items.filter {
                $0.text.localizedCaseInsensitiveContains(q) || ($0.appName ?? "").localizedCaseInsensitiveContains(q)
            }
            guard !matches.isEmpty else { return nil }
            return Day(day: group.day, items: matches, words: matches.reduce(0) { $0 + $1.words })
        }
        search = (q, result)
        return result
    }

    private func removeFromIndex(_ entry: Dictation) {
        guard let calendar else { return }
        let date = calendar.startOfDay(for: entry.date)
        guard let index = days.firstIndex(where: { $0.day == date }) else { return }
        let words = entry.words
        days[index].items.removeAll { $0.id == entry.id }
        days[index].words -= words
        total -= words
        if days[index].items.isEmpty { days.remove(at: index) }
    }

    func add(_ dictation: Dictation) {
        search = nil
        if let calendar {
            let day = calendar.startOfDay(for: dictation.date)
            if days.first?.day != day {
                let existing = days.firstIndex(where: { $0.day == day })
                let group = existing.map { days.remove(at: $0) } ?? Day(day: day)
                days.insert(group, at: 0)
            }
            let words = dictation.words
            days[0].items.insert(dictation, at: 0)
            days[0].words += words
            total += words
            if entries.count >= limit {
                for dropped in entries.dropFirst(limit - 1) { removeFromIndex(dropped) }
            }
        }
        entries.insert(dictation, at: 0)
        if entries.count > limit { entries.removeLast(entries.count - limit) }
        save()
    }

    func delete(_ id: Dictation.ID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        search = nil
        removeFromIndex(entries[index])
        entries.remove(at: index)
        save()
    }

    func clear() {
        search = nil
        days = []
        total = 0
        entries.removeAll()
        save()
    }

    private func load() {
        guard keepOnDisk else { return }
        guard let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        entries = (try? decoder.decode([Dictation].self, from: data)) ?? []
    }

    /// Waits for pending writes, so quitting can't lose the last dictation.
    func flush() { writer.sync {} }

    private func save() {
        guard keepOnDisk else { return }
        pendingSave?.cancel()
        let snapshot = entries
        let url = url
        let work = DispatchWorkItem {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(snapshot) else { return }
            try? data.write(to: url, options: [.atomic])
        }
        pendingSave = work
        writer.async(execute: work)
    }

    /// Early builds kept plain strings in UserDefaults; bring them over once.
    private func migrateLegacy() {
        guard keepOnDisk else {
            preferences?.removeObject(forKey: "history")
            return
        }
        guard let old = preferences?.stringArray(forKey: "history"), !old.isEmpty else { return }
        let now = Date()
        let migrated = old.enumerated().map { index, text in
            Dictation(date: now.addingTimeInterval(-Double(index)), text: text, appName: nil, bundleID: nil,
                      audioSeconds: 0, latencyMs: 0, delivery: .pasted)
        }
        entries.append(contentsOf: migrated)
        preferences?.removeObject(forKey: "history")
        save()
    }
}
