#!/usr/bin/env bash
# Spec 488 step 2.6 — where does a promotion candidate stand against the image
# the rolling AMD64 KVM tag names now?
#
# The rolling family moves hours after its build (template bake, canary), so a
# newer release can be promoted first. Promoting the older one afterwards would
# take every host back a release. This prints exactly one word:
#
#   ahead      the candidate is newer than the rolling image: promote
#   identical  the rolling tag already names the candidate: nothing to move
#   behind     a newer release was promoted first: do not promote
#   diverged   neither is an ancestor of the other: do not promote
#   unknown    the rolling image carries no source revision (a legacy image),
#              or the rolling tag does not exist yet: nothing to compare with
#
# Both sides are commits of the public mirror (devshotcom/devshot-agent): the
# candidate is the mirror commit of its immutable tag, the rolling side is the
# image's org.opencontainers.image.revision label.
#
# usage: promotion-order.sh <40-char mirror sha>
# env:   GITHUB_API_TOKEN  token that can read the mirror repository
#        MIRROR_REPOSITORY (default devshotcom/devshot-agent)
set -euo pipefail

readonly REGISTRY_REPOSITORY='anticipatercom/devshot'
readonly ROLLING_TAG='amd64-kvm'
mirror_repository="${MIRROR_REPOSITORY:-devshotcom/devshot-agent}"
candidate="${1:-}"

[[ "$candidate" =~ ^[0-9a-f]{40}$ ]] || {
  echo "usage: $0 <40-char mirror sha>" >&2
  exit 64
}
[[ "$mirror_repository" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || {
  echo "ERROR: invalid mirror repository" >&2
  exit 64
}
: "${GITHUB_API_TOKEN:?GITHUB_API_TOKEN is required}"
for command in curl jq; do
  command -v "$command" >/dev/null 2>&1 || { echo "ERROR: required command is missing: $command" >&2; exit 1; }
done

registry_get() {
  local path="$1" token="$2" accept="$3"
  curl --fail --silent --show-error --location \
    --proto '=https' --proto-redir '=https' \
    --connect-timeout 10 --max-time 60 \
    --retry 2 --retry-all-errors \
    -H "Authorization: Bearer $token" \
    -H "Accept: $accept" \
    "https://registry-1.docker.io/v2/${REGISTRY_REPOSITORY}/${path}"
}

registry_token="$(curl --fail --silent --show-error \
  --connect-timeout 10 --max-time 60 \
  --retry 3 --retry-all-errors \
  "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${REGISTRY_REPOSITORY}:pull" \
  | jq -er '.token | select(type == "string" and length > 0)')"

# A missing rolling tag (a new registry) is "unknown", every other registry
# failure is an error: an unreadable registry must not read as "promote".
manifest_status="$(curl --silent --show-error --output /dev/null --write-out '%{http_code}' \
  --connect-timeout 10 --max-time 60 \
  -H "Authorization: Bearer $registry_token" \
  -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
  "https://registry-1.docker.io/v2/${REGISTRY_REPOSITORY}/manifests/${ROLLING_TAG}")"
case "$manifest_status" in
  200) ;;
  404) echo unknown; exit 0 ;;
  *) echo "ERROR: the rolling ${ROLLING_TAG} manifest answered HTTP ${manifest_status}" >&2; exit 1 ;;
esac

manifest="$(registry_get "manifests/${ROLLING_TAG}" "$registry_token" \
  'application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json')"
config_digest="$(jq -er '.config.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$manifest")" || {
  echo "ERROR: the rolling ${ROLLING_TAG} manifest has no image config" >&2
  exit 1
}
config="$(registry_get "blobs/${config_digest}" "$registry_token" 'application/octet-stream')"
current="$(jq -r '.config.Labels["org.opencontainers.image.revision"] // ""' <<< "$config")"
if ! [[ "$current" =~ ^[0-9a-f]{40}$ ]]; then
  echo unknown
  exit 0
fi
if [ "$current" = "$candidate" ]; then
  echo identical
  exit 0
fi

comparison="$(env -u GITHUB_API_TOKEN curl --fail --silent --show-error \
  --connect-timeout 10 --max-time 60 \
  --retry 3 --retry-all-errors \
  --config - \
  -H 'Accept: application/vnd.github+json' \
  -H 'X-GitHub-Api-Version: 2022-11-28' \
  "https://api.github.com/repos/${mirror_repository}/compare/${current}...${candidate}?per_page=1" \
  <<< "header = \"Authorization: Bearer $GITHUB_API_TOKEN\"")"
status="$(jq -er '.status | select(. == "ahead" or . == "behind" or . == "identical" or . == "diverged")' <<< "$comparison")" || {
  echo "ERROR: the mirror comparison ${current}...${candidate} has no usable status" >&2
  exit 1
}
echo "$status"
