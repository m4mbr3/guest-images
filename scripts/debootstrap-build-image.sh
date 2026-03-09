#!/bin/bash

# Copyright (c) 2024 IBM Corporation
#
# Author: Andrea Mambretti <amb@zurich.ibm.com>
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

DISTRO="jammy"
KERNEL="6.8-rc1"
ARCH="amd64"
REPO="http://de.archive.ubuntu.com/ubuntu"
CORES=`nproc --all`
RAW_SIZE="4" #GB
SKIP=""
COMPILER=gcc
KMOD_KERNEL_RELEASE=""
KMOD_REBUILT=0

log() {
    printf '\033[0;32m->\033[m %s.\n' "$*"
}

warn() {
    printf '\033[0;33m->\033[m %s.\n' "$*"
}

err() {
    printf '\033[0;31m->\033[m %s.\n' "$*"
}

die() {
    err "$*" >&2
    exit 1
}

read_commandline() {
    log "Parsing commandline arguments"; {
        # Exit if we run out of parameters
        VALID_ARGS=$(getopt -o s:n:k:c:h --long name:,kernel:,cores:,size:,kernel-path:,skip-debootstrap,skip-user-files,skip-kernel,skip-s2e-kprobe-module,compiler:,help -- "$@")

        [ $? -eq 0 ] || {
            echo "No parameters passed"
            exit 1
        }

        eval set -- "${VALID_ARGS}"

        while true; do
            case "${1}" in
            -s|--size) RAW_SIZE=${2}; shift ;;
            -c|--cores) CORES=${2}; shift ;; 
            -n|--name) DISTRO=${2}; shift ;;
            -k|--kernel) KERNEL=${2}; shift ;;
            --compiler) COMPILER=${2}; shift ;;
            --skip-debootstrap) SKIP="${SKIP}:run_debootstrap"; ;;
            --skip-kernel) SKIP="${SKIP}:fetch_kernel:compile_kernel:config_kernel:compile_kernel:install_kernel"; ;;
            --skip-s2e-kprobe-module) SKIP="${SKIP}:init_build_s2e_module:sync_s2e_module"; ;;
            --kernel-path) KERNELPATH=${2}; SKIP="${SKIP}:fetch_kernel:config_kernel:compile_kernel"; shift ;;
            -h| --help)
                echo -e "\033[0;32m%%%%%%%%%%%%%  S2E Build Image Utility based on Debootstrap %%%%%%%%%%%%%%\033[m"
                echo -e "\033[0;33mmake sure S2EDIR is set by sourcing s2e_activate!\033[m"
                echo -e "\033[0;33mrunnable via s2e-env image_build --family debootstrap-linux \033[m\n"
                echo -e "Available configuration options:\n"
                echo -e "-s SIZE | --size SIZE:\t\t\tSpecify SIZE of QCOW image in GB\n"
                echo -e "-c N_CORES | --cores N_CORES:\t\tSpecify max number of cores used for compilation\n"
                echo -e "-n NAME | --name NAME:\t\t\tSpecify which version of debian/ubuntu to retrive through debootstrap (e.g., jammy, focal)\n"
                echo -e "-k KERNEL_TAG | --kernel KERNEL_TAG:\tSpecify the tag version to clone from github.com/torvalds/linux\n"
                echo -e "--compiler:\t\t\t\tOption to specify a different compiler to compile kernel and s2e module\n"
                echo -e "--kernel-path:\t\t\t\tOption to provide a different kernel source -- can be used to provide a custom (possibly instrumented) kernel\n"
                echo -e "-h | --help: \t\t\t\tOutput this message\n\n"
                echo -e "Available speedup options:\n"
                echo -e "--skip-debootstrap:\t\t\tOption to skip debootstrap rootfs initialization and configuration when the cached one is already available and ready\n"
                echo -e "--skip-kernel:\t\t\t\tOption to skip the cloning/compilation/installation of the kernel when the cached one is already available and ready\n"
                echo -e "--skip-s2e-kprobe-module:\t\tOption to skip the compilation/publication of the kprobe kernel module in images/.kmods when the cached one is already available and ready\n"
                exit
                ;;
            --)
                shift
                break
                ;;
            esac
            shift
        done
    }
}

skip_step () {
    if [[ ${SKIP} == *$1* ]]; then
        false
    else
        true
    fi
}

run_debootstrap() {
    EXTRAS="vim,openssh-server,build-essential,gcc,g++,gdb,git,grub-pc,sudo,python3,initramfs-tools,grub-pc,grub-common,binutils"

    # fakeroot is used to avoid running debootstrap with root privileges on host
    # --foreign is used due to the impossibility of downloading packages for the target architecture (amd64) on a different host architecture (e.g., arm64).
    # The second stage of debootstrap will be completed inside the image via virt-customize, which runs in an emulated environment matching the target architecture.
    log "Running debootstrap (rootless via fakeroot) arch=${ARCH} distr=${DISTRO} dir=${ROOTFS}"; {
        fakeroot debootstrap --foreign --arch ${ARCH} --include=${EXTRAS} ${DISTRO} ${ROOTFS} ${REPO} #1>/dev/null
    }
}

