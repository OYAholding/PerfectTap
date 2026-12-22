import Combine
import UIKit

// MARK: - PresentationCenter (PerfectTap 1.2.1, plan §8.2, §8.5, §10)
//
// The single queue for in-app toasts, banners, action cards, modals and
// celebrations. One presentation at a time, shown by PresentationHost.
//
// Guarantees (enforced here, covered by PresentationCenterTests):
//   - While GameplaySafety.isProtected: nothing is shown, no feedback, no
//     VoiceOver announcement, no animation, no view (so no art decode). Requests
//     queue; `.drop` requests (default for toasts) are discarded.
//   - Something showing when protection starts is removed WITHOUT animation and
//     re-queued if still valid (toasts are discarded).
//   - While GameplaySafety.isBusy, requests wait unless `allowWhileBusy`.
//   - High > Medium > Low; FIFO within a priority. One live request per dedupe
//     key; a key shown this session is not shown again (until `forgetPresented`).
//   - Expired requests are discarded; a showing request is removed at expiry.
//   - Revalidation runs right before display; false discards the request.
//   - Every request carries (accountID, epoch). Stale stamps are dropped at
//     enqueue, before display, after revalidation and before a button action.
//     An account switch clears the queue and removes what is showing.
//   - No auto-navigation, ever: only a user tap runs a button action.
//   - A card with a `dwell` (social cards, F-W2-1) leaves the screen when it
//     runs out (x2 with VoiceOver), exactly like a "Later" tap: nothing is sent,
//     its key stays presented for the epoch, and the next item is shown. So one
//     unanswered card never holds the single slot indefinitely.
// Best effort (not guaranteed): delivery itself. A request may be dropped
// (expiry, switch, app killed) and is never retried by the center.

@MainActor
protocol PresentationAnnouncing: AnyObject {
    func announce(_ text: String)
}

@MainActor
final class VoiceOverAnnouncer: PresentationAnnouncing {
    func announce(_ text: String) {
        guard UIAccessibility.isVoiceOverRunning, !text.isEmpty else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }
}

struct ActivePresentation: Identifiable {
    let request: PresentationRequest
    let shownAt: Date
    var id: UUID { request.id }
}

enum PresentationDropReason: Equatable {
    case staleAccount, expired, droppedWhileProtected, alreadyPresented, invalidated, withdrawn
}

enum PresentationEnqueueResult: Equatable {
    case presented, queued, duplicate
    case dropped(PresentationDropReason)
}

@MainActor
final class PresentationCenter: ObservableObject {

    static let shared = PresentationCenter()

    /// What PresentationHost renders (nil = nothing).
    @Published private(set) var current: ActivePresentation?
    /// False when the last change of `current` must not animate (protection
    /// started, account switched).
    private(set) var animatesChanges = true

    // Diagnostics / tests.
    var onPresent: ((PresentationRequest) -> Void)?
    var onDrop: ((PresentationRequest, PresentationDropReason) -> Void)?

    private struct Entry {
        var request: PresentationRequest
        let sequence: Int
    }

    private let safety: GameplaySafety
    private let session: AccountSession
    private let feedback: FeedbackPlaying
    private let announcer: PresentationAnnouncing
    private let store: PresentedEventStore?
    private let now: () -> Date
    private let isVoiceOverRunning: @MainActor () -> Bool
    private let autoDismiss: Bool

    private var queue: [Entry] = []
    private var sequence = 0
    private var presentedKeys: Set<String> = []
    /// Requests re-queued after protection interrupted them (skip store check).
    private var interrupted: Set<UUID> = []
    private var revalidating: Entry?
    private var revalidationTask: Task<Void, Never>?
    private var generation = 0
    private var timerTask: Task<Void, Never>?
    private var subscriptions: Set<AnyCancellable> = []

