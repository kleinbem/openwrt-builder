#!/usr/bin/env bash
set -euo pipefail

# Usage: ./build.sh <profile_name> [device_name]
# device_name adds kleinbem-secrets/openwrt/per-device/<device_name>.yaml, a
# stable dropbear host key so a reflash keeps the SSH identity (Ansible checks
# host keys). Without it dropbear generates a new key on first boot.
PROFILE_NAME="${1:-}"
DEVICE_NAME="${2:-}"

if [ -z "$PROFILE_NAME" ]; then
    echo "Usage: $0 <profile_name> [device_name]"
    echo "Available profiles:"
    find profiles -name '*.conf' -printf '%f\n' | sed 's/\.conf$//'
    exit 1
fi

if [[ ! "$PROFILE_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || [[ "$PROFILE_NAME" == *..* ]]; then
    echo "❌ Error: Invalid profile name '$PROFILE_NAME'." >&2
    exit 1
fi
if [ -n "$DEVICE_NAME" ] && { [[ ! "$DEVICE_NAME" =~ ^[A-Za-z0-9_.-]+$ ]] || [[ "$DEVICE_NAME" == *..* ]]; }; then
    echo "❌ Error: Invalid device name '$DEVICE_NAME'." >&2
    exit 1
fi

SECRET_TMP=""
OVERLAY_DIR=""
cleanup() {
    if [ -n "$OVERLAY_DIR" ]; then rm -rf "$OVERLAY_DIR" || true; fi
    if [ -n "$SECRET_TMP" ]; then rm -rf "$SECRET_TMP" || true; fi
}
trap cleanup EXIT
trap 'trap "" INT TERM; cleanup; trap - INT; kill -INT $$' INT
trap 'trap "" INT TERM; cleanup; trap - TERM; kill -TERM $$' TERM

PROFILE_CONFIG="profiles/${PROFILE_NAME}.conf"

if [ ! -f "$PROFILE_CONFIG" ]; then
    echo "❌ Error: Profile '$PROFILE_NAME' not found in profiles/ directory."
    exit 1
fi

# --- 1. LOAD PROFILE ---
echo "🔧 Loading Profile: $PROFILE_NAME"
# shellcheck disable=SC1090 # profile chosen at runtime
source "$PROFILE_CONFIG"

# Check required variables — the sha256 pin is mandatory so a compromised
# or silently-changed download mirror can't reach the build.
if [ -z "${BUILDER_URL:-}" ] || [ -z "${BOARD:-}" ] || [ -z "${BUILDER_SHA256:-}" ]; then
    echo "❌ Error: Profile must define BUILDER_URL, BUILDER_SHA256 and BOARD."
    exit 1
fi

BUILDER_FILE="builder-${PROFILE_NAME}.tar.zst"
BUILDER_DIR_NAME="openwrt-imagebuilder-${PROFILE_NAME}"

# --- 2. PREPARE BUILDER ---
echo "[1/5] Checking for Image Builder..."
if [ ! -d "$BUILDER_DIR_NAME" ]; then
    echo "    Downloading specific builder..."
    wget -O "$BUILDER_FILE" "$BUILDER_URL"

    echo "    Verifying checksum..."
    echo "${BUILDER_SHA256}  ${BUILDER_FILE}" | sha256sum -c -

    echo "    Extracting..."
    mkdir -p "$BUILDER_DIR_NAME"
    tar -xf "$BUILDER_FILE" --strip-components=1 -C "$BUILDER_DIR_NAME"
    rm "$BUILDER_FILE"
fi

# Optimization: Use global package cache if mounted
if [ -d "/workspace/dl" ]; then
    echo "📦 Using persistent package cache..."
    rm -rf "$BUILDER_DIR_NAME/dl"
    ln -s /workspace/dl "$BUILDER_DIR_NAME/dl"
fi

cd "$BUILDER_DIR_NAME"

# --- 2.5 PREPARE SECRETS ---
# Fallback for a bare-metal run only: the containerized `just build` sets
# EXTERNAL_SECRETS_DIR and doesn't mount kleinbem-secrets.
SECRETS_FILE="../../kleinbem-secrets/openwrt/firmware-files.yaml"
DECRYPT_SCRIPT="../scripts/decrypt-secrets.sh"
SECRETS_SOURCE=""

if [ -n "${EXTERNAL_SECRETS_DIR:-}" ] && [ -d "${EXTERNAL_SECRETS_DIR:-}" ]; then
    echo "🔐 Using external secrets from environment: $EXTERNAL_SECRETS_DIR"
    SECRETS_SOURCE="$EXTERNAL_SECRETS_DIR"
elif [ -f "$SECRETS_FILE" ] && [ -f "$DECRYPT_SCRIPT" ]; then
    echo "🔐 Secrets file found. Decrypting to a temp dir, merged below..."

    SECRET_TMP=$(mktemp -d)

    "$DECRYPT_SCRIPT" "$SECRETS_FILE" "$SECRET_TMP"

    # Decrypted after the shared file into the same dir, so per-device wins
    # on a colliding path.
    if [ -n "$DEVICE_NAME" ]; then
        DEVICE_SECRETS_FILE="../../kleinbem-secrets/openwrt/per-device/${DEVICE_NAME}.yaml"
        if [ -f "$DEVICE_SECRETS_FILE" ]; then
            echo "🔐 Per-device secrets found for '$DEVICE_NAME'. Decrypting..."
            "$DECRYPT_SCRIPT" "$DEVICE_SECRETS_FILE" "$SECRET_TMP"
        else
            echo "⚠️  No per-device secrets file for '$DEVICE_NAME' (${DEVICE_SECRETS_FILE}) — dropbear will generate its own host key on first boot."
        fi
    fi

    # Check if we have files to merge
    if [ -n "$(ls -A "$SECRET_TMP")" ]; then
         echo "    Merging secrets into build..."
         SECRETS_SOURCE="$SECRET_TMP"
    else
         echo "    (No secrets decrypted)"
    fi
fi

# --- 3. PREPARE FILES ---
echo "[2/5] Merging Files..."
# Create a temporary 'files' folder inside the builder. It gets the plaintext
# secrets, so it goes on exit like the decrypt dir.
rm -rf files_overlay
mkdir -p files_overlay
OVERLAY_DIR="$PWD/files_overlay"

# Layer 1: Common files (SSH keys, etc.)
if [ -d "../files/common" ]; then
    cp -r ../files/common/* files_overlay/
fi

# Layer 2: Board specific files (uEnv.txt, etc.)
if [ -d "../files/${PROFILE_NAME}" ]; then
    cp -r ../files/"${PROFILE_NAME}"/* files_overlay/
fi

# Layer 3: Secrets (Highest Priority - Overwrites defaults)
# CI builds mount an empty secrets dir, and an unmatched glob would abort
# under `set -e`; `/.` copies contents incl. dotfiles without a glob.
if [ -n "$SECRETS_SOURCE" ] && [ -d "$SECRETS_SOURCE" ] && [ -n "$(ls -A "$SECRETS_SOURCE" 2>/dev/null)" ]; then
    echo "    Applying decrypted secrets..."
    cp -r "$SECRETS_SOURCE"/. files_overlay/
fi

# --- 4. BUILD ---
echo "[3/5] Cleaning previous builds..."
make clean
mkdir -p tmp

echo "[4/5] Building Firmware for $BOARD..."
make image PROFILE="$BOARD" \
           PACKAGES="$PACKAGES" \
           FILES="files_overlay" \
           DISABLED_SERVICES="${DISABLED_SERVICES:-}"

# --- 4.5 SIZE GUARD (optional, per profile) ---
# Some device recipes (e.g. the Netgear DNI factory image for the Orbis) have
# no check-size step, so an oversized rootfs would silently overflow its slot.
# Profiles that know their limit set IMAGE_MAX_BYTES.
# no-link: not reported upstream yet.
if [ -n "${IMAGE_MAX_BYTES:-}" ]; then
    echo "    Checking image size budget (${IMAGE_MAX_BYTES} bytes)..."
    checked=0
    while IFS= read -r img; do
        checked=$((checked + 1))
        size=$(stat -c %s "$img")
        if [ "$size" -gt "$IMAGE_MAX_BYTES" ]; then
            echo "❌ Error: $(basename "$img") is ${size} bytes, over the ${IMAGE_MAX_BYTES}-byte budget — trim PACKAGES."
            exit 1
        fi
        echo "    ok: $(basename "$img") (${size} bytes)"
    done < <(find bin/targets -type f \( -name '*-factory.img' -o -name '*-sysupgrade.bin' -o -name '*-sysupgrade.itb' \))
    # A renamed artefact suffix would otherwise skip the budget silently.
    if [ "$checked" -eq 0 ]; then
        echo "❌ Error: IMAGE_MAX_BYTES is set but no image matched the size check."
        exit 1
    fi
fi

# --- 5. FINISH ---
echo "[5/5] Done!"
echo "    Image is located in: $PWD/bin/targets/"
