"""Bootstrap the vendored Raven CLI and prepare the checkout's build output."""

import argparse
import os
from pathlib import Path
import subprocess
import tempfile

from odin_paths import build_dir


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("prepare", "migrate"))
    args = parser.parse_args()
    project = Path(__file__).resolve().parents[1]
    with tempfile.TemporaryDirectory(prefix="run.", dir=build_dir(project)) as scratch:
        env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
        bootstrap = str(Path(scratch) / "raven")
        for command in (
            ["odin", "build", "vendor/raven/cli", "-out:" + bootstrap],
            [bootstrap, "builds", args.action, "--project", "."],
            [bootstrap, "install", ".raven"],
        ):
            result = subprocess.run(command, cwd=project, env=env)
            if result.returncode:
                return result.returncode
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