install_s2e_packages_in_image() {
    log "Installing S2E packages and Generating Initrd"
    local tmp_script="${WORKDIR}/.tmp-s2e-customize.sh"

    cat > "${tmp_script}" <<EOF
#!/bin/sh
# Complete the setup of the OS
/debootstrap/debootstrap --second-stage || true

# Fix permissions
chown root:shadow /etc/shadow /etc/gshadow || true
chmod 640 /etc/shadow /etc/gshadow || true
chmod 4755 /usr/bin/sudo /usr/bin/passwd /usr/bin/su 2>/dev/null || true

# Setup s2e User
echo "s2e" > /etc/hostname
useradd -m -d /home/s2e -s /bin/bash -G sudo,dialout,tty s2e || true
echo "s2e:s2e" | chpasswd || true
echo 's2e ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/s2e

# Generate Initrd
# We find the kernel installed by 'make install' and build the ramdisk
KVER=\$(ls /boot/vmlinuz-* | sed 's|.*/vmlinuz-||' | head -n 1)
if [ -n "\$KVER" ]; then
    update-initramfs -c -k "\$KVER" || true
else
    echo "WARNING: No kernel found in /boot"
fi
EOF

    # Run the customization
    virt-customize -a ${QEMUIMG} --run "${tmp_script}"
    rm -f "${tmp_script}"
}

install_grub() {
    log "Installing GRUB via virt-customize"; {
        local tmp_script="${WORKDIR}/.tmp-grub-install.sh"

        # NOTE: the outer heredoc uses single quotes ('GRUBSCRIPT') so that the
        # bash variables inside are NOT expanded here — they are expanded at
        # runtime by the shell running inside the libguestfs appliance.
        # In particular, ${KVER} is resolved inside the appliance after probing
        # /boot, and the inner <<GRUBCFG heredoc inherits that variable.
        cat > "${tmp_script}" <<'GRUBSCRIPT'
#!/bin/sh
set -e

# Discover the installed kernel version
KVER=$(ls /boot/vmlinuz-* 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -n 1)
if [ -z "${KVER}" ]; then
    echo "ERROR: No kernel found in /boot — cannot configure GRUB"
    exit 1
fi
echo "Configuring GRUB for kernel ${KVER}"

# Install GRUB stage-1 to the MBR and core.img to the embedding area
# (sectors 1-2047, the 1 MiB gap before partition 1 which starts at sector 2048).
#   --target=i386-pc : BIOS / MBR mode
#   --recheck        : rebuild device.map inside the appliance
#   --no-floppy      : skip floppy probing
mkdir -p /boot/grub
grub-install --target=i386-pc --recheck --no-floppy /dev/sda

# Write grub.cfg by hand rather than calling grub-mkconfig 
# to avoid the dependencies and device probing logic of grub-mkconfig, 
# which is not guaranteed to work correctly inside the libguestfs appliance.
# Partition layout is fixed: root=sda1.
    cat > /boot/grub/grub.cfg <<GRUBCFG
set default=0
set timeout=1

insmod part_msdos
insmod ext2
    set root='(hd0,msdos1)'

menuentry 'Linux ${KVER}' {
    linux  /boot/vmlinuz-${KVER} root=/dev/sda1 rw console=ttyS0,115200 nokaslr
    initrd /boot/initrd.img-${KVER}
}
GRUBCFG

echo "GRUB installed successfully."
GRUBSCRIPT

        chmod +x "${tmp_script}"
        virt-customize -a "${QEMUIMG}" --run "${tmp_script}"
        rm -f "${tmp_script}"
    }
}

fetch_kernel() {
    log "Fetching kernel source for ${KERNEL}..."

    # Clean version strings (v5.10.220 -> 5.10.220)
    local kernel_version="${KERNEL#v}"
    local major_ver="${kernel_version%%.*}"

    # Determine URL and Filename based on RC vs Stable
    local kernel_tarball_name=""
    local kernel_url=""

    if [[ "${KERNEL}" == *"rc"* ]]; then
        # RC versions (Git Snapshots) are .tar.gz
        kernel_tarball_name="linux-${kernel_version}.tar.gz"
        kernel_url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/snapshot/${kernel_tarball_name}"
    else
        # Stable versions (CDN) are .tar.xz
        kernel_tarball_name="linux-${kernel_version}.tar.xz"
        kernel_url="https://cdn.kernel.org/pub/linux/kernel/v${major_ver}.x/${kernel_tarball_name}"
    fi

    local kernel_tarball_path="${WORKDIR}/${kernel_tarball_name}"

    # Download
    if [ ! -f "${kernel_tarball_path}" ]; then
        log "Downloading kernel source from: ${kernel_url}"
        wget -q --show-progress -O "${kernel_tarball_path}" "${kernel_url}"
        
        if [ $? -ne 0 ]; then
            rm -f "${kernel_tarball_path}" # Clean up partial downloads
            die "Download failed! Check if version ${KERNEL} exists at ${kernel_url}"
        fi
    else
        log "Kernel tarball already exists at ${kernel_tarball_path}"
    fi

    log "Extracting kernel to ${KERNELPATH}..."
    mkdir -p "${KERNELPATH}"

    # Detect compression type and extract
    if [[ "${kernel_tarball_name}" == *".tar.xz" ]]; then
        tar -xf "${kernel_tarball_path}" -C "${KERNELPATH}" --strip-components=1
    else
        tar -xzf "${kernel_tarball_path}" -C "${KERNELPATH}" --strip-components=1
    fi

    KERNELFULL=${kernel_version}
}

compile_kernel() {
    log "Compiling kernel"; {
        $KERNELPATH/scripts/config --disable SYSTEM_TRUSTED_KEYS
        $KERNELPATH/scripts/config --disable SYSTEM_REVOCATION_KEYS
        make -C ${KERNELPATH} -j${CORES} 1>/dev/null
    }
}

