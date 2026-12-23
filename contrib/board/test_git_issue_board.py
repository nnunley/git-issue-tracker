#!/usr/bin/env python3
"""End-to-end checks for git-issue-board.py against a scratch repository.

Uses the git-issue in this checkout's bin/, so `make test-board` tests the
board against the tool it ships with.
"""
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
BOARD = os.path.join(HERE, "git-issue-board.py")
ENV = dict(os.environ,
           PATH=os.path.join(ROOT, "bin") + os.pathsep + os.environ["PATH"],
           GIT_AUTHOR_NAME="Board Test", GIT_AUTHOR_EMAIL="board@example.com",
           GIT_COMMITTER_NAME="Board Test", GIT_COMMITTER_EMAIL="board@example.com")


def run(cwd, *args):
    return subprocess.run(args, cwd=cwd, env=ENV, capture_output=True, text=True)


def issue(repo, *args):
    out = run(repo, "git", "issue", "--porcelain", "create", *args)
    assert out.returncode == 0, out.stderr
    return out.stdout.strip().splitlines()[-1]


class BoardTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = self.tmp.name
        run(self.repo, "git", "init", "-q")
        run(self.repo, "git", "commit", "-q", "--allow-empty", "-m", "init")
        self.out = os.path.join(self.repo, "board.html")

    def tearDown(self):
        self.tmp.cleanup()

    def render(self):
        res = run(self.repo, sys.executable, BOARD, "--repo", self.repo, "-o", self.out)
        self.assertEqual(res.returncode, 0, res.stderr)
        with open(self.out, encoding="utf-8") as f:
            return f.read()

    def test_renders_issues_and_comments(self):
        a = issue(self.repo, "First issue")
        issue(self.repo, "Second issue")
        self.assertEqual(run(self.repo, "git", "issue", "comment", a, "a real comment").returncode, 0)
        html = self.render()
        self.assertIn("First issue", html)
        self.assertIn("Second issue", html)
        self.assertIn("a real comment", html)

    def test_description_with_comments_line_does_not_crash(self):
        # A description line reading "Comments:" passed the old guard, which
        # then split on the full underlined header and raised IndexError.
        issue(self.repo, "Notes issue", "--description=Plan\nComments:\nnone yet")
        html = self.render()
        self.assertIn("Notes issue", html)


if __name__ == "__main__":
    unittest.main()
