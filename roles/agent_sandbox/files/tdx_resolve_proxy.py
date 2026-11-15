#!/usr/bin/env python3
# Copyright (C) 2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0
"""Resolve a proxy name several times and print the IPv4 addresses seen.

usage: tdx_resolve_proxy.py HOST LOOKUPS [CIDR ...]

A load-balanced proxy name can answer with a different address on each lookup
(once its short DNS lifetime runs out), so one lookup can miss addresses the TDX
sandboxes will use later. Looks HOST up LOOKUPS times, 1 s apart, and prints every
address seen, one per line. With CIDRs, prints only the addresses outside all of
them (used by validate). This is a best effort: an address the name rarely
returns can still be missed.

stderr: "alias-of <name>" when HOST is an alias (CNAME) of another name, which
is how load-balanced names are usually published.
Exit code: 0 ok, 1 the name never resolved, 2 invalid CIDR.
"""
import ipaddress
import socket
import sys
import time


def main():
    host, lookups = sys.argv[1], max(1, int(sys.argv[2]))
    try:
        nets = [ipaddress.ip_network(c, strict=False) for c in sys.argv[3:]]
    except ValueError as err:
        print(f"invalid CIDR: {err}", file=sys.stderr)
        return 2
    seen, canonical = set(), None
    for i in range(lookups):
        try:
            name, _aliases, addrs = socket.gethostbyname_ex(host)
            seen.update(addrs)
            if name.rstrip(".").lower() != host.rstrip(".").lower():
                canonical = name
        except (socket.gaierror, socket.herror):
            pass
        if i + 1 < lookups:
            time.sleep(1)
    if canonical:
        print(f"alias-of {canonical}", file=sys.stderr)
    for ip in sorted(seen, key=ipaddress.ip_address):
        if not any(ipaddress.ip_address(ip) in net for net in nets):
            print(ip)
    return 0 if seen else 1


if __name__ == "__main__":
    sys.exit(main())
