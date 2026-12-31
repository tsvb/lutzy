#!/usr/bin/env bash
#
# ci.sh — the project's CI: debug build, tests, release build, the Xcode app target.
#
# Runs on your Mac and on GitHub (.github/workflows/ci.yml calls it), so there is one list of steps.
#
# Usage:
#   scripts/ci.sh [commit]          # check a commit (default: HEAD)
#   scripts/ci.sh --post [commit]   # ...and mark it on GitHub, where its pull request shows the result
#   scripts/ci.sh --here            # check this directory as it is; what GitHub does
#
# A commit is checked from a clean copy, never from the working tree: a file that was never committed
# builds fine where it was written and nowhere else. The copy is built from nothing every time, which
# takes a minute or two.
#
# RAW files in the main checkout's realworldtest/ are copied in too, so the tests that need a real RAW
# run here. They always skip on GitHub, which has none.
#
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    echo "usage: $0 [--post] [commit] | --here" >&2
    exit 2
}

here="" post="" ref=""
for arg in "$@"; do
    case "$arg" in
        --here) here=1 ;;
        --post) post=1 ;;
        -*) usage ;;
        *) [[ -z "$ref" ]] || usage; ref="$arg" ;;
    esac
done
[[ -z "$here" || -z "$post$ref" ]] || usage

# The steps, in order. `step` is defined for each way of running, below.
steps() {
    step "Debug build" swift build
    step "Tests" swift test
    step "Release build" swift build -c release
    # The sandboxed app target. Hand-written, so this is what notices it falling out of step with the
    # package; signed ad hoc, which needs no certificate.
    step "App build" xcodebuild -project LUTzy.xcodeproj -scheme LUTzy -configuration Release \
        -derivedDataPath build/xcode build
}

toolchain() {
    swift --version 2>/dev/null | head -1
    xcodebuild -version | tr '\n' ' '
    echo "· SDK $(xcrun --sdk macosx --show-sdk-version)"
}

# --- In place -------------------------------------------------------------------------------------

if [[ -n "$here" ]]; then
    step() {
        local name="$1"; shift
        echo "::group::$name"
        if ! "$@"; then
            echo "::endgroup::"
            echo "::error::$name failed"
            exit 1
        fi
        echo "::endgroup::"
    }
    toolchain
    steps
    exit 0
fi

# --- A clean copy of a commit ---------------------------------------------------------------------

sha="$(git rev-parse --verify --quiet "${ref:-HEAD}^{commit}")" || { echo "not a commit: $ref" >&2; exit 2; }

# Mark the commit on GitHub. The context is the name the pull request shows beside the result.
mark() {
    gh api "repos/{owner}/{repo}/statuses/$sha" --silent \
        -f state="$1" -f context="Local CI" -f description="$2" 2>/dev/null
}

if [[ -n "$post" ]] && ! gh api "repos/{owner}/{repo}/commits/$sha" --silent 2>/dev/null; then
    echo "GitHub does not have ${sha:0:7}, or gh is not signed in. Push the commit first." >&2
    exit 2
fi

# Two steps, so that a failed mktemp stops here. Nested, `cd ""` would stay in the repository, and
# `finish` deletes $work.
work="$(mktemp -d "${TMPDIR:-/tmp}/lutzy-ci-XXXXXX")"
work="$(cd "$work" && pwd -P)"
copy="$work/copy"
outcome="Stopped before it finished"
marked=""

# However this ends, the copy goes (it is most of a gigabyte) and the commit is not left pending. The
# logs stay after a failure.
finish() {
    local code=$?
    if [[ $code -eq 0 ]]; then
        rm -rf "${work:?}"
    else
        rm -rf "${copy:?}"
        [[ -z "$marked" ]] || mark failure "$outcome" || echo "Could not mark the commit on GitHub." >&2
    fi
}
trap finish EXIT
trap 'exit 130' INT TERM HUP

# What went wrong, from a log whose last lines are often one compiler command thousands of characters
# long: its `error:` lines, without color codes or the copy's path, or its end if it has none.
report() {
    local errors
    errors="$(sed -E $'s/\x1b\\[[0-9;]*m//g' "$1" | sed "s|$copy/||g" \
        | grep -E '^([^ ]+: )?error: ' | awk '!seen[$0]++ && ++n <= 20' | cut -c1-300)" || true
    echo "${errors:-$(tail -5 "$1" | cut -c1-300)}"
}

step() {
    local name="$1" log started=$SECONDS; shift
    log="$work/$(echo "$name" | tr ' [:upper:]' '-[:lower:]').log"
    printf '  %-15s' "$name"
    if (cd "$copy" && "$@") >"$log" 2>&1; then
        echo "ok      $((SECONDS - started)) s"
        return
    fi
    outcome="$name failed"
    echo "FAILED  $((SECONDS - started)) s"
    echo
    report "$log"
    echo
    echo "Full log: $log"
    exit 1
}

echo "Checking $(git log -1 --format='%h %s' "$sha")"
if [[ "$sha" == "$(git rev-parse HEAD)" && -n "$(git status --porcelain)" ]]; then
    echo "Note: your uncommitted changes are not part of this."
fi
toolchain

mkdir "$copy"
git archive "$sha" | tar -x -C "$copy"
raws="$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")/realworldtest"
if [[ -d "$raws" ]]; then
    # Not a link: FileManager will not list a folder through one, and the tests would quietly skip.
    # -c clones where the disk can, which takes no time or space.
    cp -Rc "$raws" "$copy/realworldtest"
    echo "RAW files: $raws"
else
    echo "RAW files: none, so the tests that need one will skip"
fi
echo

if [[ -n "$post" ]]; then
    mark pending "Running" || { echo "Could not mark the commit on GitHub." >&2; exit 1; }
    marked=1
fi

steps

# "Executed 576 tests, with 27 tests skipped and 0 failures (0 unexpected) in ..." for the whole run
# is the last such line.
tests="$(sed -nE 's/.*Executed ([0-9]+ tests?.*) \([0-9]+ unexpected\).*/\1/p' "$work/tests.log" | tail -1)"
summary="${tests:-no test count}, $SECONDS s"
echo
echo "Passed: $summary"

if [[ -n "$post" ]]; then
    outcome="Passed, but could not be marked"
    mark success "$summary" || { echo "Could not mark the commit on GitHub." >&2; exit 1; }
    echo "Marked ${sha:0:7} on GitHub."
fi
