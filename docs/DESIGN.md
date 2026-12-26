# Design rules

What the interface follows today, for keeping new work consistent. For what the app should
do, see [PRODUCT.md](PRODUCT.md). Current pictures are in
[assets/screenshots](assets/screenshots/README.md).

## Decided

- **Look.** The style is called Daylight Current: warm, light surfaces, restrained accents
  and two flowing lines. Dark mode is the same design on dark surfaces, not a second one.
- **Light and dark** share the same layout, data and actions. Only color and decoration
  change. The app follows the system unless the person picks Light or Dark.
- **Never color alone.** Give every state a name, and an icon or shape where it fits.
- **Accessibility settings.** Under Reduce Motion the scene stays still. Under Reduce
  Transparency, surfaces are opaque. Increase Contrast uses stronger colors and borders.
  Decoration is hidden from VoiceOver.
- **Prompts** appear at the top center of the display with the pointer and do not take
  keyboard focus. Ask First stays until it is answered or no longer applies; a heads-up
  hides after 5 seconds.
- **The break screen** always offers a way out. Escape asks before switching to an on-screen
  Rest. Only one display has the controls, clear of the menu bar and the Dock.
- **Planned and Actual** are separate lanes in Today. Unknown time looks different from
  every other state.
- **The app icon** is the Rhythm ring; Intervals is an optional shape. The menu-bar mark is
  one color and follows the menu bar.

## Inferred from the code

These describe what the code does. Nobody has approved them as rules.

- Shared colors and the orange main button are in
  [`DaylightTheme.swift`](../Apps/GentleLoopMac/Sources/GentleLoopMacUI/Design/DaylightTheme.swift).
  Reuse them before adding a color.
- Text uses system text styles, and changing numbers use fixed-width digits.
- Standard macOS controls come first. The most important action gets the one filled button.
- Focus uses a briefcase and Rest a leaf in Schedule and Today.

## Not settled

- **Rest has two colors:** green in Schedule and Today, orange in the menu-bar panel, prompts
  and break screen. Match the screen you are changing; do not unify them without asking.
- **The main button varies too:** purple in Schedule and Today, orange in the menu-bar panel,
  prompts and break screen, and the system accent in setup and Settings. The same applies.
- Open questions about behavior are listed in [PRODUCT.md](PRODUCT.md).

Ask the maintainer before changing anything under Decided or settling anything here.
