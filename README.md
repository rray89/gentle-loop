# Gentle Loop

[![CI](https://github.com/rray89/gentle-loop/actions/workflows/ci.yml/badge.svg)](https://github.com/rray89/gentle-loop/actions/workflows/ci.yml)

Gentle Loop is a native macOS menu-bar app for planning Focus and Rest blocks
across the week and following them at the right time. You lay out your day on a
calendar; the app gives you a heads-up before each block, asks or starts it for
you, and can cover the screen for a real break.

Everything stays on your Mac. There is no account, no purchase and no
analytics, and the core features need no Accessibility, Screen Recording,
Calendar, Location, microphone or camera permission.

![The Schedule window with a week of Focus and Rest blocks](docs/assets/screenshots/schedule-week-light.png)

| Menu-bar panel | Break screen |
| --- | --- |
| <img src="docs/assets/screenshots/menu-bar-panel-focus-dark.png" alt="The menu-bar panel during a Focus block" width="300"> | <img src="docs/assets/screenshots/break-screen-off-screen.png" alt="The full-screen break countdown" width="520"> |

More screenshots, with notes on how they were taken, are in
[docs/assets/screenshots](docs/assets/screenshots/README.md).

## What it does

- **Weekly schedule.** Add, edit and move Focus and Rest blocks inside each
  day's work hours. A block that has started is locked, except that the Focus
  in progress can end earlier or later.
- **Two ways to start a block.** *Ask First* shows a small prompt with Start
  and Skip. *Auto Start* begins the block on time. Set a default, and override
  it on any block.
- **Breaks that respect what you are doing.** A scheduled Rest can cover the
  screen, or stay on-screen as a countdown in the menu bar. If another app is
  full screen when it starts, it stays on-screen.
- **Planned and observed time, kept separate.** Today keeps planned
  blocks apart from what the Mac could observe. Time the app cannot account for is
  labelled Unknown rather than guessed.
- **A command-line tool for agents.** `GentleLoopPlanCLI` lets a coding agent
  read the plan and propose one change at a time. Nothing is written until the
  exact proposal is confirmed.

## Build and run

You need macOS 26 and Xcode 26 with Swift 6.2 or later. There is no signed
download yet, so you build it yourself:

```sh
./script/build_and_run.sh
```

This builds the app, stages it at `dist/Gentle Loop.app`, launches it and
checks that it stays up. It builds only from committed sources, so commit your
changes first. If a copy of Gentle Loop is already running, the script asks it
to quit. To build without launching, use `./script/build_and_run.sh stage`.

To try the interface on demo data instead of your own:

```sh
./script/build_and_run.sh preview
./script/build_and_run.sh onboarding
```

## Tests

```sh
swift test --no-parallel
```

The suite runs serially because some tests coordinate background work against a
short deadline. [CI](.github/workflows/ci.yml) splits the full suite over four
macOS 26 runners, checks that every test ran exactly once, compiles every test
target against the Release build, and checks that no Debug-only fixture reaches
the Release app. Details are in
[Tests/README.md](Tests/README.md).

A pull request that changes the app also runs the [UI check](.github/workflows/ui-check.yml):
on a hosted Mac it takes the real app from first-run setup to a break screen on
two displays, and keeps a screenshot of every step.

## How the code is organised

| Path | Contents |
| --- | --- |
| `Packages/GentleLoopCore` | Plans, schedules, sessions and time rules. No UI. |
| `Packages/GentleLoopDesign` | The app icon artwork and the break-scene model. |
| `Apps/GentleLoopMac` | The SwiftUI and AppKit app: views, stores, persistence and the schedule executor. |
| `Apps/GentleLoopPlanCLI` | The plan command-line tool. |
| `Tests` | Core, design and app tests. |
| `skills/gentle-loop-plan` | Instructions a coding agent follows to use the CLI. |

Some parts worth a look:

- [`SelectedDayPlanTime.swift`](Packages/GentleLoopCore/Sources/GentleLoopCore/SelectedDayPlanTime.swift):
  turning wall-clock plan times into instants, including across daylight-saving
  changes.
- [`ScheduledPlanExecutor.swift`](Apps/GentleLoopMac/Sources/GentleLoopMacUI/Support/ScheduledPlanExecutor.swift):
  runs the day's plan and applies calendar edits while it is running.
- [`FullScreenAppDetection.swift`](Apps/GentleLoopMac/Sources/GentleLoopMacUI/Support/FullScreenAppDetection.swift):
  detects full-screen apps without asking for a permission.
- [`PlanProposalService.swift`](Packages/GentleLoopCore/Sources/GentleLoopCore/PlanProposalService.swift):
  the propose-then-confirm protocol behind the CLI.

The code also mentions a *Founder edition*. It is the maintainer's daily-use
build of the same app, with a separate name, bundle identifier and data folder
so that development builds never open its data. File names that start with `M3`
or `A17` refer to development milestones.

## Plan with an agent

```sh
swift build --product GentleLoopPlanCLI
.build/debug/GentleLoopPlanCLI inspect --date YYYY-MM-DD --json
```

The CLI covers today through the coming Sunday. The full workflow, including
the confirmation rules, is in the
[plan skill](skills/gentle-loop-plan/SKILL.md).

## Known limits

- On the first day of a new data folder, Today shows the elapsed workday as
  Unknown with no active use.
- Full-screen detection is a heuristic. It can miss some games and slide shows,
  and it does not treat a maximised window as full screen.
- The interface is in English only.

## License

[MIT](LICENSE)
