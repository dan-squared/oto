//
//  OtoControls.swift
//  Oto
//
//  Small semantic adapters around native macOS controls. Use system button,
//  toggle, menu, and segmented picker styles so sizing and interaction stay
//  consistent with macOS, including Liquid Glass on supported systems.
//

import SwiftUI

/// A native bordered action button. The system supplies its appearance and
/// interaction states; destructive actions retain their red tint.
/// `large` steps the system control size up to `.large` (28 pt tall, measured
/// on macOS 27): the catcher footer asks for "a little bigger, not too big",
/// and that is the only native step.
struct OtoPill: View {
    let title: String
    var filled = false
    var tint: Color = OtoPalette.ink
    var large = false
    let action: () -> Void

    init(_ title: String, filled: Bool = false, tint: Color = OtoPalette.ink, large: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.filled = filled
        self.tint = tint
        self.large = large
        self.action = action
    }

    var body: some View {
        Group {
            if filled {
                Button(title, action: action).buttonStyle(.borderedProminent)
            } else {
                Button(title, action: action).buttonStyle(.bordered)
            }
        }
        .controlSize(large ? .large : .small)
        .tint(tint)
    }
}

/// Segmented picker for mutually exclusive options.
struct OtoSegmented<Option: Hashable>: View {
    let options: [(Option, String)]
    @Binding var selection: Option
    /// Per-segment width. Nil keeps the full-width track used by section-wide
    /// choosers (Auto Cleanup); a value makes the track hug its content so a
    /// settings row can put its label left and the control right.
    var segmentWidth: CGFloat? = nil
    var accessibilityLabel: String = "Options"

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, item in
                Button {
                    selection = item.0
                } label: {
                    Text(item.1)
                        .font(.system(size: 13, weight: .medium, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selection == item.0 || hoveredOption == item.0 ? Color.primary : Color.secondary)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hoveredOption)
                .frame(width: segmentWidth)
                .frame(maxWidth: segmentWidth == nil ? .infinity : nil)
                .onHover { hovering in
                    if hovering {
                        hoveredOption = item.0
                    } else if hoveredOption == item.0 {
                        hoveredOption = nil
                    }
                }
                .accessibilityAddTraits(selection == item.0 ? [.isSelected] : [])
            }
        }
        .background(alignment: .leading) {
            GeometryReader { geometry in
                let segmentW = geometry.size.width / CGFloat(max(options.count, 1))
                let rawOffset = segmentW * CGFloat(selectedIndex)
                Capsule()
                    .fill(colorScheme == .dark ? Color.white.opacity(0.15) : Color.white.opacity(0.94))
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0 : 0.10), radius: 2, y: 1)
                    .frame(width: segmentW)
                    .offset(x: rawOffset)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: selection)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .padding(3)
        .background {
            if !reduceTransparency {
                Color.clear.glassEffect(.regular, in: .capsule)
            } else {
                Capsule().fill(Color(NSColor.controlBackgroundColor))
            }
        }
        .overlay {
            // Hairline track: on a light card the glass capsule and the white
            // selection pill need an edge to read as one control (reference:
            // the grouped-settings segmented row). Strengthened under Increase Contrast.
            Capsule().strokeBorder(
                Color.primary.opacity(colorSchemeContrast == .increased ? 0.28 : 0.10),
                lineWidth: colorSchemeContrast == .increased ? 1.0 : 0.7
            )
        }
        .frame(maxWidth: segmentWidth == nil ? .infinity : nil)
        .opacity(isEnabled ? 1 : 0.48)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .onMoveCommand { direction in
            let step: Int
            switch direction {
            case .left: step = layoutDirection == .rightToLeft ? 1 : -1
            case .right: step = layoutDirection == .rightToLeft ? -1 : 1
            default: return
            }
            let nextIndex = min(max(0, selectedIndex + step), options.count - 1)
            guard options.indices.contains(nextIndex) else { return }
            selection = options[nextIndex].0
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isEnabled) private var isEnabled
    @State private var hoveredOption: Option?
    private var selectedIndex: Int { options.firstIndex { $0.0 == selection } ?? 0 }
}

/// A compact keycap in the quiet filled well used by Firstlight's recorder.
struct OtoKey: View {
    let text: String
    var compact = false
    var dimmed = false

