#!/usr/bin/env python3
"""Splits the test suite across CI machines and proves nothing was lost.

  test_shards.py plan --shard 1 --of 4            prints the files to compile
  test_shards.py run --shard 1 --of 4 --out DIR   build must exist already
  test_shards.py verify --of 4 DIR...             one DIR per shard

`plan` reads the test sources and gives every suite to one shard. A shard
compiles only the files of its suites and the test files those use; Package.swift
takes that list from GENTLE_LOOP_TEST_FILES. `run` lists the tests in the build,
runs this shard's part serially and records which tests really ran. `verify`
fails unless the shards together compiled every test file, and every test that
any of them listed ran exactly once.

The plan is a guess made from text, and safe to get wrong: a missing file does
not compile, and a suite the plan does not know fails the shard. Weights only
balance the shards. A test without a weight still runs.
"""

import argparse
import collections
import json
import math
import pathlib
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

ROOT = pathlib.Path(__file__).resolve().parents[2]
WEIGHTS = pathlib.Path(__file__).with_name("test_weights.json")
DEFAULT_SECONDS = 0.1
# Time to compile one line of a test file on a CI machine.
LINE_SECONDS = 0.006
# A suite heavier than this is split over several shards; the rest stay whole.
SPLIT_SUITE_SECONDS = 100

TEST_ID = re.compile(r"^[A-Za-z_]\w*\.[^/\s]+/\S+$")
XCTEST_LINE = re.compile(
    r"Test Case '-\[(\S+) (\S+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)")

COMMENT = re.compile(r"//[^\n]*|/\*.*?\*/", re.S)
TEST = re.compile(r"@Test\b|\bfunc test\w*\(")
# Declarations at the start of a line, with their modifiers.
TOP_LEVEL = re.compile(
    r"^(?:@\w+(?:\([^)\n]*\))?\s+)*((?:[a-z]+(?:\([a-z]+\))?\s+)*?)"
    r"(struct|class|enum|actor|protocol|extension|typealias|func|let|var)\s+(\w+)", re.M)
EXTENSION_MEMBER = re.compile(r"^    ((?:@?\w+\s+)*)(?:func|let|var)\s+(\w+)", re.M)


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


class Source:
    """What a test file declares and mentions, read from its text."""

    def __init__(self, text):
        self.lines = text.count("\n")
        text = COMMENT.sub("", text)
        # Strings stay in: some tests start another suite by its name.
        self.words = set(re.findall(r"\w+", text))
        self.members = set(re.findall(r"\.(\w+)", text))
        self.types, self.provides, self.provides_members = {}, set(), set()
        found = list(TOP_LEVEL.finditer(text))
        for match, following in zip(found, found[1:] + [None]):
            modifiers, kind, name = match.groups()
            body = text[match.end():following.start() if following else len(text)]
            if kind in ("struct", "class", "enum", "actor", "extension"):
                self.types[name] = self.types.get(name, 0) + len(TEST.findall(body))
            if "private" in modifiers:
                continue
            if kind == "extension":
                self.provides_members |= {n for m, n in EXTENSION_MEMBER.findall(body)
                                          if "private" not in m}
            else:
                self.provides.add(name)


def read_sources(root):
    """Test target -> file -> Source, for every Swift file under Tests/."""
    targets = collections.defaultdict(dict)
    for path in sorted((pathlib.Path(root) / "Tests").rglob("*.swift")):
        name = path.relative_to(root).as_posix()
        targets[name.split("/")[1]][name] = Source(path.read_text())
    return targets


def closure(names, uses):
    seen, todo = set(), list(names)
    while todo:
        name = todo.pop()
        if name not in seen:
            seen.add(name)
            todo += uses[name]
    return seen


def make_plan(targets, weights, count):
    """The suites each shard runs and the files it compiles for them.

    A suite entry is (part, parts); a heavy suite has several parts, each on
    one shard."""
    seconds = collections.Counter()
    for test, value in weights.items():
        seconds[suite_of(test)] += value
    units, lines = [], {}
    for target, files in targets.items():
        uses = {name: [other for other, its in files.items() if other != name
                       and (its.provides & source.words or its.provides_members & source.members)]
                for name, source in files.items()}
        lines.update({name: source.lines for name, source in files.items()})
        suites, tests = collections.defaultdict(set), collections.Counter()
        for name, source in files.items():
            for kind, found in source.types.items():
                if found:
                    suites[f"{target}.{kind}"].add(name)
                    tests[f"{target}.{kind}"] += found
        for suite, own in suites.items():
            cost = max(seconds[suite], tests[suite] * DEFAULT_SECONDS)
            parts = min(count, math.ceil(cost / SPLIT_SUITE_SECONDS))
            needed = closure(own, uses)
            units += [(cost / parts, suite, (part, parts), needed) for part in range(parts)]
        # Files no suite needs still have to compile somewhere.
        for name in sorted(set(files) - {n for own in suites.values() for n in closure(own, uses)}):
            units.append((0, None, None, closure([name], uses)))

    def compile_cost(needed, compiled):
        return sum(lines[name] for name in needed - compiled) * LINE_SECONDS

    units.sort(key=lambda u: (-u[0] - compile_cost(u[3], set()), str(u[1]), u[2] or (0, 0), sorted(u[3])))
    shards = [{"seconds": 0.0, "suites": {}, "files": set()} for _ in range(count)]
    for cost, suite, part, needed in units:
        free = [s for s in shards if suite is None or suite not in s["suites"]]
        best = min(free, key=lambda s: s["seconds"] + compile_cost(needed, s["files"]))
        best["seconds"] += cost + compile_cost(needed, best["files"])
        best["files"] |= needed
        if suite:
            best["suites"][suite] = part
    return [{**s, "files": sorted(s["files"])} for s in shards]


