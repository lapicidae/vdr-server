#!/bin/bash

## exit when any command fails
set -e


## Ideally, change these variables via 'docker build-arg'
# e.g.: docker build --tag vdr-server --build-arg miniVers=true .
buildOptimize=${buildOptimize:-"true"}
maintainer=${maintainer:-"lapicidae <github.com/lapicidae>"}
miniVers=${miniVers:-"false"}   # build without ffmpeg & vdr-live
S6VER=${S6VER:-"none"}
LANG=${LANG:-"en_US.UTF-8"}
TZ=${TZ:-"Europe/London"}


## Do not change!
export LC_ALL="C"
pacinst="sudo -u builduser paru --failfast --nouseask --removemake --cleanafter --noconfirm --clonedir /var/cache/paru -S"
pacdown="sudo -u builduser paru --getpkgbuild --noprogressbar --clonedir /var/cache/paru"
pacbuild="sudo -u builduser makepkg --clean --install --noconfirm --noprogressbar --syncdeps"
buildDir="/var/cache/paru"


## colored notifications
_ntfy() {
    printf '\e[36;1;2m**** %-6s ****\e[m\n' "$@"
}


## error messages before exiting
trap 'printf "\n\e[35;1;2m%s\e[m\n" "KILLED!"; exit 130' INT
trap 'printf "\n\e[31;1;2m> %s\nCommand terminated with exit code %s.\e[m\n" "$BASH_COMMAND" "$?"' ERR


