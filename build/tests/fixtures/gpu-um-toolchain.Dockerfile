# syntax=docker/dockerfile:1.7

# This is the exact target-build base used by the image recipe's gpu-um-build
# stage.  Keep the digest in this candidate recipe: the target rootfs is
# Bookworm/glibc 2.36, and the candidate must be linked against that same ABI.
ARG PF_BOOKWORM_BUILD=10.0.32.86:5555/pocketforge/build:10.3-2021.07-bookworm-rust-1.88.0-r4@sha256:b4616c62629d24f2ccf72935ab9db2303457954a756d59c929121e873d23390e

# This digest resolves Ubuntu 24.04 for the builder's native architecture.  Do
# not add --platform=linux/arm64: every program executed by this recipe is x86_64.
FROM ubuntu:24.04@sha256:d78ab76437b1afc5f01e223d6bf0172763f404bb166441328845adbef44518cb AS toolchain

# When APT_PROXY_URL is provided (CI passes the NAS apt-cacher-ng), route apt
# through it before the first apt-get of this stage: the detect helper is
# baked with the URL via sed and registered as apt's Proxy-Auto-Detect, and
# the drop-in bounds hung transfers (Timeout/Retries) so a stalled fetch
# through the proxy fails or retries within minutes instead of hanging until
# the job timeout. It is removed at the end of this stage so no final image
# carries proxy config.
ARG APT_PROXY_URL=
COPY docker/apt-proxy-detect.sh /usr/local/bin/apt-proxy-detect
RUN if [ -n "${APT_PROXY_URL}" ]; then \
      sed -i "s|@APT_PROXY_URL@|${APT_PROXY_URL}|" /usr/local/bin/apt-proxy-detect \
      && printf '%s\n' \
           'Acquire::http::Proxy-Auto-Detect "/usr/local/bin/apt-proxy-detect";' \
           'Acquire::http::Timeout "30";' \
           'Acquire::https::Timeout "30";' \
           'Acquire::Retries "3";' \
         >/etc/apt/apt.conf.d/01pf-proxy; \
    fi

COPY scripts/install-mesa-buildenv.sh /usr/local/src/install-mesa-buildenv.sh
COPY scripts/keys/apt.llvm.org-snapshot.gpg.key /usr/local/src/keys/
# No apt snapshot: snapshot.ubuntu.com answers 401 for /ubuntu-ports/ (Ubuntu
# Pro only, 2026-09-21), so a snapshot can pin only the amd64 half and the
# reconciled amd64 libc6 (8.6) then mismatches the live arm64 libc6 (8.9):
# "held broken packages" on every Multi-Arch: same arm64 package. Both halves
# are installed live, as the 2026-09-17 toolchain that reproduced r461 was
# (/toolchain-packages.txt is the record of what each build actually used).
ENV MESA_UBUNTU_SNAPSHOT=none
# Only the EXIT trap that deletes the downloaded LLVM key is dropped. The old
# blanket '/rm -f/d' also hollowed out the reconcile block whose sole body is
# `rm -f /etc/apt/preferences.d/50mesa-snapshot`, leaving `if ...; then fi`:
# a bash syntax error at parse time (masked while the toolchain layer was cached).
RUN sed -i '/^trap .rm -f -- /d' /usr/local/src/install-mesa-buildenv.sh \
    && /usr/local/src/install-mesa-buildenv.sh \
    && sed -i '/^Types:/a Architectures: amd64' /etc/apt/sources.list.d/ubuntu.sources \
    && sed -i 's/^deb \[/deb [arch=amd64 /' /etc/apt/sources.list.d/llvm-20.list \
    # ports.ubuntu.com has no apt snapshot service ("E: Snapshots not supported for
    # http://ports.ubuntu.com/ubuntu-ports/ noble", cold rebuild 2026-09-21); the
    # arm64 stanza says 'Snapshot: no' explicitly so it stays usable even when a
    # caller re-enables APT::Snapshot for the amd64 half (with the option set
    # globally, apt fetches a stanza that omits the field but does not use its
    # lists; verified in a plain container, 2026-09-21).
    && printf '%s\n' \
       'Types: deb' \
       'URIs: http://ports.ubuntu.com/ubuntu-ports' \
       'Suites: noble noble-updates noble-backports noble-security' \
       'Components: main universe restricted multiverse' \
       'Architectures: arm64' \
       'Snapshot: no' \
       'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg' \
       >/etc/apt/sources.list.d/ubuntu-arm64.sources \
    && dpkg --add-architecture arm64 \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
       binutils-aarch64-linux-gnu \
       bison \
       flex \
       g++-aarch64-linux-gnu \
       gcc-aarch64-linux-gnu \
       libc6-dev:arm64 \
       libdrm-dev:arm64 \
       libexpat1-dev:arm64 \
    && dpkg-query -W > /toolchain-packages.txt

