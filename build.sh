#!/bin/bash
# shellcheck shell=bash

set -eo pipefail


# -----------------------------------------------------------------------------
# Global Constants
# -----------------------------------------------------------------------------

readonly IMAGE_TAG="${imageTag:-vdr-server}"
readonly MINI_VERS="${miniVers:-false}"


# -----------------------------------------------------------------------------
# Execution
# -----------------------------------------------------------------------------

vdr_version=""
for candidate in build/pkgbuilds/vdr/vdr/PKGBUILD build/pkgbuilds/vdr/[0-9]*-vdr/PKGBUILD; do
	if [[ -f "${candidate}" ]]; then
		vdr_version="$(awk -F= 'tolower($1) == "pkgver" {
			gsub(/["'\''[:space:]]/, "", $2); print $2; exit
		}' "${candidate}")"
		break
	fi
done

if [[ -z "${vdr_version}" ]]; then
	vdr_pkgbuild="$(curl -s \
		'https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h=vdr')"
	vdr_version="$(awk -F= 'tolower($1) == "pkgver" {
		gsub(/["'\''[:space:]]/, "", $2); print $2; exit
	}' <<< "${vdr_pkgbuild}")"
fi
if [[ -z "${vdr_version}" ]]; then
	vdr_pkgbuild="$(curl -s \
		'https://raw.githubusercontent.com/archlinux/aur/vdr/PKGBUILD')"
	vdr_version="$(awk -F= 'tolower($1) == "pkgver" {
		gsub(/["'\''[:space:]]/, "", $2); print $2; exit
	}' <<< "${vdr_pkgbuild}")"
fi

date_time="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
base_digest="$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' archlinux:latest | tr -d '\r\n')"

vdr_revision=""
vdr_tags="$(git ls-remote -t 'git://git.tvdr.de/vdr.git' "${vdr_version}")"
if [[ -n "${vdr_tags}" ]]; then
	IFS=$'\t' read -r vdr_revision _ <<< "${vdr_tags}"
fi

vdr4arch_revision=""
vdr4arch_head="$(git ls-remote 'https://github.com/VDR4Arch/vdr4arch.git' HEAD)"
if [[ -n "${vdr4arch_head}" ]]; then
	IFS=$'\t' read -r vdr4arch_revision _ <<< "${vdr4arch_head}"
fi

ciplus_revision=""
ciplus_head="$(git ls-remote 'https://github.com/ciminus/vdr-plugin-ciplus.git' HEAD)"
if [[ -n "${ciplus_head}" ]]; then
	IFS=$'\t' read -r ciplus_revision _ <<< "${ciplus_head}"
fi

channellogos_revision=""
channellogos_tags="$(git ls-remote --tags --sort=-version:refname --refs \
	'https://github.com/lapicidae/svg-channellogos.git')"
if [[ -n "${channellogos_tags}" ]]; then
	IFS=$'\t' read -r channellogos_revision _ <<< "${channellogos_tags}"
fi

docker build \
	"$@" \
	--tag "${IMAGE_TAG}" \
	--build-arg miniVers="${MINI_VERS}" \
	--build-arg baseDigest="${base_digest}" \
	--build-arg dateTime="${date_time}" \
	--build-arg vdrRevision="${vdr_revision}" \
	--build-arg vdrVersion="${vdr_version}" \
	--build-arg vdr4archRevision="${vdr4arch_revision}" \
	--build-arg ciplusRevision="${ciplus_revision}" \
	--build-arg channellogosRevision="${channellogos_revision}" \
	.


# vim: ts=4 sw=4 noet:
# kate: space-indent off; indent-width 4; mixed-indent off;
