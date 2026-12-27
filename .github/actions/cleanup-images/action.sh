#!/usr/bin/env bash
# Prune old versions of GHCR packages (container images and OCI helm charts).
#
# - Multi-arch aware: an index (manifest list) is one artifact; its platform
#   manifests are children and are only deleted together with their index, so a
#   retained tag can never be broken by pruning.
# - Keeps the newest $KEEP non-release top-level artifacts; versions tagged v...
#   are never deleted.
# - DRY_RUN=1 lists what would be deleted without deleting anything.
# - Fail-safe: any version whose manifest cannot be inspected is kept.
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

REG_USER="${GITHUB_ACTOR:-ci}"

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

# Resolve a version to its manifest digest and classify it via the registry API.
# Prints "<digest> <kind: index|leaf|unknown> <children...>".
REG_PATH=""
REG_TOKEN=""
classify() {
  local name="$1" digest resp kids
  digest="$name"
  if [[ "$digest" != sha256:* ]]; then
    digest=$(curl -sSI -H "Authorization: Bearer ${REG_TOKEN}" \
      "https://ghcr.io/v2/${REG_PATH}/manifests/${name}" \
      | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}')
  fi
  if [[ "$digest" != sha256:* ]]; then
    echo "$name unknown"
    return
  fi
  resp=$(curl -sS -H "Authorization: Bearer ${REG_TOKEN}" \
    -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json" \
    "https://ghcr.io/v2/${REG_PATH}/manifests/${digest}")
  kids=$(echo "$resp" | jq -r 'if (.manifests? // []) | length > 0 then [.manifests[].digest] | join(" ") else "" end' 2>/dev/null || true)
  if [ -z "$kids" ] && ! echo "$resp" | jq -e '.config? and .layers?' >/dev/null 2>&1 \
     && ! echo "$resp" | jq -e '.layers?' >/dev/null 2>&1; then
    echo "$digest unknown"
    return
  fi
  if [ -n "$kids" ]; then
    echo "$digest index $kids"
  else
    echo "$digest leaf"
  fi
}

IFS=',' read -ra PKGS <<< "$PACKAGES"

for raw in "${PKGS[@]}"; do
  PKG="$(echo "$raw" | xargs)"
  [ -z "$PKG" ] && continue
  PKG="${PKG,,}"   # GHCR package names are lowercase

  echo "=== ${PKG}: keeping newest ${KEEP} non-release top-level artifacts ==="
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

  # registry credentials for manifest inspection
  REG_PATH="${OWNER,,}/${PKG}"
  REG_TOKEN=$(curl -sS -u "${REG_USER}:${TOKEN_USE}" \
    "https://ghcr.io/token?service=ghcr.io&scope=repository:${REG_PATH}:pull" | jq -r '.token // empty')

  # classify every version: keyed by version name -> {digest, kind, children}
  META="{}"
  while IFS=$'\t' read -r n d0; do
    [ -z "$n" ] && continue
    if [ -z "$REG_TOKEN" ]; then
      line="$d0 unknown"
    else
      line="$(classify "$n")"
    fi
    digest=$(echo "$line" | cut -d' ' -f1)
    kind=$(echo "$line" | cut -d' ' -f2)
    kids=$(echo "$line" | cut -d' ' -f3-)
    META=$(jq -n --argjson m "$META" --arg n "$n" --arg d "$digest" --arg k "$kind" --arg kids "$kids" \
      '$m + {($n): {digest: $d, kind: $k, children: ($kids | split(" ") | map(select(length > 0)))}}')
  done < <(echo "$VERSIONS" | jq -r '.[] | [(.name // ""), (.metadata.container.digest // "")] | @tsv')

  # select deletion candidates (fail-safe: unknown manifests are kept)
  SELECTION=$(jq -n --argjson versions "$VERSIONS" --argjson meta "$META" --argjson keep "$KEEP" '
    ($versions | map(. + {
        digest: ($meta[(.name // "")].digest // .name),
        kind: ($meta[(.name // "")].kind // "unknown"),
        kids: ($meta[(.name // "")].children // []),
        tags: (.metadata.container.tags // []),
        created: .created_at
    })) as $vs
    | ([ $vs[] | .kids[] ] | unique) as $children
    | ($vs | map(select((.digest as $d | $children | index($d)) == null))) as $tops
    | (reduce ($vs[] | select(.kind == "index")) as $v ({};
        reduce $v.kids[] as $c (.;
          .[$c] = ((.[$c] // []) + [$v.digest])
        ))) as $parents
    | ($tops
       | map(. + {release: (.tags | any(test("^v"))), safe: (.kind != "unknown")})
       | sort_by(.created) | reverse
      ) as $sorted
    | ([ $sorted[] | select(.release == false and .safe) ][$keep:] | map(.digest)) as $del_digests
    | ([ $children[]
         | . as $c
         | select(($parents[$c] // []) as $ps | ($ps | length) > 0 and ($ps | all(. as $p | $del_digests | index($p) != null)))
       ]) as $del_children
    | ([ $vs[] | select(.digest as $d | ($del_digests | index($d)) != null or ($del_children | index($d)) != null) | .id ]) as $del_ids
    | {delete_ids: $del_ids,
       kept_releases: ([ $sorted[] | select(.release == true) ] | length),
       total: ($vs | length)}
  ')

  DEL_IDS=$(echo "$SELECTION" | jq -r '.delete_ids[]?')
  echo "  $(echo "$SELECTION" | jq -r '.total') version(s), $(echo "$SELECTION" | jq -r '.kept_releases') release(s) kept forever"

  if [ -z "$DEL_IDS" ]; then
    echo "  nothing to delete."
    continue
  fi

  COUNT=$(echo "$DEL_IDS" | wc -l)
  if [ "${DRY_RUN:-0}" = "1" ]; then
    echo "  DRY RUN: would delete ${COUNT} version(s):"
    while IFS= read -r ID; do printf '    %s\n' "$ID"; done <<< "$DEL_IDS"
    if [ "$KEEP" = "0" ]; then
      echo "  DRY RUN: would delete the whole package ${PKG}"
    fi
    continue
  fi

  echo "  deleting ${COUNT} version(s)..."
  for ID in $DEL_IDS; do
    CODE=$(curl -sS -o /tmp/cleanup-resp.json -w "%{http_code}" -X DELETE "${AUTH[@]}" \
      "${API}/${BASE}/packages/container/${ENC}/versions/${ID}")
    if [ "$CODE" = "204" ] || [ "$CODE" = "200" ]; then
      echo "    deleted version ${ID}"
    else
      echo "    WARN: cannot delete version ${ID} (HTTP ${CODE}: $(jq -r '.message // ""' /tmp/cleanup-resp.json 2>/dev/null))"
    fi
  done

  # keep=0 means the package itself should not exist; delete it whole
  # (GHCR refuses to remove a package's last tagged version one by one)
  if [ "$KEEP" = "0" ]; then
    CODE=$(curl -sS -o /tmp/cleanup-resp.json -w "%{http_code}" -X DELETE "${AUTH[@]}" \
      "${API}/${BASE}/packages/container/${ENC}")
    if [ "$CODE" = "204" ] || [ "$CODE" = "200" ]; then
      echo "  deleted package ${PKG}"
    else
      echo "  WARN: cannot delete package ${PKG} (HTTP ${CODE}: $(jq -r '.message // ""' /tmp/cleanup-resp.json 2>/dev/null))"
    fi
  fi
done

exit 0
