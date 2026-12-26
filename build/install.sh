#!/bin/bash
# shellcheck shell=bash

set -e


# -----------------------------------------------------------------------------
# Global Constants
# -----------------------------------------------------------------------------

# Ideally, change these variables via 'docker build-arg'
# e.g.: docker build --tag vdr-server --build-arg miniVers=true .
readonly BUILD_OPTIMIZE="${buildOptimize:-true}"
readonly MAINTAINER="${maintainer:-lapicidae <github.com/lapicidae>}"
readonly MINI_VERS="${miniVers:-false}" # build without ffmpeg & vdr-live
readonly S6_VER="${S6VER:-none}"
readonly LOCALE_LANG="${LANG:-en_US.UTF-8}"
readonly TIMEZONE="${TZ:-Europe/London}"

export LC_ALL="C"

readonly BUILD_DIR="/var/cache/paru"
readonly LOCAL_PKG_DIR="/tmp/pkgbuilds"
readonly -a PAC_INST=(
	sudo -u builduser paru --failfast --nouseask --removemake --cleanafter
	--noconfirm --clonedir "${BUILD_DIR}" -S
)
readonly -a PAC_DOWN=(
	sudo -u builduser paru --getpkgbuild --noprogressbar --clonedir "${BUILD_DIR}"
)
readonly -a PAC_BUILD=(
	sudo -u builduser makepkg --clean --install --noconfirm --noprogressbar
	--syncdeps
)

# Mutable per-phase state populated by load_local_pkgs.
declare -a LOCAL_PKG_DIRS=()
declare -A LOCAL_PKGS=()
declare -A BUILT_LOCAL_PKGS=()

trap 'printf "\n\e[35;1;2m%s\e[m\n" "KILLED!"; exit 130' INT
trap 'printf "\n\e[31;1;2m> %s\nCommand terminated with exit code %s.\e[m\n" "${BASH_COMMAND}" "$?"' ERR


# -----------------------------------------------------------------------------
# Functions
# -----------------------------------------------------------------------------

#######################################
# Prints a formatted, colored status banner to stdout.
# Arguments:
#   $@ - Status message parts to print.
# Outputs:
#   Formatted notification line to stdout.
#######################################
notify() {
	printf '\e[36;1;2m**** %-6s ****\e[m\n' "$@"
}

#######################################
# Uninstalls packages iteratively while none of them are required by others.
# Arguments:
#   $@ - Package names to remove if unrequired.
#######################################
uninstall_unused() {
	local -a in_arr=("$@")
	local length_arr="${#in_arr[@]}"
	local uninst_err=0
	local i=0
	local pkg

	if (( length_arr == 0 )); then
		return 0
	fi

	while true; do
		pkg="${in_arr[i % length_arr]}"
		if LANG=C pacman -Qi "${pkg}" 2>/dev/null \
			| grep 'Required By' | cut -d ':' -f 2 | xargs | grep -qi 'none'; then
			# Reset error count so newly unblocked packages are retried.
			uninst_err=0
			pacman -R --noconfirm "${pkg}"
		else
			uninst_err=$((uninst_err + 1))
		fi

		if [[ "${length_arr}" -eq "${uninst_err}" ]]; then
			break
		fi
		i=$((i + 1))
	done
}

#######################################
# Refreshes the Arch Linux keyring and upgrades installed packages.
#######################################
setup_pacman_keyring() {
	pacman -Sy --noprogressbar --noconfirm archlinux-keyring
	pacman -Su --noprogressbar --noconfirm
}

#######################################
# Configures /etc/makepkg.conf for non-debug, parallel, attributed builds.
# Globals:
#   BUILD_OPTIMIZE, MAINTAINER
#######################################
configure_makepkg() {
	sed -i 's/^OPTIONS=(\(.*\)debug\(.*\))/OPTIONS=(\1!debug\2)/' /etc/makepkg.conf
	if [[ "${BUILD_OPTIMIZE}" == "true" ]]; then
		# shellcheck disable=SC2016
		sed -i '/^#MAKEFLAGS=.*/a MAKEFLAGS="-j$(nproc)"' /etc/makepkg.conf
	fi
	sed -i "/^#PACKAGER=.*/a PACKAGER=\"${MAINTAINER}\"" /etc/makepkg.conf
}

