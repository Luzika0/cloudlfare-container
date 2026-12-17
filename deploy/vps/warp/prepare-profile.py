#!/usr/bin/env python3
"""Normalize a wgcf WireGuard profile for fail-closed dual-stack WARP egress."""
from __future__ import annotations

import ipaddress
import os
import sys
from pathlib import Path


def normalize(source: str) -> str:
    lines = Path(source).read_text(encoding="utf-8").splitlines()
    section = ""
    addresses: list[str] = []
    allowed: list[str] = []
    has_private_key = False
    has_peer = False
    has_public_key = False
    has_endpoint = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped.lower()
            continue
        if "=" not in line:
            continue
        key, value = (part.strip() for part in line.split("=", 1))
        if section == "[interface]" and key.lower() == "privatekey":
            has_private_key = bool(value)
        elif section == "[interface]" and key.lower() == "address":
            addresses.extend(part.strip() for part in value.split(",") if part.strip())
        elif section == "[peer]":
            has_peer = True
            if key.lower() == "publickey":
                has_public_key = bool(value)
            elif key.lower() == "endpoint":
                has_endpoint = bool(value)
            elif key.lower() == "allowedips":
                allowed.extend(part.strip() for part in value.split(",") if part.strip())

    if not has_private_key:
        raise ValueError("WARP profile is missing Interface PrivateKey.")
    if not has_peer:
        raise ValueError("WARP profile is missing [Peer] section.")
    if not has_public_key:
        raise ValueError("WARP profile is missing Peer PublicKey.")
    if not has_endpoint:
        raise ValueError("WARP profile is missing Peer Endpoint.")

    parsed_addresses: dict[int, list[str]] = {4: [], 6: []}
    for value in addresses:
        try:
            iface = ipaddress.ip_interface(value)
        except ValueError as exc:
            raise ValueError(f"Invalid WireGuard interface address: {value}") from exc
        version = iface.version
        canonical = f"{iface.ip.compressed}/{iface.network.prefixlen}"
        if canonical not in parsed_addresses[version]:
            parsed_addresses[version].append(canonical)

    if not parsed_addresses[4] or not parsed_addresses[6]:
        raise ValueError("WARP profile must contain both IPv4 and IPv6 interface addresses.")

    networks = set()
    for value in allowed:
        try:
            networks.add(ipaddress.ip_network(value, strict=False).with_prefixlen)
        except ValueError as exc:
            raise ValueError(f"Invalid WireGuard AllowedIPs network: {value}") from exc
    if "0.0.0.0/0" not in networks or "::/0" not in networks:
        raise ValueError("WARP profile must route both 0.0.0.0/0 and ::/0 through WireGuard.")

    normalized_addresses = ", ".join(parsed_addresses[4] + parsed_addresses[6])
    output: list[str] = []
    section = ""
    wrote_address = False
    wrote_allowed = False
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            section = stripped.lower()
            output.append(line)
            continue
        if "=" in line:
            key = line.split("=", 1)[0].strip().lower()
            if section == "[interface]" and key == "dns":
                continue
            if section == "[interface]" and key == "address":
                if not wrote_address:
                    output.append(f"Address = {normalized_addresses}")
                    wrote_address = True
                continue
            if section == "[peer]" and key == "allowedips":
                if not wrote_allowed:
                    output.append("AllowedIPs = 0.0.0.0/0, ::/0")
                    wrote_allowed = True
                continue
        output.append(line)

    if not wrote_address or not wrote_allowed:
        raise ValueError("WARP profile is missing required Interface Address or Peer AllowedIPs.")
    return "\n".join(output) + "\n"


def main() -> int:
    if len(sys.argv) != 3:
        print("Usage: prepare-profile.py SOURCE TARGET", file=sys.stderr)
        return 2
    try:
        result = normalize(sys.argv[1])
        target = Path(sys.argv[2])
        target.write_text(result, encoding="utf-8")
        os.chmod(target, 0o600)
    except (OSError, ValueError) as exc:
        print(f"[warp] Invalid dual-stack profile: {exc}", file=sys.stderr)
        return 1
    print("[warp] Prepared dual-stack WARP profile (IPv4 + IPv6); private key hidden.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
