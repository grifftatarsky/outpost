#!/bin/bash
#
# Everything CI runs, run on this Mac, ending in a short digest of what failed.
#
# Every step runs even when an earlier one fails, so one run finds every kind of fault at once: a
# package suite that does not compile says nothing about whether the app does. The full output of
# each step is kept as a log. The digest keeps only the errors, the failed tests, and the warnings in
# files this branch changed; it is printed at the end and copied to the clipboard, so it can be
# pasted straight back into the session that asked for the run.
#
# Usage: Scripts/check-all.sh [simulator-name]              run everything (default: outpost-alpha)
#        Scripts/check-all.sh --only STEP[,STEP] [simulator] run only those steps, e.g. app-suite
#        Scripts/check-all.sh --digest                      read the last run's logs again
#
# The scan steps (thread-sanitizer, address-sanitizer, vulnerabilities) run only when named;
# Scripts/scan.sh names them. CHECK_LOGS moves the logs, so a scan keeps its own.

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root" || exit 1

logs="${CHECK_LOGS:-${TMPDIR:-/tmp}/carpenter-check}"
digest="$logs/digest.txt"
base="$(git merge-base HEAD origin/main 2>/dev/null || git merge-base HEAD main 2>/dev/null || true)"
changed="$([ -n "$base" ] && git diff --name-only "$base" HEAD -- '*.swift')"

faults() {
    python3 - "$1" "$2" "$changed" <<'PY'
import re
import sys

log, outcome = sys.argv[1], sys.argv[2]
changed = [path for path in sys.argv[3].splitlines() if path]
escape = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
lines = [escape.sub("", line) for line in open(log, errors="replace").read().splitlines()]

header = re.compile(r"^(/\S+?):\d+(?::\d+)?: (error|warning): ")
continues = re.compile(r"^(\s|\d|\||\[#|:)")
test_fault = re.compile(
    r"recorded an issue|Test run with .* failed|Suite .* failed|error: -\[|Test [Cc]ase .* failed|"
    r"^Failing test: |^Failing tests:|"
    r"Executed \d+ tests?, with [1-9]|Fatal error|Assertion failed|Precondition failed|"
    r"unexpected signal|crashed|\*\* (BUILD|TEST) FAILED \*\*|Testing failed:|"
    r"The following build commands failed|Undefined symbols|^ld: |^error: (?!SwiftCompile)|"
    r"WARNING: ThreadSanitizer|ERROR: AddressSanitizer|^SUMMARY: \w+Sanitizer|runtime error: "
)
crash = re.compile(r"^Stack dump:|^\d+\.\s+While |PLEASE submit a bug report|failed due to signal|\S: error: ")
generic = re.compile(r"^error: (Build failed|fatalError)\s*$")

out, seen = [], set()
specific = False
index = 0
while index < len(lines):
    line = lines[index]
    match = header.match(line)
    if match:
        path, kind = match.group(1), match.group(2)
        block = [line]
        index += 1
        while index < len(lines) and continues.match(lines[index]) and len(block) < 25:
            block.append(lines[index])
            index += 1
        mine = any(path.endswith("/" + name) for name in changed)
        wanted = mine if kind == "warning" else outcome == "failed"
        if wanted and line not in seen:
            seen.add(line)
            out.extend(block)
            specific = specific or kind == "error"
        continue
    if (
        outcome == "failed" and line not in seen
        and ((len(line) < 400 and test_fault.search(line)) or crash.search(line))
    ):
        seen.add(line)
        out.append(line[:400])
        specific = specific or not generic.match(line)
        index += 1
        taken = 0
        while (
            index < len(lines) and taken < 8 and len(lines[index]) < 400
            and not re.match(r"^\S*\s*(Test|Suite)\b|^\s*$", lines[index])
            and not header.match(lines[index])
        ):
            out.append(lines[index])
            index += 1
            taken += 1
        continue
    index += 1

if outcome == "failed" and not specific:
    out += [f"(nothing above names a cause; the last lines of {log}:)"] + [line[:400] for line in lines[-60:]]
print("\n".join(out[:200]))
if len(out) > 200:
    print(f"… {len(out) - 200} more lines in {log}")
PY
}