    var body: some View {
        Text(text)
            .font(.system(size: compact ? 10 : 11, weight: .medium, design: .rounded))
            .foregroundStyle(dimmed ? Color.secondary : Color.primary)
            .padding(.horizontal, compact ? 6 : 7)
            .padding(.vertical, compact ? 3 : 4)
            .background {
                RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                    .fill(Color.primary.opacity(dimmed ? 0.035 : 0.07))
            }
            .overlay {
                RoundedRectangle(cornerRadius: compact ? 5 : 6, style: .continuous)
                    .strokeBorder(Color.primary.opacity(dimmed ? 0.08 : 0.12), lineWidth: 0.7)
            }
            .frame(minWidth: compact ? 22 : 30, minHeight: compact ? 22 : 26)
    }
}

/// The recorder's answer painted on the popover glass: a wash from the top
/// edge that fades to clear. Red while a combination is refused, green in the
/// moment one lands. Never a border box — the tint is the surface, as in the
/// Firstlight recorder.
struct OtoRecorderGlow: View {
    enum Tone {
        case refused
        case accepted

        var color: Color {
            switch self {
            case .refused: .red
            case .accepted: .green
            }
        }

        /// Strength at the top edge. The refusal can sit heavier than the
        /// green, which only has the moment before the popover closes.
        var strength: Double {
            switch self {
            case .refused: 0.32
            case .accepted: 0.30
            }
        }
    }

    var tone: Tone?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let color = tone?.color ?? .red
        let strength = tone?.strength ?? 0
        LinearGradient(
            colors: [color.opacity(strength), color.opacity(0)],
            startPoint: .top,
            endPoint: .bottom
        )
        .opacity(tone == nil ? 0 : 1)
        .animation(
            reduceMotion ? nil : .easeOut(duration: tone == nil ? 0.38 : (tone == .accepted ? 0.1 : 0.12)),
            value: tone
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The shortcut's face: one capsule holding the glyphs, the way macOS draws a
/// key combination. No box per key and no clear button — a shortcut is one
/// value, and Delete inside the recorder is how it is cleared. The glass and
/// the red/green glow belong to the recorder popover, never to this face.
struct OtoShortcutPill: View {
    let chips: [String]
    var placeholder: String?
    var isRecording = false
    /// Hover or active: the capsule brightens instead of growing a border.
    var lit = false
    /// This row's recorder is open. A hairline stroke says "this is the one
    /// being edited" while the popover is up.
    var active = false
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 4 : 6) {
            if isRecording {
                Text("…and a key")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if chips.isEmpty {
                if let placeholder {
                    Text(placeholder)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            } else {
                ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                    Text(chip)
                        .font(.system(size: compact ? 11 : 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, compact ? 8 : 12)
        .frame(height: compact ? 20 : 26)
        .background {
            Capsule().fill(Color.primary.opacity(lit ? 0.11 : 0.065))
        }
        .overlay {
            Capsule().strokeBorder(
                Color.primary.opacity(active ? 0.34 : 0),
                lineWidth: 1
            )
        }
        .contentShape(Capsule())
    }
}

/// Press physics for the shortcut face: the capsule grows the same hairline
/// stroke while the mouse is down, so a click reads as "this is the control I
/// am editing" before the recorder appears. Hover still only brightens.
/// Drops `.scaleEffect` completely under Reduce Motion.
struct OtoShortcutPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ShortcutPressBody(configuration: configuration)
    }

    private struct ShortcutPressBody: View {
        let configuration: Configuration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .overlay {
                    Capsule().strokeBorder(
                        Color.primary.opacity(configuration.isPressed ? 0.34 : 0),
                        lineWidth: 1
                    )
                }
                .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.985 : 1))
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.12),
                    value: configuration.isPressed
                )
        }
    }
}

/// The compact shortcut face shared by Dictation and Intelligence rows: the
/// capsule above, made pressable. The recorder rides a popover on the row.
struct OtoShortcutField: View {
    let chips: [String]
    var isRecording = false
    var active = false
    var placeholder = "Record Shortcut"
    var recordLabel = "Record shortcut"
    let onRecord: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: onRecord) {
            OtoShortcutPill(
                chips: chips,
                placeholder: placeholder,
                isRecording: isRecording,
                lit: hovering,
                active: active
            )
        }
        .buttonStyle(OtoShortcutPress())
        .accessibilityLabel(isRecording ? "Recording shortcut" : recordLabel)
        .accessibilityAddTraits(active ? [.isSelected] : [])
        .onHover { hovering = $0 }
        .opacity(isEnabled ? 1 : 0.5)
    }
}

