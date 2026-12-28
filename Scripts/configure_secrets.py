#!/usr/bin/env python3
"""Upload signing material to GitHub Actions without printing secret values."""
import argparse
import base64
import os
from pathlib import Path

import requests
from nacl import encoding, public


def encrypt(key: str, value: str) -> str:
    public_key = public.PublicKey(key.encode(), encoding.Base64Encoder)
    return base64.b64encode(public.SealedBox(public_key).encrypt(value.encode())).decode()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--owner", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--certificate", type=Path, required=True)
    parser.add_argument("--profile", type=Path, required=True)
    args = parser.parse_args()
    token = os.environ["GH_TOKEN"]
    p12_password = os.environ["P12_PASSWORD"]
    keychain_password = os.environ["KEYCHAIN_PASSWORD"]
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28"}
    base = f"https://api.github.com/repos/{args.owner}/{args.repo}/actions/secrets"
    response = requests.get(f"{base}/public-key", headers=headers, timeout=30)
    response.raise_for_status()
    key = response.json()
    values = {
        "BUILD_CERTIFICATE_BASE64": base64.b64encode(args.certificate.read_bytes()).decode(),
        "BUILD_PROVISION_PROFILE_BASE64": base64.b64encode(args.profile.read_bytes()).decode(),
        "P12_PASSWORD": p12_password,
        "KEYCHAIN_PASSWORD": keychain_password,
    }
    for name, value in values.items():
        result = requests.put(f"{base}/{name}", headers=headers, json={"encrypted_value": encrypt(key["key"], value), "key_id": key["key_id"]}, timeout=30)
        result.raise_for_status()
        print(f"Configured secret: {name}")


if __name__ == "__main__":
    main()
