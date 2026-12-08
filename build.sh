#!/bin/bash

imageTag=${imageTag:-"vdr-server"}
miniVers=${miniVers:-"false"}

vdrVersion="$(curl -s 'https://aur.archlinux.org/cgit/aur.git/plain/PKGBUILD?h=vdr' | grep -i '^pkgver' | cut -d = -f 2 | tr -d '\r\n')"
if [[ -z "${vdrVersion}" ]]; then
    vdrVersion="$(curl -s 'https://raw.githubusercontent.com/archlinux/aur/vdr/PKGBUILD' | grep -i '^pkgver' | cut -d = -f 2 | tr -d '\r\n')"
fi
dateTime="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
vdrRevision="$(git ls-remote -t 'git://git.tvdr.de/vdr.git' "${vdrVersion}" | head -n1 | cut -f1 | tr -d '\r\n')"
baseDigest="$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' archlinux:latest | tr -d '\r\n')"
vdr4archRevision="$(git ls-remote 'https://github.com/VDR4Arch/vdr4arch.git' HEAD | cut -f1 | tr -d '\r\n')"
ciplusRevision="$(git ls-remote 'https://github.com/lmaresch/vdr-ciplus.git' HEAD | cut -f1 | tr -d '\r\n')"
channellogosTags="$(git ls-remote --tags --sort=-version:refname --refs 'https://github.com/lapicidae/svg-channellogos.git')"
IFS=$'\t' read -r channellogosRevision _ <<< "$channellogosTags"

docker build \
    "$@" \
    --tag "${imageTag}" \
    --build-arg miniVers="${miniVers}" \
    --build-arg baseDigest="${baseDigest}" \
    --build-arg dateTime="${dateTime}" \
    --build-arg vdrRevision="${vdrRevision}" \
    --build-arg vdrVersion="${vdrVersion}" \
    --build-arg vdr4archRevision="${vdr4archRevision}" \
    --build-arg ciplusRevision="${ciplusRevision}" \
    --build-arg channellogosRevision="${channellogosRevision}" \
    .
