#!/usr/bin/env python3
"""Runs jackbridge-xrun-watcher against a fake journal, in both jack2 log formats.

The watcher reads jack2's log text. If it stops matching, nothing fails: it
counts too few dropouts.
"""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

WATCHER = Path(__file__).parent / "bin" / "jackbridge-xrun-watcher"

STOCK = "JackRingBuffer::Read : producer too slow, missing frames = 64"
FORK = "JackRingBuffer::Write : consumer too slow, skip frames = 64; failures since last report = %d"

# The last write is split, and the sleep lets the watcher flush its file.
JOURNALCTL = """#!{python}
import sys, time
for part in {parts!r}:
    sys.stdout.write(part)
    sys.stdout.flush()
    time.sleep(0.2)
time.sleep(1.5)
"""


def run(*parts: str) -> tuple[int, int]:
    """Returns the dropouts and the link restarts that the watcher recorded."""
    with tempfile.TemporaryDirectory() as tmp:
        for name, text in (
            ("journalctl", JOURNALCTL.format(python=sys.executable, parts=parts)),
            ("jack_lsp", "#!/bin/sh\necho netadapter:capture_1\n"),
        ):
            Path(tmp, name).write_text(text)
            Path(tmp, name).chmod(0o755)
        xruns, link = Path(tmp, "xruns"), Path(tmp, "link")
        env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}"}
        subprocess.run(
            [sys.executable, WATCHER, xruns, link], env=env, stderr=subprocess.DEVNULL, timeout=20
        )
        count = sum(int(line.split()[1]) for line in xruns.read_text().splitlines())
        return count, int(link.read_text().split()[1])


class XrunWatcherTest(unittest.TestCase):
    def test_stock_format_counts_lines(self):
        self.assertEqual(run((STOCK + "\n") * 300), (300, 0))

    def test_fork_format_adds_reported_failures(self):
        self.assertEqual(run(FORK % 1 + "\n" + FORK % 200 + "\n"), (201, 0))

    def test_line_split_across_writes(self):
        line = FORK % 319 + "\n"
        self.assertEqual(run(line[:-3], line[-3:]), (319, 0))

    def test_link_restart_is_not_a_dropout(self):
        self.assertEqual(run("NetAdapter is restarted\n"), (0, 1))


if __name__ == "__main__":
    unittest.main()
