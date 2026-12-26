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

Tests that need an isolated launch scope make it with `OwnedTestScope`, which
deletes the folders in `/private/tmp` when the test process exits. To read the
evidence such a test leaves, run it with `GENTLE_LOOP_KEEP_TEST_SCOPES=1`. CI fails
when a folder is left behind.

## How CI splits the suite

CI runs the same Debug tests on four machines at once, serially on each.
`script/ci/test_shards.py` reads the test sources and gives every suite to one
machine, which compiles only the files of its suites and the test files those
use. At the end it compares all machines: a test file nobody compiled, or a test
that is missing, ran twice or failed, fails the run. The Release job still
compiles all test files together. A new test needs no registration.

`script/ci/test_weights.json` holds seconds per test and only balances the
machines. When one machine takes much longer than the others, refresh it from
the list that the last job prints. To build one machine's part locally:

```sh
env "$(python3 script/ci/test_shards.py plan --shard 1 --of 4)" \
  swift build --build-tests --scratch-path .build/shard
```

The tests are not repeated when a pull request of this repository passed on
exactly the same code in the last 7 days. That covers a push to `main` and a pull
request that changes only documents. `script/ci/passed_run.sh` lists what counts
as a document; every other file, scripts and CI settings included, is code. A
manual run and a re-run always run everything.

## The UI check

`script/ui-check/run.sh` uses the Debug app on a hosted Mac: first-run setup, the
menu-bar panel, Settings, a Focus block added in Schedule, its details in Today,
its card, Start, a kill and reopen, and a break screen on one and two displays.
It operates the app from outside with posted mouse events and reads the screen
through accessibility, on an empty folder that it deletes afterwards. It refuses
to run outside CI because it takes over the pointer.

It waits up to eight minutes for the block to start, since Schedule starts blocks
on a multiple of five minutes. The run keeps a screenshot of every step for 14
days, and the accessibility tree of a step that failed.

It cannot judge how a prompt feels, and it does not cover a real lock and
unlock, sleep, physical displays or other apps in full screen. Check those by
hand.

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

## Checking the boundaries by hand

Run the Debug regression command and the complete Release build command above.
Debug fixture cases must still be present and run. Release must finish without
unavailable fixture-member or initializer argument errors. Then run the Release
boundary probe; it must report that fixture, Temporal Lab and resolver
boundaries passed:

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift run -c release GentleLoopReleaseBoundaryProbe
```

None of this opens live user data or the installed app.
