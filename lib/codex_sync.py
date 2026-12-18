#!/usr/bin/env python3
"""
Codex Workspace Synchronizer

Synchronizes sessions, rollouts, threads, databases, config, and skills
between an alias-isolated CODEX_HOME and a shared data pool (e.g. shared-data).
Ensures that all aliases (e.g. codexa, codexb, codexh) share the exact same
workspace and session history while preserving per-alias authentication isolation.
"""

import datetime
import glob
import json
import math
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tomllib


def is_file_open_by_process(path: str) -> bool:
    """Check if a file or directory is actively opened by any process."""
    if not os.path.exists(path):
        return False

    if os.path.isdir("/proc"):
        try:
            real_p = os.path.realpath(path)
            for proc in os.listdir("/proc"):
                if not proc.isdigit():
                    continue
                fd_dir = os.path.join("/proc", proc, "fd")
                if not os.path.isdir(fd_dir):
                    continue
                try:
                    for fd in os.listdir(fd_dir):
                        fd_path = os.path.join(fd_dir, fd)
                        try:
                            if os.path.islink(fd_path) and os.path.realpath(fd_path) == real_p:
                                return True
                        except Exception:
                            pass
                except Exception:
                    pass
        except Exception:
            pass
        return False

    # Fallback for macOS / BSD without /proc
    lsof_bin = shutil.which("lsof")
    if lsof_bin:
        try:
            res = subprocess.run(
                [lsof_bin, "-t", path],
                capture_output=True,
                text=True,
                timeout=2,
            )
            return res.returncode == 0 and bool(res.stdout.strip())
        except Exception:
            pass
    return False


def read_toml(path: str) -> dict:
    if not os.path.exists(path):
        return {}
    try:
        with open(path, "rb") as f:
            return tomllib.load(f)
    except Exception:
        return {}


_BARE_KEY_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def _format_toml_key(key: str) -> str:
    if _BARE_KEY_RE.match(key):
        return key
    return json.dumps(key, ensure_ascii=False)


def _format_toml_value(val) -> str:
    if isinstance(val, bool):
        return "true" if val else "false"
    if isinstance(val, int):
        return str(val)
    if isinstance(val, float):
        if math.isnan(val):
            return "nan"
        if math.isinf(val):
            return "inf" if val > 0 else "-inf"
        return repr(val)
    if isinstance(val, (datetime.datetime, datetime.date, datetime.time)):
        return val.isoformat()
    if isinstance(val, str):
        return json.dumps(val, ensure_ascii=False)
    if isinstance(val, list):
        return "[" + ", ".join(_format_toml_value(item) for item in val) + "]"
    if isinstance(val, dict):
        pairs = [f"{_format_toml_key(str(k))} = {_format_toml_value(v)}" for k, v in val.items()]
        return "{ " + ", ".join(pairs) + " }"
    return json.dumps(str(val), ensure_ascii=False)


def _is_array_of_tables(val) -> bool:
    return isinstance(val, list) and len(val) > 0 and all(isinstance(x, dict) for x in val)


def _emit_toml_table(
    lines: list[str], data: dict, prefix: str = "", emit_header: bool = True
) -> None:
    scalars = []
    subtables = []
    array_tables = []

    for k, v in data.items():
        if isinstance(v, dict):
            subtables.append((str(k), v))
        elif _is_array_of_tables(v):
            array_tables.append((str(k), v))
        else:
            scalars.append((str(k), v))

    if emit_header and prefix and (scalars or (not subtables and not array_tables)):
        if lines:
            lines.append("")
        lines.append(f"[{prefix}]")

    for k, v in scalars:
        lines.append(f"{_format_toml_key(k)} = {_format_toml_value(v)}")

    for k, items in array_tables:
        header = f"{prefix}.{_format_toml_key(k)}" if prefix else _format_toml_key(k)
        for item in items:
            if lines:
                lines.append("")
            lines.append(f"[[{header}]]")
            _emit_toml_table(lines, item, prefix=header, emit_header=False)

    for k, sub in subtables:
        sub_prefix = f"{prefix}.{_format_toml_key(k)}" if prefix else _format_toml_key(k)
        _emit_toml_table(lines, sub, prefix=sub_prefix, emit_header=True)


def serialize_toml(data: dict) -> str:
    lines: list[str] = []
    _emit_toml_table(lines, data)
    return "\n".join(lines).strip() + ("\n" if lines else "")


