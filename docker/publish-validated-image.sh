#!/usr/bin/env bash
# Publish architecture-specific images only after local runtime validation.
# Immutable SHA tags are pushed first. Rolling tags are promoted as the final
# release transaction after Dom0, Firecracker, and KVM have validated and cleaned
# their persistent builder state.
set -euo pipefail

readonly REPOSITORY='anticipatercom/devshot'
readonly REGISTRY_PUSH_MAX_ATTEMPTS=5
readonly -a REGISTRY_PUSH_RETRY_DELAYS=(15 30 60 120)
readonly REGISTRY_PUSH_DEFAULT_TIMEOUT_SECONDS=1800
readonly REGISTRY_PUSH_VMM_TIMEOUT_SECONDS=7200
PROMOTION_AUTH_DIR=''

usage() {
  echo "usage: $0 reuse-immutable <arm64-dom0|arm64-fc|arm64-kvm|amd64-dom0|amd64-fc|amd64-kvm> <local-candidate> <40-char-sha> | push-immutable <arm64-dom0|arm64-fc|arm64-kvm|amd64-dom0|amd64-fc|amd64-kvm> <local-candidate> <40-char-sha> | promote-arm64-family <40-char-sha> | promote-amd64-family <40-char-sha> | promote-amd64-regular <40-char-sha> | promote-amd64-canary <40-char-sha> | rollback-amd64-family <40-char-sha>" >&2
  exit 64
}

require_sha() {
  [[ "${1:-}" =~ ^[0-9a-f]{40}$ ]] || {
    echo "ERROR: image source SHA must contain exactly 40 lowercase hex characters" >&2
    exit 64
  }
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: required command is missing: $1" >&2
    exit 1
  }
}

write_curl_auth_config() {
  local path="$1"
  [ -n "$DOCKERHUB_USERNAME" ] && [ "${#DOCKERHUB_USERNAME}" -le 128 ] \
    && [[ "$DOCKERHUB_USERNAME" =~ ^[A-Za-z0-9] ]] \
    && [[ ! "$DOCKERHUB_USERNAME" =~ [^A-Za-z0-9._-] ]] || {
    echo "ERROR: Docker Hub username contains unsupported characters" >&2
    return 1
  }
  [ -n "$DOCKERHUB_TOKEN" ] && [ "${#DOCKERHUB_TOKEN}" -le 512 ] \
    && [[ ! "$DOCKERHUB_TOKEN" =~ [^A-Za-z0-9._-] ]] || {
    echo "ERROR: Docker Hub token contains unsupported characters" >&2
    return 1
  }
  printf 'user = "%s:%s"\n' "$DOCKERHUB_USERNAME" "$DOCKERHUB_TOKEN" > "$path"
  chmod 0600 "$path"
}

bounded_delete_dockerhub_tag() {
  local curl_config="$1" tag="$2" attempt
  [[ "$tag" =~ ^(amd64|arm64)-fc$ ]] || {
    echo "ERROR: refusing to delete an unexpected Docker Hub tag: $tag" >&2
    return 1
  }
  for attempt in 1 2; do
    if timeout --foreground --signal=TERM --kill-after=15s 120s \
      env -u DOCKERHUB_TOKEN curl --config "$curl_config" \
        --fail --silent --show-error --proto '=https' \
        --connect-timeout 15 --max-time 90 --request DELETE \
        "https://hub.docker.com/v2/repositories/${REPOSITORY}/tags/${tag}/"; then
      return 0
    fi
    [ "$attempt" -eq 2 ] || echo "Retrying bounded Docker Hub tag deletion: $tag" >&2
  done
  echo "ERROR: Docker Hub tag deletion failed twice: $tag" >&2
  return 1
}

bounded_docker() {
  local seconds="$1"
  shift
  timeout --foreground --signal=TERM --kill-after=30s "${seconds}s" \
    env -u DOCKERHUB_TOKEN docker "$@"
}

registry_digest() {
  local reference="$1" manifest digest
  manifest="$(bounded_docker 180 buildx imagetools inspect "$reference" --format '{{json .Manifest}}')" || return 1
  digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$manifest")" || return 1
  printf '%s\n' "$digest"
}

registry_revision() {
  local reference="$1" image revision
  image="$(bounded_docker 180 buildx imagetools inspect "$reference" --format '{{json .Image}}')" || return 1
  revision="$(jq -er '.config.Labels["org.opencontainers.image.revision"] | select(type == "string" and test("^[0-9a-f]{40}$"))' <<< "$image")" || return 1
  printf '%s\n' "$revision"
}

registry_family_schema() {
  local reference="$1" image schema
  image="$(bounded_docker 180 buildx imagetools inspect "$reference" --format '{{json .Image}}')" || return 1
  schema="$(jq -er '.config.Labels["io.devshot.image-family.schema"] | select(. == "2" or . == "3")' <<< "$image")" || return 1
  printf '%s\n' "$schema"
}

required_family_schema() {
  case "$1" in
    arm64-kvm) printf '%s\n' 2 ;;
    amd64-kvm)
      case "${RELEASE_MODE:-}" in
        full) printf '%s\n' 2 ;;
        regular) printf '%s\n' 3 ;;
        *) echo "ERROR: AMD64 KVM requires an exact release mode" >&2; return 1 ;;
      esac
      ;;
    *) echo "ERROR: image variant has no family schema: $1" >&2; return 1 ;;
  esac
}

registry_digest_or_missing() {
  local reference="$1" output status=0 digest
  output="$(bounded_docker 180 buildx imagetools inspect "$reference" --format '{{json .Manifest}}' 2>&1)" || status=$?
  if [ "$status" -eq 0 ]; then
    digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$output")"
    printf '%s\n' "$digest"
    return 0
  fi
  if grep -Eqi 'not found|manifest unknown|no such manifest' <<< "$output"; then
    printf '%s\n' missing
    return 0
  fi
  [ -z "$output" ] || printf '%s\n' "$output" >&2
  echo "ERROR: could not determine whether immutable tag exists: $reference" >&2
  return "$status"
}

create_registry_tag_with_retry() {
  local target="$1" digest="$2" attempt
  for attempt in 1 2; do
    if bounded_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$target" "$REPOSITORY@$digest"; then
      return 0
    fi
    if [ "$attempt" -eq 1 ]; then
      echo "Retrying bounded registry tag creation: $target" >&2
    fi
  done
  echo "ERROR: registry tag creation failed twice: $target" >&2
  return 1
}

ensure_immutable_tag() {
  local reference="$1" expected_digest="$2" existing actual
  existing="$(registry_digest_or_missing "$reference")"
  if [ "$existing" = missing ]; then
    create_registry_tag_with_retry "$reference" "$expected_digest"
  elif [ "$existing" != "$expected_digest" ]; then
    echo "ERROR: immutable tag conflict for $reference: existing=$existing candidate=$expected_digest" >&2
    return 1
  else
    echo "Immutable tag already resolves to the validated digest: $reference"
  fi
  actual="$(registry_digest "$reference")"
  [ "$actual" = "$expected_digest" ] || {
    echo "ERROR: immutable tag verification failed for $reference" >&2
    return 1
  }
}

