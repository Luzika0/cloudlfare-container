FROM alpine:3.21

RUN apk add --no-cache bash bind-tools ca-certificates curl iproute2 iptables wireguard-tools

COPY ipv4.awk /usr/local/lib/pncam-ipv4.awk
COPY entrypoint.sh /usr/local/sbin/warp-entrypoint
COPY healthcheck.sh /usr/local/bin/warp-healthcheck
RUN chmod 0755 /usr/local/sbin/warp-entrypoint /usr/local/bin/warp-healthcheck

ENTRYPOINT ["/usr/local/sbin/warp-entrypoint"]
