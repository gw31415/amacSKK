#!/usr/bin/env bash
# Invoked from the pre-rebase checkout, never from the newly fetched upstream tree.
set -euo pipefail
umask 077
lock=.github/workflows/actions.lock
base=$(git rev-parse --verify "$1^{commit}")
locker=$2
old=$(git rev-parse HEAD)
parent=$(git rev-parse HEAD^)
test -x "$locker"
test -z "$(git status --porcelain)"
test "$(git rev-list --count "$parent..$old")" = 1
[[ "$parent" != "$base" ]] || exit 0

seed=$(mktemp -d)
trap 'rm -rf "$seed"' EXIT
git show "$old:$lock" >"$seed/fork.lock"
git show "$base:$lock" >"$seed/upstream.lock"

if ! git rebase --onto "$base" "$parent"; then
  # Only a content conflict in the single generated file is recoverable.
  if [[ "$(git rev-parse -q --verify REBASE_HEAD || :)" != "$old" ||
        "$(git diff --name-only --diff-filter=U --no-renames)" != "$lock" ||
        "$(git ls-files -u -- "$lock" | awk '$1 == "100644" {print $3}' | paste -sd, -)" != 1,2,3 ]]; then
    echo "Rebase needs review: conflict outside the generated Actions lock or unexpected rebase state" >&2
    exit 1
  fi
  git checkout --ours -- "$lock"
  git add -- "$lock"
  GIT_EDITOR=true git rebase --continue
fi
test "$(git rev-parse HEAD^)" = "$base"
test -z "$(git status --porcelain)"

# Seed the official generator with both sets of approved pins. A moved pin,
# incompatible schema or different provenance for the same key requires review.
ruby - "$seed/upstream.lock" "$seed/fork.lock" "$lock" <<'RUBY'
require "yaml"

upstream, fork = ARGV.first(2).map { |file| YAML.safe_load(File.read(file), aliases: false) }
[upstream, fork].each do |doc|
  abort "Unknown Actions lockfile schema" unless doc.is_a?(Hash) &&
    (doc.keys - %w[version workflows dependencies]).empty? &&
    doc["version"] == "v0.0.3" &&
    doc["workflows"].is_a?(Hash) && doc["dependencies"].is_a?(Hash)
  doc["dependencies"].each_value do |pin|
    abort "Invalid Actions pin in an input lockfile" unless pin.is_a?(Hash) &&
      pin["commit"].is_a?(String) && /\Asha1-[0-9a-f]{40}\z/.match?(pin["commit"])
  end
end
pins = upstream.fetch("dependencies").merge(fork.fetch("dependencies")) do |key, from_upstream, from_fork|
  abort "Actions pin changed for #{key}; manual review required" unless from_upstream == from_fork
  from_upstream
end
workflows = upstream.fetch("workflows").merge(fork.fetch("workflows")) do |_, from_upstream, from_fork|
  from_upstream | from_fork
end
File.write(ARGV.fetch(2), YAML.dump({"version" => upstream.fetch("version"), "workflows" => workflows, "dependencies" => pins}))
RUBY

"$locker" --no-interactive --no-narrow
# The generator may offer to rewrite uses:; a rebase may not accept such edits.
git diff --no-ext-diff --quiet -- . ":(exclude)$lock" || {
  echo "Actions lock generator modified a file other than $lock" >&2
  exit 1
}
test -z "$(git ls-files --others --exclude-standard)"
"$locker" --verify
git diff --check
if ! git diff --quiet -- "$lock"; then
  git add -- "$lock"
  git -c commit.gpgsign=false commit --amend --no-edit
fi
test "$(git rev-parse HEAD^)" = "$base"
test -z "$(git status --porcelain)"
