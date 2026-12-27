#!/usr/bin/env bash
# Prune old versions of GHCR packages (container images and OCI helm charts).
#
# - Multi-arch aware: an index (manifest list) is one artifact; its platform
#   manifests are children and are only deleted together with their index, so a
#   retained tag can never be broken by pruning.
# - Keeps the newest $KEEP non-release top-level artifacts; versions tagged v...
#   are never deleted by version selection. Explicit tags/digests are additive.
# - DRY_RUN=1 lists what would be deleted without deleting anything.
# - Fail-safe: any version whose manifest cannot be inspected is kept.
# - Best-effort: errors are warned about and recorded in the plan; exit status is 0.
set -uo pipefail

KEEP="${KEEP:-3}"
OWNER="${GITHUB_REPOSITORY%%/*}"
TOKEN_USE="${CLEANUP_TOKEN:-${TOKEN}}"
API="${API:-https://api.github.com}"
REGISTRY_API="${REGISTRY_API:-https://ghcr.io}"
AUTH=(-H "Authorization: Bearer ${TOKEN_USE}" -H "Accept: application/vnd.github+json")
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
REPORT_DIR="${RUNNER_TEMP}/cleanup-images"
REPORT_FILE="${REPORT_DIR}/deletion-plan.json"
RESP_FILE="${RUNNER_TEMP}/cleanup-response.json"
PROTECTED_TAGS="${PROTECTED_TAGS:-}"
PROTECTED_DIGESTS="${PROTECTED_DIGESTS:-}"
DRY_RUN="${DRY_RUN:-0}"

parse_list() {
  printf '%s' "$1" | jq -R -s 'split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | unique'
}

PROTECTED_TAGS_JSON=$(parse_list "${PROTECTED_TAGS}")
PROTECTED_DIGESTS_JSON=$(parse_list "${PROTECTED_DIGESTS}")
HAS_PROTECTIONS=false
if [[ -n "${PROTECTED_TAGS// }" || -n "${PROTECTED_DIGESTS// }" ]]; then
  HAS_PROTECTIONS=true
fi

REPORT=$(jq -n \
  --arg keep "${KEEP}" \
  --arg dry_run "${DRY_RUN}" \
  --argjson protected_tags "${PROTECTED_TAGS_JSON}" \
  --argjson protected_digests "${PROTECTED_DIGESTS_JSON}" \
  '{
    schema_version: 1,
    status: "ok",
    keep: (try ($keep | tonumber) catch null),
    dry_run: ($dry_run == "1"),
    protected_tags: $protected_tags,
    protected_digests: $protected_digests,
    packages: [],
    warnings: [],
    errors: []
  }')

add_error() {
  local package="$1" message="$2"
  echo "WARN: ${package}: ${message}" >&2
  REPORT=$(jq --arg package "${package}" --arg message "${message}" \
    '.status = "error" | .errors += [{package: $package, message: $message}]' <<< "${REPORT}")
}

add_warning() {
  local package="$1" message="$2"
  echo "WARN: ${package}: ${message}" >&2
  REPORT=$(jq --arg package "${package}" --arg message "${message}" \
    '.warnings += [{package: $package, message: $message}]' <<< "${REPORT}")
}

write_report() {
  if ! mkdir -p "${REPORT_DIR}"; then
    echo "WARN: cannot create deletion-plan directory ${REPORT_DIR}" >&2
    return
  fi
  if ! printf '%s\n' "${REPORT}" | jq . > "${REPORT_FILE}"; then
    echo "WARN: cannot write deletion-plan report ${REPORT_FILE}" >&2
    return
  fi
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    local compact size
    compact=$(jq -c . "${REPORT_FILE}")
    size=$(printf '%s' "${compact}" | wc -c)
    {
      printf 'deletion-plan-file=%s\n' "${REPORT_FILE}"
      if [ "${size}" -le 524288 ]; then
        printf 'deletion-plan=%s\n' "${compact}"
      else
        printf 'deletion-plan=\n'
      fi
    } >> "${GITHUB_OUTPUT}" || echo "WARN: cannot write deletion-plan outputs" >&2
    if [ "${size}" -gt 524288 ]; then
      echo "WARN: deletion plan exceeds 512 KiB; inline output is empty, use deletion-plan-file" >&2
    fi
  fi
}

append_package() {
  REPORT=$(jq --argjson package "$1" '.packages += [$package]' <<< "${REPORT}")
}

set_result() {
  RESULTS=$(jq --arg id "$1" --arg result "$2" \
    '. + {($id): $result}' <<< "${RESULTS}")
}

