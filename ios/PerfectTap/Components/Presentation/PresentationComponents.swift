import SwiftUI
import UIKit

// MARK: - Presentation components (PerfectTap 1.2.1, concepts 1, 2, 4, 6, 7, 8)
//
// Styled with PTTokens (design/tokens/tokens.json, O2 approved). Rules applied
// everywhere (docs/ux/O2_DECISION_1.2.1.md):
//   - never white text on a gold/orange fill (primary buttons use textOnBrand);
//   - status is always icon + text, gold vs orange is never the only signal;
//   - meaningful text ≥ 11pt (Dynamic Type styles, up to AX5), white ≥ 0.55;
//   - touch targets ≥ 44pt; content max width 420pt (iPad);
//   - Reduce Motion: fades only (handled by PresentationHost transitions).

// MARK: Tone colours

extension PresentationTone {
    var color: Color {
        switch self {
        case .success: return PTTokens.ColorToken.success
        case .info:    return PTTokens.ColorToken.info
        case .warning: return PTTokens.ColorToken.warning
        case .error:   return PTTokens.ColorToken.error
        case .neutral: return PTTokens.ColorToken.textSecondary
        }
    }

    var borderColor: Color {
        switch self {
        case .warning: return PTTokens.ColorToken.borderBrand
        case .error:   return PTTokens.ColorToken.error.opacity(0.45)
        default:       return PTTokens.ColorToken.borderStrong
        }
    }
}

extension PTTokens.TypeStyle {
    /// Font plus tracking in one call.
    func apply(_ text: Text) -> Text { text.font(font).tracking(tracking) }
}

// MARK: Buttons

struct PTButtonStyle: ButtonStyle {
    let role: PresentationButton.Role

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(PTTokens.Typography.headline.font)
            .multilineTextAlignment(.center)
            .foregroundColor(foreground)
            .padding(.horizontal, PTTokens.Spacing.l)
            .padding(.vertical, PTTokens.Spacing.s)
            .frame(maxWidth: .infinity, minHeight: PTTokens.Size.minTouchTarget)
            .background(background)
            .overlay(border)
            .contentShape(RoundedRectangle(cornerRadius: PTTokens.Radius.m))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }

    private var foreground: Color {
        switch role {
        case .primary:     return PTTokens.ColorToken.textOnBrand
        case .destructive: return PTTokens.ColorToken.error
        case .secondary, .cancel: return PTTokens.ColorToken.textPrimary
        }
    }

    @ViewBuilder private var background: some View {
        if role == .primary {
            RoundedRectangle(cornerRadius: PTTokens.Radius.m).fill(PTTokens.ColorToken.goldOrangeGradient)
        } else {
            RoundedRectangle(cornerRadius: PTTokens.Radius.m).fill(Color.clear)
        }
    }

    @ViewBuilder private var border: some View {
        switch role {
        case .primary:
            EmptyView()
        case .destructive:
            RoundedRectangle(cornerRadius: PTTokens.Radius.m).stroke(PTTokens.ColorToken.error.opacity(0.45), lineWidth: 1)
        case .secondary, .cancel:
            RoundedRectangle(cornerRadius: PTTokens.Radius.m).stroke(PTTokens.ColorToken.borderStrong, lineWidth: 1)
        }
    }
}

/// Renders a PresentationButton; `onTap` is supplied by the host.
struct PTPresentationButtonView: View {
    let button: PresentationButton
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) { Text(button.title) }
            .buttonStyle(PTButtonStyle(role: button.role))
            .accessibilityLabel(button.accessibilityLabel ?? button.title)
    }
}

/// Side by side; stacked at accessibility text sizes.
private struct PTButtonRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ViewBuilder let content: () -> Content

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: PTTokens.Spacing.s, content: content)
        } else {
            HStack(spacing: PTTokens.Spacing.s, content: content)
        }
    }
}