def write_toml(data: dict, path: str):
    content = serialize_toml(data)
    tmp_path = path + f".tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        f.write(content)
    os.replace(tmp_path, path)


def _deep_merge_toml(dst: dict, src: dict, overwrite_leaf: bool = False) -> dict:
    merged = dict(dst)
    for k, v in src.items():
        if k in merged and isinstance(merged[k], dict) and isinstance(v, dict):
            merged[k] = _deep_merge_toml(merged[k], v, overwrite_leaf=(k == "projects" or overwrite_leaf))
        elif k not in merged or overwrite_leaf:
            merged[k] = v
    return merged


def merge_config_toml(src_path: str, dst_path: str):
    dst_data = read_toml(dst_path)
    src_data = read_toml(src_path)
    if not dst_data and not src_data:
        return

    merged = _deep_merge_toml(dst_data, src_data, overwrite_leaf=False)
    write_toml(merged, dst_path)


def merge_session_index(src_path: str, dst_path: str):
    records = {}
    for fpath in [dst_path, src_path]:
        if os.path.isfile(fpath):
            try:
                with open(fpath, "r", encoding="utf-8") as f:
                    for line in f:
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            data = json.loads(line)
                            sid = data.get("id")
                            if sid:
                                if sid in records:
                                    cur_time = records[sid].get("updated_at", "")
                                    new_time = data.get("updated_at", "")
                                    if new_time >= cur_time:
                                        if (
                                            new_time == cur_time
                                            and not data.get("thread_name")
                                            and records[sid].get("thread_name")
                                        ):
                                            pass
                                        else:
                                            records[sid] = data
                                else:
                                    records[sid] = data
                        except Exception:
                            pass
            except Exception:
                pass

    sorted_records = sorted(records.values(), key=lambda x: x.get("updated_at", ""))
    tmp_path = dst_path + f".tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        for r in sorted_records:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")
    os.replace(tmp_path, dst_path)


def merge_history_jsonl(src_path: str, dst_path: str):
    seen = set()
    lines = []
    for fpath in [dst_path, src_path]:
        if os.path.isfile(fpath):
            try:
                with open(fpath, "r", encoding="utf-8") as f:
                    for line in f:
                        line_stripped = line.strip()
                        if line_stripped and line_stripped not in seen:
                            seen.add(line_stripped)
                            lines.append(line_stripped)
            except Exception:
                pass
    tmp_path = dst_path + f".tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8") as f:
        for line_item in lines:
            f.write(line_item + "\n")
    os.replace(tmp_path, dst_path)


def _quote_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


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
    """Checkpoint src_db and atomically copy via SQLite backup API."""
    if not os.path.isfile(src_db):
        return
    _wal_checkpoint(src_db)
    os.makedirs(os.path.dirname(os.path.abspath(dst_db)), exist_ok=True)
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
    except Exception as e:
        sys.stderr.write(f"[WARN] Failed to copy sqlite {src_db} to {dst_db}: {e}\n")
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _merge_threads_table(cur: sqlite3.Cursor) -> bool:
    """Dynamically upsert threads table using intersecting columns across schemas."""
    cur.execute('PRAGMA main.table_info("threads")')
    dst_info = cur.fetchall()
    cur.execute('PRAGMA src.table_info("threads")')
    src_info = cur.fetchall()

    dst_cols = {row[1] for row in dst_info}
    src_cols = [row[1] for row in src_info]
    common_cols = [c for c in src_cols if c in dst_cols]
    pk_cols = [row[1] for row in sorted(dst_info, key=lambda r: r[5]) if row[5] > 0]

    if not common_cols or not pk_cols or not all(pk in common_cols for pk in pk_cols):
        return False

    non_pk_cols = [c for c in common_cols if c not in pk_cols]
    cols_sql = ", ".join(_quote_ident(c) for c in common_cols)
    pk_sql = ", ".join(_quote_ident(c) for c in pk_cols)

    if non_pk_cols:
        set_sql = ", ".join(f"{_quote_ident(c)} = excluded.{_quote_ident(c)}" for c in non_pk_cols)
        where_sql = (
            'WHERE excluded."updated_at" >= main."threads"."updated_at"'
            if "updated_at" in common_cols
            else ""
        )
        sql = (
            f'INSERT INTO main."threads" ({cols_sql}) '
            f'SELECT {cols_sql} FROM src."threads" WHERE true '
            f"ON CONFLICT({pk_sql}) DO UPDATE SET {set_sql} {where_sql};"
        )
    else:
        sql = (
            f'INSERT OR IGNORE INTO main."threads" ({cols_sql}) '
            f'SELECT {cols_sql} FROM src."threads";'
        )

    cur.execute(sql)
    return True


