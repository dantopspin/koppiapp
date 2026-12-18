# Splash screen reference (saved for later — NOT in the app yet)

Jasmine likes this splash. Source: "ASplashScreen" sample (Balaji Venkatesh, Oct 2026). Waiting for Koppi's app icon.

## What it does
1. Native launch screen (Info.plist `UILaunchScreen`: colour `LaunchColor` + image `LaunchIcon`) shows instantly.
2. A SwiftUI full-screen cover (`LaunchScreen.swift`) draws the same logo on the same colour, so there is no visible jump.
3. Logo-only mode: logo bounces down (80%), then scales up huge and acts as a hole in a coloured sheet, so the app is revealed through the logo; cover dismisses.
4. Onboarding mode: logo shrinks into a rounded square, onboarding slides up under it. Koppi would only want mode 3 (no onboarding sheet here: Koppi has its own setup).

## To use it in Koppi
- Needs: logo as PNG @1x/2x/3x in a `LaunchIcon` image set (the sample's is 105/210/315 px, logo only, transparent), a `LaunchColor` colour set, and the two `UILaunchScreen` keys (see `Info-launch-keys.plist`).
- Use `.launchScreen(config:showOnBoarding:false) { EmptyView() }` on the root view. Config: `tint` (the colour), `initialDelay` 0.45 s.
- Total time: about 0.45 + 0.4 + 0.6 s (~1.5 s) every cold launch. Decide if that's OK, or shorten.

## Review — things to fix before using
- The sample targets iOS 27 and uses `@ContentBuilder`, which isn't defined in the sample files. Koppi is iOS 18+: swap to `@ViewBuilder` and check each modifier compiles (e.g. `.animation(.none) { }`, `visualEffect`, `geometryGroup` need iOS 17/18+, ok).
- Logo must be centered and transparent; the colour behind it must equal `LaunchColor` exactly (use Koppi violet or white per the final icon), or a flash appears.
- Dark mode: give `LaunchColor` a dark variant.
- Reduce Motion: skip the zoom (not handled in the sample).
- Sample's `AppIcon.icon` (Icon Composer file) and the SVG are the sample's own; do not copy.
- Never show it while a cold-launch is slow for other reasons; splash should not hide real loading.