# All apt work of this stage is done: drop the proxy config and helper so no
# final image carries proxy configuration.
RUN rm -f /etc/apt/apt.conf.d/01pf-proxy /usr/local/bin/apt-proxy-detect

COPY docker/pkg-config/ /usr/local/bin/
COPY docker/meson/ /usr/local/share/mesa-cross/
RUN chmod 0755 /usr/local/bin/aarch64-linux-gnu-pkg-config \
                  /usr/local/bin/x86_64-linux-gnu-pkg-config

ENV CCACHE_DIR=/root/.cache/ccache \
    CCACHE_MAXSIZE=20G \
    CCACHE_COMPILERCHECK=content \
    LLVM_CONFIG=llvm-config-20

FROM toolchain AS source
ARG MESA_GIT_COMMIT
ARG SOURCE_DATE_EPOCH
COPY source/ /src/
RUN test -n "${MESA_GIT_COMMIT}" \
    && test -n "${SOURCE_DATE_EPOCH}" \
    && printf '%s\n' "${MESA_GIT_COMMIT}" >/mesa-source-commit

# Build the two generator executables for the build machine from the exact same
# Mesa tree as the target ICD. This keeps target LLVM/CLC libraries out of the
# aarch64 link while avoiding unversioned host precompilers.
FROM source AS native-precompilers
WORKDIR /src
ARG MESA_GIT_COMMIT
ARG SOURCE_DATE_EPOCH
ENV MESA_GIT_SHA1_OVERRIDE=${MESA_GIT_COMMIT}
RUN --mount=type=cache,id=ge8300-mesa-cross-ccache,target=/root/.cache/ccache,sharing=locked \
    SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" meson setup build-native \
      --native-file /usr/local/share/mesa-cross/ge8300-native.ini \
      --wrap-mode=nodownload --prefix=/opt/mesa-native \
      -Dvulkan-drivers=imagination -Dimagination-srv=false -Dllvm=enabled \
      -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true \
      -Dinstall-mesa-clc=true -Dgallium-drivers=[] -Dplatforms=[] \
      -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dshader-cache=disabled \
      -Dxmlconfig=disabled -Dzlib=disabled -Dzstd=disabled -Dvideo-codecs=[] \
    && SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" ninja -C build-native \
       src/compiler/clc/mesa_clc src/compiler/spirv/vtn_bindgen2 \
       src/imagination/pco/uscgen/pco_clc \
    && install -d /opt/mesa-native/bin \
    && install "$(find build-native -type f -name mesa_clc -perm /111 -print -quit)" /opt/mesa-native/bin/mesa_clc \
    && install "$(find build-native -type f -name pco_clc -perm /111 -print -quit)" /opt/mesa-native/bin/pco_clc \
    && install "$(find build-native -type f -name vtn_bindgen2 -perm /111 -print -quit)" /opt/mesa-native/bin/vtn_bindgen2 \
    && file /opt/mesa-native/bin/mesa_clc /opt/mesa-native/bin/pco_clc \
            /opt/mesa-native/bin/vtn_bindgen2 \
       | grep -c 'x86-64' | grep -qx 3 \
    # The target stage is Bookworm.  Bundle only the native generator closure
    # from Noble, then invoke it with Noble's loader explicitly; no target DSO
    # can be linked from this stage.
    && mkdir -p /opt/mesa-native/noble-root \
    && pending=/tmp/mesa-native-elf-pending \
    && seen=/tmp/mesa-native-elf-seen \
    && find /opt/mesa-native/bin -type f -perm /111 -print >"${pending}" \
    && : >"${seen}" \
    && while [ -s "${pending}" ]; do \
         elf="$(sed -n '1p' "${pending}")"; \
         sed -i '1d' "${pending}"; \
         grep -Fxq "${elf}" "${seen}" && continue; \
         printf '%s\n' "${elf}" >>"${seen}"; \
         ldd "${elf}" | awk 'index($0, "=>") { print $3 } $1 ~ "^/" { print $1 }' | \
           while read -r dependency; do \
             [ -f "${dependency}" ] || { echo "FATAL native_runtime_missing=${dependency}"; exit 1; }; \
             destination="/opt/mesa-native/noble-root${dependency}"; \
             if [ ! -e "${destination}" ]; then \
               install -D -m 0755 "$(readlink -f "${dependency}")" "${destination}"; \
               printf '%s\n' "${destination}" >>"${pending}"; \
             fi; \
           done; \
       done \
    && find /opt/mesa-native/noble-root -type f -print0 | sort -z | xargs -0 sha256sum \
       >/opt/mesa-native/noble-runtime-sha256.txt

