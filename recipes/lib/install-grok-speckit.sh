#!/bin/sh
# Bake the reviewed Grok Build binary plus official GitHub Spec Kit into a VM.
# Every network input is pinned; runtime project initialization is offline.
set -eux

# QGA starts bake recipes with a deliberately minimal environment. Keep every
# executable lookup deterministic so freshly installed /usr/local/bin tools and
# Python's venv bootstrap work the same in an interactive shell and a bake VM.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

GROK_VERSION=1.0.122
SPEC_KIT_VERSION=0.12.17
SPEC_KIT_COMMIT=284e9a6a80106457129addeddedaf1641a374771

ARCH=$(uname -m)
case "$ARCH" in
  x86_64|amd64)
    GROK_ARCH=x86_64
    GROK_SHA256=a13cf78925562bfd98517f272675d735f6881b4983ca40862bc89dee8f9e87f3
    ;;
  aarch64|arm64)
    GROK_ARCH=aarch64
    GROK_SHA256=2c57d898e74b9fb4628ed68cae197c8d7bf791414f3b3e541bb082f454167296
    ;;
  *)
    echo "ERROR: unsupported architecture $ARCH for Grok Build" >&2
    exit 1
    ;;
esac

apk add --no-cache \
  ca-certificates wget git python3 py3-pip py3-virtualenv \
  gcompat libc6-compat libstdc++

mkdir -p /opt/grok
wget -q -O /tmp/grok "https://storage.googleapis.com/grok-build-public-artifacts/cli/grok-${GROK_VERSION}-linux-${GROK_ARCH}"
echo "${GROK_SHA256}  /tmp/grok" | sha256sum -c -
install -m 0755 /tmp/grok /opt/grok/grok
# mkdir honours QGA's restrictive bake umask; the agent process runs as the
# unprivileged devshot user and must be able to traverse this directory.
chmod -R a+rX /opt/grok
ln -sfn /opt/grok/grok /usr/local/bin/grok
rm -f /tmp/grok
test "$(/opt/grok/grok --version | awk 'NR == 1 { print $2 }')" = "$GROK_VERSION"

/usr/bin/python3 -m venv /opt/specify-cli
/opt/specify-cli/bin/pip install --no-cache-dir \
  "git+https://github.com/github/spec-kit.git@${SPEC_KIT_COMMIT}"
# QGA bake commands can inherit a restrictive umask. The runtime agent runs as
# devshot, so make the public, immutable CLI environment traversable after pip
# has populated it instead of relying on the caller's directory defaults.
chmod -R a+rX /opt/specify-cli
ln -sfn /opt/specify-cli/bin/specify /usr/local/bin/specify
test "$(specify --version | awk 'NR == 1 { print $2 }')" = "$SPEC_KIT_VERSION"

[ -s /usr/local/libexec/devshot/ensure-grok-speckit.sh ] || {
  echo "ERROR: Grok Spec Kit provisioner is missing from the base image" >&2
  exit 1
}
install -m 0755 /usr/local/libexec/devshot/ensure-grok-speckit.sh \
  /usr/local/bin/devshot-ensure-grok-speckit

/opt/grok/grok --version | head -1
/usr/local/bin/specify --version | head -1
