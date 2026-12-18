#!/usr/bin/env python3
"""Prepare BookOrbit's first-run NixOS credentials without external dependencies."""

import argparse
import getpass
import os
from pathlib import Path
import re
import secrets
import sys
import tempfile


ROOT = Path(__file__).resolve().parent
DEFAULT_DIRECTORY = ROOT / "local" / "bookorbit-secrets"
FILES = ("jwt-secret", "setup-token", "admin-password")


def valid(name, value):
    if not value.strip() or any(char in value for char in "\0\r\n"):
        return False
    if name == "admin-password":
        return 8 <= len(value) <= 1024 and all(re.search(pattern, value) for pattern in ("[A-Z]", "[a-z]", "[0-9]"))
    if name == "jwt-secret":
        return len(value) >= 16 and value != "change-me-in-production"
    return value.isascii() and value.isprintable() and value.strip() == value


def generate(name):
    if name == "admin-password":
        return "Aa1-" + secrets.token_urlsafe(32)
    return secrets.token_hex(32)


def write_secret(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".bookorbit-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as stream:
            if os.name != "nt":
                os.fchmod(fd, 0o600)
            stream.write(value + "\n")
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def configure(path, check, generate_only):
    if path.is_symlink() or (path.exists() and not path.is_file()):
        print(f"[invalid] {path.name} must be a regular file")
        return False
    exists = path.exists()
    value = path.read_text(encoding="utf-8").rstrip("\r\n") if exists else ""
    ready = valid(path.name, value)
    private = exists and (os.name == "nt" or path.stat().st_mode & 0o777 == 0o600)
    if check or generate_only:
        if not exists and generate_only:
            write_secret(path, generate(path.name))
            print(f"[created] {path.name}")
            return True
        ok = ready and private
        print(f"[{'ok' if ok else 'missing or invalid'}] {path.name}")
        return ok

    hint = "keep" if ready else "generate"
    while True:
        entry = getpass.getpass(f"{path.name} [Enter to {hint}] ")
        candidate = entry or (value if ready else generate(path.name))
        if valid(path.name, candidate):
            if candidate != value or not private:
                write_secret(path, candidate)
            print(f"[ok] {path.name}")
            return True
        print("Use a single line. JWT secrets need 16 characters, tokens need printable ASCII, "
              "and passwords need 8 to 1024 characters including uppercase, lowercase and a digit.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="Validate the selected files without writing or prompting")
    mode.add_argument("--generate", action="store_true", help="Generate missing credentials, preserving existing files")
    parser.add_argument("--directory", type=Path, default=DEFAULT_DIRECTORY, help="Secret directory (default local/bookorbit-secrets)")
    parser.add_argument("--only", nargs="+", choices=FILES, default=FILES, help="Select specific credentials")
    args = parser.parse_args()
    if args.directory == DEFAULT_DIRECTORY:
        ignored = (ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
        if "local/" not in ignored:
            print("[invalid] local/ must be ignored by git")
            return 1
    if not args.check and not args.generate:
        print("Press Enter for secure random values or enter values from your secret manager.")
    results = [configure(args.directory / name, args.check, args.generate) for name in args.only]
    if not all(results):
        print("Run python3 setup.py to configure credentials. Secret files require mode 0600 on Unix.")
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, UnicodeError) as error:
        print(f"Could not access a credential file ({type(error).__name__})", file=sys.stderr)
        sys.exit(1)
