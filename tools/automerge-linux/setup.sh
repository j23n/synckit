#!/usr/bin/env bash
# Prepares a Linux checkout so `swift build` and `swift test` work there. Macs don't need this.
#
# automerge-swift ships its Rust core prebuilt for Apple platforms only, and refuses to compile on
# Linux as a reminder of that. This builds the same core from the pinned source into .deps/, and
# removes the reminder in a local, ignored copy of the package (Packages/, `swift package edit`).
set -euo pipefail
cd "$(dirname "$0")/../.."
SWIFT="${SWIFT:-swift}"

[ -d Packages/automerge-swift ] || "$SWIFT" package edit automerge-swift
rm -f Packages/automerge-swift/Sources/Automerge/_AutomergeLinux.swift

mkdir -p .deps
if [ ! -f .deps/libuniffi_automerge.a ]; then
  cargo build --release --manifest-path Packages/automerge-swift/rust/Cargo.toml
  cp Packages/automerge-swift/rust/target/release/libuniffi_automerge.a .deps/
fi
