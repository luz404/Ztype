#!/bin/bash
# Offline test of ordered download-source fallback (#12). No network, no install.
set -euo pipefail
project_dir="$(cd "$(dirname "$0")/.." && pwd)"
/usr/bin/python3 "$project_dir/tests/fetch_sources_test.py"
