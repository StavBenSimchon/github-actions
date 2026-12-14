#!/usr/bin/env bash
# Prune old versions of GHCR packages (container images and OCI helm charts).
# - Keeps the newest $KEEP non-release versions of each package.
# - Versions carrying a release tag (v...) are never deleted.
# - Best-effort: cleanup never fails the caller.
set -uo pipefail

KEEP="${KEEP:-3}"
OWNER="${GITHUB_REPOSITORY%%/*}"
TOKEN_USE="${CLEANUP_TOKEN:-${TOKEN}}"
API="https://api.github.com"
AUTH=(-H "Authorization: Bearer ${TOKEN_USE}" -H "Accept: application/vnd.github+json")

if [ -z "${PACKAGES// }" ]; then
  echo "No packages given - nothing to do."
  exit 0
fi

# GitHub names container packages inconsistently across endpoints;
# try every known base + name form and use the first that answers.
BASE=""
NAME=""
ENC=""
LAST_ERR=""
probe() {
  local package="$1" name_full name_bare cand_base cand_name cand_enc resp
  name_full="$package"      # owner-less full name, e.g. myapp/backend
  name_bare="${package##*/}"  # bare name, e.g. backend
  for cand_base in "orgs/${OWNER}" "users/${OWNER}" "user"; do
    for cand_name in "$name_bare" "$name_full"; do
      cand_enc=$(printf '%s' "$cand_name" | jq -sRr @uri)
      resp=$(curl -sS "${AUTH[@]}" "${API}/${cand_base}/packages/container/${cand_enc}/versions?per_page=100&page=1")
      if echo "$resp" | jq -e 'type == "array"' >/dev/null 2>&1; then
        BASE="$cand_base"
        NAME="$cand_name"
        ENC="$cand_enc"
        echo "  found package at ${BASE}/packages/container/${NAME}"
        return 0
      fi
      LAST_ERR=$(echo "$resp" | jq -r '.message' 2>/dev/null || true)
      LAST_ERR="${LAST_ERR:-${resp}}"
    done
  done
  return 1
}

IFS=',' read -ra PKGS <<< "$PACKAGES"

for raw in "${PKGS[@]}"; do
  PKG="$(echo "$raw" | xargs)"
  [ -z "$PKG" ] && continue
  PKG="${PKG,,}"   # GHCR package names are lowercase

  echo "=== ${PKG}: keeping newest ${KEEP} non-release versions ==="
  BASE=""; NAME=""; ENC=""; LAST_ERR=""

  for attempt in 1 2 3; do
    if probe "$PKG"; then
      break
    fi
    echo "  attempt ${attempt}: package not reachable (${LAST_ERR:-no response}) - retrying in 5s"
    sleep 5
  done

  if [ -z "$BASE" ]; then
    echo "WARN: cannot find package ${PKG} via REST API - skipping"
    continue
  fi

  # collect all versions (paginated)
  VERSIONS=$(curl -sS "${AUTH[@]}" "${API}/${BASE}/packages/container/${ENC}/versions?per_page=100&page=1")
  PAGE=2
  while [ "$(echo "$VERSIONS" | jq 'length')" -ge 100 ]; do
    RESP=$(curl -sS "${AUTH[@]}" "${API}/${BASE}/packages/container/${ENC}/versions?per_page=100&page=${PAGE}")
    echo "$RESP" | jq -e 'type == "array"' >/dev/null 2>&1 || break
    VERSIONS=$(jq -n --argjson a "$VERSIONS" --argjson b "$RESP" '$a + $b')
    PAGE=$((PAGE + 1))
  done

  RELEASES=$(echo "$VERSIONS" | jq '[ .[] | select((.metadata.container.tags // []) | any(test("^v"))) ] | length')
  echo "  $(echo "$VERSIONS" | jq 'length') version(s), ${RELEASES} release(s) kept forever"

  # delete everything past the newest $KEEP non-release versions
  DELETE_IDS=$(echo "$VERSIONS" | jq -r --argjson keep "$KEEP" '
    map(. + { release: ((.metadata.container.tags // []) | any(test("^v"))) })
    | map(select(.release == false))
    | sort_by(.created_at)
    | reverse
    | .[$keep:]
    | .[].id
  ')

  if [ -z "$DELETE_IDS" ]; then
    echo "  nothing to delete."
    continue
  fi

  echo "  deleting $(echo "$DELETE_IDS" | wc -w) version(s)..."
  for ID in $DELETE_IDS; do
    CODE=$(curl -sS -o /tmp/cleanup-resp.json -w "%{http_code}" -X DELETE "${AUTH[@]}" \
      "${API}/${BASE}/packages/container/${ENC}/versions/${ID}")
    if [ "$CODE" = "204" ] || [ "$CODE" = "200" ]; then
      echo "    deleted version ${ID}"
    else
      echo "    WARN: cannot delete version ${ID} (HTTP ${CODE}: $(jq -r '.message // ""' /tmp/cleanup-resp.json 2>/dev/null))"
    fi
  done
done

exit 0
