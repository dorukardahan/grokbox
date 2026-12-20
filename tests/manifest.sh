#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
python3 -m py_compile manifest.py
python3 -m unittest discover -s tests -p test_manifest.py -v
