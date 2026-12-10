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
RUN cargo build --release --locked \
    && strip --strip-unneeded /src/target/release/trojan-rs

FROM alpine:3.22
RUN apk add --no-cache ca-certificates libgcc libstdc++ gettext busybox-extras \
    && mkdir -p /etc/trojan-rs /www \
    && printf 'ok\\n' > /www/health
COPY --from=rust-build /src/target/release/trojan-rs /usr/local/bin/trojan-rs
COPY --from=rust-build /src/LICENSE /usr/share/licenses/trojan-rs/LICENSE
COPY container_src/trojan-rs.toml.template /etc/trojan-rs/server.toml.template
COPY container_src/entrypoint-rust.sh /entrypoint.sh
RUN chmod 0755 /entrypoint.sh /usr/local/bin/trojan-rs
EXPOSE 8080 8081 8082
USER 65532:65532
ENTRYPOINT ["/entrypoint.sh"]
