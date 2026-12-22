#!/usr/bin/env bash
set -euo pipefail

BASE="${1:?usage: verify-build-version.sh BASE [HEAD]}"
HEAD_REF="${2:-HEAD}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PYTHONPATH="$SCRIPT_DIR" python3 -B - "$BASE" "$HEAD_REF" <<'PYTHON'
import subprocess
import sys
from release import check_build_range

try:
    check_build_range(*sys.argv[1:])
except (ValueError, subprocess.CalledProcessError) as error:
    raise SystemExit(str(error))
PYTHON