def merge_sqlite(src_path: str, dst_path: str):
    if not os.path.isfile(src_path) or not os.path.isfile(dst_path):
        return
    try:
        if os.path.samefile(src_path, dst_path):
            return
    except Exception:
        pass

    _wal_checkpoint(src_path)
    try:
        conn = sqlite3.connect(dst_path, timeout=15.0)
        cur = conn.cursor()
        cur.execute("PRAGMA journal_mode=WAL;")
        cur.execute("PRAGMA synchronous=NORMAL;")
        cur.execute("ATTACH DATABASE ? AS src;", (src_path,))

        tables = [
            r[0]
            for r in cur.execute(
                "SELECT name FROM src.sqlite_master WHERE type='table'"
            ).fetchall()
        ]
        for table in tables:
            if table in ("sqlite_sequence", "sqlite_stat1", "sqlite_stat4", "_sqlx_migrations"):
                continue

            if table == "threads":
                try:
                    if _merge_threads_table(cur):
                        continue
                except Exception:
                    pass

            qtable = _quote_ident(table)
            try:
                cur.execute(f"INSERT OR IGNORE INTO main.{qtable} SELECT * FROM src.{qtable};")
            except Exception:
                try:
                    cur.execute(f"PRAGMA main.table_info({qtable})")
                    dst_cols = {r[1] for r in cur.fetchall()}
                    cur.execute(f"PRAGMA src.table_info({qtable})")
                    src_cols = [r[1] for r in cur.fetchall()]
                    common_cols = [c for c in src_cols if c in dst_cols]
                    if common_cols:
                        cols_str = ", ".join(_quote_ident(c) for c in common_cols)
                        cur.execute(
                            f"INSERT OR IGNORE INTO main.{qtable} ({cols_str}) "
                            f"SELECT {cols_str} FROM src.{qtable};"
                        )
                except Exception:
                    pass

        conn.commit()
        conn.close()
    except Exception as e:
        sys.stderr.write(f"[WARN] Failed to merge sqlite {src_path} into {dst_path}: {e}\n")


def safe_symlink(target: str, link_name: str):
    try:
        if os.path.islink(link_name):
            if os.path.realpath(link_name) == os.path.realpath(target):
                return
            os.unlink(link_name)
        elif os.path.lexists(link_name):
            if os.path.isdir(link_name):
                shutil.rmtree(link_name)
            else:
                os.unlink(link_name)
        os.symlink(target, link_name)
    except Exception as e:
        sys.stderr.write(f"[WARN] Failed to link {link_name} -> {target}: {e}\n")


