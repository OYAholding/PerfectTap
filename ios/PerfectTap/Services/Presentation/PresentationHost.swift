import SwiftUI

// MARK: - PresentationHost (PerfectTap 1.2.1)
//
// The single overlay installed once at the app root (PerfectTapApp). Renders
// `PresentationCenter.current` and nothing else: no queue logic lives here.
// With nothing to show it draws nothing and takes no touches. Removal caused by
// protection or an account switch is not animated (`animatesChanges == false`).
// Reduce Motion: every transition becomes a fade.

struct PresentationHost: View {
    @ObservedObject var center: PresentationCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor init(center: PresentationCenter? = nil) {
        self.center = center ?? .shared
    }

    var body: some View {
        ZStack {
            if let active = center.current {
                layer(for: active)
                    .id(active.id)
                    .transition(transition(for: active.request.kind))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(animation, value: center.current?.id)
        .allowsHitTesting(center.current != nil)
    }

    private var animation: Animation? {
        guard center.animatesChanges else { return nil }
        return PTTokens.Motion.animation(PTTokens.Motion.base, reduceMotion: reduceMotion)
    }

    private func transition(for kind: PresentationKind) -> AnyTransition {
        if reduceMotion { return .opacity }
        switch kind {
        case .toast, .banner: return .move(edge: .top).combined(with: .opacity)
        case .actionCard:     return .move(edge: .bottom).combined(with: .opacity)
        case .modal, .celebration: return .opacity.combined(with: .scale(scale: 0.96))
        }
    }

    @ViewBuilder
    private func layer(for active: ActivePresentation) -> some View {
        let id = active.id
        let perform: (PresentationButton) -> Void = { center.perform($0, in: id) }
        let dismiss: () -> Void = { if center.current?.id == id { center.dismissCurrent() } }

        switch active.request.content {
        case .toast(let model):
            VStack {
                PTToastView(model: model, onDismiss: dismiss)
                Spacer(minLength: 0)
            }
            .padding(.top, PTTokens.Spacing.s)
            .padding(.horizontal, PTTokens.Spacing.l)

        case .banner(let model):
            VStack {
                PTBannerView(model: model, onAction: perform, onDismiss: dismiss)
                Spacer(minLength: 0)
            }
            .padding(.top, PTTokens.Spacing.s)
            .padding(.horizontal, PTTokens.Spacing.l)

        case .actionCard(let model):
            VStack {
                Spacer(minLength: 0)
                PTActionCardView(model: model, onAction: perform)
            }
            .padding(.horizontal, PTTokens.Spacing.l)
            .padding(.bottom, PTTokens.Spacing.l)

        case .modal(let model):
            PTModalView(model: model, onAction: perform)

        case .celebration(let model):
            PTCelebrationView(model: model, onDismiss: dismiss)
        }
    }
}
