#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v xcodegen >/dev/null 2>&1; then
  cat >&2 <<'EOF'
✗ xcodegen not found on PATH.

Install it with Homebrew:

    brew install xcodegen

XcodeGen reads project.yml and regenerates Installory.xcodeproj. The project
itself is gitignored; project.yml is the source of truth.
EOF
  exit 1
fi

if [ ! -f project.yml ]; then
  echo "✗ project.yml not found in $(pwd) — are you in the repo root?" >&2
  exit 1
fi

xcodegen generate

# The generated project has no lock file of its own, so Xcode would take the
# newest GRDB 7.10.x. Give it the version the Core package is tested with.
lock_dir="Installory.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$lock_dir"
cp Installory/Package.resolved "$lock_dir/Package.resolved"

echo "✓ Installory.xcodeproj regenerated"
