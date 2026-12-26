# Working on Gentle Loop

Before deciding or asking about a product question, check [PRODUCT.md](docs/PRODUCT.md).

## Checks

- Run `swift test --no-parallel` before opening a pull request. The suite must
  run serially.
- Test targets must also compile for Release:
  `swift build -c release --build-tests -Xswiftc -enable-testing`.
- `./script/verify_release_fixture_boundary.sh` checks that no Debug-only
  fixture reaches the Release app.
- After a change to the app, run `./script/build_and_run.sh` and look at the
  screens the change touches. Tests alone are not acceptance.

## Data safety

- Normal launches open the person's real schedule. Test write flows only on a
  disposable folder or a fixture mode such as
  `./script/build_and_run.sh schedule-preview`.
- A new build must read data written by earlier builds. Say so in the pull
  request when a change affects a stored format.
- Reminder previews are limited to five minutes. Never leave one running.

## Test seams

- UI tests reuse production views with injected, deterministic state.
- Fixture overrides and temporary data stores are Debug-only, and must be
  absent or inert in Release builds.

## Pull requests

- Branch from `main`. Include short manual test steps, scaled to the change,
  and say what is out of scope.