install_kernel() {
    log "Installing kernel modules"; {
        make -C $KERNELPATH modules_install INSTALL_MOD_PATH=${ROOTFS} 1>/dev/null
    }
    log "Installing kernel headers"; {
        make -C $KERNELPATH headers_install INSTALL_HDR_PATH=${ROOTFS}/usr 1>/dev/null
    }
    log "Installing kernel image in ${ROOTFS}/boot"; {
        make -C $KERNELPATH install INSTALL_PATH=${ROOTFS}/boot 1>/dev/null
    }
}

config_kernel() {
    # Clean the version string
    local clean_ver="${KERNEL#v}"
    local major_ver="${clean_ver%%.*}"

    # Select config file based on Major version
    case ${major_ver} in
        4)
            echo "Version 4.x detected"
            CONFNAME="4.0.config"
            ;;
        5)
            echo "Version 5.x detected"
            CONFNAME="5.0.config"
            ;;
        6)
            echo "Version 6.x detected"
            CONFNAME="6.0.config"
            ;;
        *)
            die "Could not detect supported kernel version from ${KERNEL} (major: ${major_ver})"
            ;;
    esac

    local config_src="$KERNCONFDIR/$CONFNAME"

    # Verify the source config exists
    if [ ! -f "$config_src" ]; then
        die "Configuration file not found at: $config_src"
    fi

    log "Installing config file ($CONFNAME) to kernel source"
    cp "$config_src" "$KERNELPATH/.config"

    log "Adjusting config to current kernel defaults"
    make olddefconfig -C "$KERNELPATH"
}

init_build_s2e_module() {
    # Copy s2e kprobe kernel in the working directory and compile against cloned kernel
    log "Installing s2e kernel module"; {
        rsync -az --partial $S2EKERNMODDIR $WORKDIR/ --exclude .git
    }

    KMOD_KERNEL_RELEASE=$(make --no-print-directory -C "${KERNELPATH}" kernelrelease 2>/dev/null || true)
    if [ -z "${KMOD_KERNEL_RELEASE}" ]; then
        KMOD_KERNEL_RELEASE="${KERNELFULL}"
    fi
    if [ -z "${KMOD_KERNEL_RELEASE}" ]; then
        die "Could not determine kernel release for s2e-kprobe build"
    fi

    local cached_module="${KMOD_CACHE_ROOT}/${KMOD_KERNEL_RELEASE}/current/s2e-kprobe.ko"
    local needs_rebuild=1

    if [ -f "${cached_module}" ]; then
        needs_rebuild=0

        if find "${WORKDIR}/s2e-kprobe" -type f \( -name '*.c' -o -name '*.h' -o -name 'Makefile' -o -name 'Kbuild' \) -newer "${cached_module}" | grep -q .; then
            needs_rebuild=1
        fi

        if [ ${needs_rebuild} -eq 0 ] && [ -f "${KERNELPATH}/Module.symvers" ] && [ "${KERNELPATH}/Module.symvers" -nt "${cached_module}" ]; then
            needs_rebuild=1
        fi

        if [ ${needs_rebuild} -eq 0 ] && [ -f "${KERNELPATH}/include/generated/utsrelease.h" ] && [ "${KERNELPATH}/include/generated/utsrelease.h" -nt "${cached_module}" ]; then
            needs_rebuild=1
        fi
    fi

    if [ ${needs_rebuild} -eq 0 ]; then
        log "s2e-kprobe cache is up to date for kernel ${KMOD_KERNEL_RELEASE} - skipping compilation"
        KMOD_REBUILT=0
        return 0
    fi

    log "Compiling s2e kernel module against current kernel"; {
        make -C $WORKDIR/s2e-kprobe CC=$COMPILER KERNELPATH=$KERNELPATH KERNELFULL=$KMOD_KERNEL_RELEASE WORKDIR=$WORKDIR
    }
    KMOD_REBUILT=1
}

# Partition and format the image using guestfish
# guestfish operates on the image file directly via the libguestfs appliance.
format_image() {
    log "Partitioning and formatting image via guestfish"; {

        # Check if image already has valid partitions
        if [ -f "${QEMUIMG}" ]; then
            if file "${QEMUIMG}" | grep -qi "partition"; then
                warn "Image ${QEMUIMG} already has partitions - skipping format step"
                return 0
            fi
        fi

        # Total image sectors
        local img_bytes=$((RAW_SIZE * 1024 * 1024 * 1024))
        local total_sectors=$((img_bytes / 512))

        # Partition layout:
        #   Single partition (ext4): sector 2048 to end
        local root_start=2048
        local root_end=$((total_sectors - 1))

        guestfish --rw -a ${QEMUIMG} <<GFEND
run
part-init /dev/sda msdos
        part-add /dev/sda p ${root_start} ${root_end}
        mkfs ext4 /dev/sda1
GFEND
    }
}

# Populate the image root partition from the rootfs directory
sync_rootfs_image() {
    log "Installing rootfs in the image via virt-tar-in"; {
        if timeout 10 guestfish -a ${QEMUIMG} run : mount /dev/sda1 / : ls / 2>/dev/null | grep -q 'bin'; then
            warn "Image ${QEMUIMG} already has filesystem content - skipping sync step"
            return 0
        fi

        log "Creating tarball from rootfs..."
        local tmp_tar=$(mktemp /tmp/rootfs-XXXXXX.tar)
        
        # This forces all files to belong to root inside the image
        tar -C ${ROOTFS} --owner=0 --group=0 --exclude='root/.cache' -cf "$tmp_tar" .
        
        log "Injecting tarball into image..."
        guestfish --rw -a ${QEMUIMG} <<GFEND
    run
    mount /dev/sda1 /
    tar-in $tmp_tar /
GFEND
        rm -f "$tmp_tar"
    }
}