outcomes() {
    if [ -f "$logs/outcomes" ]; then
        cat "$logs/outcomes"
    elif [ -f "$digest" ]; then
        sed -n '/^=== summary ===$/,$p' "$digest" | awk '$1 == "passed" || $1 == "FAILED" { print $1, $2 }'
    fi
}

header() {
    if [ -f "$logs/header" ]; then
        cat "$logs/header"
    elif [ -f "$digest" ]; then
        sed -n '1,/^$/p' "$digest" | grep -v '^$'
    fi
}

summary() {
    if [ -f "$logs/summary" ]; then
        cat "$logs/summary"
    elif [ -f "$digest" ]; then
        sed -n '/^=== summary ===$/,$p' "$digest" | tail -n +2
    fi
}

write_digest() {
    local listed outcome name found
    listed="$(outcomes)"
    {
        header
        while read -r outcome name; do
            [ -f "$logs/$name.log" ] || continue
            if [ "$outcome" = FAILED ]; then
                printf '\n=== %s ===\n' "$name"
                faults "$logs/$name.log" failed
            else
                found="$(faults "$logs/$name.log" passed)"
                [ -n "$found" ] &&
                    printf '\n=== %s passed, with warnings in files this branch changed ===\n%s\n' "$name" "$found"
            fi
        done <<<"$listed"
        printf '\n=== summary ===\n'
        summary
    } >"$digest.new"
    mv "$digest.new" "$digest"
}

wants() { [ -z "$only" ] || [[ "$only" == *",$1,"* ]]; }

run() {
    local name="$1"
    shift
    wants "$name" || return 0
    printf '%-18s' "$name"
    local started=$SECONDS outcome=passed
    "$@" >"$logs/$name.log" 2>&1 || outcome=FAILED
    printf '%-8s %4ss\n' "$outcome" $((SECONDS - started))
    printf '%s %s\n' "$outcome" "$name" >>"$logs/outcomes"
    printf '%-8s %s\n' "$outcome" "$name" >>"$logs/summary"
    [ "$outcome" = passed ]
}

skip() {
    wants "$1" || return 0
    printf '%-18sskipped  (%s)\n' "$1" "$2"
    printf '%-8s %s (%s)\n' skipped "$1" "$2" >>"$logs/summary"
}

package_suite() { (cd Packages/Carpenter && swift test); }
build_for() {
    xcodebuild build -workspace Carpenter.xcworkspace -scheme Carpenter -destination "$1" \
        CODE_SIGNING_ALLOWED=NO -quiet
}
app_suite() {
    local bundle="$logs/app-suite.xcresult"
    xcodebuild test -workspace Carpenter.xcworkspace -scheme Carpenter \
        -destination "platform=iOS Simulator,id=$1" -only-testing:CarpenterTests -resultBundlePath "$bundle" &&
        return 0
    local status=$?
    xcrun xcresulttool get test-results summary --path "$bundle" >"$logs/app-suite-summary.json" 2>/dev/null
    python3 - "$logs/app-suite-summary.json" <<'PY'
import json
import sys

try:
    summary = json.load(open(sys.argv[1]))
except (OSError, ValueError):
    sys.exit()
for failure in summary.get("testFailures", []):
    print(f"Failing test: {failure.get('testName')} in {failure.get('targetName')}: {failure.get('failureText')}")
PY
    return $status
}
release_leaves() {
    ./Scripts/check-release-leaves.sh "$1" && return 0
    local status=$?
    cat /tmp/release-check-build.log 2>/dev/null
    return $status
}
in_parts() {
    local skipped="$1" parts="${SCAN_PARTS:-8}" listed suites part pattern output count ran=0 failed=0
    shift
    (cd Packages/Carpenter && swift build --build-tests "$@") || return
    listed="$(cd Packages/Carpenter && swift test list --skip-build "$@" | grep -E '^[A-Za-z]+Tests\.')" || return
    listed="$(grep -vE "$skipped" <<<"$listed")"
    suites="$(cut -d/ -f1 <<<"$listed" | sort -u)"
    for ((part = 0; part < parts; part++)); do
        pattern="$(awk -v part="$part" -v parts="$parts" 'NR % parts == part' <<<"$suites" |
            sed 's/[.()]/\\&/g' | paste -sd'|' -)"
        [ -n "$pattern" ] || continue
        output="$(mktemp)"
        (cd Packages/Carpenter && swift test --skip-build "$@" --filter "^($pattern)(/|\$)" --skip "$skipped") 2>&1 |
            tee "$output"
        [ "${PIPESTATUS[0]}" -eq 0 ] || failed=1
        count="$(sed -nE 's/.*Test run with ([0-9]+) tests? in .*/\1/p' "$output" | tail -1)"
        ran=$((ran + ${count:-0}))
        rm -f "$output"
    done
    printf 'ran %s of %s tests in %s parts\n' "$ran" "$(wc -l <<<"$listed" | tr -d ' ')" "$parts"
    if [ "$ran" -ne "$(wc -l <<<"$listed")" ]; then
        printf 'error: the parts did not run every test that was listed\n'
        return 1
    fi
    return "$failed"
}
sanitized_suite() {
    local scratch=".build/sanitize-$1" runtime="$2" flags=() sanitizer
    shift 2
    for sanitizer in "$@"; do flags+=("--sanitize=$sanitizer"); done
    local timed
    timed="$(python3 Scripts/tests-tagged.py timing)" || return
    in_parts "$timed" --scratch-path "$scratch" "${flags[@]}" || return
    local binary="Packages/Carpenter/$scratch/debug/CarpenterKitTests.xctest/Contents/MacOS/CarpenterKitTests"
    if ! otool -L "$binary" 2>&1 | grep -q "$runtime"; then
        printf 'error: %s is not linked into %s, so a clean run proves nothing\n' "$runtime" "$binary"
        return 1
    fi
    printf 'linked: %s\n' "$runtime"
}
simulator_udid() {
    local devices
    devices="$(xcrun simctl list devices available --json 2>/dev/null)"
    local found
    found="$(python3 .github/scripts/pick-simulator.py "$1" <<<"$devices")"
    if [ -z "$found" ] && [ "$2" = default ]; then
        found="$(python3 .github/scripts/pick-simulator.py <<<"$devices")"
    fi
    printf '%s' "$found"
}

