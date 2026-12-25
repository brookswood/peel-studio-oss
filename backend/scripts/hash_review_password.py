#!/usr/bin/env python3
"""Offline operator utility to generate a strong salted password hash for Secret Manager.

Reads the password securely via interactive prompt (`getpass`) or stdin (`--stdin`),
never accepts plaintext passwords as CLI arguments, and prints ONLY the resulting
salted hash to stdout so it can be piped directly into Secret Manager.
"""

from __future__ import annotations

import argparse
import getpass
import sys
from pathlib import Path

# Allow running directly as `python3 backend/scripts/hash_review_password.py`
BACKEND_ROOT = Path(__file__).resolve().parent.parent
if str(BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(BACKEND_ROOT))

from app.security import hash_password  # noqa: E402


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description=(
            "Generate a strong salted password hash for PEEL_REVIEW_PASSWORD_HASH "
            "without echoing or logging the plaintext password."
        )
    )
    parser.add_argument(
        "--algorithm",
        choices=("auto", "argon2id", "scrypt"),
        default="auto",
        help="Password hashing algorithm (default: auto -> argon2id if installed, else scrypt).",
    )
    parser.add_argument(
        "--stdin",
        action="store_true",
        help="Read the password from stdin instead of an interactive TTY prompt.",
    )
    args = parser.parse_args(argv)

    if args.stdin:
        password = sys.stdin.readline().rstrip("\r\n")
    else:
        password = getpass.getpass("Enter review account password (hidden): ")
        confirm = getpass.getpass("Confirm review account password (hidden): ")
        if password != confirm:
            print("Error: passwords did not match.", file=sys.stderr)
            return 1

    if len(password) < 12:
        print(
            "Error: password must be at least 12 characters long.",
            file=sys.stderr,
        )
        return 1

    hashed = hash_password(password, algorithm=args.algorithm)
    # Output only the hash to stdout so operators can pipe directly to Secret Manager
    print(hashed)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
