#!/usr/bin/env bash
# Clone Yocto / SiMa layers and create a build workspace for ARK Modalix carriers.
# Mirrors the one-shot setup flow of ark_jetson_kernel's setup.sh.
#
# Usage:
#   ./setup.sh                  # workspace defaults to ../ark-modalix-yocto
#   ./setup.sh /path/to/ws
#
set -euo pipefail

# Physical path: run through the workspace symlink, a logical pwd would put
# the default workspace inside the old one.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LAYER_DIR="$SCRIPT_DIR"
WS="${1:-$(cd "$LAYER_DIR/.." && pwd)/ark-modalix-yocto}"

# Pin revisions from meta-simaai documentation/build-manual.rst at SiMa
# release 2.1.3, the newest published Yocto layer. SiMa 3.0.x is eLxr only:
# there is no 3.0 meta-simaai, so the recovery image stays on 2.1.3.
META_SIMAAI_REV="60195b4487fa9cc7d9b326474ff3ec0ac8112e4c"
POKY_TAG="scarthgap-5.0.16"
META_PYTHON_AI_REV="698c48b2d490fa58643dcbe93a95f62165884712"
META_CLANG_REV="8c77b427408db01b8de4c04bd3d247c13c154f92"
META_CLANG_REVIVAL_REV="1855a8e8be9e600d48fa354670f8d968ed1b1d02"
META_OE_REV="dda0d53326017d6758ec6bdfdaf2f484c089d13f"
META_SWUPDATE_REV="4a65b1ed36c0b6ee4942d5f23c4984552b17cfe6"
META_ARM_REV="0f1e7bf92c89759f0ab74cfa5be4ee47b092ad46"

echo "==> Workspace: $WS"
mkdir -p "$WS"
cd "$WS"

# Move an existing clone to the pinned revision, so re-running setup.sh after a
# pin bump updates the workspace. A clone with local changes is left alone.
repin() {
    local dir="$1" rev="$2" want have
    have="$(git -C "$dir" rev-parse HEAD)"
    want="$(git -C "$dir" rev-parse --verify --quiet "$rev^{commit}" || true)"
    if [ -z "$want" ]; then
        git -C "$dir" fetch --tags --quiet origin || true
        want="$(git -C "$dir" rev-parse --verify --quiet "$rev^{commit}" || true)"
    fi
    if [ -z "$want" ]; then
        echo "ERROR: $dir: $rev not found (fetch failed?); still at ${have:0:12}" >&2
        return 1
    elif [ "$have" = "$want" ]; then
        echo "    [skip] $dir (at $rev)"
    elif [ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]; then
        echo "    [warn] $dir has local changes; left at ${have:0:12}, pin is $rev"
    else
        echo "    [pin] $dir ${have:0:12} -> $rev"
        git -C "$dir" checkout --quiet --detach "$want"
    fi
}

clone_pin() {
    local url="$1" dir="$2" rev="$3" branch="${4:-}"
    if [ -d "$dir/.git" ]; then
        repin "$dir" "$rev"
        return 0
    fi
    echo "    [clone] $dir"
    if [ -n "$branch" ]; then
        git clone --branch "$branch" "$url" "$dir"
    else
        git clone "$url" "$dir"
    fi
    (
        cd "$dir"
        git fetch --tags --quiet || true
        git checkout --detach "$rev" 2>/dev/null || git checkout "$rev"
    )
}

echo "==> Host packages (Ubuntu)"
if command -v apt-get >/dev/null 2>&1; then
    pkgs=(chrpath diffstat g++ gawk make cmake git python3 \
          python3-pip python3-pexpect xz-utils debianutils \
          iputils-ping libegl1-mesa libsdl1.2-dev \
          xterm zstd liblz4-tool file wget curl bmap-tools \
          minicom picocom gfortran)
    missing=()
    for p in "${pkgs[@]}"; do
        dpkg -s "$p" >/dev/null 2>&1 || missing+=("$p")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        echo "    Need: ${missing[*]}"
        echo "    Run:  sudo apt-get install -y ${missing[*]}"
        if [ "${SETUP_INSTALL_DEPS:-0}" = "1" ]; then
            sudo apt-get update
            sudo apt-get install -y "${missing[@]}"
        else
            echo "    (set SETUP_INSTALL_DEPS=1 to auto-install, or install manually and re-run)"
        fi
    else
        echo "    All required packages present"
    fi
fi

echo "==> Cloning layers"
clone_pin "https://git.yoctoproject.org/poky" "poky" "$POKY_TAG" "scarthgap"

