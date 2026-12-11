#!/usr/bin/env python3
"""Keep the CI HTTPS listener off addresses reserved by the runner's services."""

import ipaddress
import json
from pathlib import Path
import re
import socket
import subprocess
import sys


def patch_installer(path: Path, address: str) -> None:
    address = str(ipaddress.IPv4Address(address))
    source = path.read_text()
    pattern = re.compile(r"(?m)^([ \t]*bind )\*:443,:::443(?= ssl )")
    if len(pattern.findall(source)) != 1:
        raise ValueError("Expected exactly one wildcard HTTPS bind in bbb-install.sh")
    path.write_text(pattern.sub(rf"\g<1>{address}:443", source))


def main() -> None:
    addresses = {
        entry[4][0]
        for entry in socket.getaddrinfo("bbb-ci.test", 443, socket.AF_INET, socket.SOCK_STREAM)
    }
    interfaces = json.loads(subprocess.check_output(["ip", "-j", "-4", "address", "show"], text=True))
    local_addresses = {
        address["local"]
        for interface in interfaces
        for address in interface.get("addr_info", [])
        if address.get("family") == "inet"
    }
    if len(addresses) != 1 or not addresses.issubset(local_addresses):
        raise ValueError("bbb-ci.test must resolve to exactly one local IPv4 address")
    address = addresses.pop()
    patch_installer(Path(sys.argv[1]), address)
    print(f"CI HTTPS will bind to {address}:443, preserving the runner's loopback listeners")


if __name__ == "__main__":
    main()
