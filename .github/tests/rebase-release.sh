#!/usr/bin/env bash
# Isolated Git and lock-tool contract tests; no network or remote writes.
set -euo pipefail
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
source_dir=$(cd "$(dirname "$0")/.." && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
lock=.github/workflows/actions.lock

cat >"$tmp/locker" <<'LOCKTOOL'
#!/usr/bin/env bash
set -euo pipefail
echo "$1" >>"$CALL_LOG"
lock=.github/workflows/actions.lock
case "$1" in
  --no-interactive)
    grep -q 'upstream/example@v2.0.0' "$lock"
    grep -q 'fork/example@v1.0.0' "$lock"
    if [[ "${CASE_NAME}" == rewrites-workflow ]]; then
      printf '# unintended rewrite\n' >>.github/workflows/build.yml
    fi
    ;;
  --verify) [[ "${CASE_NAME}" != verification-fails ]] ;;
  *) exit 2 ;;
esac
LOCKTOOL
chmod +x "$tmp/locker"

write_lock() {
  local name=$1 pin=$2
  cat >"$lock" <<LOCK
version: v0.0.3
workflows:
  '.github/workflows/build.yml':
    - '$name'
dependencies:
  '$name':
    commit: 'sha1-$pin'
    owner_id: 5
    repo_id: 6
LOCK
}

run_case() (
  export CASE_NAME=$1
  export CALL_LOG="$tmp/$CASE_NAME.calls"
  local base old
  mkdir "$tmp/$CASE_NAME"
  cd "$tmp/$CASE_NAME"
  git init -q --initial-branch=main
  git config user.name Fixture
  git config user.email fixture@example.invalid
  mkdir -p .github/workflows
  printf '# fixture\n' >.github/workflows/build.yml
  printf 'same line\n' >source.txt
  write_lock upstream/example@v1.0.0 1111111111111111111111111111111111111111
  git add .
  git commit -qm foundation
  git branch fork
  write_lock upstream/example@v2.0.0 2222222222222222222222222222222222222222
  if [[ "$CASE_NAME" == source-conflict ]]; then printf 'upstream version\n' >source.txt; fi
  git add .
  git commit -qm upstream
  base=$(git rev-parse HEAD)
  git switch -q fork
  printf 'fork feature\n' >fork.txt
  if [[ "$CASE_NAME" == moved-pin ]]; then
    write_lock upstream/example@v2.0.0 3333333333333333333333333333333333333333
  else
    write_lock fork/example@v1.0.0 3333333333333333333333333333333333333333
  fi
  if [[ "$CASE_NAME" == source-conflict ]]; then printf 'fork version\n' >source.txt; fi
  git add .
  git commit -qm fork
  old=$(git rev-parse HEAD)

  if bash "$source_dir/scripts/rebase-release.sh" "$base" "$tmp/locker" >"$tmp/$CASE_NAME.log" 2>&1; then
    test "$CASE_NAME" = lock-only
    test "$(git rev-parse HEAD^)" = "$base"
    test "$(git rev-list --count "$base..HEAD")" = 1
    grep -q -- '--verify' "$CALL_LOG"
    test -z "$(git status --porcelain)"
  else
    case "$CASE_NAME" in
      source-conflict)
        grep -q 'conflict outside the generated Actions lock' "$tmp/$CASE_NAME.log"
        test ! -e "$CALL_LOG"
        test "$(git rev-parse REBASE_HEAD)" = "$old"
        ;;
      moved-pin)
        grep -q 'Actions pin changed for' "$tmp/$CASE_NAME.log"
        test ! -e "$CALL_LOG"
        ;;
      rewrites-workflow)
        grep -q 'modified a file other than' "$tmp/$CASE_NAME.log"
        ! grep -q -- '--verify' "$CALL_LOG"
        ;;
      verification-fails)
        grep -q -- '--verify' "$CALL_LOG"
        ;;
      *) cat "$tmp/$CASE_NAME.log"; exit 1 ;;
    esac
  fi
  printf '%s: pass\n' "$CASE_NAME"
)
for test_case in lock-only source-conflict moved-pin rewrites-workflow verification-fails; do run_case "$test_case"; done
