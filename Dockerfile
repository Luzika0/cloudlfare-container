# syntax=docker/dockerfile:1

ARG TROJAN_RS_COMMIT=667b908d4150faf24ad90d99713f58e8a795b5f7

FROM rust:1.91-alpine3.22 AS rust-build
ARG TROJAN_RS_COMMIT
RUN apk add --no-cache build-base cmake perl git pkgconfig
ENV CARGO_PROFILE_RELEASE_STRIP=symbols
WORKDIR /src
RUN git init \
    && git remote add origin https://github.com/willoong9559/trojan-rs.git \
    && git fetch --depth 1 origin "${TROJAN_RS_COMMIT}" \
    && git checkout FETCH_HEAD
COPY container_src/trojan-rs-multi-uuid.patch /tmp/trojan-rs-multi-uuid.patch
# Windows checkouts may copy this patch with CRLF; normalize it before git apply.
RUN sed -i 's/\r$//' /tmp/trojan-rs-multi-uuid.patch \
    && git apply --check /tmp/trojan-rs-multi-uuid.patch \
    && git apply /tmp/trojan-rs-multi-uuid.patch \
    && rm /tmp/trojan-rs-multi-uuid.patch
RUN cargo build --release --locked -j 1 \
    && strip --strip-unneeded /src/target/release/trojan-rs

FROM alpine:3.22
# Keep only the runtime libraries required by the Rust binary.
RUN apk add --no-cache ca-certificates libgcc libstdc++ \
    && mkdir -p /etc/trojan-rs
COPY --from=rust-build /src/target/release/trojan-rs /usr/local/bin/trojan-rs
COPY --from=rust-build /src/LICENSE /usr/share/licenses/trojan-rs/LICENSE
COPY container_src/trojan-rs.toml.template /etc/trojan-rs/server.toml.template
# Install the entrypoint in PATH and normalize Windows line endings so the
# kernel can always resolve its /bin/sh interpreter.
COPY container_src/entrypoint-rust.sh /usr/local/bin/entrypoint.sh
RUN sed -i 's/\r$//' /usr/local/bin/entrypoint.sh \
    && chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/trojan-rs \
    && test -x /usr/local/bin/entrypoint.sh \
    && /bin/sh -n /usr/local/bin/entrypoint.sh
EXPOSE 8080
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
