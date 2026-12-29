#!/usr/bin/env python3
"""Compare private backup fields with HAP entries without disclosing values.

Run with Python isolated mode: python -I check_release_privacy.py --backup FILE HAP...
ZIP entries are read in memory. The tool never extracts, executes, contacts a
server, or writes a report. Exit codes: 0 = no matches, 1 = matches, 2 = error.
"""

from __future__ import annotations

import argparse
import base64
from collections import defaultdict
import ipaddress
import json
from pathlib import Path
import re
import sys
from urllib.parse import parse_qsl, urlsplit
import zipfile


UUID = re.compile(r"(?i)\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b")
URL = re.compile(r"(?i)(?:https?|socks5?|ss|ssr|vmess|vless|trojan)://[^\s\x22\x27<>`]+")
IPV4 = re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")
SECRET_KEYS = {
    "password", "passwd", "passphrase", "uuid", "token", "secret",
    "private-key", "pre-shared-key", "preshared-key", "psk", "extsecret",
    "access-token", "auth-token", "api-key", "apikey", "authorization",
}
QUERY_SECRET_KEYS = SECRET_KEYS | {"key", "auth", "signature", "sig", "access_token"}
BUILTINS = {
    "direct", "reject", "reject-drop", "pass", "global", "compatible",
    "default", "proxy", "auto", "automatic", "select", "fallback",
    "url-test", "load-balance", "直连", "直接连接", "拒绝", "拦截", "自动选择",
}
MAX_BACKUP_TOTAL = 128 * 1024 * 1024
MAX_ENTRY = 512 * 1024 * 1024
MAX_HAP_TOTAL = 2 * 1024 * 1024 * 1024


def add(fields: dict[str, set[str]], category: str, value: object) -> None:
    if isinstance(value, str) and 4 <= len(value.strip()) <= 100000:
        fields[category].add(value.strip())


def add_url(fields: dict[str, set[str]], value: object, subscription: bool = False) -> None:
    if not isinstance(value, str) or not URL.match(value):
        return
    parsed = urlsplit(value)
    private_query = [v for k, v in parse_qsl(parsed.query)
                     if k.lower().replace("_", "-") in QUERY_SECRET_KEYS and v]
    if subscription or parsed.username or parsed.password or private_query:
        add(fields, "subscription_url", value)
        for token in private_query:
            add(fields, "subscription_token", token)
        add(fields, "credential", parsed.password)
        if parsed.username:
            add(fields, "credential_username", parsed.username)


def collect_object(fields: dict[str, set[str]], obj: object,
                   provider_index: bool = False) -> None:
    if isinstance(obj, list):
        for child in obj:
            collect_object(fields, child, provider_index)
        return
    if not isinstance(obj, dict):
        return
    if "server" in obj and ("type" in obj or "name" in obj):
        server = obj.get("server")
        if isinstance(server, str):
            try:
                address = ipaddress.ip_address(server)
            except ValueError:
                if "." in server and server.lower() not in {"localhost", "example.com"}:
                    add(fields, "node_host", server)
            else:
                if not (address.is_loopback or address.is_unspecified):
                    add(fields, "node_ip", server)
        name = obj.get("name")
        if (isinstance(name, str) and name.strip().lower() not in BUILTINS
                and str(obj.get("type", "")).lower() not in {"direct", "reject", "reject-drop"}):
            add(fields, "node_name", name)
        add(fields, "credential_username", obj.get("username"))
    for key, child in obj.items():
        normalized = str(key).lower().replace("_", "-")
        if normalized in SECRET_KEYS:
            add(fields, "credential_uuid" if normalized == "uuid" else "credential", child)
        if isinstance(child, str):
            add_url(fields, child, provider_index and normalized in {"source", "url"})
        elif isinstance(child, (dict, list)):
            collect_object(fields, child, provider_index)


def collect_backup(path: Path) -> dict[str, set[str]]:
    import yaml  # PyYAML's safe loader does not construct Python objects.

    fields: dict[str, set[str]] = defaultdict(set)
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        if len(entries) > 4096 or sum(i.file_size for i in entries) > MAX_BACKUP_TOTAL:
            raise ValueError("backup_limits")
        for entry in entries:
            if entry.is_dir():
                continue
            if entry.file_size > MAX_BACKUP_TOTAL:
                raise ValueError("backup_entry_limits")
            text = archive.read(entry).decode("utf-8-sig", errors="strict")
            if entry.filename.lower().endswith(".json"):
                obj = json.loads(text)
            else:
                obj = yaml.safe_load(text)
            collect_object(fields, obj, entry.filename.replace("\\", "/").endswith("providers/index.json"))
            for match in UUID.finditer(text):
                add(fields, "credential_uuid", match.group())
            for match in URL.finditer(text):
                add_url(fields, match.group())
    return dict(fields)


