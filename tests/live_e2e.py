"""Live-buffer integration: python3 tests/live_e2e.py /path/to/live-capable/tandem.

Exercises this checkout directly, without applying the companion's staged patch.
"""

import concurrent.futures
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

BINARY = str(Path(sys.argv.pop(1)).resolve())
PLUGIN = str(Path(__file__).resolve().parents[1])


class LiveBufferTest(unittest.TestCase):
    def setUp(self):
        self.nvim = shutil.which("nvim")
        if self.nvim is None:
            self.skipTest("Neovim is required")
        temporary = tempfile.TemporaryDirectory(
            prefix="td-live-", dir=os.environ.get("TANDEM_TEST_TMPDIR", "/tmp")
        )
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name)
        self.root = self.base / "repo"
        self.root.mkdir()
        (self.root / "a.txt").write_text("base\n", encoding="utf-8")
        (self.root / "b.txt").write_text("other\n", encoding="utf-8")
        self.argv = [
            BINARY,
            "--root",
            str(self.root),
            "--state-home",
            str(self.base / "s"),
        ]
        daemon = subprocess.Popen(
            self.argv + ["serve"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE
        )
        self.addCleanup(self.stop, daemon)
        self.until(lambda: daemon.poll() is not None or self.cli("status").get("ok"))
        self.assertIsNone(daemon.poll(), "daemon failed to start")
        self.sockets, self.editors = [], []
        for index, filename in enumerate(("a.txt", "b.txt")):
            socket = str(self.base / f"e{index}.sock")
            self.sockets.append(socket)
            config = {
                "command": BINARY,
                "root": str(self.root),
                "state_home": str(self.base / "s"),
                "live_buffers": True,
            }
            setup = (
                "vim.opt.swapfile=false; vim.opt.autoread=true; "
                "vim.opt.runtimepath:append(" + json.dumps(PLUGIN) + "); "
                "vim.cmd.edit(" + json.dumps(str(self.root / filename)) + "); "
                "require('tandem').setup(vim.json.decode("
                + json.dumps(json.dumps(config))
                + "))"
            )
            editor = subprocess.Popen(
                [
                    self.nvim,
                    "--headless",
                    "-u",
                    "NONE",
                    "-i",
                    "NONE",
                    "-n",
                    "--listen",
                    socket,
                    "-c",
                    "lua " + setup,
                ],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
            )
            self.editors.append(editor)
            self.addCleanup(self.stop, editor)
            self.until(
                lambda: self.lua(index, "return require('tandem').status().connected")
            )
        self.assertTrue(all(e["live_buffers"] for e in self.cli("status")["editors"]))

    def stop(self, process):
        if process.poll() is None:
            process.terminate()
        try:
            process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate(timeout=5)

    def until(self, predicate):
        deadline = time.monotonic() + 8
        last_error = None
        while time.monotonic() < deadline:
            try:
                if predicate():
                    return
            except (subprocess.SubprocessError, OSError, ValueError) as error:
                last_error = error
            time.sleep(0.025)
        self.fail(f"condition never became true: {last_error}")

    def cli(self, *args):
        result = subprocess.run(
            self.argv + list(args), capture_output=True, text=True, timeout=5
        )
        if not result.stdout:
            # Startup polling may reach the CLI before the daemon binds its socket.
            raise ValueError(result.stderr)
        return json.loads(result.stdout)

    def lua(self, editor, code):
        expression = (
            "luaeval("
            + json.dumps(
                "vim.json.encode((function() " + code + " end)())", ensure_ascii=False
            )
            + ")"
        )
        result = subprocess.run(
            [self.nvim, "--server", self.sockets[editor], "--remote-expr", expression],
            capture_output=True,
            text=True,
            timeout=5,
            check=True,
        )
        return json.loads(result.stdout)

    def open_file(self, editor, filename):
        self.lua(
            editor,
            "vim.cmd.edit(" + json.dumps(str(self.root / filename)) + "); return true",
        )

    def replace(self, editor, content):
        self.lua(
            editor,
            "local s = " + json.dumps(content, ensure_ascii=False) + "; "
            "local l=vim.split(s,'\\n',{plain=true}); "
            "if s:sub(-1)=='\\n' then table.remove(l) end; "
            "vim.api.nvim_buf_set_lines(0,0,-1,false,l); "
            "vim.bo.endofline=s:sub(-1)=='\\n'; return true",
        )

    def content(self, editor=0):
        return self.lua(
            editor,
            "return table.concat(vim.api.nvim_buf_get_lines(0,0,-1,false),'\\n')"
            " .. (vim.bo.endofline and '\\n' or '')",
        )

    def write(self, revision, content, path="a.txt"):
        with tempfile.NamedTemporaryFile(
            mode="w", encoding="utf-8", dir=self.base
        ) as proposal:
            proposal.write(content)
            proposal.flush()
            return self.cli(
                "write", path, "--expect", revision, "--content-file", proposal.name
            )

    def test_dirty_snapshot_merge_undo_and_explicit_save(self):
        self.replace(0, "human draft\nkeep\nagent target\n")
        snapshot = self.cli("read", "a.txt")
        self.assertEqual(snapshot["content"], self.content())
        self.assertTrue(snapshot["revision"].startswith("live:"))
        self.replace(0, "human continued\nkeep\nagent target\n")
        self.lua(0, "vim.api.nvim_win_set_cursor(0,{2,2}); return true")
        result = self.write(snapshot["revision"], "human draft\nkeep\nagent done\n")
        self.assertTrue(result["ok"], result)
        self.assertFalse(result["saved"])
        self.assertEqual(self.content(), "human continued\nkeep\nagent done\n")
        self.assertEqual(self.lua(0, "return vim.api.nvim_win_get_cursor(0)"), [2, 2])
        self.assertTrue(self.lua(0, "return vim.bo.modified"))
        self.assertEqual((self.root / "a.txt").read_text(), "base\n")
        self.lua(0, "vim.cmd.undo(); return true")
        self.assertEqual(self.content(), "human continued\nkeep\nagent target\n")
        self.lua(0, "vim.cmd.redo(); vim.cmd.write(); return true")
        self.assertEqual(
            (self.root / "a.txt").read_text(), "human continued\nkeep\nagent done\n"
        )

    def test_conflict_is_atomic_and_snapshot_is_path_bound(self):
        self.replace(0, "first\nsecond\nthird\n")
        base = self.cli("read", "a.txt")
        self.replace(0, "human\nsecond\nthird\n")
        result = self.write(base["revision"], "agent\nsecond\nother edit\n")
        self.assertEqual(result["error"]["code"], "stale_revision")
        self.assertEqual(self.content(), "human\nsecond\nthird\n")
        result = self.write(base["revision"], "wrong file\n", "b.txt")
        self.assertEqual(result["error"]["code"], "stale_revision")

    def test_parallel_agents_merge_and_peer_draft_is_untouched(self):
        self.replace(0, "first\nmiddle\nlast\n")
        base = self.cli("read", "a.txt")
        self.open_file(1, "a.txt")
        self.replace(1, "independent peer draft\n")
        with concurrent.futures.ThreadPoolExecutor() as pool:
            writes = [
                pool.submit(self.write, base["revision"], value)
                for value in ("FIRST\nmiddle\nlast\n", "first\nmiddle\nLAST\n")
            ]
            for future in writes:
                result = future.result()
                self.assertTrue(result["ok"], result)
        self.assertEqual(self.content(), "FIRST\nmiddle\nLAST\n")
        self.assertEqual(self.content(1), "independent peer draft\n")
        self.assertEqual((self.root / "a.txt").read_text(), "base\n")

    def test_unicode_refinement_and_insert_delete_mapping(self):
        for base, current, proposal, expected in [
            ("α = 1; ω = 2\n", "α = 10; ω = 2\n", "α = 1; Ω = 2\n", "α = 10; Ω = 2\n"),
            (
                "α\nremove\nanchor\nω\n",
                "prefix\nα\nremove\nanchor\nω\n",
                "α\nanchor\nΩ\n",
                "prefix\nα\nanchor\nΩ\n",
            ),
        ]:
            self.replace(0, base)
            snapshot = self.cli("read", "a.txt")
            self.replace(0, current)
            result = self.write(snapshot["revision"], proposal)
            self.assertTrue(result["ok"], result)
            self.assertEqual(self.content(), expected)

    def test_eviction_reload_and_unload_invalidate_snapshots(self):
        snapshot = self.cli("read", "a.txt")
        for _ in range(65):
            self.cli("read", "a.txt")
        self.assertEqual(
            self.write(snapshot["revision"], "old\n")["error"]["code"], "stale_revision"
        )
        for command in ("edit!", "bwipeout!"):
            snapshot = self.cli("read", "a.txt")
            self.lua(0, "vim.cmd(" + json.dumps(command) + "); return true")
            self.open_file(0, "a.txt")
            self.assertEqual(
                self.write(snapshot["revision"], "old\n")["error"]["code"],
                "stale_revision",
            )

    def test_save_and_formatter_changes_participate_in_merge(self):
        self.replace(0, "first\nkeep\nlast\n")
        snapshot = self.cli("read", "a.txt")
        self.lua(
            0,
            "vim.api.nvim_create_autocmd('BufWritePre',{buffer=0,once=true,"
            "callback=function() vim.api.nvim_buf_set_lines(0,0,1,false,{'formatted'}) end}); "
            "vim.cmd.write(); return true",
        )
        result = self.write(snapshot["revision"], "first\nkeep\nLAST\n")
        self.assertTrue(result["ok"], result)
        self.assertEqual(self.content(), "formatted\nkeep\nLAST\n")
        self.assertEqual((self.root / "a.txt").read_text(), "formatted\nkeep\nlast\n")

    def test_reconnect_invalidates_pinned_revision(self):
        snapshot = self.cli("read", "a.txt")
        self.lua(0, "vim.cmd('TandemReconnect'); return true")
        self.until(lambda: len(self.cli("status")["editors"]) == 1)
        self.until(lambda: self.lua(0, "return require('tandem').status().connected"))
        self.assertEqual(
            self.write(snapshot["revision"], "old\n")["error"]["code"], "stale_revision"
        )
        self.assertTrue(
            self.write(self.cli("read", "a.txt")["revision"], "fresh\n")["ok"]
        )

    def test_disconnected_draft_blocks_and_is_not_rerouted(self):
        self.replace(0, "unsaved\n")
        snapshot = self.cli("read", "a.txt")
        self.editors[0].kill()
        self.editors[0].wait(timeout=5)
        self.until(lambda: len(self.cli("status")["editors"]) == 1)
        self.assertEqual(
            self.write(snapshot["revision"], "proposal\n")["error"]["code"],
            "stale_revision",
        )
        result = self.cli("read", "a.txt", "--timeout-ms", "100")
        self.assertEqual(result["error"]["code"], "busy")
        self.assertEqual((self.root / "a.txt").read_text(), "base\n")

    def test_new_empty_unicode_and_no_eol_files_stay_off_disk(self):
        for name, content in [
            ("new.txt", "new draft\n"),
            ("empty.txt", ""),
            ("unicode.txt", "λ\n"),
            ("no-eol.txt", "hello"),
        ]:
            snapshot = self.cli("read", name)
            result = self.write(snapshot["revision"], content, name)
            self.assertTrue(result["ok"], result)
            self.assertFalse(result["saved"])
            self.assertFalse((self.root / name).exists())
            self.assertEqual(self.cli("read", name)["content"], content)

    def test_multihunk_update_has_one_undo_step_and_no_save_hooks(self):
        self.replace(0, "one\nkeep\ntwo\n")
        snapshot = self.cli("read", "a.txt")
        self.lua(
            0,
            "vim.api.nvim_create_autocmd('BufWritePre',"
            "{callback=function() error('unexpected save') end}); return true",
        )
        result = self.write(snapshot["revision"], "ONE\nkeep\nTWO\n")
        self.assertTrue(result["ok"], result)
        self.lua(0, "vim.cmd.undo(); return true")
        self.assertEqual(self.content(), "one\nkeep\ntwo\n")


if __name__ == "__main__":
    unittest.main()