# Refresh files that control login bypass and S2E bootstrap directly inside the
# image. This is necessary when image.raw already has a filesystem and
# sync_rootfs_image() intentionally skips full tar-in for speed.
sync_users2e_files_in_image() {
    log "Refreshing /home/s2e and getty override files inside image"; {
        # If image is not initialized yet, full rootfs sync will handle file copy.
        if ! guestfish -a ${QEMUIMG} run : mount /dev/sda1 / : ls / >/dev/null 2>&1; then
            warn "Image filesystem not initialized yet - skipping targeted refresh"
            return 0
        fi

        # Best-effort sanity checks on source files in ROOTFS.
        [ -f "${ROOTFS}/home/s2e/launch.sh" ] || die "Missing ${ROOTFS}/home/s2e/launch.sh"
        [ -f "${ROOTFS}/home/s2e/.bash_login" ] || die "Missing ${ROOTFS}/home/s2e/.bash_login"
        [ -f "${ROOTFS}/home/s2e/s2ecmd" ] || die "Missing ${ROOTFS}/home/s2e/s2ecmd"
        [ -f "${ROOTFS}/home/s2e/s2ecmd.real" ] || die "Missing ${ROOTFS}/home/s2e/s2ecmd.real"
        [ -f "${ROOTFS}/usr/bin/s2ecmd" ] || die "Missing ${ROOTFS}/usr/bin/s2ecmd"
        [ -f "${ROOTFS}/etc/systemd/system/serial-getty@ttyS0.service.d/override.conf" ] || die "Missing serial-ttyS0 override.conf"

        guestfish --rw -a ${QEMUIMG} <<GFEND
        run
        mount /dev/sda1 /
        mkdir-p /home/s2e
        mkdir-p /usr/bin
        mkdir-p /etc/systemd/system/serial-getty@ttyS0.service.d
        upload ${ROOTFS}/home/s2e/launch.sh /home/s2e/launch.sh
        upload ${ROOTFS}/home/s2e/.bash_login /home/s2e/.bash_login
        upload ${ROOTFS}/home/s2e/s2ecmd /home/s2e/s2ecmd
        upload ${ROOTFS}/home/s2e/s2ecmd.real /home/s2e/s2ecmd.real
        upload ${ROOTFS}/usr/bin/s2ecmd /usr/bin/s2ecmd
        upload ${ROOTFS}/etc/systemd/system/serial-getty@ttyS0.service.d/override.conf /etc/systemd/system/serial-getty@ttyS0.service.d/override.conf
        rm-f /etc/systemd/system/getty@tty1.service.d/override.conf
        rm-f /etc/systemd/system/s2e-agent.service
        rm-f /etc/systemd/system/multi-user.target.wants/s2e-agent.service
        chmod 0755 /home/s2e/launch.sh
        chmod 0755 /home/s2e/.bash_login
        chmod 0755 /home/s2e/s2ecmd
        chmod 0755 /home/s2e/s2ecmd.real
        chmod 0755 /usr/bin/s2ecmd
GFEND
    }
}

prepare_image() {
    log "Preparing the image"; {
    if ! test -f ${QEMUIMG}; then
        qemu-img create -f raw ${QEMUIMG}  ${RAW_SIZE}G
    else
        warn "The image ${QEMUIMG} already exists - will check if reformatting is needed"
    fi
    }
}

sync_s2e_module() {
    log "Publishing s2e kprobe kernel module to cache"; {
        local kernel_release
        local module_path
        local build_id
        local release_cache_dir

        if [ "${KMOD_REBUILT}" -eq 0 ] && [ -n "${KMOD_KERNEL_RELEASE}" ] && [ -f "${KMOD_CACHE_ROOT}/${KMOD_KERNEL_RELEASE}/current/s2e-kprobe.ko" ]; then
            log "s2e-kprobe cache already up to date for ${KMOD_KERNEL_RELEASE} - skipping publication"
            return 0
        fi

        kernel_release="${KMOD_KERNEL_RELEASE}"
        if [ -z "${kernel_release}" ]; then
            kernel_release=$(make --no-print-directory -C "${KERNELPATH}" kernelrelease 2>/dev/null || true)
        fi
        if [ -z "${kernel_release}" ]; then
            kernel_release="${KERNELFULL}"
        fi

        module_path="${WORKDIR}/s2e-kprobe/s2e-${kernel_release}/s2e-kprobe.ko"
        if [ ! -f "${module_path}" ]; then
            module_path="$(find "${WORKDIR}/s2e-kprobe" -type f -name s2e-kprobe.ko | head -n 1)"
        fi

        if [ -z "${module_path}" ] || [ ! -f "${module_path}" ]; then
            die "Could not find compiled s2e-kprobe.ko under ${WORKDIR}/s2e-kprobe"
        fi

        build_id="$(date +%Y%m%d-%H%M%S)"
        release_cache_dir="${KMOD_CACHE_ROOT}/${kernel_release}/${build_id}"
        mkdir -p "${release_cache_dir}"
        cp "${module_path}" "${release_cache_dir}/s2e-kprobe.ko"
        ln -sfn "${build_id}" "${KMOD_CACHE_ROOT}/${kernel_release}/current"

        log "Published module: ${release_cache_dir}/s2e-kprobe.ko"
        log "Updated current link: ${KMOD_CACHE_ROOT}/${kernel_release}/current"
    }
}

