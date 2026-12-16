#!/usr/bin/env bash
set -euo pipefail

project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
backend_root="$project_root/backend"
python_command="${PYTHON:-python3}"

"$python_command" "$project_root/tool/backend_env.py"
"$backend_root/.venv/bin/python" -m pytest -q "$backend_root"

echo "Backend environment ready: $backend_root/.venv/bin/python"