def sync_workspace(pool_dir: str, codex_home: str):
    pool_dir = os.path.abspath(pool_dir)
    codex_home = os.path.abspath(codex_home)
    if pool_dir == codex_home:
        return

    os.makedirs(pool_dir, exist_ok=True)
    os.makedirs(codex_home, exist_ok=True)

    # 1. Shared directories
    shared_dirs = [
        "rollouts",
        "archived_rollouts",
        "sessions",
        "skills",
        "thread-writer-locks",
        "shell_snapshots",
    ]
    for d in shared_dirs:
        p_dir = os.path.join(pool_dir, d)
        c_dir = os.path.join(codex_home, d)
        os.makedirs(p_dir, exist_ok=True)

        if os.path.islink(c_dir):
            if os.path.realpath(c_dir) != os.path.realpath(p_dir):
                safe_symlink(p_dir, c_dir)
        elif os.path.isdir(c_dir):
            try:
                shutil.copytree(c_dir, p_dir, dirs_exist_ok=True)
                shutil.rmtree(c_dir)
            except Exception as e:
                sys.stderr.write(f"[WARN] Error moving dir {c_dir} to {p_dir}: {e}\n")
            safe_symlink(p_dir, c_dir)
        else:
            safe_symlink(p_dir, c_dir)

    # 2. session_index.jsonl
    p_sidx = os.path.join(pool_dir, "session_index.jsonl")
    c_sidx = os.path.join(codex_home, "session_index.jsonl")
    if not os.path.exists(p_sidx):
        open(p_sidx, "a", encoding="utf-8").close()

    if os.path.islink(c_sidx):
        if os.path.realpath(c_sidx) != os.path.realpath(p_sidx):
            safe_symlink(p_sidx, c_sidx)
    elif os.path.isfile(c_sidx):
        merge_session_index(c_sidx, p_sidx)
        try:
            os.unlink(c_sidx)
        except Exception:
            pass
        safe_symlink(p_sidx, c_sidx)
    else:
        safe_symlink(p_sidx, c_sidx)

    # 3. history.jsonl
    p_hist = os.path.join(pool_dir, "history.jsonl")
    c_hist = os.path.join(codex_home, "history.jsonl")
    if not os.path.exists(p_hist):
        open(p_hist, "a", encoding="utf-8").close()

    if os.path.islink(c_hist):
        if os.path.realpath(c_hist) != os.path.realpath(p_hist):
            safe_symlink(p_hist, c_hist)
    elif os.path.isfile(c_hist):
        merge_history_jsonl(c_hist, p_hist)
        try:
            os.unlink(c_hist)
        except Exception:
            pass
        safe_symlink(p_hist, c_hist)
    else:
        safe_symlink(p_hist, c_hist)

    # 4. config.toml
    p_cfg = os.path.join(pool_dir, "config.toml")
    c_cfg = os.path.join(codex_home, "config.toml")
    if os.path.islink(c_cfg):
        if os.path.realpath(c_cfg) != os.path.realpath(p_cfg):
            safe_symlink(p_cfg, c_cfg)
    elif os.path.isfile(c_cfg):
        if os.path.exists(p_cfg):
            merge_config_toml(c_cfg, p_cfg)
        else:
            try:
                shutil.copy2(c_cfg, p_cfg)
            except Exception:
                pass
        try:
            os.unlink(c_cfg)
        except Exception:
            pass
        safe_symlink(p_cfg, c_cfg)
    else:
        if os.path.exists(p_cfg):
            safe_symlink(p_cfg, c_cfg)

    # 5. installation_id & .sandbox_migration
    for meta_file in ["installation_id", ".sandbox_migration"]:
        p_meta = os.path.join(pool_dir, meta_file)
        c_meta = os.path.join(codex_home, meta_file)
        if os.path.islink(c_meta):
            if os.path.realpath(c_meta) != os.path.realpath(p_meta):
                safe_symlink(p_meta, c_meta)
        elif os.path.isfile(c_meta):
            if not os.path.exists(p_meta):
                try:
                    shutil.copy2(c_meta, p_meta)
                except Exception:
                    pass
            try:
                os.unlink(c_meta)
            except Exception:
                pass
            safe_symlink(p_meta, c_meta)
        else:
            if os.path.exists(p_meta):
                safe_symlink(p_meta, c_meta)

    # 6. SQLite databases (*.sqlite)
    # Keep per-CODEX_HOME local DB copies synchronized with the pool DB instead of
    # symlinking *.sqlite across directories (prevents WAL -wal/-shm split-brain).
    all_dbs = set()
    for f in glob.glob(os.path.join(pool_dir, "*.sqlite")):
        all_dbs.add(os.path.basename(f))
    for f in glob.glob(os.path.join(codex_home, "*.sqlite")):
        all_dbs.add(os.path.basename(f))

    for db_name in sorted(all_dbs):
        p_db = os.path.join(pool_dir, db_name)
        c_db = os.path.join(codex_home, db_name)

        if os.path.islink(c_db):
            _wal_checkpoint(c_db)
            try:
                os.unlink(c_db)
                for ext in ("-wal", "-shm"):
                    wal_f = c_db + ext
                    if os.path.exists(wal_f):
                        os.unlink(wal_f)
            except Exception as e:
                sys.stderr.write(f"[WARN] Error migrating symlinked db {c_db}: {e}\n")
            if os.path.isfile(p_db) and not os.path.exists(c_db):
                _copy_sqlite_clean(p_db, c_db)
            continue

        if os.path.isfile(c_db):
            is_open = is_file_open_by_process(c_db)
            if os.path.isfile(p_db):
                merge_sqlite(c_db, p_db)
                if not is_open:
                    _copy_sqlite_clean(p_db, c_db)
                else:
                    merge_sqlite(p_db, c_db)
            else:
                _copy_sqlite_clean(c_db, p_db)
        else:
            if os.path.isfile(p_db):
                _copy_sqlite_clean(p_db, c_db)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: codex_sync.py <pool_dir> <codex_home>")
        sys.exit(1)
    sync_workspace(sys.argv[1], sys.argv[2])
