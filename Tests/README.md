# Test build configurations

Run the complete regression suite in Debug from the standard SwiftPM build
directory. Explicit serial execution avoids starvation of the tests that
coordinate background work with a short deadline. The CLI process tests intentionally execute `.build/debug/GentleLoopPlanCLI`.

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --no-parallel
```

All test targets must also compile against the shipping Release interfaces:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift build -c release --build-tests -Xswiftc -enable-testing
```

`-enable-testing` permits `@testable` imports; it does not define `DEBUG` or
restore fixture overrides to the Release product.

## Fixture boundaries

Keep configuration-independent behavior in both builds.

Only cases whose required API is absent from Release use `#if DEBUG`:

| Test area | Debug dependency | Behavior retained in Release |
| --- | --- | --- |
| Current-week persisted fixture and rendering | `CurrentWeekScheduleFixture` | Week/time-zone boundaries, DST, layout and failed reads |
| M3 V1 migration fixture and injected failures | V1 test model/store constructors and migration fault parameters | V2 repositories, normal adoption, validation, persistence and recovery |
| Settings injected save-state fixture | `injectNextFailure` | Real validation/storage/conflict error handling and autosave behavior |

Tests that can compile but require fixture activation carry an explicit
capability skip in Release: Schedule production-view hosting, selected-day
fixture bootstrap, foundation bootstrap fixtures, the break fixture and
appearance overrides. Their production views and non-fixture tests remain
compiled. They continue to run in Debug.

The full suite has not been run in Release. Do not mistake successful Release
compilation for a claim that every historical test runs there.

## Manual smoke test for this test-only change

**In scope — test these:** Run the Debug regression command and the complete
Release build command above. Debug fixture cases must still be present and
run. Release must finish without unavailable fixture-member or initializer
argument errors. Run the Release boundary probe; it must report that fixture,
Temporal Lab and resolver boundaries passed:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift run -c release GentleLoopReleaseBoundaryProbe
```

**Out of scope — do not test these:** Live user data and the installed app's
GUI. This change edits tests only and does not change those product flows.
