#!/usr/bin/env bash
# Fixture test for public_guard.sh: every pattern class must still trip, and a
# clean tree must pass, so that editing a pattern cannot silently disable it.
set -uo pipefail
guard="$(cd "$(dirname "$0")" && pwd)/public_guard.sh"
hook="$(cd "$(dirname "$0")/.." && pwd)/.githooks/pre-push"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
cd "$work" && git init -q . && git config user.email t@t && git config user.name t
mkdir scripts && cp "$guard" scripts/public_guard.sh

expect() { # expect <0|1> <description>
  PUBLIC_GUARD_EXTRA="${EXTRA:-}" PUBLIC_GUARD_REQUIRE_EXTRA="${REQUIRE:-}" PUBLIC_GUARD_EXTRA_FILE="${XFILE:-}" \
    bash scripts/public_guard.sh >/dev/null 2>&1; got=$?
  if [[ $got -ne $1 ]]; then echo "FAIL: $2 (exit $got, expected $1)"; exit 1; fi
  echo "ok: $2"
}
reset() { git rm -rq --cached . >/dev/null 2>&1; find . -mindepth 1 -maxdepth 1 ! -name .git ! -name scripts -exec rm -rf {} +; git add scripts; }
add() { mkdir -p "$(dirname "$1")"; printf '%s\n' "$2" > "$1"; git add "$1"; }

reset; add lib/a.ex 'defmodule A, do: nil';                         expect 0 "clean tree passes"
reset; add lib/a.ex "path = \"/Us""ers/someone/x\"";                  expect 1 "personal macOS path"
reset; add lib/a.ex "mail = \"x@gm""ail.com\"";                       expect 1 "personal email"
reset; add lib/a.ex "url = \"http://192.""168.1.5:80\"";               expect 1 "LAN address"
reset; add lib/a.ex "path = \"/ho""me/someone/x\"";                 expect 1 "personal Linux path"
reset; add lib/a.ex "host = \"10.""0.0.7\"";                          expect 1 "private 10.x address"
reset; add lib/a.ex "# fixed in G""C-1234";                            expect 1 "internal issue reference"
reset; add lib/a.ex "# see g""c2727 run";                               expect 1 "internal issue reference without hyphen"
reset; add lib/a.ex "branch g""c/6835-x";                               expect 1 "internal branch name"
for a in CLAUDE.md AGENTS.md .claude/x .serena/x .planning/x .cursor/x .swarm/x; do
  reset; add "$a" 'x';                                                 expect 1 "AI-tool artefact $a"
done
reset; add _bmad-output/x.md 'x';                                      expect 1 "planning artefact"
reset; add PARITY_AUDIT.md 'x';                                        expect 1 "root working paper"
reset; add lib/a.ex 'client = "Acmecorp"'; EXTRA='acmecorp'            expect 1 "extra (secret) pattern"
reset; add lib/a.ex 'client = "Acmecorp"'; EXTRA=$' acmecorp \r'      expect 1 "extra pattern with CR and padding still matches"
EXTRA=''
reset; add "lib/odd \"näme\".ex" "path = \"/Us""ers/someone/x\"";        expect 1 "file with special characters in its name"
reset; add lib/a.ex "defmodule A, do: nil"; EXTRA="("                    expect 1 "invalid pattern fails closed"
reset; add lib/a.ex "ip = \"192.""168.1.1\" # public-guard: allow (fixture)";   expect 0 "allow marker exempts its own line"
lan="192.""168.1.1"
reset; add lib/a.ex "# public-guard: allow (fixture)"$'\n'"ip = \"$lan\"";                 expect 0 "allow marker on the line above exempts"
reset; add lib/a.ex "# public-guard: allow (fixture)"$'\n\n'"ip = \"$lan\"";             expect 1 "allow marker two lines above does not exempt"
reset; add lib/a.ex "host = \"172.""16.4.2\"";                        expect 1 "private 172.16/12 address"
reset; add lib/a.ex "host = \"172.""32.4.2\"";                        expect 0 "public 172.32.x is not private"
reset; add lib/a.ex "a = \"$lan\" # public-guard: allow (fixture)"$'\n'"b = \"$lan\"";   expect 1 "trailing marker does not exempt the next line"
reset; add lib/a.ex "# public-guard: allow"$'\n'"ip = \"$lan\"";                            expect 1 "marker without a reason does not exempt"
reset; add lib/a.ex "# public-guard: allow"; add lib/b.ex "ip = \"192.""168.1.1\""; expect 1 "allow marker does not exempt other lines"
reset; add lib/a.ex 'c = "Acmecorp" # public-guard: allow (fixture)'; EXTRA='acmecorp' expect 1 "allow marker never exempts an extra pattern"
EXTRA=''
reset; add lib/a.ex 'defmodule A, do: nil'; REQUIRE=1                     expect 1 "required extras missing fails"
reset; add lib/a.ex 'defmodule A, do: nil'; EXTRA='acmecorp'             expect 0 "required extras present passes"
REQUIRE=''; EXTRA=''
reset; add lib/a.ex 'defmodule A, do: nil'; XFILE="$work/missing.txt"    expect 1 "unreadable extras file fails"
XFILE=''
reset; add READINESS.md "x"; add DEVELOPMENT.md "y";                    expect 0 "READINESS and DEVELOPMENT are standard files"
EXTRA="acmecorp"
reset;                                                                  expect 1 "an empty file list is not a clean scan"
EXTRA=""

