#!/bin/bash
# Build the LAMP template matrix (spec 058): a backing chain of
#
#   devshot-guest-studio-desktop.qcow2      (spec 476: the one base image)
#     └─► devshot-guest-lamp-shared.qcow2     (intermediate: PHP+nginx+mariadb)
#            ├─► devshot-guest-lamp-wp-6.9.qcow2  (variant: WP 6.9.4)
#            ├─► devshot-guest-lamp-sw-6.7.qcow2  (variant: Shopware 6.7.10.0)
#            ├─► devshot-guest-lamp-t3-v14.qcow2  (variant: TYPO3 14.3.0)
#            └─► …
#
# The variant set is DISCOVERED at build time by discover-lamp-variants.py
# (queries WordPress API + Packagist for Shopware/TYPO3) and recorded in
# lamp-matrix.lock.json for reproducibility. Static wrapper files in
# apps/agent/recipes/lamp/<app>-<version>.sh were removed in favor of
# this — adding a new version means rebuilding (discovery picks it up),
# not editing the repo.
#
# Variant qcow2s only store the diff against lamp-shared (~30–80 MB each)
# instead of re-flattening the whole PHP/nginx/mariadb stack (~250 MB
# per variant if we flat-baked). qemu reads the chain transparently.
#
# Recipes:
#   apps/agent/recipes/lamp/_core.sh    — intermediate (PHP+nginx+mariadb)
#   apps/agent/recipes/lamp/_app_lib.sh — install_wordpress/shopware/typo3
#                                          + write_nginx_vhost helpers,
#                                          sourced by every variant
#
# Each variant's recipe is generated INLINE here from the discovered
# (app, version, port, doc_root) tuple — see build_variant().
#
# Usage:
#   build-lamp-matrix.sh <build-dir> <recipes-lamp-dir>
#
# Env knobs:
#   SKIP_SHARED=1      Reuse the existing lamp-shared.qcow2 (don't re-bake
#                      the intermediate). Speeds up iteration on variants.
#   MATRIX_LIMIT=N     Bake only the first N discovered variants. Useful
#                      for spot-checks before committing to the full set.
#   MATRIX_FILTER=re   Bake only variants whose variant_id matches the
#                      egrep regex. E.g. MATRIX_FILTER='^(wp-6\.[7-9]|sw-)'
#   BAKE_TIMEOUT_SECONDS=N  Hard deadline for each Docker bake (default 3600).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME_VERIFY_SCRIPT="$SCRIPT_DIR/verify-studio-runtime-prerequisites.sh"
QCOW2_LAYER_SCRIPT="$SCRIPT_DIR/qcow2-layer.sh"
# shellcheck source=bounded-docker-run.sh
source "$SCRIPT_DIR/bounded-docker-run.sh"

# Docker -v needs absolute paths or it interprets the argument as a
# named volume and rejects names with '/' or '.'. Canonicalize both
# inputs once at the top so every downstream invocation is safe even
# when the operator passed `./build` or similar.
BUILD_DIR_RAW="${1:?usage: build-lamp-matrix.sh <build-dir> <recipes-lamp-dir>}"
LAMP_DIR_RAW="${2:?usage: build-lamp-matrix.sh <build-dir> <recipes-lamp-dir>}"
mkdir -p "$BUILD_DIR_RAW"
BUILD_DIR="$(cd "$BUILD_DIR_RAW" && pwd)"
LAMP_DIR="$(cd "$LAMP_DIR_RAW" && pwd)"
# shellcheck source=template-base.sh
source "$SCRIPT_DIR/template-base.sh"
BASE_QCOW="$BUILD_DIR/$TEMPLATE_BASE_QCOW"
SHARED_QCOW="$BUILD_DIR/devshot-guest-lamp-shared.qcow2"
CORE_RECIPE="$LAMP_DIR/_core.sh"
NODE_INSTALLER="$LAMP_DIR/../lib/install-node.sh"
APP_LIB="$LAMP_DIR/_app_lib.sh"
DISCOVERY="$SCRIPT_DIR/discover-lamp-variants.py"

