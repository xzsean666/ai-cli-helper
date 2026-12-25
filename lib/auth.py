#!/usr/bin/env python3
"""
AI CLI Helper - Unified Auth, Credential & Utility Helper
Centralizes JSON/JWT parsing, atomic credential writes, OAuth metadata lookup,
and SQLite/file checks without fragile shell-interpolated inline Python.
"""

import argparse
import base64
import json
import os
import shutil
import sqlite3
import sys
import time
import urllib.request
from typing import List, Optional


def atomic_write_text(path: str, content: str, mode: int = 0o600) -> None:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    tmp_path = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp_path, mode)
        os.replace(tmp_path, path)
    except Exception:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        raise


def cmd_codex_email(auth_path: str) -> int:
    if not auth_path or not os.path.isfile(auth_path):
        return 1
    try:
        with open(auth_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return 1
        tokens = data.get("tokens")
        id_token = (
            tokens.get("id_token") if isinstance(tokens, dict) else None
        ) or data.get("id_token")
        if isinstance(id_token, str) and "." in id_token:
            parts = id_token.split(".")
            if len(parts) >= 2:
                payload = parts[1] + "=" * ((4 - len(parts[1]) % 4) % 4)
                claims = json.loads(base64.urlsafe_b64decode(payload.encode("utf-8")))
                profile = claims.get("https://api.openai.com/profile")
                em = claims.get("email") or (
                    profile.get("email") if isinstance(profile, dict) else None
                )
                if em:
                    print(em)
                    return 0
        user = data.get("user")
        em = data.get("email") or (user.get("email") if isinstance(user, dict) else None)
        if em:
            print(em)
            return 0
    except Exception:
        pass
    return 1


def cmd_codex_mode(auth_path: str) -> int:
    if not auth_path or not os.path.isfile(auth_path):
        return 1
    try:
        with open(auth_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return 1
        tokens = data.get("tokens")
        if data.get("auth_mode") == "chatgpt" or (
            isinstance(tokens, dict) and tokens.get("access_token")
        ):
            print("chatgpt")
            return 0
        if data.get("auth_mode") == "apikey" or data.get("OPENAI_API_KEY"):
            print("apikey")
            return 0
    except Exception:
        pass
    return 1


def cmd_codex_write_apikey(auth_path: str, api_key: str) -> int:
    payload = json.dumps(
        {"auth_mode": "apikey", "OPENAI_API_KEY": api_key},
        ensure_ascii=False,
    ) + "\n"
    atomic_write_text(auth_path, payload, mode=0o600)
    return 0


def cmd_codex_dismiss_version(version_path: str) -> int:
    if not version_path or not os.path.isfile(version_path):
        return 0
    try:
        with open(version_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return 0
        latest = data.get("latest_version")
        if latest and data.get("dismissed_version") != latest:
            data["dismissed_version"] = latest
            atomic_write_text(
                version_path,
                json.dumps(data, ensure_ascii=False),
                mode=0o644,
            )
    except Exception:
        pass
    return 0


def cmd_claude_email(paths: List[str]) -> int:
    keys = ("account_email", "email", "accountEmail", "emailAddress")
    subkeys = ("account", "profile", "oauth", "user")
    for fpath in paths:
        if not fpath or not os.path.isfile(fpath):
            continue
        try:
            with open(fpath, "r", encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, dict):
                continue
            for k in keys:
                if data.get(k):
                    print(data[k])
                    return 0
            for sub in subkeys:
                sub_val = data.get(sub)
                if isinstance(sub_val, dict):
                    for k in keys:
                        if sub_val.get(k):
                            print(sub_val[k])
                            return 0
        except Exception:
            pass
    return 1


def cmd_google_email(token_path: str, no_network: bool = False) -> int:
    if not token_path or not os.path.isfile(token_path):
        return 1
    try:
        with open(token_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return 1

        # Check locally embedded email/id_token first if present
        if data.get("email"):
            print(data["email"])
            return 0

        token = data.get("token")
        acc = token.get("access_token", "") if isinstance(token, dict) else ""
        if acc and not no_network:
            req = urllib.request.Request(
                "https://oauth2.googleapis.com/tokeninfo",
                headers={"Authorization": f"Bearer {acc}"},
            )
            with urllib.request.urlopen(req, timeout=2) as resp:
                info = json.loads(resp.read().decode("utf-8"))
                em = info.get("email", "")
                if em:
                    print(em)
                    return 0
    except Exception:
        pass
    return 1


def _wal_checkpoint(db_path: str) -> None:
    if not db_path or not os.path.isfile(db_path):
        return
    try:
        conn = sqlite3.connect(db_path, timeout=10.0)
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        conn.close()
    except Exception:
        pass


def _copy_sqlite_clean(src_db: str, dst_db: str) -> None:
    """Checkpoint src_db and atomically copy it to dst_db, cleaning stale WAL/SHM."""
    _wal_checkpoint(src_db)
    parent = os.path.dirname(os.path.abspath(dst_db))
    os.makedirs(parent, exist_ok=True)
    tmp_path = f"{dst_db}.tmp.{os.getpid()}"
    try:
        src_conn = sqlite3.connect(src_db, timeout=15.0)
        dst_conn = sqlite3.connect(tmp_path, timeout=15.0)
        src_conn.backup(dst_conn)
        dst_conn.close()
        src_conn.close()
        os.replace(tmp_path, dst_db)
        for ext in ("-wal", "-shm"):
            wal_f = dst_db + ext
            if os.path.exists(wal_f):
                try:
                    os.unlink(wal_f)
                except OSError:
                    pass
    except Exception:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def cmd_agy_merge_db(src_db: str, dst_db: str) -> int:
    if not os.path.isfile(src_db) or not os.path.isfile(dst_db):
        return 0
    try:
        if os.path.samefile(src_db, dst_db):
            return 0
    except OSError:
        pass

    _wal_checkpoint(src_db)
    try:
        conn = sqlite3.connect(dst_db, timeout=15.0)
        cur = conn.cursor()
        cur.execute("ATTACH DATABASE ? AS src", (src_db,))
        try:
            cur.execute(
                "INSERT OR IGNORE INTO main.conversation_summaries "
                "SELECT * FROM src.conversation_summaries"
            )
        except Exception:
            cur.execute('PRAGMA main.table_info("conversation_summaries")')
            dst_cols = {r[1] for r in cur.fetchall()}
            cur.execute('PRAGMA src.table_info("conversation_summaries")')
            src_cols = [r[1] for r in cur.fetchall()]
            common = [c for c in src_cols if c in dst_cols]
            if common:
                cols_sql = ", ".join('"' + c.replace('"', '""') + '"' for c in common)
                cur.execute(
                    f"INSERT OR IGNORE INTO main.conversation_summaries ({cols_sql}) "
                    f"SELECT {cols_sql} FROM src.conversation_summaries"
                )
        conn.commit()
        conn.close()
    except Exception:
        pass
    return 0


def cmd_agy_sync_db(pool_db: str, local_db: str, push_only: bool = False) -> int:
    """Keep per-alias local DB synchronized with pool DB without cross-dir WAL symlinks."""
    if os.path.islink(local_db):
        _wal_checkpoint(local_db)
        try:
            os.unlink(local_db)
        except OSError:
            pass
        for ext in ("-wal", "-shm"):
            wal_f = local_db + ext
            if os.path.exists(wal_f):
                try:
                    os.unlink(wal_f)
                except OSError:
                    pass

    local_exists = os.path.isfile(local_db)
    pool_exists = os.path.isfile(pool_db)

    if local_exists and pool_exists:
        cmd_agy_merge_db(local_db, pool_db)
        if not push_only:
            cmd_agy_merge_db(pool_db, local_db)
    elif local_exists and not pool_exists:
        _copy_sqlite_clean(local_db, pool_db)
    elif not local_exists and pool_exists and not push_only:
        _copy_sqlite_clean(pool_db, local_db)
    return 0


_AGY_SHARED_LIST_KEYS = ("trustedWorkspaces",)


def _read_json_dict(path: str) -> dict:
    if not path or not os.path.isfile(path):
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def _merge_str_lists(*lists) -> list[str]:
    seen = set()
    merged = []
    for lst in lists:
        if not isinstance(lst, list):
            continue
        for item in lst:
            if isinstance(item, str) and item not in seen:
                seen.add(item)
                merged.append(item)
    return merged


def cmd_agy_sync_settings(pool_settings: str, local_settings: str, push_only: bool = False) -> int:
    """Sync shared workspace settings (trustedWorkspaces) while keeping model/provider isolated per alias."""
    local_exists = os.path.isfile(local_settings)
    pool_exists = os.path.isfile(pool_settings)

    local_data = _read_json_dict(local_settings)
    pool_data = _read_json_dict(pool_settings)

    # 1. Push shared list keys from local -> pool (never leak model/modelProvider/etc. to pool)
    pool_changed = False
    for key in _AGY_SHARED_LIST_KEYS:
        if key in local_data or key in pool_data:
            merged = _merge_str_lists(pool_data.get(key, []), local_data.get(key, []))
            if pool_data.get(key) != merged or (not pool_exists and merged):
                pool_data[key] = merged
                pool_changed = True
    if pool_changed and pool_data:
        atomic_write_text(
            pool_settings,
            json.dumps(pool_data, ensure_ascii=False, indent=2) + "\n",
            mode=0o600,
        )

    # 2. Pull shared list keys from pool -> local (preserve all per-alias keys in local)
    if not push_only:
        local_changed = not local_exists
        for key in _AGY_SHARED_LIST_KEYS:
            if key in pool_data or key in local_data:
                merged = _merge_str_lists(local_data.get(key, []), pool_data.get(key, []))
                if local_data.get(key) != merged:
                    local_data[key] = merged
                    local_changed = True
        if local_changed:
            atomic_write_text(
                local_settings,
                json.dumps(local_data, ensure_ascii=False, indent=2) + "\n",
                mode=0o600,
            )
    return 0


def cmd_merge_jsonl(src_file: str, dst_file: str) -> int:
    """Merge JSONL files line-by-line preserving order and avoiding broken newlines."""
    seen = set()
    lines = []
    for fpath in (dst_file, src_file):
        if fpath and os.path.isfile(fpath):
            try:
                with open(fpath, "r", encoding="utf-8") as f:
                    for raw in f:
                        line = raw.strip()
                        if line and line not in seen:
                            seen.add(line)
                            lines.append(line)
            except Exception:
                pass
    content = "\n".join(lines) + ("\n" if lines else "")
    atomic_write_text(dst_file, content, mode=0o600)
    return 0


def cmd_catalog_count(catalog_path: str) -> int:
    try:
        with open(catalog_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        models = data.get("models", [])
        print(len(models) if isinstance(models, list) else 0)
    except Exception:
        print(0)
    return 0


def cmd_is_stale(target_path: str, ttl_seconds: int, ref_path: Optional[str] = None) -> int:
    """Exit 0 if target_path does not exist, is older than ttl_seconds, or older than ref_path."""
    if not os.path.isfile(target_path):
        return 0
    try:
        mtime = os.path.getmtime(target_path)
        if ttl_seconds >= 0 and (time.time() - mtime) >= ttl_seconds:
            return 0
        if ref_path and os.path.isfile(ref_path) and os.path.getmtime(ref_path) > mtime:
            return 0
        return 1
    except OSError:
        return 0


def cmd_realpath(path: str) -> int:
    print(os.path.realpath(path))
    return 0


def cmd_copy_merge_dir(src_dir: str, dst_dir: str) -> int:
    """Portable non-clobbering recursive directory copy (Linux & macOS)."""
    if not os.path.isdir(src_dir):
        return 0
    os.makedirs(dst_dir, exist_ok=True)
    for root, dirs, files in os.walk(src_dir):
        rel = os.path.relpath(root, src_dir)
        target_root = dst_dir if rel == "." else os.path.join(dst_dir, rel)
        os.makedirs(target_root, exist_ok=True)
        for d in dirs:
            os.makedirs(os.path.join(target_root, d), exist_ok=True)
        for fname in files:
            src_f = os.path.join(root, fname)
            dst_f = os.path.join(target_root, fname)
            if not os.path.exists(dst_f):
                try:
                    shutil.copy2(src_f, dst_f)
                except Exception:
                    pass
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="AI CLI Helper Auth & Utility CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("codex-email")
    p.add_argument("auth_file")

    p = sub.add_parser("codex-mode")
    p.add_argument("auth_file")

    p = sub.add_parser("codex-write-apikey")
    p.add_argument("auth_file")
    p.add_argument("api_key")

    p = sub.add_parser("codex-dismiss-version")
    p.add_argument("version_json")

    p = sub.add_parser("claude-email")
    p.add_argument("files", nargs="+")

    p = sub.add_parser("google-email")
    p.add_argument("token_file")
    p.add_argument("--no-network", action="store_true")

    p = sub.add_parser("agy-merge-db")
    p.add_argument("src_db")
    p.add_argument("dst_db")

    p = sub.add_parser("agy-sync-db")
    p.add_argument("pool_db")
    p.add_argument("local_db")
    p.add_argument("--push-only", action="store_true")

    p = sub.add_parser("agy-sync-settings")
    p.add_argument("pool_settings")
    p.add_argument("local_settings")
    p.add_argument("--push-only", action="store_true")

    p = sub.add_parser("merge-jsonl")
    p.add_argument("src_file")
    p.add_argument("dst_file")

    p = sub.add_parser("catalog-count")
    p.add_argument("catalog_file")

    p = sub.add_parser("is-stale")
    p.add_argument("target_file")
    p.add_argument("ttl_seconds", type=int)
    p.add_argument("ref_file", nargs="?")

    p = sub.add_parser("realpath")
    p.add_argument("path")

    p = sub.add_parser("copy-merge-dir")
    p.add_argument("src_dir")
    p.add_argument("dst_dir")

    args = parser.parse_args()
    if args.cmd == "codex-email":
        return cmd_codex_email(args.auth_file)
    if args.cmd == "codex-mode":
        return cmd_codex_mode(args.auth_file)
    if args.cmd == "codex-write-apikey":
        return cmd_codex_write_apikey(args.auth_file, args.api_key)
    if args.cmd == "codex-dismiss-version":
        return cmd_codex_dismiss_version(args.version_json)
    if args.cmd == "claude-email":
        return cmd_claude_email(args.files)
    if args.cmd == "google-email":
        return cmd_google_email(args.token_file, no_network=args.no_network)
    if args.cmd == "agy-merge-db":
        return cmd_agy_merge_db(args.src_db, args.dst_db)
    if args.cmd == "agy-sync-db":
        return cmd_agy_sync_db(args.pool_db, args.local_db, push_only=args.push_only)
    if args.cmd == "agy-sync-settings":
        return cmd_agy_sync_settings(args.pool_settings, args.local_settings, push_only=args.push_only)
    if args.cmd == "merge-jsonl":
        return cmd_merge_jsonl(args.src_file, args.dst_file)
    if args.cmd == "catalog-count":
        return cmd_catalog_count(args.catalog_file)
    if args.cmd == "is-stale":
        return cmd_is_stale(args.target_file, args.ttl_seconds, args.ref_file)
    if args.cmd == "realpath":
        return cmd_realpath(args.path)
    if args.cmd == "copy-merge-dir":
        return cmd_copy_merge_dir(args.src_dir, args.dst_dir)
    return 1


if __name__ == "__main__":
    sys.exit(main())
