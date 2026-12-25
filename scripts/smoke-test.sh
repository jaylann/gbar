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

# Print why the app crashed. A Release build says nothing on stderr, and on a CI runner the crash
# report is gone with the machine. macOS writes it a few seconds after the crash. Best-effort.
print_crash_report() {
    local report="" query
    for _ in $(seq 1 15); do
        report="$(find "$HOME/Library/Logs/DiagnosticReports" -name 'gbar-*.ips' -newer "$log" 2>/dev/null | head -1 || true)"
        [[ -n "$report" ]] && break
        sleep 1
    done
    if [[ -z "$report" ]]; then
        # GitHub's runners don't write one: launch again under the debugger and print where it stops.
        # Needs get-task-allow, which the ad-hoc build has and a notarized one doesn't.
        echo "--- no crash report, running under lldb ---" >&2
        lldb --batch -o run -k "bt 40" -k quit -- "$binary" >&2 2>&1 &
        local debugger=$!
        for _ in $(seq 1 45); do kill -0 "$debugger" 2>/dev/null || break; sleep 1; done
        kill "$debugger" 2>/dev/null || true
        return 0
    fi
    echo "--- crash report ---" >&2
    # The first line is a header, the rest is one JSON object.
    # shellcheck disable=SC2016 # jq variables, not shell ones
    query='.usedImages as $images
        | def frame: "  \($images[.imageIndex].name // "?")  \(.symbol // "+\(.imageOffset)")";
        "exception: \(.exception)", "termination: \(.termination)", "info: \(.asi)",
        "last exception:", (.lastExceptionBacktrace // [] | .[:25][] | frame),
        "crashed thread:", (.threads[.faultingThread].frames[:30][] | frame)'
    tail -n +2 "$report" | jq -r "$query" >&2 || head -c 6000 "$report" >&2
}

binary="$app/Contents/MacOS/gbar"
if [[ ! -x "$binary" ]]; then
    echo "::error::app binary not found at $binary — run 'just build' first" >&2
    exit 1
fi

log="$(mktemp -t gbar-smoke)"
# With this set, what the app and AppKit log also reaches stderr. An uncaught AppKit exception says
# what went wrong only there.
OS_ACTIVITY_DT_MODE=YES "$binary" > "$log" 2>&1 &
pid=$!

for i in $(seq 1 "$grace_seconds"); do
    sleep 1
    if ! kill -0 "$pid" 2>/dev/null; then
        wait "$pid" || status=$?
        echo "::error::gbar exited after ${i}s with status ${status:-0}" >&2
        echo "--- app output ---" >&2
        tail -n 80 "$log" | cut -c1-1000 >&2
        print_crash_report
        exit 1
    fi
done

echo "✓ smoke test passed — app alive after ${grace_seconds}s"
