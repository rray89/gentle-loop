#!/usr/bin/env python3
"""Checks the CI test splitter without a Swift build."""

import contextlib
import io
import json
import pathlib
import re
import sys
import tempfile
import types
import unittest
import unittest.mock

sys.dont_write_bytecode = True

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "ci"))
import test_shards as ts

HELPER = "struct Fixture {}\nextension Clock {\n    func rewind() {}\n}\n"
SOURCES = {
    "App": {
        "Heavy.swift": "@Suite(\"Heavy\")\nstruct Heavy {\n" + "    @Test func a() {}\n" * 6 + "}\n",
        "Old.swift": "final class Old: XCTestCase {\n    func testOne() { clock.rewind() }\n}\n",
        "OldMore.swift": "extension Old {\n    func testOneMore() {}\n}\n",
        "Child.swift": "struct Child {\n    @Test func b() { start(\"App.Entry/run()\") }\n}\n",
        "Entry.swift": "private let x = 1\nstruct Entry {\n    @Test func run() { Fixture() }\n}\n",
        "Helper.swift": HELPER,
        "Unused.swift": "struct Nobody {} // Fixture\n",
    },
    "Core": {
        "Light.swift": "@MainActor struct Light {\n    @Test func a() {}\n    @Test func ab() {}\n}\n",
        "Helper.swift": HELPER,
    },
}
TARGETS = {target: {f"Tests/{target}/{name}": ts.Source(text) for name, text in files.items()}
           for target, files in SOURCES.items()}
WEIGHTS = {f"App.Heavy/case{i}": 100 for i in range(6)}
TESTS = sorted([f"App.Heavy/case{i}(_:)" for i in range(6)]
               + ["App.Old/testOne", "App.Old/testOneMore", "App.Child/b()", "App.Entry/run()",
                  "Core.Light/a()", "Core.Light/ab(_:_:)"])


def listed(plan, shard):
    """What a build of the shard's files would list."""
    names = {kind for files in TARGETS.values() for file, source in files.items()
             if file in plan[shard - 1]["files"] for kind, n in source.types.items() if n}
    return [t for t in TESTS if ts.suite_of(t).split(".")[1] in names]


class Planning(unittest.TestCase):
    def test_every_file_is_compiled_and_every_test_runs_once(self):
        for count in range(1, 7):
            plan = ts.make_plan(TARGETS, WEIGHTS, count)
            self.assertEqual({f for s in plan for f in s["files"]},
                             {f for files in TARGETS.values() for f in files})
            ran = []
            for shard in range(1, count + 1):
                mine, problems = ts.assign(listed(plan, shard), plan, shard, WEIGHTS)
                self.assertEqual(problems, [])
                ran += mine
            self.assertEqual(sorted(ran), TESTS)

    def test_a_suite_brings_the_files_it_uses(self):
        for shard in ts.make_plan(TARGETS, WEIGHTS, 6):
            for suite, needed in {"App.Old": ["Old", "OldMore", "Helper"],
                                  "App.Child": ["Child", "Entry", "Helper"]}.items():
                if suite in shard["suites"]:
                    self.assertLessEqual({f"Tests/App/{n}.swift" for n in needed}, set(shard["files"]))

    def test_heavy_suite_is_split(self):
        plan = ts.make_plan(TARGETS, WEIGHTS, 3)
        self.assertEqual([s["suites"]["App.Heavy"][1] for s in plan], [3, 3, 3])

    def test_unknown_and_absent_suites_are_problems(self):
        plan = ts.make_plan(TARGETS, WEIGHTS, 1)
        self.assertEqual(ts.assign(TESTS + ["App.New/a()"], plan, 1, WEIGHTS)[1],
                         ["not in the plan: App.New"])
        self.assertEqual(ts.assign(TESTS[:-2], plan, 1, WEIGHTS)[1],
                         ["planned but not in the build: Core.Light"])

    def test_filter_selects_only_its_own_tests(self):
        for count in (1, 3, 5):
            for mine in ts.split(TESTS, WEIGHTS, count):
                pattern = re.compile(ts.filter_pattern(mine, TESTS))
                # Swift Testing ids carry a source location, XCTest ids do not.
                ids = {t: t + "/File.swift:1:2" if ")" in t else t for t in TESTS}
                self.assertEqual([t for t in TESTS if pattern.search(ids[t])], mine and sorted(mine))

    def test_list_ignores_build_output_and_refuses_repeats(self):
        self.assertEqual(ts.parse_list("Building for debugging...\n[1/2] Write a.b/c\nA.B/c()\n"), ["A.B/c()"])
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            ts.parse_list("A.B/c()\nA.B/c()\n")

    def test_every_real_test_file_is_planned(self):
        targets = ts.read_sources(ts.ROOT)
        plan = ts.make_plan(targets, json.loads(ts.WEIGHTS.read_text()), 4)
        self.assertEqual({f for s in plan for f in s["files"]}, {f for files in targets.values() for f in files})