only=""
if [ "${1:-}" = "--only" ]; then
    only=",${2:-},"
    shift 2
fi

if [ "${1:-}" = "--digest" ]; then
    if [ ! -d "$logs" ]; then
        printf 'There is no earlier run in %s.\n' "$logs"
        exit 1
    fi
else
    simulator="${1:-outpost-alpha}"
    chosen="$([ -n "${1:-}" ] && echo named || echo default)"
    rm -rf "$logs"
    mkdir -p "$logs"
    {
        printf 'branch %s at %s\n' "$(git rev-parse --abbrev-ref HEAD)" "$(git rev-parse --short HEAD)"
        xcodebuild -version 2>/dev/null | head -1
        [ -n "$(git status --porcelain)" ] && printf 'the working tree has uncommitted changes\n'
    } >"$logs/header"

    run package-suite package_suite
    run lint ./Scripts/lint-branding.sh
    run copy-markers python3 Scripts/copy-review.py check
    run build-macos build_for "platform=macOS"
    udid=""
    if wants app-suite || wants release-leaves || { [ -n "$only" ] && wants vulnerabilities; }; then
        udid="$(simulator_udid "$simulator" "$chosen")"
    fi
    if ! run build-ios build_for "generic/platform=iOS Simulator"; then
        skip app-suite "the iOS build failed"
        skip release-leaves "the iOS build failed"
    elif [ -z "$udid" ]; then
        skip app-suite "no simulator named $simulator"
        skip release-leaves "no simulator named $simulator"
    else
        run app-suite app_suite "$udid"
        run release-leaves release_leaves "$udid"
    fi

    if [ -n "$only" ]; then
        run thread-sanitizer sanitized_suite thread libclang_rt.tsan thread
        run address-sanitizer sanitized_suite address-undefined libclang_rt.asan address undefined
        if [ -n "$udid" ]; then
            run vulnerabilities ./Scripts/scan-for-vulnerabilities.sh "$udid"
        else
            skip vulnerabilities "no simulator named $simulator"
        fi
    fi
fi

write_digest
printf '\n'
cat "$digest"
printf '\nFull logs: %s\n' "$logs"
if command -v pbcopy >/dev/null; then
    pbcopy <"$digest"
    printf 'The digest is on the clipboard.\n'
fi
case "$(summary)" in *FAILED*) exit 1 ;; esac
