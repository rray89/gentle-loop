# Screenshots of the app

Real screenshots of Gentle Loop for macOS, taken in December 2026. They show
the app as built, with fictional demo data. They are not design mockups.

| File | What it shows | Appearance |
| --- | --- | --- |
| `today-focus-light.png`, `today-focus-dark.png` | Today, with a Focus block in progress | light, dark |
| `schedule-week-light.png`, `schedule-week-dark.png` | Schedule, the current week | light, dark |
| `schedule-block-editor-light.png`, `schedule-block-editor-dark.png` | Schedule with the block editor open on a Focus block | light, dark |
| `menu-bar-panel-focus-dark.png` | The menu-bar panel during a Focus block, with “Pause reminders for today” | dark |
| `prompt-heads-up-focus-dark.png`, `prompt-heads-up-rest-dark.png` | The five-minute heads-up before a Focus block and before a Rest block | dark |
| `prompt-ask-first-focus-light.png` | The Ask First prompt at the start of a Focus block | light |
| `prompt-ask-first-rest-dark.png` | The Ask First prompt at the start of a Rest block | dark |
| `break-screen-off-screen.png` | The Off-screen Rest break screen, which covers the display | its own scene |
| `settings-reminders-light.png`, `settings-reminders-dark.png` | Settings › Schedule, scrolled to the “Reminders” section | light, dark |

## How they were taken

- Build: Debug builds of the standard edition from 25 December 2026, run on
  new, empty data folders after first-run setup.
- Data: invented Focus and Rest blocks, added for these screenshots.
- Clock: for the Schedule captures the app ran with its time zone set to
  `Asia/Bangkok`, which Schedule shows under its title.
- Capture: one window at a time with the macOS `screencapture` tool.
- Processing: converted to sRGB and metadata removed. The main window and
  Settings are scaled to one pixel per point. The break screen is scaled to
  1100 pixels wide. The panel and the prompts are at full captured size (two
  pixels per point). Nothing else was changed in the images.

## What to know when reading them

- The Today captures were taken a minute or two into the Workday, so the
  “Actual” lane is almost empty.
- The menu-bar panel counts the time before the app first ran that day as
  Unknown. The app was driven by automation for these captures, and its
  totals show no active use. Why was not looked into.
- Not captured: the menu-bar panel row that switches a Rest in progress
  between On-screen and Off-screen.