class Verifying(unittest.TestCase):
    def check(self, change=lambda shards: None):
        plan = ts.make_plan(TARGETS, WEIGHTS, 3)
        shards = []
        for i in range(3):
            tests = listed(plan, i + 1)
            mine = ts.assign(tests, plan, i + 1, WEIGHTS)[0]
            shards.append({"shard": i + 1, "of": 3, "exit": 0, "files": plan[i]["files"], "tests": tests,
                           "assigned": mine, "results": [[t, "passed", 1.0] for t in mine]})
        change(shards)
        with tempfile.TemporaryDirectory() as root, unittest.mock.patch.object(ts, "ROOT", pathlib.Path(root) / "repo"):
            for target, files in SOURCES.items():
                (ts.ROOT / "Tests" / target).mkdir(parents=True)
                for name, text in files.items():
                    (ts.ROOT / "Tests" / target / name).write_text(text)
            dirs = []
            for i, shard in enumerate(shards):
                folder = pathlib.Path(root) / str(i)
                folder.mkdir()
                (folder / "shard.json").write_text(json.dumps(shard))
                dirs.append(str(folder))
            with contextlib.redirect_stdout(io.StringIO()):
                return ts.verify(types.SimpleNamespace(of=3, dirs=dirs))

    def test_complete_run_passes(self):
        self.assertEqual(self.check(), 0)

    def test_missing_test_fails(self):
        self.assertEqual(self.check(lambda s: s[0]["results"].pop()), 1)

    def test_repeated_test_fails(self):
        self.assertEqual(self.check(lambda s: s[0]["results"].append(s[1]["results"][0])), 1)

    def test_failed_test_fails(self):
        self.assertEqual(self.check(lambda s: s[2]["results"][0].__setitem__(1, "failed")), 1)

    def test_missing_shard_fails(self):
        self.assertEqual(self.check(lambda s: s.pop()), 1)

    def test_file_nobody_compiled_fails(self):
        def drop(shards):
            for shard in shards:
                shard["files"] = [f for f in shard["files"] if not f.endswith("Unused.swift")]
        self.assertEqual(self.check(drop), 1)

    def test_listed_test_nobody_ran_fails(self):
        self.assertEqual(self.check(lambda s: s[1]["tests"].append("App.New/a()")), 1)

    def test_failed_exit_fails(self):
        self.assertEqual(self.check(lambda s: s[1].update(exit=1)), 1)


class Reading(unittest.TestCase):
    def test_reads_both_test_libraries(self):
        log = ("Test Case '-[App.Old testOne]' started.\n"
               "Test Case '-[App.Old testOne]' passed (1.500 seconds).\n"
               "Test Case '-[App.Old testTwo]' skipped (0.001 seconds).\n")
        with tempfile.TemporaryDirectory() as root:
            xml = pathlib.Path(root) / "r.xml"
            xml.write_text('<testsuites><testsuite><testcase classname="Core.Light" name="a()" time="0.2"/>'
                           '<testcase classname="Core.Light" name="b()" time="0.1"><failure message="x"/></testcase>'
                           "</testsuite></testsuites>")
            self.assertEqual([r[:2] for r in ts.read_results(log, xml)],
                             [("App.Old/testOne", "passed"), ("App.Old/testTwo", "skipped"),
                              ("Core.Light/a()", "passed"), ("Core.Light/b()", "failed")])


if __name__ == "__main__":
    unittest.main()
