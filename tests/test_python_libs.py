#!/usr/bin/env python3
import base64
import json
import os
import sqlite3
import sys
import tempfile
import time
import tomllib
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO_ROOT, "lib"))

import auth
import catalog
import codex_sync


class TestCodexSync(unittest.TestCase):
    def test_toml_roundtrip_nested_arrays_and_projects(self):
        sample = {
            "model": "gpt-5.6-terra",
            "approval_policy": "never",
            "sandbox_workspace_write": {
                "writable_roots": ["/tmp/a", "/ssd0/git/proj"],
                "network_access": True,
            },
            "projects": {
                "/ssd0/git/ai-cli-helper": {"trust_level": "trusted"},
                '/tmp/quote"dir': {"trust_level": "untrusted"},
            },
            "mcp_servers": {
                "github": {
                    "command": "npx",
                    "args": ["-y", "@modelcontextprotocol/server-github"],
                    "env": {"GITHUB_TOKEN": "abc\"123"},
                }
            },
        }
        with tempfile.TemporaryDirectory() as td:
            path = os.path.join(td, "config.toml")
            codex_sync.write_toml(sample, path)
            parsed = codex_sync.read_toml(path)
            self.assertEqual(parsed, sample)

    def test_merge_config_toml_preserves_nested_and_merges_projects(self):
        with tempfile.TemporaryDirectory() as td:
            dst = os.path.join(td, "dst.toml")
            src = os.path.join(td, "src.toml")
            codex_sync.write_toml(
                {
                    "model": "gpt-6-astra",
                    "projects": {"/repo/a": {"trust_level": "trusted"}},
                    "mcp_servers": {"s1": {"command": "cmd1", "args": ["a", "b"]}},
                },
                dst,
            )
            codex_sync.write_toml(
                {
                    "model": "gpt-5.6-terra",
                    "projects": {"/repo/b": {"trust_level": "trusted"}},
                    "mcp_servers": {
                        "s1": {"command": "other"},
                        "s2": {"command": "cmd2", "args": ["x"]},
                    },
                },
                src,
            )
            codex_sync.merge_config_toml(src, dst)
            merged = codex_sync.read_toml(dst)
            self.assertEqual(merged["model"], "gpt-6-astra")
            self.assertIn("/repo/a", merged["projects"])
            self.assertIn("/repo/b", merged["projects"])
            self.assertEqual(merged["mcp_servers"]["s1"]["args"], ["a", "b"])
            self.assertEqual(merged["mcp_servers"]["s2"]["command"], "cmd2")

    def test_merge_sqlite_dynamic_columns(self):
        with tempfile.TemporaryDirectory() as td:
            dst_db = os.path.join(td, "dst.sqlite")
            src_db = os.path.join(td, "src.sqlite")

            c_dst = sqlite3.connect(dst_db)
            c_dst.execute(
                "CREATE TABLE threads (id TEXT PRIMARY KEY, updated_at INTEGER, title TEXT, extra_col TEXT)"
            )
            c_dst.execute(
                "INSERT INTO threads VALUES ('t1', 100, 'old title', 'keep')"
            )
            c_dst.commit()
            c_dst.close()

            # src schema has fewer columns (simulating schema drift)
            c_src = sqlite3.connect(src_db)
            c_src.execute(
                "CREATE TABLE threads (id TEXT PRIMARY KEY, updated_at INTEGER, title TEXT)"
            )
            c_src.execute("INSERT INTO threads VALUES ('t1', 200, 'new title')")
            c_src.execute("INSERT INTO threads VALUES ('t2', 150, 'second')")
            c_src.commit()
            c_src.close()

            codex_sync.merge_sqlite(src_db, dst_db)

            c_check = sqlite3.connect(dst_db)
            rows = dict(
                (r[0], (r[1], r[2]))
                for r in c_check.execute("SELECT id, updated_at, title FROM threads").fetchall()
            )
            c_check.close()
            self.assertEqual(rows["t1"], (200, "new title"))
            self.assertEqual(rows["t2"], (150, "second"))

    def test_sync_workspace_creates_symlinks_and_merges(self):
        with tempfile.TemporaryDirectory() as td:
            pool = os.path.join(td, "pool")
            chome = os.path.join(td, "codex_home")
            os.makedirs(os.path.join(chome, "sessions"), exist_ok=True)
            with open(os.path.join(chome, "sessions", "s1.json"), "w") as f:
                f.write("{}")
            with open(os.path.join(chome, "history.jsonl"), "w") as f:
                f.write('{"a":1}\n')
            codex_sync.sync_workspace(pool, chome)
            self.assertTrue(os.path.islink(os.path.join(chome, "sessions")))
            self.assertTrue(os.path.isfile(os.path.join(pool, "sessions", "s1.json")))
            self.assertTrue(os.path.islink(os.path.join(chome, "history.jsonl")))

    def test_toml_array_of_tables_nested_subtables(self):
        sample = {
            "items": [
                {"name": "first", "meta": {"enabled": True, "count": 2}},
                {"name": "second", "meta": {"enabled": False, "count": 5}},
            ]
        }
        with tempfile.TemporaryDirectory() as td:
            path = os.path.join(td, "arr.toml")
            codex_sync.write_toml(sample, path)
            parsed = codex_sync.read_toml(path)
            self.assertEqual(parsed, sample)

    def test_sync_workspace_sqlite_local_copy_and_wal_migration(self):
        with tempfile.TemporaryDirectory() as td:
            pool = os.path.join(td, "pool")
            chome = os.path.join(td, "codex_home")
            os.makedirs(pool, exist_ok=True)
            os.makedirs(chome, exist_ok=True)

            p_db = os.path.join(pool, "state.sqlite")
            c_db = os.path.join(chome, "state.sqlite")

            cp = sqlite3.connect(p_db)
            cp.execute("PRAGMA journal_mode=WAL;")
            cp.execute("CREATE TABLE threads (id TEXT PRIMARY KEY, updated_at INTEGER, title TEXT)")
            cp.execute("INSERT INTO threads VALUES ('t1', 100, 'from pool')")
            cp.commit()
            cp.close()

            # Simulate legacy symlinked state.sqlite
            os.symlink(p_db, c_db)
            codex_sync.sync_workspace(pool, chome)

            # Should now be a real local file, not a symlink
            self.assertFalse(os.path.islink(c_db))
            self.assertTrue(os.path.isfile(c_db))

            # Add local update in chome and verify bidirectional sync
            cc = sqlite3.connect(c_db)
            cc.execute("INSERT INTO threads VALUES ('t2', 200, 'from local')")
            cc.commit()
            cc.close()

            codex_sync.sync_workspace(pool, chome)
            cp_chk = sqlite3.connect(p_db)
            rows = dict((r[0], r[2]) for r in cp_chk.execute("SELECT id, updated_at, title FROM threads").fetchall())
            cp_chk.close()
            self.assertEqual(rows, {"t1": "from pool", "t2": "from local"})


