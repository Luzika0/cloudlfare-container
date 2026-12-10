# syntax=docker/dockerfile:1

ARG XRAY_VERSION=26.10.31

FROM alpine:3.22 AS xray-download
ARG XRAY_VERSION
RUN apk add --no-cache ca-certificates curl unzip
RUN curl -fsSL "https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VERSION}/Xray-linux-64.zip" -o /tmp/xray.zip \
    && mkdir -p /tmp/xray \
    && unzip -q /tmp/xray.zip -d /tmp/xray \
    && /tmp/xray/xray version

FROM alpine:3.22

RUN apk add --no-cache ca-certificates gettext busybox \
    && mkdir -p /etc/xray /www \
    && printf 'ok\\n' > /www/health

COPY --from=xray-download /tmp/xray/xray /usr/local/bin/xray
COPY container_src/config.template.json /etc/xray/config.template.json
COPY container_src/entrypoint.sh /entrypoint.sh

RUN chmod 0755 /entrypoint.sh /usr/local/bin/xray

EXPOSE 8080 8081

ENTRYPOINT ["/entrypoint.sh"]
