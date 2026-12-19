//
//  CatcherPalette.swift
//  Oto
//
//  Catcher remake v4: ONE adaptive palette for the recovery card.
//  Explicit per-scheme values (pinned by tests, never eyeballed
//  per-mode). Dark preserves the reference near-black card; light is
//  its system-card equivalent. Kills the hardcoded dark fill. Shared
//  with the future scratchpad if users demand it (v4 §8).
//

import AppKit
import SwiftUI

/// Adaptive card palette. Pure value (unit-tested dark≠light); views
/// render exclusively through `card`/`transcript`/`dim` — the
/// hardcoded-fill grep-gate proves no stray colors.
struct CatcherPalette: Equatable, Sendable {
    var cardRed: Double
    var cardGreen: Double
    var cardBlue: Double
    var textOpacity: Double
    var dimOpacity: Double
    var shadowOpacity: Double
    /// Transcript/✕ hue follows the scheme (white on dark, black on light).
    var lightText: Bool
    /// Copy button fill: system gray on dark, solid black on light.
    var copyRed: Double
    var copyGreen: Double
    var copyBlue: Double
    var copyOpacity: Double

    static let dark = CatcherPalette(
        cardRed: 0.055, cardGreen: 0.055, cardBlue: 0.065,
        textOpacity: 0.9, dimOpacity: 0.6, shadowOpacity: 0.5,
        lightText: true,
        copyRed: 0.5, copyGreen: 0.5, copyBlue: 0.5, copyOpacity: 0.35
    )
    static let light = CatcherPalette(
        cardRed: 1.0, cardGreen: 1.0, cardBlue: 1.0,
        textOpacity: 0.85, dimOpacity: 0.55, shadowOpacity: 0.25,
        lightText: false,
        copyRed: 0.0, copyGreen: 0.0, copyBlue: 0.0, copyOpacity: 1.0
    )

    static func current(_ scheme: ColorScheme) -> CatcherPalette {
        scheme == .dark ? .dark : .light
    }

    /// AppKit bridge for the layer that paints the card fill *under* the
    /// SwiftUI content (CatcherSurfaceView). SwiftUI's scheme comes from the
    /// hosting view's environment; the surface has no environment, so it
    /// reads the effective appearance instead. Same two values, one source.
    static func current(_ appearance: NSAppearance) -> CatcherPalette {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }
}

extension CatcherPalette {
    /// Card fill as a layer colour (morph surface). Straight sRGB from the
    /// same components `card` uses — never a second hex.
    var cardColor: CGColor {
        CGColor(srgbRed: cardRed, green: cardGreen, blue: cardBlue, alpha: 1)
    }
}

extension CatcherPalette {
    var card: Color { Color(red: cardRed, green: cardGreen, blue: cardBlue) }
    var ink: Color { lightText ? .white : .black }
    var transcript: Color { ink.opacity(textOpacity) }
    var dim: Color { ink.opacity(dimOpacity) }
    var copyBackground: Color {
        Color(red: copyRed, green: copyGreen, blue: copyBlue).opacity(copyOpacity)
    }
    /// High-contrast foreground for the prominent Copy button: crisp white
    /// against both dark smoked gray (~11.5:1) and light solid black (21:1).
    var copyForeground: Color { .white }
}