push_with_retry() {
  local candidate="$1" reference="$2" timeout_seconds="$3" variant="$4"
  local attempt delay candidate_archive_dir='' candidate_archive_path='' expected_image_id actual_image_id

  expected_image_id="$(bounded_docker 60 image inspect --format '{{.Id}}' "$candidate")"
  [[ "$expected_image_id" =~ ^sha256:[0-9a-f]{64}$ ]] || {
    echo "ERROR: validated local candidate has no immutable image ID: $candidate" >&2
    return 1
  }

  # VMM images contain multi-gigabyte qcow2 and Studio layers. Docker can drop
  # the original local tag or a referenced content blob after a long failed
  # registry copy, even while the run-scoped target alias remains. Preserve a
  # private run-local Docker archive before the first upload so every retry can
  # restore the exact already-validated image instead of rebuilding it or
  # degrading into a misleading "tag does not exist" failure.
  case "$variant" in
    *-kvm|*-fc)
      : "${RUNNER_TEMP:?RUNNER_TEMP is required for resilient VMM publication}"
      candidate_archive_dir="$(mktemp -d "${RUNNER_TEMP%/}/devshot-vmm-publish-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}-XXXXXX")"
      candidate_archive_path="$candidate_archive_dir/candidate.tar"
      chmod 0700 "$candidate_archive_dir"
      if ! bounded_docker "$timeout_seconds" image save --output "$candidate_archive_path" "$candidate"; then
        rm -rf -- "$candidate_archive_dir"
        echo "ERROR: could not preserve validated VMM candidate for registry retries: $candidate" >&2
        return 1
      fi
      chmod 0600 "$candidate_archive_path"
      ;;
  esac

  for ((attempt = 1; attempt <= REGISTRY_PUSH_MAX_ATTEMPTS; attempt++)); do
    # A failed registry upload can leave Docker's run-scoped target tag absent
    # even though the validated local candidate is still intact. Recreate that
    # exact alias before every attempt so retries do not immediately collapse
    # into "tag does not exist". The candidate name is bound to this run and
    # its architecture/revision were verified before entering this loop.
    actual_image_id="$(bounded_docker 60 image inspect --format '{{.Id}}' "$candidate" 2>/dev/null || true)"
    if [ "$actual_image_id" != "$expected_image_id" ] && [ -n "$candidate_archive_path" ]; then
      echo "Restoring exact validated VMM candidate before registry retry: $candidate" >&2
      if ! bounded_docker "$timeout_seconds" image load --input "$candidate_archive_path" >/dev/null; then
        rm -rf -- "$candidate_archive_dir"
        echo "ERROR: could not restore validated VMM candidate before registry retry: $candidate" >&2
        return 1
      fi
      actual_image_id="$(bounded_docker 60 image inspect --format '{{.Id}}' "$candidate" 2>/dev/null || true)"
    fi
    if [ "$actual_image_id" != "$expected_image_id" ]; then
      [ -z "$candidate_archive_dir" ] || rm -rf -- "$candidate_archive_dir"
      echo "ERROR: validated local candidate disappeared before registry retry: $candidate" >&2
      return 1
    fi
    if ! bounded_docker 60 tag "$candidate" "$reference"; then
      [ -z "$candidate_archive_dir" ] || rm -rf -- "$candidate_archive_dir"
      echo "ERROR: could not recreate exact run-scoped registry alias: $reference" >&2
      return 1
    fi
    if bounded_docker "$timeout_seconds" push "$reference"; then
      [ -z "$candidate_archive_dir" ] || rm -rf -- "$candidate_archive_dir"
      return 0
    fi
    [ "$attempt" -lt "$REGISTRY_PUSH_MAX_ATTEMPTS" ] || break
    if [ -n "$candidate_archive_path" ]; then
      echo "Restoring exact validated VMM candidate after bounded registry failure: $candidate" >&2
      if ! bounded_docker "$timeout_seconds" image load --input "$candidate_archive_path" >/dev/null; then
        rm -rf -- "$candidate_archive_dir"
        echo "ERROR: could not restore validated VMM candidate after registry failure: $candidate" >&2
        return 1
      fi
      actual_image_id="$(bounded_docker 60 image inspect --format '{{.Id}}' "$candidate" 2>/dev/null || true)"
      if [ "$actual_image_id" != "$expected_image_id" ]; then
        rm -rf -- "$candidate_archive_dir"
        echo "ERROR: restored VMM candidate image ID changed before registry retry: $candidate" >&2
        return 1
      fi
    fi
    delay="${REGISTRY_PUSH_RETRY_DELAYS[$((attempt - 1))]}"
    echo "Retrying immutable image push in ${delay}s after a bounded failure (attempt $((attempt + 1))/$REGISTRY_PUSH_MAX_ATTEMPTS): $reference" >&2
    sleep "$delay"
  done
  [ -z "$candidate_archive_dir" ] || rm -rf -- "$candidate_archive_dir"
  echo "ERROR: immutable image push failed after $REGISTRY_PUSH_MAX_ATTEMPTS attempts: $reference" >&2
  return 1
}

require_candidate_identity() {
  local variant="${1:-}" candidate="${2:-}" run_id run_attempt candidate_arch candidate_variant
  : "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
  : "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
  [[ "$GITHUB_RUN_ID:$GITHUB_RUN_ATTEMPT" =~ ^[0-9]+:[0-9]+$ ]] || {
    echo "ERROR: invalid GitHub Actions run identity" >&2
    exit 64
  }
  if [[ "$candidate" =~ ^devshot-(arm64|amd64)-candidate:([0-9]+)-([0-9]+)-(dom0|fc|kvm)$ ]]; then
    candidate_arch="${BASH_REMATCH[1]}"
    run_id="${BASH_REMATCH[2]}"
    run_attempt="${BASH_REMATCH[3]}"
    candidate_variant="${BASH_REMATCH[4]}"
  else
    echo "ERROR: invalid scoped image candidate: ${candidate:-missing}" >&2
    exit 64
  fi
  [ "$run_id" = "$GITHUB_RUN_ID" ] && [ "$run_attempt" = "$GITHUB_RUN_ATTEMPT" ] \
    && [ "$candidate_arch-$candidate_variant" = "$variant" ] || {
      echo "ERROR: image candidate does not belong to this job identity" >&2
      exit 64
    }
}

immutable_references() {
  local variant="${1:-}" source_sha="${2:-}"
  case "$variant" in
    arm64-dom0)
      printf '%s\n' \
        "$REPOSITORY:arm64-$source_sha" \
        "$REPOSITORY:arm64-mac-$source_sha"
      ;;
    arm64-kvm)
      printf '%s\n' "$REPOSITORY:arm64-kvm-$source_sha"
      ;;
    arm64-fc)
      printf '%s\n' "$REPOSITORY:arm64-fc-$source_sha"
      ;;
    amd64-dom0)
      printf '%s\n' "$REPOSITORY:amd64-$source_sha"
      ;;
    amd64-kvm)
      printf '%s\n' "$REPOSITORY:amd64-kvm-$source_sha"
      ;;
    amd64-fc)
      printf '%s\n' "$REPOSITORY:amd64-fc-$source_sha"
      ;;
    *)
      echo "ERROR: invalid image publication variant: $variant" >&2
      exit 64
      ;;
  esac
}

require_local_vmm_identity() {
  local variant="$1" image="$2" source_sha="$3" revision expected_schema
  case "$variant" in
    arm64-kvm|amd64-kvm|arm64-fc|amd64-fc) ;;
    *) return 0 ;;
  esac
  revision="$(bounded_docker 60 image inspect \
    --format '{{ index .Config.Labels "org.opencontainers.image.revision" }}' \
    "$image")"
  [ "$revision" = "$source_sha" ] || {
    echo "ERROR: VMM image revision label is ${revision:-missing}, expected $source_sha" >&2
    return 1
  }
  case "$variant" in
    arm64-kvm|amd64-kvm)
      expected_schema="$(required_family_schema "$variant")" || return 1
      [ "$(bounded_docker 60 image inspect \
          --format '{{ index .Config.Labels "io.devshot.image-family.schema" }}' \
          "$image")" = "$expected_schema" ] || {
        echo "ERROR: KVM image is missing required image-family schema $expected_schema" >&2
        return 1
      }
      ;;
  esac
}

