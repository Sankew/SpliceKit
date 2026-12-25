#!/usr/bin/env python3
"""Run the Python tests in parallel processes: python3 Scripts/test-python.py [-j JOBS] [NAME ...]

The same tests as `python3 -m unittest discover -s Tests`, in less time.
NAME limits the run to test files whose names contain it. Large files are split between processes.
"""
import argparse
import collections
from concurrent.futures import ThreadPoolExecutor
import itertools
import os
from pathlib import Path
import re
import subprocess
import sys
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "Tests"
SHARD = 25
# Compares frame times, so other work on the machine can fail it. Runs last, by itself.
ALONE = "test_livecam_mask_history."


def discover(names):
    """Test IDs by class. Each class keeps its own setUpClass."""
    sys.path.insert(0, str(TESTS))
    classes = collections.defaultdict(list)

    def collect(suite):
        for item in suite:
            if isinstance(item, unittest.TestSuite):
                collect(item)
            elif not names or any(name in type(item).__module__ for name in names):
                classes[type(item)].append(item.id())
    loader = unittest.TestLoader()
    collect(loader.discover(str(TESTS)))
    if loader.errors:
        sys.exit("\n".join(loader.errors))
    return list(classes.values())


def run(tests):
    started = time.monotonic()
    path = os.pathsep.join(filter(None, [str(TESTS), os.environ.get("PYTHONPATH")]))
    result = subprocess.run([sys.executable, "-m", "unittest", *tests], cwd=ROOT, env={**os.environ, "PYTHONPATH": path},
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace")
    ran = re.findall(r"^Ran (\d+) tests? in", result.stdout, re.M)
    skipped = re.findall(r"^OK \(.*?skipped=(\d+)", result.stdout, re.M)
    # A process that stops early, or runs fewer tests than it was given, is a failure.
    complete = bool(ran) and int(ran[-1]) == len(tests)
    return tests, result.returncode == 0 and complete, int(skipped[-1]) if skipped else 0, time.monotonic() - started, result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-j", "--jobs", type=int, default=max(1, (os.cpu_count() or 2) // 2), help="processes (default: half the cores)")
    parser.add_argument("names", nargs="*", metavar="NAME")
    options = parser.parse_args()
    classes = discover(options.names)
    if not classes:
        sys.exit("No tests match.")
    shards = [tests[start:start + SHARD] for tests in classes for start in range(0, len(tests), SHARD)]
    shards.sort(key=len, reverse=True)
    alone = [tests for tests in shards if tests[0].startswith(ALONE)]
    together = [tests for tests in shards if tests not in alone]
    started = time.monotonic()
    failed = skipped = 0
    with ThreadPoolExecutor(max(1, options.jobs)) as pool:
        # map() yields in order, so the last group starts once the pool has finished.
        for tests, ok, skips, seconds, output in itertools.chain(pool.map(run, together), map(run, alone)):
            skipped += skips
            print(f"{'ok  ' if ok else 'FAIL'} {seconds:5.1f}s  {tests[0].split('.')[0]} ({len(tests)})", flush=True)
            if not ok:
                failed += 1
                print(output, flush=True)
    total = sum(map(len, shards))
    print(f"\n{total} tests in {time.monotonic() - started:.1f}s, {skipped} skipped, "
          + (f"{failed} of {len(shards)} processes FAILED" if failed else "all passed"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