class TestCatalog(unittest.TestCase):
    def test_filter_dedup_and_sort(self):
        raw = [
            "text-embedding-3-large",
            "gpt-5.6-terra",
            "gpt-6-sol",
            "gpt-6-sol",
            "grok-4",
            "claude-sonnet-5",
            "whisper-1",
        ]
        res = catalog.filter_and_sort_models(raw, default_model="gpt-5.6-terra")
        self.assertEqual(res[0], "gpt-5.6-terra")
        self.assertEqual(res[1], "gpt-6-sol")
        self.assertNotIn("text-embedding-3-large", res)
        self.assertNotIn("whisper-1", res)
        self.assertEqual(len(res), 4)

    def test_generate_catalog_with_explicit_models(self):
        with tempfile.TemporaryDirectory() as td:
            out = os.path.join(td, "cat.json")
            ok = catalog.generate_catalog(
                base_url=None,
                api_key=None,
                output_path=out,
                default_model="custom-model",
                explicit_models=["custom-model", "gpt-6-astra", "exp-review"],
                alias="test",
            )
            self.assertTrue(ok)
            with open(out, "r", encoding="utf-8") as f:
                data = json.load(f)
            models = data["models"]
            self.assertEqual(len(models), 3)
            self.assertEqual(models[0]["slug"], "custom-model")
            vis_map = {m["slug"]: m["visibility"] for m in models}
            self.assertEqual(vis_map["exp-review"], "hide")
            self.assertEqual(vis_map["custom-model"], "list")