    init(safety: GameplaySafety? = nil,
         session: AccountSession? = nil,
         feedback: FeedbackPlaying? = nil,
         announcer: PresentationAnnouncing? = nil,
         store: PresentedEventStore? = PresentedEventStore(),
         autoDismiss: Bool = true,
         isVoiceOverRunning: (@MainActor () -> Bool)? = nil,
         now: @escaping () -> Date = Date.init) {
        self.safety = safety ?? .shared
        self.session = session ?? .shared
        self.feedback = feedback ?? FeedbackEngine.shared
        self.announcer = announcer ?? VoiceOverAnnouncer()
        self.store = store
        self.autoDismiss = autoDismiss
        self.isVoiceOverRunning = isVoiceOverRunning ?? { UIAccessibility.isVoiceOverRunning }
        self.now = now

        self.safety.observe { [weak self] isProtected, isBusy in
            self?.safetyChanged(isProtected: isProtected, isBusy: isBusy)
        }.store(in: &subscriptions)
        self.session.observeSwitches { [weak self] _ in
            self?.accountSwitched()
        }.store(in: &subscriptions)
    }

    // MARK: Public API

    /// Current account stamp, for requests created right now.
    var currentStamp: AccountStamp { session.stamp }

    /// Number of requests waiting (not counting the one showing / revalidating).
    var queuedCount: Int { queue.count }
    var queuedKeys: [String] { ordered(queue).map(\.request.key) }
    var isRevalidating: Bool { revalidating != nil }

    @discardableResult
    func enqueue(_ request: PresentationRequest) -> PresentationEnqueueResult {
        let date = now()
        guard session.isCurrent(request.stamp) else { return drop(request, .staleAccount) }
        guard !request.isExpired(at: date) else { return drop(request, .expired) }
        if current?.request.key == request.key
            || revalidating?.request.key == request.key
            || queue.contains(where: { $0.request.key == request.key })
            || presentedKeys.contains(request.key) {
            return .duplicate
        }
        if let persistentKey = request.persistentKey,
           store?.wasPresented(persistentKey, accountID: request.stamp.accountID) == true {
            return drop(request, .alreadyPresented)
        }
        if safety.isProtected && request.whileProtected == .drop {
            return drop(request, .droppedWhileProtected)
        }
        sequence += 1
        queue.append(Entry(request: request, sequence: sequence))
        pump()
        return current?.id == request.id ? .presented : .queued
    }

    /// A modal the player just asked for (a Buy tap). It opens at once: a toast,
    /// banner or card on screen gives way, and the card comes back afterwards.
    /// While a round is protected, a busy sheet is up or another modal is open it
    /// waits like any request. A stable `key` makes repeated taps one modal; the
    /// player may ask again later.
    @discardableResult
    func presentRequestedModal(key: String, _ model: ModalModel, feedback: FeedbackEvent? = nil) -> PresentationEnqueueResult {
        if !isActive(key: key) { forgetPresented(key: key) }
        let request = PresentationRequest(key: key, content: .modal(model), stamp: session.stamp, feedback: feedback)
        let blockedByModal = current.map { $0.request.kind == .modal || $0.request.kind == .celebration } ?? false
        guard !safety.isProtected, !safety.isBusy, !blockedByModal else { return enqueue(request) }
        queue.removeAll { $0.request.key == key }
        if let pending = revalidating {
            cancelRevalidation()
            queue.append(pending)
        }
        if let active = current {
            timerTask?.cancel()
            timerTask = nil
            current = nil
            if active.request.kind == .actionCard { requeueInterrupted(active.request) }
        }
        sequence += 1
        show(Entry(request: request, sequence: sequence))
        return .presented
    }

    /// Puts a request that was already showing back at the front of its priority.
    private func requeueInterrupted(_ request: PresentationRequest) {
        presentedKeys.remove(request.key)
        interrupted.insert(request.id)
        queue.append(Entry(request: request, sequence: (queue.map(\.sequence).min() ?? sequence) - 1))
    }

