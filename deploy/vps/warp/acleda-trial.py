#!/usr/bin/env python3
"""Check the same public IPv4 via both paths. Optional five-minute trial."""
import argparse
import ipaddress
import subprocess
import sys

HOST = "www.acledabank.com.kh"
WARP = ["docker", "exec", "pncam-vps-warp"]
DNS = ["docker", "exec", "pncam-vps-dns-cache"]

# The timer lives inside the namespace owner, so losing SSH doesn't cancel it.
TRIAL = r'''
set -eu
addr=$1
host=$2
priority=11543
rule() {
    ip -4 rule "$1" priority "$priority" to "$addr/32" ipproto tcp dport 443 table main
}
if ip -4 rule show | grep -q "^$priority:"; then
    echo "Trial priority already occupied. No change." >&2
    exit 1
fi
ip -4 route get "$addr" ipproto tcp dport 443 | grep -qw wg0
ip -4 route show table main default | grep -qw eth0
rule add
cleanup() {
    rule del || { echo "Manual rule removal required for $addr" >&2; exit 1; }
    echo "Trial rule removed."
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
ip -4 route get "$addr" ipproto tcp dport 443 | grep -qw eth0
ip -4 route get "$addr" ipproto tcp dport 80 | grep -qw wg0
ip -4 route get 1.1.1.1 ipproto tcp dport 443 | grep -qw wg0
code=$(curl -q -4sS --noproxy '*' --resolve "$host:443:$addr" --max-time 15 -o /dev/null -w '%{http_code}' "https://$host/")
case "$code" in
    2??|3??) echo "Verified HTTPS $code. Reopen ACLEDA now. Trial expires in 300 seconds." ;;
    *) echo "Unexpected HTTP $code. Reverting." >&2; exit 1 ;;
esac
sleep 300
'''


def addresses():
    raw = subprocess.check_output(DNS + [
        "dig", "+time=3", "+tries=1", "+short", "@127.0.0.1", HOST, "A"
    ], text=True, timeout=10)
    result = []
    for row in raw.splitlines():
        try:
            ip = ipaddress.IPv4Address(row.strip())
        except ValueError:
            continue  # CNAME
        if not ip.is_global or ip.is_multicast or ip.is_reserved:
            raise RuntimeError("Refusing a non-public DNS answer")
        if str(ip) not in result:
            result.append(str(ip))
    if not 1 <= len(result) <= 4:
        raise RuntimeError("Expected one to four public IPv4 addresses")
    return result


def probe(prefix, addr):
    res = subprocess.run(prefix + [
        "curl", "-q", "-4sS", "--noproxy", "*", "--resolve", f"{HOST}:443:{addr}",
        "--max-time", "15", "-o", "/dev/null", "-w", "%{http_code} %{time_connect}",
        f"https://{HOST}/"
    ], text=True, stdout=subprocess.PIPE, timeout=22)
    code, seconds = res.stdout.split()
    print(addr, "WARP" if prefix else "Direct", "HTTP", code, "TCP", seconds, flush=True)
    return res.returncode, int(code), float(seconds)


def run(apply):
    candidates = []
    for addr in addresses():
        err, code, _ = probe([], addr)
        if err or not 200 <= code < 400:
            continue
        if probe(WARP, addr) == (28, 0, 0.0):
            candidates.append(addr)
    if len(candidates) != 1:
        print("No unique confirmed TCP timeout. No routing change.")
        return
    addr = candidates[0]
    print(f"Candidate {addr} TCP/443. Includes ALL clients and any site sharing this IP.", flush=True)
    if not apply:
        print("Check only. No changes.")
        return
    if addr not in addresses():
        raise RuntimeError("DNS changed. No routing change.")
    print("Emergency removal if the timer fails:", flush=True)
    print("docker exec pncam-vps-warp ip -4 rule del priority 11543 to "
          f"{addr}/32 ipproto tcp dport 443 table main", flush=True)
    subprocess.run(WARP + ["sh", "-c", TRIAL, "trial", addr, HOST], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--trial", action="store_true",
                        help="Route TCP 443 to the matched IP directly for all clients for 5 minutes")
    try:
        run(parser.parse_args().trial)
    except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"Trial stopped ({type(error).__name__}). Check the messages above.")
