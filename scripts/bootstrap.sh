#!/bin/bash
# Restore build inputs only. Never install, register, launch or select an IM.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
exec python3 "$project_dir/scripts/bootstrap_assets.py" "$@"
