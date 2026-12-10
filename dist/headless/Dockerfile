# The headless browser-server release bundle (docs/release.md). Run through
# dist/headless/build.sh, whose build context is a clean clone of one commit:
# the commit stamp build.zig embeds comes from that clone's .git.

FROM ubuntu:24.04@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391

# libcurl4-openssl-dev: vendor/web_untrusted.c compiles against curl's
# headers and dlopens libcurl.so.4 at run time.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils bzip2 tar git binutils pkg-config ncurses-bin \
        libfribidi-dev libcurl4-openssl-dev libc6-dev \
 && rm -rf /var/lib/apt/lists/*

ARG ZIG_VERSION=0.16.0
ARG ZIG_SHA256=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00
RUN curl -fsSL -o /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/zig-x86_64-linux-${ZIG_VERSION}.tar.xz" \
 && echo "${ZIG_SHA256}  /tmp/zig.tar.xz" | sha256sum -c - \
 && mkdir -p /opt/zig && tar -xJf /tmp/zig.tar.xz -C /opt/zig --strip-components=1 && rm /tmp/zig.tar.xz
ENV PATH=/opt/zig:$PATH HOME=/root
SHELL ["/bin/bash", "-euo", "pipefail", "-c"]

# CEF before the source: only the files `zig build` reads to configure are
# copied, so this layer is reused until one of them changes. A new
# configure-time import in build.zig fails here and belongs in this list.
# fetch-cef verifies the tarball against build.zig's CEF_SHA256_LINUX64.
COPY build.zig build.zig.zon /cef-config/
COPY src/editor/grammars.zig /cef-config/src/editor/
COPY src/util/reflect.zig /cef-config/src/util/
COPY src/mux/portable.zig /cef-config/src/mux/
COPY vendor/pkgconfig /cef-config/vendor/pkgconfig
COPY data/agents /cef-config/data/agents
RUN cd /cef-config && zig build fetch-cef -Dcef-root=/opt/cef-dist && rm -rf /cef-config
# libcef.so ships with debug info (about 1.4 GB). chrome-sandbox is a setuid
# helper that a tarball must not carry; see the bundle README.
RUN mkdir -p /opt/stage/sketerm/licenses/cef \
 && cp -a /opt/cef-dist/Release /opt/stage/sketerm/cef \
 && strip --strip-unneeded /opt/stage/sketerm/cef/libcef.so \
 && rm /opt/stage/sketerm/cef/chrome-sandbox \
 && cp /opt/cef-dist/LICENSE.txt /opt/cef-dist/README.txt /opt/stage/sketerm/licenses/cef/ \
 && cp /opt/cef-dist/CREDITS.html /opt/stage/sketerm/licenses/cef/ \
 && cp /opt/zig/lib/libc/musl/COPYRIGHT /opt/stage/sketerm/licenses/musl-COPYRIGHT

COPY . /src
WORKDIR /src

# -Dcef-runtime-dir is baked into sketerm-webengine's rpath and LD_PRELOAD
# re-exec: the bundle only works extracted at /opt/sketerm.
RUN zig build mcp-standalone -Doptimize=ReleaseFast -Dcpu=baseline -Dvideo=false --prefix /opt/build \
 && zig build mux-portable -Doptimize=ReleaseFast -Dvideo=false -Dportable-target=x86_64-linux-musl --prefix /opt/build \
 && zig build web -Doptimize=ReleaseFast -Dcpu=baseline -Dvideo=false -Dcef-root=/opt/cef-dist \
        -Dcef-runtime-dir=/opt/sketerm/cef --prefix /opt/build

RUN s=/opt/stage/sketerm \
 && stamp=$(git describe --always --dirty) \
 && case "$stamp" in *-dirty|unknown|dev) echo "bad commit stamp: $stamp" >&2; exit 1 ;; esac \
 && grep -aqF "$stamp" /opt/build/bin/sketerm-mux-portable \
 && version=$(source dist/stage.sh && sketerm_semver .) \
 && install -Dm755 /opt/build/bin/sketerm-mcp "$s/bin/sketerm-mcp" \
 && install -m755 /opt/build/bin/sketerm-mux-portable "$s/bin/sketerm-mux" \
 && install -m755 /opt/build/bin/sketerm-webengine "$s/bin/sketerm-webengine" \
 && ln -s sketerm-mcp "$s/bin/sketerm" \
 && cp -a /opt/build/share "$s/share" \
 && install -m644 LICENSE "$s/LICENSE" \
 && install -m644 vendor/zstd/LICENSE "$s/licenses/zstd-LICENSE" \
 && sed -e "s|@VERSION@|$version|g" -e "s|@COMMIT@|$(git rev-parse HEAD)|g" -e "s|@STAMP@|$stamp|g" \
        dist/headless/README > "$s/README" \
 && asset="sketerm-headless-$version-linux-x86_64.tar.gz" \
 && mkdir /out \
 && tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$(git log -1 --format=%ct)" \
        --format=gnu -C /opt/stage -cf - sketerm | gzip -9n > "/out/$asset" \
 && (cd /out && sha256sum "$asset" > "$asset.sha256")
