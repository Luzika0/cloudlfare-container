FROM alpine:3.22

RUN apk add --no-cache unbound bind-tools ca-certificates \
    && mkdir -p /var/lib/unbound

COPY unbound.conf /etc/unbound/unbound.conf
COPY entrypoint.sh /usr/local/bin/dns-cache-entrypoint

RUN chmod 0755 /usr/local/bin/dns-cache-entrypoint \
    && unbound-checkconf /etc/unbound/unbound.conf

EXPOSE 53/udp 53/tcp
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD drill @127.0.0.1 cloudflare.com A >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/dns-cache-entrypoint"]