    /// Convenience: builds a request stamped with the CURRENT account/epoch.
    /// Prefer passing the stamp captured when the event arose.
    @discardableResult
    func enqueue(key: String,
                 _ content: PresentationContent,
                 priority: PresentationPriority? = nil,
                 expiresAt: Date? = nil,
                 whileProtected: ProtectedPolicy? = nil,
                 feedback: FeedbackEvent? = nil,
                 revalidate: (@MainActor () async -> Bool)? = nil) -> PresentationEnqueueResult {
        enqueue(PresentationRequest(key: key, content: content, stamp: session.stamp,
                                    priority: priority, expiresAt: expiresAt,
                                    whileProtected: whileProtected, feedback: feedback,
                                    revalidate: revalidate))
    }

    /// Removes the current presentation (user dismissal or auto-dismiss).
    func dismissCurrent(animated: Bool = true) {
        guard current != nil else { return }
        timerTask?.cancel()
        timerTask = nil
        animatesChanges = animated
        current = nil
        pump()
    }

    /// User tapped `button` on the presentation `presentationID`. Dismisses it,
    /// then runs the action, only if the request is still showing and current.
    func perform(_ button: PresentationButton, in presentationID: UUID) {
        guard let active = current, active.id == presentationID else { return }
        guard session.isCurrent(active.request.stamp) else {
            dismissCurrent(animated: false)
            return
        }
        dismissCurrent(animated: true)
        button.action()
    }

    /// Withdraws a request by key wherever it is (e.g. invite cancelled).
    func withdraw(key: String) {
        let removed = queue.filter { $0.request.key == key }
        queue.removeAll { $0.request.key == key }
        removed.forEach { onDrop?($0.request, .withdrawn) }
        if let pending = revalidating, pending.request.key == key {
            cancelRevalidation()
            onDrop?(pending.request, .withdrawn)
            pump()
        }
        if current?.request.key == key { dismissCurrent(animated: true) }
    }

    /// `key` is showing, about to show, or waiting.
    func isActive(key: String) -> Bool {
        current?.request.key == key || revalidating?.request.key == key || queue.contains { $0.request.key == key }
    }

    /// Allows `key` to be shown again this session.
    func forgetPresented(key: String) {
        presentedKeys.remove(key)
    }

    /// Tests: waits for an in-flight revalidation to finish.
    func settle() async {
        while let task = revalidationTask {
            await task.value
            if revalidationTask == task { revalidationTask = nil }
        }
    }

    // MARK: Queue engine

    private func ordered(_ entries: [Entry]) -> [Entry] {
        entries.sorted {
            $0.request.priority != $1.request.priority
                ? $0.request.priority > $1.request.priority
                : $0.sequence < $1.sequence
        }
    }

    private func purge() {
        let date = now()
        var kept: [Entry] = []
        for entry in queue {
            if !session.isCurrent(entry.request.stamp) {
                onDrop?(entry.request, .staleAccount)
            } else if entry.request.isExpired(at: date) {
                onDrop?(entry.request, .expired)
            } else {
                kept.append(entry)
            }
        }
        queue = kept
    }

    private func pump() {
        guard current == nil, revalidating == nil, !safety.isProtected else { return }
        purge()
        let busy = safety.isBusy
        guard let next = ordered(queue).first(where: { $0.request.allowWhileBusy || !busy }) else { return }
        queue.removeAll { $0.request.id == next.request.id }

        if let revalidate = next.request.revalidate {
            revalidating = next
            generation += 1
            let token = generation
            revalidationTask = Task { @MainActor [weak self] in
                let valid = await revalidate()
                self?.finishRevalidation(next, valid: valid, token: token)
            }
        } else {
            show(next)
        }
    }

    private func finishRevalidation(_ entry: Entry, valid: Bool, token: Int) {
        guard token == generation, revalidating?.request.id == entry.request.id else { return }
        revalidating = nil
        revalidationTask = nil
        let request = entry.request
        if !valid {
            onDrop?(request, .invalidated)
        } else if !session.isCurrent(request.stamp) {
            onDrop?(request, .staleAccount)
        } else if request.isExpired(at: now()) {
            onDrop?(request, .expired)
        } else if safety.isProtected || current != nil || (safety.isBusy && !request.allowWhileBusy) {
            queue.append(entry)   // keeps its sequence: still first in line
            return
        } else {
            show(entry)
            return
        }
        pump()
    }

