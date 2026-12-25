#!/usr/bin/env bash
# Launch smoke test: run the built app and assert it survives startup.
#
# Catches the class of regression unit tests can't see — crash-on-launch, broken
# entitlements/signing, dyld/link failures — without any flaky UI driving. The app is
# an LSUIElement MenuBarExtra agent, so "alive after N seconds" is the right liveness
# signal; there's no window to assert on.
#
# Usage: scripts/smoke-test.sh [path/to/gbar.app | path/to/gbar.dmg]
#        (default: Derived Debug product)
#
# A .dmg is mounted read-only and the app inside it is launched, so a release checks the
# exact bundle people download. release.yml runs this file from its own commit against older
# tags too, so it must not depend on anything else in the checkout.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
target="${1:-$root/Derived/Build/Products/Debug/gbar.app}"
grace_seconds=10

pid=""
mount=""
cleanup() {
    if [[ -n "$pid" ]]; then
        # disown: bash would otherwise report our own kill as "Terminated" after a pass.
        disown "$pid" 2>/dev/null || true
        kill "$pid" 2>/dev/null || true
    fi
    if [[ -n "$mount" ]]; then
        # The app may need a moment to exit and let go of the volume — retry forced.
        hdiutil detach "$mount" -quiet || { sleep 2; hdiutil detach "$mount" -force -quiet || true; }
    fi
}
trap cleanup EXIT

app="$target"
if [[ "$target" == *.dmg ]]; then
    mountpoint="$(mktemp -d -t gbar-smoke-dmg)"
    hdiutil attach "$target" -readonly -nobrowse -noautoopen -mountpoint "$mountpoint" >/dev/null
    mount="$mountpoint"
    app="$mount/gbar.app"
fi

binary="$app/Contents/MacOS/gbar"
if [[ ! -x "$binary" ]]; then
    echo "::error::app binary not found at $binary — run 'just build' first" >&2
    exit 1
fi

log="$(mktemp -t gbar-smoke)"
"$binary" > "$log" 2>&1 &
pid=$!

for i in $(seq 1 "$grace_seconds"); do
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" || status=$?
        echo "::error::gbar exited after ${i}s with status ${status:-0}" >&2
        echo "--- app output ---" >&2
        cat "$log" >&2
        exit 1
    fi
done

echo "✓ smoke test passed — app alive after ${grace_seconds}s"
