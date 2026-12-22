#!/usr/bin/env bash
# install.sh must not replace a file with a symlink to itself when the target path already resolves to the source
# through a parent-directory symlink (the 10-22 ~/.config/claude-seat incident), must still link ordinary files, and
# must never link .github/ (repo CI metadata) in a full install, --link-only, or --link-only --paths-from.
# Hermetic: the installer under test (INSTALL_SH, default ../install.sh) is COPIED into a disposable fixture repo (it
# resolves its repo root from its own path); every run gets its own HOME; git identity and config are test-local.
# Every assertion is recorded independently; exit 1 if any failed.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
INSTALL_SH=${INSTALL_SH:-$here/install.sh}
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid \
  GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1"; fail=1; }
check() { local l="$1"; shift; if "$@"; then ok "$l"; else bad "$l"; fi; }

# fixture repo: seat file, ordinary control file, synthetic workflow; commit c1
r="$t/repo"
mkdir -p "$r/.config/seat" "$r/.github/workflows"
cp "$INSTALL_SH" "$r/install.sh"; chmod 755 "$r/install.sh"
printf '{"a":1}\n' > "$r/.config/seat/s.json"
printf 'keep\n' > "$r/keep.txt"
printf 'name: fixture\n' > "$r/.github/workflows/dotfiles.yml"
git init -q "$r" && git -C "$r" add -A && git -C "$r" commit -q -m c1 || bad "fixture commit c1"
c1=$(git -C "$r" rev-parse HEAD)

run() { # run <home> args...: sets out err rc
  local h="$1"; shift
  out=$(cd "$t" && env HOME="$h" XDG_STATE_HOME="$h/.local/state" FLEET_SYNC_RETIRED="$t/no-retired.tsv" \
    bash "$r/install.sh" "$@" 2>"$t/err"); rc=$?
  err=$(cat "$t/err")
}
need_ok() { [ "$rc" = 0 ] && ok "$1: install succeeds" || { bad "$1: install rc=$rc"; printf '%s\n%s\n' "$out" "$err"; }; }
no_github() { # $1=home $2=label
  check "$2: no .github in HOME" bash -c '[ ! -e "$1/.github" ] && [ ! -L "$1/.github" ]' _ "$1"
  check "$2: no output line names /.github/" bash -c '! grep -q "/\.github/" <<<"$1"' _ "$out"
}

# 1. full install: same-inode guard, ordinary link, .github excluded
h="$t/h-full"; mkdir -p "$h/.config"; ln -s "$r/.config/seat" "$h/.config/seat"
check "seat: home path is the repo file before install" [ "$h/.config/seat/s.json" -ef "$r/.config/seat/s.json" ]
ino0=$(stat -c %i "$r/.config/seat/s.json")
run "$h"; need_ok full
check "seat: repo file still a regular file" bash -c '[ -f "$1" ] && [ ! -L "$1" ]' _ "$r/.config/seat/s.json"
check "seat: repo file keeps its inode" [ "$(stat -c %i "$r/.config/seat/s.json")" = "$ino0" ]
check "seat: home path still the repo file" [ "$h/.config/seat/s.json" -ef "$r/.config/seat/s.json" ]
check "seat: home parent still a symlink" [ -L "$h/.config/seat" ]
check "seat: content intact" [ "$(cat "$h/.config/seat/s.json" 2>/dev/null)" = '{"a":1}' ]
check "seat: no backup in fixture or HOME" bash -c '! find "$1" "$2" -name "*.bak.*" | grep -q .' _ "$r" "$h"
check "seat: no linked/backed up line" bash -c '! grep -Eq "^(linked|backed up): .*/seat/s\.json" <<<"$1"' _ "$out"
check "full: ordinary keep.txt linked to fixture" bash -c '[ -L "$1" ] && [ "$1" -ef "$2" ]' _ "$h/keep.txt" "$r/keep.txt"
no_github "$h" full

# 2. --link-only on a fresh HOME
h="$t/h-lo"; mkdir -p "$h"
run "$h" --link-only; need_ok link-only
check "link-only: ordinary keep.txt linked to fixture" bash -c '[ -L "$1" ] && [ "$1" -ef "$2" ]' _ "$h/keep.txt" "$r/keep.txt"
no_github "$h" link-only

# 3. --link-only --paths-from c1 c2: a real delta (workflow changed + added.txt), diff path used (no fallback)
printf 'on: pull_request\n' >> "$r/.github/workflows/dotfiles.yml"; printf 'added\n' > "$r/added.txt"
git -C "$r" add -A && git -C "$r" commit -q -m c2 || bad "fixture commit c2"
c2=$(git -C "$r" rev-parse HEAD)
check "fixture delta c1..c2 names the workflow and added.txt" bash -c \
  'd=$(git -C "$1" diff --name-only "$2" "$3") && grep -qx .github/workflows/dotfiles.yml <<<"$d" && grep -qx added.txt <<<"$d"' _ "$r" "$c1" "$c2"
h="$t/h-pf"; mkdir -p "$h"
run "$h" --link-only --paths-from "$c1" "$c2"; need_ok paths-from
check "paths-from: diff used, no fallback to the full walk" bash -c '! grep -q "falling back" <<<"$1"' _ "$err"
check "paths-from: added.txt linked to fixture" bash -c '[ -L "$1" ] && [ "$1" -ef "$2" ]' _ "$h/added.txt" "$r/added.txt"
check "paths-from: unchanged keep.txt not linked" bash -c '[ ! -e "$1" ] && [ ! -L "$1" ]' _ "$h/keep.txt"
no_github "$h" paths-from

exit $fail
