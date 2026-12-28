#!/usr/bin/env python3
"""Refuses a tree that must not be published.

    python3 guard.py <directory> [extra-patterns-file]

Run by tools/public/export.py before it commits a public snapshot, by the
public repository's pre-push hook, and by its GitHub workflow on every push.
Exit status 1, with every reason listed, if anything in the tree is:

- a build product or anything that could carry one: an .ipa, an .app, an
  archive, a dSYM, a zip of any name (an .ipa is a zip), a Mach-O binary;
- signing material: certificates, keys, provisioning profiles, App Store
  Connect API keys;
- binary at all, unless it is a PNG inside an asset catalogue;
- bigger than the size limits below;
- carrying something that looks like a credential, a private address or a
  path on the developer's machine.

The optional second argument names a file of further patterns, one regular
expression per line: the export passes one that is kept in the private
repository, so the things it looks for are not themselves published.

Deliberately strict and deliberately dependency-free: it must run anywhere
Python 3 does, and a false alarm costs a minute where a miss cannot be undone.
"""
import os
import re
import sys

FORBIDDEN_SUFFIXES = (
    ".ipa", ".app", ".appex", ".xcarchive", ".dsym", ".zip", ".tar", ".gz",
    ".p8", ".p12", ".pfx", ".cer", ".crt", ".der", ".pem", ".key",
    ".mobileprovision", ".provisionprofile", ".keychain", ".keychain-db",
    ".xcuserstate", ".car", ".a", ".dylib", ".o", ".framework", ".xcframework",
    ".env", ".sqlite", ".db", ".log", ".trace", ".crash", ".ips",
)
FORBIDDEN_PARTS = {"build", "DerivedData", ".build", "xcuserdata", "Payload", ".swiftpm"}
MAGIC = {
    b"PK\x03\x04": "a zip archive (an .ipa is one)",
    b"\xcf\xfa\xed\xfe": "a Mach-O binary",
    b"\xce\xfa\xed\xfe": "a Mach-O binary",
    b"\xca\xfe\xba\xbe": "a universal binary",
    b"bplist": "a binary property list",
}
PNG = b"\x89PNG\r\n\x1a\n"
MAX_TEXT = 8 * 1024 * 1024
MAX_PNG = 2 * 1024 * 1024

SECRETS = [
    (r"gh[pousr]_[A-Za-z0-9]{20,}", "a GitHub token"),
    (r"github_pat_[A-Za-z0-9_]{20,}", "a GitHub token"),
    (r"sk-[A-Za-z0-9_-]{20,}", "an API key"),
    (r"AKIA[0-9A-Z]{16}", "an AWS key"),
    (r"eyJ[A-Za-z0-9_-]{15,}\.eyJ[A-Za-z0-9_-]{10,}\.", "a JSON web token"),
    (r"-----BEGIN [A-Z ]*PRIVATE KEY-----", "a private key"),
    (r"/Users/[a-z][a-z0-9._-]+", "a path on someone's Mac"),
    (r"\b10\.(?:\d{1,3}\.){2}\d{1,3}\b", "a private network address"),
    (r"\b192\.168\.\d{1,3}\.\d{1,3}\b", "a private network address"),
    (r"\b172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b", "a private network address"),
    (r"\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b", "a Tailscale address"),
    (r"\b[a-z0-9-]+\.ts\.net\b", "a Tailscale name"),
    (r"(?i)\b(?:password|passwd|secret|token|api[_-]?key)\s*[:=]\s*[\"'][^\"'\s]{12,}[\"']", "a credential in code"),
]
# Strings that match the patterns above but are written into the app or its
# tests as examples, and are therefore meant to be public.
ALLOWED = {
    # Address-range boundaries and examples in ServerTrust (which classifies
    # addresses as local, Tailscale or internet) and in its tests.
    "100.64.0.0", "100.64.0.1", "100.100.100.100", "100.127.255.254",
    "10.0.0.4", "10.255.255.1", "172.16.5.1", "172.31.255.254",
    "192.168.1.2", "192.168.1.10", "192.168.255.254", "tail1234.ts.net",
    # Made-up credentials in the server tests.
    "hunter2-correct-horse", "a-new-password", "issued-token",
}
# The same, matched whole. ALLOWED is matched as a substring, so a short
# address added there would let ten longer ones through with it.
ALLOWED_WHOLE = {
    # SpeakerStoreTests: an address with a username and password in it, which
    # the Music Assistant finder must refuse to offer (1.3.2).
    "192.168.1.9",
    # 1.4, an address at home and Tailscale: the examples the app's own help
    # and strings show a listener ("such as http://100.101.102.103:4533"),
    # and the invented addresses its tests use. Each was read where it stands
    # before it was added here; none is anyone's server.
    "100.101.102.103", "example.ts.net", "tailnet-name.ts.net",
    "100.127.255.255",          # the last address of Tailscale's range
    "10.0.0.5", "192.168.1.1", "192.168.1.11", "192.168.254.253",
}


def text_problems(path, text, patterns):
    found = []
    for pattern, what in patterns:
        for match in re.finditer(pattern, text):
            value = match.group(0)
            if value in ALLOWED_WHOLE or any(allowed in value for allowed in ALLOWED):
                continue
            line = text.count("\n", 0, match.start()) + 1
            found.append(f"{path}:{line}: {what} ({value[:24]}…)")
    return found


def check(root, patterns=SECRETS):
    problems = []
    for folder, dirs, files in os.walk(root):
        rel_folder = os.path.relpath(folder, root)
        dirs[:] = [d for d in dirs if d != ".git"]
        for name in dirs + files:
            rel = os.path.normpath(os.path.join(rel_folder, name))
            if name in FORBIDDEN_PARTS:
                problems.append(f"{rel}: a build or user-state folder")
            if name.lower().endswith(FORBIDDEN_SUFFIXES):
                problems.append(f"{rel}: a forbidden file type")
        for name in files:
            rel = os.path.normpath(os.path.join(rel_folder, name))
            path = os.path.join(folder, name)
            if os.path.islink(path):
                problems.append(f"{rel}: a symbolic link")
                continue
            data = open(path, "rb").read()
            for magic, what in MAGIC.items():
                if data.startswith(magic):
                    problems.append(f"{rel}: {what}")
            if data.startswith(PNG):
                if ".xcassets/" not in rel.replace(os.sep, "/") + "/":
                    problems.append(f"{rel}: a picture outside an asset catalogue")
                if len(data) > MAX_PNG:
                    problems.append(f"{rel}: {len(data)} bytes, over the picture limit")
                continue
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError:
                problems.append(f"{rel}: binary, and not a PNG")
                continue
            if len(data) > MAX_TEXT:
                problems.append(f"{rel}: {len(data)} bytes, over the text limit")
            problems += text_problems(rel, text, patterns)
    return problems


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3) or not os.path.isdir(sys.argv[1]):
        sys.exit("usage: guard.py <directory> [extra-patterns-file]")
    patterns = list(SECRETS)
    if len(sys.argv) == 3:
        for line in open(sys.argv[2]):
            if line.strip() and not line.startswith("#"):
                patterns.append((line.strip(), "a private pattern"))
    problems = check(sys.argv[1], patterns)
    if problems:
        print("Refused: this tree must not be published.\n")
        print("\n".join(sorted(set(problems))))
        sys.exit(1)
    print("guard: nothing found that must not be published")
