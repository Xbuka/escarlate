#!/usr/bin/env python3
"""Fallback redactor matching tempo_data.medallion.redact_text (JSONL mode)."""

import argparse
import json
import re
import sys

_SECRETS = [
    (re.compile(r"sk-[A-Za-z0-9_\-]{10,}"), "[REDACTED_API_KEY]"),
    (re.compile(r"ghp_[A-Za-z0-9_\-]{10,}"), "[REDACTED_GITHUB_TOKEN]"),
    (re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._\-+/=]{8,}"), "Bearer [REDACTED_TOKEN]"),
    (
        re.compile(
            r"(?i)\b(api[_-]?key|token|secret|password|passwd|cookie|session_id|authorization)"
            r"\s*([:=])\s*['\"]?[A-Za-z0-9._\-+/=]{6,}['\"]?"
        ),
        r"\1\2[REDACTED_SECRET]",
    ),
    (re.compile(r"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"), "[REDACTED_EMAIL]"),
    (re.compile(r"(?<![A-Za-z0-9_./-])[A-Za-z0-9+/]{257,}={0,2}"), "[TRUNCATED_BLOB]"),
    (re.compile(r"(?<![0-9a-fA-F])[0-9a-fA-F]{257,}(?![0-9a-fA-F])"), "[TRUNCATED_BLOB]"),
]


def redact_text(text: str) -> tuple[str, int]:
    if not text:
        return "", 0
    total, out = 0, text
    for pattern, repl in _SECRETS:
        out, count = pattern.subn(repl, out)
        total += count
    return out, total


def _jsonl_mode() -> int:
    for line_num, line in enumerate(sys.stdin, 1):
        line = line.rstrip("\n")
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            sys.stderr.write(f"HG-REDACT-INPUT: malformed JSON at line {line_num}\n")
            return 2
        if not isinstance(obj, dict):
            sys.stderr.write(f"HG-REDACT-INPUT: not an object at line {line_num}\n")
            return 2
        if "id" not in obj or "text" not in obj:
            sys.stderr.write(f"HG-REDACT-INPUT: missing 'id' or 'text' at line {line_num}\n")
            return 2
        redacted, count = redact_text(obj["text"])
        out_obj = {"id": obj["id"], "text": redacted, "redactions": count}
        sys.stdout.write(json.dumps(out_obj, ensure_ascii=False) + "\n")
        sys.stdout.flush()
    return 0


def _default_mode() -> int:
    text = sys.stdin.read()
    redacted, _ = redact_text(text)
    sys.stdout.write(redacted)
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="redact", description="Redact secrets from text")
    parser.add_argument("--jsonl", action="store_true")
    args = parser.parse_args(argv)
    return _jsonl_mode() if args.jsonl else _default_mode()


if __name__ == "__main__":
    sys.exit(main())
