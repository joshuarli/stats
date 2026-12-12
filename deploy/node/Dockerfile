FROM oci.17166969.xyz/fleet/alpine@sha256:2d75a80170d9754876d0afe00242df944d95f78d69098c39b1651fcb5aa789c4
# Owned musl Node from node-build at the .node-version pin. It needs only musl's libc.
ARG NODE_VERSION=26.14.0
ARG NODE_RELEASE=release-0d7ecf8ade21af425f7a2c76b8edf74433f75d33
ARG NODE_X86_64_SHA256=c05f4617182ab56c699da60e8c633d75427ab73fe9f1c2ad7c1b0a06f05c8537
ARG NODE_AARCH64_SHA256=808cd0c86b101c4254fb1859a2d1222f1ad5a9b406e80cc49e68a7a5e764731a
RUN set -eu; \
    case "$(uname -m)" in \
      x86_64) arch=x86_64; sum=$NODE_X86_64_SHA256 ;; \
      aarch64) arch=aarch64; sum=$NODE_AARCH64_SHA256 ;; \
      *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;; \
    esac; \
    wget -q -O /tmp/node.tar.xz "https://github.com/laputa-systems/node-build/releases/download/$NODE_RELEASE/node-$NODE_VERSION-$arch-unknown-linux-musl.tar.xz"; \
    echo "$sum  /tmp/node.tar.xz" | sha256sum -c -; \
    tar -xJf /tmp/node.tar.xz -C /opt node/bin/node node/LICENSE; \
    rm /tmp/node.tar.xz; \
    ln -s /opt/node/bin/node /usr/local/bin/node; \
    test "$(node --version)" = "v$NODE_VERSION"; \
    addgroup -g 1000 node; \
    adduser -D -u 1000 -G node -h /home/node -s /bin/sh node
WORKDIR /app/cloudflare
COPY cloudflare/main.mjs ./src/node/main.mjs
COPY cloudflare/.cloudflare/output/v0/workers/default/assets ./.cloudflare/output/v0/workers/default/assets
USER node
ENV STATS_DATA_DIR=/data STATS_LISTEN=unix:/run/stats/stats.sock STATS_AUTH=tailscale
STOPSIGNAL SIGTERM
CMD ["node", "src/node/main.mjs"]