FROM ${PF_BOOKWORM_BUILD} AS build
WORKDIR /src
ARG SOURCE_DATE_EPOCH
COPY --from=source /src /src
COPY --from=source /mesa-source-commit /mesa-source-commit
COPY --from=toolchain /usr/local/bin/aarch64-linux-gnu-pkg-config /usr/local/bin/aarch64-linux-gnu-pkg-config
COPY --from=toolchain /usr/local/bin/x86_64-linux-gnu-pkg-config /usr/local/bin/x86_64-linux-gnu-pkg-config
COPY --from=toolchain /usr/local/share/mesa-cross/ /usr/local/share/mesa-cross/
COPY --from=native-precompilers /opt/mesa-native /opt/mesa-native
COPY --from=native-precompilers /usr/lib/llvm-20/lib/clang /usr/lib/llvm-20/lib/clang
COPY build-tools/ge8300-loader-probe.c /src/ge8300-loader-probe.c
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       ccache gcc-aarch64-linux-gnu g++-aarch64-linux-gnu libc6-dev:arm64 \
       libdrm-dev:arm64 libexpat1-dev:arm64 libgbm-dev:arm64 libglvnd-dev:arm64 \
       libvulkan-dev:arm64 libwayland-dev:arm64 libwayland-egl-backend-dev:arm64 \
       libx11-dev:arm64 libx11-xcb-dev:arm64 libxext-dev:arm64 libxrandr-dev:arm64 \
       libxcb-dri3-dev:arm64 libxcb-glx0-dev:arm64 libxcb-present-dev:arm64 \
       libxxf86vm-dev:arm64 x11proto-dev:arm64 libxcb-randr0-dev:arm64 \
       libxcb-shm0-dev:arm64 libxcb-sync-dev:arm64 libxcb-xfixes0-dev:arm64 \
       libxcb1-dev:arm64 libxshmfence-dev:arm64 libzstd-dev:arm64 \
       python3-mako python3-packaging python3-pip python3-ply qemu-user-static \
       python3-yaml \
       wayland-protocols/bookworm-backports \
    && PIP_ROOT_USER_ACTION=ignore python3 -m pip install --break-system-packages \
       'meson==1.7.2' 'ninja==1.11.1.4' \
    && chmod 0755 /usr/local/bin/aarch64-linux-gnu-pkg-config \
                  /usr/local/bin/x86_64-linux-gnu-pkg-config \
    && dpkg-query -W > /toolchain-packages.txt \
    && cp /etc/pocketforge-apt-snapshot-date /bookworm-apt-snapshot-date \
    && printf 'libc6-dev=%s\ngcc=%s\n' \
       "$(dpkg-query -W -f='${Version}' libc6-dev:arm64)" \
       "$(aarch64-linux-gnu-gcc -dumpfullversion)" \
       > /bookworm-target-toolchain.txt
