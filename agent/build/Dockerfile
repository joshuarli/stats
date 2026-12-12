ARG ALPINE_IMAGE
FROM ${ALPINE_IMAGE}
ADD --checksum=sha256:720a05ea4b6dbac75d19bb8fd9540e5083a429f0023aeb2bb08f19f97a1eb8dd https://mirror.17166969.xyz/current/alpine/keys/stuff-078fd572.rsa.pub /etc/apk/keys/stuff-078fd572.rsa.pub

ARG RUSTUP_VERSION
ARG RUSTUP_SHA256
ARG RUST_CHANNEL
ARG RUST_TARGET

ENV RUSTUP_HOME=/usr/local/rustup
ENV PATH=/usr/local/cargo/bin:$PATH
ENV RUSTUP_TOOLCHAIN=${RUST_CHANNEL}

# The fleet Alpine root carries the CA bundle and an HTTPS wget, so only musl's
# headers and CRT objects are added.
RUN apk add --no-cache --repository=https://mirror.17166969.xyz/current/alpine/v3.24/main --repository=https://mirror.17166969.xyz/current/alpine/v3.24/community musl-dev=1.2.6-r3 \
 && arch=$(uname -m) \
 && wget -q -O /tmp/rustup-init \
      "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/${arch}-unknown-linux-musl/rustup-init" \
 && echo "${RUSTUP_SHA256}  /tmp/rustup-init" | sha256sum -c - \
 && chmod +x /tmp/rustup-init \
 && CARGO_HOME=/usr/local/cargo /tmp/rustup-init -y --no-modify-path --profile minimal \
      --default-toolchain none \
 && CARGO_HOME=/usr/local/cargo rustup toolchain install "${RUST_CHANNEL}" --profile minimal \
      --target "${RUST_TARGET}" \
 && rm /tmp/rustup-init \
 && chmod -R a+rX /usr/local/rustup /usr/local/cargo