append_selection() {
  local package_report
  package_report=$(jq -n \
    --arg name "${PKG}" \
    --arg package_action "${PACKAGE_ACTION}" \
    --argjson selection "${SELECTION}" \
    --argjson results "${RESULTS}" \
    '{
      name: $name,
      total: $selection.total,
      kept_releases: $selection.kept_releases,
      package_action: $package_action,
      plans: [$selection.plans[] | . + {
        result: ($results[(.id | tostring)] //
          (if .action == "keep" then "kept" else "pending" end))
      }]
    }')
  append_package "${package_report}"
}

trap 'rm -f "${RESP_FILE}"' EXIT

if [[ ! "${KEEP}" =~ ^[0-9]+$ ]]; then
  add_error "global" "KEEP must be a non-negative integer; no versions will be deleted"
  write_report
  exit 0
fi

INVALID_DIGESTS=$(jq -r '.[] | select(test("^sha256:[0-9a-f]{64}$") | not)' \
  <<< "${PROTECTED_DIGESTS_JSON}")
if [[ -n "${INVALID_DIGESTS}" ]]; then
  add_error "global" "PROTECTED_DIGESTS contains an invalid sha256 digest; no versions will be deleted"
  write_report
  exit 0
fi

if [ -z "${PACKAGES// }" ]; then
  echo "No packages given - nothing to do."
  write_report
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
      "${REGISTRY_API}/v2/${REG_PATH}/manifests/${name}" \
      | tr -d '\r' | awk 'tolower($1)=="docker-content-digest:"{print $2}')
  fi
  if [[ "$digest" != sha256:* ]]; then
    echo "$name unknown"
    return
  fi
  resp=$(curl -sS -H "Authorization: Bearer ${REG_TOKEN}" \
    -H "Accept: application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json" \
    "${REGISTRY_API}/v2/${REG_PATH}/manifests/${digest}")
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

IFS=',' read -ra PKGS <<< "${PACKAGES}"