#######################################
# Creates the unprivileged builduser account and prepares BUILD_DIR.
# Globals:
#   BUILD_DIR
#######################################
setup_builduser() {
	if ! id -u builduser >/dev/null 2>&1; then
		useradd --system --create-home --no-user-group \
			--home-dir "${BUILD_DIR}/.user" --shell /bin/false builduser
	fi
	printf 'root ALL=(ALL) ALL\nbuilduser ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers
	mkdir -p "${BUILD_DIR}"
	chown builduser:users "${BUILD_DIR}"
	chmod 775 "${BUILD_DIR}"
	sudo -u builduser git config --global --add safe.directory '*'
}

#######################################
# Configures /etc/paru.conf for unattended builds in /var/cache/paru.
#######################################
configure_paru() {
	if [[ -f /etc/paru.conf ]]; then
		sed -i '/^\[options\].*/a SkipReview' /etc/paru.conf
		sed -i '/^\[options\].*/a CloneDir = /var/cache/paru' /etc/paru.conf
		sed -i '/CleanAfter/s/^# *//' /etc/paru.conf
		sed -i '/RemoveMake/s/^# *//' /etc/paru.conf
	fi
}

#######################################
# Sets PKGDEST in /etc/makepkg.conf and ensures builduser owns the directory.
# Arguments:
#   $1 - Output directory path for built packages.
#######################################
set_pkgdest() {
	local dest="${1}"

	mkdir -p "${dest}"
	chown -R builduser:users "${dest}"
	if grep -q '^PKGDEST=' /etc/makepkg.conf; then
		sed -i "s|^PKGDEST=.*|PKGDEST=${dest}|" /etc/makepkg.conf
	else
		sed -i "s|^#PKGDEST=.*|PKGDEST=${dest}|" /etc/makepkg.conf
	fi
}

#######################################
# Extracts the canonical package name by stripping an optional NN- prefix.
# Arguments:
#   $1 - Path or basename of a local package directory.
# Outputs:
#   Normalized package name to stdout.
#######################################
local_pkg_name() {
	local base="${1##*/}"

	if [[ "${base}" =~ ^[0-9]+-(.+)$ ]]; then
		printf '%s\n' "${BASH_REMATCH[1]}"
	else
		printf '%s\n' "${base}"
	fi
}

#######################################
# Scans and validates all local drop-in PKGBUILD directories once per phase.
# Globals:
#   LOCAL_PKG_DIR, LOCAL_PKG_DIRS, LOCAL_PKGS, BUILT_LOCAL_PKGS
# Returns:
#   0 on success; exits 1 on missing PKGBUILD, syntax error, or duplicates.
#######################################
load_local_pkgs() {
	LOCAL_PKG_DIRS=()
	LOCAL_PKGS=()
	BUILT_LOCAL_PKGS=()
	if [[ ! -d "${LOCAL_PKG_DIR}" ]]; then
		return 0
	fi

	mapfile -t LOCAL_PKG_DIRS < <(
		find "${LOCAL_PKG_DIR}" -mindepth 1 -maxdepth 1 -type d ! -name '.*' \
			| LC_ALL=C sort
	)
	local dir name
	for dir in "${LOCAL_PKG_DIRS[@]}"; do
		if [[ ! -f "${dir}/PKGBUILD" ]]; then
			printf 'ERROR: missing PKGBUILD in %s\n' "${dir}" >&2
			exit 1
		fi
		if ! bash -n "${dir}/PKGBUILD"; then
			printf 'ERROR: syntax error in %s/PKGBUILD\n' "${dir}" >&2
			exit 1
		fi
		name="$(local_pkg_name "${dir}")"
		if [[ -n "${LOCAL_PKGS[${name}]+x}" ]]; then
			printf 'ERROR: duplicate local package "%s" (%s and %s)\n' \
				"${name}" "${LOCAL_PKGS[${name}]}" "${dir}" >&2
			exit 1
		fi
		LOCAL_PKGS["${name}"]="${dir}"
	done
}

