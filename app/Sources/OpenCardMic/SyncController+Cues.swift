import Foundation
import UIKit

/// The phone's own haptics. The app creates the feedback only when the user is looking at it.
@MainActor
enum AppHapticsEmitter {
    private static let notification = UINotificationFeedbackGenerator()
    private static let selection = UISelectionFeedbackGenerator()

    static func play(_ kind: AppHaptic) {
        switch kind {
        case .tick:
            selection.selectionChanged()
        case .success:
            notification.notificationOccurred(.success)
        case .error:
            notification.notificationOccurred(.error)
        }
    }
}

extension SyncController {
    func setAppHapticsEnabled(_ value: Bool) {
        appHapticsEnabled = value
        defaults.set(value, forKey: "haptics.app")
    }

    /// Emission-time gate: nothing plays unless the setting is on and the app is in the foreground right now.
    func appHaptic(_ kind: AppHaptic) {
        guard !UIFixture.active, AppHaptics.shouldEmit(enabled: appHapticsEnabled, phase: appPhase) else { return }
        AppHapticsEmitter.play(kind)
    }

    /// Asks the open link's card for a cue. Never throws and never blocks the caller for more than the short reply waits.
    func cardCue(_ cue: CardCue, recording: Bool? = nil) async {
        guard !UIFixture.active, let s = cachedSession, s.isOpen else { return }
        await s.playCue(cue, recording: recording)
    }

    var cardIsRecordingNow: Bool {
        return callMachine.app != nil || cachedSession?.isRecordingKnown == true
    }

    /// A firmware update's verdict: the phone buzz and the card cue, once per verdict even when two paths report it.
    func firmwareVerdict(success: Bool) async {
        let now = Date()
        if let last = lastFirmwareVerdict, now.timeIntervalSince(last) < 20 { return }
        lastFirmwareVerdict = now
        appHaptic(success ? .success : .error)
        let cue: CardCue = success ? .updateSucceeded : .updateFailed
        guard let s = cachedSession else { return }
        if s.isOpen {
            await s.playCue(cue)
        } else {
            s.queueCue(cue)
        }
    }

    /// While files download the card shows a slow blue flash; this refreshes it before it lapses. Fire and forget.
    func syncProgressTick() {
        let now = Date()
        guard CardCuePolicy.shouldRefreshProgress(lastSent: syncProgressSentAt, now: now) else { return }
        syncProgressSentAt = now
        let rec = cardIsRecordingNow
        Task { [weak self] in await self?.cardCue(.syncProgress, recording: rec) }
    }

    /// The download phase is over (finished, failed or stopped): the card's own light takes over again.
    func syncProgressEnd() async {
        guard syncProgressSentAt != nil else { return }
        syncProgressSentAt = nil
        let rec = cardIsRecordingNow
        await Task { [weak self] in await self?.cardCue(.syncProgressEnd, recording: rec) }.value
    }

    /// "Find device" is offered only for a selected, connected, unlocked card that reports an LED.
    var findAvailable: Bool {
        guard !UIFixture.active, let s = cachedSession, selectedCard != nil, !selectedReleased, !accessLimited,
              !firmwareBusy, !pairBusy else { return false }
        return CardCuePolicy.findAvailable(knowledge: s.lockKnowledge, linkOpen: s.isOpen, caps: s.knownCaps,
                                           recording: cardIsRecordingNow)
    }

    func toggleFind() {
        if findActive {
            stopFind()
            return
        }
        guard findAvailable else { return }
        findActive = true
        let rec = cardIsRecordingNow
        Task { [weak self] in await self?.cardCue(.find, recording: rec) }
        findTimer?.cancel()
        findTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            self?.findActive = false
        }
    }

    func stopFind() {
        guard findActive else { return }
        findActive = false
        findTimer?.cancel()
        findTimer = nil
        let rec = cardIsRecordingNow
        Task { [weak self] in await self?.cardCue(.cancelFind, recording: rec) }
    }
}
