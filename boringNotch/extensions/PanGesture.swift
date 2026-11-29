//
//  PanGesture.swift
//  boringNotch
//
//  Created by Richard Kunkli on 21/08/2024.
//

import AppKit
import SwiftUI
import Defaults

enum PanDirection {
    case left, right, up, down

    var isHorizontal: Bool { self == .left || self == .right }
    var sign: CGFloat { (self == .right || self == .down) ? 1 : -1 }

    func signed(from translation: CGSize) -> CGFloat { (isHorizontal ? translation.width : translation.height) * sign }
    func signed(deltaX: CGFloat, deltaY: CGFloat) -> CGFloat { (isHorizontal ? deltaX : deltaY) * sign }
}

/// Views that use the scroll wheel themselves without a scroll view (the calendar's date
/// strip steps days with it) claim the wheel while the pointer is over them, so the notch's
/// scroll gestures leave those events alone.
@MainActor
enum ScrollWheelClaim {
    private static var owners: Set<UUID> = []
    static var isActive: Bool { !owners.isEmpty }
    static func set(_ owner: UUID, claimed: Bool) {
        if claimed { owners.insert(owner) } else { owners.remove(owner) }
    }
}

extension View {
    /// Claims the scroll wheel for this view while `hovering` is true (see ScrollWheelClaim).
    func claimsScrollWheel(while hovering: Bool) -> some View {
        modifier(ScrollWheelClaimModifier(hovering: hovering))
    }

    func panGesture(direction: PanDirection, threshold: CGFloat = 4, action: @escaping (CGFloat, NSEvent.Phase) -> Void) -> some View {
        self
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let s = direction.signed(from: value.translation)
                        guard s > 0, s.magnitude >= threshold else { return }
                        action(s.magnitude, .changed)
                    }
                    .onEnded { _ in action(0, .ended) }
            )
            .background(ScrollMonitor(direction: direction, threshold: threshold, action: action))
    }
}

private struct ScrollWheelClaimModifier: ViewModifier {
    let hovering: Bool
    @State private var owner = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: hovering) { _, claimed in ScrollWheelClaim.set(owner, claimed: claimed) }
            .onDisappear { ScrollWheelClaim.set(owner, claimed: false) }
    }
}

