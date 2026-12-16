"""Sync or verify the locked Python environment used by desktop builds."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import venv


ROOT = Path(__file__).resolve().parents[1]
BACKEND = ROOT / "backend"
UV_VERSION = "0.13.7"  # Also used in ci/linux.Dockerfile.


def find_uv() -> str:
    installed = shutil.which("uv")
    if installed:
        return installed
    # Keep the bootstrap tool outside the environment it will synchronize.
    tools = ROOT / "build" / "tools" / f"uv-{UV_VERSION}-{sys.platform}"
    scripts = tools / ("Scripts" if os.name == "nt" else "bin")
    uv = scripts / ("uv.exe" if os.name == "nt" else "uv")
    if not uv.is_file():
        venv.create(tools, with_pip=True)
        python = scripts / ("python.exe" if os.name == "nt" else "python")
        subprocess.run([python, "-m", "pip", "install", "--disable-pip-version-check",
                        "--only-binary=:all:", f"uv=={UV_VERSION}"], check=True)
    return str(uv)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify the running venv without syncing")
    parser.add_argument("--manifest", type=Path, help="save installed third-party versions")
    args = parser.parse_args()
    if sys.version_info < (3, 11):
        parser.error("Python 3.11+ is required")
    if args.check and sys.prefix == sys.base_prefix:
        parser.error("--check requires the backend virtual environment")

    uv = find_uv()
    # Never let an inherited UV_PROJECT_ENVIRONMENT redirect an exact sync.
    target = Path(sys.prefix) if args.check else BACKEND / ".venv"
    env = {**os.environ, "UV_PROJECT_ENVIRONMENT": str(target)}
    command = [uv, "sync", "--locked", "--extra", "dev", "--python", sys.executable]
    if args.check:
        command.append("--check")
    subprocess.run(command, cwd=BACKEND, env=env, check=True)
    if args.manifest:
        versions = subprocess.check_output(
            [uv, "pip", "freeze", "--python", str(target), "--exclude-editable"],
            cwd=BACKEND, env=env, text=True,
        )
        args.manifest.write_text(versions, encoding="utf-8")


if __name__ == "__main__":
    main()
