import Foundation
import Testing
@testable import Keet

@MainActor
struct HistoryStoreTests {
    private func entry(_ text: String = "A local test transcript.") -> Dictation {
        Dictation(date: Date(timeIntervalSince1970: 1_792_656_000), text: text,
                  audioSeconds: 1, latencyMs: 50, delivery: .card)
    }

    @Test func disablingHistoryCannotBeUndoneByAnAlreadyQueuedWrite() throws {
        let suite = "keet-history-test-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.json")
        let writer = DispatchQueue(label: suite)
        let store = HistoryStore(storageURL: url, preferences: preferences, writer: writer)
        writer.suspend()
        store.add(entry())
        store.keepOnDisk = false
        writer.resume()
        writer.sync {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(store.entries.count == 1)
    }

    @Test func historyLoadsAndCapsEntries() throws {
        let suite = "keet-history-test-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.json")
        let writer = DispatchQueue(label: suite)
        let store = HistoryStore(storageURL: url, preferences: preferences, writer: writer)
        store.add(entry())
        writer.sync {}
        let restored = HistoryStore(storageURL: url, preferences: preferences, writer: writer)
        #expect(restored.entries == store.entries)
        let many = HistoryStore(sample: (0..<10_000).map { entry("Test \($0)") })
        #expect(many.totalWords == 20_000)
        #expect(many.groups(matching: "9999").count == 1)
        let newest = entry("Newest")
        many.add(newest)
        #expect(many.entries.count == 10_000)
        #expect(many.entries.first?.id == newest.id)
        #expect(many.groups(matching: "9999").isEmpty)
        #expect(many.totalWords == 19_999)
        #expect(many.summary(on: newest.date).count == 10_000)
    }

    @Test func feedSearchTotalsAndDeletesStayInSync() {
        var older = entry("שלום לכולם")
        older.appName = "Mail"
        older.date.addTimeInterval(-86400)
        let store = HistoryStore(sample: [older])
        #expect(store.groups(matching: " MAIL ").first?.words == 2)
        let recent = entry("Message in Mail")
        store.add(recent)
        #expect(store.groups(matching: "mail").map(\.words) == [3, 2])
        #expect(store.groups(matching: "שלום").first?.items == [older])
        #expect(store.summary(on: recent.date).words == 3)
        store.delete(older.id)
        #expect(store.groups(matching: "שלום").isEmpty)
        #expect(store.totalWords == 3)
        store.clear()
        #expect(store.groups(matching: "").isEmpty)
        #expect(store.totalWords == 0)
    }

    @Test func fullHistoryReadBenchmark() throws {
        let rows = (0..<10_000).map { i -> Dictation in
            var row = entry("Sample \(i) has ten words for the full history benchmark.")
            row.date.addTimeInterval(-Double(i * 600))
            return row
        }
        let store = HistoryStore(sample: rows)
        let iterations = 5
        let start = ContinuousClock.now
        var recomputed = 0
        for _ in 0..<iterations {
            recomputed += rows.reduce(0) { $0 + $1.words }
            recomputed += rows.filter { Calendar.current.isDateInToday($0.date) }.reduce(0) { $0 + $1.words }
        }
        let uncached = start.duration(to: .now)
        let indexed = ContinuousClock.now
        var cached = 0
        for _ in 0..<iterations {
            cached += store.totalWords + store.summary().words
        }
        let elapsed = indexed.duration(to: .now)
        #expect(cached == recomputed)
        print("10k history, \(iterations) reads, recomputed \(uncached), including index build \(elapsed)")
    }

    @Test func disabledPersistenceDoesNotReloadAnOldSnapshot() throws {
        let suite = "keet-history-test-\(UUID())"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.json")
        let writer = DispatchQueue(label: suite)
        let store = HistoryStore(storageURL: url, preferences: preferences, writer: writer)
        store.add(entry())
        writer.sync {}
        preferences.set(false, forKey: "keepHistory")
        preferences.set(["A legacy transcript"], forKey: "history")
        let restored = HistoryStore(storageURL: url, preferences: preferences, writer: writer)
        writer.sync {}
        #expect(restored.entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(preferences.stringArray(forKey: "history") == nil)
    }
}