private struct PTDismissButton: View {
    var label: String = "Dismiss"
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(PTTokens.Typography.footnote.font.weight(.bold))
                .foregroundColor(PTTokens.ColorToken.textSecondary)
                .frame(width: PTTokens.Size.minTouchTarget, height: PTTokens.Size.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: Toast (concept 6)

struct PTToastView: View {
    let model: ToastModel
    var onDismiss: () -> Void = {}
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: dynamicTypeSize.isAccessibilitySize ? PTTokens.Radius.l : PTTokens.Radius.pill)
        HStack(spacing: 10) {
            Image(systemName: model.tone.systemImage)
                .font(PTTokens.Typography.body.font)
                .foregroundColor(model.tone.color)
                .accessibilityHidden(true)
            Text(model.message)
                .font(PTTokens.Typography.subheadline.font)
                .foregroundColor(PTTokens.ColorToken.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, PTTokens.Spacing.l)
        .frame(minHeight: PTTokens.Size.minTouchTarget)
        .background(shape.fill(PTTokens.ColorToken.surface2))
        .overlay(shape.stroke(model.tone.borderColor, lineWidth: 1))
        .shadow(color: PTTokens.Elevation.e2.color, radius: PTTokens.Elevation.e2.radius, y: PTTokens.Elevation.e2.y)
        .frame(maxWidth: PTTokens.Size.iPadMaxContentWidth)
        .contentShape(shape)
        .onTapGesture(perform: onDismiss)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PresentationContent.toast(model).announcement)
        .accessibilityAction(named: "Dismiss", onDismiss)
    }
}

// MARK: Banner

struct PTBannerView: View {
    let model: BannerModel
    var onAction: (PresentationButton) -> Void = { _ in }
    var onDismiss: () -> Void = {}

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PTTokens.Radius.l)
        VStack(alignment: .leading, spacing: PTTokens.Spacing.s) {
            HStack(alignment: .top, spacing: PTTokens.Spacing.m) {
                Image(systemName: model.tone.systemImage)
                    .font(PTTokens.Typography.headline.font)
                    .foregroundColor(model.tone.color)
                    .padding(.top, PTTokens.Spacing.m)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: PTTokens.Spacing.xs) {
                    Text(model.title)
                        .font(PTTokens.Typography.headline.font)
                        .foregroundColor(PTTokens.ColorToken.textPrimary)
                    if let message = model.message {
                        Text(message)
                            .font(PTTokens.Typography.subheadline.font)
                            .foregroundColor(PTTokens.ColorToken.textSecondary)
                    }
                }
                .padding(.top, PTTokens.Spacing.m)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(PresentationContent.banner(model).announcement)
                Spacer(minLength: 0)
                PTDismissButton(action: onDismiss)
            }
            if let action = model.action {
                PTPresentationButtonView(button: action) { onAction(action) }
            }
        }
        .padding(.leading, PTTokens.Spacing.l)
        .padding([.trailing, .bottom], PTTokens.Spacing.s)
        .background(shape.fill(PTTokens.ColorToken.surface2))
        .overlay(shape.stroke(model.tone.borderColor, lineWidth: 1))
        .shadow(color: PTTokens.Elevation.e2.color, radius: PTTokens.Elevation.e2.radius, y: PTTokens.Elevation.e2.y)
        .frame(maxWidth: PTTokens.Size.iPadMaxContentWidth)
        .accessibilityElement(children: .contain)
    }
}

// MARK: Action card (concepts 1 and 2)

/// Countdown ring around an avatar (concept 1). Updates in 1 s steps.
struct PTExpiryRing<Content: View>: View {
    let expiry: ActionCardModel.Expiry
    var diameter: CGFloat = 84
    @ViewBuilder let content: () -> Content

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let total = max(1, expiry.expiresAt.timeIntervalSince(expiry.startsAt))
            let left = max(0, expiry.expiresAt.timeIntervalSince(context.date))
            ZStack {
                Circle().stroke(PTTokens.ColorToken.borderSubtle, lineWidth: 4)
                Circle()
                    .trim(from: 0, to: CGFloat(left / total))
                    .stroke(PTTokens.ColorToken.gold, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                content()
                Text(Self.format(left))
                    .font(PTTokens.Typography.caption2.font.monospacedDigit())
                    .foregroundColor(PTTokens.ColorToken.gold)
                    .padding(.horizontal, PTTokens.Spacing.s)
                    .padding(.vertical, PTTokens.Spacing.xxs)
                    .background(Capsule().fill(PTTokens.ColorToken.backgroundBase))
                    .overlay(Capsule().stroke(PTTokens.ColorToken.borderBrand, lineWidth: 1))
                    .offset(y: diameter / 2)
            }
            .frame(width: diameter, height: diameter)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Expires in \(Self.spoken(left))")
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    static func spoken(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.up))
        let m = s / 60, r = s % 60
        if m == 0 { return "\(r) seconds" }
        return r == 0 ? "\(m) minutes" : "\(m) minutes \(r) seconds"
    }
}

