#!/usr/bin/env bash
# Signal P2: builds the host libkb_signal.so for `flutter test` (with the test-only kb_test_panic)
# into build/native/. Run it before `flutter test -j 2`; the machine needs cargo.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cargo build --release --features test-hooks --manifest-path "$root/native/kb_signal/Cargo.toml" \
  --target-dir "$root/native/kb_signal/target/host"
mkdir -p "$root/build/native"
cp "$root/native/kb_signal/target/host/release/libkb_signal.so" "$root/build/native/libkb_signal.so"
echo "built $root/build/native/libkb_signal.so"
