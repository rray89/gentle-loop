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

sys.dont_write_bytecode = True

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "ci"))
import test_shards as ts

TESTS = sorted(
    [f"App.Heavy/case{i}(_:)" for i in range(6)]
    + [f"App.HeavyToo/x{i}()" for i in range(3)]
    + ["App.Old/testOne", "App.Old/testOneMore", "Core.Light/a()", "Core.Light/ab(_:_:)"])
WEIGHTS = {f"App.Heavy/case{i}": 100 for i in range(6)}


class Splitting(unittest.TestCase):
    def test_every_test_lands_in_exactly_one_shard(self):
        for count in range(1, 7):
            shards, _ = ts.assign(TESTS, WEIGHTS, count)
            self.assertEqual(sorted(t for s in shards for t in s), TESTS)

    def test_heavy_suite_is_split_and_light_suites_stay_whole(self):
        shards, load = ts.assign(TESTS, WEIGHTS, 3)
        self.assertLess(max(load) - min(load), 1)
        for suite in ("App.HeavyToo", "App.Old", "Core.Light"):
            self.assertEqual(sum(any(ts.suite_of(t) == suite for t in s) for s in shards), 1)

    def test_filter_selects_only_its_own_tests(self):
        for count in (1, 3, 5):
            for mine in ts.assign(TESTS, WEIGHTS, count)[0]:
                pattern = re.compile(ts.filter_pattern(mine, TESTS))
                # Swift Testing ids carry a source location, XCTest ids do not.
                ids = {t: t + "/File.swift:1:2" if ")" in t else t for t in TESTS}
                self.assertEqual([t for t in TESTS if pattern.search(ids[t])], mine)

    def test_list_ignores_build_output_and_refuses_repeats(self):
        self.assertEqual(ts.parse_list("Building for debugging...\n[1/2] Write a.b/c\nA.B/c()\n"), ["A.B/c()"])
        with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
            ts.parse_list("A.B/c()\nA.B/c()\n")


class Verifying(unittest.TestCase):
    def check(self, change=lambda shards: None):
        shards = [{"shard": i + 1, "of": 3, "exit": 0, "tests": TESTS, "assigned": mine,
                   "results": [[t, "passed", 1.0] for t in mine]}
                  for i, mine in enumerate(ts.assign(TESTS, WEIGHTS, 3)[0])]
        change(shards)
        with tempfile.TemporaryDirectory() as root:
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

    def test_different_lists_fail(self):
        self.assertEqual(self.check(lambda s: s[1].update(tests=TESTS[1:])), 1)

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
