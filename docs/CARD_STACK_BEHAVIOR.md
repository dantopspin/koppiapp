# Card stack behavior migration

Source: money-app-ios at 1e720fd2caf166ceca26281f30bf1ce6013cd5fd. Only behavior is migrated. No original card views, card faces, palette, gradient, material, shadow, corner radius, typography rules, spacing system, or global animation tokens.

- CardStackPhysics: direction arbitration, momentum projection targets, dismiss progress, flip snapping, reversal and reveal/fade curves.
- StackDeckGeometry / CardStackLayout: fan-out, compression, stack order, depth and interpolation. Caller supplies card dimensions, peek, aggregate gap, panel gap, tail gap and overlap allowance.
- CardStackInteraction: selection, tap, pan, cancel, flip, interrupted-spring handoff and per-card impact events.
- RaisedCardPan / TouchLean: public UIKit gesture recognizers, stable window-coordinate drag and long-press arbitration. No visual component.
- DeviceTilt / CardLean / CardProjection: gravity sampling, neutral-grip tracking, low-power/scroll gating, contact blend and one axis-angle pose; no lighting or shadows.
- StackAssembly: original staggered animation keyframes, with renderer-supplied travel distances.
- StackImpactAnimator / StackHitReaction: original dip/compression and stale-completion protection.

Wire the new renderer to the interaction model and the gesture adapters. When rendering a flip, record the actual interpolated angle in flipPresentation (e.g. from an animatable value's setter), mirror the rear face only when appropriate, and apply a single projection. Feed native scroll offsets and phases to StackStretch and DeviceTilt; stop sensor updates when inactive, hidden, or Reduce Motion is enabled. Reset the impact animator when removed or Reduce Motion changes. For arrival, apply StackAssembly.Values to the new renderer with a keyframe animator. No original SwiftUI card view is necessary.

The old stack's animation-specific spring durations and bounce values are preserved locally as behavior; no global Motion.swift or animation aliases are copied. Original visual geometry constants that are not physics (gaps and overlap allowance) are explicit caller inputs.

Tests copied selectively: physics, tilt and accordion. Original visual corner, shadow, text-fit tests excluded. No Xcode build has been run; new renderer integration and device gesture verification remain required.
