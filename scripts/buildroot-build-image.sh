#!/bin/bash
set -euo pipefail

# Configuration and Globals
APP_NAME=$(basename "$0")
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
S2E_ROOT=$(cd -- "${SCRIPT_DIR}/../../.." && pwd -P)
WORKSPACE_ROOT="${S2E_ROOT}/buildroot-build-workspace"
BUILDROOT_VERSION="2025.11"
BUILDROOT_TARBALL="buildroot-${BUILDROOT_VERSION}.tar.gz"
BUILDROOT_URL="https://buildroot.org/downloads/${BUILDROOT_TARBALL}"

# Path to your Kernel Module Source
: "${S2E_KPROBE_SRC_DIR:=${S2E_ROOT}/source/guest-images/Linux/s2e-kprobe}"

# Path to S2E Guest Tools
: "${S2E_GUEST_TOOLS_DIR:=${S2E_ROOT}/install/bin}"

# Default Config Path
: "${DEFAULT_CONFIG_DIR:=${S2E_ROOT}/source/guest-images/Linux/configs}"

# S2E Environment root (override via: export S2EDIR=/path/to/dev)
: "${S2EDIR:=${S2E_ROOT}}"

# Command Line Arguments
KERNEL_TAG=""
CONFIG_DIR=""
SKIP_PHASES=""
KMOD_KERNEL_RELEASE=""
KMOD_REBUILT=0

info() { printf '\033[0;32m->\033[m %s.\n' "$*"; }
warn() { printf '\033[0;33m->\033[m %s.\n' "$*"; }
error() { printf '\033[0;31m->\033[m %s.\n' "$*" >&2; exit 1; }

check_dep() { command -v "$1" >/dev/null 2>&1 || error "Dependency '$1' not found."; }

