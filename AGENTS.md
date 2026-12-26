# Working on Gentle Loop

Read the file that covers your change before you start:

| File | Read it before |
| --- | --- |
| [PRODUCT.md](docs/PRODUCT.md) | deciding or asking about what the app should do |
| [SECURITY.md](docs/SECURITY.md) | touching stored data, running the app, or sharing a log, screenshot or example |
| [DESIGN.md](docs/DESIGN.md) | changing anything a person sees |

The rules below apply to every change.

## Checks

- Run `swift test --no-parallel` before opening a pull request. The suite must
  run serially.
- Test targets must also compile for Release:
  `swift build -c release --build-tests -Xswiftc -enable-testing`.
- `./script/verify_release_fixture_boundary.sh` checks that no Debug-only
  fixture reaches the Release app.
- After a change to the app, run `./script/build_and_run.sh` and look at the
  screens the change touches. Tests alone are not acceptance.
- Reminder previews are limited to five minutes. Never leave one running.

## Test seams

- UI tests reuse production views with injected, deterministic state.
- Fixture overrides and temporary data stores are Debug-only, and must be
  absent or inert in Release builds.

## Pull requests

- Branch from `main`. Include short manual test steps, scaled to the change,
  and say what is out of scope.
- Never include real data. See [SECURITY.md](docs/SECURITY.md).
