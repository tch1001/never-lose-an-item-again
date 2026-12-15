#!/bin/sh
set -eu

if ! command -v gitleaks >/dev/null 2>&1; then
  printf '%s\n' 'Install gitleaks before committing. The staged secret check did not run.' >&2
  exit 1
fi

temporary=$(mktemp -d "${TMPDIR:-/tmp}/item-memory-secret-check.XXXXXX")
trap 'rm -rf "$temporary"' EXIT HUP INT TERM
root=$(git rev-parse --show-toplevel)
git -C "$root" checkout-index --all --prefix="$temporary/"
gitleaks dir "$temporary" --config "$temporary/.gitleaks.toml" --redact --no-banner --ignore-gitleaks-allow