RUN set -eux; \
    sed -i 's|^export PKG_CONFIG_LIBDIR=.*|export PKG_CONFIG_LIBDIR=/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig|' \
      /usr/local/bin/aarch64-linux-gnu-pkg-config; \
    set +e; \
    aarch64-linux-gnu-gcc -Wl,--version >/tmp/gpu-um-linker-version.txt 2>&1; \
    linker_rc=$?; \
    set -e; \
    if test "${linker_rc}" -ne 0; then \
      cat /tmp/gpu-um-linker-version.txt; \
      echo 'FATAL gpu_um_toolchain_probe=linker-version'; \
      exit 1; \
    fi; \
    printf '%s\n' 'int main(void) { return 0; }' >/tmp/gpu-um-toolchain-probe.c; \
    aarch64-linux-gnu-gcc /tmp/gpu-um-toolchain-probe.c -o /tmp/gpu-um-toolchain-probe; \
    readelf -h /tmp/gpu-um-toolchain-probe | grep -Eq 'Machine:[[:space:]]+AArch64'; \
    echo 'gpu_um_toolchain_probe=ok distro=debian-bookworm'; \
    install -d /instroot/usr/local/bin; \
    aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror \
      /src/ge8300-loader-probe.c -ldl -o /instroot/usr/local/bin/ge8300-loader-probe; \
    readelf -h /instroot/usr/local/bin/ge8300-loader-probe | grep -Eq 'Machine:[[:space:]]+AArch64'; \
    chmod 0755 /instroot/usr/local/bin/ge8300-loader-probe
ENV PATH=/opt/mesa-native/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
RUN set -eu \
    && noble_loader="$(find /opt/mesa-native/noble-root -type f -name 'ld-linux-x86-64.so.2' -print -quit)" \
    && test -n "${noble_loader}" \
    && noble_library_path="$(find /opt/mesa-native/noble-root -type f -name '*.so*' -printf '%h\n' | sort -u | paste -sd: -)" \
    && for tool in mesa_clc pco_clc vtn_bindgen2; do \
         mv "/opt/mesa-native/bin/${tool}" "/opt/mesa-native/bin/${tool}.noble"; \
         printf '#!/bin/sh\nexec %s --library-path %s %s "$@"\n' \
           "${noble_loader}" "${noble_library_path}" "/opt/mesa-native/bin/${tool}.noble" \
           > "/opt/mesa-native/bin/${tool}"; \
         chmod 0755 "/opt/mesa-native/bin/${tool}"; \
         set +e; \
         "/opt/mesa-native/bin/${tool}" --help >/dev/null 2>&1; \
         tool_rc="$?"; \
         set -e; \
         test "${tool_rc}" -ne 127 || { echo "FATAL native_runtime_unusable=${tool}"; exit 1; }; \
       done