[ -f "$BASE_QCOW" ]   || { echo "ERROR: base qcow not found at $BASE_QCOW" >&2; exit 1; }
[ -d "$LAMP_DIR" ]    || { echo "ERROR: lamp recipes dir not found: $LAMP_DIR" >&2; exit 1; }
[ -f "$CORE_RECIPE" ] || { echo "ERROR: missing $CORE_RECIPE" >&2; exit 1; }
[ -f "$APP_LIB" ]     || { echo "ERROR: missing $APP_LIB" >&2; exit 1; }
[ -f "$DISCOVERY" ]   || { echo "ERROR: missing $DISCOVERY" >&2; exit 1; }
[ -f "$RUNTIME_VERIFY_SCRIPT" ] || { echo "ERROR: missing $RUNTIME_VERIFY_SCRIPT" >&2; exit 1; }
[ -f "$QCOW2_LAYER_SCRIPT" ] || { echo "ERROR: missing $QCOW2_LAYER_SCRIPT" >&2; exit 1; }
[ -f "$NODE_INSTALLER" ] || { echo "ERROR: missing $NODE_INSTALLER (recipes/lib beside the lamp recipes dir)" >&2; exit 1; }

RECIPES_ROOT="$(cd "$LAMP_DIR/.." && pwd)"
DESKTOP_RECIPE="$RECIPES_ROOT/desktop.sh"
[ -f "$DESKTOP_RECIPE" ] || { echo "ERROR: shared desktop recipe missing: $DESKTOP_RECIPE" >&2; exit 1; }

echo "=== build-lamp-matrix ==="
echo "  base:        $BASE_QCOW"
echo "  intermediate: $CORE_RECIPE  ->  $SHARED_QCOW"

# ── Discovery ─────────────────────────────────────────────────────────────
# Resolves which variants to bake. Writes lamp-matrix.lock.json next to
# the qcow2 outputs so the same matrix can be replayed.
echo ""
if [ -n "${MATRIX_LOCK_FILE:-}" ]; then
  echo "=== Discovery (validated precomputed lock) ==="
  python3 "$DISCOVERY" --validate-lock "$MATRIX_LOCK_FILE"
  MATRIX_JSON=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["variants"]))' "$MATRIX_LOCK_FILE")
  lock_path="$(cd "$(dirname "$MATRIX_LOCK_FILE")" && pwd)/$(basename "$MATRIX_LOCK_FILE")"
  if [ "$lock_path" != "$BUILD_DIR/lamp-matrix.lock.json" ]; then
    cp "$MATRIX_LOCK_FILE" "$BUILD_DIR/lamp-matrix.lock.json"
  fi
else
  echo "=== Discovery (upstream API query) ==="
  MATRIX_JSON=$(python3 "$DISCOVERY" "$BUILD_DIR")