clone_pin "https://github.com/zboszor/meta-python-ai.git" "meta-python-ai" "$META_PYTHON_AI_REV" "scarthgap"
clone_pin "https://github.com/kraj/meta-clang.git" "meta-clang" "$META_CLANG_REV" "scarthgap"
clone_pin "https://github.com/zboszor/meta-clang-revival.git" "meta-clang-revival" "$META_CLANG_REVIVAL_REV" "scarthgap"
clone_pin "https://github.com/openembedded/meta-openembedded.git" "meta-openembedded" "$META_OE_REV" "scarthgap"
clone_pin "https://github.com/sbabic/meta-swupdate.git" "meta-swupdate" "$META_SWUPDATE_REV" "scarthgap"
clone_pin "https://git.yoctoproject.org/git/meta-arm" "meta-arm" "$META_ARM_REV" "scarthgap"

clone_pin "https://github.com/SiMa-ai/meta-simaai.git" "meta-simaai" "$META_SIMAAI_REV"

# Point the Yocto workspace at this checkout.
if [ -L meta-ark-simaai ]; then
    rm -f meta-ark-simaai
fi
if [ ! -e ark-meta-simaai ]; then
    ln -sfn "$LAYER_DIR" ark-meta-simaai
    echo "    [link] ark-meta-simaai -> $LAYER_DIR"
elif [ -L ark-meta-simaai ]; then
    ln -sfn "$LAYER_DIR" ark-meta-simaai
    echo "    [link] ark-meta-simaai refreshed"
else
    echo "    [skip] ark-meta-simaai (directory already present)"
fi

echo "==> Initializing build environment"
export TEMPLATECONF="$WS/meta-simaai/conf/templates/custom"
# oe-init-build-env references optional vars (e.g. BBSERVER); allow unbound while sourcing
set +u
# shellcheck disable=SC1091
source "$WS/poky/oe-init-build-env" "$WS/build" >/dev/null
set -u

# Merge ARK layer + machine into conf (idempotent)
BBLAYERS_CONF="$WS/build/conf/bblayers.conf"
LOCAL_CONF="$WS/build/conf/local.conf"

if grep -q 'meta-ark-simaai' "$BBLAYERS_CONF"; then
    sed -i 's|${TOPDIR}/../meta-ark-simaai|${TOPDIR}/../ark-meta-simaai|' "$BBLAYERS_CONF"
fi
if ! grep -q 'ark-meta-simaai' "$BBLAYERS_CONF"; then
    if grep -q 'meta-swupdate' "$BBLAYERS_CONF"; then
        sed -i 's|${TOPDIR}/../meta-swupdate \\|${TOPDIR}/../meta-swupdate \\\n  ${TOPDIR}/../ark-meta-simaai \\|' "$BBLAYERS_CONF"
    else
        echo "WARNING: could not auto-patch bblayers.conf — add ark-meta-simaai manually"
    fi
fi

# Prefer ark-jaj; drop internal SiMa package mirror that does not exist off-prem
if ! grep -q 'ARK Modalix carrier overrides' "$LOCAL_CONF" 2>/dev/null; then
    cat >> "$LOCAL_CONF" <<'EOF'

# --- ARK Modalix carrier overrides (added by ark-meta-simaai/setup.sh) ---
MACHINE = "ark-jaj"
LICENSE_FLAGS_ACCEPTED += "commercial"

# SiMa Modalix / ARK images require systemd (poky defaults to sysvinit)
POKY_INIT_MANAGER = "systemd"

# meta-simaai sample points at an internal mirror; use public sources
SOURCE_MIRROR_URL = ""
INHERIT:remove = "own-mirrors"

# Kernel recipe in meta-simaai is 6.18.x (sample preferred 6.1% is stale)
PREFERRED_VERSION_linux-simaai = "6.18%"

# Parallelism (override if needed)
BB_NUMBER_THREADS ?= "${@oe.utils.cpu_count()}"
PARALLEL_MAKE ?= "-j ${@oe.utils.cpu_count()}"
EOF
fi

# Marker for build.sh / flash.sh
cat > "$WS/.ark-modalix-workspace" <<EOF
LAYER_DIR=$LAYER_DIR
MACHINE_DEFAULT=ark-jaj
CREATED=$(date -Iseconds)
EOF

cat <<EOF

========================================================================
  ARK Modalix Yocto workspace ready
========================================================================

  Workspace : $WS
  Machine   : ark-jaj  (Just a Jetson + Modalix SoM)
  Build dir : $WS/build

Next steps (from the ark-meta-simaai repo):

  Live eLxr overlay (usual path):
       ./provision.sh JAJ sima@<board-ip>

  Yocto recovery image:
       ./build.sh JAJ
       ./flash.sh JAJ --netboot

Docs: README.md, docs/bringup-jaj.md
========================================================================
EOF
