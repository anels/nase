#!/usr/bin/env python3
"""Stand-in for `gh` in review_replay_test.py.

A GraphQL call prints graphql.json and a compare call prints compare-<head>.diff, both read from
the directory named by REPLAY_GH_DIR. Any other call fails.
"""

import os
import pathlib
import sys

args = sys.argv[1:]
root = pathlib.Path(os.environ["REPLAY_GH_DIR"])
if "graphql" in args:
    name = "graphql.json"
elif args[:1] == ["api"] and "..." in args[-1]:
    name = "compare-" + args[-1].split("...")[-1] + ".diff"
else:
    sys.exit("unexpected gh call: " + " ".join(args))
sys.stdout.write((root / name).read_text(encoding="utf-8"))