# A rerun may start after a previously validated immutable image was published
# but before its artifact upload or the next job completed. Reuse only exact
# source-SHA tags in that case; never rebuild and conflict with an immutable
# digest. Exit 3 means that no exact tag exists and a fresh build is required.
reuse_immutable() {
  local variant="${1:-}" candidate="${2:-}" source_sha="${3:-}"
  local reference digest selected_reference='' selected_digest='' architecture expected_arch
  local -a immutable_tags
  require_sha "$source_sha"
  require_candidate_identity "$variant" "$candidate"
  expected_arch="${variant%%-*}"
  while IFS= read -r reference; do
    immutable_tags+=("$reference")
  done < <(immutable_references "$variant" "$source_sha")

  for reference in "${immutable_tags[@]}"; do
    digest="$(registry_digest_or_missing "$reference")"
    if [ "$digest" = missing ]; then
      continue
    fi
    if [ -n "$selected_digest" ]; then
      if [ "$digest" != "$selected_digest" ]; then
        echo "ERROR: exact immutable $variant aliases disagree; refusing retry reuse" >&2
        return 1
      fi
    else
      selected_reference="$reference"
      selected_digest="$digest"
    fi
  done
  if [ -z "$selected_reference" ]; then
    echo "No exact immutable $variant image exists; a fresh build is required"
    return 3
  fi

  bounded_docker 1800 pull "$selected_reference"
  architecture="$(bounded_docker 60 image inspect --format '{{.Architecture}}' "$selected_reference")"
  [ "$architecture" = "$expected_arch" ] || {
    echo "ERROR: refusing to reuse wrong-architecture immutable image: $selected_reference ($architecture, expected $expected_arch)" >&2
    return 1
  }
  require_local_vmm_identity "$variant" "$selected_reference" "$source_sha"
  bounded_docker 60 tag "$selected_reference" "$candidate"
  echo "Reused exact immutable $variant image $selected_reference ($selected_digest)"
}

push_immutable() {
  local variant="${1:-}" candidate="${2:-}" source_sha="${3:-}" architecture
  local immutable candidate_digest registry_candidate expected_arch push_timeout_seconds
  local -a immutable_tags
  require_sha "$source_sha"
  require_candidate_identity "$variant" "$candidate"
  expected_arch="${variant%%-*}"
  while IFS= read -r immutable; do
    immutable_tags+=("$immutable")
  done < <(immutable_references "$variant" "$source_sha")

  case "$variant" in
    arm64-dom0)
      registry_candidate="$REPOSITORY:validated-arm64-$source_sha-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
      ;;
    arm64-kvm)
      registry_candidate="$REPOSITORY:validated-arm64-kvm-$source_sha-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
      ;;
    arm64-fc)
      registry_candidate="$REPOSITORY:validated-arm64-fc-$source_sha-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
      ;;
    amd64-dom0)
      registry_candidate="$REPOSITORY:validated-amd64-$source_sha-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
      ;;
    amd64-kvm)
      registry_candidate="$REPOSITORY:validated-amd64-kvm-$source_sha-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
      ;;
    amd64-fc)
      registry_candidate="$REPOSITORY:validated-amd64-fc-$source_sha-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
      ;;
    *)
      echo "ERROR: invalid image publication variant: $variant" >&2
      exit 64
      ;;
  esac

  architecture="$(bounded_docker 60 image inspect --format '{{.Architecture}}' "$candidate")"
  [ "$architecture" = "$expected_arch" ] || {
    echo "ERROR: refusing to publish wrong-architecture candidate: $candidate ($architecture, expected $expected_arch)" >&2
    exit 1
  }
  require_local_vmm_identity "$variant" "$candidate" "$source_sha"

  # Firecracker and KVM images carry multi-gigabyte qcow2 and Studio template
  # layers. A
  # measured 20 Mbit/s builder link needs more than 30 minutes for the largest
  # layer alone, so the default bound would repeatedly terminate healthy
  # uploads. Keep the wider bound scoped to VMM images; smaller Dom0
  # publications retain the original timeout.
  case "$variant" in
    *-kvm|*-fc) push_timeout_seconds="$REGISTRY_PUSH_VMM_TIMEOUT_SECONDS" ;;
    *) push_timeout_seconds="$REGISTRY_PUSH_DEFAULT_TIMEOUT_SECONDS" ;;
  esac

  # This run-specific registry candidate is published only after the local
  # runtime validator passed. It lets us resolve the registry manifest digest
  # without ever creating local SHA/rolling tags or mutating an existing SHA.
  push_with_retry "$candidate" "$registry_candidate" "$push_timeout_seconds" "$variant"
  candidate_digest="$(registry_digest "$registry_candidate")"
  if [[ "$variant" == *-kvm || "$variant" == *-fc ]] \
    && [ "$(registry_revision "$registry_candidate")" != "$source_sha" ]; then
    echo "ERROR: published VMM image revision does not match source SHA" >&2
    return 1
  fi
  if [[ "$variant" == *-kvm ]] \
    && [ "$(registry_family_schema "$registry_candidate")" != "$(required_family_schema "$variant")" ]; then
    echo "ERROR: published KVM image has the wrong image-family schema" >&2
    return 1
  fi
  bounded_docker 120 image rm "$registry_candidate" >/dev/null

  for immutable in "${immutable_tags[@]}"; do
    ensure_immutable_tag "$immutable" "$candidate_digest"
  done
  echo "Published validated immutable $variant image: $candidate_digest"
}

