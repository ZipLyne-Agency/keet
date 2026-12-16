import AppKit
import Testing
@testable import Keet

@Suite(.serialized)
struct HotkeyTests {
    @Test func inputSnapshotSurvivesChangesToTheOriginalEvent() {
        let event = flags(0x80120)
        let snapshot = KeyboardEventSnapshot(.flagsChanged, event)
        event.flags = CGEventFlags(rawValue: 0x100)
        #expect(snapshot.code == 58)
        #expect(snapshot.flags.rawValue == 0x80120)
    }

    private func flags(_ raw: UInt64, code: Int = 58) -> CGEvent {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
        event.type = .flagsChanged
        event.flags = CGEventFlags(rawValue: raw)
        return event
    }

    @Test @MainActor func normalPressAndRelease() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var presses = 0, releases = 0
        monitor.onPress = { presses += 1 }
        monitor.onRelease = { releases += 1 }
        monitor.handle(.flagsChanged, flags(0x80120))
        monitor.handle(.flagsChanged, flags(0x100))
        #expect(presses == 1)
        #expect(releases == 1)
    }

    @Test @MainActor func functionKeyWatchRequiresAnObservedPressBeforeRecoveringRelease() async throws {
        let watch = ReleaseWatch()
        var samples = 0
        var releaseSamples: [Int] = []

        watch.start(requireObservedDown: true, isDown: {
            samples += 1
            // Quartz misses the press at first, then sees it held and finally released.
            return samples == 3
        }, onMissedRelease: {
            releaseSamples.append(samples)
        })
        defer { watch.stop() }

        try await Task.sleep(for: .seconds(1.25))
        #expect(releaseSamples == [4])
    }

    @Test @MainActor func releaseCanBeRecoveredFromAnotherModifierEvent() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var releases = 0
        monitor.onRelease = { releases += 1 }
        monitor.handle(.flagsChanged, flags(0x80120))
        // A remapper or a missed event can report another modifier next. Its flags
        // already say Option is up; waiting for the polling timer adds needless lag.
        monitor.handle(.flagsChanged, flags(0x100108, code: 55))
        #expect(releases == 1)
        monitor.handle(.flagsChanged, flags(0x100))
        #expect(releases == 1)
    }

    @Test @MainActor func shortcutCancelsOnlyOnceAndDoesNotDeliver() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var cancels = 0, releases = 0
        monitor.onCancel = { _ in cancels += 1 }
        monitor.onRelease = { releases += 1 }
        monitor.handle(.flagsChanged, flags(0x80120))
        let key = flags(0x80120, code: 123)
        monitor.handle(.keyDown, key)
        monitor.handle(.keyDown, key)
        monitor.handle(.flagsChanged, flags(0x100))
        #expect(cancels == 1)
        #expect(releases == 0)
    }

    @Test @MainActor func oppositeOptionDoesNotStartDictation() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var presses = 0
        monitor.onPress = { presses += 1 }
        monitor.handle(.flagsChanged, flags(0x80140, code: 61))
        #expect(presses == 0)
    }

    @Test @MainActor func priorPasteCannotCancelNextHold() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var released = 0
        monitor.onRelease = { released += 1 }
        monitor.handle(.flagsChanged, flags(0x80120))
        let paste = flags(0x100108, code: 9)
        paste.setIntegerValueField(.eventSourceUserData, value: TextInserter.syntheticEventTag)
        monitor.handle(.keyDown, paste)
        monitor.handle(.flagsChanged, flags(0x100))
        #expect(released == 1)
    }

    @Test @MainActor func queuedEventsUsePhysicalShortcutDuration() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var released = 0
        monitor.onRelease = { released += 1 }
        let press = flags(0x80120)
        let bump = flags(0x80120, code: 7)
        press.timestamp = 1_000_000_000
        bump.timestamp = 2_000_000_000
        monitor.handle(.flagsChanged, press)
        monitor.handle(.keyDown, bump)
        monitor.handle(.flagsChanged, flags(0x100))
        #expect(released == 1)
    }

    @Test @MainActor func changingKeyWhileHeldAcceptsNextPressImmediately() {
        let monitor = HotkeyMonitor(choice: .leftOption)
        monitor.mayDictate = { true }
        var presses = 0
        monitor.onPress = { presses += 1 }
        monitor.handle(.flagsChanged, flags(0x80120))
        monitor.choice = .rightOption
        monitor.handle(.flagsChanged, flags(0x80140, code: 61))
        monitor.handle(.flagsChanged, flags(0x100, code: 61))
        #expect(presses == 2)
    }
}
