# Koppi design rules

Read this before building or changing UI.
"Why" gives the reason behind a rule.

## Platform and components
1. iOS 18+. Use Apple's SwiftUI component wherever one exists; custom only where Apple has none (card stack, number pad).
   Why: no conflicts, low risk.
2. No private APIs or look-alike system controls (tab bar, review prompt).
   Why: must not break when iOS changes.
3. On Apple components, only the icons take the violet; the rest stays Apple's styling. Koppi's own buttons and cards may be filled (rule 7).
   Why: brand without fighting the system.
4. Top actions are real `toolbar` items; related actions share one group. Tab bar is a standard `TabView`: Today, Plan, History.
5. Secondary tasks (Checklist, What if I spend) open as Apple bottom sheets.
6. Soft scroll edge effect across the app (where iOS supports it).

## Colour
7. Primary is violet #6252d9 with white on it, for primary buttons, the To spend case and Plan's payday card.
   Why: deep enough to be primary everywhere.
8. Backgrounds are plain white. No tints, gradients or decorative backdrops.
   Why: simple Apple white.
9. Grouped areas use a very light grey (#f8f8f9); standalone tappables #f2f2f7.
10. Card colours are calm, bright but not too bright, with generous choice:
    Sky, Sage, Butter, Peach, Slate, Navy, Forest, Cocoa, Berry, Graphite.
    Why: card customisation can be emotional.

## Layout and type
11. Spacing is tokenised in multiples of 4 and follows how elements relate (Gestalt). Equal relationships get equal spacing.
12. Medeo is the font app-wide.
13. Keep screens plain: calm borders, thin dividers, no dead space.
14. Controls like Main bank, the eye and Filter have no background.
15. Use a clear label where an icon is vague ("+ Bill").
16. Frequent actions sit within thumb reach (Type and Say under the card stack).
    Why: the finger can't reach the top of the iPhone.
17. Amounts never truncate or overflow, however large.

## Cards
18. Cards share one design on every page, with page-specific info.
19. No decorative chip, no tilt, no photo covers.
20. Currency shows only when it differs from the main one. Unknown balance reads "Set balance".
21. To spend is a case with real depth, not a card inside a card; card count on the right.
    At most three cards on Today.

## Motion and feel
22. Calm and predictable: system transitions, numericText for amounts, short, no bounce.
    One exception: the card-to-Edit zoom.
    Why: a finance app should feel predictable.
23. Haptics on important actions.
24. The privacy eye is tap-only: small, visible, hard to hit by accident. Hidden means amounts are hidden everywhere.

## History
25. Tapping a day in the strip shows only that day, and the total above follows it. A second tap shows everything again. Keep `List` and its swipe actions.
    Why: matches the mockup, and the change is visible however short the list is.

## Settings
26. Settings is a pushed page with the system back button, not a sheet with a close button. Its large left title follows the board; revisit the title style in the build.