# pre-push hook: every pushed commit is scanned, not only the tip.
reset; add lib/a.ex 'defmodule A, do: nil'; git commit -qm base; base=$(git rev-parse HEAD)
add lib/a.ex "host = \"$lan\""; git commit -qm leak
add lib/a.ex 'defmodule A, do: nil'; git commit -qm fix
cp "$hook" scripts/pre-push
hookrun() { echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $1" | \
  PUBLIC_GUARD_EXTRA_FILE="$work/x.txt" bash scripts/pre-push origin >/dev/null 2>&1; }
printf 'acmecorp\r\n' > "$work/x.txt"   # CRLF extras file must still load
hookrun "$base"; got=$?; [[ $got -eq 1 ]] || { echo "FAIL: hook misses a leak in an intermediate commit (exit $got)"; exit 1; }; echo "ok: hook scans intermediate commits"
hookrun deadbeefdeadbeefdeadbeefdeadbeefdeadbeef; got=$?; [[ $got -eq 1 ]] || { echo "FAIL: hook skips a range whose remote sha is unknown (exit $got)"; exit 1; }; echo "ok: hook scans when the remote sha is unknown"
hookrun "$(git rev-parse HEAD~1)"; got=$?; [[ $got -eq 0 ]] || { echo "FAIL: hook rejects a clean range (exit $got)"; exit 1; }; echo "ok: hook passes a clean range"
# Git exports GIT_DIR to hooks (pushing from a linked worktree, for one). The tip adds
# a file the earlier commit lacks; the guard must scan each commit's own tree, not
# the pushing checkout's index.
add lib/b.ex 'defmodule B, do: nil'; git commit -qm later
echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $(git rev-parse HEAD~2)" | \
  GIT_DIR="$(git rev-parse --absolute-git-dir)" PUBLIC_GUARD_EXTRA_FILE="$work/x.txt" bash scripts/pre-push origin >/dev/null 2>&1
got=$?; [[ $got -eq 0 ]] || { echo "FAIL: hook with an inherited GIT_DIR rejects a clean range (exit $got)"; exit 1; }; echo "ok: hook ignores an inherited GIT_DIR"
# An inherited GIT_INDEX_FILE must neither hide a leak (the per-commit worktree's index
# left empty, so nothing is scanned) nor be rewritten by the hook's checkouts.
echo "refs/heads/main $(git rev-parse HEAD) refs/heads/main $base" | \
  GIT_DIR="$(git rev-parse --absolute-git-dir)" GIT_INDEX_FILE="$work/custom-index" \
  PUBLIC_GUARD_EXTRA_FILE="$work/x.txt" bash scripts/pre-push origin >/dev/null 2>&1
got=$?; [[ $got -eq 1 ]] || { echo "FAIL: hook with an inherited GIT_INDEX_FILE misses a leak (exit $got)"; exit 1; }
[[ ! -e "$work/custom-index" ]] || { echo "FAIL: hook wrote through an inherited GIT_INDEX_FILE"; exit 1; }
echo "ok: hook ignores an inherited GIT_INDEX_FILE"
: > "$work/x.txt"   # readable but empty
hookrun "$(git rev-parse HEAD~1)"; got=$?; [[ $got -eq 1 ]] || { echo "FAIL: hook runs without extras (exit $got)"; exit 1; }; echo "ok: hook requires extras"
rm -f "$work/x.txt"
echo "public_guard_test: all passed"