#######################################
# Copies a local PKGBUILD directory to a writable build dir and builds it.
# Globals:
#   BUILD_DIR, BUILT_LOCAL_PKGS
# Arguments:
#   $1 - Local package directory containing PKGBUILD.
# Returns:
#   0 on success; exits non-zero on missing PKGBUILD or build failure.
#######################################
build_local_pkg() {
	local dir="${1}"

	if [[ ! -f "${dir}/PKGBUILD" ]]; then
		printf 'ERROR: missing PKGBUILD in %s\n' "${dir}" >&2
		exit 1
	fi

	local work_dir="${BUILD_DIR}/local-${dir##*/}"
	notify "build local package: ${dir##*/}"
	rm -rf "${work_dir}"
	mkdir -p "${work_dir}"
	cp -R "${dir}/." "${work_dir}/"
	chown -R builduser:users "${work_dir}"

	local -a extra_flags=()
	if [[ -f "${work_dir}/.skipinteg" ]]; then
		extra_flags+=(--skipinteg)
	fi

	(
		if ! cd "${work_dir}"; then
			exit 1
		fi
		sudo -u builduser makepkg --clean --install --noconfirm \
			--noprogressbar --syncdeps "${extra_flags[@]}"
	)
	BUILT_LOCAL_PKGS["${dir}"]=1
}

#######################################
# Marks overridden full-only packages as handled so miniVers skips them.
# Globals:
#   LOCAL_PKGS, BUILT_LOCAL_PKGS
# Arguments:
#   $@ - Package names to skip when already overridden locally.
#######################################
skip_local_pkgs() {
	local pkg

	for pkg in "$@"; do
		if [[ -n "${LOCAL_PKGS[${pkg}]+x}" ]]; then
			BUILT_LOCAL_PKGS["${LOCAL_PKGS[${pkg}]}"]=1
		fi
	done
}

#######################################
# Builds a package from its local override if present, otherwise via paru.
# Globals:
#   LOCAL_PKGS, PAC_INST
# Arguments:
#   $1 - Package name.
#   $@ - Optional extra flags passed to paru (from $2 onward).
#######################################
install_or_build_pkg() {
	local pkg="${1}"
	shift

	if [[ -n "${LOCAL_PKGS[${pkg}]+x}" ]]; then
		build_local_pkg "${LOCAL_PKGS[${pkg}]}"
	else
		"${PAC_INST[@]}" "$@" "${pkg}"
	fi
}

