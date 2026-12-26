#!/usr/bin/env python3
"""Checks which changes let CI reuse a passed run, in a throwaway repository."""

import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "ci" / "passed_run.sh"
FILES = ["Package.swift", "Apps/App.swift", "Tests/A.swift", "script/run.sh", "README.md",
         "AGENTS.md", "Tests/README.md", "docs/PRODUCT.md", "docs/assets/a.png", "skills/x/SKILL.md"]


class PassedRunTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = pathlib.Path(folder.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_SYSTEM="/dev/null")
        for role in ("AUTHOR", "COMMITTER"):
            self.env |= {f"GIT_{role}_NAME": "t", f"GIT_{role}_EMAIL": "t@example.com"}
        self.run_in_repo("git", "init", "-q")
        for path in FILES:
            self.write(path, "first\n")
        self.before = self.commit()

    def run_in_repo(self, *command):
        return subprocess.run(command, cwd=self.repo, env=self.env, check=True,
                              capture_output=True, text=True).stdout.strip()

    def write(self, path, text):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def commit(self):
        self.run_in_repo("git", "add", "-A")
        self.run_in_repo("git", "commit", "-qm", "x")
        key = self.run_in_repo(str(SCRIPT), "key")
        self.assertRegex(key, r"^[0-9a-f]{40,64}$")
        return key

    def test_documents_keep_the_key(self):
        for path in FILES[4:] + ["LICENSE", "docs/new.md"]:
            self.write(path, "second\n")
        (self.repo / "docs/PRODUCT.md").unlink()
        self.assertEqual(self.commit(), self.before)

    def test_every_other_change_makes_a_new_key(self):
        seen = {self.before}
        for path in FILES[:4] + [".github/workflows/ci.yml", "docs/tool.sh", "Tests/other.md",
                                 "Apps/README.md", "new.txt"]:
            self.write(path, "second\n")
            key = self.commit()
            self.assertNotIn(key, seen, path)
            seen.add(key)
        self.run_in_repo("git", "mv", "Tests/A.swift", "Tests/B.swift")
        self.assertNotIn(self.commit(), seen)

    def find(self, gh):
        fake = self.root / "gh"
        fake.write_text("#!/bin/sh\n" + gh)
        fake.chmod(0o755)
        self.env["PATH"] = f"{self.root}{os.pathsep}{os.environ['PATH']}"
        return self.run_in_repo(str(SCRIPT), "find", "o/r")

    def test_find_asks_for_this_code_and_fails_towards_running(self):
        asks = f'case "$2" in *name=passed-code-{self.before}*) echo 7;; */runs/7) echo true;; *) exit 1;; esac\n'
        self.assertEqual(self.find(asks), "7")
        self.assertEqual(self.find('case "$2" in *artifacts*) echo 7;; *) echo false;; esac\n'), "")
        self.assertEqual(self.find("exit 1\n"), "")


if __name__ == "__main__":
    unittest.main()