RUN --mount=type=cache,id=ge8300-mesa-cross-ccache,target=/root/.cache/ccache,sharing=locked \
    set -eu \
    && start="$(date +%s)" \
    && for pass in 1 2; do \
      build_dir=build-cross; \
      SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" meson setup "${build_dir}" \
        --cross-file /usr/local/share/mesa-cross/ge8300-aarch64.ini \
        --native-file /usr/local/share/mesa-cross/ge8300-native.ini \
        --wrap-mode=nodownload \
        -Dvulkan-drivers=imagination -Dimagination-srv=false -Dllvm=disabled \
        -Dmesa-clc=system \
        -Dprecomp-compiler=system -Dgallium-drivers=zink -Dgles2=enabled -Dplatforms=[] \
        -Dglx=disabled -Degl=enabled -Dgbm=enabled -Dglvnd=disabled -Dshader-cache=disabled \
        -Dxmlconfig=enabled -Dzlib=disabled -Dzstd=disabled -Dvideo-codecs=[] \
        -Dunversion-libgallium=true; \
      grep -q 'Build machine cpu family: x86_64' "${build_dir}/meson-logs/meson-log.txt"; \
      grep -q 'Host machine cpu family: aarch64' "${build_dir}/meson-logs/meson-log.txt"; \
      SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" ninja -C "${build_dir}"; \
      so=src/imagination/vulkan/libvulkan_powervr_mesa.so; \
      probe=src/imagination/pf_tools/pf-pvr-texcomp-probe; \
      if test "${pass}" = 1; then \
        DESTDIR=/instroot-first SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" \
          meson install -C "${build_dir}" --no-rebuild --skip-subprojects; \
        cp "${build_dir}/${so}" /first-cross-build.so; \
        cp "${build_dir}/${probe}" /first-cross-probe; \
        cp /instroot-first/usr/local/lib/libgallium_dri.so \
          /first-installed-gallium.so; \
        cp /instroot-first/usr/local/lib/libvulkan_powervr_mesa.so \
          /first-installed-vulkan.so; \
        cp /instroot-first/usr/local/bin/pf-pvr-texcomp-probe /first-installed-probe; \
        find "${build_dir}" -depth -delete; \
      else \
        DESTDIR=/instroot SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH}" \
          meson install -C "${build_dir}" --no-rebuild --skip-subprojects; \
      fi; \
    done \
    && so=src/imagination/vulkan/libvulkan_powervr_mesa.so \
    && probe=src/imagination/pf_tools/pf-pvr-texcomp-probe \
    && readelf -h "build-cross/${so}" | grep -Eq 'Machine:[[:space:]]+AArch64' \
    && cmp /first-cross-build.so "build-cross/${so}" \
    && sha256sum /first-cross-build.so "build-cross/${so}" >/src/cross-build-sha256.txt \
    && cmp /first-installed-vulkan.so \
         /instroot/usr/local/lib/libvulkan_powervr_mesa.so \
    && cmp /first-installed-gallium.so \
         /instroot/usr/local/lib/libgallium_dri.so \
    && sha256sum /first-installed-vulkan.so \
         /instroot/usr/local/lib/libvulkan_powervr_mesa.so \
         /first-installed-gallium.so \
         /instroot/usr/local/lib/libgallium_dri.so \
         >/src/installed-cross-build-sha256.txt \
    && readelf -h "build-cross/${probe}" | grep -Eq 'Machine:[[:space:]]+AArch64' \
    && cmp /first-cross-probe "build-cross/${probe}" \
    && readelf -h /instroot/usr/local/bin/pf-pvr-texcomp-probe | grep -Eq 'Machine:[[:space:]]+AArch64' \
    && cmp /first-installed-probe /instroot/usr/local/bin/pf-pvr-texcomp-probe \
    && sha256sum /first-installed-probe /instroot/usr/local/bin/pf-pvr-texcomp-probe \
         >/src/probe-cross-build-sha256.txt \
    && elapsed="$(( $(date +%s) - start ))" \
    && printf 'two_builds_elapsed_seconds=%s\n' "${elapsed}" >/src/cross-build-time.txt \
    && test -x /instroot/usr/local/bin/pf-pvr-texcomp-probe

FROM scratch AS artifact
COPY --from=build /mesa-source-commit /mesa-source-commit
COPY --from=build /toolchain-packages.txt /toolchain-packages.txt
COPY --from=build /bookworm-apt-snapshot-date /bookworm-apt-snapshot-date
COPY --from=build /bookworm-target-toolchain.txt /bookworm-target-toolchain.txt
COPY --from=build /opt/mesa-native/noble-runtime-sha256.txt /noble-runtime-sha256.txt
COPY --from=build /src/cross-build-sha256.txt /cross-build-sha256.txt
COPY --from=build /src/installed-cross-build-sha256.txt /installed-cross-build-sha256.txt
COPY --from=build /src/probe-cross-build-sha256.txt /probe-cross-build-sha256.txt
COPY --from=build /src/cross-build-time.txt /cross-build-time.txt
COPY --from=build /src/build-cross/src/imagination/vulkan/libvulkan_powervr_mesa.so /libvulkan_powervr_mesa.so
COPY --from=build /instroot/usr/local /
