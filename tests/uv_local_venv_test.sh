#!/usr/bin/env bash
# Tests for bin/.local/bin/uv-local-venv.
#
# `uv` is replaced by a fake that only records its arguments and cwd, and the
# venv home is redirected into a sandbox, so nothing here touches a real
# environment or the network.
#
#   ./tests/uv_local_venv_test.sh
set -u

SCRIPT="${SCRIPT:-$(cd "$(dirname "$0")/.." && pwd)/bin/.local/bin/uv-local-venv}"
PASS=0
FAIL=0

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }

t_ok()  { PASS=$((PASS + 1)); green "  ok   $1"; }
t_bad() { FAIL=$((FAIL + 1)); red   "  FAIL $1"; [ $# -gt 1 ] && printf "       %s\n" "$2"; }

check_eq() { # label want got
  if [ "$2" = "$3" ]; then t_ok "$1"; else t_bad "$1" "want [$2] got [$3]"; fi
}
check_contains() { # label needle haystack
  case "$3" in *"$2"*) t_ok "$1" ;; *) t_bad "$1" "[$2] not found in: $3" ;; esac
}

SANDBOX="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$SANDBOX"' EXIT

FAKE_UV="$SANDBOX/fake-uv"
cat > "$FAKE_UV" <<'EOF'
#!/usr/bin/env bash
echo "$PWD|$*" >> "$FAKE_CALLS"
EOF
chmod +x "$FAKE_UV"

export FAKE_CALLS="$SANDBOX/calls"
export UV_LOCAL_VENV_HOME="$SANDBOX/venvs"
export UV_LOCAL_VENV_UV="$FAKE_UV"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

new_project() { # path [git]
  mkdir -p "$1"
  printf '[project]\nname = "t"\nversion = "0"\n' > "$1/pyproject.toml"
  [ "${2:-git}" = git ] && git -C "$1" init -q
  return 0
}
reset() { rm -rf "$SANDBOX/venvs" "$SANDBOX/work" "$FAKE_CALLS"; : > "$FAKE_CALLS"; }
run() { OUT="$("$SCRIPT" "$@" 2>&1)"; RC=$?; }

echo "fresh project"
reset; P="$SANDBOX/work/alpha"; new_project "$P"
(cd "$P" && run; echo "$RC" > "$SANDBOX/rc"; echo "$OUT" > "$SANDBOX/out")
check_eq "exit 0" 0 "$(cat "$SANDBOX/rc")"
check_eq ".venv is a symlink to the venv home" "$SANDBOX/venvs/alpha" "$(readlink "$P/.venv")"
[ -d "$SANDBOX/venvs/alpha" ] && t_ok "target dir exists" || t_bad "target dir exists"
check_eq "uv sync ran in the project root" "$P|sync" "$(cat "$FAKE_CALLS")"
check_eq ".venv hidden via info/exclude" 1 "$(grep -cx '.venv' "$P/.git/info/exclude")"
check_eq "git status is clean of .venv" "" "$(git -C "$P" status --porcelain -- .venv)"

echo "idempotent rerun"
(cd "$P" && run; echo "$RC" > "$SANDBOX/rc")
check_eq "exit 0" 0 "$(cat "$SANDBOX/rc")"
check_eq "exclude entry not duplicated" 1 "$(grep -cx '.venv' "$P/.git/info/exclude")"
check_eq "uv sync ran again" 2 "$(wc -l < "$FAKE_CALLS" | tr -d ' ')"

echo "runs from a subdirectory / explicit path"
reset; P="$SANDBOX/work/beta"; new_project "$P"; mkdir -p "$P/src/deep"
(cd "$P/src/deep" && run; echo "$RC" > "$SANDBOX/rc")
check_eq "exit 0 from subdir" 0 "$(cat "$SANDBOX/rc")"
check_eq "symlink at the git root" "$SANDBOX/venvs/beta" "$(readlink "$P/.venv")"
reset; P="$SANDBOX/work/gamma"; new_project "$P"
run "$P"
check_eq "exit 0 with path arg" 0 "$RC"
check_eq "symlink for path arg" "$SANDBOX/venvs/gamma" "$(readlink "$P/.venv")"

echo "--no-sync"
reset; P="$SANDBOX/work/delta"; new_project "$P"
run --no-sync "$P"
check_eq "exit 0" 0 "$RC"
check_eq "uv not called" "" "$(cat "$FAKE_CALLS")"
check_eq "symlink still made" "$SANDBOX/venvs/delta" "$(readlink "$P/.venv")"

echo "already ignored by .gitignore"
reset; P="$SANDBOX/work/eps"; new_project "$P"; echo ".venv" > "$P/.gitignore"
run --no-sync "$P"
check_eq "exclude left alone" 0 "$(grep -cx '.venv' "$P/.git/info/exclude" 2>/dev/null || true)"

echo "not a git repo"
reset; P="$SANDBOX/work/zeta"; new_project "$P" nogit
run --no-sync "$P"
check_eq "exit 0" 0 "$RC"
check_eq "symlink made" "$SANDBOX/venvs/zeta" "$(readlink "$P/.venv")"

echo "refuses a real .venv directory"
reset; P="$SANDBOX/work/eta"; new_project "$P"; mkdir "$P/.venv"; touch "$P/.venv/keep"
run "$P"
[ "$RC" -ne 0 ] && t_ok "non-zero exit" || t_bad "non-zero exit"
[ -f "$P/.venv/keep" ] && [ ! -L "$P/.venv" ] && t_ok "existing venv untouched" || t_bad "existing venv untouched"
check_eq "uv not called" "" "$(cat "$FAKE_CALLS")"

echo "refuses a symlink that points elsewhere"
reset; P="$SANDBOX/work/theta"; new_project "$P"; ln -s /somewhere/else "$P/.venv"
run "$P"
[ "$RC" -ne 0 ] && t_ok "non-zero exit" || t_bad "non-zero exit"
check_eq "symlink untouched" "/somewhere/else" "$(readlink "$P/.venv")"

echo "name collision between two projects"
reset; A="$SANDBOX/work/a/same"; B="$SANDBOX/work/b/same"; new_project "$A"; new_project "$B"
run --no-sync "$A"
check_eq "first project ok" 0 "$RC"
run --no-sync "$B"
[ "$RC" -ne 0 ] && t_ok "second project refused" || t_bad "second project refused"
check_contains "error suggests --name" "--name" "$OUT"
[ ! -e "$B/.venv" ] && [ ! -L "$B/.venv" ] && t_ok "no symlink left behind" || t_bad "no symlink left behind"
run --no-sync --name same-b "$B"
check_eq "--name resolves it" 0 "$RC"
check_eq "symlink uses the given name" "$SANDBOX/venvs/same-b" "$(readlink "$B/.venv")"

echo "no pyproject.toml"
reset; P="$SANDBOX/work/iota"; mkdir -p "$P"
run "$P"
[ "$RC" -ne 0 ] && t_ok "non-zero exit" || t_bad "non-zero exit"
[ ! -L "$P/.venv" ] && t_ok "nothing created" || t_bad "nothing created"

echo
echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
