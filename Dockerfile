# --- Stage 1: s6-overlay & syslogd-overlay ---
FROM archlinux:latest AS s6

ARG S6VER=3.2.3.2

ADD https://github.com/just-containers/s6-overlay/releases/download/v$S6VER/s6-overlay-noarch.tar.xz /tmp/
ADD https://github.com/just-containers/s6-overlay/releases/download/v$S6VER/s6-overlay-x86_64.tar.xz /tmp/
ADD https://github.com/just-containers/s6-overlay/releases/download/v$S6VER/syslogd-overlay-noarch.tar.xz /tmp/

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    --mount=type=bind,source=build/tmp,target=/tmp/patches \
    /usr/bin/bash /tmp/install.sh s6

# --- Stage 2: offline web UI vendor assets ---
FROM archlinux:latest AS web-assets

ARG UIKIT_VER=3.25.33
ARG HLS_VER=1.7.5
ARG MPEGTS_VER=1.8.2

ADD https://cdn.jsdelivr.net/npm/uikit@$UIKIT_VER/dist/css/uikit.min.css /web-assets/css/uikit.min.css
ADD https://cdn.jsdelivr.net/npm/uikit@$UIKIT_VER/dist/js/uikit.min.js /web-assets/js/uikit.min.js
ADD https://cdn.jsdelivr.net/npm/uikit@$UIKIT_VER/dist/js/uikit-icons.min.js /web-assets/js/uikit-icons.min.js
ADD https://cdn.jsdelivr.net/npm/hls.js@$HLS_VER/dist/hls.min.js /web-assets/js/hls.min.js
ADD https://cdn.jsdelivr.net/npm/mpegts.js@$MPEGTS_VER/dist/mpegts.min.js /web-assets/js/mpegts.min.js

RUN chmod -R u=rwX,go=rX /web-assets && find /web-assets -exec touch -h -d '@0' {} +

# --- Stage 3: build AUR packages, VDR & channellogos ---
FROM archlinux:latest AS builder

ARG buildOptimize="true" \
    maintainer="lapicidae <github.com/lapicidae>" \
    miniVers="false"

ENV PATH="$PATH:/usr/bin/site_perl:/usr/bin/vendor_perl:/usr/bin/core_perl"

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    /usr/bin/bash /tmp/install.sh build-deps

ARG channellogosRevision

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    /usr/bin/bash /tmp/install.sh logos

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    --mount=type=bind,source=build/pkgbuilds/deps,target=/tmp/pkgbuilds \
    /usr/bin/bash /tmp/install.sh build-deps-pkgs

ARG ciplusRevision \
    vdr4archRevision

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    --mount=type=bind,source=build/tmp,target=/tmp/patches \
    --mount=type=bind,source=build/pkgbuilds/vdr,target=/tmp/pkgbuilds \
    /usr/bin/bash /tmp/install.sh build-vdr

# --- Stage 4: minimal runtime image ---
FROM archlinux:latest

ARG buildOptimize="true" \
    LANGUAGE="en_US:en_GB:en" \
    maintainer="lapicidae <github.com/lapicidae>" \
    miniVers="false" \
    LANG="en_US.UTF-8" \
    TZ="Europe/London"

ENV PATH="$PATH:/command:/usr/bin/site_perl:/usr/bin/vendor_perl:/usr/bin/core_perl"
ENV LANG="${LANG}" \
    TZ="${TZ}" \
    DISABLE_WEBINTERFACE="${miniVers}" \
    S6_VERBOSITY="1"

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    /usr/bin/bash /tmp/install.sh runtime-base

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    --mount=type=bind,from=builder,source=/out-pkgs/deps,target=/tmp/pkgs \
    /usr/bin/bash /tmp/install.sh runtime-deps

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    --mount=type=bind,from=builder,source=/out-pkgs/vdr,target=/tmp/pkgs \
    /usr/bin/bash /tmp/install.sh runtime-vdr

COPY --from=s6 /s6-root/ /
COPY --from=web-assets /web-assets/ /srv/http/
COPY --from=builder --chown=vdr:vdr /out-logos/channellogos.tar.xz /defaults/
COPY --from=builder --chmod=755 /out-logos/picon /usr/local/bin/picon
COPY build/base/ /

RUN --mount=type=bind,source=build/install.sh,target=/tmp/install.sh \
    /usr/bin/bash /tmp/install.sh runtime-finalize

WORKDIR /vdr

HEALTHCHECK --interval=5m --start-period=10s \
  CMD /usr/local/bin/healthy

ARG authors="A. Hemmerle <github.com/lapicidae>" \
    baseDigest \
    channellogosRevision \
    ciplusRevision \
    dateTime \
    vdr4archRevision \
    vdrRevision \
    vdrVersion

LABEL org.opencontainers.image.authors="${authors}" \
      org.opencontainers.image.base.digest="${baseDigest}" \
      org.opencontainers.image.base.name="docker.io/library/archlinux:latest" \
      org.opencontainers.image.created="${dateTime}" \
      org.opencontainers.image.description="Video Disc Recorder (VDR) for playback and recording of television programmes" \
      org.opencontainers.image.documentation="https://github.com/lapicidae/vdr-server/blob/master/README.md" \
      org.opencontainers.image.licenses="GPL-2.0-or-later AND GPL-3.0-only AND GPL-3.0-or-later" \
      org.opencontainers.image.revision="${vdrRevision}" \
      org.opencontainers.image.source="https://github.com/lapicidae/vdr-server" \
      org.opencontainers.image.title="VDR Server" \
      org.opencontainers.image.url="https://github.com/lapicidae/vdr-server" \
      org.opencontainers.image.vendor="lapicidae" \
      org.opencontainers.image.version="${vdrVersion}" \
      io.github.lapicidae.channellogos.revision="${channellogosRevision}" \
      io.github.lapicidae.plugin.ciplus.revision="${ciplusRevision}" \
      io.github.lapicidae.vdr4arch.revision="${vdr4archRevision}"

EXPOSE 3000 8008 34890

VOLUME ["/vdr/cache", "/vdr/config", "/vdr/recordings", "/vdr/system"]

ENTRYPOINT ["/init"]