fi
TOTAL_VARIANTS=$(echo "$MATRIX_JSON" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')
echo "  resolved variants: $TOTAL_VARIANTS"

# Convert JSON to TSV for the bash loop. Order preserved; lock-file order
# is "newest major first" per app, so MATRIX_LIMIT=N gives the N newest.
MATRIX_TSV=$(echo "$MATRIX_JSON" | python3 -c '
import json, sys
for v in json.load(sys.stdin):
    print("\t".join([
        v["app"], v["resolved_version"], v["variant_id"],
        str(v["port"]), v["doc_root"], v["max_body"],
    ]))')

# Optional filter / limit. Limit applied AFTER filter.
if [ -n "${MATRIX_FILTER:-}" ]; then
  MATRIX_TSV=$(echo "$MATRIX_TSV" | awk -F'\t' -v re="$MATRIX_FILTER" '$3 ~ re')
  echo "  filtered to: $(echo "$MATRIX_TSV" | wc -l | tr -d ' ')"
fi
if [ -n "${MATRIX_LIMIT:-}" ]; then
  MATRIX_TSV=$(echo "$MATRIX_TSV" | head -n "$MATRIX_LIMIT")
  echo "  limited to: $(echo "$MATRIX_TSV" | wc -l | tr -d ' ')"
fi

# ── Inner bake script (unchanged from earlier iteration) ─────────────────
INNER_SCRIPT=""
TMP_RECIPES_DIR=""
cleanup() {
  bounded_docker_cleanup
  [ -z "$INNER_SCRIPT" ] || rm -f -- "$INNER_SCRIPT"
  [ -z "$TMP_RECIPES_DIR" ] || rm -rf -- "$TMP_RECIPES_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
bounded_docker_init
INNER_SCRIPT="$(mktemp)"
TMP_RECIPES_DIR="$(mktemp -d)"
cat > "$INNER_SCRIPT" << 'INNEREOF'
#!/bin/bash
set -euxo pipefail

OUTPUT_NAME="${OUTPUT_NAME:?inner: missing OUTPUT_NAME}"
STAGE="${STAGE:?inner: missing STAGE (core|variant)}"
BASE_TEMPLATE="${BASE_TEMPLATE:?inner: missing BASE_TEMPLATE}"

apt-get update -qq >/dev/null 2>&1
apt-get install -y -qq qemu-utils e2fsprogs >/dev/null 2>&1

# Spec 476 — read the parent from /output, where its whole backing chain
# lives: lamp-shared is a layer on studio-desktop, and a parent mounted alone
# under /input resolves its relative backing file to /input/, where it
# is not ("Could not open backing file", release v0.6.1179).
PARENT_QCOW="/output/devshot-guest-${BASE_TEMPLATE}.qcow2"
qemu-img convert -O raw "$PARENT_QCOW" /tmp/disk.raw
# Spec 451 — 12 GB, not 6: a baked Shopware VM was 91 % full (537 MB free)
# before the agent had uploaded one product photo. The qcow2 is compressed and
# sparse, so the image does not grow; only what a VM writes lands on the host.
# Grow only: truncating below the base's size would cut its filesystem.
[ $((12 * 1024 * 1024 * 1024)) -le "$(stat -c%s /tmp/disk.raw)" ] || truncate -s 12G /tmp/disk.raw
e2fsck -fy /tmp/disk.raw 2>/dev/null || true
resize2fs /tmp/disk.raw 2>/dev/null || true

mkdir -p /mnt
mount -o loop /tmp/disk.raw /mnt
mount -t proc /proc /mnt/proc
mount -o bind /dev /mnt/dev
mount -o bind /dev/pts /mnt/dev/pts
mount -t sysfs /sys /mnt/sys

ORIG_RESOLV="$(cat /mnt/etc/resolv.conf 2>/dev/null || true)"
echo 'nameserver 1.1.1.1' > /mnt/etc/resolv.conf
echo 'nameserver 8.8.8.8' >> /mnt/etc/resolv.conf

# The recipes call the Node installer at its base-image path. A
# base qcow2 baked before it existed would not have it, so mount it in.
install -D -m 0755 /install-node.sh /mnt/usr/local/libexec/devshot/install-node.sh
cp /recipe.sh /mnt/tmp/recipe.sh
chmod +x /mnt/tmp/recipe.sh

if [ -d /recipe.d ]; then
  mkdir -p /mnt/tmp/recipe.d
  cp -r /recipe.d/. /mnt/tmp/recipe.d/
  cp /desktop-recipe.sh /mnt/tmp/recipe.d/desktop.sh
fi

if [ "$STAGE" = "core" ]; then
  # The base is the studio-desktop image this release built from current
  # Alpine packages; an upgrade here would only copy them into the layer.
  chroot /mnt /sbin/apk update >/dev/null
fi

chroot /mnt /bin/sh /tmp/recipe.sh

# Validate every exact LAMP artifact while its final guest filesystem is still
# mounted. This catches a stale/reused shared layer as well as a future variant
# recipe that accidentally removes a supervisor prerequisite.
cp /verify-studio-runtime-prerequisites.sh /mnt/tmp/verify-studio-runtime-prerequisites.sh
chroot /mnt /bin/sh /tmp/verify-studio-runtime-prerequisites.sh
rm -f /mnt/tmp/verify-studio-runtime-prerequisites.sh

rm -rf /mnt/tmp/recipe.sh /mnt/tmp/recipe.d
if [ -n "$ORIG_RESOLV" ]; then
  printf '%s' "$ORIG_RESOLV" > /mnt/etc/resolv.conf
else
  : > /mnt/etc/resolv.conf
fi

sync
umount /mnt/dev/pts /mnt/proc /mnt/dev /mnt/sys
# Spec 476 — release the blocks of files the recipe deleted (npm caches,
# build dirs): they read as zeros again, so the layer stores only what the
# recipe kept (studio: 1.4 GB -> 1.0 GB, measured on atp7 2026-10-31).
fstrim -v /mnt
umount /mnt

FINAL_QCOW="/output/devshot-guest-${OUTPUT_NAME}.qcow2"
FINAL_MANIFEST="/output/devshot-guest-${OUTPUT_NAME}.json"
STAGED_QCOW="/output/.devshot-guest-${OUTPUT_NAME}.qcow2.tmp"
STAGED_MANIFEST="/output/.devshot-guest-${OUTPUT_NAME}.json.tmp"
rm -f "$STAGED_QCOW" "$STAGED_MANIFEST"

# Compressed qcow2 with destination backing: every stage is a layer (the core
# one on studio-desktop, the variants on lamp-shared). cd /output so the
# relative base path resolves both while the layer is written and later at
# template-load time (qemu walking the chain on dom0). qcow2-layer.sh stores
# only the clusters that differ from the base.
(
  cd /output
  sh /qcow2-layer.sh /tmp/disk.raw "devshot-guest-${BASE_TEMPLATE}.qcow2" \
    "./.devshot-guest-${OUTPUT_NAME}.qcow2.tmp"
)
ls -lh "$STAGED_QCOW"

# ── Manifest sidecar ────────────────────────────────────────────────────
INTERMEDIATE="false"
[ "$STAGE" = "core" ] && INTERMEDIATE="true"

EXPOSED_PORTS=$(grep -m1 -E '^# *devshot:exposed_ports=' /recipe.sh \
  | sed -E 's|^# *devshot:exposed_ports=||' || true)
[ -z "$EXPOSED_PORTS" ] && EXPOSED_PORTS='[]'

UPSTREAM_VERSION=$(grep -m1 -E '^# *devshot:upstream_version=' /recipe.sh \
  | sed -E 's|^# *devshot:upstream_version=||' || true)
[ -z "$UPSTREAM_VERSION" ] && UPSTREAM_VERSION=""

MEMORY_MB=$(grep -m1 -E '^# *devshot:memory_mb=' /recipe.sh \
  | sed -E 's|^# *devshot:memory_mb=||' || true)
[ -z "$MEMORY_MB" ] && MEMORY_MB=0

BASE_PATH_FOR_MANIFEST="devshot-guest-${BASE_TEMPLATE}.qcow2"

BASE_SHA=$(sha256sum "$PARENT_QCOW" | awk '{print $1}')
RECIPE_SHA=$(sha256sum /recipe.sh | awk '{print $1}')
SIZE=$(stat -c%s "$STAGED_QCOW")
BAKED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
cat > "$STAGED_MANIFEST" <<MANIFEST
{
  "name": "${OUTPUT_NAME}",
  "image": "devshot-guest-${OUTPUT_NAME}.qcow2",
  "base_path": "${BASE_PATH_FOR_MANIFEST}",
  "base_sha256": "${BASE_SHA}",
  "recipe_sha256": "${RECIPE_SHA}",
  "source": "prebaked",
  "baked_at": "${BAKED}",
  "bake_id": "make",
  "size_bytes": ${SIZE},
  "exit_code": 0,
  "exposed_ports": ${EXPOSED_PORTS},
  "memory_mb": ${MEMORY_MB},
  "intermediate": ${INTERMEDIATE},
  "base_template": "${BASE_TEMPLATE}",
  "upstream_version": "${UPSTREAM_VERSION}"
}
MANIFEST
mv -f "$STAGED_MANIFEST" "$FINAL_MANIFEST"
mv -f "$STAGED_QCOW" "$FINAL_QCOW"
ls -lh "$FINAL_MANIFEST" "$FINAL_QCOW"
INNEREOF

discard_lamp_artifacts() {
  local name="$1"
  rm -f -- \
    "$BUILD_DIR/devshot-guest-${name}.qcow2" \
    "$BUILD_DIR/devshot-guest-${name}.json" \
    "$BUILD_DIR/.devshot-guest-${name}.qcow2.tmp" \
    "$BUILD_DIR/.devshot-guest-${name}.json.tmp"
}

# ── Pass 1: bake the shared intermediate (or skip if SKIP_SHARED=1) ──────
if [ -n "${SKIP_SHARED:-}" ] && [ -f "$SHARED_QCOW" ]; then
  echo ""
  echo "=== Pass 1: SKIPPED (SKIP_SHARED=1, reusing existing $SHARED_QCOW) ==="
else
  echo ""
  echo "=== Pass 1: lamp-shared (intermediate) ==="
  discard_lamp_artifacts lamp-shared
  if ! bounded_docker_run lamp-shared --privileged \
    -e STAGE=core \
    -e OUTPUT_NAME=lamp-shared \
    -e BASE_TEMPLATE="$TEMPLATE_BASE_NAME" \
    -v "$INNER_SCRIPT:/build.sh:ro" \
    -v "$RUNTIME_VERIFY_SCRIPT:/verify-studio-runtime-prerequisites.sh:ro" \
    -v "$QCOW2_LAYER_SCRIPT:/qcow2-layer.sh:ro" \
    -v "$NODE_INSTALLER:/install-node.sh:ro" \
    -v "$CORE_RECIPE:/recipe.sh:ro" \
    -v "$LAMP_DIR:/recipe.d:ro" \
    -v "$DESKTOP_RECIPE:/desktop-recipe.sh:ro" \
    -v "$BUILD_DIR:/output" \
    debian:bookworm-slim bash /build.sh; then
    discard_lamp_artifacts lamp-shared
    exit 1
  fi
fi
[ -f "$SHARED_QCOW" ] || { echo "ERROR: pass 1 produced no $SHARED_QCOW" >&2; exit 1; }

# ── Pass 2: bake every discovered variant ────────────────────────────────
SUCCEEDED=()
FAILED=()

# Subshell because the loop reads from a here-string while we want the
# arrays modified to stick. `< <(printf '%s\n' "$MATRIX_TSV")` keeps the
# loop in the current shell. Empty TSV (nothing matched the filter) is
# a real error — we want operator feedback, not a silent no-op.
if [ -z "$MATRIX_TSV" ]; then
  echo "ERROR: matrix is empty (filter/limit dropped everything?)" >&2
  exit 1
fi

while IFS=$'\t' read -r app version variant_id port doc_root max_body; do
  [ -z "$app" ] && continue
  out_name="lamp-${variant_id}"

  # Generate the variant recipe inline. Magic-comment header carries the
  # metadata the manifest writer (in $INNER_SCRIPT) greps for.
  variant_recipe="$TMP_RECIPES_DIR/${out_name}.sh"
  cat > "$variant_recipe" <<RECIPE
#!/bin/sh
# devshot:base_template=lamp-shared
# devshot:exposed_ports=[{"port":8080,"name":"editor","proto":"http"},{"port":${port},"name":"${app}","proto":"http"},{"port":5900,"name":"vnc","proto":"tcp"}]
# devshot:upstream_version=${version}
# devshot:memory_mb=1536
#
# Auto-generated by build-lamp-matrix.sh from the discovered matrix
# entry (${app} ${version}). Variant qcow2 is backed by lamp-shared.
#
# Three exposed ports — editor (:8080) is the primary entry, AppsTab
# defaults to that iframe so the user lands directly in VSCode with
# /var/www/<app> as the open folder. The live app on :${port} is
# reachable via a second tab (or the editor's port-forward panel)
# for preview. VNC (:5900) backs the public Desktop demo on the same
# machine. openvscode-server itself lives in lamp-shared so this layer
# just sets the workspace via set_editor_workspace inside install_<app>.

set -eux

# shellcheck disable=SC1091
. /tmp/recipe.d/_app_lib.sh

start_mariadb_for_bake
install_${app} "${version}"
write_nginx_vhost ${app} ${port} ${doc_root} ${max_body}
stop_mariadb_after_bake
finalize_app_bake

echo "=== lamp/${variant_id} (${app} ${version}) ==="
du -sh ${doc_root%/public} 2>/dev/null || du -sh ${doc_root} 2>/dev/null || true
RECIPE

  echo ""
  echo "=== Pass 2: $out_name ($app $version) ==="
  discard_lamp_artifacts "$out_name"
  if bounded_docker_run "$out_name" --privileged \
    -e STAGE=variant \
    -e OUTPUT_NAME="$out_name" \
    -e BASE_TEMPLATE=lamp-shared \
    -v "$INNER_SCRIPT:/build.sh:ro" \
    -v "$RUNTIME_VERIFY_SCRIPT:/verify-studio-runtime-prerequisites.sh:ro" \
    -v "$QCOW2_LAYER_SCRIPT:/qcow2-layer.sh:ro" \
    -v "$NODE_INSTALLER:/install-node.sh:ro" \
    -v "$variant_recipe:/recipe.sh:ro" \
    -v "$LAMP_DIR:/recipe.d:ro" \
    -v "$DESKTOP_RECIPE:/desktop-recipe.sh:ro" \
    -v "$BUILD_DIR:/output" \
    debian:bookworm-slim bash /build.sh; then
    SUCCEEDED+=("$out_name")
  else
    discard_lamp_artifacts "$out_name"
    FAILED+=("$out_name")
    echo "WARN: variant '$out_name' failed — continuing with the rest" >&2
  fi
done < <(printf '%s\n' "$MATRIX_TSV")

echo ""
echo "=== build-lamp-matrix summary ==="
echo "  intermediate: lamp-shared"
echo "  succeeded:    ${#SUCCEEDED[@]} (${SUCCEEDED[*]:-none})"
echo "  failed:       ${#FAILED[@]} (${FAILED[*]:-none})"
ls -lh "$BUILD_DIR"/devshot-guest-lamp-*.qcow2 2>/dev/null || echo "  (no lamp qcow2s produced)"

if [ "${#SUCCEEDED[@]}" -eq 0 ]; then
  echo "ERROR: no variants succeeded" >&2
  exit 1
fi
exit 0
