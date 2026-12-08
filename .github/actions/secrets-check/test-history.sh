#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Exercise history scanning with a harmless marker present only in a merge.
set -euo pipefail
gitleaks=${1:?absolute path to gitleaks}
merge_diffs=${2:?merge diff option}
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
git init -q -b main "$scratch/repo"
cd "$scratch/repo"
git config user.email fixture@example.invalid
git config user.name 'History fixture'
git config commit.gpgSign false
git commit --allow-empty -qm start
git switch -qc side
git commit --allow-empty -qm side
git switch -q main
git merge -q --no-ff --no-commit side
printf '%s\n' 'history-coverage-marker' > sample.txt
git add sample.txt
git commit -qm merge
git rm -q sample.txt
git commit -qm cleanup
cat > "$scratch/rule.toml" <<'RULE'
[[rules]]
id = "history-coverage"
description = "Harmless control for merge-only content"
regex = '''history-coverage-marker'''
RULE
rc=0
"$gitleaks" detect --source . --config "$scratch/rule.toml" \
  --log-opts="$merge_diffs HEAD" --redact --exit-code 23 || rc=$?
if [[ $rc != 23 ]]; then
  echo "Expected the merge-only control to be found, got status $rc" >&2
  exit 1
fi