def representations(value: str) -> dict[bytes, str]:
    result = {value.encode("utf-8"): "utf8", value.encode("utf-16le"): "utf16le"}
    escaped = json.dumps(value, ensure_ascii=True)[1:-1].encode("ascii")
    if escaped != value.encode("utf-8"):
        result[escaped] = "json_escape"
    if UUID.fullmatch(value):
        result[value.lower().encode()] = "utf8"
        result[value.upper().encode()] = "utf8"
    raw = value.encode("utf-8")
    # Cover a scalar inside a larger Base64 document at each byte alignment.
    # Trim characters whose bits depend on unknown preceding/following bytes.
    if len(raw) >= 9:
        for padding in range(3):
            padded = b"\0" * padding + raw
            start = (padding * 8 + 5) // 6
            end = len(padded) * 8 // 6
            for encoder in (base64.b64encode, base64.urlsafe_b64encode):
                needle = encoder(padded)[start:end]
                if len(needle) >= 12:
                    result.setdefault(needle, "base64")
    return result


def safe_path(path: object, fields: dict[str, set[str]]) -> str:
    text = str(path)
    values = {v for group in fields.values() for v in group}
    for value in sorted(values, key=len, reverse=True):
        text = text.replace(value, "[REDACTED]")
    text = UUID.sub("[UUID]", text)
    text = URL.sub("[URL]", text)
    text = IPV4.sub("[IP]", text)
    return "".join(c if c.isprintable() else "?" for c in text)


def scan_hap(path: Path, fields: dict[str, set[str]]) -> dict[str, object]:
    prepared = {category: [representations(v) for v in sorted(values)]
                for category, values in sorted(fields.items())}
    matches = []
    totals: dict[str, int] = defaultdict(int)
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        if len(entries) > 100000 or sum(i.file_size for i in entries) > MAX_HAP_TOTAL:
            raise ValueError("hap_limits")
        for entry in entries:
            if entry.is_dir():
                continue
            if entry.file_size > MAX_ENTRY:
                raise ValueError("hap_entry_limits")
            content = archive.read(entry)
            for category, candidates in prepared.items():
                unique_values = 0
                occurrences = 0
                encodings = set()
                for variants in candidates:
                    positions = set()
                    for needle, encoding in variants.items():
                        start = 0
                        while True:
                            offset = content.find(needle, start)
                            if offset < 0:
                                break
                            positions.add((offset, offset + len(needle), encoding))
                            encodings.add(encoding)
                            start = offset + len(needle)
                    if positions:
                        unique_values += 1
                        # Different Base64 alignments can overlap. Count each byte
                        # span once, while retaining the encoding names separately.
                        spans = sorted({(a, b) for a, b, _ in positions})
                        end = -1
                        for a, b in spans:
                            if a >= end:
                                occurrences += 1
                            end = max(end, b)
                if occurrences:
                    totals[category] += occurrences
                    matches.append({"entry": safe_path(entry.filename, fields),
                                    "category": category, "unique_values": unique_values,
                                    "occurrences": occurrences, "encodings": sorted(encodings)})
    return {"target": safe_path(path, fields), "entries_scanned": len(entries),
            "status": "matched" if matches else "no_matches",
            "category_occurrences": dict(sorted(totals.items())), "matches": matches}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--backup", required=True, type=Path, help="Local Bowel backup ZIP")
    parser.add_argument("haps", metavar="HAP", nargs="+", type=Path)
    args = parser.parse_args()
    if not sys.flags.isolated:
        print(json.dumps({"status": "error", "category": "python_isolated_mode_required"}))
        return 2
    try:
        fields = collect_backup(args.backup)
    except Exception as error:
        # Exception messages and tracebacks can contain private payload contents.
        print(json.dumps({"status": "error", "category": "backup_read_or_parse",
                          "error_type": type(error).__name__}))
        return 2
    if not fields:
        print(json.dumps({"status": "error", "category": "no_supported_private_fields"}))
        return 2
    results = []
    exit_code = 0
    for path in args.haps:
        try:
            result = scan_hap(path, fields)
        except Exception as error:
            result = {"target": safe_path(path, fields), "status": "error",
                      "category": "hap_read_or_scan", "error_type": type(error).__name__}
            exit_code = 2
        else:
            if result["matches"] and exit_code == 0:
                exit_code = 1
        results.append(result)
    print(json.dumps({"status": "error" if exit_code == 2 else "matched" if exit_code else "no_matches",
                      "private_field_counts": {k: len(v) for k, v in sorted(fields.items())},
                      "targets": results}, ensure_ascii=True, indent=2))
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
