#!/usr/bin/env python3
"""Splits the test suite across CI machines and proves nothing was lost.

  test_shards.py run --shard 1 --of 4 --out DIR   build must exist already
  test_shards.py verify --of 4 DIR...             one DIR per shard

`run` lists every test in the build, takes this shard's part, runs it serially
and records which tests really ran. `verify` fails unless all shards saw the
same list and their results cover it with no test missing or run twice.

Weights only balance the shards. A test without a weight still runs.
"""

import argparse
import collections
import json
import pathlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

WEIGHTS = pathlib.Path(__file__).with_name("test_weights.json")
DEFAULT_SECONDS = 0.1
# A suite heavier than this is split into its tests; the rest stay whole.
SPLIT_SUITE_SECONDS = 300

TEST_ID = re.compile(r"^[A-Za-z_]\w*\.[^/\s]+/\S+$")
XCTEST_LINE = re.compile(
    r"Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)")


def parse_list(text):
    tests = [line.strip() for line in text.splitlines() if TEST_ID.match(line.strip())]
    if not tests:
        raise SystemExit("The build lists no tests.")
    repeated = [t for t, n in collections.Counter(tests).items() if n > 1]
    if repeated:
        raise SystemExit(f"Test names are not unique: {repeated[:5]}")
    return sorted(tests)


def suite_of(test):
    return test.split("/", 1)[0]


def assign(tests, weights, count):
    """Every listed test goes to exactly one shard, heaviest unit first."""
    seconds = {t: weights.get(t.split("(", 1)[0], DEFAULT_SECONDS) for t in tests}
    suites = collections.defaultdict(list)
    for test in tests:
        suites[suite_of(test)].append(test)
    units = []
    for members in suites.values():
        if sum(seconds[t] for t in members) > SPLIT_SUITE_SECONDS:
            units += [[t] for t in members]
        else:
            units.append(members)
    units.sort(key=lambda unit: (-sum(seconds[t] for t in unit), unit[0]))
    shards, load = [[] for _ in range(count)], [0.0] * count
    for unit in units:
        lightest = load.index(min(load))
        shards[lightest] += unit
        load[lightest] += sum(seconds[t] for t in unit)
    return [sorted(shard) for shard in shards], load


def filter_pattern(mine, tests):
    """One regex that selects exactly `mine`. Swift Testing matches against an
    id that continues with the source location, so an entry ends in / or $."""
    chosen, size = set(mine), collections.Counter(map(suite_of, tests))
    whole = {s for s, n in collections.Counter(map(suite_of, mine)).items() if n == size[s]}
    entries = sorted(whole) + sorted(t for t in chosen if suite_of(t) not in whole)
    return "^(?:" + "|".join(map(re.escape, entries)) + ")(?:/|$)"


def read_results(log_text, xunit_path):
    """Test id -> outcomes and seconds, for XCTest and Swift Testing."""
    results = []
    for suite, name, outcome, seconds in XCTEST_LINE.findall(log_text):
        results.append((f"{suite}/{name}", outcome, float(seconds)))
    if xunit_path.exists():
        for case in ET.parse(xunit_path).getroot().iter("testcase"):
            outcome = ("failed" if case.find("failure") is not None
                       else "skipped" if case.find("skipped") is not None else "passed")
            results.append((f"{case.get('classname')}/{case.get('name')}",
                            outcome, float(case.get("time") or 0)))
    return results


def differences(expected, ran):
    """Problems between the tests expected and the tests that ran."""
    counts = collections.Counter(ran)
    return ([f"did not run: {t}" for t in sorted(set(expected) - set(counts))]
            + [f"not expected: {t}" for t in sorted(set(counts) - set(expected))]
            + [f"ran {n} times: {t}" for t, n in sorted(counts.items()) if n > 1])


def finish(problems, summary):
    print(summary)
    for problem in problems[:50]:
        print(f"::error::{problem}")
    if len(problems) > 50:
        print(f"::error::and {len(problems) - 50} more")
    return 1 if problems else 0


def run(args):
    if not 1 <= args.shard <= args.of:
        raise SystemExit("--shard must be between 1 and --of")
    out = pathlib.Path(args.out)
    out.mkdir(parents=True)
    listing = subprocess.run(["swift", "test", "list", "--skip-build"],
                             check=True, stdout=subprocess.PIPE, text=True).stdout
    tests = parse_list(listing)
    shards, load = assign(tests, json.loads(WEIGHTS.read_text()), args.of)
    mine = shards[args.shard - 1]
    print(f"Shard {args.shard} of {args.of}: {len(mine)} of {len(tests)} tests, "
          f"about {load[args.shard - 1] / 60:.0f} minutes", flush=True)

    # Serial on purpose: some tests coordinate background work against a
    # short deadline and starve when tests run in parallel on one machine.
    command = ["swift", "test", "--skip-build", "--no-parallel",
               "--xunit-output", str(out / "results.xml"),
               "--filter", filter_pattern(mine, tests)]
    lines = []
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors="replace") as process:
        for line in process.stdout:
            sys.stdout.write(line)
            sys.stdout.flush()
            lines.append(line)
    results = read_results("".join(lines), out / "results-swift-testing.xml")
    (out / "shard.json").write_text(json.dumps({
        "shard": args.shard, "of": args.of, "exit": process.returncode,
        "tests": tests, "assigned": mine, "results": results}, indent=1))

    problems = differences(mine, [r[0] for r in results])
    problems += [f"failed: {r[0]}" for r in results if r[1] == "failed"]
    if process.returncode:
        problems.append(f"swift test exited with {process.returncode}")
    return finish(problems, f"{len(results)} results for {len(mine)} assigned tests")


def verify(args):
    shards = [json.loads((pathlib.Path(d) / "shard.json").read_text()) for d in args.dirs]
    problems = []
    if sorted(s["shard"] for s in shards) != list(range(1, args.of + 1)) \
            or any(s["of"] != args.of for s in shards):
        problems.append(f"expected shards 1 to {args.of}, got {[s['shard'] for s in shards]}")
    tests = shards[0]["tests"]
    if any(s["tests"] != tests for s in shards):
        problems.append("the shards were built with different test lists")
    results = [r for s in shards for r in s["results"]]
    problems += differences(tests, [r[0] for r in results])
    problems += [f"failed: {r[0]}" for r in results if r[1] == "failed"]
    problems += [f"shard {s['shard']}: swift test exited with {s['exit']}" for s in shards if s["exit"]]
    outcomes = collections.Counter(r[1] for r in results)
    for s in sorted(shards, key=lambda s: s["shard"]):
        print(f"Shard {s['shard']}: {len(s['results'])} tests, "
              f"{sum(r[2] for r in s['results']) / 60:.1f} minutes")
    for r in results:
        if r[1] == "skipped":
            print(f"Skipped by the test itself: {r[0]}")
    return finish(problems, f"{len(tests)} tests listed, {len(results)} run: {dict(outcomes)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True)
    one = commands.add_parser("run")
    one.add_argument("--shard", type=int, required=True)
    one.add_argument("--of", type=int, required=True)
    one.add_argument("--out", required=True)
    one.set_defaults(action=run)
    every = commands.add_parser("verify")
    every.add_argument("--of", type=int, required=True)
    every.add_argument("dirs", nargs="+")
    every.set_defaults(action=verify)
    args = parser.parse_args()
    sys.exit(args.action(args))


if __name__ == "__main__":
    main()