install_users2e_files() {
    log "Installing override file for autologin"; {
        mkdir -p ${ROOTFS}/home/s2e/ 2> /dev/null || true
        mkdir -p ${ROOTFS}/etc/systemd/system/serial-getty@ttyS0.service.d/ 2> /dev/null || true
        cp ${OVERRIDE} ${ROOTFS}/etc/systemd/system/serial-getty@ttyS0.service.d/
        rsync -az ${GUESTTOOLS}/ ${ROOTFS}/home/s2e/

        # Install s2ecmd wrapper at /home/s2e/s2ecmd so that bootstrap.sh can
        # invoke './s2ecmd' from /home/s2e (S2ECMD=./s2ecmd convention).
        # Also install at /usr/bin/s2ecmd for the S99s2e agent.
        #
        # IMPORTANT: the rsync above has placed the real s2ecmd binary at
        # ${ROOTFS}/home/s2e/s2ecmd. We must save it as s2ecmd.real BEFORE
        # overwriting the path with the wrapper script.
        if [ -f ${ROOTFS}/home/s2e/s2ecmd ]; then
            cp ${ROOTFS}/home/s2e/s2ecmd ${ROOTFS}/home/s2e/s2ecmd.real
        fi
        cat > ${ROOTFS}/home/s2e/s2ecmd <<WRAPPER
#!/bin/sh
export LD_LIBRARY_PATH=/home/s2e:\$LD_LIBRARY_PATH
exec /home/s2e/s2ecmd.real "\$@"
WRAPPER
        chmod +x ${ROOTFS}/home/s2e/s2ecmd

        # Also provide /usr/bin/s2ecmd for the S99s2e agent (runs as root)
        mkdir -p ${ROOTFS}/usr/bin
        cat > ${ROOTFS}/usr/bin/s2ecmd <<WRAPPER
#!/bin/sh
export LD_LIBRARY_PATH=/home/s2e:\$LD_LIBRARY_PATH
exec /home/s2e/s2ecmd.real "\$@"
WRAPPER
        chmod +x ${ROOTFS}/usr/bin/s2ecmd

        # Runtime launch.sh  (standard S2E guest-tools workflow)
        # This is the SAME script shipped with the S2E guest-tools
        # (s2e/guest/linux/scripts/launch.sh).
        #
        #   1. Send the magic serial command  ->  QEMU saves a snapshot
        #      (during snapshot creation, s2ecmd get blocks and QEMU exits)
        #   2. s2ecmd get bootstrap.sh  ->  fetches bootstrap from the host
        #      (during S2E analysis, this succeeds immediately)
        #   3. Execute bootstrap.sh
        #   4. Signal completion
        cat > ${ROOTFS}/home/s2e/launch.sh <<'LAUNCH'
#!/bin/bash
    # Magic serial command recognised by S2E QEMU (-enable-serial-commands).
# The trailing space is required.
SECRET_MESSAGE_SAVEVM='?!?MAGIC?!?s ready '

# If the image is run in non-S2E mode, s2ecmd get will block indefinitely.
# This gives QEMU the opportunity to take the snapshot.  When the image is
# resumed into S2E mode it will retrieve the bootstrap script and start
# executing it immediately.
echo "booted kernel $(uname -r)" > /dev/ttyS0

echo "$SECRET_MESSAGE_SAVEVM" > /dev/ttyS0

./s2ecmd get bootstrap.sh
chmod +x bootstrap.sh
./bootstrap.sh 2>&1 > /dev/ttyS0
./s2ecmd kill 0 "bootstrap terminated"
LAUNCH
        chmod +x ${ROOTFS}/home/s2e/launch.sh

        # Standard .bash_login  (same as upstream guest-images)
        # Fixes /home/s2e ownership at login time (handles root-owned dirs
        # from guestfish-based image creation) then launches the agent.
        cat > ${ROOTFS}/home/s2e/.bash_login <<'BLOGIN'
#!/bin/sh
sudo chown -R s2e:s2e /home/s2e
sudo usermod -a -G dialout s2e
chmod +x ./launch.sh
./launch.sh
BLOGIN
        chmod +x ${ROOTFS}/home/s2e/.bash_login
    }
}

init_workdir () {
    log "Initializing working directory at ${WORKDIR}"; {
        mkdir -p ${WORKDIR}  2> /dev/null || true
    }
    log "Initializing kernel directory at ${KERNELPATH}"; {
        mkdir -p ${KERNELPATH} 2> /dev/null || true
    }
    log "Initializing output directory at ${OUTPUTDIR}"; {
        mkdir -p ${OUTPUTDIR} 2> /dev/null || true
    }
}

generate_final_s2e_image () {
    # NOTE: image.raw.s2e is now created inside create_snapshot() immediately
    # before booting, so its st_mtime is always consistent with the .ready file.
    # This function is kept as a no-op stub.
    warn "generate_final_s2e_image: image.raw.s2e is created inside create_snapshot()"
}

extract_boot_artifacts() {
    log "Extracting kernel and initrd for Direct Boot"
    
    local k_file=$(guestfish -a ${QEMUIMG} -i ls /boot | grep vmlinuz | head -n 1)
    local i_file=$(guestfish -a ${QEMUIMG} -i ls /boot | grep initrd | head -n 1)

    if [ -z "$k_file" ] || [ -z "$i_file" ]; then
        die "Could not find kernel ($k_file) or initrd ($i_file) in /boot"
    fi

    virt-copy-out -a ${QEMUIMG} "/boot/${k_file}" "${OUTPUTDIR}/"
    virt-copy-out -a ${QEMUIMG} "/boot/${i_file}" "${OUTPUTDIR}/"

    DIRECT_KERNEL="${OUTPUTDIR}/${k_file}"
    DIRECT_INITRD="${OUTPUTDIR}/${i_file}"
    
    log "Boot artifacts ready: ${DIRECT_KERNEL} and ${DIRECT_INITRD}"
}

