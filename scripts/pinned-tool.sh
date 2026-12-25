#!/usr/bin/env bash
# Run a lint/format tool at exactly the version pinned in .mise.toml.
#
# PATH alone can't be trusted for this: Homebrew upgrades on its own, and another SwiftFormat
# or SwiftLint release disagrees with CI about which code is clean. So the mise install wins
# (also in shells where mise isn't activated), and whatever is in PATH only counts when it
# reports the pinned version.
#
# Usage: scripts/pinned-tool.sh <tool> [args…]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
tool="${1:?usage: scripts/pinned-tool.sh <tool> [args…]}"
shift

pinned="$(sed -nE "s/^${tool} *= *\"([^\"]+)\".*/\1/p" "$root/.mise.toml")"
if [[ -z "$pinned" ]]; then
    echo "$tool is not pinned in .mise.toml" >&2
    exit 1
fi

from_mise="$(mise -C "$root" which "$tool" 2>/dev/null || true)"
from_path="$(command -v "$tool" || true)"
for bin in "$from_mise" "$from_path"; do
    if [[ -x "$bin" && "$("$bin" --version 2>/dev/null)" == "$pinned" ]]; then
        exec "$bin" "$@"
    fi
done

echo "$tool $pinned not installed — run 'mise install $tool' (pinned in .mise.toml)" >&2
exit 1
