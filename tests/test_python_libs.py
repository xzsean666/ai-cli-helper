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


if __name__ == "__main__":
    unittest.main(verbosity=2)