create_snapshot() {
    log "Creating Snapshot"; {
        # CRITICAL: Always create a FRESH image.raw.s2e right before booting.
        # The S2E block driver (block/s2e.c) embeds the st_mtime of the base
        # image inside .ready. If image.raw.s2e was created in a prior run and
        # anything touched image.raw since then, the mtime will mismatch and
        # S2E will refuse to load the snapshot.
        log "Creating fresh image.raw.s2e from image.raw..."
        rm -f "${QEMUIMGS2E}" "${QEMUIMGS2E}.ready"
        cp --reflink=auto "${QEMUIMG}" "${QEMUIMGS2E}"

        log "Booting VM from GRUB (disk boot, -enable-serial-commands)..."
        log "launch.sh in the guest will send '?!?MAGIC?!?s ready' once stable."

        # No -kernel/-initrd/-append: the image is fully bootable via GRUB.
        # GRUB reads grub.cfg from (hd0,msdos2)/boot/grub/grub.cfg and loads
        # the kernel and initrd with the console/tsc/idle cmdline written there
        # by install_grub(). The snapshot is taken at the systemd user-space
        # steady state, exactly the state S2E will fork from during analysis.
        env LD_PRELOAD="${S2EDIR}/install/share/libs2e/libs2e-x86_64.so" \
            "${S2EDIR}/install/bin/qemu-system-x86_64" \
            -enable-kvm \
            -m 4G \
            -drive if=ide,index=0,file="${QEMUIMGS2E}",format=s2e,cache=writeback \
            -serial mon:stdio \
            -enable-serial-commands \
            -net none \
            -net nic,model=e1000 \
            -nographic &

        local qemu_pid=$!
        local timeout=180
        local elapsed=0

        log "Waiting for snapshot file (PID: ${qemu_pid}, timeout: ${timeout}s)..."
        while [ ${elapsed} -lt ${timeout} ]; do
            if [ -f "${QEMUIMGS2E}.ready" ]; then
                log "Snapshot file detected!"
                sleep 2
                kill ${qemu_pid} 2>/dev/null || true
                wait ${qemu_pid} 2>/dev/null || true
                break
            fi

            sleep 2
            elapsed=$((elapsed + 2))
            if ! kill -0 ${qemu_pid} 2>/dev/null; then
                warn "QEMU exited early (may have saved snapshot and quit normally)"
                break
            fi
        done

        if [ ${elapsed} -ge ${timeout} ]; then
            warn "Timeout waiting for snapshot — killing QEMU"
            kill -9 ${qemu_pid} 2>/dev/null || true
            wait ${qemu_pid} 2>/dev/null || true
        fi

        if [ ! -f "${QEMUIMGS2E}.ready" ]; then
            die "Snapshot file ${QEMUIMGS2E}.ready was NOT created. Check serial output."
        fi

        log "Snapshot created successfully: ${QEMUIMGS2E}.ready"
    }
}


# I have hardcoded 4GBs of memory, since 1GB was insufficient
create_manifest() {
        log "Create manifest"; {
                local kernel_version="${KERNEL#v}"
                cat > "${OUTPUTDIR}/image.json" <<EOF
{
    "version": 3,
    "name": "Debootstrap Linux ${DISTRO} ${KERNEL} x86_64",
    "image_group": "linux",
    "os": {
        "name": "debootstrap",
        "version": "${kernel_version}",
        "arch": "x86_64",
        "build": "",
        "binary_formats": ["elf"]
    },
    "snapshot": "ready",
    "qemu_build": "x86_64",
    "memory": "4G",
    "qemu_extra_flags": "-net none -net nic,model=e1000"
}
EOF
        }
}

copy_guestfs() {
    log "Extracting guestfs from the actual image (sda1) for VMI plugin"; {
        # IMPORTANT: do NOT rsync from the host ROOTFS directory.
        # The image has been modified by virt-customize after the host ROOTFS was populated.
        # Rsyncing from ROOTFS would give guestfs a stale view and break VMI
        # symbol resolution. Extract from the image itself instead.
        rm -rf "${OUTPUTDIR}/guestfs"
        mkdir -p "${OUTPUTDIR}/guestfs"
        guestfish --ro -a "${QEMUIMG}" -m /dev/sda1 \
            tar-out / - | tar -xf - -C "${OUTPUTDIR}/guestfs"
    }
}