## uninstall only if there is no dependency
_uninst () {
    local input lengthArr uninstErr
    uninstErr=0

    input=$(printf '%s' "$*" | xargs -n1)
    mapfile -t inArr < <(printf '%b' "$input")
    lengthArr=${#inArr[@]}

    for ((i=0;;i++)); do    # infinite loop
        local pkg="${inArr[i%${#inArr[@]}]}"
        if LANG=C pacman -Qi "$pkg" 2> /dev/null | grep 'Required By' | cut -d ':' -f 2 | xargs | grep -qi 'none'; then
            uninstErr=0                             # reset uninstall error count to try again on all packets
            pacman -R --noconfirm "$pkg"
        else
            uninstErr=$((uninstErr+1))              # increase uninstall error count by 1
        fi

        if [ "$lengthArr" = "$uninstErr" ]; then    # stop loop if the number of uninstall errors is equal to the number of array elements
            break
        fi
    done
}

_setup_pacman_keyring() {
    pacman -Sy --noprogressbar --noconfirm archlinux-keyring
    pacman -Su --noprogressbar --noconfirm
}

_configure_makepkg() {
    sed -i 's/^OPTIONS=(\(.*\)debug\(.*\))/OPTIONS=(\1!debug\2)/' /etc/makepkg.conf
    if [ "$buildOptimize" = "true" ]; then
        # shellcheck disable=SC2016
        sed -i '/^#MAKEFLAGS=.*/a MAKEFLAGS="-j$(nproc)"' '/etc/makepkg.conf'
    fi
    sed -i "/^#PACKAGER=.*/a PACKAGER=\"$maintainer\"" '/etc/makepkg.conf'
}

_setup_builduser() {
    if ! id -u builduser >/dev/null 2>&1; then
        useradd --system --create-home --no-user-group --home-dir "$buildDir/.user" --shell /bin/false builduser
    fi
    printf 'root ALL=(ALL) ALL\nbuilduser ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers
    mkdir -p "$buildDir"
    chown builduser:users "$buildDir"
    chmod 775 "$buildDir"
    sudo -u builduser git config --global --add safe.directory '*'
}

_configure_paru() {
    if [ -f /etc/paru.conf ]; then
        sed -i "/^\[options\].*/a SkipReview" /etc/paru.conf
        sed -i "/^\[options\].*/a CloneDir = /var/cache/paru" /etc/paru.conf
        sed -i "/CleanAfter/s/^# *//" /etc/paru.conf
        sed -i "/RemoveMake/s/^# *//" /etc/paru.conf
    fi
}

_set_pkgdest() {
    local dest="$1"
    mkdir -p "$dest"
    chown -R builduser:users "$dest"
    if grep -q '^PKGDEST=' /etc/makepkg.conf; then
        sed -i "s|^PKGDEST=.*|PKGDEST=$dest|" /etc/makepkg.conf
    else
        sed -i "s|^#PKGDEST=.*|PKGDEST=$dest|" /etc/makepkg.conf
    fi
}

_cleanup_pacman_tmp() {
    local -a orphans=()
    mapfile -t orphans < <(pacman -Qtdq 2>/dev/null || true)
    if [ ${#orphans[@]} -gt 0 ]; then
        pacman --noconfirm -Rns "${orphans[@]}" || true
    fi
    rm -rf /var/cache/pacman/pkg/*
    yes | pacman -Scc
    find /tmp -mindepth 1 -maxdepth 1 ! -name 'install.sh' ! -name 'patches' ! -name 'pkgs' -exec rm -rf {} +
}

phase_s6() {
    _ntfy "s6-overlay ($S6VER)"
    pacman -Sy --noconfirm --noprogressbar --needed patch
    mkdir -p /s6-root
    tar -C /s6-root -Jxpf /tmp/s6-overlay-noarch.tar.xz
    tar -C /s6-root -Jxpf /tmp/s6-overlay-x86_64.tar.xz

    _ntfy "syslogd-overlay ($S6VER)"
    tar -C /s6-root -Jxpf /tmp/syslogd-overlay-noarch.tar.xz
    patch /s6-root/etc/s6-overlay/s6-rc.d/syslogd-log/run /tmp/patches/syslogd-log_run.patch

    # Move incorrectly placed files
    if [ -d /s6-root/etc/s6-overlay/s6-rc.d/user ]; then
        mkdir -p /s6-root/etc/s6-overlay/user-bundles.d/user/
        cp -a /s6-root/etc/s6-overlay/s6-rc.d/user/. /s6-root/etc/s6-overlay/user-bundles.d/user/ || true
        rm -rf /s6-root/etc/s6-overlay/s6-rc.d/user
    fi
    rm -rf /s6-root/etc/s6-overlay/s6-rc.d/user2
    find /s6-root -exec touch -h -d '@0' {} +
}

phase_build_deps() {
    _ntfy 'prepare pacman'
    _setup_pacman_keyring
    _configure_makepkg

    _ntfy 'install build packages'
    pacman -S --noconfirm --needed \
        base-devel \
        git \
        pacman-contrib \
        sudo

    _ntfy 'add builduser'
    _setup_builduser
    _set_pkgdest /out-pkgs/deps

    _ntfy 'install paru'
    cd "$buildDir" || exit 1
    git clone 'https://aur.archlinux.org/paru-bin.git' paru || {
        rm -rf "${buildDir}/paru"
        git clone 'https://aur.archlinux.org/paru.git' paru
    }
    chown -R builduser:users paru
    cd paru || exit 1
    $pacbuild
    _configure_paru
}

phase_logos() {
    _ntfy 'get png channellogos'
    mkdir -p /out-logos
    curl -s -L 'https://github.com/lapicidae/svg-channellogos/releases/expanded_assets/latest' | \
        grep -Po '(?<=href=")[^"]*(?=")' | \
        grep -e 'light.*square.*nolinks' | \
        sed 's/^/https:\/\/github.com/' | \
        xargs curl -s -L -o /out-logos/channellogos.tar.xz
    curl -s -L -o /out-logos/picon 'https://raw.githubusercontent.com/lapicidae/svg-channellogos/master/tools/picon'
    chmod 755 /out-logos/picon
    touch -d '@0' /out-logos/channellogos.tar.xz /out-logos/picon
}

phase_build_deps_pkgs() {
    _set_pkgdest /out-pkgs/deps

    _ntfy 'build dependencies & tools'
    $pacinst \
        libdvbcsa \
        naludump

    cd "$buildDir" || exit 1
    rm -rf "${buildDir}/ttf-vdrsymbols"
    git clone 'https://aur.archlinux.org/ttf-vdrsymbols.git' ttf-vdrsymbols
    sed -i 's|http://andreas.vdr-developer.org|https://web.archive.org/web/http://andreas.vdr-developer.org|g' ttf-vdrsymbols/PKGBUILD
    chown -R builduser:users ttf-vdrsymbols
    cd ttf-vdrsymbols || exit 1
    curl -L -A "Mozilla/5.0" --retry 5 --retry-delay 15 --retry-all-errors -O "https://web.archive.org/web/http://andreas.vdr-developer.org/fonts/download/vdrsymbols-ttf-20100612.tgz"
    $pacbuild --skipchecksums

    if [ "$miniVers" != 'true' ]; then
        $pacinst libva-headless
        $pacinst ffmpeg-headless --assume-installed ffmpeg --assume-installed libva

        # Update cxxtools (5.0) and tntnet (4.2) - #269
        # https://github.com/VDR4Arch/vdr4arch/pull/269
        cd "$buildDir" || exit 1
        curl -sL https://patch-diff.githubusercontent.com/raw/VDR4Arch/vdr4arch/pull/269.patch -o /tmp/pr269.patch

        $pacdown cxxtools
        $pacdown tntnet

        if patch -p2 -N --dry-run < /tmp/pr269.patch >/dev/null 2>&1; then
            patch -p2 -N < /tmp/pr269.patch
        fi

        cd "${buildDir}/cxxtools" || exit 1
        $pacbuild

        cd "${buildDir}/tntnet" || exit 1
        $pacbuild
    fi
}

phase_build_vdr() {
    _set_pkgdest /out-pkgs/vdr

    _ntfy 'build VDR'
    $pacinst vdr
    rm -f /out-pkgs/vdr/vdr-examples-*.pkg.tar.zst
    $pacinst vdrctl vdr-checkts

    _ntfy 'build VDR plugins'
    $pacinst --batchinstall \
        vdr-ddci2 \
        vdr-dvbapi \
        vdr-epgsearch \
        vdr-streamdev-server \
        vdr-vnsiserver

    _ntfy 'build VDR plugin ciplus'
    cd "$buildDir" || exit 1
    rm -rf "${buildDir}/vdr-ciplus"
    git clone 'https://github.com/lmaresch/vdr-ciplus.git' vdr-ciplus
    sed -i "s/vdr-api=/vdr-api>=/g" vdr-ciplus/PKGBUILD
    cp /tmp/patches/addlib.patch "$buildDir/vdr-ciplus"
    awk '1;/prepare()/{c=2}c&&!--c{
        print "  patch -p1 < ../../addlib.patch"
        print "  sed -i '\''s/subject = X509_get_subject_name(cert);/subject = const_cast<X509_NAME *>(X509_get_subject_name(cert));/'\'' cCiPlusCredentials.c"
    }' vdr-ciplus/PKGBUILD > tmp && mv tmp vdr-ciplus/PKGBUILD
    chown -R builduser:users vdr-ciplus
    cd vdr-ciplus || exit 1
    $pacbuild

    if [ "$miniVers" != 'true' ]; then
        _ntfy 'build VDR plugin live'
        $pacinst --mflags --skipinteg vdr-live
    fi
}

phase_runtime_base() {
    _ntfy 'prepare pacman'
    sed -i 's|!usr/share/\*locales/en_??|!usr/share/\*locales/*|g' /etc/pacman.conf
    printf 'NoExtract = !usr/share/locale/*/LC_MESSAGES/vdr*\n' >> /etc/pacman.conf
    _setup_pacman_keyring

    _ntfy 'timezone and locale'
    pacman -S --noprogressbar --noconfirm glibc
    rm -f /etc/localtime
    ln -s /usr/share/zoneinfo/"$TZ" /etc/localtime
    echo "$TZ" > /etc/timezone
    sed -i '/^# /d' /etc/locale.gen
    sed -i '/^#$/d' /etc/locale.gen
    sed -i '/en_US.UTF-8/s/^# *//' /etc/locale.gen
    sed -i "/^#$LANG/s/^# *//" /etc/locale.gen
    echo "LANG=$LANG" > /etc/locale.conf
    locale-gen

    _ntfy 'bash tweaks'
    echo -e '\n[ -r /usr/local/bin/contenv2env ] && . /usr/local/bin/contenv2env' >> /etc/bash.bashrc
    echo -e '\n[ -r /etc/bash.aliases ] && . /etc/bash.aliases' >> /etc/bash.bashrc

    _ntfy 'users & runtime base packages'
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
    _setup_builduser
    _configure_makepkg

    _ntfy 'SMTP client config'
    curl -sL -o /etc/msmtprc 'https://git.marlam.de/gitweb/?p=msmtp.git;a=blob_plain;f=doc/msmtprc-system.example'
    chown root:mail /etc/msmtprc
    chmod 640 /etc/msmtprc

    _cleanup_pacman_tmp
}

_install_pkg_dir() {
    local dir="$1"
    shopt -s nullglob
    local -a pkgs=("$dir"/*.pkg.tar.zst)
    shopt -u nullglob
    if [ ${#pkgs[@]} -gt 0 ]; then
        pacman -Syu --noprogressbar --noconfirm
        pacman -U --noconfirm --noprogressbar --needed "${pkgs[@]}"
    fi
}

phase_runtime_deps() {
    _ntfy 'install built dependencies & tools'
    _install_pkg_dir /tmp/pkgs
    _configure_paru
    _cleanup_pacman_tmp
}

phase_runtime_vdr() {
    _ntfy 'install VDR & plugins'
    _install_pkg_dir /tmp/pkgs
    usermod -a -G mail vdr

    _ntfy 'folders and symlinks'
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

    _ntfy 'vdr config'
    mv /etc/vdr/conf.avail/50-ddci2.conf /etc/vdr/conf.avail/10-ddci2.conf
    mv /etc/vdr/conf.avail/50-dvbapi.conf /etc/vdr/conf.avail/20-dvbapi.conf
    mv /etc/vdr/conf.avail/50-ciplus.conf /etc/vdr/conf.avail/30-ciplus.conf

    _ntfy 'busybox crond'
    mkdir -p /var/spool/cron/crontabs
    touch /var/spool/cron/crontabs/root
    echo -e 'root\nvdr' >> /var/spool/cron/crontabs/cron.update
    chmod 600 /var/spool/cron/crontabs/*

    _ntfy 'backup default files'
    mkdir -p /defaults/config /defaults/system
    cp -Ra --update=none /var/lib/vdr/* /defaults/config
    cp -Ra --update=none /etc/vdr/* /defaults/system

    _ntfy 'mark essential packages'
    pacman -D --asexplicit \
        base-devel \
        git \
        procps-ng \
        psmisc \
        shadow \
        sudo \
        vdr
    pacman -D --asexplicit paru-bin 2>/dev/null || pacman -D --asexplicit paru 2>/dev/null || true

    _ntfy 'Versioning'
    printf 'VDR=%s\n' "$(pacman -Q vdr | cut -d ' ' -f 2 | xargs)" > /vdr/VERSION
    printf 'ARCH_%s\n' "$(grep -i version /etc/os-release)" >> /vdr/VERSION

    _ntfy 'CleanUp'
    _uninst \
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
    _cleanup_pacman_tmp
    find /etc -type f -name "*.pacnew" -delete
    find /etc -type f -name "*.pacsave" -delete

    _ntfy 'install busybox'
    busybox --install -s
}

phase_runtime_finalize() {
    _ntfy 'copy provided settings'
    cp -Rlf /defaults/config/* /var/lib/vdr
    cp -Rlf /defaults/system/* /etc/vdr

    _ntfy 'change permissions'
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
        printf 'Usage: %s {s6|build-deps|logos|build-deps-pkgs|build-vdr|runtime-base|runtime-deps|runtime-vdr|runtime-finalize}\n' "$0" >&2
        exit 1
        ;;
esac

_ntfy 'all done'
printf '\e[32;1;2m>>> DONE! <<<\e[m\n'


# vim: ts=4 sw=4 et:
# kate: space-indent on; indent-width 4; mixed-indent off;
