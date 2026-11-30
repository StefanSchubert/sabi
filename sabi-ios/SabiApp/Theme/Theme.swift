import SwiftUI

/// Sabi's visual identity — the "Aquamarin" design.
///
/// Single source of truth for the app palette. Every color is chosen for
/// WCAG 2.1 AA contrast against its intended surface:
/// - `primary` (deep aquamarine #0F766E): white text on it is 5.5:1 — used
///   for filled surfaces (badges, prominent buttons) in BOTH color schemes,
///   and as the app-wide tint (buttons, toggles, selections).
/// - `accent` (bright aquamarine #5EEAD4): decorative highlight on dark
///   surfaces only — never carries text.
/// - `backgroundSubtle` (pale aquamarine #F0FDFA): quiet section backgrounds
///   in light mode.
/// - `danger` / `warning`: semantic attention colors, dark enough for white
///   text (5.9:1 / 5.0:1).
enum Theme {

    /// Deep aquamarine — filled surfaces + the app-wide tint.
    static let primary = Color(red: 15/255, green: 118/255, blue: 110/255)

    /// Bright aquamarine — decorative accent on dark surfaces.
    static let accent = Color(red: 94/255, green: 234/255, blue: 212/255)

    /// Pale aquamarine — subtle section backgrounds (light mode).
    static let backgroundSubtle = Color(red: 240/255, green: 253/255, blue: 250/255)

    /// Danger (open conflicts, destructive actions) — white text 5.9:1.
    static let danger = Color(red: 185/255, green: 28/255, blue: 28/255)

    /// Warning (pending attention, non-blocking) — white text 5.0:1.
    static let warning = Color(red: 180/255, green: 83/255, blue: 9/255)
}
