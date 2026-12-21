#!/usr/bin/env bash
# Keep the archived image and the independent trace outside version control.
set -euo pipefail
cd "$(dirname "$0")/.."
export REKURSIV_ST80_DIR="${REKURSIV_ST80_DIR:-$PWD/artifacts/st80}"
for f in VirtualImage trace2; do
    test -r "$REKURSIV_ST80_DIR/$f" || { echo "Missing $REKURSIV_ST80_DIR/$f" >&2; exit 1; }
done
cargo test --release --locked -p rekursiv-emulator --no-default-features \
    --test startup --test guest_counter -- --ignored