for raw in "${PKGS[@]}"; do
  PKG="$(echo "$raw" | xargs)"
  [ -z "$PKG" ] && continue
  PKG="${PKG,,}"   # GHCR package names are lowercase

  echo "=== ${PKG}: keeping newest ${KEEP} unprotected non-release top-level artifacts ==="
  BASE=""; NAME=""; ENC=""; LAST_ERR=""

  for attempt in 1 2 3; do
    if probe "$PKG"; then
      break
    fi
    echo "  attempt ${attempt}: package not reachable (${LAST_ERR:-no response}) - retrying in 5s"
    sleep 5
  done

  if [ -z "$BASE" ]; then
    add_error "${PKG}" "cannot find package via REST API - skipping"
    PACKAGE_REPORT=$(jq -n --arg name "${PKG}" \
      '{name: $name, total: 0, kept_releases: 0, package_action: "error", plans: []}')
    append_package "${PACKAGE_REPORT}"
    continue
  fi

  # collect all versions (paginated)
  VERSIONS=$(curl -sS "${AUTH[@]}" "${API}/${BASE}/packages/container/${ENC}/versions?per_page=100&page=1")
  VERSIONS_OK=true
  if ! echo "$VERSIONS" | jq -e 'type == "array"' >/dev/null 2>&1; then
    VERSIONS_OK=false
  fi
  PAGE=2
  while [ "${VERSIONS_OK}" = true ] && [ "$(echo "$VERSIONS" | jq 'length')" -ge 100 ]; do
    RESP=$(curl -sS "${AUTH[@]}" "${API}/${BASE}/packages/container/${ENC}/versions?per_page=100&page=${PAGE}")
    if ! echo "$RESP" | jq -e 'type == "array"' >/dev/null 2>&1; then
      VERSIONS_OK=false
      break
    fi
    VERSIONS=$(jq -n --argjson a "$VERSIONS" --argjson b "$RESP" '$a + $b')
    PAGE=$((PAGE + 1))
  done
  if [ "${VERSIONS_OK}" != true ]; then
    add_error "${PKG}" "cannot list all package versions - skipping without deletion"
    PACKAGE_REPORT=$(jq -n --arg name "${PKG}" \
      '{name: $name, total: 0, kept_releases: 0, package_action: "error", plans: []}')
    append_package "${PACKAGE_REPORT}"
    continue
  fi

  # registry credentials for manifest inspection
  REG_PATH="${OWNER,,}/${PKG}"
  REG_TOKEN=$(curl -sS -u "${REG_USER}:${TOKEN_USE}" \
    "${REGISTRY_API}/token?service=ghcr.io&scope=repository:${REG_PATH}:pull" | jq -r '.token // empty')
  if [ -z "${REG_TOKEN}" ]; then
    add_error "${PKG}" "registry token unavailable; manifests are unknown and versions will be kept"
  fi

  # classify every version: keyed by version name -> {digest, kind, children}
  META="{}"
  while IFS=$'\t' read -r n d0; do
    [ -z "$n" ] && continue
    if [ -z "${REG_TOKEN}" ]; then
      line="$d0 unknown"
    else
      line="$(classify "$n")"
    fi
    digest=$(echo "$line" | cut -d' ' -f1)
    kind=$(echo "$line" | cut -d' ' -f2)
    kids=$(echo "$line" | cut -d' ' -f3-)
    if [ "${kind}" = "unknown" ] && [ -n "${REG_TOKEN}" ]; then
      add_error "${PKG}" "manifest for ${n} could not be inspected; version kept"
    fi
    META=$(jq -n --argjson m "$META" --arg n "$n" --arg d "$digest" --arg k "$kind" --arg kids "$kids" \
      '$m + {($n): {digest: $d, kind: $k, children: ($kids | split(" ") | map(select(length > 0)))}}')
  done < <(echo "$VERSIONS" | jq -r '.[] | [(.name // ""), (.metadata.container.digest // "")] | @tsv')

  # Select deletion candidates. Explicit protections are additive to KEEP and
  # propagate from a protected child to its parent index (and back as a unit).
  SELECTION=$(jq -n \
    --argjson versions "$VERSIONS" \
    --argjson meta "$META" \
    --argjson keep "$KEEP" \
    --argjson protected_tags "$PROTECTED_TAGS_JSON" \
    --argjson protected_digests "$PROTECTED_DIGESTS_JSON" '
    def contains($array; $value): ($array | index($value)) != null;
    ($versions | map(. + {
      digest: ($meta[(.name // "")].digest // .metadata.container.digest // .name),
      kind: ($meta[(.name // "")].kind // "unknown"),
      kids: ($meta[(.name // "")].children // []),
      tags: (.metadata.container.tags // []),
      created: .created_at
    })) as $vs
    | ($vs | map(. + {
        explicit_tag: any(.tags[]; . as $tag | contains($protected_tags; $tag)),
        explicit_digest: contains($protected_digests; .digest)
      })) as $vs
    | ([ $vs[] | .kids[] ] | unique) as $children
    | ($vs | map(select((.digest as $d | $children | index($d)) == null))) as $tops
    | (reduce ($vs[] | select(.kind == "index")) as $v ({};
        reduce $v.kids[] as $c (.;
          .[$c] = ((.[$c] // []) + [$v.digest])
        ))) as $parents
    | ([ $vs[] | select(.explicit_tag or .explicit_digest) | .digest ] | unique) as $explicit
    | ($explicit + [$explicit[] as $d | ($parents[$d] // [])[]] | unique) as $protected_family
    | ($tops
       | map(. + {
           release: (.tags | any(test("^v"))),
           safe: (.kind != "unknown"),
           protected_family: contains($protected_family; .digest)
         })
       | sort_by(.created) | reverse
      ) as $sorted
    | ([ $sorted[] | select(.release == false and .safe and (.protected_family | not)) ]) as $candidates
    | ($candidates[$keep:] | map(.digest)) as $del_digests
    | ([ $children[]
         | . as $c
         | select(contains($protected_family; $c) | not)
         | select(($parents[$c] // []) as $ps | ($ps | length) > 0 and ($ps | all(. as $p | contains($del_digests; $p))))
        ]) as $del_children
    | ([ $vs[] | select(.digest as $d | contains($del_digests; $d) or contains($del_children; $d)) | .id ]) as $del_ids
    | ([ $tops[].digest ]) as $top_digests
    | ([ $vs[]
         | . as $v
         | $v.digest as $d
         | (contains($del_digests; $d) or contains($del_children; $d)) as $delete
         | (if $delete then ["retention"]
            else
              (if $v.kind == "unknown" then ["unknown-manifest"] else [] end)
              + (if ($v.tags | any(test("^v"))) then ["release-tag"] else [] end)
              + (if $v.explicit_tag then ["protected-tag"] else [] end)
              + (if $v.explicit_digest then ["protected-digest"] else [] end)
              + (if contains($protected_family; $d) and ($v.explicit_tag | not) and ($v.explicit_digest | not)
                 then ["protected-multi-arch"] else [] end)
              + (if contains($children; $d) then ["multi-arch-child"] else [] end)
              + (if contains($top_digests; $d) and $v.kind != "unknown"
                    and (($v.tags | any(test("^v"))) | not)
                    and (contains($protected_family; $d) | not)
                 then ["retention-keep"] else [] end)
            end) as $reasons
         | $v + {
             action: (if $delete then "delete" else "keep" end),
             reasons: (if ($reasons | length) > 0 then $reasons else ["retained-multi-arch"] end)
           }
         | {id: .id, name: .name, digest: .digest, kind: .kind, tags: .tags,
            action: .action, reasons: .reasons}
      ]) as $plans
    | {
        delete_ids: $del_ids,
        kept_releases: ([ $sorted[] | select(.release == true) ] | length),
        total: ($vs | length),
        plans: $plans
      }
  ')

  if ! echo "${SELECTION}" | jq -e . >/dev/null 2>&1; then
    add_error "${PKG}" "cannot construct deletion plan - skipping without deletion"
    PACKAGE_REPORT=$(jq -n --arg name "${PKG}" \
      '{name: $name, total: 0, kept_releases: 0, package_action: "error", plans: []}')
    append_package "${PACKAGE_REPORT}"
    continue
  fi

  DEL_IDS=$(echo "${SELECTION}" | jq -r '.delete_ids[]?')
  RESULTS="{}"
  PACKAGE_ACTION="none"
  echo "  $(echo "$SELECTION" | jq -r '.total') version(s), $(echo "$SELECTION" | jq -r '.kept_releases') release(s) kept by version selection"

  if [ -z "${DEL_IDS}" ]; then
    echo "  nothing to delete."
    append_selection
    continue
  fi

  COUNT=$(echo "${DEL_IDS}" | wc -l)
  if [ "${DRY_RUN}" = "1" ]; then
    echo "  DRY RUN: would delete ${COUNT} version(s):"
    while IFS= read -r ID; do
      printf '    %s\n' "$ID"
      set_result "${ID}" "would-delete"
    done <<< "${DEL_IDS}"
    if [ "${KEEP}" = "0" ]; then
      if [ "${HAS_PROTECTIONS}" = true ]; then
        PACKAGE_ACTION="skipped-protected"
        add_warning "${PKG}" "keep=0 package deletion skipped because explicit protections are configured"
      else
        PACKAGE_ACTION="would-delete"
        echo "  DRY RUN: would delete the whole package ${PKG}"
        while IFS= read -r ID; do set_result "${ID}" "would-delete-package"; done \
          < <(echo "${SELECTION}" | jq -r '.plans[].id')
      fi
    fi
    append_selection
    continue
  fi

  echo "  deleting ${COUNT} version(s)..."
  for ID in ${DEL_IDS}; do
    CODE=$(curl -sS -o "${RESP_FILE}" -w "%{http_code}" -X DELETE "${AUTH[@]}" \
      "${API}/${BASE}/packages/container/${ENC}/versions/${ID}")
    if [ "${CODE}" = "204" ] || [ "${CODE}" = "200" ]; then
      echo "    deleted version ${ID}"
      set_result "${ID}" "deleted"
    else
      MESSAGE=$(jq -r '.message // ""' "${RESP_FILE}" 2>/dev/null)
      echo "    WARN: cannot delete version ${ID} (HTTP ${CODE}: ${MESSAGE})"
      add_error "${PKG}" "cannot delete version ${ID} (HTTP ${CODE}: ${MESSAGE})"
      set_result "${ID}" "error"
    fi
  done

  # Preserve the existing keep=0 whole-package behavior only when no explicit
  # protections were supplied; otherwise package deletion could bypass them.
  if [ "${KEEP}" = "0" ]; then
    if [ "${HAS_PROTECTIONS}" = true ]; then
      PACKAGE_ACTION="skipped-protected"
      add_warning "${PKG}" "keep=0 package deletion skipped because explicit protections are configured"
    else
      echo "  deleting package ${PKG}"
      CODE=$(curl -sS -o "${RESP_FILE}" -w "%{http_code}" -X DELETE "${AUTH[@]}" \
        "${API}/${BASE}/packages/container/${ENC}")
      if [ "${CODE}" = "204" ] || [ "${CODE}" = "200" ]; then
        echo "  deleted package ${PKG}"
        PACKAGE_ACTION="deleted"
        while IFS= read -r ID; do set_result "${ID}" "deleted-package"; done \
          < <(echo "${SELECTION}" | jq -r '.plans[].id')
      else
        MESSAGE=$(jq -r '.message // ""' "${RESP_FILE}" 2>/dev/null)
        echo "  WARN: cannot delete package ${PKG} (HTTP ${CODE}: ${MESSAGE})"
        add_error "${PKG}" "cannot delete package (HTTP ${CODE}: ${MESSAGE})"
        PACKAGE_ACTION="error"
      fi
    fi
  fi
  append_selection
done

write_report
exit 0