/// Press physics for every plain button: a small spring squish on click
/// that reads as bounce, never a resize on hover. A `ButtonStyle` — not a
/// DragGesture modifier — so `configuration.isPressed` is the documented
/// press signal and it also fires for keyboard activation, which a drag
/// gesture misses. Reduce Motion drops the scale completely.
struct OtoBounce: ButtonStyle {
    /// Squish depth. Below ~0.94 the label reads as broken, above ~0.98 it
    /// reads as nothing; 0.96 is the band that reads as bounce.
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        BounceBody(configuration: configuration, scale: scale)
    }

    private struct BounceBody: View {
        let configuration: Configuration
        let scale: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? scale : 1))
                .animation(
                    reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.55),
                    value: configuration.isPressed
                )
        }
    }
}

/// A status readout: colored dot + short label. Dots, never banners —
/// green means go, amber means act, gray means waiting.
struct OtoStatus: View {
    enum Tone {
        case ok
        case warn
        case idle

        var color: Color {
            switch self {
            case .ok: OtoPalette.safe
            case .warn: OtoPalette.unsafe
            case .idle: OtoPalette.faint
            }
        }
    }

    let text: String
    let tone: Tone
    /// Fill override for surfaces that are not a settings card (the
    /// onboarding stage). Defaults to the quiet well.
    var fill: Color = OtoPalette.wash

    var body: some View {
        OtoStatusFace(text: text, tone: tone, fill: fill)
    }
}

/// The pill's face: dot + label on a capsule. Shared by the readout and its
/// actionable twin so the two can never drift apart.
struct OtoStatusFace: View {
    let text: String
    let tone: OtoStatus.Tone
    var fill: Color = OtoPalette.wash

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(tone.color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(OtoPalette.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(fill, in: Capsule())
        .contentShape(Capsule())
    }
}

/// The same pill, made pressable. One control per row: when a state has a
/// remedy, the state *is* the button — "Not allowed" opens the pane that can
/// undo it, "Allow" asks, "Not prepared" downloads. No second button sits
/// under it, and no state is ever a dead end.
///
/// Hover is the only affordance added: no chevron, no underline, no size
/// change — the label already says what the state is, and `.help` says where
/// the press goes.
struct OtoStatusAction: View {
    let text: String
    let tone: OtoStatus.Tone
    /// Where the press goes, for the tooltip and VoiceOver.
    var help: String?
    /// Work in flight: the face reads "Preparing…" and the press is inert.
    var busy = false
    var fill: Color = OtoPalette.wash
    var hoverFill: Color = OtoPalette.hover
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            OtoStatusFace(
                text: busy && text.isEmpty ? "Preparing…" : text,
                tone: tone,
                fill: hovering && !busy ? hoverFill : fill
            )
        }
        .buttonStyle(OtoBounce())
        .onHover { hovering = $0 }
        .disabled(busy)
        .opacity(isEnabled ? 1 : 0.55)
        .help(help ?? text)
        .accessibilityHint(help ?? "")
    }
}

/// Inline circular download progress capsule with a cancel control.
/// Matches `OtoStatusFace`'s capsule styling so transitioning between
/// "Not prepared", active download, and "Ready" keeps the row steady.
struct OtoProgressStatus: View {
    let progress: Double?
    var fill: Color = OtoPalette.wash
    let onCancel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hoveringCancel = false

    var body: some View {
        HStack(spacing: 6) {
            if let progress, progress > 0 {
                let clamped = min(1, max(0.02, progress))
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.14), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: clamped)
                        .stroke(
                            Color.accentColor,
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: clamped)
                }
                .frame(width: 14, height: 14)

                Text("\(Int((min(1, progress) * 100).rounded()))%")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(OtoPalette.ink)
                    .lineLimit(1)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 14, height: 14)

                Text("Preparing…")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(OtoPalette.ink)
                    .lineLimit(1)
            }

            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(hoveringCancel ? .primary : .secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { hoveringCancel = $0 }
            .help("Cancel download")
            .accessibilityLabel("Cancel download")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(fill, in: Capsule())
        .contentShape(Capsule())
    }
}
