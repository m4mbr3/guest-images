#!/bin/bash

if [ -n "${S2E_BUILD_IMAGE_UTILS_SH:-}" ]; then
	return 0
fi
S2E_BUILD_IMAGE_UTILS_SH=1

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

	if [[ ",${SKIP_PHASES}," == *",${phase_key},"* ]] || [[ ",${SKIP_PHASES}," == *",${phase_num},"* ]]; then
		info "Skipping Phase ${phase_key}"
		return 1
	fi

	return 0
}

print_script_help() {
	local script_name="$1"
	local summary="$2"
	local usage_line="$3"
	local options_var_name="$4"
	local notes_var_name="${5:-}"
	local -n option_lines_ref="${options_var_name}"
	local option_line

	printf '%s\n\n' "${summary}"
	printf 'Usage:\n  %s\n\n' "${usage_line}"
	printf 'Options:\n'
	for option_line in "${option_lines_ref[@]}"; do
		printf '  %s\n' "${option_line}"
	done

	if [ -n "${notes_var_name}" ]; then
		local -n note_lines_ref="${notes_var_name}"
		local note_line

		if [ "${#note_lines_ref[@]}" -gt 0 ]; then
			printf '\nNotes:\n'
			for note_line in "${note_lines_ref[@]}"; do
				printf '  %s\n' "${note_line}"
			done
		fi
	fi

	printf '\n'
}

kernel_version_from_tag() {
	printf '%s\n' "${1#v}"
}

kernel_major_version_from_tag() {
	local kernel_version
	kernel_version=$(kernel_version_from_tag "$1")
	printf '%s\n' "${kernel_version%%.*}"
}

kernel_config_filename_from_tag() {
	case "$(kernel_major_version_from_tag "$1")" in
		4) printf '4.0.config\n' ;;
		5) printf '5.0.config\n' ;;
		6) printf '6.0.config\n' ;;
		*) error "Unsupported major kernel version: $(kernel_major_version_from_tag "$1")" ;;
	esac
}

kernel_tarball_info_from_tag() {
	local kernel_tag="$1"
	local -n out_name="$2"
	local -n out_url="$3"
	local kernel_version
	local major_ver

	kernel_version=$(kernel_version_from_tag "${kernel_tag}")
	major_ver=$(kernel_major_version_from_tag "${kernel_tag}")

	if [[ "${kernel_tag}" == *"rc"* ]]; then
		out_name="linux-${kernel_version}.tar.gz"
		out_url="https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/snapshot/${out_name}"
	else
		out_name="linux-${kernel_version}.tar.xz"
		out_url="https://cdn.kernel.org/pub/linux/kernel/v${major_ver}.x/${out_name}"
	fi
}

s2e_kmod_cache_is_current() {
	local source_dir="$1"
	local cached_module="$2"
	local kernel_build_dir="$3"

	[ -f "${cached_module}" ] || return 1

	if find "${source_dir}" -type f \( -name '*.c' -o -name '*.h' -o -name 'Makefile' -o -name 'Kbuild' \) -newer "${cached_module}" | grep -q .; then
		return 1
	fi

	if [ -f "${kernel_build_dir}/Module.symvers" ] && [ "${kernel_build_dir}/Module.symvers" -nt "${cached_module}" ]; then
		return 1
	fi

	if [ -f "${kernel_build_dir}/include/generated/utsrelease.h" ] && [ "${kernel_build_dir}/include/generated/utsrelease.h" -nt "${cached_module}" ]; then
		return 1
	fi

	return 0
}

publish_s2e_kmod_to_cache() {
	local cache_root="$1"
	local kernel_release="$2"
	local module_path="$3"
	local build_id
	local release_cache_dir

	build_id="$(date +%Y%m%d-%H%M%S)"
	release_cache_dir="${cache_root}/${kernel_release}/${build_id}"

	mkdir -p "${release_cache_dir}"
	cp "${module_path}" "${release_cache_dir}/s2e-kprobe.ko"
	ln -sfn "${build_id}" "${cache_root}/${kernel_release}/current"

	info "Published module: ${release_cache_dir}/s2e-kprobe.ko"
	info "Updated current link: ${cache_root}/${kernel_release}/current"
}

create_fresh_snapshot_image() {
	local image_raw="$1"
	local image_path="$2"

	info "Creating fresh image.raw.s2e from image.raw..."
	rm -f "${image_path}" "${image_path}.ready"
	cp --reflink=auto "${image_raw}" "${image_path}"
}

wait_for_snapshot_ready() {
	local image_path="$1"
	local qemu_pid="$2"
	local timeout="$3"
	local early_exit_message="${4:-QEMU exited early}"
	local timeout_message="${5:-Timeout waiting for snapshot. Killing QEMU...}"
	local elapsed=0

	info "Waiting for snapshot file to appear (PID: ${qemu_pid})..."

	while [ "${elapsed}" -lt "${timeout}" ]; do
		if [ -f "${image_path}.ready" ]; then
			info "Snapshot file detected!"
			sleep 2
			kill "${qemu_pid}" 2>/dev/null || true
			wait "${qemu_pid}" 2>/dev/null || true
			break
		fi

		sleep 2
		elapsed=$((elapsed + 2))
		if ! kill -0 "${qemu_pid}" 2>/dev/null; then
			warn "${early_exit_message}"
			break
		fi
	done

	if [ "${elapsed}" -ge "${timeout}" ]; then
		warn "${timeout_message}"
		kill -9 "${qemu_pid}" 2>/dev/null || true
		wait "${qemu_pid}" 2>/dev/null || true
	fi

	if [ ! -f "${image_path}.ready" ]; then
		error "Snapshot file ${image_path}.ready was not created!"
	fi
}