def split(tests, weights, parts):
    """Every test in exactly one part, heaviest first."""
    def cost(test):
        return weights.get(test.split("(", 1)[0], DEFAULT_SECONDS)
    bins, load = [[] for _ in range(parts)], [0.0] * parts
    for test in sorted(tests, key=lambda t: (-cost(t), t)):
        lightest = load.index(min(load))
        bins[lightest].append(test)
        load[lightest] += cost(test)
    return bins


def assign(tests, plan, shard, weights):
    """The listed tests this shard runs, and what does not fit the plan."""
    suites = collections.defaultdict(list)
    for test in tests:
        suites[suite_of(test)].append(test)
    known = {suite for s in plan for suite in s["suites"]}
    mine, problems = [], [f"not in the plan: {s}" for s in sorted(set(suites) - known)]
    for suite, (part, parts) in plan[shard - 1]["suites"].items():
        if suite not in suites:
            problems.append(f"planned but not in the build: {suite}")
        mine += split(suites[suite], weights, parts)[part]
    return sorted(mine), problems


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


def load_plan(count):
    weights = json.loads(WEIGHTS.read_text())
    return make_plan(read_sources(ROOT), weights, count), weights


def plan(args):
    for number, shard in enumerate(load_plan(args.of)[0], 1):
        print(f"Shard {number}: {len(shard['suites'])} suites, {len(shard['files'])} files, "
              f"about {shard['seconds'] / 60:.1f} minutes", file=sys.stderr)
        if number == args.shard:
            print("GENTLE_LOOP_TEST_FILES=" + ",".join(shard["files"]))
    return 0


def run(args):
    out = pathlib.Path(args.out)
    out.mkdir(parents=True)
    listing = subprocess.run(["swift", "test", "list", "--skip-build"],
                             check=True, stdout=subprocess.PIPE, text=True).stdout
    tests = parse_list(listing)
    shards, weights = load_plan(args.of)
    mine, problems = assign(tests, shards, args.shard, weights)
    print(f"Shard {args.shard} of {args.of}: {len(mine)} of the {len(tests)} tests in this build",
          flush=True)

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
        "files": shards[args.shard - 1]["files"], "tests": tests, "assigned": mine,
        "results": results}, indent=1))

    problems += differences(mine, [r[0] for r in results])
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
    compiled = {name for s in shards for name in s["files"]}
    present = {name for files in read_sources(ROOT).values() for name in files}
    problems += [f"no shard compiled {name}" for name in sorted(present - compiled)]
    problems += [f"not in this checkout: {name}" for name in sorted(compiled - present)]
    tests = sorted({test for s in shards for test in s["tests"]})
    results = [r for s in shards for r in s["results"]]
    problems += differences(tests, [r[0] for r in results])
    problems += [f"failed: {r[0]}" for r in results if r[1] == "failed"]
    problems += [f"shard {s['shard']}: swift test exited with {s['exit']}" for s in shards if s["exit"]]
    outcomes = collections.Counter(r[1] for r in results)
    for s in sorted(shards, key=lambda s: s["shard"]):
        print(f"Shard {s['shard']}: {len(s['results'])} tests, "
              f"{sum(r[2] for r in s['results']) / 60:.1f} minutes")
    slow = sorted((r for r in results if r[2] >= 1), key=lambda r: -r[2])
    print("::group::Tests that took a second or more, for test_weights.json")
    for r in slow:
        print(f"{r[2]:.1f} {r[0]}")
    print("::endgroup::")
    for r in results:
        if r[1] == "skipped":
            print(f"Skipped by the test itself: {r[0]}")
    return finish(problems, f"{len(tests)} tests listed, {len(results)} run: {dict(outcomes)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True)
    for name, action in (("plan", plan), ("run", run)):
        one = commands.add_parser(name)
        one.add_argument("--of", type=int, required=True)
        one.add_argument("--shard", type=int, required=True)
        one.set_defaults(action=action)
    one.add_argument("--out", required=True)
    every = commands.add_parser("verify")
    every.add_argument("--of", type=int, required=True)
    every.add_argument("dirs", nargs="+")
    every.set_defaults(action=verify)
    args = parser.parse_args()
    if not 1 <= getattr(args, "shard", 1) <= args.of:
        raise SystemExit("--shard must be between 1 and --of")
    sys.exit(args.action(args))


if __name__ == "__main__":
    main()