private struct ScrollMonitor: NSViewRepresentable {
    let direction: PanDirection
    let threshold: CGFloat
    let action: (CGFloat, NSEvent.Phase) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.installMonitor(on: view)
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.removeMonitor() }

    func makeCoordinator() -> Coordinator {
        Coordinator(direction: direction, threshold: threshold, action: action)
    }

    @MainActor final class Coordinator: NSObject {
        private let direction: PanDirection
        private let threshold: CGFloat
        private let action: (CGFloat, NSEvent.Phase) -> Void
        private var localMonitor: Any?
        private var accumulated: CGFloat = 0
        private var active = false
        private var endTask: Task<Void, Never>?
        private let noiseThreshold: CGFloat = 0.2
        /// A trackpad gesture that started while a scroll view under the pointer could still move
        /// belongs to that scroll view until it ends (momentum included), so reaching the edge
        /// mid-gesture doesn't carry on into the notch gesture.
        private var gestureOwnedByScrollView = false
        /// Mouse wheels send separate events with no gesture phases: a run of ticks counts as one
        /// gesture until the wheel rests this long, so the ticks after the page reaches its top
        /// don't close the notch.
        private var wheelOwnedUntil: Date?
        private let wheelGestureGap: TimeInterval = 0.35
        private weak var hostView: NSView?

        init(direction: PanDirection, threshold: CGFloat, action: @escaping (CGFloat, NSEvent.Phase) -> Void) {
            self.direction = direction
            self.threshold = threshold
            self.action = action
        }

        private func scheduleEndTimeout() {
            // Cancel any existing scheduled end and schedule a new one.
            endTask?.cancel()
            endTask = Task { @MainActor in
                // If no new scroll event arrives within this window, consider the gesture ended.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                if active {
                    action(accumulated.magnitude, .ended)
                } else {
                    action(0, .ended)
                }
                active = false
                accumulated = 0
            }
        }

        func installMonitor(on view: NSView) {
            removeMonitor()

            hostView = view
            // Local monitor for normal in-window scroll events.
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel]) { [weak self, weak view] event in
                guard let self = self, event.window === view?.window else { return event }
                self.handleScroll(event)
                return event
            }
        }

        func removeMonitor() {
            if let lm = localMonitor {
                NSEvent.removeMonitor(lm)
                self.localMonitor = nil
            }

            accumulated = 0
            active = false
            endTask?.cancel()
            endTask = nil
        }

        private func handleScroll(_ event: NSEvent) {
            // A new trackpad gesture decides again who owns it. (Not on .ended: momentum events
            // follow the lifted fingers, and they belong to the same gesture.)
            let isTrackpad = event.phase != [] || event.momentumPhase != []
            if event.phase == .began || event.phase == .mayBegin { gestureOwnedByScrollView = false }
            let wheelOwned = !isTrackpad && (wheelOwnedUntil.map { Date() < $0 } ?? false)

            // Scrolling content (a list or page in the notch) wins until it reaches its edge:
            // e.g. scrolling up only closes the notch once the page under the pointer is at the top.
            // A view that claimed the wheel (the calendar's date strip) always wins while hovered.
            if (isTrackpad && gestureOwnedByScrollView) || wheelOwned || ScrollWheelClaim.isActive
                || scrollViewUnderPointerCanScroll(event) {
                yieldToScrollView(event, isTrackpad: isTrackpad)
                return
            }

            // The geometry can be stale (a page that just appeared, a lazy list still measuring
            // its rows), so a scroll view that says it can't move may still scroll. Let it handle
            // the event first and look at the result: if it moved, the event was its scroll;
            // if not (it is at its edge, or only rubber-banded past it), the gesture gets it.
            if let scrollView = scrollViewUnderPointer(event) {
                let before = scrollView.contentView.bounds.origin
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak scrollView] in
                    guard let self else { return }
                    if let scrollView, Self.didScroll(scrollView, from: before) {
                        self.yieldToScrollView(event, isTrackpad: isTrackpad)
                    } else {
                        self.process(event)
                    }
                }
                return
            }
            process(event)
        }

        /// The event belongs to the scroll view: keep the rest of this gesture away from the
        /// notch gesture, and end the notch gesture if it had started.
        private func yieldToScrollView(_ event: NSEvent, isTrackpad: Bool) {
            if isTrackpad {
                gestureOwnedByScrollView = event.momentumPhase != .ended
            } else {
                wheelOwnedUntil = Date().addingTimeInterval(wheelGestureGap)
            }
            accumulated = 0
            if active {
                active = false
                action(0, .ended)
            }
        }

        /// Feeds the event to the notch gesture.
        private func process(_ event: NSEvent) {
            if event.phase == .ended || event.momentumPhase == .ended {
                if active {
                    action(accumulated.magnitude, .ended)
                } else {
                    action(0, .ended)
                }
                active = false
                accumulated = 0
                return
            }

            // Only consider scroll events that are primarily along the configured axis.
            let absDX = abs(event.scrollingDeltaX)
            let absDY = abs(event.scrollingDeltaY)
            // Require the movement along the gesture axis to be at least 1.5x the orthogonal axis.
            let axisDominanceFactor: CGFloat = 1.5
            let isAxisDominant: Bool = direction.isHorizontal ? (absDX >= axisDominanceFactor * absDY) : (absDY >= axisDominanceFactor * absDX)
            guard isAxisDominant else { return }

            // Determine whether to normalize system deltas to device (physical) direction.
            let deviceDirectionMultiplier: CGFloat = Defaults[.normalizeGestureDirection] ? (event.isDirectionInvertedFromDevice ? 1 : -1) : 1

            // Scale non-precise (mouse wheel) scrolling deltas so they feel similar to
            // trackpad gestures.
            let rawDelta = direction.signed(
                deltaX: event.scrollingDeltaX * deviceDirectionMultiplier,
                deltaY: event.scrollingDeltaY * deviceDirectionMultiplier
            )
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 8
            let delta = rawDelta * scale

            guard delta.magnitude > noiseThreshold else {
                scheduleEndTimeout()
                return
            }

            if delta > 0 {
                accumulated += delta
            } else {
                accumulated = 0
            }

            if !active && accumulated >= threshold {
                active = true
                action(accumulated, .began)
            } else if active {
                action(accumulated, .changed)
            }
            // Schedule a timeout to end the gesture if no further scroll events arrive.
            scheduleEndTimeout()
        }

        /// The innermost scroll view under the pointer.
        private func scrollViewUnderPointer(_ event: NSEvent) -> NSScrollView? {
            // hitTest takes a point in the receiver's superview coordinates. The content view's
            // superview is the window frame, i.e. window coordinates; converting into the (flipped)
            // hosting view instead mirrored the point vertically and missed the scroll view.
            guard let content = event.window?.contentView ?? hostView?.window?.contentView,
                  let hit = content.hitTest(content.superview?.convert(event.locationInWindow, from: nil)
                                            ?? event.locationInWindow) else { return nil }
            return (hit as? NSScrollView) ?? hit.enclosingScrollView
        }

        /// Whether a scroll view under the pointer can still move in this event's direction.
        private func scrollViewUnderPointerCanScroll(_ event: NSEvent) -> Bool {
            var candidate = scrollViewUnderPointer(event)
            while let scrollView = candidate {
                if Self.canScroll(scrollView, event) { return true }
                candidate = scrollView.enclosingScrollView
            }
            return false
        }

        /// Whether the content really scrolled since `before`. Rubber-banding past an edge (and
        /// back) doesn't count, so the gesture still works once the page is at that edge. When the
        /// document size looks stale (not larger than the view), only the top / left edge is known.
        private static func didScroll(_ scrollView: NSScrollView, from before: CGPoint) -> Bool {
            let after = scrollView.contentView.bounds.origin
            let bounds = scrollView.documentView?.bounds ?? .zero
            let visible = scrollView.contentView.bounds.size
            let tolerance: CGFloat = 0.5
            func moved(_ a: CGFloat, _ b: CGFloat, min: CGFloat, length: CGFloat, viewport: CGFloat) -> Bool {
                guard abs(b - a) > tolerance else { return false }
                if a <= min + tolerance && b <= min + tolerance { return false }
                if length > viewport + tolerance {
                    let max = min + length - viewport
                    if a >= max - tolerance && b >= max - tolerance { return false }
                }
                return true
            }
            return moved(before.y, after.y, min: bounds.minY, length: bounds.height, viewport: visible.height)
                || moved(before.x, after.x, min: bounds.minX, length: bounds.width, viewport: visible.width)
        }

        private static func canScroll(_ scrollView: NSScrollView, _ event: NSEvent) -> Bool {
            guard let document = scrollView.documentView else { return false }
            let visible = scrollView.documentVisibleRect
            let bounds = document.bounds
            let tolerance: CGFloat = 0.5
            let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
            if abs(dy) >= abs(dx), dy != 0 {
                guard bounds.height > visible.height + tolerance else { return false }
                // Positive deltaY moves towards the top of the content.
                let atTop = document.isFlipped ? visible.minY <= bounds.minY + tolerance : visible.maxY >= bounds.maxY - tolerance
                let atBottom = document.isFlipped ? visible.maxY >= bounds.maxY - tolerance : visible.minY <= bounds.minY + tolerance
                return dy > 0 ? !atTop : !atBottom
            }
            if dx != 0 {
                guard bounds.width > visible.width + tolerance else { return false }
                return dx > 0 ? visible.minX > bounds.minX + tolerance : visible.maxX < bounds.maxX - tolerance
            }
            return false
        }
    }
}