#######################################
# Installs non-overridden packages in one paru batch, then builds overrides.
# Globals:
#   LOCAL_PKGS, PAC_INST
# Arguments:
#   $1 - Optional --batchinstall flag forwarded to paru.
#   $@ - Package names to install or build locally.
#######################################
install_or_build_batch() {
	local -a inst_flags=()
	if [[ "${1:-}" == "--batchinstall" ]]; then
		inst_flags+=(--batchinstall)
		shift
	fi

	local -a aur_pkgs=()
	local -a local_dirs=()
	local pkg local_dir
	for pkg in "$@"; do
		if [[ -n "${LOCAL_PKGS[${pkg}]+x}" ]]; then
			local_dirs+=("${LOCAL_PKGS[${pkg}]}")
		else
			aur_pkgs+=("${pkg}")
		fi
	done

	if (( ${#aur_pkgs[@]} > 0 )); then
		"${PAC_INST[@]}" "${inst_flags[@]}" "${aur_pkgs[@]}"
	fi
	for local_dir in "${local_dirs[@]}"; do
		build_local_pkg "${local_dir}"
	done
}

#######################################
# Builds all remaining local drop-in packages in sorted directory order.
# Globals:
#   LOCAL_PKG_DIRS, BUILT_LOCAL_PKGS, MINI_VERS
#######################################
build_remaining_local_pkgs() {
	local dir

	for dir in "${LOCAL_PKG_DIRS[@]}"; do
		if [[ -n "${BUILT_LOCAL_PKGS[${dir}]+x}" ]]; then
			continue
		fi
		if [[ "${MINI_VERS}" == 'true' && -f "${dir}/.skip-mini" ]]; then
			notify "skip local package (miniVers): ${dir##*/}"
			continue
		fi
		build_local_pkg "${dir}"
	done
}

#######################################
# Removes orphan packages, pacman caches, and unmounted /tmp entries.
#######################################
cleanup_pacman_tmp() {
	local -a orphans=()

	mapfile -t orphans < <(
		if ! pacman -Qtdq 2>/dev/null; then
			true
		fi
	)
	if (( ${#orphans[@]} > 0 )); then
		if ! pacman --noconfirm -Rns "${orphans[@]}"; then
			true
		fi
	fi
	rm -rf /var/cache/pacman/pkg/*
	yes | pacman -Scc
	find /tmp -mindepth 1 -maxdepth 1 \
		! -name 'install.sh' \
		! -name 'patches' \
		! -name 'pkgbuilds' \
		! -name 'pkgs' \
		-exec rm -rf {} +
}

#######################################
# Installs all .pkg.tar.zst archives found directly inside a directory.
# Arguments:
#   $1 - Directory containing built package archives.
#######################################
install_pkg_dir() {
	local dir="${1}"

	shopt -s nullglob
	local -a pkgs=("${dir}"/*.pkg.tar.zst)
	shopt -u nullglob
	if (( ${#pkgs[@]} > 0 )); then
		pacman -Syu --noprogressbar --noconfirm
		pacman -U --noconfirm --noprogressbar --needed "${pkgs[@]}"
	fi
}

#######################################
# Extracts and patches s6-overlay and syslogd-overlay into /s6-root.
# Globals:
#   S6_VER
#######################################
phase_s6() {
	notify "s6-overlay (${S6_VER})"
	pacman -Sy --noconfirm --noprogressbar --needed patch
	mkdir -p /s6-root
	tar -C /s6-root -Jxpf /tmp/s6-overlay-noarch.tar.xz
	tar -C /s6-root -Jxpf /tmp/s6-overlay-x86_64.tar.xz

	notify "syslogd-overlay (${S6_VER})"
	tar -C /s6-root -Jxpf /tmp/syslogd-overlay-noarch.tar.xz
	patch /s6-root/etc/s6-overlay/s6-rc.d/syslogd-log/run \
		/tmp/patches/syslogd-log_run.patch

	# Move incorrectly placed files into user-bundles.d.
	if [[ -d /s6-root/etc/s6-overlay/s6-rc.d/user ]]; then
		mkdir -p /s6-root/etc/s6-overlay/user-bundles.d/user/
		if ! cp -a /s6-root/etc/s6-overlay/s6-rc.d/user/. \
			/s6-root/etc/s6-overlay/user-bundles.d/user/; then
			true
		fi
		rm -rf /s6-root/etc/s6-overlay/s6-rc.d/user
	fi
	rm -rf /s6-root/etc/s6-overlay/s6-rc.d/user2
	find /s6-root -exec touch -h -d '@0' {} +
}

#######################################
# Prepares the builder stage with toolchain, builduser, and paru.
# Globals:
#   BUILD_DIR, PAC_BUILD
#######################################
phase_build_deps() {
	notify 'prepare pacman'
	setup_pacman_keyring
	configure_makepkg

	notify 'install build packages'
	pacman -S --noconfirm --needed \
		base-devel \
		git \
		pacman-contrib \
		sudo

	notify 'add builduser'
	setup_builduser
	set_pkgdest /out-pkgs/deps

	notify 'install paru'
	if ! cd "${BUILD_DIR}"; then
		exit 1
	fi
	if ! git clone 'https://aur.archlinux.org/paru-bin.git' paru; then
		rm -rf "${BUILD_DIR}/paru"
		git clone 'https://aur.archlinux.org/paru.git' paru
	fi
	chown -R builduser:users paru
	if ! cd paru; then
		exit 1
	fi
	"${PAC_BUILD[@]}"
	configure_paru
}

#######################################
# Downloads the latest channel logos archive and picon tool into /out-logos.
#######################################
phase_logos() {
	notify 'get png channellogos'
	mkdir -p /out-logos
	curl -s -L \
		'https://github.com/lapicidae/svg-channellogos/releases/expanded_assets/latest' \
		| grep -Po '(?<=href=")[^"]*(?=")' \
		| grep -e 'light.*square.*nolinks' \
		| sed 's/^/https:\/\/github.com/' \
		| xargs curl -s -L -o /out-logos/channellogos.tar.xz
	curl -s -L -o /out-logos/picon \
		'https://raw.githubusercontent.com/lapicidae/svg-channellogos/master/tools/picon'
	chmod 755 /out-logos/picon
	touch -d '@0' /out-logos/channellogos.tar.xz /out-logos/picon
}

#######################################
# Builds dependency packages and optional local overrides into /out-pkgs/deps.
# Globals:
#   BUILD_DIR, LOCAL_PKGS, MINI_VERS, PAC_BUILD, PAC_DOWN
#######################################
phase_build_deps_pkgs() {
	set_pkgdest /out-pkgs/deps
	load_local_pkgs

	notify 'build dependencies & tools'
	install_or_build_batch \
		libdvbcsa \
		naludump

	if [[ -n "${LOCAL_PKGS[ttf-vdrsymbols]+x}" ]]; then
		build_local_pkg "${LOCAL_PKGS[ttf-vdrsymbols]}"
	else
		if ! cd "${BUILD_DIR}"; then
			exit 1
		fi
		rm -rf "${BUILD_DIR}/ttf-vdrsymbols"
		git clone 'https://aur.archlinux.org/ttf-vdrsymbols.git' ttf-vdrsymbols
		sed -i 's|http://andreas.vdr-developer.org|https://web.archive.org/web/http://andreas.vdr-developer.org|g' \
			ttf-vdrsymbols/PKGBUILD
		chown -R builduser:users ttf-vdrsymbols
		if ! cd ttf-vdrsymbols; then
			exit 1
		fi
		curl -L -A 'Mozilla/5.0' --retry 5 --retry-delay 15 --retry-all-errors \
			-O 'https://web.archive.org/web/http://andreas.vdr-developer.org/fonts/download/vdrsymbols-ttf-20100612.tgz'
		"${PAC_BUILD[@]}" --skipchecksums
	fi

	if [[ "${MINI_VERS}" != 'true' ]]; then
		install_or_build_pkg libva-headless
		install_or_build_pkg ffmpeg-headless \
			--assume-installed ffmpeg --assume-installed libva

		if [[ -z "${LOCAL_PKGS[cxxtools]+x}" || -z "${LOCAL_PKGS[tntnet]+x}" ]]; then
			# Update cxxtools (5.0) and tntnet (4.2) - #269
			# https://github.com/VDR4Arch/vdr4arch/pull/269
			if ! cd "${BUILD_DIR}"; then
				exit 1
			fi
			curl -sL \
				'https://patch-diff.githubusercontent.com/raw/VDR4Arch/vdr4arch/pull/269.patch' \
				-o /tmp/pr269.patch

			"${PAC_DOWN[@]}" cxxtools
			"${PAC_DOWN[@]}" tntnet

			if patch -p2 -N --dry-run < /tmp/pr269.patch >/dev/null 2>&1; then
				patch -p2 -N < /tmp/pr269.patch
			fi
		fi

		if [[ -n "${LOCAL_PKGS[cxxtools]+x}" ]]; then
			build_local_pkg "${LOCAL_PKGS[cxxtools]}"
		else
			if ! cd "${BUILD_DIR}/cxxtools"; then
				exit 1
			fi
			"${PAC_BUILD[@]}"
		fi

		if [[ -n "${LOCAL_PKGS[tntnet]+x}" ]]; then
			build_local_pkg "${LOCAL_PKGS[tntnet]}"
		else
			if ! cd "${BUILD_DIR}/tntnet"; then
				exit 1
			fi
			"${PAC_BUILD[@]}"
		fi
	else
		skip_local_pkgs libva-headless ffmpeg-headless cxxtools tntnet
	fi

	build_remaining_local_pkgs
}

#######################################
# Builds VDR, plugins, and optional local overrides into /out-pkgs/vdr.
# Globals:
#   BUILD_DIR, LOCAL_PKGS, MINI_VERS, PAC_BUILD
#######################################
phase_build_vdr() {
	set_pkgdest /out-pkgs/vdr
	load_local_pkgs

	notify 'build VDR'
	install_or_build_pkg vdr
	rm -f /out-pkgs/vdr/vdr-examples-*.pkg.tar.zst
	install_or_build_batch vdrctl vdr-checkts

	notify 'build VDR plugins'
	install_or_build_batch --batchinstall \
		vdr-ddci2 \
		vdr-dvbapi \
		vdr-epgsearch \
		vdr-streamdev-server \
		vdr-vnsiserver

	notify 'build VDR plugin ciplus'
	if [[ -n "${LOCAL_PKGS[vdr-ciplus]+x}" ]]; then
		build_local_pkg "${LOCAL_PKGS[vdr-ciplus]}"
	else
		if ! cd "${BUILD_DIR}"; then
			exit 1
		fi
		rm -rf "${BUILD_DIR}/vdr-ciplus"
		git clone 'https://github.com/lmaresch/vdr-ciplus.git' vdr-ciplus
		sed -i 's/vdr-api=/vdr-api>=/g' vdr-ciplus/PKGBUILD
		cp /tmp/patches/addlib.patch "${BUILD_DIR}/vdr-ciplus"
		awk '1;/prepare()/{c=2}c&&!--c{
			print "  patch -p1 < ../../addlib.patch"
			print "  sed -i '\''s/subject = X509_get_subject_name(cert);/subject = const_cast<X509_NAME *>(X509_get_subject_name(cert));/'\'' cCiPlusCredentials.c"
		}' vdr-ciplus/PKGBUILD > tmp
		mv tmp vdr-ciplus/PKGBUILD
		chown -R builduser:users vdr-ciplus
		if ! cd vdr-ciplus; then
			exit 1
		fi
		"${PAC_BUILD[@]}"
	fi

	if [[ "${MINI_VERS}" != 'true' ]]; then
		notify 'build VDR plugin live'
		install_or_build_pkg vdr-live --mflags --skipinteg
	else
		skip_local_pkgs vdr-live
	fi

	build_remaining_local_pkgs
}

#######################################
# Installs base runtime packages, timezone, locale, users, and SMTP config.
# Globals:
#   LOCALE_LANG, TIMEZONE
#######################################
phase_runtime_base() {
	notify 'prepare pacman'
	sed -i 's|!usr/share/\*locales/en_??|!usr/share/\*locales/*|g' /etc/pacman.conf
	printf 'NoExtract = !usr/share/locale/*/LC_MESSAGES/vdr*\n' >> /etc/pacman.conf
	setup_pacman_keyring

	notify 'timezone and locale'
	pacman -S --noprogressbar --noconfirm glibc
	rm -f /etc/localtime
	ln -s "/usr/share/zoneinfo/${TIMEZONE}" /etc/localtime
	printf '%s\n' "${TIMEZONE}" > /etc/timezone
	sed -i '/^# /d' /etc/locale.gen
	sed -i '/^#$/d' /etc/locale.gen
	sed -i '/en_US.UTF-8/s/^# *//' /etc/locale.gen
	sed -i "/^#${LOCALE_LANG}/s/^# *//" /etc/locale.gen
	printf 'LANG=%s\n' "${LOCALE_LANG}" > /etc/locale.conf
	locale-gen

	notify 'bash tweaks'
	printf '\n[ -r /usr/local/bin/contenv2env ] && . /usr/local/bin/contenv2env\n' \
		>> /etc/bash.bashrc
	printf '\n[ -r /etc/bash.aliases ] && . /etc/bash.aliases\n' \
		>> /etc/bash.bashrc

	notify 'users & runtime base packages'
	useradd --system --no-create-home --shell /bin/false syslog
	useradd --system --no-create-home --shell /bin/false sysllog
	pacman -S --noconfirm --needed \
		base-devel \
		busybox \
		git \
		msmtp-mta \
		procps-ng \
		psmisc \
		shadow \
		sudo
	setup_builduser
	configure_makepkg

	notify 'SMTP client config'
	curl -sL -o /etc/msmtprc \
		'https://git.marlam.de/gitweb/?p=msmtp.git;a=blob_plain;f=doc/msmtprc-system.example'
	chown root:mail /etc/msmtprc
	chmod 640 /etc/msmtprc

	cleanup_pacman_tmp
}

#######################################
# Installs prebuilt dependency packages from /tmp/pkgs into the runtime image.
#######################################
phase_runtime_deps() {
	notify 'install built dependencies & tools'
	install_pkg_dir /tmp/pkgs
	configure_paru
	cleanup_pacman_tmp
}

#######################################
# Installs VDR packages, sets up runtime layout, defaults, and trims the image.
#######################################
phase_runtime_vdr() {
	notify 'install VDR & plugins'
	install_pkg_dir /tmp/pkgs
	usermod -a -G mail vdr

	notify 'folders and symlinks'
	mkdir -p \
		/srv/http \
		/vdr/channellogos \
		/vdr/log \
		/vdr/pkgbuild \
		/vdr/timeshift
	ln -s /etc/vdr /vdr/system
	ln -s /srv/vdr/video /vdr/recordings
	ln -s /usr/lib/vdr/bin/shutdown-wrapper /usr/bin/shutdown-wrapper
	ln -s /usr/lib/vdr/bin/vdr-recordingaction /usr/bin/vdr-recordingaction
	ln -s /var/cache/vdr /vdr/cache
	ln -s /var/cache/vdr/channels.m3u /srv/http/channels.m3u
	ln -s /var/cache/vdr/epg.xmltv /srv/http/epg.xmltv
	ln -s /var/cache/vdr/epgimages /srv/http/epgimages
	ln -s /var/lib/vdr /vdr/config
	ln -s /vdr/channellogos /srv/http/channellogos
	ln -s /vdr/channellogos /usr/share/vdr/channel-logos
	ln -s /vdr/pkgbuild /etc/PKGBUILD.d

	notify 'vdr config'
	local conf_pair conf_src conf_dst
	for conf_pair in \
		'/etc/vdr/conf.avail/50-ddci2.conf:/etc/vdr/conf.avail/10-ddci2.conf' \
		'/etc/vdr/conf.avail/50-dvbapi.conf:/etc/vdr/conf.avail/20-dvbapi.conf' \
		'/etc/vdr/conf.avail/50-ciplus.conf:/etc/vdr/conf.avail/30-ciplus.conf'; do
		conf_src="${conf_pair%%:*}"
		conf_dst="${conf_pair#*:}"
		if [[ -f "${conf_src}" ]]; then
			mv "${conf_src}" "${conf_dst}"
		fi
	done

	notify 'busybox crond'
	mkdir -p /var/spool/cron/crontabs
	touch /var/spool/cron/crontabs/root
	printf 'root\nvdr\n' >> /var/spool/cron/crontabs/cron.update
	chmod 600 /var/spool/cron/crontabs/*

	notify 'backup default files'
	mkdir -p /defaults/config /defaults/system
	cp -Ra --update=none /var/lib/vdr/* /defaults/config
	cp -Ra --update=none /etc/vdr/* /defaults/system

	notify 'mark essential packages'
	pacman -D --asexplicit \
		base-devel \
		git \
		procps-ng \
		psmisc \
		shadow \
		sudo \
		vdr
	if pacman -Qq paru-bin >/dev/null 2>&1; then
		pacman -D --asexplicit paru-bin
	elif pacman -Qq paru >/dev/null 2>&1; then
		pacman -D --asexplicit paru
	fi

	notify 'Versioning'
	printf 'VDR=%s\n' "$(pacman -Q vdr | cut -d ' ' -f 2 | xargs)" > /vdr/VERSION
	printf 'ARCH_%s\n' "$(grep -i version /etc/os-release)" >> /vdr/VERSION

	notify 'CleanUp'
	uninstall_unused \
		argon2 \
		base \
		cryptsetup \
		dbus \
		device-mapper \
		iproute2 \
		iptables \
		jack2 \
		kbd \
		kmod \
		libmnl \
		libnetfilter_conntrack \
		libnfnetlink \
		libnftnl \
		libnl \
		libpcap \
		pacman-contrib \
		pciutils \
		popt \
		systemd \
		systemd-sysvcompat
	cleanup_pacman_tmp
	find /etc -type f -name '*.pacnew' -delete
	find /etc -type f -name '*.pacsave' -delete

	notify 'install busybox'
	busybox --install -s
}

#######################################
# Applies default configs and finalizes ownership and permissions in the image.
#######################################
phase_runtime_finalize() {
	notify 'copy provided settings'
	cp -Rlf /defaults/config/* /var/lib/vdr
	cp -Rlf /defaults/system/* /etc/vdr

	notify 'change permissions'
	chown -R vdr:vdr \
		/defaults \
		/vdr
	chown -R sysllog:sysllog /vdr/log
	chmod 4754 \
		/usr/lib/vdr/bin/shutdown-wrapper \
		/usr/lib/vdr/bin/vdr-recordingaction
	local -a local_bins=(
		/usr/local/bin/channels2m3u
		/usr/local/bin/checkrec
		/usr/local/bin/contenv2env
		/usr/local/bin/epgdata2xmltv
		/usr/local/bin/healthy
		/usr/local/bin/naludumper
		/usr/local/bin/naludumper-cron
		/usr/local/bin/picon
		/usr/local/bin/vdr-channelids
		/usr/local/bin/w_scan_cpp
		/usr/local/bin/xmltv-cron
	)
	chmod 755 "${local_bins[@]}"
	chmod 600 /var/spool/cron/crontabs/*
	chown root:root "${local_bins[@]}"
	chown root:vdr /usr/lib/vdr/bin/shutdown-wrapper
	chown vdr:vdr /usr/lib/vdr/bin/vdr-recordingaction
}


# -----------------------------------------------------------------------------
# Execution
# -----------------------------------------------------------------------------

case "${1:-}" in
	s6)               phase_s6 ;;
	build-deps)       phase_build_deps ;;
	logos)            phase_logos ;;
	build-deps-pkgs)  phase_build_deps_pkgs ;;
	build-vdr)        phase_build_vdr ;;
	runtime-base)     phase_runtime_base ;;
	runtime-deps)     phase_runtime_deps ;;
	runtime-vdr)      phase_runtime_vdr ;;
	runtime-finalize) phase_runtime_finalize ;;
	*)
		printf 'Usage: %s {s6|build-deps|logos|build-deps-pkgs|build-vdr|runtime-base|runtime-deps|runtime-vdr|runtime-finalize}\n' "${0}" >&2
		exit 1
		;;
esac

notify 'all done'
printf '\e[32;1;2m>>> DONE! <<<\e[m\n'


# vim: ts=4 sw=4 noet:
# kate: space-indent off; indent-width 4; mixed-indent off;