struct PTActionCardView: View {
    let model: ActionCardModel
    var onAction: (PresentationButton) -> Void = { _ in }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: PTTokens.Radius.l)
        VStack(alignment: .leading, spacing: PTTokens.Spacing.l) {
            HStack(alignment: .top, spacing: PTTokens.Spacing.xs) {
                header
                if let dismiss = model.dismiss {
                    Spacer(minLength: 0)
                    PTDismissButton(label: dismiss.accessibilityLabel ?? dismiss.title) { onAction(dismiss) }
                        .padding(.top, -PTTokens.Spacing.s)
                        .padding(.trailing, -PTTokens.Spacing.s)
                }
            }
            PTButtonRow {
                if let secondary = model.secondary {
                    PTPresentationButtonView(button: secondary) { onAction(secondary) }
                }
                PTPresentationButtonView(button: model.primary) { onAction(model.primary) }
            }
        }
        .padding(PTTokens.Spacing.l)
        .background(shape.fill(PTTokens.ColorToken.surface2))
        .overlay(shape.strokeBorder(PTTokens.ColorToken.goldOrangeGradient, lineWidth: 2))
        .shadow(color: PTTokens.Elevation.glowGold.color, radius: PTTokens.Elevation.glowGold.radius, y: PTTokens.Elevation.glowGold.y)
        .frame(maxWidth: PTTokens.Size.iPadMaxContentWidth)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { if let dismiss = model.dismiss { onAction(dismiss) } }
    }

    @ViewBuilder private var header: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: PTTokens.Spacing.m))
            : AnyLayout(HStackLayout(alignment: .center, spacing: PTTokens.Spacing.l))
        layout {
            if model.showsAvatar { avatar }
            VStack(alignment: .leading, spacing: PTTokens.Spacing.xs) {
                if let eyebrow = model.eyebrow {
                    PTTokens.Typography.caption2.apply(Text(eyebrow.uppercased()))
                        .foregroundColor(PTTokens.ColorToken.gold)
                }
                HStack(alignment: .firstTextBaseline, spacing: PTTokens.Spacing.xs) {
                    if let tone = model.tone {
                        Image(systemName: tone.systemImage).foregroundColor(tone.color)
                    }
                    Text(model.title)
                        .font(PTTokens.Typography.title3.font)
                        .foregroundColor(PTTokens.ColorToken.textPrimary)
                }
                if let subtitle = model.subtitle {
                    Text(subtitle)
                        .font(PTTokens.Typography.footnote.font)
                        .foregroundColor(PTTokens.ColorToken.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PresentationContent.actionCard(model).announcement)
    }

    @ViewBuilder private var avatar: some View {
        if let expiry = model.expiry {
            PTExpiryRing(expiry: expiry) { AvatarView(id: model.avatarID, size: .l) }
                .padding(.bottom, PTTokens.Spacing.s)
        } else {
            AvatarView(id: model.avatarID, size: .m)
        }
    }
}

// MARK: Modal / confirm (concept 8)

struct PTModalView: View {
    let model: ModalModel
    var onAction: (PresentationButton) -> Void = { _ in }
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        ZStack {
            PTTokens.ColorToken.scrim
                .ignoresSafeArea()
                .onTapGesture { onAction(model.cancel) }
                .accessibilityHidden(true)
            VStack(spacing: PTTokens.Spacing.m) {
                Text(model.title)
                    .font(PTTokens.Typography.title2.font)
                    .foregroundColor(PTTokens.ColorToken.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
                if let message = model.message {
                    Text(message)
                        .font(PTTokens.Typography.body.font)
                        .foregroundColor(PTTokens.ColorToken.textSecondary)
                }
                PTButtonRow {
                    if model.showsCancel {
                        PTPresentationButtonView(button: model.cancel) { onAction(model.cancel) }
                    }
                    PTPresentationButtonView(button: model.confirm) { onAction(model.confirm) }
                }
                .padding(.top, PTTokens.Spacing.s)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(PTTokens.Spacing.xl)
            .background(RoundedRectangle(cornerRadius: PTTokens.Radius.xl).fill(PTTokens.ColorToken.surface2))
            .shadow(color: PTTokens.Elevation.e2.color, radius: PTTokens.Elevation.e2.radius, y: PTTokens.Elevation.e2.y)
            .frame(maxWidth: 360)
            .padding(.horizontal, PTTokens.Spacing.m)
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { onAction(model.cancel) }
        }
        .onAppear { titleFocused = true }
    }
}

// MARK: Celebration (concept 3)

struct PTCelebrationView: View {
    let model: CelebrationModel
    var onDismiss: () -> Void = {}
    @AccessibilityFocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.effectsLevel) private var effects
    @State private var counted: Double?
    @State private var artShown = false

    private var animates: Bool { effects.animatesFeedback && !reduceMotion }

    var body: some View {
        ZStack {
            // Own tap: the stack's gesture ends at the safe area, the dimming does not.
            PTTokens.ColorToken.scrim.ignoresSafeArea().accessibilityHidden(true)
                .onTapGesture { if model.dismissOnTap { onDismiss() } }
            // Scrolls only when the largest text sizes do not fit the screen.
            ViewThatFits(in: .vertical) {
                card
                ScrollView(showsIndicators: false) { card }
            }
            if model.particles, animates { PTCelebrationBurst() }
        }
        .contentShape(Rectangle())
        .onTapGesture { if model.dismissOnTap { onDismiss() } }
        .onAppear {
            focused = true
            guard animates else { return }
            withAnimation(PTTokens.Motion.animation(PTTokens.Motion.celebrate, reduceMotion: false)) { artShown = true }
            if let range = model.countUp {
                counted = Double(range.lowerBound)
                withAnimation(.easeOut(duration: 0.9).delay(0.15)) { counted = Double(range.upperBound) }
            }
        }
    }

    private var card: some View {
        VStack(spacing: PTTokens.Spacing.m) {
            art.scaleEffect(artShown || !animates ? 1 : 0.6)
            VStack(spacing: PTTokens.Spacing.xs) {
                if let eyebrow = model.eyebrow {
                    PTTokens.Typography.caption2.apply(Text(eyebrow.uppercased()))
                        .foregroundColor(PTTokens.ColorToken.gold)
                }
                Text(model.title)
                    .font(PTTokens.Typography.title2.font)
                    .foregroundColor(PTTokens.ColorToken.textPrimary)
                if let value = model.value {
                    Group {
                        if let counted { PTCountingText(value: counted) } else { Text(value) }
                    }
                    .font(PTTokens.Typography.display.font.monospacedDigit())
                    .foregroundStyle(PTTokens.ColorToken.goldOrangeGradient)
                    .minimumScaleFactor(0.5)
                    .lineLimit(1)
                }
                if let highlight = model.highlight {
                    Label(highlight, systemImage: "arrow.up.circle.fill")
                        .font(PTTokens.Typography.headline.font)
                        .foregroundColor(PTTokens.ColorToken.success)
                }
                if let detail = model.detail {
                    Text(detail)
                        .font(PTTokens.Typography.body.font)
                        .foregroundColor(PTTokens.ColorToken.textSecondary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(PresentationContent.celebration(model).announcement)
            .accessibilityFocused($focused)
            Button(model.dismissTitle, action: onDismiss)
                .buttonStyle(PTButtonStyle(role: .primary))
                .accessibilityIdentifier("celebration.dismiss")
        }
        .padding(PTTokens.Spacing.xl)
        .background(RoundedRectangle(cornerRadius: PTTokens.Radius.xl).fill(PTTokens.ColorToken.surface2))
        .overlay(RoundedRectangle(cornerRadius: PTTokens.Radius.xl).stroke(PTTokens.ColorToken.borderBrand, lineWidth: 1))
        .shadow(color: PTTokens.Elevation.glowGold.color, radius: PTTokens.Elevation.glowGold.radius, y: PTTokens.Elevation.glowGold.y)
        .frame(maxWidth: PTTokens.Size.iPadMaxContentWidth)
        .padding(.horizontal, PTTokens.Spacing.l)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, onDismiss)
    }

    @ViewBuilder private var art: some View {
        // Decoded only when this view exists, i.e. never while protected.
        // B3: manifest art only when approved (ArtResolver); other bundle images as before.
        if let name = model.artImageName,
           ArtCatalog.entry(rawID: name) == nil ? UIImage(named: name) != nil : ArtResolver.imageName(rawID: name) != nil {
            Image(name)
                .resizable()
                .scaledToFit()
                .frame(width: PTTokens.Size.avatarXL, height: PTTokens.Size.avatarXL)
                .accessibilityHidden(true)
        } else if let symbol = model.systemImage {
            Image(systemName: symbol)
                .font(.system(size: 56, weight: .bold))
                .foregroundStyle(PTTokens.ColorToken.goldOrangeGradient)
                .frame(width: PTTokens.Size.avatarXL, height: PTTokens.Size.avatarXL)
                .accessibilityHidden(true)
        }
    }
}

/// Whole number that counts while its value animates.
private struct PTCountingText: View, Animatable {
    var value: Double
    var animatableData: Double {
        get { value }
        set { value = newValue }
    }
    var body: some View { Text(Int(value.rounded()).formatted()) }
}

/// One burst of confetti and stars (about 1.8 s), then nothing is drawn or
/// scheduled. Never interactive, hidden from VoiceOver.
private struct PTCelebrationBurst: View {
    private static let duration: TimeInterval = 1.8
    private static let colors: [Color] = [PTTokens.ColorToken.gold, PTTokens.ColorToken.orange, .white,
                                          PTTokens.ColorToken.info, PTTokens.ColorToken.success]
    @State private var start = Date()
    @State private var finished = false

    var body: some View {
        Group {
            if !finished {
                TimelineView(.animation) { timeline in
                    Canvas { context, size in
                        Self.draw(in: &context, size: size, time: timeline.date.timeIntervalSince(start))
                    }
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            try? await Task.sleep(nanoseconds: UInt64(Self.duration * 1_000_000_000))
            finished = true
        }
    }

    private static func draw(in context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        guard time >= 0, time < duration else { return }
        let origin = CGPoint(x: size.width / 2, y: size.height * 0.34)
        context.opacity = min(1, (duration - time) / 0.6)
        for index in 0..<44 {
            // Fixed pseudo-random spread: the same burst every time, no allocation per frame.
            let spread = Double((index * 73) % 97) / 97
            let angle = Double(index) / 44 * 2 * .pi + spread * 0.5
            let speed = 130 + 210 * Double((index * 41) % 53) / 53
            let travel = 1 - exp(-2.2 * time)
            let x = origin.x + cos(angle) * speed * travel
            let y = origin.y + sin(angle) * speed * travel + 110 * time * time
            let side = 5 + 5 * spread
            var piece = context
            piece.translateBy(x: x, y: y)
            piece.rotate(by: .radians(angle + time * (2 + 4 * spread)))
            let rect = CGRect(x: -side / 2, y: -side / 4, width: side, height: index % 3 == 0 ? side : side / 2)
            piece.fill(index % 3 == 0 ? Path(ellipseIn: rect) : Path(rect), with: .color(colors[index % colors.count]))
        }
    }
}

// MARK: Inline error (concept 7) — used in place, not through the center

struct PTInlineError: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(PTTokens.Typography.footnote.font)
                .accessibilityHidden(true)
            Text(message)
                .font(PTTokens.Typography.footnote.font)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundColor(PTTokens.ColorToken.error)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Error: \(message)")
    }
}

/// List-level failure with Retry: distinguishes "failed" from "empty".
struct PTInlineErrorCard: View {
    let message: String
    var retryTitle: String = "Retry"
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: PTTokens.Spacing.m) {
            PTInlineError(message: message)
            Button(retryTitle, action: onRetry)
                .buttonStyle(PTButtonStyle(role: .secondary))
        }
        .padding(PTTokens.Spacing.l)
        .background(RoundedRectangle(cornerRadius: PTTokens.Radius.l).fill(PTTokens.ColorToken.surface1))
        .overlay(RoundedRectangle(cornerRadius: PTTokens.Radius.l).stroke(PTTokens.ColorToken.borderSubtle, lineWidth: 1))
        .frame(maxWidth: PTTokens.Size.iPadMaxContentWidth)
        .accessibilityElement(children: .contain)
    }
}

// MARK: Pending / "Verifying…" (concept 4) — inline, never blocking

struct PTPendingInline: View {
    var title: String = "Verifying reward…"
    var detail: String? = "You can keep playing"
    var accessibilityText: String = "Verifying reward"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: PTTokens.Spacing.m) {
            spinner.frame(width: 18, height: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: PTTokens.Spacing.xxs) {
                Text(title)
                    .font(PTTokens.Typography.headline.font)
                    .foregroundColor(PTTokens.ColorToken.textPrimary)
                if let detail {
                    Text(detail)
                        .font(PTTokens.Typography.footnote.font)
                        .foregroundColor(PTTokens.ColorToken.textTertiary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(PTTokens.Spacing.m)
        .frame(minHeight: 56)
        .background(RoundedRectangle(cornerRadius: PTTokens.Radius.m).fill(PTTokens.ColorToken.surface1))
        .overlay(RoundedRectangle(cornerRadius: PTTokens.Radius.m).stroke(PTTokens.ColorToken.borderSubtle, lineWidth: 1))
        .frame(maxWidth: PTTokens.Size.iPadMaxContentWidth)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
    }

    @ViewBuilder private var spinner: some View {
        if reduceMotion {
            // Static arc instead of a spinning indicator.
            Circle()
                .trim(from: 0, to: 0.5)
                .stroke(PTTokens.ColorToken.gold, style: StrokeStyle(lineWidth: 2, lineCap: .round))
        } else {
            ProgressView().tint(PTTokens.ColorToken.gold)
        }
    }
}