    private func cancelRevalidation() {
        generation += 1
        revalidationTask?.cancel()
        revalidationTask = nil
        revalidating = nil
    }

    private func show(_ entry: Entry) {
        let request = entry.request
        let resumed = interrupted.remove(request.id) != nil
        if !resumed, let persistentKey = request.persistentKey,
           store?.wasPresented(persistentKey, accountID: request.stamp.accountID) == true {
            onDrop?(request, .alreadyPresented)
            pump()
            return
        }
        animatesChanges = true
        current = ActivePresentation(request: request, shownAt: now())
        presentedKeys.insert(request.key)
        if let persistentKey = request.persistentKey {
            store?.markPresented(persistentKey, accountID: request.stamp.accountID)
        }
        // pump() never shows while protected; both checks stay explicit.
        if !safety.isProtected {
            if let event = request.feedback { feedback.play(event) }
            // Modals and celebrations move VoiceOver focus to the same text themselves.
            if request.kind != .modal, request.kind != .celebration { announcer.announce(request.content.announcement) }
        }
        onPresent?(request)
        scheduleTimer(for: request)
    }

    private func dwell(for request: PresentationRequest) -> TimeInterval? {
        if let dwell = request.dwell {
            // Actionable cards get twice the time with VoiceOver (F-W2-1).
            return request.kind == .actionCard && isVoiceOverRunning() ? dwell * 2 : dwell
        }
        switch request.content {
        case .toast:
            return isVoiceOverRunning() ? PTTokens.Motion.toastDwellVoiceOver : PTTokens.Motion.toastDwell
        case .banner(let model):
            return model.action == nil ? 5.0 : nil
        case .actionCard, .modal, .celebration:
            return nil
        }
    }

    private func scheduleTimer(for request: PresentationRequest) {
        timerTask?.cancel()
        timerTask = nil
        guard autoDismiss else { return }
        var delays: [TimeInterval] = []
        if let dwell = dwell(for: request) { delays.append(dwell) }
        if let expiresAt = request.expiresAt { delays.append(expiresAt.timeIntervalSince(now())) }
        guard let delay = delays.min() else { return }
        let id = request.id
        timerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self, self.current?.id == id else { return }
            self.dismissCurrent(animated: true)
        }
    }

    // MARK: Signals

    private func safetyChanged(isProtected: Bool, isBusy: Bool) {
        guard isProtected else {
            pump()
            return
        }
        if let pending = revalidating {
            cancelRevalidation()
            queue.append(pending)
        }
        // `.drop` requests still waiting (e.g. behind a busy sheet) go now.
        let droppable = queue.filter { $0.request.whileProtected == .drop }
        queue.removeAll { $0.request.whileProtected == .drop }
        droppable.forEach { onDrop?($0.request, .droppedWhileProtected) }
        if let active = current {
            timerTask?.cancel()
            timerTask = nil
            animatesChanges = false
            current = nil
            let request = active.request
            if request.kind == .toast {
                onDrop?(request, .droppedWhileProtected)
            } else if request.isExpired(at: now()) {
                onDrop?(request, .expired)
            } else {
                requeueInterrupted(request)
            }
        }
    }

    private func accountSwitched() {
        cancelRevalidation()
        let dropped = queue
        queue.removeAll()
        dropped.forEach { onDrop?($0.request, .staleAccount) }
        if current != nil {
            timerTask?.cancel()
            timerTask = nil
            animatesChanges = false
            current = nil
        }
        presentedKeys.removeAll()
        interrupted.removeAll()
    }

    @discardableResult
    private func drop(_ request: PresentationRequest, _ reason: PresentationDropReason) -> PresentationEnqueueResult {
        onDrop?(request, reason)
        return .dropped(reason)
    }
}
