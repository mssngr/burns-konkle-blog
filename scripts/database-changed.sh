#!/usr/bin/env bash
# Prints "true" when supabase/migrations/ differs between the last published
# commit ($1) and HEAD, otherwise "false".
#
# Comparing with the last *published* commit, not just the latest merge, means a
# migration whose run failed or was replaced by a newer one is still picked up.
# An unknown commit counts as changed: pushing is safe when nothing is pending.
set -euo pipefail

last_published="${1:-}"

if git cat-file -e "${last_published}^{commit}" 2>/dev/null &&
  git diff --quiet "$last_published" HEAD -- supabase/migrations; then
  echo false
else
  echo true
fi
