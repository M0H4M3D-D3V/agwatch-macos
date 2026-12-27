#!/usr/bin/env python3
"""Finds logins and personal paths in the files Git tracks. Exit code 1 if any.

Never prints what it found, only where. Used by CI; import find() from elsewhere."""
import os, re, subprocess, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
BAD_FILES = re.compile(r"(^|/)(\.env[^/]*|\.npmrc|\.netrc|\.?credentials\.json|auth\.json|id_[a-z0-9]+|[^/]+\.(pem|key|p12|keychain(-db)?|db|sqlite|tsv|log|undo))$|(^|/)dev/")
BAD_TEXT = {
    "private key": r"-----BEGIN [A-Z ]*PRIVATE KEY-----",
    "Anthropic login": r"sk-ant-[A-Za-z0-9_-]{16,}",
    "OpenAI key": r"\bsk-(?:proj-)?[A-Za-z0-9_-]{32,}",
    "GitHub token": r"\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})",
    "npm token": r"\bnpm_[A-Za-z0-9]{30,}|_authToken\s*=\s*[A-Za-z0-9]",
    "AWS key": r"\bAKIA[0-9A-Z]{16}\b",
    "signed token (JWT)": r"\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.",
    "bearer token": r"Bearer [A-Za-z0-9_.-]{24,}",
    "home folder of a person": r"(?:^|[\s\"'`=(:,])/(?:Users|home)/(?!you\b|name\b)[A-Za-z0-9_-][A-Za-z0-9_.-]*",
    "email address": r"\b[A-Za-z0-9_.+-]+@(?!users\.noreply\.github\.com|example\.(?:com|org))[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.(?:com|net|org|io|dev|me|co)\b",
}
PATTERNS = {name: re.compile(rx) for name, rx in BAD_TEXT.items()}


IMAGES = {".png": b"\x89PNG", ".jpg": b"\xff\xd8", ".gif": b"GIF8"}


def texts(data):
    """The content as text. UTF-16 and binary files can hold a login too."""
    yield data.decode("utf-8", "replace")
    if b"\0" in data:
        yield data.replace(b"\0", b"").decode("latin-1")


def find(path, data):
    """Yields what is wrong with one file, given its path and bytes."""
    if BAD_FILES.search(path): yield f"{path}: this kind of file must not be published"
    magic = IMAGES.get(os.path.splitext(path)[1].lower())
    if not (magic and data.startswith(magic)):
        try: data.decode("utf-8"); readable = b"\0" not in data
        except UnicodeDecodeError: readable = False
        if not readable: yield f"{path}: not plain text and not an image, so it cannot be checked"
    for number, line in enumerate((line for text in texts(data) for line in text.split("\n")), 1):
        for name, pattern in PATTERNS.items():
            if pattern.search(line): yield f"{path}:{number}: {name}"


if __name__ == "__main__":
    names = subprocess.run(["git", "-C", ROOT, "ls-files", "-z"], check=True, capture_output=True).stdout.decode().split("\0")
    problems = [p for n in names if n for p in find(n, open(os.path.join(ROOT, n), "rb").read())]
    print("\n".join(problems) or f"clean: {len(names) - 1} files"); sys.exit(bool(problems))
