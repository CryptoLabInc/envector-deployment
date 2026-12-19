"""Obtain an access token from the loopback Keycloak evaluation profile."""
import argparse
import getpass
import json
import os
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("username")
    parser.add_argument("output", type=Path, help="Access token output file")
    args = parser.parse_args()

    body = urllib.parse.urlencode({
        "grant_type": "password",
        "client_id": "envector-cli",
        "username": args.username,
        "password": getpass.getpass("Keycloak password: "),
    }).encode()
    endpoint = "http://localhost:8082/realms/envector/protocol/openid-connect/token"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(urllib.request.Request(endpoint, data=body), timeout=10) as response:
            token = json.load(response)["access_token"]
    except (urllib.error.URLError, TimeoutError, KeyError, ValueError):
        sys.exit("Token request failed. Check that the loopback realm is ready and the user credentials are correct.")

    fd, temp = tempfile.mkstemp(dir=args.output.parent, prefix=f".{args.output.name}.")
    try:
        with os.fdopen(fd, "w") as output:
            output.write(token + "\n")
        os.replace(temp, args.output)
    finally:
        Path(temp).unlink(missing_ok=True)


if __name__ == "__main__":
    main()