# An Explanation Regarding Supermin, used by guestfish
# Modern debian/ubuntu systems restrict read access to the host kernel in `/boot` 
# (chmod 0600) for security reasons. Because `guestfish` relies on a tool called 
# `supermin` to build a temporary VM using the host's kernel, running this script 
# as a non-root user or without granting permissions will result in steps executed incompletely.
# Furthermore, even if an older readable kernel exists, supermin defaults to 
# grabbing the highest version number, ignoring readable fallbacks and crashing anyway.
# This is a known issue with libguestfs/supermin and has been reported multiple times
# 
# To fix this without requiring `sudo`, two strategies are implemented:
# 1. It searches for any readable kernel on the host and explicitly forces supermin 
#    to use it via environment variables, overriding its default sorting logic.
# 2. If every host kernel is locked, it gracefully falls back to downloading a 
#    temporary, unprivileged generic kernel into the local workspace.
check_and_setup_supermin() {
    log "Checking host kernel permissions for supermin/guestfish..."

    # Strategy 1: Look for any readable kernel in /boot and FORCE supermin to use it
    for k in /boot/vmlinuz-*; do
        if [ -r "$k" ]; then
            # Extract the version string from the filename
            local kver=$(basename "$k" | sed 's/vmlinuz-//')
            local mod_dir="/lib/modules/${kver}"

            # Ensure the modules directory also exists and is readable
            if [ -d "$mod_dir" ]; then
                log "Found readable host kernel: $k"
                log "Forcing supermin to use this specific kernel to prevent version clashes."
                export SUPERMIN_KERNEL="$k"
                export SUPERMIN_MODULES="$mod_dir"
                return 0
            fi
        fi
    done

    # Strategy 2: Fallback to local unprivileged kernel
    warn "No readable host kernel found. Setting up rootless fallback..."
    local bypass_dir="${WORKDIR}/supermin-kernel"

    if [ ! -d "${bypass_dir}/boot" ]; then
        mkdir -p "${bypass_dir}"
        log "Downloading unprivileged kernel image to workspace..."
        (
            cd "${bypass_dir}"
            apt-get download linux-image-generic >/dev/null 2>&1
            dpkg -x linux-image-*.deb . >/dev/null 2>&1
        )
    fi

    # Locate the freshly extracted kernel and its matching modules folder
    local local_kernel=$(ls "${bypass_dir}"/boot/vmlinuz-* 2>/dev/null | head -n 1)
    local local_modules=$(ls -d "${bypass_dir}"/lib/modules/* 2>/dev/null | head -n 1)

    if [ -z "${local_kernel}" ] || [ -z "${local_modules}" ]; then
        die "Fallback failed: Could not download or extract local kernel."
    fi

    # Force supermin to use our local copy
    export SUPERMIN_KERNEL="${local_kernel}"
    export SUPERMIN_MODULES="${local_modules}"

    log "Supermin fallback active: using ${SUPERMIN_KERNEL}"
}

main() {
    # DEBUG mode
    #set -x

    # Verify required tools
    command -v fakeroot >/dev/null || die "fakeroot is required"
    command -v debootstrap >/dev/null || die "debootstrap needs to be installed"
    command -v guestfish >/dev/null || die "guestfish needs to be installed (libguestfs-tools)"
    command -v virt-tar-in >/dev/null || die "virt-tar-in needs to be installed (libguestfs-tools)"
    command -v virt-customize >/dev/null || die "virt-customize needs to be installed (libguestfs-tools)"
    command -v qemu-img >/dev/null || die "qemu-img needs to be installed"
    command -v rsync >/dev/null || die "rsync needs to be installed"
    command -v sed >/dev/null || die "sed needs to be installed"
    command -v find >/dev/null || die "find needs to be installed"
    command -v tar >/dev/null || die "tar needs to be installed"
    command -v expect >/dev/null || die "expect needs to be installed (for automated snapshot creation)"

    # Check if we are in S2E Environment
    if [ -z ${S2EDIR+x} ]; then
        die "Not in a valid S2E Environment"
        die "run: source s2e_activate"
    fi

    read_commandline $@

    # Assuming this layout within S2E directory
    # Allow override to a user-writable path (e.g., export S2E_IMAGE_DIR=$HOME/s2e-images)
    IMAGEDIR=${S2E_IMAGE_DIR:-${S2EDIR}/images} # Default images directory

    # If a custom kernel path is provided and S2E_IMAGE_DIR is not explicitly
    # set, infer IMAGEDIR from the kernel path when it follows:
    #   <IMAGEDIR>/.tmp-output/<distro-kernel>/<kernel>
    # This avoids accidental cache misses when users pass a kernel path from a
    # different images tree than the default ${S2EDIR}/images.
    if [ -n "${KERNELPATH}" ] && [ -z "${S2E_IMAGE_DIR+x}" ]; then
        if [[ "${KERNELPATH}" == */.tmp-output/*/* ]]; then
            local inferred_imagedir="${KERNELPATH%%/.tmp-output/*}"
            if [ -n "${inferred_imagedir}" ] && [ "${inferred_imagedir}" != "${IMAGEDIR}" ]; then
                warn "Inferred IMAGEDIR from --kernel-path: ${inferred_imagedir}"
                IMAGEDIR="${inferred_imagedir}"
            fi
        fi
    fi

    GUESTIMG=${S2EDIR}/source/guest-images # Default guest-images directory
    S2ELINUX=${GUESTIMG}/Linux # Default Linux guest-images Linux directory
    KERNCONFDIR=${S2ELINUX}/configs # New kernel configs file for version 4.0/5.0/6.0
    S2EKERNMODDIR=${S2ELINUX}/s2e-kprobe # Folder for S2E kprobe kernel module
    OVERRIDE=${S2ELINUX}/override.conf # Default override file location to autologin
    S2EHOME=${S2ELINUX}/s2e_home # Default s2e home files
    WORKDIR=${IMAGEDIR}/.tmp-output/${DISTRO}-${KERNEL} # Default .tmp-output working directory for intermediate build files. Naming of the folder differ tho. 
    ROOTFS=${WORKDIR}/${DISTRO} # Debootstrap rootfs directory location
    GUESTTOOLS=${S2EDIR}/install/bin/guest-tools64 # Default path to guest-tools
    OUTPUTDIR=${IMAGEDIR}/${DISTRO}-${KERNEL} # Final output location for the generated image and snapshot file
    QEMUIMG=${OUTPUTDIR}/image.raw # Default name for raw image
    QEMUIMGS2E=${OUTPUTDIR}/image.raw.s2e # Default name for s2e image
    KMOD_CACHE_ROOT=${IMAGEDIR}/.kmods/s2e-kprobe # Host cache for s2e-kprobe modules

    if [ -z "${KERNELPATH}" ]; then
        KERNELPATH=${WORKDIR}/${KERNEL} # Location for cloned kernel within the working directory
    fi

    # If a previously built kernel exists inside the final images directory,
    # prefer using that instead of cloning/compiling a fresh copy. This allows
    # reusing cached builds placed in ${OUTPUTDIR}/${KERNEL}.
    if [ -d "${OUTPUTDIR}/${KERNEL}" ] && [ -f "${OUTPUTDIR}/${KERNEL}/Makefile" ]; then
        warn "Detected existing kernel source at ${OUTPUTDIR}/${KERNEL}; using it"
        KERNELPATH="${OUTPUTDIR}/${KERNEL}"
        # Skip fetch/compile/install steps since kernel is already present
        SKIP="${SKIP}:fetch_kernel:config_kernel:compile_kernel:install_kernel"
    fi

    # Ensure base directories are writable
    mkdir -p "${IMAGEDIR}" 2>/dev/null || true
    if [ ! -w "${IMAGEDIR}" ]; then
        die "IMAGEDIR is not writable: ${IMAGEDIR}. Set S2E_IMAGE_DIR to a user-writable path."
    fi

    check_and_setup_supermin

    log Preparing debootstrap filesystem; {
         # Call to debootstrap to clone the base rootfs (via fakeroot)
        if skip_step "run_debootstrap";  then
            run_debootstrap
        else
            warn "Skipping debootstrap initialization -- assuming debootstrap was already called"
            # When debootstrap is skipped, ROOTFS must already exist.

            if [ ! -d "${ROOTFS}" ]; then
                die "Skipping debootstrap but ROOTFS not found at ${ROOTFS}. Set S2E_IMAGE_DIR to the correct images directory (e.g. export S2E_IMAGE_DIR=/home/matteo/AOS/s2e-work/dev/images), or remove --skip-debootstrap."
            fi
        fi

        # Package setup is deferred to image stage (virt-customize)
        # to avoid needing user namespaces for chroot/mount operations

        # Install s2e files in the image (direct file copy, no root needed)
        if skip_step "install_users2e_files"; then
            install_users2e_files
        else
            warn "Skipping installation of s2e override files -- keeping cached values"
        fi

    }

    log Preparing kernel version; {
        # Initialize dirs
        if skip_step "init_workdir"; then
            init_workdir
        else
            warn "Skipping initialization of working directories -- assuming already existing"
        fi

        # Clone the requested version of the kernel from git
        # unless another kernel base is provided
        if skip_step "fetch_kernel"; then
            fetch_kernel
        else
            warn "Skipping kernel fetching from github"
            KERNELFULL=$(make --no-print-directory -C ${KERNELPATH} kernelversion)
        fi

        # Configure the kernel with the default configuration file
        if skip_step "config_kernel"; then
            config_kernel
        else
            warn "Skipping kernel configuration"
        fi

        # Compile the kernel - make
        if skip_step "compile_kernel"; then
            compile_kernel
        else
            warn "Skipping kernel compilation"
        fi

        # Install the kernel - make install
        if skip_step "install_kernel"; then
            install_kernel
        else
            warn "Skipping kernel installation in the boot folder of rootfs"
        fi

        # Compile s2e kernel module against the selected kernel
        if skip_step "init_build_s2e_module"; then
            init_build_s2e_module
        else
            warn "Skipping s2e kprobe kernel module compilation"
        fi

        # Publish s2e kernel module to host-side cache
        if skip_step "sync_s2e_module"; then
            sync_s2e_module
        else
            warn "Skipping s2e kprobe kernel module cache publication"
        fi
    }

    log Preparing raw qemu image; {
        # Create the image file (qemu-img)
        if skip_step "prepare_image"; then
            prepare_image
        fi

        # Partition and format image via guestfish
        if skip_step "format_image"; then
            format_image
        fi

        # Install rootfs in the image via guestfish tar-in
        if skip_step "sync_rootfs_image"; then
            sync_rootfs_image
        fi

        # Complete package setup in-image via virt-customize
        if skip_step "install_s2e_packages"; then
            install_s2e_packages_in_image
        else
            warn "Skipping installation s2e packages within image -- keeping cached values"
        fi

        # Always refresh these files inside the image to avoid stale cached
        # login/agent scripts when full rootfs sync is skipped.
        if skip_step "sync_users2e_files_in_image"; then
            sync_users2e_files_in_image
        fi

        # Install GRUB to the MBR so the image is fully bootable from disk.
        # virt-customize runs grub-install as root inside a libguestfs appliance
        # (a throwaway QEMU VM) — no host root privileges needed.
        if skip_step "install_grub"; then
            install_grub
        fi
    }

    log Finalizing the image; {
        if skip_step "generate_final_s2e_image"; then
            generate_final_s2e_image
        fi

        if skip_step "create_snapshot"; then
            create_snapshot
        fi

        if skip_step "copy_guestfs"; then
            copy_guestfs
        fi

        if skip_step "create_manifest"; then
            create_manifest
        fi
    }
}

main "$*"