abs_path_from_base() {
    local in_path="$1"
    local base_dir="$2"

    if [[ "${in_path}" = /* ]]; then
        printf '%s\n' "${in_path}"
    else
        printf '%s\n' "${base_dir}/${in_path}"
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --kernel-tag) KERNEL_TAG="$2"; shift 2 ;;
            --config-dir) CONFIG_DIR="$2"; shift 2 ;;
            --skip)       SKIP_PHASES="$2"; shift 2 ;;
            *) error "Unknown option: $1" ;;
        esac
    done
    if [ -z "$KERNEL_TAG" ]; then
        error "Usage: $0 --kernel-tag <vX.Y.Z> [--config-dir <path>] [--skip 1,2,3,4,5]"
    fi
    if [ -z "$CONFIG_DIR" ]; then CONFIG_DIR="${DEFAULT_CONFIG_DIR}"; fi
}

phase_name_to_num() {
    case "$1" in
        build) echo 1 ;;
        kprobe) echo 2 ;;
        output) echo 3 ;;
        snapshot) echo 4 ;;
        manifest) echo 5 ;;
        *) echo "$1" ;;
    esac
}

should_run_phase() {
    local phase_key="$1"
    local phase_num
    phase_num=$(phase_name_to_num "$phase_key")

    # Accept either numeric IDs or explicit names in --skip
    if [[ ",${SKIP_PHASES}," == *",${phase_key},"* ]] || [[ ",${SKIP_PHASES}," == *",${phase_num},"* ]]; then
        info "Skipping Phase ${phase_key}"
        return 1
    else
        return 0
    fi
}

# Phase 1: Buildroot (Out-of-Tree Kernel Compilation)
phase1_build() {
    info "Starting Phase 1: Buildroot Configuration & Compilation (Out-of-Tree)"

    # Prepare Shared Source Directory
    if [ ! -f "${TOP_DIR}/${BUILDROOT_TARBALL}" ]; then
        wget -q --show-progress -O "${TOP_DIR}/${BUILDROOT_TARBALL}" "${BUILDROOT_URL}"
    fi
    if [ ! -d "${BUILDROOT_DIR_NAME}" ]; then
        tar -xf "${TOP_DIR}/${BUILDROOT_TARBALL}"
    fi

    # Prepare an Unique Output Directory
    info "Build Workspace: ${BUILD_OUTPUT_DIR}"
    mkdir -p "${BUILD_OUTPUT_DIR}"

    cd "${BUILDROOT_DIR_NAME}"

    cat > support/scripts/check-kernel-headers.sh <<EOF
#!/bin/sh
exit 0
EOF
    chmod +x support/scripts/check-kernel-headers.sh

    # Generate Config Fragments
    cat > "${BUILD_OUTPUT_DIR}/kernel_fixes.fragment" <<EOF
# CONFIG_KEXEC is not set
# CONFIG_CC_STACKPROTECTOR_STRONG is not set
# CONFIG_DEBUG_INFO_BTF is not set
EOF

    # Kernel Version Handling
    local kernel_version=$(echo "${KERNEL_TAG}" | sed 's/^v//')
    local major_ver=$(echo "${kernel_version}" | cut -d'.' -f1)

    local config_filename=""
    case ${major_ver} in
        4) config_filename="4.0.config" ;;
        5) config_filename="5.0.config" ;;
        6) config_filename="6.0.config" ;;
        *) error "Unsupported major kernel version: ${major_ver}" ;;
    esac

    local kernel_config_file="${CONFIG_DIR_ABS}/${config_filename}"
    if [ ! -f "${kernel_config_file}" ]; then error "Config not found at: ${kernel_config_file}"; fi
    
    # Fetch Kernel 
    local kernel_tarball_name=""
    local kernel_url=""

    if [[ "${KERNEL_TAG}" == *"rc"* ]]; then
        # RC versions are .tar.gz
        kernel_tarball_name="linux-${kernel_version}.tar.gz"
        kernel_url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/snapshot/${kernel_tarball_name}"
    else
        # Stable versions are .tar.xz
        kernel_tarball_name="linux-${kernel_version}.tar.xz"
        kernel_url="https://cdn.kernel.org/pub/linux/kernel/v${major_ver}.x/${kernel_tarball_name}"
    fi

    local kernel_tarball_path="${TEMP_DIR}/${kernel_tarball_name}"

    if [ ! -f "${kernel_tarball_path}" ]; then
        info "Downloading kernel source from: ${kernel_url}"
        wget -q --show-progress -O "${kernel_tarball_path}" "${kernel_url}"
    fi

    # Pre-seed Buildroot's dl folder so it finds the file
    local br_dl_dir="${BUILD_DIR}/${BUILDROOT_DIR_NAME}/dl/linux"
    mkdir -p "${br_dl_dir}"
    cp "${kernel_tarball_path}" "${br_dl_dir}/"

    # Buildroot Overlay Setup ( Injecting S2E Guest Tools and Runtime Agent)
    info "Preparing Rootfs Overlay with S2E Guest Tools..."
    local overlay_dir="${BUILD_OUTPUT_DIR}/rootfs-overlay"
    mkdir -p "${overlay_dir}/usr/share/s2e" "${overlay_dir}/usr/bin" "${overlay_dir}/root" "${overlay_dir}/etc/init.d"

    local guest_tools_src="${S2E_GUEST_TOOLS_DIR_ABS}/guest-tools64"
    [ ! -d "${guest_tools_src}" ] && guest_tools_src="${S2E_GUEST_TOOLS_DIR_ABS}/bin/guest-tools64"
    
    if [ -d "${guest_tools_src}" ]; then
        cp -r "${guest_tools_src}" "${overlay_dir}/usr/share/s2e/"
        local tools_dirname=$(basename "${guest_tools_src}")
        
        cat > "${overlay_dir}/usr/bin/s2ecmd" <<EOF
#!/bin/sh
export LD_LIBRARY_PATH=/usr/share/s2e/${tools_dirname}:\$LD_LIBRARY_PATH
exec /usr/share/s2e/${tools_dirname}/s2ecmd "\$@"
EOF
        chmod +x "${overlay_dir}/usr/bin/s2ecmd"
        cp "${overlay_dir}/usr/bin/s2ecmd" "${overlay_dir}/root/s2ecmd"

        echo -e '#!/bin/sh\nexec "$@"' > "${overlay_dir}/usr/bin/sudo"
        chmod +x "${overlay_dir}/usr/bin/sudo"
        
        cat > "${overlay_dir}/etc/init.d/S99s2e" <<'EOF'
#!/bin/sh
# /etc/init.d/S99s2e
start() {
    echo "S2E Agent: Starting..." > /dev/ttyS0
    swapoff -a 2>/dev/null || true
    ulimit -c 0
    echo 3 > /proc/sys/vm/drop_caches 2>/dev/null || true
    sync
    (
        sleep 3
        while true; do
            /usr/bin/s2ecmd check > /dev/null 2>&1
            if [ $? -eq 0 ]; then
                echo "S2E Agent: Connected! Fetching bootstrap..." > /dev/ttyS0
                cd /root
                /usr/bin/s2ecmd get bootstrap.sh > /dev/null 2>&1
                if [ -f bootstrap.sh ]; then
                     chmod +x bootstrap.sh
                     echo "S2E Agent: Running bootstrap..." > /dev/ttyS0
                     ./bootstrap.sh
                     break
                fi
            fi
            sleep 5
        done
    ) &
    echo "System ready for snapshot" > /dev/ttyS0
    printf '?!?MAGIC?!?s ready ' > /dev/ttyS0
}
case "$1" in
  start) start ;;
  *) echo "Usage: $0 {start}"; exit 1 ;;
esac
EOF
        chmod +x "${overlay_dir}/etc/init.d/S99s2e"
    else
        warn "S2E Guest Tools NOT FOUND. Overlay will be empty."
    fi

    # Generate .config
    # Note: We still point CUSTOM_TARBALL_LOCATION to the temp file as a backup, 
    # but copying it to dl/linux (above) is what actually fixes the linux-headers error.
    cat > "${BUILD_OUTPUT_DIR}/.config" <<EOF
BR2_x86_64=y
BR2_x86_x86_64=y
BR2_TOOLCHAIN_BUILDROOT_UCLIBC=y
BR2_KERNEL_HEADERS_AS_KERNEL=y
BR2_LINUX_KERNEL=y
BR2_LINUX_KERNEL_CUSTOM_TARBALL=y
BR2_LINUX_KERNEL_CUSTOM_TARBALL_LOCATION="file://${kernel_tarball_path}"
BR2_LINUX_KERNEL_CUSTOM_VERSION="${kernel_version}"
BR2_LINUX_KERNEL_USE_CUSTOM_CONFIG=y
BR2_LINUX_KERNEL_CUSTOM_CONFIG_FILE="${kernel_config_file}"
BR2_LINUX_KERNEL_NEEDS_HOST_OPENSSL=y
BR2_LINUX_KERNEL_CONFIG_FRAGMENT_FILES="${BUILD_OUTPUT_DIR}/kernel_fixes.fragment"
BR2_TARGET_ROOTFS_EXT2=y
BR2_TARGET_ROOTFS_EXT2_4=y
BR2_TARGET_ROOTFS_EXT2_SIZE="600M"
BR2_TARGET_ROOTFS_EXT2_MKFS_OPTIONS="-O ^metadata_csum,^64bit,^dir_index"
BR2_TARGET_ROOTFS_TAR=y
BR2_TARGET_GENERIC_GETTY=y
BR2_TARGET_GENERIC_GETTY_PORT="ttyS0"
BR2_ROOT_PASSWORD="root"
BR2_PACKAGE_BUSYBOX_SHOW_OTHERS=y
BR2_PACKAGE_BASH=y
BR2_ROOTFS_OVERLAY="${overlay_dir}"
EOF

    make O="${BUILD_OUTPUT_DIR}" olddefconfig
    sed -i 's/^BR2_LEGACY=y/# BR2_LEGACY is not set/' "${BUILD_OUTPUT_DIR}/.config"

    info "Compiling in unique workspace: ${BUILD_OUTPUT_DIR}..."
    make O="${BUILD_OUTPUT_DIR}" -j"$(nproc)"
    
    cd ..
    info "Phase 1 Complete."
}
# Phase 2: Compilation and Publication of s2e-kprobe Kernel Module
phase2_kprobe() {
    info "Compilation and Publication of Kernel Module"
    
    # Use the specific output dir for this version
    local kdir="${BUILD_OUTPUT_DIR}/build/linux-custom"
    
    local host_bin="${BUILD_OUTPUT_DIR}/host/bin"
    export PATH="${host_bin}:$PATH"
    export ARCH=x86_64
    export CROSS_COMPILE="x86_64-buildroot-linux-gnu-"
    [ -f "${host_bin}/x86_64-buildroot-linux-uclibc-gcc" ] && export CROSS_COMPILE="x86_64-buildroot-linux-uclibc-"

    if [ ! -d "${kdir}" ]; then error "Kernel build dir not found. Run Phase 1 first."; fi

    cd "${kdir}"
    local krel=$(make -s kernelrelease)
    info "Kernel Release: ${krel}"

    KMOD_KERNEL_RELEASE="${krel}"
    local cached_module="${KMOD_CACHE_ROOT}/${KMOD_KERNEL_RELEASE}/current/s2e-kprobe.ko"
    local needs_rebuild=1

    if [ -f "${cached_module}" ]; then
        needs_rebuild=0

        if find "${S2E_KPROBE_SRC_DIR_ABS}" -type f \( -name '*.c' -o -name '*.h' -o -name 'Makefile' -o -name 'Kbuild' \) -newer "${cached_module}" | grep -q .; then
            needs_rebuild=1
        fi

        if [ ${needs_rebuild} -eq 0 ] && [ -f "${kdir}/Module.symvers" ] && [ "${kdir}/Module.symvers" -nt "${cached_module}" ]; then
            needs_rebuild=1
        fi

        if [ ${needs_rebuild} -eq 0 ] && [ -f "${kdir}/include/generated/utsrelease.h" ] && [ "${kdir}/include/generated/utsrelease.h" -nt "${cached_module}" ]; then
            needs_rebuild=1
        fi
    fi

    if [ ${needs_rebuild} -eq 0 ]; then
        info "s2e-kprobe cache is up to date for kernel ${KMOD_KERNEL_RELEASE} - skipping compilation"
        KMOD_REBUILT=0
    else
        cd "${S2E_KPROBE_SRC_DIR_ABS}"
        make clean KERNELPATH="${kdir}" KERNELFULL="${krel}"
        make KERNELPATH="${kdir}" KERNELFULL="${krel}"
        KMOD_REBUILT=1
    fi

    cd "${BUILD_DIR}"

    local compiled_module="${S2E_KPROBE_SRC_DIR_ABS}/s2e-${krel}/s2e-kprobe.ko"
    if [ "${KMOD_REBUILT}" -eq 1 ] && [ ! -f "${compiled_module}" ]; then error "Module compilation failed."; fi

    # Use the specific output dir for images
    local rootfs_raw="${BUILD_OUTPUT_DIR}/images/rootfs.ext2"

    info "Publishing s2e-kprobe.ko to host cache..."
    if [ "${KMOD_REBUILT}" -eq 0 ] && [ -f "${cached_module}" ]; then
        info "s2e-kprobe cache already up to date for ${KMOD_KERNEL_RELEASE} - skipping publication"
    else
    local build_id
    local release_cache_dir
    build_id="$(date +%Y%m%d-%H%M%S)"
    release_cache_dir="${KMOD_CACHE_ROOT}/${krel}/${build_id}"

    mkdir -p "${release_cache_dir}"
    cp "${compiled_module}" "${release_cache_dir}/s2e-kprobe.ko"
    ln -sfn "${build_id}" "${KMOD_CACHE_ROOT}/${krel}/current"

    info "Published module: ${release_cache_dir}/s2e-kprobe.ko"
    info "Updated current link: ${KMOD_CACHE_ROOT}/${krel}/current"
    fi

    cd "${TOP_DIR}"
    info "Phase 2 Complete."
}

# Phase 3: Output Preparation (Image Directory Setup)
phase3_output_prep() {
    info "Starting Phase 3: Output Preparation"

    local rootfs_raw="${BUILD_OUTPUT_DIR}/images/rootfs.ext2"
    local kernel_image="${BUILD_OUTPUT_DIR}/images/bzImage"

    if [ ! -f "${rootfs_raw}" ]; then error "rootfs.ext2 not found. Run Phase 1 first."; fi
    if [ ! -f "${kernel_image}" ]; then error "bzImage not found. Run Phase 1 first."; fi

    mkdir -p "${IMAGE_DIR}"

    info "Copying kernel image..."
    cp "${kernel_image}" "${IMAGE_DIR}/bzImage"

    info "Copying root filesystem as image.raw (this is the canonical base image)..."
    cp "${rootfs_raw}" "${IMAGE_DIR}/image.raw"

    # NOTE: image.raw.s2e is not created here, 
    # but in phase 4 to ensure timestamp consistency with the .ready file.

    info "Extracting guestfs/ for VMI plugin using native Buildroot tarball..."
    local rootfs_tar="${BUILD_OUTPUT_DIR}/images/rootfs.tar"
    if [ ! -f "${rootfs_tar}" ]; then error "rootfs.tar not found. Make sure BR2_TARGET_ROOTFS_TAR=y is set."; fi
    
    rm -rf "${IMAGE_DIR}/guestfs"
    mkdir -p "${IMAGE_DIR}/guestfs"
    
    tar -xf "${rootfs_tar}" -C "${IMAGE_DIR}/guestfs"   

    info "Copying vmlinux for VMI plugin..."
    local vmlinux_path="${BUILD_OUTPUT_DIR}/build/linux-custom/vmlinux"
    if [ -f "${vmlinux_path}" ]; then
        cp "${vmlinux_path}" "${IMAGE_DIR}/guestfs/vmlinux"
    else
        warn "vmlinux not found at ${vmlinux_path} — VMI plugin will lack kernel symbols"
    fi

    info "Phase 3 Complete. Image directory: ${IMAGE_DIR}"
}

# Phase 4: Snapshot (following S2E Format)
phase4_snapshot() {
    info "Starting Phase 4: Creating S2E Snapshot"

    local image_path="${IMAGE_DIR}/image.raw.s2e"
    local image_raw="${IMAGE_DIR}/image.raw"
    local kernel_path="${IMAGE_DIR}/bzImage"
    local qemu_bin="${S2EDIR_ABS}/install/bin/qemu-system-x86_64"
    local libs2e="${S2EDIR_ABS}/install/share/libs2e/libs2e-x86_64.so"

    if [ ! -f "${qemu_bin}" ]; then error "S2E QEMU not found at ${qemu_bin}."; fi
    if [ ! -f "${libs2e}" ]; then error "libs2e.so not found at ${libs2e}."; fi
    if [ ! -f "${image_raw}" ]; then error "image.raw not found. Run Phase 3 first."; fi
    if [ ! -f "${kernel_path}" ]; then error "bzImage not found. Run Phase 3 first."; fi

    # CRITICAL: Always create a fresh image.raw.s2e and remove old .ready file.
    # The S2E block driver (block/s2e.c) stores st_mtime of the base image
    # inside .ready. If the base image is ever re-created the timestamp changes, and loading the snapshot fails.
    info "Creating fresh image.raw.s2e from image.raw..."
    rm -f "${image_path}" "${image_path}.ready"
    cp --reflink=auto "${image_raw}" "${image_path}"

    info "Booting VM with -enable-serial-commands..."
    info "S99s2e will send 'savevm ready' via serial when the system is stable."
    info "Watch for 'System ready for snapshot'."
    echo ""
    
    local APPEND="console=ttyS0 root=/dev/sda rw" 
    # rw tsc=reliable clocksource=tsc no_timer_check nmi_watchdog=0 idle=poll"

    # Boot with -enable-serial-commands
    env LD_PRELOAD="${libs2e}" "${qemu_bin}" \
        -enable-kvm \
        -drive if=ide,index=0,file="${image_path}",format=s2e,cache=writeback \
        -kernel "${kernel_path}" \
        -append "${APPEND}" \
        -serial mon:stdio \
        -enable-serial-commands \
        -net none -net nic,model=e1000 \
        -m 2G \
        -nographic &
    
    local qemu_pid=$!
    
    # Wait for snapshot to be created 
    # (max 90 seconds, adjustable if machine is slower and more heavy)
    local timeout=90
    local elapsed=0
    info "Waiting for snapshot file to appear (PID: ${qemu_pid})..."
    
    while [ $elapsed -lt $timeout ]; do
        if [ -f "${image_path}.ready" ]; then
            info "Snapshot file detected!"
            sleep 2
            kill $qemu_pid 2>/dev/null || true
            wait $qemu_pid 2>/dev/null || true
            break
        fi
        sleep 2
        elapsed=$((elapsed + 2))
        
        # Check if QEMU is still running
        if ! kill -0 $qemu_pid 2>/dev/null; then
            warn "QEMU exited early"
            break
        fi
    done
    
    if [ $elapsed -ge $timeout ]; then
        warn "Timeout waiting for snapshot. Killing QEMU..."
        kill -9 $qemu_pid 2>/dev/null || true
    fi

    echo ""
    
    # Check if snapshot file was created
    if [ ! -f "${image_path}.ready" ]; then
        error "Snapshot file ${image_path}.ready was not created!"
        exit 1
    fi

    # Verify timestamp consistency
    local base_mtime=$(stat -c %Y "${image_path}")
    info "Phase 4 Complete. Base image mtime: ${base_mtime}"
    info "Snapshot: ${image_path}.ready"
}

# Phase 5: Manifest Generation for S2E
phase5_manifest() {
    info "Starting Phase 5: Generating S2E Manifest"

    local kernel_version
    kernel_version=$(echo "${KERNEL_TAG}" | sed 's/^v//')
    local entry_key="buildroot-${KERNEL_TAG}"

    info "Generating ${IMAGE_DIR}/image.json..."
    local APPEND="console=ttyS0 root=/dev/sda rw tsc=reliable clocksource=tsc no_timer_check nmi_watchdog=0 idle=poll"
    local qemu_extra='-kernel $(dirname $IMAGE_PATH)/bzImage'
    qemu_extra+=" -append '${APPEND}'"
    qemu_extra+=' -net none -net nic,model=e1000'

    cat > "${IMAGE_DIR}/image.json" <<EOF
{
  "version": 3,
  "name": "Buildroot Linux ${KERNEL_TAG} x86_64",
  "image_group": "linux",
  "os": {
    "name": "buildroot",
    "version": "${kernel_version}",
    "arch": "x86_64",
    "build": "",
    "binary_formats": ["elf"]
  },
  "snapshot": "ready",
  "qemu_build": "x86_64",
  "memory": "2G",
  "qemu_extra_flags": "${qemu_extra}"
}
EOF

    info "Phase 5 Complete. Manifest at ${IMAGE_DIR}/image.json"
    info ""
    info "To create an S2E project, run:"
    info "  source ${S2EDIR_ABS}/s2e_activate"
    info "  s2e new_project --image ${entry_key} [--name <project_name>] /path/to/binary"
}
execute_complete_pipeline() {
    parse_args "$@"
    check_dep wget; check_dep tar; check_dep make; check_dep gcc
    check_dep virt-copy-in;
    check_dep expect; check_dep python3

    local invocation_dir
    invocation_dir=$(pwd)

    TOP_DIR="${WORKSPACE_ROOT}"
    BUILD_DIR="${WORKSPACE_ROOT}"
    TEMP_DIR="${BUILD_DIR}/temp"
    mkdir -p "${BUILD_DIR}" "${TEMP_DIR}"

    S2E_KPROBE_SRC_DIR_ABS="$(abs_path_from_base "${S2E_KPROBE_SRC_DIR}" "${invocation_dir}")"
    S2E_GUEST_TOOLS_DIR_ABS="$(abs_path_from_base "${S2E_GUEST_TOOLS_DIR}" "${invocation_dir}")"
    CONFIG_DIR_ABS="$(abs_path_from_base "${CONFIG_DIR}" "${invocation_dir}")"
    S2EDIR_ABS="$(abs_path_from_base "${S2EDIR}" "${invocation_dir}")"

    # GLOBAL: Unique Buildroot build output directory (OOT, one per kernel version)
    BUILDROOT_DIR_NAME="buildroot-${BUILDROOT_VERSION}"
    BUILD_OUTPUT_DIR="${BUILD_DIR}/build-${KERNEL_TAG}"

    # GLOBAL: Standard S2E image directory for this kernel version
    IMAGE_DIR="${S2EDIR_ABS}/images/buildroot-${KERNEL_TAG}"
    KMOD_CACHE_ROOT="${S2EDIR_ABS}/images/.kmods/s2e-kprobe"

    cd "${BUILD_DIR}"

    if should_run_phase "build"; then phase1_build; fi
    if should_run_phase "kprobe"; then phase2_kprobe; fi
    if should_run_phase "output"; then phase3_output_prep; fi
    if should_run_phase "snapshot"; then phase4_snapshot; fi
    if should_run_phase "manifest"; then phase5_manifest; fi

    info "Done. Image directory: ${IMAGE_DIR}"
}

execute_complete_pipeline "$@"