class TestAuthHelper(unittest.TestCase):
    def test_codex_write_and_read_apikey(self):
        with tempfile.TemporaryDirectory() as td:
            f = os.path.join(td, "auth'with\"special.json")
            secret = 'sk-test-"quote\\slash'
            auth.cmd_codex_write_apikey(f, secret)
            with open(f, "r", encoding="utf-8") as fp:
                d = json.load(fp)
            self.assertEqual(d["OPENAI_API_KEY"], secret)
            self.assertEqual(d["auth_mode"], "apikey")

    def test_codex_jwt_email_extraction(self):
        payload = base64.urlsafe_b64encode(
            json.dumps({"email": "dev@example.com"}).encode("utf-8")
        ).decode("utf-8").rstrip("=")
        jwt = f"hdr.{payload}.sig"
        with tempfile.TemporaryDirectory() as td:
            f = os.path.join(td, "auth.json")
            with open(f, "w", encoding="utf-8") as fp:
                json.dump({"auth_mode": "chatgpt", "tokens": {"id_token": jwt}}, fp)
            # Capture stdout via redirect
            from io import StringIO
            from contextlib import redirect_stdout

            buf = StringIO()
            with redirect_stdout(buf):
                rc = auth.cmd_codex_email(f)
            self.assertEqual(rc, 0)
            self.assertEqual(buf.getvalue().strip(), "dev@example.com")

    def test_is_stale_ttl_and_ref_file(self):
        with tempfile.TemporaryDirectory() as td:
            target = os.path.join(td, "cache.json")
            ref = os.path.join(td, "provider.sh")
            self.assertEqual(auth.cmd_is_stale(target, 3600), 0)  # missing -> stale
            with open(target, "w") as f:
                f.write("{}")
            self.assertEqual(auth.cmd_is_stale(target, 3600), 1)  # fresh
            with open(ref, "w") as f:
                f.write("#")
            os.utime(target, (time.time() - 100, time.time() - 100))
            os.utime(ref, (time.time(), time.time()))
            self.assertEqual(auth.cmd_is_stale(target, 3600, ref), 0)  # ref newer -> stale

    def test_agy_sync_db_and_merge_jsonl(self):
        with tempfile.TemporaryDirectory() as td:
            pool_db = os.path.join(td, "pool.db")
            local_db = os.path.join(td, "local.db")

            c1 = sqlite3.connect(pool_db)
            c1.execute("CREATE TABLE conversation_summaries (id TEXT PRIMARY KEY, title TEXT)")
            c1.execute("INSERT INTO conversation_summaries VALUES ('c1', 'pool conv')")
            c1.commit()
            c1.close()

            os.symlink(pool_db, local_db)
            auth.cmd_agy_sync_db(pool_db, local_db)
            self.assertFalse(os.path.islink(local_db))
            self.assertTrue(os.path.isfile(local_db))

            c2 = sqlite3.connect(local_db)
            c2.execute("INSERT INTO conversation_summaries VALUES ('c2', 'local conv')")
            c2.commit()
            c2.close()
            auth.cmd_agy_sync_db(pool_db, local_db, push_only=True)

            c_chk = sqlite3.connect(pool_db)
            ids = sorted(r[0] for r in c_chk.execute("SELECT id FROM conversation_summaries").fetchall())
            c_chk.close()
            self.assertEqual(ids, ["c1", "c2"])

            src_jsonl = os.path.join(td, "src.jsonl")
            dst_jsonl = os.path.join(td, "dst.jsonl")
            # Intentionally omit trailing newline
            with open(dst_jsonl, "w", encoding="utf-8") as f:
                f.write('{"id":1}')
            with open(src_jsonl, "w", encoding="utf-8") as f:
                f.write('{"id":1}\n{"id":2}')
            auth.cmd_merge_jsonl(src_jsonl, dst_jsonl)
            with open(dst_jsonl, "r", encoding="utf-8") as f:
                lines = [json.loads(line) for line in f]
            self.assertEqual(lines, [{"id": 1}, {"id": 2}])

    def test_agy_sync_settings_isolates_model_and_merges_workspaces(self):
        with tempfile.TemporaryDirectory() as td:
            pool_cfg = os.path.join(td, "pool_settings.json")
            local_a = os.path.join(td, "a_settings.json")
            local_b = os.path.join(td, "b_settings.json")

            with open(pool_cfg, "w", encoding="utf-8") as f:
                json.dump({"model": "Pool Default", "trustedWorkspaces": ["/repo/1"]}, f)
            with open(local_a, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "model": "Model A",
                        "modelProvider": "gemini",
                        "trustedWorkspaces": ["/repo/1", "/repo/a"],
                    },
                    f,
                )
            with open(local_b, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "model": "Model B",
                        "trustedWorkspaces": ["/repo/b"],
                    },
                    f,
                )

            auth.cmd_agy_sync_settings(pool_cfg, local_a)
            auth.cmd_agy_sync_settings(pool_cfg, local_b)
            auth.cmd_agy_sync_settings(pool_cfg, local_a)

            with open(pool_cfg, "r", encoding="utf-8") as f:
                p = json.load(f)
            with open(local_a, "r", encoding="utf-8") as f:
                a = json.load(f)
            with open(local_b, "r", encoding="utf-8") as f:
                b = json.load(f)

            # Pool never receives per-alias model/modelProvider
            self.assertEqual(p["model"], "Pool Default")
            self.assertNotIn("modelProvider", p)
            self.assertEqual(p["trustedWorkspaces"], ["/repo/1", "/repo/a", "/repo/b"])

            # Each alias keeps its own model/provider while receiving merged workspaces
            self.assertEqual(a["model"], "Model A")
            self.assertEqual(a["modelProvider"], "gemini")
            self.assertEqual(sorted(a["trustedWorkspaces"]), ["/repo/1", "/repo/a", "/repo/b"])

            self.assertEqual(b["model"], "Model B")
            self.assertNotIn("modelProvider", b)
            self.assertEqual(sorted(b["trustedWorkspaces"]), ["/repo/1", "/repo/a", "/repo/b"])

            # push_only never mutates local_b
            with open(pool_cfg, "w", encoding="utf-8") as f:
                json.dump({"trustedWorkspaces": ["/repo/c"]}, f)
            auth.cmd_agy_sync_settings(pool_cfg, local_b, push_only=True)
            with open(local_b, "r", encoding="utf-8") as f:
                b_after = json.load(f)
            self.assertNotIn("/repo/c", b_after["trustedWorkspaces"])
            with open(pool_cfg, "r", encoding="utf-8") as f:
                p_after = json.load(f)
            self.assertIn("/repo/b", p_after["trustedWorkspaces"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