promote_amd64_family() {
  local source_sha="${1:-}" mode="${2:-}" auth_dir curl_config dom0_digest fc_digest kvm_digest expected_schema
  local old_dom0 old_fc old_kvm actual promotion_started=0 promotion_failed=0 rollback_failed=0
  require_sha "$source_sha"
  case "$mode:${RELEASE_MODE:-}" in
    full:full) expected_schema=2 ;;
    regular:regular) expected_schema=3 ;;
    *) echo "ERROR: AMD64 promotion command does not match the exact release mode" >&2; exit 64 ;;
  esac
  : "${DOCKERHUB_USERNAME:?DOCKERHUB_USERNAME is required}"
  : "${DOCKERHUB_TOKEN:?DOCKERHUB_TOKEN is required}"
  : "${RUNNER_TEMP:?RUNNER_TEMP is required}"
  : "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
  : "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
  [[ "$GITHUB_RUN_ID:$GITHUB_RUN_ATTEMPT" =~ ^[0-9]+:[0-9]+$ ]]
  case "$RUNNER_TEMP" in
    /*) ;;
    *) echo "ERROR: RUNNER_TEMP must be absolute" >&2; exit 64 ;;
  esac
  [ "$RUNNER_TEMP" != / ] || { echo "ERROR: RUNNER_TEMP must not be root" >&2; exit 64; }

  auth_dir="${RUNNER_TEMP%/}/devshot-amd64-promotion-auth-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  case "$auth_dir" in
    "${RUNNER_TEMP%/}"/devshot-amd64-promotion-auth-*) ;;
    *) echo "ERROR: unsafe AMD64 promotion authentication directory" >&2; exit 64 ;;
  esac
  rm -rf -- "$auth_dir"
  install -d -m 0700 "$auth_dir"
  cleanup_auth() {
    local status=$?
    trap - EXIT INT TERM
    rm -rf -- "$auth_dir" || exit 1
    exit "$status"
  }
  trap cleanup_auth EXIT
  curl_config="$auth_dir/curl-auth.conf"
  write_curl_auth_config "$curl_config"

  auth_docker() {
    local seconds="$1"
    shift
    timeout --foreground --signal=TERM --kill-after=30s "${seconds}s" \
      env -u DOCKERHUB_TOKEN docker --config "$auth_dir" "$@"
  }
  auth_digest() {
    local manifest digest
    manifest="$(auth_docker 180 buildx imagetools inspect "$1" --format '{{json .Manifest}}')" || return 1
    digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$manifest")" || return 1
    printf '%s\n' "$digest"
  }
  auth_digest_or_missing() {
    local reference="$1" output status=0 digest
    output="$(auth_docker 180 buildx imagetools inspect "$reference" --format '{{json .Manifest}}' 2>&1)" || status=$?
    if [ "$status" -eq 0 ]; then
      digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$output")"
      printf '%s\n' "$digest"
      return 0
    fi
    if grep -Eqi 'not found|manifest unknown|no such manifest' <<< "$output"; then
      printf '%s\n' missing
      return 0
    fi
    [ -z "$output" ] || printf '%s\n' "$output" >&2
    echo "ERROR: could not determine whether rolling tag exists: $reference" >&2
    return "$status"
  }
  restore_fc() {
    if [ "$old_fc" = missing ]; then
      bounded_delete_dockerhub_tag "$curl_config" amd64-fc || return 1
      [ "$(auth_digest_or_missing "$REPOSITORY:amd64-fc")" = missing ] || return 1
    else
      auth_docker 600 buildx imagetools create --prefer-index=false \
        --tag "$REPOSITORY:amd64-fc" "$REPOSITORY@$old_fc" || return 1
      [ "$(auth_digest "$REPOSITORY:amd64-fc" 2>/dev/null || true)" = "$old_fc" ] || return 1
    fi
  }
  restore_previous() {
    rollback_failed=0
    auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:amd64" "$REPOSITORY@$old_dom0" || rollback_failed=1
    if [ "$mode" = full ]; then
      restore_fc || rollback_failed=1
    fi
    auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:amd64-kvm" "$REPOSITORY@$old_kvm" || rollback_failed=1
    actual="$(auth_digest "$REPOSITORY:amd64" 2>/dev/null || true)"
    [ "$actual" = "$old_dom0" ] || rollback_failed=1
    actual="$(auth_digest "$REPOSITORY:amd64-kvm" 2>/dev/null || true)"
    [ "$actual" = "$old_kvm" ] || rollback_failed=1
    if [ "$mode" = regular ]; then
      actual="$(auth_digest_or_missing "$REPOSITORY:amd64-fc" 2>/dev/null || true)"
      if [ "$actual" != "$old_fc" ]; then
        echo "ERROR: Firecracker rolling digest changed during regular AMD64 rollback" >&2
        rollback_failed=1
      fi
    fi
    [ "$rollback_failed" -eq 0 ] || {
      echo "ERROR: AMD64 rolling-tag rollback did not restore the previous family" >&2
      return 1
    }
    echo "Previous AMD64 rolling tags restored"
  }
  handle_signal() {
    local code="$1"
    trap - INT TERM
    if [ "$promotion_started" -eq 1 ]; then
      restore_previous || true
    fi
    exit "$code"
  }
  printf '%s' "$DOCKERHUB_TOKEN" \
    | timeout --foreground --signal=TERM --kill-after=15s 120s \
        env -u DOCKERHUB_TOKEN docker --config "$auth_dir" login \
          --username "$DOCKERHUB_USERNAME" --password-stdin

  dom0_digest="$(auth_digest "$REPOSITORY:amd64-$source_sha")"
  kvm_digest="$(auth_digest "$REPOSITORY:amd64-kvm-$source_sha")"
  if [ "$mode" = full ]; then
    fc_digest="$(auth_digest "$REPOSITORY:amd64-fc-$source_sha")"
    [ "$(registry_revision "$REPOSITORY:amd64-fc-$source_sha")" = "$source_sha" ] || {
      echo "ERROR: AMD64 Firecracker immutable revision does not match promotion source" >&2
      exit 1
    }
  fi
  [ "$(registry_revision "$REPOSITORY:amd64-kvm-$source_sha")" = "$source_sha" ] || {
    echo "ERROR: AMD64 KVM immutable revision does not match promotion source" >&2
    exit 1
  }
  [ "$(registry_family_schema "$REPOSITORY:amd64-kvm-$source_sha")" = "$expected_schema" ] || {
    echo "ERROR: AMD64 KVM immutable has the wrong image-family schema" >&2
    exit 1
  }
  old_dom0="$(auth_digest "$REPOSITORY:amd64")"
  old_fc="$(auth_digest_or_missing "$REPOSITORY:amd64-fc")"
  old_kvm="$(auth_digest "$REPOSITORY:amd64-kvm")"
  trap 'handle_signal 130' INT
  trap 'handle_signal 143' TERM
  promotion_started=1

  if ! auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:amd64" "$REPOSITORY@$dom0_digest"; then
    promotion_failed=1
  elif [ "$mode" = full ]; then
    if ! auth_docker 600 buildx imagetools create --prefer-index=false \
        --tag "$REPOSITORY:amd64-fc" "$REPOSITORY@$fc_digest"; then
      promotion_failed=1
    fi
  fi
  if [ "$promotion_failed" -eq 0 ] \
      && ! auth_docker 600 buildx imagetools create --prefer-index=false \
        --tag "$REPOSITORY:amd64-kvm" "$REPOSITORY@$kvm_digest"; then
    promotion_failed=1
  fi
  actual="$(auth_digest "$REPOSITORY:amd64" 2>/dev/null || true)"
  [ "$actual" = "$dom0_digest" ] || { echo "ERROR: promoted AMD64 Dom0 digest did not verify" >&2; promotion_failed=1; }
  if [ "$mode" = full ]; then
    actual="$(auth_digest "$REPOSITORY:amd64-fc" 2>/dev/null || true)"
    [ "$actual" = "$fc_digest" ] || { echo "ERROR: promoted AMD64 Firecracker digest did not verify" >&2; promotion_failed=1; }
  else
    actual="$(auth_digest_or_missing "$REPOSITORY:amd64-fc")"
    [ "$actual" = "$old_fc" ] || { echo "ERROR: regular AMD64 promotion changed the Firecracker rolling digest" >&2; promotion_failed=1; }
  fi
  actual="$(auth_digest "$REPOSITORY:amd64-kvm" 2>/dev/null || true)"
  [ "$actual" = "$kvm_digest" ] || { echo "ERROR: promoted AMD64 KVM commit marker did not verify" >&2; promotion_failed=1; }
  if [ "$promotion_failed" -ne 0 ]; then
    restore_previous || true
    exit 1
  fi
  promotion_started=0
  rm -rf -- "$auth_dir"
  trap - EXIT INT TERM
  if [ "$mode" = full ]; then
    echo "Promoted validated AMD64 family: dom0=$dom0_digest fc=$fc_digest kvm=$kvm_digest"
  else
    echo "Promoted validated regular AMD64 family: dom0=$dom0_digest fc=unchanged kvm=$kvm_digest"
  fi
}

promote_arm64_family() {
  local source_sha="${1:-}" auth_dir curl_config journal_path journal_lock_path journal_tmp=''
  local promotion_failed=0 rollback_failed=0 promotion_started=0 promotion_superseded=0
  local dom0_digest fc_digest kvm_digest tag actual
  local -a rolling_tags=(arm64 arm64-mac arm64-fc arm64-kvm)
  local -a previous_digests=()

  require_sha "$source_sha"
  : "${DOCKERHUB_USERNAME:?DOCKERHUB_USERNAME is required}"
  : "${DOCKERHUB_TOKEN:?DOCKERHUB_TOKEN is required}"
  : "${RUNNER_TEMP:?RUNNER_TEMP is required}"
  : "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
  : "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
  : "${PROMOTION_STATE_DIR:?PROMOTION_STATE_DIR is required}"
  require_command flock
  [[ "$GITHUB_RUN_ID:$GITHUB_RUN_ATTEMPT" =~ ^[0-9]+:[0-9]+$ ]] || {
    echo "ERROR: invalid GitHub Actions run identity" >&2
    exit 64
  }
  case "$RUNNER_TEMP" in
    /*) ;;
    *) echo "ERROR: RUNNER_TEMP must be absolute" >&2; exit 64 ;;
  esac
  [ "$RUNNER_TEMP" != / ] || { echo "ERROR: RUNNER_TEMP must not be root" >&2; exit 64; }
  case "$PROMOTION_STATE_DIR" in
    /*) ;;
    *) echo "ERROR: PROMOTION_STATE_DIR must be absolute" >&2; exit 64 ;;
  esac
  [ "$PROMOTION_STATE_DIR" != / ] && [ -d "$PROMOTION_STATE_DIR" ] \
    && [ -w "$PROMOTION_STATE_DIR" ] || {
      echo "ERROR: PROMOTION_STATE_DIR must be a writable, pre-created non-root directory" >&2
      exit 64
    }
  if ! python3 - "$PROMOTION_STATE_DIR" <<'PY'
import os
import stat
import sys

path = sys.argv[1]
st = os.lstat(path)
valid = (
    stat.S_ISDIR(st.st_mode)
    and st.st_uid == os.geteuid()
    and stat.S_IMODE(st.st_mode) & 0o077 == 0
)
raise SystemExit(0 if valid else 1)
PY
  then
    echo "ERROR: PROMOTION_STATE_DIR must be owned by this user with mode 0700" >&2
    exit 64
  fi

  journal_path="${PROMOTION_STATE_DIR%/}/arm64-promotion.journal"
  journal_lock_path="${PROMOTION_STATE_DIR%/}/arm64-promotion.lock"
  umask 077
  [ ! -L "$journal_lock_path" ] || {
    echo "ERROR: refusing symlinked ARM64 promotion lock" >&2
    exit 1
  }
  exec 9> "$journal_lock_path"
  chmod 0600 "$journal_lock_path"
  if ! flock --exclusive --nonblock 9; then
    echo "ERROR: another ARM64 rolling-tag promotion owns the persistent journal" >&2
    exit 1
  fi

  auth_dir="${RUNNER_TEMP%/}/devshot-promotion-auth-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  PROMOTION_AUTH_DIR="$auth_dir"
  case "$auth_dir" in
    "${RUNNER_TEMP%/}"/devshot-promotion-auth-*) ;;
    *) echo "ERROR: unsafe promotion authentication directory" >&2; exit 64 ;;
  esac
  rm -rf -- "$auth_dir"
  install -d -m 0700 "$auth_dir"
  remove_promotion_auth() {
    [ -z "${PROMOTION_AUTH_DIR:-}" ] && return 0
    rm -rf -- "$PROMOTION_AUTH_DIR" || return 1
    [ ! -e "$PROMOTION_AUTH_DIR" ] || return 1
    PROMOTION_AUTH_DIR=''
  }
  cleanup_auth() {
    local status=$? cleanup_status=0
    trap - EXIT INT TERM
    # `journal_tmp` is a `local` of the promoting function. When the EXIT
    # trap fires after that function has already returned — every early
    # validation failure does exactly that — the name is gone, and under
    # `set -u` the bare expansion aborted cleanup_auth right here, BEFORE
    # the credentials were removed. Default the expansions so the isolated
    # auth directory is always torn down.
    if [ -n "${journal_tmp:-}" ]; then
      rm -f -- "${journal_tmp:-}" || cleanup_status=1
      journal_tmp=''
    fi
    remove_promotion_auth || cleanup_status=1
    if [ "$status" -ne 0 ]; then
      exit "$status"
    fi
    exit "$cleanup_status"
  }
  trap cleanup_auth EXIT
  curl_config="$auth_dir/curl-auth.conf"
  write_curl_auth_config "$curl_config"

  printf '%s' "$DOCKERHUB_TOKEN" \
    | timeout --foreground --signal=TERM --kill-after=15s 120s \
        env -u DOCKERHUB_TOKEN docker --config "$auth_dir" login \
          --username "$DOCKERHUB_USERNAME" --password-stdin

  auth_docker() {
    local seconds="$1"
    shift
    timeout --foreground --signal=TERM --kill-after=30s "${seconds}s" \
      env -u DOCKERHUB_TOKEN docker --config "$auth_dir" "$@"
  }
  auth_digest() {
    local manifest digest
    manifest="$(auth_docker 180 buildx imagetools inspect "$1" --format '{{json .Manifest}}')" || return 1
    digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$manifest")" || return 1
    printf '%s\n' "$digest"
  }
  auth_digest_or_missing() {
    local reference="$1" output status=0 digest
    output="$(auth_docker 180 buildx imagetools inspect "$reference" --format '{{json .Manifest}}' 2>&1)" || status=$?
    if [ "$status" -eq 0 ]; then
      digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$output")"
      printf '%s\n' "$digest"
      return 0
    fi
    if grep -Eqi 'not found|manifest unknown|no such manifest' <<< "$output"; then
      printf '%s\n' missing
      return 0
    fi
    [ -z "$output" ] || printf '%s\n' "$output" >&2
    echo "ERROR: could not determine whether rolling tag exists: $reference" >&2
    return "$status"
  }

  restore_previous_tags() {
    local index old_digest rolling rollback_actual
    rollback_failed=0
    echo "Restoring the previous ARM64 rolling-tag set" >&2
    for index in "${!rolling_tags[@]}"; do
      rolling="${rolling_tags[$index]}"
      old_digest="${previous_digests[$index]}"
      if [ "$old_digest" = missing ]; then
        if [ "$rolling" != arm64-fc ] \
          || ! bounded_delete_dockerhub_tag "$curl_config" "$rolling"; then
          rollback_failed=1
        fi
      elif ! auth_docker 600 buildx imagetools create --prefer-index=false \
          --tag "$REPOSITORY:$rolling" "$REPOSITORY@$old_digest"; then
          rollback_failed=1
      fi
    done
    for index in "${!rolling_tags[@]}"; do
      rolling="${rolling_tags[$index]}"
      old_digest="${previous_digests[$index]}"
      rollback_actual="$(auth_digest_or_missing "$REPOSITORY:$rolling" 2>/dev/null || true)"
      [ "$rollback_actual" = "$old_digest" ] || rollback_failed=1
    done
    if [ "$rollback_failed" -ne 0 ]; then
      echo "ERROR: ARM64 rolling-tag rollback did not restore every previous digest" >&2
      return 1
    fi
    echo "Previous ARM64 rolling tags restored"
  }

  fsync_path() {
    python3 - "$1" <<'PY'
import os
import sys

path = sys.argv[1]
flags = os.O_RDONLY
if os.path.isdir(path) and hasattr(os, "O_DIRECTORY"):
    flags |= os.O_DIRECTORY
fd = os.open(path, flags)
try:
    os.fsync(fd)
finally:
    os.close(fd)
PY
  }

  clear_journal() {
    rm -f -- "$journal_path" || return 1
    [ ! -e "$journal_path" ] || return 1
    fsync_path "$PROMOTION_STATE_DIR"
  }

  verify_superseding_family() {
    local expected_dom0="$1" expected_mac="$2" expected_fc="$3" expected_kvm="$4"
    local helper helper_output verified_dom0 verified_mac verified_fc verified_kvm
    helper="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/recover-published-family.sh" || {
      echo "ERROR: could not resolve trusted family verification helper" >&2
      return 1
    }
    [ -f "$helper" ] && [ ! -L "$helper" ] || {
      echo "ERROR: trusted family verification helper is missing" >&2
      return 1
    }
    if ! helper_output="$(bash "$helper" --verify-only arm64)"; then
      echo "ERROR: unrelated ARM64 rolling tags are not a coherent validated family" >&2
      return 1
    fi

    # The helper brackets all rolling reads with the KVM commit marker. Re-read
    # the exact observed family before retiring the journal so a tag change
    # between helper completion and this process remains fail-closed.
    verified_dom0="$(auth_digest "$REPOSITORY:arm64")" || return 1
    verified_mac="$(auth_digest "$REPOSITORY:arm64-mac")" || return 1
    verified_fc="$(auth_digest "$REPOSITORY:arm64-fc")" || return 1
    verified_kvm="$(auth_digest "$REPOSITORY:arm64-kvm")" || return 1
    if [ "$verified_dom0" != "$expected_dom0" ] \
      || [ "$verified_mac" != "$expected_mac" ] \
      || [ "$verified_fc" != "$expected_fc" ] \
      || [ "$verified_kvm" != "$expected_kvm" ]; then
      echo "ERROR: superseding ARM64 rolling family changed before journal retirement" >&2
      return 1
    fi
    printf '%s\n' "$helper_output"
  }

  restore_legacy_v1_tags() {
    local old_dom0="$1" old_mac="$2" old_kvm="$3" restored
    rollback_failed=0
    echo "Restoring the previous ARM64 rolling-tag set from legacy journal" >&2
    auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:arm64" "$REPOSITORY@$old_dom0" || rollback_failed=1
    auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:arm64-mac" "$REPOSITORY@$old_mac" || rollback_failed=1
    auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:arm64-kvm" "$REPOSITORY@$old_kvm" || rollback_failed=1
    for tag in arm64 arm64-mac arm64-kvm; do
      case "$tag" in
        arm64) restored="$old_dom0" ;;
        arm64-mac) restored="$old_mac" ;;
        arm64-kvm) restored="$old_kvm" ;;
      esac
      [ "$(auth_digest "$REPOSITORY:$tag" 2>/dev/null || true)" = "$restored" ] \
        || rollback_failed=1
    done
    [ "$rollback_failed" -eq 0 ] || {
      echo "ERROR: legacy ARM64 rolling-tag rollback did not restore every previous digest" >&2
      return 1
    }
  }

  recover_pending_promotion() {
    local journal_content version journal_repo journal_sha target_dom0 target_fc target_kvm
    local old_dom0 old_mac old_fc old_kvm old_run old_attempt extra
    local current_dom0 current_mac current_fc current_kvm
    local unrelated_digest=0
    local -a target_digests=() current_digests=()
    [ -e "$journal_path" ] || return 0
    [ -f "$journal_path" ] && [ ! -L "$journal_path" ] || {
      echo "ERROR: refusing invalid persistent ARM64 promotion journal" >&2
      return 1
    }
    journal_content="$(< "$journal_path")"
    if [ -z "$journal_content" ] || [[ "$journal_content" == *$'\n'* ]]; then
      echo "ERROR: persistent ARM64 promotion journal is malformed" >&2
      return 1
    fi
    version="${journal_content%%$'\t'*}"
    if [ "$version" = v1 ]; then
      IFS=$'\t' read -r version journal_repo journal_sha target_dom0 target_kvm \
        old_dom0 old_mac old_kvm old_run old_attempt extra <<< "$journal_content" || return 1
      if [ "$journal_repo" != "$REPOSITORY" ] \
        || ! [[ "$journal_sha" =~ ^[0-9a-f]{40}$ ]] \
        || ! [[ "$target_dom0" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || ! [[ "$target_kvm" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || ! [[ "$old_dom0" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || ! [[ "$old_mac" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || ! [[ "$old_kvm" =~ ^sha256:[0-9a-f]{64}$ ]] \
        || ! [[ "$old_run:$old_attempt" =~ ^[0-9]+:[0-9]+$ ]] \
        || [ -n "${extra:-}" ]; then
        echo "ERROR: persistent ARM64 promotion journal is malformed" >&2
        return 1
      fi
      echo "Recovering interrupted legacy ARM64 promotion from run $old_run attempt $old_attempt" >&2
      current_dom0="$(auth_digest "$REPOSITORY:arm64")"
      current_mac="$(auth_digest "$REPOSITORY:arm64-mac")"
      current_kvm="$(auth_digest "$REPOSITORY:arm64-kvm")"
      if [ "$current_dom0" = "$target_dom0" ] \
        && [ "$current_mac" = "$target_dom0" ] \
        && [ "$current_kvm" = "$target_kvm" ]; then
        echo "Interrupted legacy promotion already reached its complete target tag set"
      elif [ "$current_dom0" = "$old_dom0" ] \
        && [ "$current_mac" = "$old_mac" ] \
        && [ "$current_kvm" = "$old_kvm" ]; then
        echo "Interrupted legacy promotion left its complete previous tag set unchanged"
      elif { [ "$current_dom0" != "$old_dom0" ] && [ "$current_dom0" != "$target_dom0" ]; } \
        || { [ "$current_mac" != "$old_mac" ] && [ "$current_mac" != "$target_dom0" ]; } \
        || { [ "$current_kvm" != "$old_kvm" ] && [ "$current_kvm" != "$target_kvm" ]; }; then
        current_fc="$(auth_digest_or_missing "$REPOSITORY:arm64-fc")"
        if [ "$current_dom0" = "$current_mac" ] && [ "$current_fc" != missing ] \
          && verify_superseding_family "$current_dom0" "$current_mac" "$current_fc" "$current_kvm"; then
          promotion_superseded=1
          echo "A coherent validated ARM64 family superseded the stale legacy promotion journal"
          return 0
        fi
        echo "ERROR: rolling ARM64 tags contain an unrelated digest; refusing journal recovery because the family is incoherent" >&2
        return 1
      else
        restore_legacy_v1_tags "$old_dom0" "$old_mac" "$old_kvm" || return 1
      fi
      clear_journal || {
        echo "ERROR: restored legacy tags but could not clear persistent promotion journal" >&2
        return 1
      }
      return 0
    fi

    IFS=$'\t' read -r version journal_repo journal_sha target_dom0 target_fc target_kvm \
      old_dom0 old_mac old_fc old_kvm old_run old_attempt extra <<< "$journal_content" || return 1
    if [ "$version" != v2 ] \
      || [ "$journal_repo" != "$REPOSITORY" ] \
      || ! [[ "$journal_sha" =~ ^[0-9a-f]{40}$ ]] \
      || ! [[ "$target_dom0" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$target_fc" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$target_kvm" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$old_dom0" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$old_mac" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$old_fc" = missing || "$old_fc" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$old_kvm" =~ ^sha256:[0-9a-f]{64}$ ]] \
      || ! [[ "$old_run:$old_attempt" =~ ^[0-9]+:[0-9]+$ ]] \
      || [ -n "${extra:-}" ]; then
      echo "ERROR: persistent ARM64 promotion journal is malformed" >&2
      return 1
    fi
    previous_digests=("$old_dom0" "$old_mac" "$old_fc" "$old_kvm")
    target_digests=("$target_dom0" "$target_dom0" "$target_fc" "$target_kvm")
    echo "Recovering interrupted ARM64 promotion from run $old_run attempt $old_attempt" >&2
    current_dom0="$(auth_digest "$REPOSITORY:arm64")"
    current_mac="$(auth_digest "$REPOSITORY:arm64-mac")"
    current_fc="$(auth_digest_or_missing "$REPOSITORY:arm64-fc")"
    current_kvm="$(auth_digest "$REPOSITORY:arm64-kvm")"
    if [ "$current_dom0" = "$target_dom0" ] \
      && [ "$current_mac" = "$target_dom0" ] \
      && [ "$current_fc" = "$target_fc" ] \
      && [ "$current_kvm" = "$target_kvm" ]; then
      echo "Interrupted promotion already reached the complete target tag set"
    elif [ "$current_dom0" = "$old_dom0" ] \
      && [ "$current_mac" = "$old_mac" ] \
      && [ "$current_fc" = "$old_fc" ] \
      && [ "$current_kvm" = "$old_kvm" ]; then
      echo "Interrupted promotion left the complete previous tag set unchanged"
    else
      current_digests=("$current_dom0" "$current_mac" "$current_fc" "$current_kvm")
      for index in "${!rolling_tags[@]}"; do
        if [ "${current_digests[$index]}" != "${previous_digests[$index]}" ] \
          && [ "${current_digests[$index]}" != "${target_digests[$index]}" ]; then
          unrelated_digest=1
        fi
      done
      if [ "$unrelated_digest" -eq 1 ]; then
        if [ "$current_dom0" = "$current_mac" ] \
          && [ "$current_fc" != missing ] \
          && verify_superseding_family "$current_dom0" "$current_mac" "$current_fc" "$current_kvm"; then
          promotion_superseded=1
          previous_digests=()
          echo "A coherent validated ARM64 family superseded the stale promotion journal"
          return 0
        fi
        echo "ERROR: rolling ARM64 tags contain an unrelated digest; refusing journal recovery because the family is incoherent" >&2
        return 1
      fi
      restore_previous_tags || return 1
    fi
    clear_journal || {
      echo "ERROR: restored tags but could not clear persistent promotion journal" >&2
      return 1
    }
    previous_digests=()
  }

  write_journal() {
    journal_tmp="$(mktemp "${PROMOTION_STATE_DIR%/}/.arm64-promotion.journal.XXXXXX")"
    chmod 0600 "$journal_tmp"
    printf 'v2\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$REPOSITORY" \
      "$source_sha" \
      "$dom0_digest" \
      "$fc_digest" \
      "$kvm_digest" \
      "${previous_digests[0]}" \
      "${previous_digests[1]}" \
      "${previous_digests[2]}" \
      "${previous_digests[3]}" \
      "$GITHUB_RUN_ID" \
      "$GITHUB_RUN_ATTEMPT" > "$journal_tmp"
    fsync_path "$journal_tmp"
    mv -f -- "$journal_tmp" "$journal_path"
    journal_tmp=''
    fsync_path "$PROMOTION_STATE_DIR"
  }

  recover_pending_promotion

  if [ "$promotion_superseded" -eq 1 ]; then
    if ! remove_promotion_auth; then
      echo "ERROR: failed to remove isolated credentials before retiring a superseded journal" >&2
      exit 1
    fi
    clear_journal || {
      echo "ERROR: could not atomically retire superseded ARM64 promotion journal" >&2
      exit 1
    }
    trap - EXIT INT TERM
    echo "Preserved the coherent superseding ARM64 rolling family; stale promotion skipped"
    return 0
  fi

  dom0_digest="$(auth_digest "$REPOSITORY:arm64-$source_sha")"
  [ "$(auth_digest "$REPOSITORY:arm64-mac-$source_sha")" = "$dom0_digest" ] || {
    echo "ERROR: validated immutable Dom0 aliases do not match" >&2
    exit 1
  }
  fc_digest="$(auth_digest "$REPOSITORY:arm64-fc-$source_sha")"
  [ "$(registry_revision "$REPOSITORY:arm64-fc-$source_sha")" = "$source_sha" ] || {
    echo "ERROR: ARM64 Firecracker immutable revision does not match promotion source" >&2
    exit 1
  }
  kvm_digest="$(auth_digest "$REPOSITORY:arm64-kvm-$source_sha")"
  [ "$(registry_revision "$REPOSITORY:arm64-kvm-$source_sha")" = "$source_sha" ] || {
    echo "ERROR: ARM64 KVM immutable revision does not match promotion source" >&2
    exit 1
  }
  [ "$(registry_family_schema "$REPOSITORY:arm64-kvm-$source_sha")" = 2 ] || {
    echo "ERROR: ARM64 KVM immutable does not require the complete Firecracker family" >&2
    exit 1
  }

  # Snapshot every previous rolling target before the first mutation. A normal
  # registry error or failed post-promotion verification restores this set.
  for tag in "${rolling_tags[@]}"; do
    actual="$(auth_digest_or_missing "$REPOSITORY:$tag")"
    if [ "$actual" = missing ] && [ "$tag" != arm64-fc ]; then
      echo "ERROR: required previous ARM64 rolling tag is missing: $tag" >&2
      exit 1
    fi
    previous_digests+=("$actual")
  done

  handle_signal() {
    local exit_code="$1"
    trap - INT TERM
    if [ "$promotion_started" -eq 1 ]; then
      if restore_previous_tags; then
        clear_journal || true
      fi
    fi
    exit "$exit_code"
  }

  write_journal
  trap 'handle_signal 130' INT
  trap 'handle_signal 143' TERM
  promotion_started=1

  if ! auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:arm64" \
      --tag "$REPOSITORY:arm64-mac" \
      "$REPOSITORY@$dom0_digest"; then
    promotion_failed=1
  elif ! auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:arm64-fc" \
      "$REPOSITORY@$fc_digest"; then
    promotion_failed=1
  elif ! auth_docker 600 buildx imagetools create --prefer-index=false \
      --tag "$REPOSITORY:arm64-kvm" \
      "$REPOSITORY@$kvm_digest"; then
    promotion_failed=1
  fi

  if [ "$promotion_failed" -eq 0 ]; then
    for tag in arm64 arm64-mac; do
      actual="$(auth_digest "$REPOSITORY:$tag" 2>/dev/null || true)"
      [ "$actual" = "$dom0_digest" ] || { echo "ERROR: promoted $tag digest did not verify" >&2; promotion_failed=1; }
    done
    actual="$(auth_digest "$REPOSITORY:arm64-fc" 2>/dev/null || true)"
    [ "$actual" = "$fc_digest" ] || { echo "ERROR: promoted ARM64 Firecracker digest did not verify: actual=${actual:-missing} expected=$fc_digest" >&2; promotion_failed=1; }
    actual="$(auth_digest "$REPOSITORY:arm64-kvm" 2>/dev/null || true)"
    [ "$actual" = "$kvm_digest" ] || { echo "ERROR: promoted ARM64 KVM commit marker did not verify" >&2; promotion_failed=1; }
  fi

  if [ "$promotion_failed" -ne 0 ]; then
    if restore_previous_tags; then
      clear_journal || true
    fi
    exit 1
  fi

  # Deleting the isolated Docker config is the actual credential revocation;
  # `docker logout` only edits this same file. Complete it before reporting a
  # successful rolling promotion. If it fails, restore the prior public tags.
  if ! remove_promotion_auth; then
    echo "ERROR: failed to remove isolated rolling-promotion credentials" >&2
    if restore_previous_tags; then
      clear_journal || true
    fi
    exit 1
  fi
  promotion_started=0
  if ! clear_journal; then
    echo "ERROR: promoted tags are consistent, but the persistent promotion journal could not be cleared" >&2
    exit 1
  fi
  trap - EXIT INT TERM

  echo "Promoted validated ARM64 family: dom0=$dom0_digest fc=$fc_digest kvm=$kvm_digest"
}

# Spec 488 step 2.6 — the canary tag. A validated KVM image goes to
# `amd64-kvm-canary` first; the rolling family (`amd64`, `amd64-kvm`,
# `amd64-fc`) moves later, in promote-images.yml, after the template bake and
# the canary verdict. The canary tag is outside the family: no host that
# tracks a rolling tag and no recovery (recover-published-family.sh matches
# only `amd64-kvm-<40 hex>`) reads it.
promote_amd64_canary() {
  local source_sha="${1:-}" auth_dir expected_schema kvm_digest actual
  require_sha "$source_sha"
  : "${DOCKERHUB_USERNAME:?DOCKERHUB_USERNAME is required}"
  : "${DOCKERHUB_TOKEN:?DOCKERHUB_TOKEN is required}"
  : "${RUNNER_TEMP:?RUNNER_TEMP is required}"
  : "${GITHUB_RUN_ID:?GITHUB_RUN_ID is required}"
  : "${GITHUB_RUN_ATTEMPT:?GITHUB_RUN_ATTEMPT is required}"
  [[ "$GITHUB_RUN_ID:$GITHUB_RUN_ATTEMPT" =~ ^[0-9]+:[0-9]+$ ]]
  case "$RUNNER_TEMP" in
    /*) ;;
    *) echo "ERROR: RUNNER_TEMP must be absolute" >&2; exit 64 ;;
  esac
  [ "$RUNNER_TEMP" != / ] || { echo "ERROR: RUNNER_TEMP must not be root" >&2; exit 64; }
  expected_schema="$(required_family_schema amd64-kvm)" || exit 64

  auth_dir="${RUNNER_TEMP%/}/devshot-amd64-canary-auth-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  rm -rf -- "$auth_dir"
  install -d -m 0700 "$auth_dir"
  cleanup_canary_auth() {
    local status=$?
    trap - EXIT INT TERM
    rm -rf -- "$auth_dir" || exit 1
    exit "$status"
  }
  trap cleanup_canary_auth EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  canary_docker() {
    local seconds="$1"
    shift
    timeout --foreground --signal=TERM --kill-after=30s "${seconds}s" \
      env -u DOCKERHUB_TOKEN docker --config "$auth_dir" "$@"
  }
  canary_digest() {
    local manifest digest
    manifest="$(canary_docker 180 buildx imagetools inspect "$1" --format '{{json .Manifest}}')" || return 1
    digest="$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$manifest")" || return 1
    printf '%s\n' "$digest"
  }
  printf '%s' "$DOCKERHUB_TOKEN" \
    | timeout --foreground --signal=TERM --kill-after=15s 120s \
        env -u DOCKERHUB_TOKEN docker --config "$auth_dir" login \
          --username "$DOCKERHUB_USERNAME" --password-stdin

  kvm_digest="$(canary_digest "$REPOSITORY:amd64-kvm-$source_sha")"
  [ "$(registry_revision "$REPOSITORY:amd64-kvm-$source_sha")" = "$source_sha" ] || {
    echo "ERROR: AMD64 KVM immutable revision does not match the canary source" >&2
    exit 1
  }
  [ "$(registry_family_schema "$REPOSITORY:amd64-kvm-$source_sha")" = "$expected_schema" ] || {
    echo "ERROR: AMD64 KVM immutable has the wrong image-family schema" >&2
    exit 1
  }
  # One tag, no transaction: when the move fails the canary tag still names
  # the previous validated image, which is what a failed step should leave.
  canary_docker 600 buildx imagetools create --prefer-index=false \
    --tag "$REPOSITORY:amd64-kvm-canary" "$REPOSITORY@$kvm_digest" || {
      echo "ERROR: the AMD64 KVM canary tag could not be moved" >&2
      exit 1
    }
  actual="$(canary_digest "$REPOSITORY:amd64-kvm-canary" 2>/dev/null || true)"
  [ "$actual" = "$kvm_digest" ] || {
    echo "ERROR: the AMD64 KVM canary tag did not verify" >&2
    exit 1
  }
  rm -rf -- "$auth_dir"
  trap - EXIT INT TERM
  echo "Moved the AMD64 KVM canary tag: kvm=$kvm_digest (rolling tags unchanged)"
}

# Spec 488 step 2.3/2.6 — go back to a family that was validated and published
# before. The family is moved by the same transaction as a promotion (Dom0
# first, KVM commit marker last, the previous family restored on failure); the
# mode is read from the immutable image itself: schema 3 is a regular release
# (Firecracker untouched), schema 2 a full one. The canary tag follows, so the
# canary host goes back too.
rollback_amd64_family() {
  local source_sha="${1:-}" schema mode
  require_sha "$source_sha"
  schema="$(registry_family_schema "$REPOSITORY:amd64-kvm-$source_sha")" || {
    echo "ERROR: no validated immutable AMD64 KVM image exists for $source_sha" >&2
    exit 1
  }
  case "$schema" in
    3) mode=regular ;;
    2) mode=full ;;
    *) echo "ERROR: unsupported image-family schema: $schema" >&2; exit 1 ;;
  esac
  echo "Rolling the AMD64 family back to $source_sha (a $mode release)"
  # Subshells: each transaction installs and clears its own EXIT trap.
  ( RELEASE_MODE="$mode"; export RELEASE_MODE; promote_amd64_family "$source_sha" "$mode" )
  ( RELEASE_MODE="$mode"; export RELEASE_MODE; promote_amd64_canary "$source_sha" )
}

for command in curl docker install jq timeout; do
  require_command "$command"
done

case "${1:-}" in
  reuse-immutable)
    [ "$#" -eq 4 ] || usage
    reuse_immutable "$2" "$3" "$4"
    ;;
  push-immutable)
    [ "$#" -eq 4 ] || usage
    push_immutable "$2" "$3" "$4"
    ;;
  promote-arm64-family)
    [ "$#" -eq 2 ] || usage
    promote_arm64_family "$2"
    ;;
  promote-amd64-family)
    [ "$#" -eq 2 ] || usage
    promote_amd64_family "$2" full
    ;;
  promote-amd64-regular)
    [ "$#" -eq 2 ] || usage
    promote_amd64_family "$2" regular
    ;;
  promote-amd64-canary)
    [ "$#" -eq 2 ] || usage
    promote_amd64_canary "$2"
    ;;
  rollback-amd64-family)
    [ "$#" -eq 2 ] || usage
    rollback_amd64_family "$2"
    ;;
  *) usage ;;
esac
