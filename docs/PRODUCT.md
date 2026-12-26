# Product principles

Use these to settle a product question before asking the maintainer. The maintainer asked
for this file on 2026-12-26. Lines marked *(inferred)* are a reading of earlier decisions
or current behavior, not the maintainer's own decision. This file adds no new authority:
where another rule is stricter, follow that rule.

## Who it is for

People who work at a Mac for hours, lose track of time, and want planned pauses without
abrupt blocking. It is free and open source, with every feature available to everyone. It is
not for monitoring staff or children, exact per-app screen time, or medical advice.

## How to choose

1. **The plan comes first.** Show the current and next planned blocks before manual timers.
   A started block is locked, except that the Focus in progress can end earlier or later.
   Never push later blocks (on trial).
2. **Interrupt gently.** Warn first, take no keyboard focus, and never shame a skip. An
   Auto Start Rest may cover the screen. If any app is full screen when a Rest starts, the
   Rest stays on-screen. When full screen is uncertain, treat it as not full screen (on trial).
3. **Never fail silently.** If reminders cannot run, say why and offer a way to recover.
4. **Do not guess.** Keep planned and observed time apart. Label unexplained time Unknown.
5. **Stay local and low-permission.** No account, app analytics or purchase. The core works
   without sensitive permissions.
6. **Days follow the plan's original time zone,** not the Mac's current one.
7. **Keep people's data readable.** Every release reads what earlier releases wrote.
8. **Fix what a real user would plausibly hit,** and anything that corrupts data. Record
   tiny edge cases as known limits.
9. When two options fit, take the simpler one that is easy to change later *(inferred)*.

## Who decides

- **Agents decide** *(inferred)*: small wording and layout fixes, empty and error states,
  bug fixes that restore intended behavior, and details the principles above settle. Say
  what you chose in the pull request.
- **Ask the maintainer:** a new feature or removing one, a change to the principles above,
  a new permission, network use or charge, a stored-data change that earlier data or a
  rollback may not survive, and when to replace the maintainer's daily-use (Founder) build.

## Still open: do not settle these

- Where the 5-second Auto Start countdown appears.
- What happens after a manual Focus or Rest inside a planned block.
- Whether a second Rest in a row keeps the first one's on-screen choice, and whether
  adjacent Rests can be merged.
- How an agent's permission request is handled while the break screen covers it.
- Whether moving a plan to a new time zone belongs in the current milestone (M3).

Current default, chosen by an agent and not confirmed: if the app restarts after Focus Now,
the time until the next block counts as Idle.
