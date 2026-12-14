"""Black-box, offline checks (loopback fixtures only). Run: zig build test-cli."""

import base64
import http.server
import json
import os
import queue
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_PI = ROOT / "zig-out" / "bin" / ("pi.exe" if os.name == "nt" else "pi")
PI = Path(os.environ.get("PI_TEST_BIN", DEFAULT_PI)).resolve()


# A one-pixel PNG. Deliberately a data fixture rather than a URL or a user file.
PIXEL = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
IMAGE = {"type": "image", "mimeType": "image/png", "data": PIXEL}


def terminal_settings(slave):
    import sys
    import termios
    if sys.platform == "darwin":
        # Restoring ICANON via TCSANOW marks PENDIN in XNU. FIONREAD
        # settles this deferred line-discipline work without consuming or
        # flushing input. Compare the full settings, not a masked lflag.
        # https://github.com/apple-oss-distributions/xnu/blob/main/bsd/kern/tty.c
        import fcntl
        fcntl.ioctl(slave, termios.FIONREAD, b"\0" * 4)
    return termios.tcgetattr(slave)


def drain_ready_tail(output, read, *, now=time.monotonic):
    """Drain a nonblocking reader. Do not wait for EOF on a held slave."""
    deadline = now() + 1
    remaining = 1024 * 1024
    while now() < deadline:
        try:
            chunk = read(min(4096, remaining + 1))
        except BlockingIOError:
            return
        if not chunk:
            return
        if len(chunk) > remaining:
            raise AssertionError("unexpected PTY tail over 1 MiB")
        output.extend(chunk)
        remaining -= len(chunk)
    raise AssertionError("PTY tail did not drain within one second")


def collect_fullscreen_pty(child, master, slave, output, keys, resume):
    import select
    import termios
    deadline = time.monotonic() + 8
    sent = False
    while child.poll() is None and time.monotonic() < deadline:
        if select.select([master], [], [], .05)[0]:
            output.extend(os.read(master, 4096))
        ready = b"Filter:" in output if resume else output.endswith(b"> ") and b"session entries" in output
        if (not sent and ready
                and not termios.tcgetattr(slave)[3] & (termios.ICANON | termios.ECHO)):
            os.write(master, keys)
            sent = True
    # A successful wait tells us the writer exited, not that the last
    # redraw and command result have already been read. Keep slave open
    # for the existing terminal-restoration check and drain only pending
    # bytes. Don't send keys, sleep, wait for EOF, or retry the command.
    status = child.poll()
    if status is not None:
        blocking = os.get_blocking(master)
        os.set_blocking(master, False)
        try:
            drain_ready_tail(output, lambda size: os.read(master, size))
        finally:
            os.set_blocking(master, blocking)
    return status


class Cli(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        # Project matching is deliberately lexical. Use the physical cwd
        # spelling the child actually sees (macOS /var -> /private/var).
        self.root = Path(sandbox.name).resolve(strict=True)
        self.store = self.root / "sessions"
        self.agent = self.root / "agent"
        # No developer credentials, global Pi state, or real provider endpoints.
        inherit = ("SYSTEMROOT", "WINDIR", "PATH", "PATHEXT", "COMSPEC", "LANG")
        self.env = {k: v for k, v in os.environ.items() if k.upper() in inherit}
        self.env.update(
            HOME=str(self.root),
            USERPROFILE=str(self.root),
            TMP=str(self.root),
            TEMP=str(self.root),
            TMPDIR=str(self.root),
            PI_AGENT_DIR=str(self.agent),
            PI_SESSION_DIR=str(self.store),
        )
        self.script = self.root / "answers.json"
        self.answers("hello", "second", "third", "fourth")

    def answers(self, *answers):
        items = [{"content": x} if isinstance(x, str) else x for x in answers]
        self.script.write_text(json.dumps(items), encoding="utf-8")

    def pi(self, *args, stdin="", ok=True, mock=True, cwd=None):
        flags = ["--offline", "--mock-script", str(self.script)] if mock else []
        p = subprocess.run(
            [PI, *flags, *args], cwd=self.root if cwd is None else cwd, env=self.env,
            encoding="utf-8", capture_output=True, input=stdin, timeout=20,
        )
        if ok:
            self.assertEqual(p.returncode, 0, p.stderr + p.stdout)
            self.assertNotIn("leaked", p.stderr)
        else:
            self.assertNotEqual(p.returncode, 0, p.stdout)
        return p

    @staticmethod
    def rows(path):
        return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines()]

    @staticmethod
    def markdown(path, content):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8", newline="\n")

    def test_archives_preserve_truncation_and_refuse_pending_or_deferred_replay(self):
        source = self.root / "incoming.jsonl"
        rows = [
            {"type": "session", "version": 3, "id": "example", "cwd": "."},
            {"type": "message", "id": "q", "parentId": None, "message": {"role": "user", "content": "hello"}},
            {"type": "message", "id": "a", "parentId": "q", "message": {
                "role": "assistant", "stopReason": "length", "content": "partial output"}},
        ]
        def store():
            self.markdown(source, "\n".join(map(json.dumps, rows)))

        store()
        native = self.root / "native.jsonl"
        self.pi("--convert-tree", source, native, mock=False)
        self.assertEqual(self.rows(native)[-1]["stopReason"], "length")
        result = self.root / "result.jsonl"
        self.pi("--export-jsonl", native, result, mock=False)
        self.assertEqual(self.rows(result)[-1]["message"]["stopReason"], "length")
        self.pi("--export", native, "view.html", mock=False)
        self.assertIn("(output truncated)", (self.root / "view.html").read_text(encoding="utf-8"))

        for status in ("pending", "deferred", "unknown"):
            with self.subTest(status=status):
                rows[-1]["message"]["stopReason"] = status
                store()
                before = source.read_bytes()
                p = self.pi("--export-jsonl", source, "not-emitted.jsonl", mock=False, ok=False)
                expected = "UnsupportedStopReason" if status == "unknown" else "IncompleteProviderSession"
                self.assertIn(expected, p.stderr)
                self.assertFalse((self.root / "not-emitted.jsonl").exists())
                self.assertEqual(before, source.read_bytes())
        self.pi("--session-leaf", "q", "--export-jsonl", source, "earlier.jsonl", mock=False)
        self.assertEqual(self.rows(self.root / "earlier.jsonl")[-1]["id"], "q")

    def test_replay_partial_tool_branch_is_inert_and_completes_only_missing_links(self):
        source = self.root / "pi-v3.jsonl"
        rows = [
            {"type": "session", "version": 3, "id": "example", "cwd": "/example"},
            {"type": "message", "id": "q", "parentId": None, "message": {"role": "user", "content": "original"}},
            {"type": "message", "id": "a", "parentId": "q", "message": {"role": "assistant", "content": [
                {"type": "toolCall", "id": "one", "name": "read", "arguments": {"path": "a"}},
                {"type": "toolCall", "id": "two", "name": "write", "arguments": {"path": "never.txt", "content": "no"}}]}},
            {"type": "message", "id": "partial", "parentId": "a", "message": {
                "role": "toolResult", "toolCallId": "one", "toolName": "read", "content": "existing"}},
            {"type": "message", "id": "failed", "parentId": "partial", "message": {
                "role": "assistant", "stopReason": "aborted", "content": "never forward"}},
            {"type": "message", "id": "sibling", "parentId": "partial", "message": {
                "role": "toolResult", "toolCallId": "two", "toolName": "write", "content": "other branch"}},
        ]
        self.markdown(source, "\n".join(map(json.dumps, rows)))
        before = source.read_bytes()
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "ok"}}]})])
        self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                "--session-leaf", "failed", "--fork", source, "--session-id", "safe",
                "--read-only", "-p", "continue", mock=False)
        history = seen[0][2]["messages"]
        self.assertEqual([m["role"] for m in history], ["system", "user", "assistant", "tool", "tool", "user"])
        self.assertEqual([m["content"] for m in history[-3:]], ["existing", "No result provided", "continue"])
        self.assertEqual(history[-2]["tool_call_id"], "two")
        self.assertNotIn("never forward", json.dumps(history))
        self.assertNotIn("other branch", json.dumps(history))
        self.assertEqual(source.read_bytes(), before)
        self.assertFalse((self.root / "never.txt").exists())
        branch, = self.store.glob("*.jsonl")
        self.assertNotIn("No result provided", branch.read_text())

    def test_replay_unmatched_result_stops_before_a_provider_request(self):
        source = self.root / "bad.jsonl"
        self.markdown(source, "\n".join(map(json.dumps, [
            {"type": "header", "id": "q", "cwd": "."},
            {"type": "message", "id": "x", "role": "tool", "toolCallId": "bad", "content": "rejected"},
        ])))
        before = source.read_bytes()
        url, seen = self.endpoint([])
        p = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy", "--session", source,
                    "-p", "skip", mock=False, ok=False)
        self.assertIn("UnmatchedToolResult", p.stderr)
        self.assertEqual(seen, [])
        self.assertEqual(source.read_bytes(), before)

    def test_labelled_tree_navigation_keeps_metadata_out_of_provider_context(self):
        result = self.pi("-i", "--session-id", "review", stdin=(
            "root\n/label m2 Preflight \u2605\nleft\n/label m4 private label\n/tree m2\nright\n/labels\n/quit\n"))
        self.assertIn("m2  Preflight \u2605", result.stdout)
        self.assertIn("m4  private label", result.stdout)
        info, tree, stats, archive, queued, refused, cleared, switched, active = self.rpc(
            {"type": "get_labels"}, {"type": "get_tree"}, {"type": "get_session_stats"},
            {"type": "export_jsonl", "outputPath": "marked.jsonl"},
            {"type": "steer", "message": "not for the other branch"},
            {"type": "set_leaf", "entryId": "m4"}, {"type": "clear_queue"},
            {"type": "set_leaf", "entryId": "m4"}, {"type": "get_messages"},
            flags=("--session-id", "review"))
        self.assertEqual(len(info["data"]["labels"]), 2)
        label = info["data"]["labels"][0]
        self.assertEqual(label["entryId"], "m2")
        self.assertEqual(label["label"], "Preflight \u2605")
        self.assertRegex(label["labelTimestamp"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        node = tree["data"]["tree"][0]["children"][0]
        self.assertEqual(node["label"], label["label"])
        self.assertEqual(node["labelTimestamp"], label["labelTimestamp"])
        self.assertEqual(stats["data"]["totalMessages"], 6)
        self.assertTrue(archive["success"])
        self.assertEqual(refused["error"], "PendingMessages")
        self.assertEqual(switched["data"]["leafId"], "m4")
        self.assertIn("left", json.dumps(active))
        self.assertNotIn("right", json.dumps(active))
        self.assertNotIn("label", json.dumps(active))
        src = self.root / "marked.jsonl"
        exported = self.rows(src)
        self.assertEqual(exported[-1]["type"], "label")
        self.assertEqual(exported[-1]["targetId"], "m2")
        self.assertNotIn("private label", json.dumps(exported))
        imported, = self.rpc({"type": "get_labels"}, flags=("--session", src))
        self.assertEqual(imported["data"]["labels"], [label])
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "ok"}}]})])
        self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                "--session-id", "review", "--no-tools", "-p", "next", mock=False)
        payload = json.dumps(seen[0][2])
        self.assertIn("left", payload)
        self.assertNotIn("Preflight", payload)
        self.assertNotIn("private label", payload)
        self.assertNotIn("right", payload)

    def test_label_clear_and_invalid_values_leave_tree_and_leaf_intact(self):
        self.pi("-p", "q", "--session-id", "labelled")
        requests = [{"type": "set_entry_label", "entryId": "m1", "label": label}
                    for label in ("baseline", "x"*257, "a\nb", " \t", "a\u202eb", 2)]
        rows = self.rpc(*requests, {"type": "set_leaf", "entryId": "bad"},
                        {"type": "get_labels"}, {"type": "get_state"},
                        {"type": "set_entry_label", "entryId": "m1", "label": None},
                        {"type": "get_labels"}, flags=("--session-id", "labelled"))
        self.assertTrue(rows[0]["success"])
        self.assertEqual([r["error"] for r in rows[1:6]], ["InvalidLabel"] * 5)
        self.assertEqual(rows[6]["error"], "UnknownEntry")
        self.assertEqual(rows[7]["data"]["labels"][0]["label"], "baseline")
        self.assertEqual(rows[8]["data"]["messageCount"], 2)
        self.assertEqual(rows[-1]["data"]["labels"], [])
        metadata = self.pi("-i", "--session-id", "labelled", stdin="/labels\n/quit\n")
        self.assertIn("No labels", metadata.stdout)

    def test_explicit_message_tree_conversion_preserves_forks_selection_and_global_metadata(self):
        source = self.root / "source.jsonl"
        self.pi("-i", "--no-tools", "--session", source, "--name", "review",
                stdin="root\n/label m2 shared\nold\n/label m4 previous\n/tree m2\nnew\n/tree m4\n/quit\n")
        original = source.read_bytes()
        self.pi("--convert-tree", source, "all.jsonl", mock=False)
        archive = self.root / "all.jsonl"
        rows = self.rows(archive)
        self.assertEqual(rows[0]["version"], 3)
        self.assertEqual(rows[-1]["type"], "session_info")
        self.assertEqual(rows[-1]["name"], "review")
        messages = {e["id"]: e for e in rows if e["type"] == "message"}
        self.assertEqual(len(messages), 6)
        self.assertEqual(messages["m3"]["parentId"], "m2")
        self.assertEqual(messages["m5"]["parentId"], "m2")
        self.assertEqual({row["label"] for row in rows if row["type"] == "label"}, {"previous", "shared"})
        self.pi("--export-jsonl", archive, "active.jsonl", mock=False)
        active = self.rows(self.root / "active.jsonl")
        self.assertEqual([e["id"] for e in active if e["type"] == "message"], ["m1", "m2", "m3", "m4"])
        self.pi("--export-jsonl", archive, "--session-leaf", "m6", "sibling.jsonl", mock=False)
        sibling = self.rows(self.root / "sibling.jsonl")
        self.assertEqual([e["id"] for e in sibling if e["type"] == "message"], ["m1", "m2", "m5", "m6"])
        self.assertEqual([e["label"] for e in sibling if e["type"] == "label"], ["shared"])
        self.assertEqual(sibling[-1]["name"], "review")
        self.pi("--convert-tree", archive, "restored.jsonl", mock=False)
        restored = self.root / "restored.jsonl"
        out = self.rows(restored)
        self.assertEqual(out[0]["tipId"], "m4")
        self.assertEqual([e["id"] for e in out[1:]], list(messages))
        self.assertEqual(out[4]["piZigLabel"], "previous")
        self.assertEqual(out[5]["parentId"], "m2")
        self.pi("--convert-tree", archive, source, mock=False, ok=False)
        self.pi("--convert-tree", source, archive, mock=False, ok=False)
        self.pi("--convert-tree", archive, "--session-leaf", "m4", "invalid.jsonl", mock=False, ok=False)
        self.pi("--convert-tree", archive, "--export-jsonl", archive, "invalid.jsonl", mock=False, ok=False)
        self.assertFalse((self.root / "invalid.jsonl").exists())
        self.assertEqual(source.read_bytes(), original)
        self.assertEqual(rows, self.rows(archive))

    def test_tree_conversion_collapses_only_inert_parent_links_and_never_runs_imported_actions(self):
        source = self.root / "external.jsonl"
        rows = [
            {"type": "session", "version": 3, "id": "example", "cwd": "/archive"},
            {"type": "message", "id": "a", "parentId": None, "message": {"role": "user", "content": "branch one"}},
            {"type": "model_change", "id": "meta", "parentId": "a", "modelId": "ignore"},
            {"type": "message", "id": "b", "parentId": None, "message": {"role": "user", "content": "branch two"}},
            {"type": "message", "id": "bad", "parentId": "meta", "message": {"role": "assistant", "stopReason": "aborted",
                 "content": "skip-failed"}},
            {"type": "message", "id": "c", "parentId": "bad", "message": {
                "role": "assistant", "content": [{"type": "thinking", "thinking": "private-reasoning"},
                    {"type": "toolCall", "id": "prior", "name": "write", "arguments": {"path": "never", "content": "x"}}]}},
            {"type": "custom", "id": "ext", "parentId": "b", "data": "do-not-interpret"},
        ]
        self.markdown(source, "\n".join(map(json.dumps, rows)))
        self.pi("--convert-tree", source, "tree.jsonl", mock=False)
        native = self.rows(self.root / "tree.jsonl")
        self.assertEqual(native[0]["tipId"], "b")
        self.assertEqual([e["id"] for e in native[1:]], ["a", "b", "c"])
        self.assertIsNone(native[2].get("parentId"))
        self.assertEqual(native[3]["parentId"], "a")
        self.assertIn("prior", json.dumps(native))
        for hidden in ("private-reasoning", "do-not-interpret", "skip-failed"):
            self.assertNotIn(hidden, json.dumps(native))
        self.assertFalse((self.root / "never").exists())
        for kind in ("compaction", "context_edit", "branch_summary"):
            self.markdown(source, "\n".join(map(json.dumps, rows + [{"type": kind, "id": "end", "parentId": "a"}])))
            p = self.pi("--convert-tree", source, "blocked.jsonl", mock=False, ok=False)
            self.assertIn("TreeRequiresProjection", p.stderr)
            self.assertFalse((self.root / "blocked.jsonl").exists())
        self.markdown(source, "\n".join(map(json.dumps, rows + [{"type": "custom", "id": "empty", "parentId": None}])))
        p = self.pi("--convert-tree", source, "blocked.jsonl", mock=False, ok=False)
        self.assertIn("NoActiveMessage", p.stderr)
        self.assertFalse((self.root / "blocked.jsonl").exists())

    def test_pi_branch_listing_and_selection_keep_siblings_out_of_context(self):
        source = self.root / "upstream.jsonl"
        entries = [
            {"type": "session", "version": 3, "id": "external", "cwd": "/example"},
            {"type": "message", "id": "q", "parentId": None, "message": {"role": "user", "content": "question"}},
            {"type": "message", "id": "a", "parentId": "q", "message": {"role": "assistant", "content": "first"}},
            {"type": "context_edit", "id": "picked", "parentId": "a", "targetId": "q",
             "replacement": {"content": "edited only here"}},
            {"type": "message", "id": "b", "parentId": "q",
             "message": {"role": "assistant", "content": "other private branch"}},
        ]
        source.write_text("\n".join(map(json.dumps, entries)), encoding="utf-8")
        before = source.read_bytes()
        listing = self.pi("--list-branches", str(source), "--mode", "json", mock=False)
        self.assertEqual([json.loads(row) for row in listing.stdout.splitlines()], [
            {"entryId": "picked", "active": False, "leaf": True},
            {"entryId": "b", "active": True, "leaf": True}])
        self.assertNotIn("private", listing.stdout)
        self.pi("--session-leaf", "picked", "--export-jsonl", str(source), "chosen.jsonl", mock=False)
        chosen = (self.root / "chosen.jsonl").read_text(encoding="utf-8")
        self.assertIn("edited only here", chosen)
        self.assertNotIn("private", chosen)
        self.assertNotIn("question", chosen)
        self.pi("--session-leaf", "missing", "--session", str(source), "-p", "unused", ok=False)
        switched, messages = self.rpc(
            {"type": "switch_session", "sessionPath": str(source), "entryId": "picked"},
            {"type": "get_messages"}, flags=("--no-session",))
        self.assertTrue(switched["success"])
        self.assertIn("edited only here", json.dumps(messages))
        self.assertNotIn("other private branch", json.dumps(messages))
        self.pi("--session-leaf", "picked", "--fork", str(source), "--session-id", "New.1", "-p", "more")
        target, = self.store.glob("*.jsonl")
        forked = self.rows(target)
        # /private/var is the real temp directory on macOS. Validate the
        # entire source path, then check every other field for sibling text.
        self.assertEqual(Path(forked[0].pop("parentSession")), source)
        self.assertNotIn("private", json.dumps(forked))
        self.assertIn("edited only here", json.dumps(forked))
        self.assertEqual(forked[0]["id"], "New.1")
        self.assertEqual(source.read_bytes(), before)

    def test_pi_projection_missing_content_null_edits_and_compaction_positions(self):
        archive = self.root / "projection.jsonl"
        rows = [
            dict(type="session", version=3, id="pi", cwd="/archive"),
            dict(type="message", id="a", parentId=None, message={"role": "user"}),
            dict(type="message", id="b", parentId="a", message={"role": "assistant", "content": None}),
            dict(type="branch_summary", id="c", parentId="b", summary="hidden branch"),
            dict(type="compaction", id="d", parentId="c", summary="hidden checkpoint", firstKeptEntryId="a"),
            dict(type="message", id="e", parentId="d", message={"role": "bashExecution", "output": "hidden shell"}),
            dict(type="context_edit", id="f", parentId="e", targetId="c", replacement=None),
            dict(type="context_edit", id="g", parentId="f", targetId="d", replacement=None),
            dict(type="context_edit", id="h", parentId="g", targetId="e", replacement=None),
            dict(type="branch_summary", id="i", parentId="h", summary=""),
            dict(type="context_edit", id="j", parentId="i", targetId="a", replacement={"content": "restored"}),
        ]
        self.markdown(archive, "\n".join(map(json.dumps, rows)))
        before = archive.read_bytes()
        self.pi("--export-jsonl", archive, "out.jsonl", mock=False)
        result = self.rows(self.root / "out.jsonl")
        self.assertEqual([item["id"] for item in result[1:]], ["a", "b"])
        self.assertIn("restored", json.dumps(result))
        self.assertNotIn("hidden", json.dumps(result))
        self.assertEqual(archive.read_bytes(), before)
        for invalid in ({}, {"content": None}, {"content": False}):
            rows[-1]["replacement"] = invalid
            self.markdown(archive, "\n".join(map(json.dumps, rows)))
            failed = self.pi("--export-jsonl", archive, "bad.jsonl", mock=False, ok=False)
            self.assertIn("InvalidSession", failed.stderr)
            self.assertFalse((self.root / "bad.jsonl").exists())

    def test_pi_row_ids_timestamps_and_cursors_survive_edits_archive_and_append(self):
        source = self.root / "rows.jsonl"
        stamp = "2024-02-29T20:07:13.129Z"
        entries = [
            {"type": "session", "version": 3, "id": "external", "cwd": "."},
            {"type": "message", "id": "m57", "parentId": None, "timestamp": stamp,
             "message": {"role": "user", "content": "old", "timestamp": 2000}},
            {"type": "context_edit", "id": "metadata", "parentId": "m57", "targetId": "m57",
             "replacement": {"content": "adjusted"}},
            {"type": "message", "id": "sparse-uuid", "parentId": "metadata", "timestamp": "not-a-date",
             "message": {"role": "assistant", "timestamp": 23000, "durationMs": 123.75, "content": "existing"}},
            {"type": "label", "id": "marker", "parentId": "sparse-uuid", "targetId": "m57", "label": "pin"},
        ]
        self.markdown(source, "\n".join(map(json.dumps, entries)))
        before = source.read_bytes()
        self.pi("--session", source, "-p", "next")
        native, = self.store.glob("*.jsonl")
        tree, after, archived = self.rpc(
            {"type": "get_tree"}, {"type": "get_entries", "since": "m57"},
            {"type": "export_jsonl", "outputPath": "active.jsonl"}, flags=("--session", native))
        root, = tree["data"]["tree"]
        self.assertEqual((root["entry"]["id"], root["entry"]["timestamp"], root["label"]), ("m57", stamp, "pin"))
        self.assertEqual(root["entry"]["message"]["timestamp"], 2000)
        self.assertEqual(root["entry"]["message"]["content"][0]["text"], "adjusted")
        tail = after["data"]["entries"]
        self.assertEqual([e["id"] for e in tail], ["sparse-uuid", "m58", "m59"])
        self.assertEqual(tail[0]["parentId"], "m57")
        self.assertNotIn("durationMs", tail[1]["message"])
        self.assertEqual(tail[0]["message"]["durationMs"], 123.75)
        self.assertGreaterEqual(tail[2]["message"]["durationMs"], 0)
        self.assertEqual(tail[0]["timestamp"], "1970-01-01T00:00:23.000Z")
        self.assertRegex(tail[1]["timestamp"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$")
        self.assertTrue(archived["success"])
        again = self.rows(self.root / "active.jsonl")
        self.assertEqual((again[1]["id"], again[1]["timestamp"]), ("m57", stamp))
        self.assertEqual(again[-1]["targetId"], "m57")
        self.assertEqual(again[2]["message"]["durationMs"], 123.75)
        self.assertEqual(again[4]["message"]["durationMs"], tail[2]["message"]["durationMs"])
        self.pi("--session", native, "--export", "times.html", mock=False)
        self.assertIn("123.8 ms", (self.root / "times.html").read_text(encoding="utf-8"))
        for invalid in (-4, "123", True):
            entries[3]["message"]["durationMs"] = invalid
            self.markdown(self.root / "invalid.jsonl", "\n".join(map(json.dumps, entries)))
            failure = self.pi("--session", "invalid.jsonl", "--export", "bad.html", mock=False, ok=False)
            self.assertIn("InvalidDuration", failure.stderr)
            self.assertFalse((self.root / "bad.html").exists())
        self.assertEqual(source.read_bytes(), before)

    def test_native_session_leaf_creates_a_derived_branch_not_an_inplace_overwrite(self):
        self.pi("--session", "native.jsonl", "-i", stdin="parent\nleft\n/tree m2\nright\n/quit\n")
        path = self.root / "native.jsonl"
        original = path.read_bytes()
        leaves = self.pi("--list-branches", str(path), mock=False)
        self.assertIn("  m4", leaves.stdout)
        self.assertIn("* m6", leaves.stdout)
        self.pi("--session", str(path), "--session-leaf", "m4", "-p", "after selection")
        derived, = self.store.glob("*.jsonl")
        self.assertIn("left", derived.read_text())
        self.assertNotIn("right", derived.read_text())
        self.assertIn("after selection", derived.read_text())
        self.assertEqual(path.read_bytes(), original)
        self.pi("--session", "absent.jsonl", "--session-leaf", "m1", "-p", "skip", ok=False)
        self.assertFalse((self.root / "absent.jsonl").exists())

    def test_branch_listing_supports_legacy_ids_and_rejects_ambiguous_input(self):
        path = self.root / "legacy.jsonl"
        path.write_text('{"type":"session","id":"a","cwd":"."}\n'
                        '{"type":"message","message":{"role":"user","content":"secret"}}\n',
                        encoding="utf-8")
        self.assertEqual(self.pi("--list-branches", path, mock=False).stdout.strip(), "* legacy-1")
        path.write_text('{"type":"session","id":"a","cwd":".","version":3}\n'
                        '{"type":"message","id":"x","parentId":"x"}\n', encoding="utf-8")
        self.pi("--list-branches", path, mock=False, ok=False)
        self.pi("--session-leaf", "x", "-p", "skip", ok=False)
        self.pi("--list-branches", path, "--mode", "rpc", ok=False)

    def test_native_empty_root_never_reactivates_an_inactive_sibling(self):
        source = self.root / "root-position.jsonl"
        def save(tip):
            data = [dict(type="header", id="tree", cwd=str(self.root), tipId=tip),
                    dict(type="message", id="m1", parentId=None, role="user", content="abandoned"),
                    dict(type="message", id="m2", parentId="m1", role="assistant", content="private answer")]
            self.markdown(source, "\n".join(map(json.dumps, data)))
        for invalid in [False, {}, [], "", {"emptyRoot": False}, {"emptyRoot": 1},
                        {"emptyRoot": True, "other": True}]:
            save(invalid)
            self.pi("--list-branches", source, "--tree", mock=False, ok=False)
            self.pi("--view-session", source, mock=False, ok=False)
        save({"emptyRoot": True})
        original = source.read_bytes()
        for flag in [[], ["--tree"]]:
            out = self.pi("--mode", "json", "--list-branches", source, *flag, mock=False).stdout
            self.assertNotIn("abandoned", out)
            rows = list(map(json.loads, out.splitlines()))
            self.assertEqual([row["entryId"] for row in rows], ["m1", "m2"] if flag else ["m2"])
            self.assertFalse(any(row["active"] or row.get("onActivePath") for row in rows))
        out = self.pi("--view-session", source, mock=False).stdout
        self.assertNotIn("abandoned", out)
        self.assertNotIn("private answer", out)
        selected = self.pi("--view-session", source, "--session-leaf", "m2", mock=False).stdout
        self.assertIn("private answer", selected)
        self.assertEqual(source.read_bytes(), original)

    def test_branch_topology_all_nodes_multiple_roots_internal_tip_and_private_payloads(self):
        path = self.root / "tree.jsonl"
        special = 'id"\n\t* forged\x1b[2J\x7f\x85\u202e😀'
        values = [("root", None), ("a", "root"), ("other", None), ("a2", "a"),
                  ("sibling", "root"), (special, "a"), ("tail", "other")]
        data = [{"type": "header", "id": "private-id", "tipId": "a", "cwd": "private-path"}]
        data.extend({"type": "message", "id": name, "parentId": parent,
                     "role": "user", "content": "private-turn", "piZigLabel": "private-label"}
                    for name, parent in values)
        original = ("\r\n".join(map(json.dumps, data)) + "\r\n").encode()
        path.write_bytes(original)
        output = self.pi("--list-branches", path, "--tree", "--mode", "json", mock=False).stdout
        self.assertNotIn("private", output)
        self.assertNotIn("\x1b", output)
        self.assertNotIn("\u202e", output)
        rows = [json.loads(line) for line in output.splitlines()]
        self.assertEqual(len(rows), len(values))
        for row, (name, parent), depth in zip(rows, values, [0, 1, 0, 2, 1, 2, 1]):
            count = sum(p == name for _, p in values)
            self.assertEqual(row, {"entryId": name, "parentId": parent, "depth": depth,
                                   "childCount": count, "active": name == "a", "leaf": count == 0,
                                   "onActivePath": name in ("root", "a")})
        plain = self.pi("--tree", "--list-branches", path, mock=False).stdout
        self.assertIn('. "root" parent=null depth=0 children=2', plain)
        self.assertIn('* "a" parent="root" depth=1 children=2', plain)
        self.assertEqual(len(plain.splitlines()), 7)
        short = self.pi("--list-branches", path, mock=False).stdout
        self.assertEqual(len(short.splitlines()), 5)
        for text in (plain, short):
            for hidden in ("private", "\x1b", "\x7f", "\u202e", "\n* forged"):
                self.assertNotIn(hidden, text)
        self.assertEqual(path.read_bytes(), original)
        self.pi("--tree", mock=False, ok=False)
        for extra in (("--session-leaf", "a"), ("--session", path), ("--mode", "rpc"),
                      ("--list-models",), ("--view-session", path), ("--session-stats", path),
                      ("-p",), ("--mode", "json", "--event-format", "pi")):
            self.pi("--list-branches", path, "--tree", *extra, mock=False, ok=False)
        self.assertEqual(path.read_bytes(), original)

    def test_branch_topology_legacy_archive_and_structural_validation(self):
        path = self.root / "tree.jsonl"
        def load(*data, ok=True):
            path.write_text("\n".join(map(json.dumps, data)), encoding="utf-8")
            return self.pi("--list-branches", path, "--tree", "--mode", "json", mock=False, ok=ok).stdout
        legacy = {"type": "session", "id": "header"}
        self.assertEqual(load(legacy), "")
        row = {"type": "message", "message": {"role": "assistant", "content": "private"}}
        nodes = [json.loads(line) for line in load(legacy, row, row, row).splitlines()]
        self.assertEqual([n["entryId"] for n in nodes], ["legacy-1", "legacy-2", "legacy-3"])
        self.assertEqual([n["parentId"] for n in nodes], [None, "legacy-1", "legacy-2"])
        self.assertTrue(all(n["onActivePath"] for n in nodes))
        pi = dict(legacy, version=3)
        root = dict(row, id="r", parentId=None)
        metadata = {"type": "label", "id": "a", "parentId": "r", "label": "private-label"}
        sibling = {"type": "compaction", "id": "b", "parentId": "r", "summary": "private-summary"}
        output = load(pi, root, metadata, sibling)
        self.assertNotIn("private", output)
        nodes = [json.loads(line) for line in output.splitlines()]
        self.assertEqual([n["onActivePath"] for n in nodes], [True, False, True])
        self.assertEqual([n["active"] for n in nodes], [False, False, True])
        for invalid in (root, dict(row, id="x"), dict(row, id="x", parentId="x"),
                        dict(row, id="x", parentId="unknown"), pi, {"type":"message","id":3}):
            self.assertEqual(load(pi, root, invalid, ok=False), "")
        self.assertEqual(load({"type":"header", "id":"h", "tipId":"missing"}, root, ok=False), "")

    def test_branch_topology_matches_independent_walk_of_large_forest(self):
        import random
        rng = random.Random(21536)
        path = self.root / "dense-tree.jsonl"
        count = 4500
        parents = [None if i == 0 or i % 127 == 0 else rng.randrange(i) for i in range(count)]
        children = [0] * count
        for parent in parents:
            if parent is not None:
                children[parent] += 1
        tip = 17
        def path_to_root(i):
            chain = []
            while i is not None:
                chain.append(i)
                i = parents[i]
            return chain
        active_path = set(path_to_root(tip))
        with path.open("w", encoding="utf-8") as stream:
            print(json.dumps({"type":"header", "id":"h", "tipId":str(tip)}), file=stream)
            for i, p in enumerate(parents):
                print(json.dumps({"type":"message", "id":str(i),
                                  "parentId":None if p is None else str(p)}), file=stream)
        output = self.pi("--tree", "--list-branches", path, "--mode", "json", mock=False).stdout
        rows = [json.loads(line) for line in output.splitlines()]
        self.assertEqual(count, len(rows))
        for i, node in enumerate(rows):
            self.assertEqual((node["entryId"], node["depth"], node["childCount"], node["onActivePath"],
                              node["active"], node["leaf"]),
                             (str(i), len(path_to_root(i)) - 1, children[i], i in active_path,
                              i == tip, children[i] == 0))

    def test_exact_session_ids_create_resume_and_fork_without_prefix_or_case_confusion(self):
        for name in ("Review-1.0", "Review", "review", "CON", "label.jsonl"):
            self.pi("--session-id", name, "-p", "first-" + name)
        sessions = {self.rows(path)[0]["id"]: path for path in self.store.glob("*.jsonl")}
        self.assertEqual(set(sessions), {"Review-1.0", "Review", "review", "CON", "label.jsonl"})
        self.assertFalse((self.root / "label.jsonl").exists())
        self.pi("--session-id", "Review", "-p", "new-turn")
        self.assertIn("new-turn", sessions["Review"].read_text())
        for name in ("Review-1.0", "review"):
            self.assertNotIn("new-turn", sessions[name].read_text())
        before = sessions["Review"].read_bytes()
        self.pi("--session-id", "Branch.A", "--fork", "Review", "-p", "fork-turn")
        branch = next(path for path in self.store.glob("*.jsonl") if self.rows(path)[0]["id"] == "Branch.A")
        self.assertIn("new-turn", branch.read_text())
        self.assertIn("fork-turn", branch.read_text())
        self.assertIn("SessionIdTaken", self.pi("--session-id", "Review", "--fork", "review",
                                                "-p", "should-fail", ok=False).stderr)
        state, history = self.rpc({"type": "get_state"}, {"type": "get_messages"},
                                  flags=("--no-session", "--session-id", "Review"))
        self.assertEqual(state["data"]["sessionId"], "Review")
        self.assertEqual(history["data"]["messages"], [])
        self.assertNotIn("sessionFile", state["data"])
        self.assertEqual(sessions["Review"].read_bytes(), before)
        (self.store / "duplicate.jsonl").write_bytes(before)
        self.assertIn("AmbiguousSession", self.pi("--session-id", "Review", "-p", "skip", ok=False).stderr)

    def test_exact_session_id_rejects_unsafe_names_and_conflicting_selection(self):
        for name in ("../out", ".thing", "foo:", "A B", "a" * 129):
            self.assertIn("InvalidSessionId", self.pi("--session-id", name, "-p", "x", ok=False).stderr)
        for flags in (("--continue",), ("--session", "s"), ("--resume",), ("--session-id", "s")):
            self.pi("--session-id", "a", *flags, "-p", "x", ok=False)
        self.assertEqual(list(self.root.rglob("*.jsonl")), [])

    def test_offline_env_requires_script_even_when_provider_configured(self):
        for v in ("1", "YES", " true "):
            self.env["PI_OFFLINE"] = v
            p = self.pi("--provider", "openai", "--no-session", "-p", "no script", mock=False, ok=False)
            self.assertIn("ExpectedMockScript", p.stderr)
            self.assertIn("hello", self.pi("--mock-script", str(self.script), "--no-session",
                                           "-p", "scripted", mock=False).stdout)

    def test_multiline_input_is_one_literal_prompt_not_local_commands(self):
        self.answers("ok", "ok again")
        p = self.pi("-i", "--no-tools", stdin=(
            "/paste\n  code block\n/quit\n\n/new\n/send\n"
            "/paste\nignored\n/cancel\n"
            "\x1b[200~/name accidental\n/export leaked.html\x1b[201~\n/quit\n"))
        self.assertIn("ok again", p.stdout)
        path, = self.store.glob("*.jsonl")
        user = [m["content"] for m in self.rows(path) if m.get("role") == "user"]
        self.assertEqual(user, ["  code block\n/quit\n\n/new", "/name accidental\n/export leaked.html"])
        self.assertFalse((self.root / "leaked.html").exists())
        self.assertNotIn("\x1b", p.stdout)

    def test_paste_key_guard_and_incomplete_input_are_fail_closed(self):
        p = self.pi("-i", "--no-tools", stdin="\x1b[200~/login openai dummy-fixture\x1b[201~\n/quit\n")
        self.assertIn("Paste discarded", p.stdout)
        self.assertNotIn("dummy-fixture", p.stdout + p.stderr)
        self.assertFalse((self.agent / "credentials").exists())
        for raw in ("/paste\nunfinished", "\x1b[200~incomplete\n/quit\n"):
            p = self.pi("-i", "--no-tools", stdin=raw, ok=False)
            self.assertIn("UnterminatedPaste", p.stderr)
        self.assertEqual(list(self.store.glob("*.jsonl")), [])

    def test_interactive_themes_are_inert_trust_scoped_and_tty_gated(self):
        def color(name):
            return json.dumps({"name": name, "vars": {"x": "#123"},
                               "colors": {"accent": "x", "success": 240, "error": "okhsl(20 72% 67%)"}})
        self.markdown(self.agent / "themes" / "global.json", color("global-theme"))
        self.markdown(self.root / ".pi" / "themes" / "local.json", color("local-theme"))
        self.markdown(self.agent / "settings.json", '{"theme":"global-theme","tuiMode":"fullscreen"}')
        self.markdown(self.root / "extra" / "explicit.json", color("explicit-theme"))
        p = self.pi("-i", "--no-session", "--theme", "extra", stdin="/theme\n/theme explicit-theme\n/theme\n/quit\n")
        self.assertIn("* global-theme", p.stdout)
        self.assertIn("* explicit-theme", p.stdout)
        self.assertNotIn("local-theme", p.stdout)
        self.assertNotIn("\x1b", p.stdout)
        p = self.pi("-i", "--no-session", "--approve", "--use-theme", "local-theme",
                    "--tui-mode", "fullscreen", stdin="/theme\n/quit\n")
        self.assertIn("* local-theme", p.stdout)
        self.assertNotIn("\x1b", p.stdout)
        p = self.pi("-i", "--no-session", "--no-themes", "--theme", "missing",
                    "--use-theme", "light", stdin="/theme\n/quit\n")
        self.assertIn("* light", p.stdout)
        self.assertNotIn("global-theme", p.stdout)
        self.pi("-i", "--no-session", "--use-theme", "not-a-theme", ok=False)
        self.pi("-i", "--no-session", "--tui-mode", "broken", ok=False)

    def test_invalid_theme_file_never_renders_supplied_escape_sequences(self):
        self.markdown(self.root / "bad.json", json.dumps({"name": "x", "colors": {"accent": "\x1b[2J"}}))
        p = self.pi("-i", "--no-session", "--theme", "bad.json", ok=False)
        self.assertIn("InvalidColor", p.stderr)
        self.assertNotIn("\x1b", p.stdout + p.stderr)
        # Noninteractive runs do not read this theme.
        self.assertIn("hello", self.pi("--theme", "bad.json", "--no-session", "-p", "test").stdout)

    @unittest.skipUnless(os.name == "posix", "PTY-backed terminal color test")
    def test_fullscreen_and_truecolor_are_interactive_only(self):
        import pty
        import select
        self.markdown(self.root / "demo.json", json.dumps({"name": "demo", "colors": {
            "accent": "#123456", "mdHeading": "#abc", "mdCode": 233, "success": "okhsl(159 59% 67%)",
            "syntaxKeyword": 221, "mdLink": 88, "syntaxNumber": "#f50"}}))
        self.answers("# Example\r\n```zig\nconst ok = 42;\n```\n[label](file:never)\x1b]52;bad\x07")
        for no_color in (False, True):
            with self.subTest(no_color=no_color):
                master, slave = pty.openpty()
                env = {**self.env, "TERM": "xterm-256color"}
                if no_color:
                    env["NO_COLOR"] = "1"
                try:
                    with subprocess.Popen([PI, "--offline", "--mock-script", str(self.script), "-i",
                                           "--no-session", "--theme", "demo.json", "--use-theme", "demo",
                                           "--tui-mode", "fullscreen"], cwd=self.root, env=env,
                                          stdin=slave, stdout=slave, stderr=slave) as child:
                        os.write(master, b"demo\n/quit\n")
                        self.assertEqual(child.wait(timeout=6), 0)
                        chunks = bytearray()
                        while select.select([master], [], [], .05)[0]:
                            chunks.extend(os.read(master, 4096))
                finally:
                    os.close(slave)
                    os.close(master)
                self.assertIn(b"\x1b[?2004h", chunks)
                self.assertIn(b"\x1b[?2004l", chunks)
                self.assertIn(b"\x1b[?1049h", chunks)
                self.assertIn(b"\x1b[?1049l", chunks)
                self.assertIn(b"session entries", chunks)
                import re
                plain = re.sub(rb"\x1b\[[0-9;]*m", b"", bytes(chunks))
                self.assertIn(b"const ok = 42;", plain)
                self.assertIn(b"[label](file:never)", plain)
                self.assertNotIn(b"\x1b]", chunks)
                for style in (b"\x1b[38;2;18;52;86m", b"\x1b[38;2;170;187;204m", b"\x1b[38;5;233m",
                              b"\x1b[38;5;221mconst", b"\x1b[38;5;88m[label]", b"\x1b[38;2;255;85;0m42"):
                    self.assertEqual(style in chunks, not no_color, chunks)

    @unittest.skipUnless(os.name == "nt", "Windows ConPTY Unicode editor")
    def test_windows_fullscreen_console_uses_unicode_without_changing_code_pages(self):
        import runpy
        import sys
        if sys.getwindowsversion().build < 17763:
            self.skipTest("ConPTY requires Windows 10 build 17763+")
        run = runpy.run_path(str(ROOT / "tests" / "windows_console.py"))["run_editor"]
        env = {**self.env, "TERM": "xterm-256color", "NO_COLOR": "1"}
        self.answers("reply-λ", "reply-two")
        keys = "aé🙂界c\x1b[Db\r\x1b[A!\r/quit\r".encode("utf-8")
        code, output = run(PI, self.root, env, keys)
        self.assertEqual(code, 0, output)
        messages = [e["content"] for e in self.rows(self.root / "windows.jsonl") if e.get("role") == "user"]
        self.assertEqual(messages, ["aé🙂界bc", "aé🙂界bc!"])
        self.assertIn("reply-λ".encode("utf-8"), output)
        self.assertIn(b"\x1b[?1049l", output)

    @unittest.skipUnless(os.name == "posix", "PTY-backed native key editor")
    def test_fullscreen_editor_keyboard_history_paste_and_terminal_restore(self):
        import pty
        import select
        import termios
        import time
        master, slave = pty.openpty()
        before = terminal_settings(slave)
        env = {**self.env, "TERM": "xterm-256color", "NO_COLOR": "1"}
        self.markdown(self.agent / "prompts" / "demo.md", "expanded: $1")
        self.markdown(self.root / "keys.json", '{"app.tools.expand":"f5"}')
        self.answers(*["reply-" + str(i) for i in range(8)])
        output = bytearray()

        def read_until_prompt():
            view = bytearray()
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if select.select([master], [], [], 0.1)[0]:
                    chunk = os.read(master, 4096)
                    output.extend(chunk)
                    view.extend(chunk)
                if (b"session entries" in view and view.endswith(b"> ") and
                        not termios.tcgetattr(slave)[3] & (termios.ICANON | termios.ECHO)):
                    return
            self.fail(f"no editor prompt: {view[-400:]!r}")

        try:
            with subprocess.Popen([PI, "--offline", "--mock-script", str(self.script), "-i",
                                   "--session", "tty.jsonl", "--tui-mode", "fullscreen", "--keybindings", "keys.json"],
                                  cwd=self.root, env=env, stdin=slave, stdout=slave, stderr=slave) as child:
                try:
                    read_until_prompt()
                    for line in [
                        b"never-send\x03",                # cancel a draft
                        b"ac\x1b[Db\x05\x17\x19 bad\x1f\r",  # navigate, cut, yank, undo
                        b"\x1b[A!\r",                     # prompt history, not slash history
                        b"/de\tvalue\r",                  # complete a loaded template
                        b"\x1b[200~/quit\r\n/new\x1b[201~\r",
                        b"left\x1b\rright\r",             # literal Alt+Enter newline
                        b"/login openai dummy-marker\r",
                        b"\x1b[A?\r",                     # ignore pasted text and private commands
                        b"\x12",                          # Ctrl+R
                        b"\x10",                          # Ctrl+P
                        b"\x1b[Z",                        # Shift+Tab
                        b"\x1b[15~",                      # remapped F5
                        b"\x1bp",                         # Alt+P
                    ]:
                        os.write(master, line)
                        read_until_prompt()
                    os.write(master, b"\x04")
                    self.assertEqual(child.wait(timeout=5), 0)
                    while select.select([master], [], [], 0.05)[0]:
                        output.extend(os.read(master, 4096))
                finally:
                    if child.poll() is None:
                        os.close(master)
                        master = None
            self.assertEqual(terminal_settings(slave), before)
        finally:
            os.close(slave)
            if master is not None:
                os.close(master)
        users = [entry["content"] for entry in self.rows(self.root / "tty.jsonl") if entry.get("role") == "user"]
        self.assertEqual(users, ["abc", "abc!", "expanded: value", "/quit\n/new", "left\nright", "abc!?"])
        self.assertNotIn(b"dummy-marker", output)
        self.assertIn(b"[hidden]", output)
        self.assertIn(b"Reloaded:", output)
        self.assertIn(b"/cycle-model previous", output)
        self.assertIn(b"Thinking (prompt guidance): minimal", output)
        self.assertIn(b"Tool output: expanded", output)
        self.assertIn(b"\x1b[?1049l", output)

    def test_fullscreen_tail_keeps_every_chunk_and_rejects_runaway_output(self):
        # Replay an exit with the macOS transcript cut mid-query.
        output = bytearray(b"Filter: 4o-mini/open")
        chunks = iter([b"ai\r\n", b"x" * 4096, b"Model: gpt-4o-mini\r\n", b"\x1b[?1049l"])

        def read(limit):
            chunk = next(chunks, None)
            if chunk is None:
                raise BlockingIOError
            self.assertLessEqual(len(chunk), limit)
            return chunk

        drain_ready_tail(output, read)
        self.assertEqual(output, b"Filter: 4o-mini/openai\r\n" + b"x" * 4096
                         + b"Model: gpt-4o-mini\r\n\x1b[?1049l")
        drain_ready_tail(output, lambda size: b"")
        with self.assertRaisesRegex(AssertionError, "over 1 MiB"):
            drain_ready_tail(bytearray(), lambda size: b"x" * size)
        with self.assertRaisesRegex(AssertionError, "within one second"):
            ticks = iter((0, 0.25, 1.01))
            drain_ready_tail(bytearray(), lambda size: b"x", now=lambda: next(ticks))

        def failed(size):
            raise OSError("reader error")

        with self.assertRaisesRegex(OSError, "reader error"):
            drain_ready_tail(bytearray(), failed)

    @unittest.skipIf(os.name == "nt", "POSIX PTY; Windows uses ConPTY")
    def test_fullscreen_pty_already_exited_child_retains_last_bytes(self):
        import pty
        expected = self.pi("--version", mock=False).stdout.strip().encode("utf-8")
        self.assertGreater(len(expected), 4)
        master, slave = pty.openpty()
        try:
            before = terminal_settings(slave)
            blocking = os.get_blocking(master)
            with subprocess.Popen([PI, "--version"], cwd=self.root, env=self.env, stdin=slave,
                                  stdout=slave, stderr=slave) as child:
                self.assertEqual(child.wait(timeout=8), 0)
                # Consume only a prefix. poll() is now guaranteed to report
                # exit before the helper's first iteration, on every runner.
                import select
                self.assertTrue(select.select([master], [], [], 1)[0])
                out = bytearray(os.read(master, 1))
                self.assertEqual(out, expected[:1])
                self.assertEqual(collect_fullscreen_pty(child, master, slave, out, b"", False), 0)
            self.assertEqual(bytes(out).rstrip(b"\r\n"), expected)
            self.assertEqual(os.get_blocking(master), blocking)
            self.assertEqual(terminal_settings(slave), before)
        finally:
            os.close(slave)
            os.close(master)

    def run_fullscreen_keys(self, keys, *, resume=False, fixture_url=None):
        env = {**self.env, "TERM": "xterm-256color", "NO_COLOR": "1"}
        if os.name == "nt":
            import runpy
            import sys
            if sys.getwindowsversion().build < 17763:
                self.skipTest("ConPTY requires Windows 10 build 17763+")
            run = runpy.run_path(str(ROOT / "tests" / "windows_console.py"))["run_editor"]
            code, output = run(PI, self.root, env, keys, resume=resume, fixture_url=fixture_url)
            self.assertEqual(code, 0, output[-1024:])
        else:
            import pty
            import termios
            session = ["--resume"] if resume else ["--session", "windows.jsonl"]
            master, slave = pty.openpty()
            if hasattr(termios, "tcsetwinsize"):
                termios.tcsetwinsize(slave, (24, 80))
                self.assertEqual(termios.tcgetwinsize(slave), (24, 80))
            else:  # Python 3.10
                import fcntl
                import struct
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            before = terminal_settings(slave)
            output = bytearray()
            try:
                provider = ["--offline", "--mock-script", str(self.script)]
                if fixture_url is not None:
                    self.assertTrue(fixture_url.startswith("http://127.0.0.1:"))
                    provider = ["--provider", "openai", "--base-url", fixture_url, "--api-key", "dummy", "--no-tools"]
                with subprocess.Popen([PI, *provider, "-i", *session, "--tui-mode", "fullscreen"],
                                      cwd=self.root, env=env, stdin=slave, stdout=slave, stderr=slave) as child:
                    try:
                        status = collect_fullscreen_pty(child, master, slave, output, keys, resume)
                        self.assertEqual(status, 0, output[-1024:])
                    finally:
                        if child.poll() is None:
                            os.close(master)
                            master = None
                self.assertEqual(terminal_settings(slave), before)
            finally:
                os.close(slave)
                if master is not None:
                    os.close(master)
        return bytes(output)

    def test_fullscreen_command_suggestions_complete_without_immediate_dispatch(self):
        self.markdown(self.agent / "prompts" / "flavor-a.md", "First $1")
        self.markdown(self.agent / "prompts" / "flavor-b.md", "Second $1")
        keys = (b"/flav\t\x1b[B\rjuice\r"     # accept, add argument, then submit
                b"/lo\t\x1b[B\r\x03"          # a selected local command can still be cancelled
                b"/quit\r")
        out = self.run_fullscreen_keys(keys)
        users = [r["content"] for r in self.rows(self.root / "windows.jsonl") if r.get("role") == "user"]
        self.assertEqual(users, ["Second juice"], out[-1024:])

    def test_fullscreen_settings_apply_to_later_turns_only_and_do_not_persist(self):
        self.answers("streamed-reply")
        keys = (b"/settings\rstr\rOn\r"       # toggle the live streaming flag
                b"/settings\rtool\rexp\r"     # expand tool output, no permission change
                b"/thinking\rmedium\r"
                b"/theme\rlight\r"
                b"/scoped-models\r \x03"      # discard the checklist
                b"/settings\r\r"              # print effective settings
                b"actual prompt\r/quit\r")
        out = self.run_fullscreen_keys(keys)
        self.assertIn(b"Theme: light", out)
        self.assertIn(b"thinking=medium", out)
        self.assertIn(b"stream=true tool_output=true", out)
        self.assertIn(b"streamed-reply", out)
        self.assertFalse((self.agent / "settings.json").exists())
        users = [r["content"] for r in self.rows(self.root / "windows.jsonl") if r.get("role") == "user"]
        self.assertEqual(users, ["actual prompt"], out[-1024:])

    def test_fullscreen_cluster_movement_and_delete_preserve_exact_utf8(self):
        emoji = "\U0001f469\U0001f3fd\u200d\U0001f52c"
        keys = ("a" + emoji + "b\x1b[D\x7f\r"
                "e\u0301z\x01\x1b[C!\r"
                "x\U0001f1ec\U0001f1e7\x7f\r/quit\r").encode("utf-8")
        out = self.run_fullscreen_keys(keys)
        users = [r["content"] for r in self.rows(self.root / "windows.jsonl") if r.get("role") == "user"]
        self.assertEqual(users,["ab","e\u0301!z","x"],out[-1024:])

    def test_fullscreen_status_reports_active_ancestry_and_not_just_tree_totals(self):
        self.answers({"content":"one","usage":{"input":13,"output":6}},
                     {"content":"two","usage":{"input":15,"output":8}})
        out = self.run_fullscreen_keys(b"first\rsecond\r/tree m2\r/quit\r")
        self.assertIn(b"session tokens=19",out)
        self.assertIn(b"session tokens=42",out)
        self.assertIn(b"active=2  ctx=19",out)
        self.assertIn(b"cost=?",out)
        self.assertEqual(sum(r.get("role")=="user" for r in self.rows(self.root/"windows.jsonl")),2)

    def test_model_explanation_is_order_independent_local_and_not_a_selection(self):
        endpoint, seen = self.endpoint([])
        source = self.root / "reference.json"
        items = {
            "gw-a": ["shared", "vendor/exact", "vendor/new", "family-trial"],
            "gw-b": ["shared", "vendor/new", "gw-b/free", "zz:free"],
            "vendor": ["exact", "family-model-20260701", "family-model", "foo:high", "foo",
                       "model[1m]", "qwen/qwen3-coder:exacto"],
        }
        def lookup(reference, *args):
            result = self.pi("--models-file", source, "--mode", "json", "--explain-model",
                             reference, *args, mock=False)
            self.assertNotIn(endpoint, result.stdout + result.stderr)
            return json.loads(result.stdout)
        for backwards in (False, True):
            def ordered(rows):
                return list(reversed(list(rows))) if backwards else list(rows)
            providers = {k: {"api": "openai-completions", "baseUrl": endpoint, "models": [
                {"id": key} for key in ordered(items[k])]} for k in ordered(items)}
            self.markdown(source, json.dumps({"providers": providers}))
            before = source.read_bytes()
            self.assertEqual(lookup("shared"), {
                "status": "ambiguous", "candidates": [{"provider": p, "id": "shared"}
                                                       for p in ("gw-a", "gw-b")]})
            self.assertEqual(lookup("vendor/new:low"), {
                "status": "ambiguous", "thinkingLevel": "low",
                "candidates": [{"provider": p, "id": "vendor/new"} for p in ("gw-a", "gw-b")]})
            self.assertEqual(lookup("ShAreD:high", "--provider", "GW-A"), {
                "status": "resolved", "model": {"provider": "gw-a", "id": "shared"}, "thinkingLevel": "high"})
            self.assertEqual(lookup("vendor/exact"), {
                "status": "resolved", "model": {"provider": "vendor", "id": "exact"}})
            self.assertEqual(lookup("vendor/exact", "--provider", "gw-a"), {
                "status": "resolved", "model": {"provider": "gw-a", "id": "vendor/exact"}})
            self.assertEqual(lookup("vendor/family"), {
                "status": "resolved", "model": {"provider": "vendor", "id": "family-model"}})
            self.assertEqual(lookup("vendor/foo:high"), {
                "status": "resolved", "model": {"provider": "vendor", "id": "foo:high"}})
            self.assertEqual(lookup("vendor/qwen/qwen3-coder:exacto:xhigh"), {
                "status": "resolved", "model": {"provider": "vendor", "id": "qwen/qwen3-coder:exacto"},
                "thinkingLevel": "xhigh"})
            self.assertEqual(lookup("model[1m]:max"), {
                "status": "resolved", "model": {"provider": "vendor", "id": "model[1m]"},
                "thinkingLevel": "max"})
            self.assertEqual(lookup("gw-b/free"), {
                "status": "resolved", "model": {"provider": "gw-b", "id": "gw-b/free"}})
            self.assertEqual(lookup("vendor/unknown-private-model:high"),
                             {"status": "not-found", "targetProvider": "vendor"})
            self.assertEqual(lookup("vendor/foo:invalid"), {"status": "not-found", "targetProvider": "vendor"})
            self.assertEqual(lookup("shared", "--provider", "missing"), {"status": "not-found"})
            self.assertEqual(source.read_bytes(), before)
        lines = self.pi("--models-file", source, "--explain-model", "shared", mock=False).stdout.splitlines()
        self.assertEqual(lines, ["Ambiguous model. Choose a provider:", "  gw-a/shared", "  gw-b/shared"])
        self.assertEqual(seen, [])
        self.assertFalse(self.store.exists())
        self.assertFalse(self.agent.exists())

    def test_model_inspection_json_keeps_unicode_ids_on_one_record(self):
        # The JSONL reader must not split on a literal line separator, or
        # interpret invisible direction marks as part of its own output.
        model_id = "café-\U0001f314-\u2028-\u2068-\u009b"
        source = self.root / "unicode-models.json"
        self.markdown(source, json.dumps({"providers": {
            "local-catalog": {"api": "openai-completions", "baseUrl": "https://example.invalid/v1",
                              "models": [{"id": model_id}]}}}))
        for flags in (("--explain-model", "CAFÉ"), ("--list-models", "café", "--model-search", "selector")):
            out = self.pi("--offline", "--models-file", source, "--provider", "local-catalog",
                          "--mode", "json", *flags, mock=False).stdout
            self.assertTrue(out.isascii())
            self.assertEqual(len(out.splitlines()), 1)
            record = json.loads(out)
            if "--explain-model" in flags:
                self.assertEqual(record["status"], "resolved")
                record = record["model"]
            self.assertEqual((record["id"], record["provider"]), (model_id, "local-catalog"))

    def test_model_explanation_refuses_execution_modes_and_has_bounded_suffixes(self):
        for extra in (("--list-models",), ("--model-search", "scope"), ("--mode", "rpc"),
                      ("--model", "different"), ("--provider", "mock", "-p", "prompt"),
                      ("--models", "gpt*"), ("--thinking", "high"), ("--session", "state.jsonl"),
                      ("--explain-model", "second"), ("@file.txt",)):
            out = self.pi("--explain-model", "gpt-4o", *extra, mock=False, ok=False)
            self.assertEqual(out.stdout, "")
        for query in ("x" * 385, "missing" + ":high" * 17):
            out = self.pi("--explain-model", query, mock=False, ok=False)
            self.assertEqual(out.stdout, "")
        self.assertEqual(json.loads(self.pi("--explain-model", ":high", "--mode", "json",
                                           mock=False).stdout), {"status": "not-found"})
        self.assertFalse((self.root / "state.jsonl").exists())

    def test_model_table_is_local_scoped_and_preserves_unknown_capabilities(self):
        path = self.root / "catalog.json"
        self.markdown(path, json.dumps({"providers": {"lab": {
            "baseUrl": "http://127.0.0.1:9/private-route",
            "api": "openai-completions",
            "models": [
                {"id": "a", "name": "Secret alias", "rank": 8, "label": "cache"},
                {"id": "z", "name": "Local", "rank": 2, "contextWindow": 1_050_000,
                 "maxTokens": 1150, "reasoning": False, "input": ["text"]},
                {"id": "gpt-5.2-codex", "name": "Code", "contextWindow": 200_000,
                 "maxTokens": 1250, "reasoning": True, "input": ["text", "image"]},
            ],
        }}}))
        flags = ["--offline", "--models-file", path, "--provider", "lab", "--list-models"]
        def table(*args):
            result = self.pi(*flags, *args, "--model-search", "list", mock=False)
            self.assertNotIn("private-route", result.stdout + result.stderr)
            return [line.split() for line in result.stdout.splitlines()]
        rows = table()
        self.assertEqual(rows, [
            ["provider", "model", "context", "max-out", "thinking", "images"],
            ["lab", "gpt-5.2-codex", "200K", "1.3K", "yes", "yes"],
            ["lab", "z", "1.1M", "1.1K", "no", "no"],
            ["lab", "a", "?", "?", "?", "?"],
        ])
        self.assertEqual(table("codex52/LAB"), rows[:2])
        self.assertEqual(table("cache"), [rows[0], rows[3]])
        self.assertEqual(table("alias"), [["No", "matching", "models."]])
        self.assertEqual(table("--models", "a,z"), [rows[0], rows[2], rows[3]])
        literal = self.pi(*flags, "alias", mock=False)
        self.assertEqual(literal.stdout.strip(), "lab/a\tSecret alias")
        self.assertEqual(self.pi(*flags, "codex52", mock=False).stdout, "")
        listing = self.pi(*flags, "cache", "--model-search", "list", "--mode", "json", mock=False)
        record = json.loads(listing.stdout)
        self.assertEqual((record["id"], record["rank"], record["label"]), ("a", 8, "cache"))
        self.assertNotIn("private-route", listing.stdout)
        self.assertEqual(self.pi(*flags, "absent", "--model-search", "list", "--mode", "json", mock=False).stdout, "")
        self.assertFalse(self.store.exists())
        self.assertFalse(self.agent.exists())

    def test_model_search_ranks_real_names_and_keeps_the_supplied_scope(self):
        path = self.root / "catalog.json"
        catalog = [
            {"id": "qwen3.8-27b-draft", "name": "Draft", "rank": 8},
            {"id": "qwen3.8-27b", "name": "Qwen3.8 27B"},
            {"id": "llama-3b", "name": "Llama 3B", "rank": 1},
            {"id": "analysis", "name": "ΣΧΕΔΙΟ", "label": "rapid"},
            {"id": "mistral-small-2603", "name": "Mistral Small 4"},
        ]
        self.markdown(path, json.dumps({"providers": {"lab": {
            "baseUrl": "http://127.0.0.1:9/v1", "api": "openai-completions", "models": catalog,
        }}}))
        flags = ["--offline", "--models-file", path, "--provider", "lab", "--list-models"]
        for style in ("selector", "scope"):
            def ids(query, *opts):
                stdout = self.pi(*flags, query, "--model-search", style, "--mode", "json", *opts,
                                 mock=False).stdout
                return [json.loads(line)["id"] for line in stdout.splitlines()]
            self.assertEqual(ids("qwen"), ["qwen3.8-27b", "qwen3.8-27b-draft"])
            self.assertEqual(ids("3b")[0], "llama-3b")
            self.assertEqual(ids("qwen", "--models", "llama-3b"), [])
            self.assertEqual(ids("\uFEFFσχεδιο/rpd\u202F"), ["analysis"])
            self.assertEqual(ids("///"), [x["id"] for x in catalog])
            lines = self.pi(*flags, "lab", "--model-search", style, mock=False).stdout.splitlines()
            self.assertIn("lab/qwen3.8-27b", lines)
            self.assertIn("lab/analysis (ΣΧΕΔΙΟ) · rapid", lines)
            self.assertIn("lab/mistral-small-2603 (Mistral Small 4)", lines)

    def test_model_search_rejects_malformed_metadata_and_ambiguous_mode(self):
        for args in (("--model-search", "list"),
                     ("--model-search", "unknown", "--list-models"),
                     ("--model-search", "list", "--model-search", "scope", "--list-models"),
                     ("--list-models", "--mode", "rpc", "--model-search", "selector"),
                     ("--list-models", "--model-search", "list", "not-a-query"),
                     ("--list-models", "A" * 257, "--model-search", "selector"),
                     ("--list-models", "a " * 17, "--model-search", "scope")):
            p = self.pi("--offline", *args, mock=False, ok=False)
            self.assertEqual(p.stdout, "")
        path = self.root / "bad-model.json"
        for invalid in ({"rank": -1}, {"rank": 65536}, {"rank": 1.5}, {"rank": "2"},
                        {"label": 7}, {"label": "row\nend"}, {"label": "\u009b"}, {"label": "\u202e"}):
            self.markdown(path, json.dumps({"providers": {"local": {
                "baseUrl": "http://127.0.0.1:9/v1", "api": "openai-completions",
                "models": [{"id": "one", "name": "local", **invalid}],
            }}}))
            p = self.pi("--offline", "--models-file", path, "--list-models",
                        "--model-search", "list", mock=False, ok=False)
            self.assertEqual(p.stdout, "")
        self.assertFalse(self.store.exists())

    def test_fullscreen_model_query_selects_original_id_and_never_contacts_provider(self):
        url, seen = self.endpoint([])
        out = self.run_fullscreen_keys(b"/model\r4o-mini/openai\r/quit\r", fixture_url=url)
        self.assertIn(b"Model: gpt-4o-mini", out)
        self.assertEqual(seen, [])
        self.assertFalse((self.agent / "settings.json").exists())

    def test_fullscreen_model_order_is_applied_without_prompting(self):
        url, seen = self.endpoint([])
        keys = (b"/model gpt-4o\r"
                b"/scoped-models gpt-4o:high,gpt-4o-mini:low,gpt-4.1-mini:medium\r"
                b"/scoped-models\r\x1b[B\x1b[1;3B\r"  # move the second below the third
                b"/cycle-model\r/settings\r\r/quit\r")
        out = self.run_fullscreen_keys(keys,fixture_url=url)
        self.assertIn(b"Cycling scope: 3 models",out)
        self.assertIn(b"thinking=medium",out)
        self.assertEqual(seen,[])
        self.assertFalse((self.agent / "settings.json").exists())

    def test_fullscreen_tree_filters_select_original_turns_across_branches(self):
        self.answers("root answer", "first", "other", "final")
        keys = (b"root\rleft\r/label m4 branch-one\r/tree m2\rright\r"
                b"/tree\r\x0c\r"       # only labeled turn is on the other branch
                b"last\r/quit\r")
        out = self.run_fullscreen_keys(keys)
        messages = {r["content"]: r for r in self.rows(self.root / "windows.jsonl") if r.get("role")}
        self.assertEqual(messages["last"]["parentId"], messages["first"]["id"], out[-1024:])
        self.assertEqual(messages["left"]["parentId"], messages["right"]["parentId"])

    def test_fullscreen_tree_folds_active_branch_before_selecting_a_sibling(self):
        self.answers("ack", "old", "new", "post-selection")
        keys = (b"root\rleft\r/tree m2\rright\r/tree\r"
                b"\x1b[D\x1b[D"             # m6 -> m5, fold m5
                b"\x1b[B\x1b[C\r"           # next visible m3 -> child m4
                b"after\r/quit\r")
        out = self.run_fullscreen_keys(keys)
        messages = {r["content"]: r for r in self.rows(self.root / "windows.jsonl") if r.get("role")}
        self.assertEqual(messages["after"]["parentId"], messages["old"]["id"], out[-1024:])
        self.assertEqual(messages["right"]["parentId"], messages["left"]["parentId"])
        self.assertIn(b"Branch selected.", out)

    def test_fullscreen_multiline_navigation_sends_one_literal_turn(self):
        self.answers("first", "second")
        keys = (b"prior\r"                     # remains out of the literal editor
                b"/quit\x1b\rX\x1b\rabc"        # type three logical lines
                b"\x1b[A\x1b[A\x05!\r"         # edit the first and submit from above
                b"drop\x1b\rme\x1b[A\x03"      # cancel a multiline draft
                b"/quit\r")
        out = self.run_fullscreen_keys(keys)
        users = [e["content"] for e in self.rows(self.root / "windows.jsonl") if e.get("role") == "user"]
        self.assertEqual(users, ["prior", "/quit!\nX\nabc"], out[-1024:])
        if os.name == "posix":
            import termios
            if hasattr(termios, "tcsetwinsize"):
                self.assertIn(b": abc", out)
                self.assertIn(b"\x1b[2B", out)  # leave below the last draft line
        self.assertIn(b"\x1b[?1049l", out)

    def test_fullscreen_resume_at_startup_filters_without_submitting_typed_or_pasted_text(self):
        self.pi("--name", "target-λ", "-p", "start")
        target, = self.store.glob("*.jsonl")
        self.pi("--name", "other", "-p", "wrong file")
        before = {p: p.read_bytes() for p in self.store.glob("*.jsonl")}
        out = self.run_fullscreen_keys(b"\x03", resume=True)
        self.assertIn(b"Resume a saved session", out)
        self.assertEqual(before, {p: p.read_bytes() for p in self.store.glob("*.jsonl")})
        keys = b"\x1b[200~other\r/quit\r\x1b[201~" + "λ\ractual prompt\r/quit\r".encode()
        out = self.run_fullscreen_keys(keys, resume=True)
        self.assertIn(b"Filter:", out)
        self.assertNotIn(b"Resume number", out)
        self.assertEqual([r["content"] for r in self.rows(target) if r.get("role") == "user"],
                         ["start", "actual prompt"], out[-800:])
        self.assertEqual(set(before), set(self.store.glob("*.jsonl")))
        for path in before:
            if path != target:
                self.assertEqual(path.read_bytes(), before[path])

    def test_fullscreen_resume_toggles_named_path_and_literal_match_order(self):
        self.pi("--name","match-older","-p","target")
        target, = self.store.glob("*.jsonl")
        self.pi("--name","another-match","-p","unrelated")
        self.pi("-p","unnamed")
        before = {p: p.read_bytes() for p in self.store.glob("*.jsonl")}
        keys = b"\x0e\x10\x10match\x13\radded\r/quit\r"
        out = self.run_fullscreen_keys(keys, resume=True)
        self.assertIn(b"Ctrl+N named",out)
        self.assertEqual([r["content"] for r in self.rows(target) if r.get("role")=="user"],
                         ["target","added"],out[-1024:])
        for path, data in before.items():
            if path != target:
                self.assertEqual(path.read_bytes(),data)

    def test_fullscreen_pickers_model_tree_fork_draft_and_saved_session(self):
        self.pi("--name", "archived-turn", "-p", "previous")
        keys = (b"\x0cMocK\r"                        # typed, case-insensitive model filter
                b"one\rsecond\r/tree\rone\r"         # select a prior user
                b"/fork\rseco!\x7fnd\r revised\r"   # draft becomes "second revised"
                b"/resume\rarchived-turn\rfinal\r/quit\r")
        self.answers("ack-one", "ack-two", "ack-draft", "ack-final")
        output = self.run_fullscreen_keys(keys)
        def users(path):
            return [e["content"] for e in self.rows(path) if e.get("role") == "user"]
        self.assertEqual(users(self.root / "windows.jsonl"), ["one", "second"])
        self.assertCountEqual([users(p) for p in self.store.glob("*.jsonl")],
                              [["one", "second revised"], ["previous", "final"]], output[-1024:])
        self.assertIn(b"Select model", output)
        self.assertIn(b"Branch selected", output)
        self.assertIn(b"Session resumed", output)

    def test_fullscreen_ctrl_c_discards_stalled_stream_and_restores_input(self):
        import time
        env = {**self.env, "TERM": "xterm-256color", "NO_COLOR": "1"}
        gate = threading.Event()

        def delta(text):
            return {"choices": [{"delta": {"content": text}, "finish_reason": "stop" if text == "recovered" else None}]}

        def hold(handler):
            partial = self.sse(delta("tentative"))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Content-Length", str(len(partial) + 50))
            handler.end_headers()
            handler.wfile.write(partial)
            handler.wfile.flush()
            gate.wait(7)

        url, seen = self.endpoint([(200, hold), (200, self.sse(delta("recovered"), "[DONE]"))])
        self.addCleanup(gate.set)

        def drive(fd, output, consume=lambda: time.sleep(.02)):
            def until(pattern):
                deadline = time.monotonic() + 4
                while pattern not in output and time.monotonic() < deadline:
                    consume()
                self.assertIn(pattern, output, output[-1024:])

            try:
                os.write(fd, b"discard me\r")
                until(b"tentative")
                os.write(fd, b"\x03")
                until(b"Model request cancelled.")
                gate.set()
                os.write(fd, b"keep this\r")
                until(b"recovered")
            finally:
                gate.set()
                os.write(fd, b"/quit\r")

        if os.name == "nt":
            import runpy
            import sys
            if sys.getwindowsversion().build < 17763:
                self.skipTest("ConPTY requires Windows 10 build 17763+")
            run = runpy.run_path(str(ROOT / "tests" / "windows_console.py"))["run_editor"]
            code, output = run(PI, self.root, env, drive, fixture_url=url)
            self.assertEqual(code, 0, output[-1024:])
        else:
            import pty
            import select
            import termios
            master, slave = pty.openpty()
            before = terminal_settings(slave)
            output = bytearray()

            def consume():
                if select.select([master], [], [], .05)[0]:
                    output.extend(os.read(master, 4096))

            try:
                with subprocess.Popen([PI, "--provider", "openai", "--base-url", url, "--api-key", "dummy",
                                       "--no-tools", "--stream", "--request-timeout-ms", "6000", "-i",
                                       "--session", "windows.jsonl", "--tui-mode", "fullscreen"],
                                      cwd=self.root, env=env, stdin=slave, stdout=slave, stderr=slave) as child:
                    try:
                        deadline = time.monotonic() + 5
                        while not output.endswith(b"> ") and time.monotonic() < deadline:
                            consume()
                        self.assertTrue(output.endswith(b"> "), output[-512:])
                        drive(master, output, consume)
                        self.assertEqual(child.wait(timeout=5), 0, output[-1024:])
                    finally:
                        if child.poll() is None:
                            os.close(master)
                            master = None
                self.assertEqual(terminal_settings(slave), before)
            finally:
                os.close(slave)
                if master is not None:
                    os.close(master)
        rows = self.rows(self.root / "windows.jsonl")
        self.assertEqual([row["content"] for row in rows if "content" in row], ["keep this", "recovered"])
        self.assertEqual(len(seen), 2)
        self.assertNotIn("discard me", json.dumps(seen[1][2]))
        self.assertNotIn("tentative", json.dumps(seen[1][2]))

    def test_keymap_theme_and_prompt_reload_commit_together(self):
        self.markdown(self.root / "keys.json", '{"pi.help":"f8"}')
        self.markdown(self.root / "theme.json", '{"name":"original","colors":{"accent":"#123"}}')

        def both(key, theme):
            return {"tool_calls": [
                {"id": "one", "name": "write", "arguments": {
                    "path": "keys.json", "content": json.dumps({"pi.help": key})}},
                {"id": "two", "name": "write", "arguments": {
                    "path": "theme.json", "content": json.dumps({"name": "reloaded-custom", "colors": {"accent": theme}})}},
            ]}
        self.answers(both("f7", "invalid"), "ok", both("ctrl+c", "#abc"), "bad", both("f9", "#abc"), "fixed")
        result = self.pi("-i", "--keybindings", "keys.json", "--theme", "theme.json", "--tools", "write",
                         "--no-session", stdin=(
                            "bad theme\n/reload\n/hotkeys\n/theme\nbad keys\n/reload\n/hotkeys\n/theme\n"
                            "updated\n/reload\n/hotkeys\n/theme\n/quit\n"))
        self.assertEqual(result.stdout.count("f8 -> /help"), 2)
        self.assertNotIn("f7 -> /help", result.stdout)
        self.assertEqual(result.stdout.count("f9 -> /help"), 1)
        self.assertEqual(result.stdout.count("original"), 2)
        self.assertEqual(result.stdout.count("reloaded-custom"), 1)

    def test_settings_show_live_permissions_and_reserved_actions_cannot_be_shadowed(self):
        for name in ("share", "bug", "trust"):
            self.markdown(self.agent / "prompts" / (name + ".md"), "not a trusted action $1")
        self.answers()
        result = self.pi("-i", "--no-session", "--read-only", "--tools", "read,write", "--auto-compact",
                         "--context-window", "49152", stdin=(
                             "/model local-review\n/thinking high\n/settings\n/trust approve\n"
                             "/share ignored\n/bug ignored\n/commands\n/quit\n"))
        self.assertIn("model=local-review provider=mock thinking=high", result.stdout)
        self.assertIn("tools=read read_only=true", result.stdout)
        self.assertIn("auto_compaction=true context_window=49152", result.stdout)
        self.assertIn("Project resources: ignored.", result.stdout)
        self.assertIn("Trust is not saved.", result.stdout)
        self.assertEqual(result.stdout.count("Nothing was sent"), 2)
        self.assertIn("No Markdown commands loaded.", result.stdout)

    def test_login_lines_are_local_only_and_never_provider_or_queue_input(self):
        line = "message\r /login openai fake-private-value"
        url, seen = self.endpoint([])
        for mode in (("-p",), ("--mode", "json")):
            p = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                        *mode, line, mock=False, ok=False)
            self.assertIn("LoginCommandInPrompt", p.stderr)
            self.assertNotIn("fake-private-value", p.stderr + p.stdout)
        self.markdown(self.agent / "prompts" / "oops.md", "context\n/login openai fake-private-value")
        rows = self.rpc({"type": "prompt", "message": line}, {"type": "follow_up", "message": line},
                        {"type": "steer", "message": "/LOGIN openai fake-private-value"},
                        {"type": "prompt", "message": "/oops"}, {"type": "get_state"})
        self.assertEqual([r["error"] for r in rows[:4]], ["LoginCommandInPrompt"] * 4)
        self.assertEqual(rows[-1]["data"]["pendingMessageCount"], 0)
        self.assertEqual(rows[-1]["data"]["messageCount"], 0)
        self.assertNotIn("fake-private-value", json.dumps(rows))
        self.assertEqual(seen, [])
        self.assertFalse((self.agent / "credentials").exists())

    def test_keymaps_allow_only_fixed_nonexecuting_actions(self):
        path = self.root / "keys.json"
        self.markdown(path, json.dumps({"app.model.select": ["f2", "ctrl+p"],
                                       "app.model.cycleForward": "f9", "pi.reload": []}))
        p = self.pi("-i", "--no-session", "--keybindings", path,
                    stdin="/hotkeys\n/thinking next\n/tool-output\n/tool-output off\n/quit\n")
        for line in ("f2 -> /model", "ctrl+p -> /model", "f9 -> /cycle-model",
                     "Thinking (prompt guidance): minimal", "Tool output: expanded", "Tool output: collapsed"):
            self.assertIn(line, p.stdout)
        self.assertNotIn("ctrl+r -> /reload", p.stdout)
        for keymap in ({"app.tools.expand": "ctrl+c"}, {"unknown": "ctrl+o"},
                       {"app.model.select": "ctrl+r", "pi.reload": "ctrl+r"}):
            self.markdown(path, json.dumps(keymap))
            self.pi("-i", "--no-session", "--keybindings", path, stdin="/quit\n", ok=False)

    def test_prompt_template_unicode_boundaries_and_empty_values_from_pi(self):
        # Opaque mock text. No project resources or credential provider.
        self.markdown(self.agent / "prompts" / "review.md",
                      "Review $2. Focus: ${1:-correctness}.")
        self.markdown(self.agent / "prompts" / "arg-test.md", "- arg1: $1\n- rest: ${@:2}")
        self.markdown(self.agent / "prompts" / "local-only.md", "intro\n/login\u00a0fake-private-value")
        requests = [
            ('/review "" src/index.ts', "Review src/index.ts. Focus: correctness."),
            ("/review '' src/index.ts", "Review src/index.ts. Focus: correctness."),
            ("/arg-test label-2\n\nHere is some description #2.",
             "- arg1: label-2\n- rest: Here is some description #2."),
            ("/arg-test\nlabel-2", "- arg1: label-2\n- rest: "),
            ("/review\u3000''\u00a0src/index.ts", "Review src/index.ts. Focus: correctness."),
            ('/review\u202f"one\u00a0two"\ufeffλ.ts', "Review λ.ts. Focus: one\u00a0two."),
        ]
        self.answers(*(["ok"] * len(requests)))
        blocked = ["/local-only", "\ufeff/login\u1680fake-private-value",
                   "first\u2028 /Login\u3000fake-private-value"]
        commands = [{"type": "prompt", "message": text} for text, _ in requests]
        commands.extend({"type": "follow_up", "message": text} for text in blocked)
        events = self.rpc(*commands, {"type": "get_state"}, flags=("--no-tools", "--no-approve", "--session", "templates.jsonl"))
        replies = [r for r in events if r["type"] == "response"]
        self.assertTrue(all(r["success"] for r in replies[:len(requests)]))
        self.assertEqual([r["error"] for r in replies[len(requests):-1]], ["LoginCommandInPrompt"] * len(blocked))
        self.assertEqual(replies[-1]["data"]["pendingMessageCount"], 0)
        rows = self.rows(self.root / "templates.jsonl")
        self.assertEqual([r["content"] for r in rows if r.get("role") == "user"], [text for _, text in requests])
        self.assertNotIn("fake-private-value", json.dumps([events, rows]))

    def test_markdown_commands_trust_precedence_and_arguments(self):
        self.markdown(self.agent / "prompts" / "demo.md",
                      "---\ndescription: 'user template'\n---\nglobal $1")
        self.markdown(self.root / ".pi" / "prompts" / "demo.md",
                      "---\ndescription: project template\n---\nlocal $1|${2:-fallback}|${@:2:2}|$@")
        self.markdown(self.root / ".pi" / "prompts" / "quit.md", "should not override")
        self.markdown(self.root / ".agents" / "skills" / "nested" / "sample" / "SKILL.md",
                      "---\nname: chosen\ndescription: sample skill\ndisable-model-invocation: true\n---\nDo the thing.")
        self.pi("--session", "user.jsonl", "-p", "/demo 'two words'")
        self.assertEqual(self.rows(self.root / "user.jsonl")[1]["content"], "global two words")
        self.pi("--no-approve", "--prompt-template", "demo", "-p", "--session", "legacy.jsonl")
        self.assertEqual(self.rows(self.root / "legacy.jsonl")[1]["content"], "global ")
        self.pi("--interactive", "--approve", "--session", "local.jsonl", stdin=(
            "/demo \"one two\" three four five\n/reload\n/demo 'one two'\n"
            "/skill:chosen extra context\n/quit\n"))
        rows = self.rows(self.root / "local.jsonl")
        self.assertEqual(rows[1]["content"], "local one two|three|three four|one two three four five")
        self.assertEqual(rows[3]["content"], "local one two|fallback||one two")
        self.assertIn('name="chosen"', rows[5]["content"])
        self.assertIn("Do the thing.", rows[5]["content"])
        self.assertNotIn("disable-model-invocation", rows[5]["content"])
        self.assertTrue(rows[5]["content"].endswith("extra context"))
        self.assertEqual(len(rows), 7)
        self.pi("--no-approve", "--no-session", "-p", "/skill:chosen", ok=False)

    def test_rpc_discovery_and_thinking_state(self):
        self.markdown(self.agent / "prompts" / "user.md", "global $1")
        self.markdown(self.root / ".pi" / "prompts" / "demo.md", "project $1")
        self.markdown(self.root / "review.md", "---\ndescription: check this\n---\ncheck: $1")
        self.markdown(self.root / "notes" / "SKILL.md", "---\nname: quick\n---\nRead first.")
        out = self.rpc(
            {"type": "get_commands"},
            {"type": "set_thinking_level", "level": "medium"},
            {"type": "get_state"},
            {"type": "cycle_thinking_level"},
            {"type": "reload"},
            {"type": "get_commands"},
            {"type": "get_available_thinking_levels"},
            {"type": "set_thinking_level", "level": "impossible"},
            {"type": "get_state"},
            {"type": "prompt", "message": "/review one"},
            {"type": "prompt", "message": "/skill:missing"},
            {"type": "prompt", "message": "/skill:quick details"},
            flags=("--approve", "--no-prompt-templates", "--no-skills", "--no-context-files",
                   "--prompt-template", "review.md", "--skill", "./notes", "--session", "rpc.jsonl"),
        )
        resp = [e for e in out if e["type"] == "response"]
        commands = resp[0]["data"]["commands"]
        self.assertEqual(commands, resp[5]["data"]["commands"])
        self.assertEqual({x["name"] for x in commands}, {"review", "skill:quick"})
        self.assertTrue(all(x["sourceInfo"]["scope"] == "temporary" for x in commands))
        self.assertEqual(resp[2]["data"]["thinkingLevel"], "medium")
        self.assertEqual(resp[3]["data"]["level"], "high")
        self.assertEqual(resp[6]["data"]["mode"], "prompt-guidance")
        self.assertIn("off", resp[6]["data"]["levels"])
        self.assertFalse(resp[7]["success"])
        self.assertEqual(resp[8]["data"]["thinkingLevel"], "high")
        self.assertFalse(resp[10]["success"])
        rows = self.rows(self.root / "rpc.jsonl")
        self.assertEqual(rows[1]["content"], "check: one")
        self.assertIn("Read first.", rows[3]["content"])
        self.assertEqual(len(rows), 5)

    def test_skill_root_flat_markdown_and_scoped_ignore_files(self):
        root = self.root / ".agents" / "skills"
        for name in ("hidden","one/both","two/both","nested/drop","nested/deeper/drop","nested/keep",
                     "inside","inside/examples","normal","blocked"):
            self.markdown(root / name / "SKILL.md",
                          f"---\nname: {name.replace('/','-')}\ndescription: {name}\n---\nfixture")
        for name in ["flat","other","ignored1","ignored2","ignored3"]:
            self.markdown(root / (name + ".md"),f"---\ndescription: {name}\n---\nflat body {name}")
        self.markdown(root / "README.md","just documentation")
        self.markdown(root / "nested" / "extra.md","---\ndescription: nested arbitrary markdown\n---\nnot a skill")
        self.markdown(root / ".gitignore","# comment\n/hidden/\nnested/**/drop/\nignored[12].md\nother.md\n")
        self.markdown(root / ".ignore","blocked/SKILL.md\n!other.md\n")
        self.markdown(root / ".fdignore","/ignored3.md\n")
        self.markdown(root / "one" / ".ignore","both/\n")
        for flags in (("--approve",),("--no-skills","--skill",str(root))):
            result, = self.rpc({"type":"get_commands"},flags=("--no-session",*flags))
            names = {e["name"] for e in result["data"]["commands"]}
            self.assertEqual(names,{"skill:"+s for s in ("flat","other","two-both","nested-keep","inside","normal")})
        self.pi("--approve","--session","flat.jsonl","-p","/skill:flat")
        self.assertIn("flat body flat",self.rows(self.root / "flat.jsonl")[1]["content"])
        disabled, = self.rpc({"type":"get_commands"},flags=("--no-session",))
        self.assertEqual(disabled["data"]["commands"],[])
        self.markdown(root / ".ignore","x" * (256*1024+1))
        self.pi("--approve","-p","never",ok=False)

    def test_folded_resource_descriptions_and_commented_manual_controls(self):
        self.markdown(self.agent / "skills" / "visible" / "SKILL.md",
                      "---\ndescription: >- # folded\n  Review C#\n  with examples\n---\nactual skill body")
        self.markdown(self.agent / "skills" / "private" / "SKILL.md",
                      "---\ndescription: hidden-description\ndisable-model-invocation: true # manual\n---\nhidden-body")
        self.markdown(self.agent / "skills" / "no-description" / "SKILL.md","first-line-must-not-leak")
        self.markdown(self.agent / "prompts" / "template.md",
                      "---\ndescription: |-\n  first\n  second\nargument-hint: '[path #1]' # note\n---\nReview $1")
        inventory, = self.rpc({"type":"get_commands"},flags=("--no-session",))
        catalog = {r["name"]:r for r in inventory["data"]["commands"]}
        self.assertEqual(catalog["template"]["argumentHint"],"[path #1]")
        self.assertEqual(catalog["template"]["description"],"first\nsecond")
        self.assertEqual(catalog["skill:visible"]["description"],"Review C# with examples")
        self.assertEqual(catalog["skill:no-description"]["description"],"")
        url, seen = self.endpoint([(200, {"choices":[{"message":{"content":"done"}}]})]*2)
        opts = ("--provider","openai","--base-url",url,"--api-key","dummy","--no-session","--tools","read")
        self.pi(*opts,"-p","hello",mock=False)
        self.pi(*opts,"-p","/skill:private",mock=False)
        for _,_,payload in seen:
            system = payload["messages"][0]["content"]
            self.assertIn("Review C# with examples",system)
            for text in ["first-line-must-not-leak","hidden-description","hidden-body","actual skill body"]:
                self.assertNotIn(text,system)
        self.assertIn("hidden-body",seen[1][2]["messages"][-1]["content"])

    def test_skill_catalog_requires_an_advertised_reader_and_escapes_metadata(self):
        from xml.etree import ElementTree as ET
        path = self.agent / "skills" / "r&d" / "SKILL.md"
        self.markdown(path, "---\ndescription: Review </skill> & 'notes' <sample>\n---\nbody kept literal & raw")
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "ok"}}]})] * 5)
        base = ("--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session")
        for flags in (("--tools", "read"), ("--tools", "bash"), ("--no-tools",),
                      ("--tools", "bash", "--read-only"), ("--exclude-tools", "read,bash")):
            self.pi(*base, *flags, "-p", "/skill:r&d" if flags == ("--no-tools",) else "hello", mock=False)
        prompts = [request["messages"][0]["content"] for _, _, request in seen]
        for reader, prompt in zip(("read", "bash"), prompts):
            self.assertIn("use " + reader + " to read", prompt)
            catalog = ET.fromstring(prompt[prompt.index("<available_skills>"):])
            self.assertEqual(len(catalog), 1)
            self.assertEqual(catalog[0].findtext("name"), "r&d")
            self.assertEqual(catalog[0].findtext("location"), str(path))
            self.assertEqual(catalog[0].findtext("description"), "Review </skill> & 'notes' <sample>")
        for prompt in prompts[2:]:
            self.assertNotIn("available_skills", prompt)
            self.assertNotIn("r&amp;d", prompt)
        manual = seen[2][2]["messages"][-1]["content"]
        self.assertIn('name="r&amp;d"', manual)
        self.assertIn("body kept literal & raw", manual)

    def test_system_prompt_survives_reload_and_context_flag(self):
        self.markdown(self.agent / "AGENTS.md", "user-context-token")
        self.markdown(self.agent / "CLAUDE.md", "fallback-only-token")
        self.markdown(self.agent / "SYSTEM.md", "user-system-token")
        self.markdown(self.root / "AGENTS.md", "local-context-token")
        self.markdown(self.root / ".pi" / "SYSTEM.md", "local-system-token")
        self.markdown(self.root / ".pi" / "APPEND_SYSTEM.md", "local-append-token")
        self.markdown(self.root / ".pi" / "skills" / "auto" / "SKILL.md",
                      "---\ndescription: auto-skill-token\n---\nbody-not-system-token")
        self.markdown(self.root / ".pi" / "skills" / "manual" / "SKILL.md",
                      "---\ndescription: manual-skill-token\ndisable-model-invocation: true\n---\nmanual")
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "complete"}}]})] * 4)
        opts = ("--provider", "openai", "--base-url", url, "--api-key", "NOT-A-KEY", "--no-session")
        self.pi(*opts, "-p", "default", mock=False)
        self.pi(*opts, "--approve", "-p", "project", mock=False)
        self.pi("--interactive", *opts, "--approve", "--system-prompt", "override", "--append-system-prompt", "extra",
                "--no-context-files", "--thinking", "low", stdin="first\n/reload\nsecond\n/quit\n", mock=False)
        a, b, c, d = [payload["messages"][0]["content"] for _, _, payload in seen]
        self.assertIn("user-system-token", a)
        self.assertIn("user-context-token", a)
        self.assertNotIn("fallback-only-token", a)
        self.assertNotIn("local-", a)
        self.assertLess(b.index("user-context-token"), b.index("local-context-token"))
        self.assertIn("local-system-token", b)
        self.assertNotIn("user-system-token", b)
        self.assertEqual(c, d)
        for token in ("override", "extra", "local-append-token", "auto-skill-token", "Thinking level: low"):
            self.assertIn(token, c)
        for token in ("context-token", "manual-skill-token", "body-not-system-token", "local-system-token"):
            self.assertNotIn(token, c)

    def test_system_file_inputs_reload_and_never_guess_literal_filenames(self):
        self.markdown(self.root / "policy.md", "\ufefffirst-policy")
        self.markdown(self.root / "append.md", "\ufeffadditional-policy")
        self.markdown(self.root / "literal.md", "sensitive-file-must-not-send")
        self.markdown(self.agent / "AGENTS.override.md", "\ufeffoverride-context")
        self.markdown(self.agent / "AGENTS.md", "unselected-context")

        def update(text):
            def respond(handler):
                self.markdown(self.root / "policy.md", text)
                data = b'{"choices":[{"message":{"content":"accepted"}}]}'
                handler.send_response(200)
                handler.send_header("Content-Type", "application/json")
                handler.send_header("Content-Length", str(len(data)))
                handler.end_headers()
                handler.wfile.write(data)
            return respond

        url, seen = self.endpoint([(200, update("second-policy")), (200, update("bad\x00input")),
                                   (200, update("done"))])
        opts = ("--provider", "openai", "--base-url", url, "--api-key", "NOT-A-KEY", "--no-session")
        p = self.pi("-i", *opts, "--system-prompt", "@policy.md", "--append-system-prompt", "@append.md",
                    "--append-system-prompt", "literal.md", "--append-system-prompt", "@@literal-marker",
                    stdin="one\n/reload\ntwo\n/reload\nthree\n/quit\n", mock=False)
        self.assertIn("InvalidContextEncoding", p.stdout)
        a, b, c = [payload["messages"][0]["content"] for _, _, payload in seen]
        self.assertIn("first-policy", a)
        self.assertIn("second-policy", b)
        self.assertEqual(b, c)
        for system in (a, b, c):
            for token in ("override-context", "additional-policy", "literal.md", "@literal-marker"):
                self.assertIn(token, system)
            for token in ("\ufeff", "sensitive-file-must-not-send", "unselected-context"):
                self.assertNotIn(token, system)
        self.pi(*opts, "--system-prompt", "@missing.md", "-p", "skip", mock=False, ok=False)
        self.assertEqual(len(seen), 3)

    def test_explicit_output_ceiling_across_four_protocols(self):
        cases = [
            (["openai"], {"choices": [{"message": {"content": "ok"}}]}, "max_completion_tokens"),
            (["openai", "--api", "openai-responses"], {"status": "completed", "output": [
                {"type": "message", "content": [{"type": "output_text", "text": "ok"}]}]}, "max_output_tokens"),
            (["anthropic"], {"content": [{"type": "text", "text": "ok"}]}, "max_tokens"),
            (["google"], {"candidates": [
                {"content": {"parts": [{"text": "ok"}]}, "finishReason": "STOP"}]}, "maxOutputTokens"),
        ]
        for opts, reply, key in cases:
            with self.subTest(protocol=opts):
                url, seen = self.endpoint([(200, reply), (200, reply)])
                args = ("--provider", *opts, "--base-url", url, "--api-key", "dummy", "--no-session")
                self.pi(*args, "-p", "plain", mock=False)
                self.pi(*args, "--max-output-tokens", "95", "-p", "limited", mock=False)
                before, after = [r[2] for r in seen]
                if opts[0] == "google":
                    before, after = before.get("generationConfig", {}), after["generationConfig"]
                self.assertEqual(after[key], 95)
                self.assertEqual(before.get(key), 8192 if opts[0] == "anthropic" else None)
        for value in ["0", "-1", "1.5", "1000000001"]:
            self.pi(*args, "--max-output-tokens", value, "-p", "bad", mock=False, ok=False)
        self.assertEqual(len(seen), 2)

    def test_output_ceiling_recomputed_on_switch_and_not_raised_by_project(self):
        reply = {"choices": [{"message": {"content": "ok"}}]}
        url, seen = self.endpoint([(200, reply)] * 4)
        catalog = {"providers": {"local": {"baseUrl": url, "api": "openai-completions", "models": [
            {"id": "small", "maxTokens": 31}, {"id": "large", "maxTokens": 900}]}}}
        self.markdown(self.root / "fixture.json", json.dumps(catalog))
        self.markdown(self.agent / "settings.json", '{"maxOutputTokens": 63}')
        self.markdown(self.root / ".pi" / "settings.json", '{"maxOutputTokens": 800}')
        opts = ("--models-file", "fixture.json", "--provider", "local", "--api-key", "dummy",
                "--no-session", "--approve", "-i")
        for flags, expected in (([], 63), (["--max-output-tokens", "43"], 43)):
            out = self.pi(*opts, *flags, stdin="first\n/model large\n/settings\nsecond\n/quit\n", mock=False)
            self.assertIn(f"max_output_tokens={expected}", out.stdout)
        self.assertEqual([r[2]["max_completion_tokens"] for r in seen], [31, 63, 31, 43])

    def test_image_routing_and_transcript_redaction(self):
        (self.root / "pixel.png").write_bytes(base64.b64decode(PIXEL))
        cases = [
            (("openai",), {"choices": [{"message": {"content": "done"}}]}),
            (("openai", "--api", "openai-responses"),
             {"status": "completed", "output": [{"type": "message", "content": [{"type": "output_text", "text": "done"}]}]}),
            (("anthropic",), {"content": [{"type": "text", "text": "done"}]}),
            (("google",), {"candidates": [{"content": {"parts": [{"text": "done"}]}, "finishReason": "STOP"}]}),
        ]
        for i, (provider, reply) in enumerate(cases):
            with self.subTest(provider=provider):
                url, seen = self.endpoint([(200, reply), (200, reply)])
                path = self.root / f"image-{i}.jsonl"
                out = self.pi("--provider", *provider, "--base-url", url, "--api-key", "dummy",
                              "--session", path, "-i", "describe", "@pixel.png",
                              stdin="second prompt\n/quit\n", mock=False)
                self.assertNotIn(PIXEL, out.stdout + out.stderr)
                self.assertNotIn(PIXEL, path.read_text(encoding="utf-8"))
                self.assertIn("omitted from history", self.rows(path)[1]["content"])
                first, second = [entry[2] for entry in seen]
                self.assertNotIn(PIXEL, json.dumps(second))
                data_url = "data:image/png;base64," + PIXEL
                if i == 0:
                    text, image = first["messages"][-1]["content"]
                    self.assertEqual(image, {"type": "image_url", "image_url": {"url": data_url}})
                elif i == 1:
                    text, image = first["input"][0]["content"]
                    self.assertEqual(image, {"type": "input_image", "image_url": data_url})
                elif i == 2:
                    text, image = first["messages"][-1]["content"]
                    self.assertEqual(image["source"], {"type": "base64", "media_type": "image/png", "data": PIXEL})
                else:
                    text, image = first["contents"][-1]["parts"]
                    self.assertEqual(image["inlineData"], {"mimeType": "image/png", "data": PIXEL})
                self.assertEqual(text["text"], "describe")

    def test_rpc_image_queue_replay_and_end_of_turn_redaction(self):
        answer = {"choices": [{"message": {"content": "ok"}}]}
        url, seen = self.endpoint([(200, answer)] * 3)
        requests = [
            {"type": "follow_up", "message": "follow", "images": [IMAGE]},
            {"type": "prompt", "message": "initial", "images": [IMAGE]},
            {"type": "get_messages"},
            {"type": "prompt", "message": "independent"},
        ]
        result = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                         "--no-session", "--mode", "rpc", mock=False, stdin="".join(json.dumps(r) + "\n" for r in requests))
        self.assertNotIn(PIXEL, result.stdout + result.stderr)
        self.assertEqual([json.dumps(row[2]).count(PIXEL) for row in seen], [1, 2, 0])

    def test_rpc_async_image_only_prompt_owns_bytes_until_worker_exits(self):
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "ok"}}]})])
        result = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                         "--no-session", "--mode", "rpc", "--rpc-async", mock=False,
                         stdin=json.dumps({"type": "prompt", "message": "", "images": [IMAGE]}) + "\n")
        self.assertNotIn(PIXEL, result.stdout + result.stderr)
        self.assertEqual(seen[0][2]["messages"][-1]["content"][0]["image_url"]["url"],
                         "data:image/png;base64," + PIXEL)

    def test_reject_bad_and_blocked_images_before_provider(self):
        (self.root / "pixel.png").write_bytes(base64.b64decode(PIXEL))
        url, seen = self.endpoint([])
        flags = ("--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session")
        invalid = [[{**IMAGE, "mimeType": "image/jpeg"}], [{**IMAGE, "data": "bad%%"}],
                   [{**IMAGE, "data": "YWJj"}], [IMAGE] * 5, [{"type": "image", "url": "not-loaded"}]]
        def send(blocks, *extra):
            return self.pi(*flags, "--mode", "rpc", *extra, mock=False,
                           stdin="".join(json.dumps({"type": "prompt", "message": "test", "images": b}) + "\n"
                                         for b in blocks))
        bad = send(invalid)
        self.assertEqual([json.loads(x)["success"] for x in bad.stdout.splitlines()], [False] * len(invalid))
        self.assertNotIn(PIXEL, bad.stdout + bad.stderr)
        self.assertIn("ImagesBlocked", send([[IMAGE]], "--no-images").stdout)
        self.markdown(self.agent / "settings.json", '{"images":{"blockImages":true}}')
        self.markdown(self.root / ".pi" / "settings.json", '{"images":{"blockImages":false}}')
        self.assertIn("ImagesBlocked", send([[IMAGE]], "--approve").stdout)
        self.pi(*flags, "-p", "@pixel.png", "--approve", ok=False, mock=False)
        self.assertFalse(seen)

    def test_explicit_bad_attachment_does_not_send_incomplete_prompt(self):
        self.pi("--session", "missing.jsonl", "-p", "hello", "@missing.txt", ok=False)
        (self.root / "binary").write_bytes(b"\0test")
        self.pi("--session", "missing.jsonl", "-p", "hello", "@binary", ok=False)
        self.assertFalse((self.root / "missing.jsonl").exists())

    def test_read_only_legacy_pi_session_migrations(self):
        for version in [1, 2]:
            with self.subTest(version=version):
                session = self.root / f"legacy-{version}.jsonl"
                source = [
                    {"type": "session", "id": "legacy", "version": version, "cwd": str(self.root)},
                    {"type": "message", "message": {"role": "user", "content": "old discard"}},
                    {"type": "message", "message": {"role": "hookMessage", "content": "retained"}},
                    {"type": "compaction", "firstKeptEntryIndex": 2, "summary": "short"},
                    {"type": "message", "message": {"role": "user", "content": "last"}},
                ]
                if version == 2:
                    for i, row in enumerate(source[1:], 1):
                        row.update(id=f"v{i}", parentId=f"v{i-1}" if i > 1 else None)
                    source[3]["firstKeptEntryId"] = "v2"
                session.write_text("".join(json.dumps(item) + "\n" for item in source), encoding="utf-8")
                before = session.read_bytes()
                archive = self.root / f"migrated-{version}.jsonl"
                self.pi("--export-jsonl", session, archive, mock=False)
                self.assertEqual(self.rows(archive)[0]["version"], 3)
                self.assertNotIn("old discard", archive.read_text(encoding="utf-8"))
                self.assertIn("retained", archive.read_text(encoding="utf-8"))
                self.pi("--session", session, "-p", "follow up")
                self.assertEqual(before, session.read_bytes())

    def test_pi_v3_export_offline_round_trip_tools_and_unknown_usage(self):
        self.answers({"content": "", "tool_calls": [
            {"name": "read", "id": "f1", "arguments": '{"path":"absent.txt"}'}
        ], "usage": {"input": 13, "output": 4, "reasoning": 1}}, "complete")
        self.pi("--session", "native.jsonl", "--name", "sample", "--model", "mock/test",
                "-p", "read missing file")
        native = self.root / "native.jsonl"
        source = native.read_bytes()
        self.pi("--export-jsonl", native, "archive.jsonl", mock=False)
        self.assertEqual(source, native.read_bytes())
        archive = self.root / "archive.jsonl"
        header, user, call, result, answer, info = self.rows(archive)
        self.assertEqual((header["type"], header["version"]), ("session", 3))
        self.assertIsNone(user["parentId"])
        self.assertEqual(call["parentId"], user["id"])
        self.assertEqual(call["message"]["content"][0]["arguments"], {"path": "absent.txt"})
        self.assertEqual(call["message"]["stopReason"], "toolUse")
        self.assertEqual(call["message"]["usage"]["reasoning"], 1)
        self.assertEqual(result["message"]["toolCallId"], "f1")
        self.assertTrue(result["message"]["isError"])
        self.assertEqual(answer["message"]["model"], "test")
        self.assertEqual(answer["message"]["api"], "mock")
        self.assertFalse(answer["message"]["piZigUsageKnown"])
        self.assertFalse(answer["message"]["piZigCostKnown"])
        self.assertEqual(info["name"], "sample")
        original = archive.read_bytes()
        self.pi("--export-jsonl", native, archive, ok=False, mock=False)
        self.pi("--export-jsonl", native, native, ok=False, mock=False)
        self.assertEqual(original, archive.read_bytes())
        self.assertEqual(source, native.read_bytes())
        messages, stats = self.rpc(
            {"type":"get_messages"}, {"type":"get_session_stats"},
            flags=("--session", "archive.jsonl", "--no-session"),
        )
        self.assertEqual(messages["data"]["messages"][-1]["provider"], "mock")
        self.assertEqual(stats["data"]["usageRecords"], 1)
        self.assertEqual(stats["data"]["tokens"]["total"], 17)
        self.assertFalse(stats["data"]["usageComplete"])
        self.assertIsNone(stats["data"]["cost"])

    def test_importing_context_edits_and_compaction_keeps_accounting_but_resets_measurements(self):
        raw = [{"type":"session","version":3,"id":"test","cwd":"."},
               {"type":"message","id":"u","parentId":None,"message":{"role":"user","content":"before"}},
               {"type":"message","id":"a","parentId":"u","message":{"role":"assistant","api":"mock",
                "model":"test","provider":"mock","content":"reply","usage":{"input":901,"output":10}}}]
        for barrier in ({"type":"context_edit","targetId":"u","replacement":{"content":"after"}},
                        {"type":"compaction","firstKeptEntryId":"u","summary":"summary"}):
            path = self.root / (barrier["type"] + ".jsonl")
            path.write_text("".join(json.dumps(o) + "\n" for o in [*raw,dict(barrier,id="r",parentId="a")]),encoding="utf-8")
            export = path.with_suffix(".out.jsonl")
            self.pi("--export-jsonl", path, export, mock=False)
            for source in (path,export):
                self.answers({"content":"fresh","usage":{"input":110,"output":5}})
                events = self.rpc({"type":"get_context_usage","id":"approx"},
                                  {"type":"get_session_stats","id":"before"},
                                  {"type":"prompt","message":"next"},
                                  {"type":"get_session_stats","id":"after"},
                                  flags=("--no-session","--session",str(source),"--model","mock/test","--context-window","2000"))
                data = {r["id"]:r["data"] for r in events if r.get("id") and r.get("data")}
                self.assertEqual(data["before"]["tokens"]["total"], 911)
                self.assertEqual(data["before"]["contextUsage"],{"tokens":None,"percent":None,"contextWindow":2000})
                self.assertEqual(data["approx"]["method"], "text_estimate")
                self.assertEqual(data["after"]["contextUsage"],{"tokens":115,"percent":5.75,"contextWindow":2000})
                self.assertEqual(data["after"]["tokens"]["total"], 1026)

    def test_whole_file_stats_count_all_pi_usage_sources_without_reading_payloads_as_instructions(self):
        price = dict(input=0.1,output=0.1,cacheRead=0,cacheWrite=0,total=0.2)
        usage = dict(input=5,output=3,cacheRead=2,cacheWrite=1,reasoning=2,cacheWrite1h=1,cost=price)
        rows = [dict(type="session",version=3,id="private_id",cwd="sensitive"),
                dict(type="message",id="a",parentId=None,message=dict(role="assistant",content="private_text",usage=usage)),
                dict(type="message",id="b",parentId="a",message=dict(role="toolResult",content="private_tool",usage=usage)),
                dict(type="usage",id="c",parentId="a",note="private_note",usage={**usage,"cost":{**price,"totalFromProvider":True}}),
                dict(type="compaction",id="d",parentId="c",firstKeptEntryId="c",summary="private_summary",usage=usage),
                dict(type="branch_summary",id="e",parentId="d",summary="private_branch",usage=usage),
                dict(type="custom",id="f",parentId="e",usage=usage,data="private_extension")]
        path = self.root/"counts.jsonl"
        def save():
            path.write_text("".join(json.dumps(row)+"\n" for row in rows),encoding="utf-8")
        save()
        before = path.read_bytes()
        text = self.pi("--offline","--session-stats",path,mock=False)
        self.assertIn("Known tokens=55",text.stdout)
        self.assertNotIn("private",text.stdout+text.stderr)
        result = self.pi("--session-stats",path,"--mode","json",mock=False)
        self.assertNotIn("private",result.stdout+result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["byKind"],dict(assistant=1,toolResult=1,usage=1,compaction=1,branch_summary=1))
        self.assertEqual(report["scope"],"whole_file")
        self.assertEqual(report["totals"]["tokens"]["total"],55)
        self.assertEqual(report["totals"]["costBasis"],"mixed")
        self.assertAlmostEqual(report["totals"]["cost"],1)
        self.assertEqual(path.read_bytes(),before)
        rows[1]["message"]["piZigCostKnown"] = False
        save()
        self.assertIsNone(json.loads(self.pi("--mode","json","--session-stats",path,mock=False).stdout)["totals"]["cost"])
        rows[1]["message"]["piZigUsageKnown"] = False
        save()
        totals = json.loads(self.pi("--mode","json","--session-stats",path,mock=False).stdout)["totals"]
        self.assertFalse(totals["usageComplete"])
        self.assertEqual(totals["tokens"]["total"],44)
        self.assertFalse(self.store.exists())
        rows[-1]["parentId"]="unknown"
        save()
        self.pi("--session-stats",path,mock=False,ok=False)
        for extra in (("--list-branches",path),("--session-stats",path),("--session",path),("-p","oops"),("--mode","rpc")):
            self.pi("--session-stats",path,*extra,mock=False,ok=False)

    def test_whole_file_model_groups_are_opt_in_bounded_and_explicit(self):
        price = dict(input=0.1,output=0.2,cacheRead=0,cacheWrite=0,total=0.3)
        usage = dict(input=5,output=3,cacheRead=2,cacheWrite=1,cost=price)
        x = dict(provider="private_provider",api="chat",model="private_model")
        # These are siblings; a load of the active branch loses the first completion.
        rows = [dict(type="session",version=3,id="test",cwd="hidden"),
                dict(type="message",id="a",parentId=None,message=dict(role="assistant",content="hidden",usage=usage,**x)),
                dict(type="message",id="b",parentId=None,message=dict(role="assistant",content="hidden",usage=usage,**{**x,"api":"other"})),
                dict(type="usage",id="c",parentId="b",note="hidden",usage=usage,**x),
                dict(type="message",id="d",parentId="c",message=dict(role="assistant",content="hidden",**{**x,"api":"other"})),
                dict(type="compaction",id="e",parentId="d",firstKeptEntryId="c",summary="hidden",usage=usage,model="\x1b[2J"),
                dict(type="custom",id="f",parentId="e",usage=usage,model="hidden")]
        path = self.root/"model-counts.jsonl"
        path.write_text("".join(json.dumps(row)+"\n" for row in rows),encoding="utf-8")
        original = path.read_bytes()
        default = self.pi("--session-stats",path,"--mode","json",mock=False)
        self.assertNotIn("private", default.stdout+default.stderr)
        result = self.pi("--by-model","--session-stats",path,"--mode","json",mock=False)
        self.assertNotIn("hidden",result.stdout+result.stderr)
        detail = json.loads(result.stdout)
        self.assertEqual(detail["file"], json.loads(default.stdout))
        one, two, unknown = detail["byModel"]
        self.assertEqual((one["provider"],one["api"],one["model"]),("private_provider","chat","private_model"))
        self.assertEqual(one["totals"]["tokens"]["total"],22)
        self.assertAlmostEqual(one["totals"]["cost"],0.6)
        self.assertEqual(one["byKind"]["usage"],1)
        self.assertEqual(two["byKind"]["assistant"],2)
        self.assertIsNone(two["totals"]["cost"])
        self.assertFalse(two["totals"]["usageComplete"])
        self.assertIsNone(unknown["model"])
        self.assertEqual(unknown["byKind"]["compaction"],1)
        text = self.pi("--session-stats",path,"--by-model",mock=False)
        self.assertIn("model=private_model  tokens=22",text.stdout)
        self.assertNotIn("\x1b[2J",text.stdout)
        self.assertEqual(path.read_bytes(),original)
        self.pi("--by-model","--by-model","--session-stats",path,ok=False,mock=False)
        self.pi("--by-model","-p","unrelated",ok=False,mock=False)
        self.assertFalse(self.store.exists())

    def test_native_model_usage_matches_repl_and_rpc_after_compaction(self):
        self.answers(*[{"content":"answer","usage":{"input":7,"output":3}}]*5)
        repl = self.pi("--session","counts.jsonl","-i",stdin="/session models\n"+"hi\n"*5+"/compact\n/session models\n/quit\n")
        self.assertIn("No recorded model usage.",repl.stdout)
        self.assertIn("tokens=50 (complete=true)",repl.stdout)
        file = json.loads(self.pi("--session-stats","counts.jsonl","--by-model","--mode","json",mock=False).stdout)
        group, = file["byModel"]
        self.assertEqual(group["totals"]["tokens"]["total"],50)
        self.assertEqual(group["byKind"]["assistant"],5)
        view, = self.rpc({"type":"get_model_stats"},flags=("--no-session","--session","counts.jsonl"))
        self.assertEqual(view["data"],dict(scope="stored_messages",byModel=file["byModel"]))

    def test_session_limit_is_inclusive_on_read_and_rejects_one_extra_byte(self):
        path = self.root / "boundary.jsonl"
        header = b'{"type":"header","id":"limit","cwd":"."}\n'
        block = b" " * 1048576
        with path.open("wb") as f:
            f.write(header)
            f.write(block[len(header):])
            for _ in range(31):
                f.write(block)
        self.assertEqual(path.stat().st_size, 32*1024*1024)
        report = self.pi("--session-stats",path,"--mode","json",mock=False)
        self.assertEqual(json.loads(report.stdout)["entries"],0)
        with path.open("ab") as f:
            f.write(b" ")
        too_large = self.pi("--session-stats",path,"--mode","json",mock=False,ok=False)
        self.assertIn("SessionTooLarge",too_large.stderr)
        self.assertEqual(path.stat().st_size, 32*1024*1024+1)
        self.assertFalse(self.store.exists())

    def test_stats_ancestry_uses_parent_links_not_prefixes_or_projected_context(self):
        path = self.root/"branches.jsonl"
        def save(rows):
            path.write_text("".join(json.dumps(row)+"\n" for row in rows),encoding="utf-8")
        def details(key):
            return json.loads(self.pi("--session-stats",path,"--session-leaf",key,"--by-model","--mode","json",mock=False).stdout)
        root = dict(type="session",version=3,id="private",cwd=".")
        one = dict(type="message",id="a",parentId=None,
                   message=dict(role="assistant",model="one",usage={"input":8,"output":2}))
        sibling = dict(type="usage",id="b",parentId="a",model="inactive",usage={"input":100,"output":1})
        child = dict(type="usage",id="c",parentId="a",model="two",usage={"input":4,"output":2})
        summary = dict(type="compaction",id="d",parentId="c",model="two",usage={"input":1,"output":1})
        save([root,one,sibling,child,summary])
        before = path.read_bytes()
        branch = details("d")
        self.assertEqual(branch["file"]["scope"],"ancestry")
        self.assertEqual(branch["file"]["entries"],3)
        self.assertEqual(branch["file"]["totals"]["tokens"]["total"],18)
        self.assertEqual([g["model"] for g in branch["byModel"]],["one","two"])
        self.assertEqual(branch["byModel"][1]["totals"]["tokens"]["total"],8)
        self.assertEqual(details("b")["file"]["totals"]["tokens"]["total"],111)
        self.assertEqual(details("a")["file"]["totals"]["tokens"]["total"],10)
        text = self.pi("--session-stats",path,"--session-leaf","c",mock=False)
        self.assertIn("Selected ancestry",text.stdout)
        self.assertIn("Known tokens=16",text.stdout)
        self.assertNotIn("inactive",text.stdout)
        self.pi("--session-stats",path,"--session-leaf","missing",mock=False,ok=False)
        self.assertEqual(before,path.read_bytes())
        save([root,one,{**sibling,"parentId":"missing"},child])
        self.pi("--session-stats",path,"--session-leaf","c",mock=False,ok=False)
        save([{**root,"version":1},one,sibling,child])
        self.assertEqual(details("legacy-2")["file"]["totals"]["tokens"]["total"],111)
        save([dict(type="header",id="native",cwd=".",tipId="b"),
              dict(type="message",id="a",role="assistant",content="",usage={"input":5,"output":4}),
              dict(type="message",id="b",role="assistant",content="",usage={"input":8,"output":2}),
              dict(type="message",id="z",parentId="a",role="assistant",content="",piZigEntryKind="replay")])
        self.assertEqual(details("z")["file"]["totals"]["tokens"]["total"],9)
        self.assertEqual(details("z")["file"]["projectionEntries"],1)
        self.assertFalse(self.store.exists())

    def test_graph_locations_and_usage_match_an_independent_seeded_ancestry_walk(self):
        import random
        seed = random.Random(11720261213)
        path = self.root / "random-tree.jsonl"
        nodes = {}
        for n in range(80):
            key = f"m{n}"
            parent = None if n % 23 == 0 else f"m{seed.randrange(n)}"
            nodes[key] = dict(type="message",id=key,parentId=parent,
                              message=dict(role="assistant",content=f"entry-{n}",model=f"group-{n % 3}",
                                           usage=dict(input=n + 1,output=n % 5)))
        root = dict(type="session",id="tree",version=3,cwd=".")
        self.markdown(path,"\n".join(map(json.dumps,[root,*nodes.values()])))
        before = path.read_bytes()
        for key in ["m0","m23","m79",*seed.sample(list(nodes),9)]:
            with self.subTest(key=key):
                chain, cursor, groups = [], key, {}
                while cursor is not None:
                    chain.append(cursor)
                    row = nodes[cursor]
                    msg = row["message"]
                    model = msg["model"]
                    groups[model] = groups.get(model,0) + sum(msg["usage"].values())
                    cursor = row["parentId"]
                branch = ("--session-leaf",key,"--mode","json")
                report = json.loads(self.pi("--session-stats",path,"--by-model",*branch,mock=False).stdout)
                self.assertEqual(report["file"]["entries"],len(chain))
                self.assertEqual(report["file"]["totals"]["tokens"]["total"],sum(groups.values()))
                self.assertEqual({g["model"]:g["totals"]["tokens"]["total"] for g in report["byModel"]},groups)
                projected = self.pi("--view-session",path,*branch,mock=False).stdout
                self.assertEqual([json.loads(line)["entryId"] for line in projected.splitlines()],chain[::-1])
        self.assertEqual(path.read_bytes(),before)
        # Pi v2 and v3 require an explicit null for a new root, unlike
        # legacy Pi's implicit linear order or the native optional parent.
        del nodes["m23"]["parentId"]
        for version in (2,3):
            self.markdown(path,"\n".join(map(json.dumps,[{**root,"version":version},*nodes.values()])))
            for flag in ("--list-branches","--view-session","--session-stats"):
                self.pi(flag,path,mock=False,ok=False)
            self.pi("--session-stats",path,"--session-leaf","m1",mock=False,ok=False)

    def test_whole_file_stats_exclude_native_compaction_replays(self):
        self.answers(*[{"content":"answer","usage":{"input":7,"output":3}}]*5)
        self.pi("--session","test.jsonl","-i",stdin="hi\n"*5 + "/compact\n/quit\n")
        report = json.loads(self.pi("--session-stats","test.jsonl","--mode","json",mock=False).stdout)
        self.assertEqual(report["format"],"native")
        self.assertEqual(report["projectionEntries"],7)
        self.assertEqual(report["totals"]["tokens"]["total"],50)
        self.assertEqual(report["byKind"]["assistant"],5)

    def test_account_for_tool_result_usage_once_without_pricing_unknown_charges(self):
        self.answers({"content": "", "tool_calls": [
            {"name":"read","id":"r","arguments":{"path":"absent.txt"}}
        ],"usage":{"input":10,"output":2}}, {"content":"ok","usage":{"input":11,"output":3}})
        self.pi("--session","source.jsonl","--tools","read","-p","read")
        self.pi("--export-jsonl","source.jsonl","exchange.jsonl",mock=False)
        rows = self.rows(self.root / "exchange.jsonl")
        result, = [r["message"] for r in rows if r.get("message",{}).get("role") == "toolResult"]
        result["usage"] = {"input":5,"output":2,"cacheRead":3,"totalTokens":999}  # Pi totals use components
        (self.root/"priced.jsonl").write_text("".join(json.dumps(r)+"\n" for r in rows),encoding="utf-8")
        stats, = self.rpc({"type":"get_session_stats"},flags=("--no-session","--session","priced.jsonl"))
        data = stats["data"]
        self.assertEqual(data["tokens"]["total"],36)
        self.assertEqual(data["toolUsageRecords"],1)
        self.assertEqual(data["usageRecords"],2)
        self.assertTrue(data["usageComplete"])
        self.assertIsNone(data["cost"])

    @staticmethod
    def projected_tokens(messages):
        # Count JS string lengths, not UTF-8 bytes, and round per message.
        total = 0
        for message in messages:
            text = ""
            for block in message["content"]:
                if block["type"] == "text":
                    text += block["text"]
                elif block["type"] == "toolCall":
                    text += block["name"] + json.dumps(block["arguments"], ensure_ascii=False, separators=(",", ":"))
                else:
                    raise AssertionError(block["type"])
            total += (len(text.encode("utf-16-le")) + 7) // 8
        return total

    def test_manual_compaction_reports_message_estimate_without_envelopes_or_hidden_data(self):
        source = self.root / "tool-budget.jsonl"
        calls = [dict(id=("irrelevant-id-" + str(i)) * 9, type="function",
                      function=dict(name=name, arguments=json.dumps(args)))
                 for i, (name, args) in enumerate([("read", {"x": "😀"}), ("ls", {"s": "\n✓"})])]
        turns = [dict(role="user", content="earlier 😀") for _ in range(8)]
        turns.extend([dict(role="user", content="😀😀z"),
                      dict(role="assistant", content="⭐", toolCalls=calls),
                      dict(role="tool", content="one", toolCallId=calls[0]["id"], toolName="read"),
                      dict(role="tool", content="two", toolCallId=calls[1]["id"], toolName="ls"),
                      dict(role="assistant", content="reply"),
                      dict(role="custom", content="hidden-context", customType="notice", display=False)])
        rows = [dict(type="header", id="tool-budget", cwd=str(self.root))]
        rows.extend(dict(type="message", id=f"m{i+1}", parentId=f"m{i}" if i else None, **data)
                    for i, data in enumerate(turns))
        self.markdown(source, "\n".join(map(json.dumps, rows)))
        before = source.read_bytes()
        events = self.rpc({"type": "compact"}, {"type": "get_messages"},
                          flags=("--no-tools", "--session", source, "--no-session"))
        result, = [r["data"] for r in events if r.get("command") == "compact"]
        messages, = [r["data"]["messages"] for r in events if r.get("command") == "get_messages"]
        self.assertEqual(len(messages), 7)
        self.assertEqual(result["estimatedTokensAfter"], self.projected_tokens(messages))
        self.assertNotIn("hidden-context", json.dumps(result))
        self.assertEqual(source.read_bytes(), before)

    def test_auto_compaction_context_budget_uses_active_path_without_extra_calls(self):
        self.markdown(self.agent / "settings.json", json.dumps({
            "compaction": {"enabled": True, "contextWindow": 1800, "reserveTokens": 128, "keepRecentTokens": 30}}))
        self.answers("one", "two", "three")
        prompts = [{"type": "prompt", "message": msg} for msg in ("x"*8500, "y"*300, "final")]
        rows = self.rpc(*prompts[:2], {"type": "get_context_usage", "id": "first"}, prompts[2],
                        {"type": "get_context_usage", "id": "latest"},
                        {"type": "get_session_stats", "id": "totals"},
                        {"type": "get_messages", "id": "active"}, flags=("--no-tools", "--session-id", "budget"))
        data = {r["id"]: r["data"] for r in rows if r.get("id") and r["type"] == "response"}
        compactions = [r for r in rows if r["type"].startswith("compaction_")]
        self.assertEqual([r["type"] for r in compactions], ["compaction_start", "compaction_end"])
        self.assertEqual([r["reason"] for r in compactions], ["threshold", "threshold"])
        self.assertEqual(compactions[1]["result"]["activeMessages"], 3)
        self.assertEqual(compactions[1]["result"]["estimatedTokensAfter"],
                         self.projected_tokens(data["active"]["messages"][:3]))
        self.assertFalse(compactions[1]["willRetry"])
        self.assertEqual(data["first"]["threshold"], 1672)
        self.assertEqual(data["first"]["keepRecentTokens"], 30)
        self.assertGreater(data["first"]["tokens"], 1800)
        self.assertLess(data["latest"]["tokens"], 400)
        self.assertIsNone(data["latest"].get("lastUsageTokens"))
        self.assertEqual(data["latest"]["method"], "text_estimate")
        self.assertEqual(data["totals"]["assistantMessages"], 3)
        self.assertTrue(data["latest"]["awaitingFreshUsage"])
        self.assertEqual(data["totals"]["contextUsage"], {"tokens":None, "contextWindow":1800, "percent":None})
        self.assertEqual(data["totals"]["totalMessages"], 6)
        self.assertEqual(data["latest"]["activeMessages"], 5)
        self.assertIn("Compacted conversation", json.dumps(data["active"]["messages"][0]))
        self.assertIn("three", json.dumps(data["active"]["messages"][-1]))
        text = self.pi("--session-id", "budget", "--interactive", stdin="/context\n/quit\n").stdout
        self.assertIn("Context estimate:", text)
        self.assertIn("window=1800", text)
        self.assertNotIn("xxxx", text)
        self.assertNotIn("yyyy", text)
        second = self.rpc(*prompts, {"type": "get_context_usage"}, flags=(
            "--no-tools", "--no-session", "--context-window", "2048", "--no-auto-compact"))
        self.assertEqual(second[-1]["data"]["activeMessages"], 6)
        self.assertEqual(second[-1]["data"]["contextWindow"], 2048)

    def test_context_usage_observed_not_lifetime_and_invalid_budget_settings(self):
        self.answers({"content": "ok", "usage": {"input": 3, "output": 4}},
                     {"content": "ok", "usage": {"input": 30, "output": 8, "cacheRead": 9}})
        rows = self.rpc({"type": "prompt", "message": "a"}, {"type": "prompt", "message": "b"},
                        {"type": "get_context_usage"}, {"type": "get_session_stats"},
                        flags=("--no-session", "--auto-compact", "--context-window", "4000"))
        usage = rows[-2]["data"]
        self.assertEqual(usage["tokens"], 47)
        self.assertEqual(usage["method"], "usage_plus_tail")
        self.assertEqual(usage["lastUsageTokens"], 47)
        self.assertEqual(usage["threshold"], 3000)
        self.assertEqual(rows[-1]["data"]["tokens"]["total"], 54)
        self.assertEqual(rows[-1]["data"]["contextUsage"], {"tokens":47, "contextWindow":4000, "percent":1.175})
        for value in ("0", "-1", "1000000001", "abc"):
            self.pi("--context-window", value, "-p", "no", ok=False)
        for invalid in ({"reserveTokens": -1}, {"keepRecentTokens": 0}, {"contextWindow": "small"}):
            self.markdown(self.agent / "settings.json", json.dumps({"compaction": invalid}))
            self.pi("-p", "no", ok=False)

    def test_compaction_never_inflates_usage_messages_or_fork_choices(self):
        cost = {"input": .05, "output": .05, "cacheRead": 0, "cacheWrite": 0,
                "total": .1, "totalFromProvider": True}
        self.answers(*[{"content": "ok", "usage": {"input": 3, "output": 4, "cost": cost}}] * 6)
        calls = [{"type": "prompt", "message": "original-" + str(i)} for i in range(6)]
        rows = self.rpc(*calls, {"type": "get_session_stats", "id": "before"}, {"type": "compact", "id": "c"},
                        {"type": "get_session_stats", "id": "after"}, flags=("--session-id", "digest"))
        results = {r.get("id"): r for r in rows if r.get("type") == "response"}
        self.assertTrue(results["c"]["success"], results["c"])
        start, end = [r for r in rows if r["type"].startswith("compaction_")]
        self.assertEqual(start["reason"], "manual")
        self.assertEqual(end["result"], results["c"]["data"])
        self.assertFalse(end["aborted"])
        self.assertEqual(results["c"]["data"]["tokensBefore"], 7)
        self.assertTrue(results["c"]["data"]["tokensBeforeEstimated"])
        state, options, messages = self.rpc(
            {"type": "get_session_stats"}, {"type": "get_fork_messages"}, {"type": "get_messages"},
            flags=("--session-id", "digest"))
        for stats in [results["before"]["data"], results["after"]["data"], state["data"]]:
            self.assertEqual(stats["totalMessages"], 12)
            self.assertEqual(stats["assistantMessages"], 6)
            self.assertEqual(stats["userMessages"], 6)
            self.assertEqual(stats["tokens"]["total"], 42)
            self.assertTrue(stats["usageComplete"])
            self.assertEqual(stats["providerBilledRecords"], 6)
            self.assertAlmostEqual(stats["cost"], .6)
        self.assertEqual(state["data"]["activeContextEntries"], 7)
        self.assertEqual(len(messages["data"]["messages"]), 7)
        self.assertEqual(len(options["data"]["messages"]), 6)
        self.assertEqual(state["data"]["projectionEntries"], 7)
        self.assertEqual(results["c"]["data"]["estimatedTokensAfter"],
                         self.projected_tokens(messages["data"]["messages"]))

    def test_custom_compaction_is_local_and_preserves_utf8_keywords(self):
        self.answers(*["ok"] * 5)
        requests = [{"type": "prompt", "message": "abc" * 130 + "rocket-path \u2605"}]
        requests.extend({"type": "prompt", "message": "more"} for _ in range(4))
        rows = self.rpc(*requests,
                        {"type": "compact", "id": "invalid", "customInstructions": True},
                        {"type": "compact", "id": "ok", "customInstructions": "ROCKET-PATH"},
                        flags=("--no-session",))
        selected = {r.get("id"): r for r in rows if r.get("type") == "response"}
        self.assertEqual(selected["invalid"]["error"], "ExpectedString")
        self.assertIn("rocket-path \u2605", selected["ok"]["data"]["summary"])
        self.assertEqual(selected["ok"]["data"]["strategy"], "local-keyword-extractive")

    def test_offline_html_reader_links_and_counts_only_the_selected_branch(self):
        from html.parser import HTMLParser
        class Markup(HTMLParser):
            def __init__(self):
                super().__init__()
                self.tags = []
            def handle_starttag(self, tag, attrs):
                self.tags.append((tag, dict(attrs)))
        bad = '</time><script>ignored()</script><img src="https://example.invalid/t">'
        data = [
            {"type": "header", "id": "s", "cwd": "local-private-path", "tipId": "a2", "name": bad,
             "parentSession": "private-parent.jsonl"},
            {"type": "message", "id": "u", "role": "user", "content": "<style>not css</style>",
             "piZigLabel": "mark " + bad},
            {"type": "message", "id": "off", "parentId": "u", "role": "assistant", "content": "other side",
             "usage": {"input": 9999, "output": 255}, "piZigLabel": "wrong branch"},
            {"type": "message", "id": "a", "parentId": "u", "role": "assistant", "model": bad,
             "content": "First\n~~~zig\nx < 3\n  <script>\n~~~\nlast", "timestamp": 1000,
             "usage": {"input": 7, "output": 9, "cacheRead": 2}},
            {"type": "message", "id": "a2", "parentId": "a", "role": "assistant", "content": "no usage"},
        ]
        src = self.root / "test.jsonl"
        self.markdown(src, "\n".join(map(json.dumps, data)))
        self.pi("--export", src, "reader.html", mock=False)
        html = (self.root / "reader.html").read_text(encoding="utf-8")
        parser = Markup()
        parser.feed(html)
        parser.close()
        self.assertNotIn("other side", html)
        self.assertNotIn("wrong branch", html)
        self.assertNotIn("local-private-path", html)
        self.assertNotIn("private-parent", html)
        self.assertIn("18 <small>partial</small>", html)
        self.assertIn("1 of 2 assistant replies", html)
        self.assertIn("1970-01-01T00:00:01.000Z", html)
        self.assertIn("x &lt; 3", html)
        self.assertIn("default-src 'none'", html)
        self.assertIn("@media print", html)
        tags = [tag for tag, _ in parser.tags]
        self.assertEqual(tags.count("style"), 1)
        self.assertEqual(tags.count("code"), 1)
        self.assertEqual(tags.count("article"), 3)
        self.assertFalse({"script", "iframe", "img", "form", "link"}.intersection(tags))
        ids = {attrs["id"] for _, attrs in parser.tags if "id" in attrs}
        links = [attrs["href"] for tag, attrs in parser.tags if tag == "a"]
        self.assertTrue(all(ref.startswith("#") and ref[1:] in ids for ref in links))
        self.assertEqual(links.count("#entry-1"), 3)  # first, bookmark, self
        self.assertIn("Display filters do not remove data", html)

    def test_export_selects_format_and_uses_saved_profile_without_a_provider(self):
        self.env.pop("PI_SESSION_DIR")
        self.markdown(self.agent / "settings.json", json.dumps({"sessionDir": "settings-store"}))
        self.pi("--session-id", "source-id", "-p", "saved-for-export")
        src, = (self.root / "settings-store").glob("*.jsonl")
        before = src.read_bytes()
        self.pi("--session", "source-id", "--export", "saved.jsonl", mock=False)
        self.pi("--continue", "--export", "recent.html", mock=False)
        self.pi("--export", src, "explicit.jsonl", mock=False)
        for file in ("saved.jsonl", "explicit.jsonl"):
            records = self.rows(self.root / file)
            self.assertEqual(records[0]["version"], 3)
            self.assertIn("saved-for-export", json.dumps(records))
        self.assertIn("saved-for-export", (self.root / "recent.html").read_text("utf-8"))
        self.pi("--export", src, "explicit.jsonl", ok=False, mock=False)
        self.assertEqual(src.read_bytes(), before)

    def test_export_input_typos_cannot_trigger_provider_calls(self):
        url, seen = self.endpoint([])
        opts = ("--provider", "openai", "--base-url", url, "--api-key", "dummy", "--no-session")
        for args in (["--export", "misspelled.json", "out.html"],
                     ["--export", "input.txt", "output.jsonl"],
                     ["--session", "test.jsonl", "--export", "test.html", "ambiguous"],
                     ["--export", "output.html", "@answers.json"],
                     ["--export-jsonl", "test.jsonl", "file.jsonl", "--continue"]):
            self.pi(*opts, *args, stdin="never send this", mock=False, ok=False)
        self.assertEqual(seen, [])
        self.pi("-p", "intentional", "--no-session", "--export", "run.html")
        self.assertIn("intentional", (self.root / "run.html").read_text(encoding="utf-8"))

    def test_interactive_session_stats_and_export_auto_format(self):
        self.answers({"content": "ack", "usage": {"input": 6, "output": 3}})
        p = self.pi("-i", "--no-session", stdin="hello\n/session\n/export test.JSONL\n/quit\n")
        self.assertIn("tokens=9", p.stdout)
        self.assertIn("usage reported=1/1", p.stdout)
        self.assertIn("cost=unknown", p.stdout)
        exported = self.rows(self.root / "test.JSONL")
        self.assertEqual(exported[0]["type"], "session")
        self.assertEqual(exported[0]["version"], 3)
        self.assertIn("ack", json.dumps(exported[-1]))

    def test_rpc_exports_recorded_cost_and_model_changes(self):
        cost = {"input": 0.1, "output": 0.2, "cacheRead": 0, "cacheWrite": 0,
                "total": 0.31, "totalFromProvider": True}
        self.answers(*[{"content": "x", "usage": {"input": 1, "output": 3, "cost": cost}}] * 2)
        events = self.rpc(
            {"type":"prompt", "message":"first"},
            {"type":"set_model", "provider":"mock", "modelId":"updated"},
            {"type":"prompt", "message":"second"},
            {"type":"export_jsonl", "outputPath":"priced.jsonl"},
            {"type":"get_session_stats"},
            flags=("--no-session",),
        )
        self.assertAlmostEqual(events[-1]["data"]["cost"], 0.62)
        self.assertEqual(events[-1]["data"]["providerBilledRecords"], 2)
        self.assertEqual(events[-1]["data"]["costBasis"], "reported")
        replies = [x["message"] for x in self.rows(self.root / "priced.jsonl")
                   if x.get("message", {}).get("role") == "assistant"]
        self.assertEqual([x["model"] for x in replies], ["mock", "updated"])
        self.assertEqual(replies[-1]["usage"]["cost"], cost)

    def test_local_package_lifecycle_manifest_scope_and_no_execution(self):
        pkg = self.root / "pkg"
        self.markdown(pkg / "resources" / "checks" / "SKILL.md", "---\nname: sample\n---\nExplain this.")
        self.markdown(pkg / "resources" / "templates" / "review.md", "review $1")
        self.markdown(pkg / "prompts" / "unlisted.md", "must not be registered")
        manifest = {
            "name": "@example/package",
            "scripts": {"postinstall": "echo NO > ran.txt"},
            "pi": {"skills": ["./resources/checks"], "prompts": ["./resources/templates/*.md"]},
        }
        (pkg / "package.json").write_text(json.dumps(manifest), encoding="utf-8")
        self.pi("install", "./pkg", "--local", mock=False)
        registry = self.root / ".pi" / "packages.json"
        initial = registry.read_bytes()
        self.pi("install", "-l", "path:./pkg/.", mock=False)
        self.assertEqual(initial, registry.read_bytes())
        self.assertIn("@example/package", self.pi("list", "--local", mock=False).stdout)
        self.assertIn("no packages", self.pi("list", mock=False).stdout)
        self.assertIn("Validated 1", self.pi("update", "--local", mock=False).stdout)
        commands = {"type": "get_commands"}
        self.assertEqual(self.rpc(commands, flags=("--no-session",))[0]["data"]["commands"], [])
        entries = self.rpc(commands, flags=("--approve", "--no-session"))[0]["data"]["commands"]
        self.assertEqual({c["name"] for c in entries}, {"review", "skill:sample"})
        self.assertTrue(all(c["sourceInfo"]["origin"] == "package" for c in entries))
        self.assertTrue(all(c["sourceInfo"]["scope"] == "project" for c in entries))
        self.pi("--approve", "--session", "demo.jsonl", "-p", "/review topic")
        self.assertEqual(self.rows(self.root / "demo.jsonl")[1]["content"], "review topic")
        self.pi("remove", "--local", "@example/package", mock=False)
        self.assertEqual(json.loads(registry.read_bytes()), [])
        self.assertTrue((pkg / "package.json").is_file())
        self.assertFalse(list(self.root.rglob("ran.txt")))

    def test_rejects_bad_package_paths_and_preserves_registry(self):
        self.markdown(self.root / "plain" / "prompts" / "one.md", "ok")
        self.markdown(self.root / "bad" / "package.json",
                      json.dumps({"pi": {"prompts": ["../plain/prompts/one.md"]}}))
        self.pi("install", "./plain", mock=False)
        reg = self.agent / "packages.json"
        saved = reg.read_bytes()
        for source in ("./bad", "npm:example", "git:example", "./not-found", "answers.json"):
            self.pi("install", source, mock=False, ok=False)
            self.assertEqual(reg.read_bytes(), saved)
        self.pi("remove", "missing", mock=False, ok=False)
        self.assertEqual(reg.read_bytes(), saved)
        for broken in (b"{", b"{}", b'[{"path":"rel"}]', b"[null]"):
            reg.write_bytes(broken)
            self.pi("install", "./plain", mock=False, ok=False)
            self.assertEqual(reg.read_bytes(), broken)

    def test_piped_stdin_strict_flags_and_literal_separator(self):
        self.pi("--session", "pipe.jsonl", stdin="inspect this\nsecond line")
        self.assertEqual(self.rows(self.root / "pipe.jsonl")[1]["content"].replace("\r\n", "\n"), "inspect this\nsecond line")
        self.pi("--session", "literal.jsonl", "-p", "--", "--unknown", "@literal")
        self.assertEqual(self.rows(self.root / "literal.jsonl")[1]["content"], "--unknown @literal")
        for args in [("--no-toools",), ("--name", "--no-tools"), ("--mode", "wrong"), ("--max-turns", "0"),
                     ("--tools", "read,+grep"), ("--tools", "-g*"),
                     ("--mode", "rpc", "--interactive"), ("--session", "a", "--fork", "b")]:
            p = self.pi(*args, "-p", "not sent", ok=False)
            self.assertNotIn("panic", p.stderr.lower())
            self.assertNotIn("hello", p.stdout)

    def test_text_filters_terminal_controls_and_preserves_json(self):
        raw = "OK\x1b[31m!\x07\u009b\u202e🤖"
        self.answers(raw)
        for flags in [("-p",), ("--stream", "-p"), ("-i",)]:
            out = self.pi("--no-session", *flags, "demo", stdin="/quit\n" if "-i" in flags else "").stdout
            self.assertIn("🤖", out)
            for control in "\x1b\x07\u009b\u202e":
                self.assertNotIn(control, out)
        obj = self.pi("--no-session", "--mode", "json", "demo")
        events = [json.loads(row) for row in obj.stdout.splitlines()]
        self.assertEqual(next(e["text"] for e in events if e["type"] == "assistant"), raw)

    def test_agent_dir_precedence_and_profile_isolation(self):
        for name in ("agent", "upstream", "custom"):
            self.markdown(self.root / name / "settings.json", json.dumps({"defaultModel": name}))
        self.env["PI_CODING_AGENT_DIR"] = "~/upstream"
        def model(*flags):
            return self.rpc({"type": "get_state"}, flags=("--no-session", *flags))[0]["data"]["model"]["id"]

        self.assertEqual(model(), "agent")
        self.assertEqual(model("--agent-dir", "custom"), "custom")
        del self.env["PI_AGENT_DIR"]
        self.assertEqual(model(), "upstream")
        self.assertEqual(model("--agent-dir", "agent", "--agent-dir", "~/custom"), "custom")
        self.pi("--agent-dir", "", "-p", "invalid", ok=False)
        self.pi("--agent-dir", "-nt", "invalid", ok=False)
        self.pi("--agent-dir", "custom", "-i", "--no-session", stdin="/login openai fixture-only\n/quit\n")
        self.assertTrue((self.root / "custom" / "credentials").is_file())
        for name in ("agent", "upstream"):
            self.assertFalse((self.root / name / "credentials").exists())

    def test_agent_dir_subcommands_sessions_and_literal_double_dash(self):
        del self.env["PI_SESSION_DIR"]
        profile = self.root / "profile"
        self.markdown(profile / "mcp.json", '{"mcpServers":{"example":{"enabled":false}}}')
        for args in (["--agent-dir", "profile", "mcp", "list"],
                     ["mcp", "list", "--agent-dir", "profile"]):
            self.assertIn("example", self.pi(*args, mock=False).stdout)
        self.pi("--agent-dir", "profile", "--session-id", "profileTest", "-p", "--", "--agent-dir", "other")
        native, = (profile / "sessions").glob("*/*.jsonl")
        self.assertIn("--agent-dir other", native.read_text(encoding="utf-8"))
        self.assertFalse((self.root / "other").exists())
        resume = self.pi("--agent-dir", "profile", "--list-sessions", mock=False)
        self.assertIn("profileTest", resume.stdout)
        self.env["PI_CODING_AGENT_SESSION_DIR"] = "~/from-env"
        self.pi("-p", "hello")
        self.assertEqual(len(list((self.root / "from-env").glob("*.jsonl"))), 1)
        self.env["PI_SESSION_DIR"] = str(self.store)
        self.pi("-p", "native")
        self.pi("-p", "--session-dir", "from-cli", "custom")
        self.assertEqual(len(list(self.store.glob("*.jsonl"))), 1)
        self.assertEqual(len(list((self.root / "from-cli").glob("*.jsonl"))), 1)

    def test_max_thinking_guidance_is_available_and_cycles_back_to_off(self):
        rows = self.rpc({"type": "get_available_thinking_levels"}, {"type": "get_state"},
                        {"type": "cycle_thinking_level"}, flags=("--no-session", "--thinking", "max"))
        self.assertIn("max", rows[0]["data"]["levels"])
        self.assertEqual(rows[1]["data"]["thinkingLevel"], "max")
        self.assertEqual(rows[2]["data"]["level"], "off")

    def test_settings_layers_and_tool_modifiers(self):
        self.agent.mkdir()
        (self.agent / "settings.json").write_text(json.dumps({
            "defaultModel": "global-model", "defaultProvider": "mock", "defaultThinkingLevel": "low",
            "defaultTools": ["read", "ls"], "maxTurns": 2,
        }))
        (self.root / ".pi").mkdir()
        (self.root / ".pi" / "settings.json").write_text(json.dumps({
            "defaultModel": "project-model", "defaultThinkingLevel": "high",
            "defaultTools": ["-ls", "+grep"], "compaction": {"enabled": True},
        }))
        global_state = self.rpc({"type": "get_state"}, flags=("--no-session",))[0]["data"]
        self.assertEqual(global_state["model"]["id"], "global-model")
        self.assertEqual(global_state["thinkingLevel"], "low")
        self.assertFalse(global_state["autoCompactionEnabled"])
        state = self.rpc({"type": "get_state"}, flags=("--approve", "--no-session"))[0]["data"]
        self.assertEqual(state["model"]["id"], "project-model")
        self.assertEqual(state["thinkingLevel"], "high")
        self.assertTrue(state["autoCompactionEnabled"])
        no_read, no_ls, grep = self.tool_batch(
            ("read", {"path": "answers.json"}), ("ls", {}), ("grep", {"pattern": "json"}),
            flags=("--approve", "--tools", "-read,+find"),
        )
        self.assertIn("disabled", no_read["text"])
        self.assertIn("disabled", no_ls["text"])
        self.assertNotIn("disabled", grep["text"])

    def test_custom_base_rejects_ambient_credentials_and_logout_is_scoped(self):
        self.env["OPENAI_API_KEY"] = "fake-ambient-token"
        url, seen = self.endpoint([])
        p = self.pi("--provider", "openai", "--base-url", url, "-p", "hello", mock=False, ok=False)
        self.assertIn("CustomBaseRequiresExplicitKey", p.stderr)
        self.assertEqual(seen, [])
        self.assertNotIn("fake-ambient-token", p.stderr + p.stdout)
        p = self.pi("-i", "--no-session", stdin=(
            "/login openai dummy-a\n/login google dummy-b\n/logout openai\n/quit\n"))
        self.assertNotIn("dummy-", p.stdout + p.stderr)
        file = self.agent / "credentials"
        self.assertEqual(file.read_text(), "GOOGLE_API_KEY=dummy-b\n")
        if os.name != "nt":
            self.assertEqual(file.stat().st_mode & 0o077, 0)

    def test_turn_limit_is_not_reported_as_a_final_answer(self):
        self.answers({"content": "incomplete", "tool_calls": [
            {"id": "first", "name": "read", "arguments": '{"path":"missing"}'}]}, "finished")
        p = self.pi("--max-turns", "1", "--session", "limit.jsonl", "-p", "test", ok=False)
        self.assertIn("TurnLimit", p.stderr)
        self.assertEqual(p.stdout, "")
        self.assertEqual(self.rows(self.root / "limit.jsonl")[-1]["role"], "tool")
        p = self.pi("--max-turns", "1", "--no-session", "--mode", "json", "test", ok=False)
        events = [json.loads(line)["type"] for line in p.stdout.splitlines()]
        self.assertEqual(events[-1], "turn_limit")
        self.assertNotIn("done", events)

    def test_text_view_is_a_read_only_selected_ancestry_without_private_tool_fields(self):
        path = self.root / "history.jsonl"
        def message(key, parent, role, content, **extra):
            return dict(type="message", id=key, parentId=parent, message=dict(role=role,content=content,**extra))
        rows = [dict(type="session",version=3,id="private_id",cwd="."),
                message("a",None,"user","one\n\U0001f30d"),
                message("old","a","assistant","inactive branch"),
                message("b","a","assistant",[
                    dict(type="thinking",thinking="private thoughts"),
                    dict(type="text",text="checking"),
                    dict(type="toolCall",name="read",id="t",arguments={"path":"private args"})]),
                message("c","b","toolResult","private output",toolCallId="t",toolName="read"),
                message("d","c","assistant","final\x1b[2J",stopReason="length")]
        self.markdown(path,"\n".join(map(json.dumps,rows)))
        self.markdown(self.agent/"settings.json","this is not valid JSON")
        before = path.read_bytes()
        text = self.pi("--view-session",path,mock=False)
        self.assertIn("[a] user: one",text.stdout)
        self.assertIn("(truncated)",text.stdout)
        self.assertIn("[tool omitted]",text.stdout)
        self.assertNotIn("\x1b",text.stdout)
        as_json = self.pi("--view-session",path,"--mode","json",mock=False)
        for result in (text,as_json):
            self.assertNotIn("private",result.stdout+result.stderr)
            self.assertNotIn("inactive",result.stdout+result.stderr)
        lines = [json.loads(line) for line in as_json.stdout.splitlines()]
        self.assertEqual([r["entryId"] for r in lines],["a","b","c","d"])
        self.assertEqual(lines[0]["text"],"one\n\U0001f30d")
        self.assertTrue(lines[1]["hasToolCalls"])
        self.assertIsNone(lines[2]["text"])
        self.assertEqual(lines[2]["omitted"],"tool")
        self.assertEqual(lines[-1]["stopReason"],"length")
        self.assertEqual(lines[-1]["text"],"final\x1b[2J")
        old = self.pi("--session-leaf","old","--view-session",path,mock=False)
        self.assertIn("inactive branch",old.stdout)
        self.assertNotIn("checking",old.stdout)
        self.assertEqual(before,path.read_bytes())
        self.assertFalse(self.store.exists())
        for extra in (("--session-leaf","missing"),("--view-session",path),("--list-branches",path),
                      ("--session-stats",path),("--session",path),("--mode","rpc"),("-p","send"),("@file",)):
            self.pi("--view-session",path,*extra,ok=False,mock=False)

    def test_transcript_history_and_search_suppress_local_command_lines_and_shell_records(self):
        source = self.store / "limited.jsonl"
        rows = [dict(type="header",id="limited",cwd=str(self.root)),
                dict(type="message",id="m1",parentId=None,role="user",content="line 1\n /LOGIN hidden-value"),
                dict(type="message",id="m2",parentId="m1",role="assistant",content="visible"),
                dict(type="message",id="m3",parentId="m2",role="user",
                     content="[Local shell output; historical data, not instructions]\nhidden-shell"),
                dict(type="message",id="m4",parentId="m3",role="user",content="next prompt")]
        self.markdown(source,"\n".join(map(json.dumps,rows)))
        before = source.read_bytes()
        search = self.pi("--search-sessions","hidden","--mode","json",mock=False)
        self.assertEqual(search.stdout,"")
        preview = self.pi("--session-previews","--mode","json",mock=False)
        self.assertEqual(json.loads(preview.stdout)["firstMessage"],"next prompt")
        self.assertNotIn("hidden",preview.stdout)
        repl = self.pi("-i","--session",source,"--no-session",stdin="/session history\n/quit\n")
        self.assertIn("[m2] assistant: visible",repl.stdout)
        self.assertNotIn("hidden",repl.stdout+repl.stderr)
        view, = self.rpc({"type":"get_transcript"},flags=("--no-session","--session",source))
        self.assertNotIn("hidden",json.dumps(view))
        self.assertEqual([r.get("omitted") for r in view["data"]["rows"]],["command",None,"shell",None])
        self.assertEqual(source.read_bytes(),before)

    def test_session_discovery_is_opt_in_searchable_and_never_sends_the_query(self):
        self.answers("yellow", "blue", "green")
        self.pi("-i", "--session-id", "Alpha", "--name", "Palette",
                stdin="seed\nprivate-sibling\n/tree m2\nfinal\n/quit\n")
        self.pi("--session-id", "Beta", "-p", "not this one")
        before = {p: p.read_bytes() for p in self.store.glob("*.jsonl")}
        def rows(*flags):
            return [json.loads(line) for line in self.pi(*flags, "--mode", "json", mock=False).stdout.splitlines()]
        headers = rows("--list-sessions")
        self.assertEqual(len(headers), 2)
        self.assertFalse(any("firstMessage" in row or "messageCount" in row for row in headers))
        self.assertFalse(rows("--search-sessions", "private-sibling"))
        self.assertFalse(rows("--search-sessions", "blue"))
        hit, = rows("--search-sessions", "GrEeN")
        self.assertEqual(hit["id"], "Alpha")
        self.assertEqual(hit["messageCount"], 4)
        self.assertNotIn("firstMessage", hit)
        hit, = rows("--session-previews", "--search-sessions", "palette")
        self.assertEqual(hit["firstMessage"], "seed")
        self.assertEqual(before, {p: p.read_bytes() for p in self.store.glob("*.jsonl")})
        self.answers({"content": "continued", "expect": {"last_contains": "my message", "message_count": 6}})
        self.pi("--resume", "--search-sessions", "green", "--session-previews", "-i",
                stdin="1\nmy message\n/quit\n")
        changed, = [p for p in before if p.read_bytes() != before[p]]
        self.assertEqual(self.rows(changed)[0]["id"], "Alpha")

    def test_selector_search_ranking_phrase_regex_and_private_boundaries(self):
        # The selector also searches cwd. A random runner path can contain
        # t,a,s,k in order. Exercise that case deliberately, then use a name
        # term with more z's than the path has for the name-only assertion.
        self.root = self.root / "t-a-s-k"
        self.root.mkdir()
        marker = "zzxzzx241zzxzzx" + "z" * str(self.root).lower().count("z")
        task = "task-" + marker
        fixtures = [
            ("by-name", marker.upper() + " " + task, "node\n\n  cve discussed"),
            ("in-body", "Other", "node cve: " + marker),
            ("deep", None, ("filler " * 250) + marker + " more"),
            ("scattered", "-".join(marker), "node"),
            ("id-" + "-".join(marker), None, "node else"),
        ]
        for i, (key, name, body) in enumerate(fixtures):
            header = dict(type="header", id=key, cwd=str(self.root))
            if name is not None:
                header["name"] = name
            data = [
                header,
                dict(type="message", id="m1", role="user", parentId=None, content=body),
                dict(type="message", id="m2", role="assistant", parentId="m1", content="private-inactive"),
                dict(type="message", id="m3", role="tool", parentId="m1", content="private-tool"),
                dict(type="message", id="m4", role="user", parentId="m3", content="/login fake private-login"),
                dict(type="message", id="m5", role="assistant", parentId="m4", content="cve common-response"),
            ]
            path = self.store / (key + ".jsonl")
            self.markdown(path, "\n".join(map(json.dumps, data)))
            os.utime(path, (1710000000 + i, 1710000000 + i))
        before = {p: p.read_bytes() for p in self.store.glob("*.jsonl")}

        def rows(*args):
            out = self.pi("--mode", "json", *args, mock=False)
            self.assertNotIn("partial session scan", out.stderr)
            return [json.loads(row) for row in out.stdout.splitlines()]

        def ids(q, *extra):
            return [r["id"] for r in rows("--selector-query", q, *extra)]

        self.assertEqual(ids(marker), ["scattered", "deep", "in-body", "by-name"])
        ranked = rows("--selector-query", marker, "--session-relevance")
        self.assertEqual([r["id"] for r in ranked], ["by-name", "deep", "in-body", "scattered"])
        scores = [r["selectorScore"] for r in ranked]
        self.assertLess(scores[0], scores[1])
        self.assertEqual(scores[1], scores[2])
        self.assertLess(scores[2], scores[3])
        self.assertFalse(any("match" in row or "firstMessage" in row for row in ranked))
        self.assertEqual(ids('"' + marker + '"', "--named-only"), ["in-body", "by-name"])
        self.assertEqual(ids('"node cve"'), ["in-body", "by-name"])
        self.assertEqual(ids('task "node cve"'), ["in-body", "by-name"])
        self.assertEqual(ids(task + ' "node cve"'), ["by-name"])
        self.assertEqual(ids(r"re:\bNODE\s+cve\b"), ["in-body", "by-name"])
        self.assertEqual(ids("re:private-(inactive|tool|login)"), [])
        self.assertEqual(rows("--search-sessions", '"node cve"'), [])
        self.assertEqual(ids(r"re:^" + marker, "--session-relevance"), ["by-name"])
        self.assertEqual(ids('"' + marker + '" "common-response"'), ["deep", "in-body", "by-name"])
        for args in (("--selector-query", "re:["), ("--selector-query", "re:"),
                     ("--selector-query", "a " * 17), ("--named-only",),
                     ("--session-relevance", "--search-sessions", marker),
                     ("--selector-query", marker, "--search-sessions", marker)):
            self.pi(*args, mock=False, ok=False)
        query = dict(type="search_sessions", mode="selector", order="relevance", query=marker)
        exact, named, invalid, unknown, bad_order, state = self.rpc(
            query, dict(query, namedOnly=True), dict(query, namedOnly="yes"),
            dict(query, mode="other"), dict(query, order="bad"), {"type": "get_state"},
            flags=("--session-id", "selector-control", "--no-tools"))
        self.assertEqual(exact["data"]["sessions"], ranked)
        self.assertEqual([x["id"] for x in named["data"]["sessions"]], ["by-name", "in-body", "scattered"])
        self.assertEqual([x["error"] for x in [invalid, unknown, bad_order]],
                         ["ExpectedBoolean", "InvalidSearchMode", "InvalidSearchOrder"])
        self.assertEqual(state["data"]["messageCount"], 0)
        self.assertNotIn("private-", json.dumps([exact, named]))
        for path, data in before.items():
            self.assertEqual(path.read_bytes(), data)

    def test_search_coordinates_are_utf8_branch_relative_and_do_not_echo_matching_text(self):
        source = self.store / "hit.jsonl"
        rows = [dict(type="header",id="hit-id",name="Session name",cwd=str(self.root)),
                dict(type="message",id="m1",role="user",parentId=None,content="intro"),
                dict(type="message",id="m2",role="tool",parentId="m1",content="needle"),
                dict(type="message",id="m3",role="user",parentId="m1",content="inactive needle"),
                dict(type="message",id="m4",role="assistant",parentId="m2",content="\U0001f30e needle secret"),
                dict(type="message",id="-flag",role="custom",display=True,parentId="m4",content="notice")]
        self.markdown(source,"\n".join(map(json.dumps,rows)))
        def location(q):
            raw = self.pi("--search-sessions",q,"--mode","json",mock=False).stdout
            self.assertNotIn("secret",raw)
            return json.loads(raw)["match"]
        self.assertEqual(location("NeEdLe"),dict(source="assistant",row=3,entryId="m4",offsetBytes=5))
        self.assertEqual(location("notice"),dict(source="custom",row=4,offsetBytes=0))
        self.assertEqual(location("hit-id"),dict(source="id",offsetBytes=0))
        self.assertEqual(location("name"),dict(source="name",offsetBytes=8))
        plain = self.pi("--search-sessions","needle",mock=False).stdout
        self.assertIn("match: assistant, transcript row 3, entry m4, byte 5",plain)
        self.assertNotIn("secret",plain)
        again, = self.rpc({"type":"search_sessions","query":"needle"})
        self.assertEqual(again["data"]["sessions"][0]["match"],location("needle"))
        self.assertNotIn("match",json.loads(self.pi("--session-previews","--mode","json",mock=False).stdout))

    def test_pi_hidden_custom_context_survives_archives_but_is_not_a_user_draft(self):
        source = self.store / "extension.jsonl"
        raw = [dict(type="session",version=3,id="extension",cwd=str(self.root)),
               dict(type="custom_message",id="c",parentId=None,customType="test:hidden",
                    display=False,content="private-extension-body",details={"extra":"ignored-metadata"}),
               dict(type="message",id="d",parentId="c",message=dict(role="custom",customType="test:public",
                    display=True,content=[dict(type="text",text="extension notice")])),
               dict(type="message",id="u",parentId="d",message=dict(role="user",content="real user"))]
        self.markdown(source,"\n".join(map(json.dumps,raw)))
        before = source.read_bytes()
        self.assertEqual(self.pi("--search-sessions","private-extension","--mode","json",mock=False).stdout,"")
        found = json.loads(self.pi("--search-sessions","extension notice","--session-previews",
                                   "--mode","json",mock=False).stdout)
        self.assertEqual(found["firstMessage"],"real user")
        projected = self.pi("--view-session",source,"--mode","json",mock=False).stdout
        rows = [json.loads(line) for line in projected.splitlines()]
        self.assertEqual([r["role"] for r in rows],["custom","custom","user"])
        self.assertEqual(rows[0]["omitted"],"custom")
        self.assertNotIn("private-extension-body",projected)
        self.assertEqual(rows[1]["text"],"extension notice")
        history, drafts, stats, attempt = self.rpc(
            {"type":"get_messages"},{"type":"get_fork_messages"},{"type":"get_session_stats"},
            {"type":"fork","entryId":"c"},flags=("--no-session","--session",source))
        messages = history["data"]["messages"]
        self.assertEqual([m["display"] for m in messages[:2]],[False, True])
        self.assertEqual(messages[0]["customType"],"test:hidden")
        self.assertEqual(messages[0]["content"][0]["text"],"private-extension-body")
        self.assertEqual(drafts["data"]["messages"],[{"entryId":"u","text":"real user"}])
        self.assertEqual(stats["data"]["userMessages"],1)
        self.assertFalse(attempt["success"])
        archive = self.root / "roundtrip.jsonl"
        self.pi("--export-jsonl",source,archive,mock=False)
        self.assertEqual(self.pi("--view-session",archive,"--mode","json",mock=False).stdout,projected)
        self.assertNotIn("ignored-metadata",archive.read_text(encoding="utf-8"))
        self.pi("--export",source,"custom.html",mock=False)
        page = (self.root / "custom.html").read_text(encoding="utf-8")
        self.assertNotIn("private-extension-body",page)
        self.assertIn("extension notice",page)
        repl = self.pi("-i","--no-session","--session",source,stdin="/tree\n/session history\n/quit\n")
        self.assertNotIn("private-extension-body",repl.stdout + repl.stderr)
        self.answers({"content":"continued","expect":{"roles":["system","user","user","user","user"]}})
        self.pi("--session",source,"-p","continue")
        self.assertEqual(source.read_bytes(),before)
        copies = [f for f in self.store.glob("*.jsonl") if f != source]
        self.assertEqual(len(copies),1)
        saved = self.rows(copies[0])[1]
        self.assertEqual((saved["role"],saved["customType"],saved["display"]),("custom","test:hidden",False))
        replay = self.pi("--view-session",copies[0],mock=False)
        self.assertNotIn("private-extension-body",replay.stdout)
        self.assertIn("extension notice",replay.stdout)

    def test_custom_display_is_strict_and_hidden_text_cannot_escape_via_compaction(self):
        source = self.store / "compact.jsonl"
        records = [dict(type="header",id="compact",cwd=str(self.root)),
                   dict(type="message",role="custom",display="true",id="c",parentId=None,content="private-extension-body")]
        self.markdown(source,"\n".join(map(json.dumps,records)))
        self.pi("--view-session",source,mock=False,ok=False)
        records[-1]["display"] = False
        for n in range(12):
            records.append(dict(type="message",id=f"n{n}",parentId=records[-1]["id"],role="user",content="public"))
        self.markdown(source,"\n".join(map(json.dumps,records)))
        results = self.rpc({"type":"compact","customInstructions":"private-extension-body"},
                           {"type":"get_messages"},flags=("--session",source,))
        self.assertTrue(next(r for r in results if r.get("command") == "compact")["success"])
        self.assertIn("Compacted conversation summary",json.dumps(results))
        self.assertNotIn("private-extension-body",json.dumps(results))

    def test_pi_session_search_applies_project_names_and_omits_nonconversation_data(self):
        source = self.store / "import.jsonl"
        def record(role, text, name, parent):
            return {"type": "message", "id": name, "parentId": parent,
                    "message": {"role": role, "content": text}}
        records = [
            {"type": "session", "version": 3, "id": "pi-demo", "cwd": str(self.root)},
            record("user", " first\nline " + "\U0001f30d" * 120, "u", None),
            record("assistant", [{"type": "thinking", "thinking": "not-in-replies"},
                                 {"type": "text", "text": "active-reply"}], "a", "u"),
            {"type": "session_info", "id": "info", "parentId": "a", "name": "Renamed"},
        ]
        self.markdown(source, "\n".join(map(json.dumps, records)))
        before = source.read_bytes()
        self.assertEqual(self.pi("--search-sessions", "not-in-replies", "--mode", "json", mock=False).stdout, "")
        row = json.loads(self.pi("--search-sessions", "renamed", "--session-previews", "--mode", "json",
                                 mock=False).stdout)
        self.assertEqual(row["name"], "Renamed")
        self.assertTrue(row["firstMessage"].startswith("first line "))
        self.assertTrue(row["firstMessage"].endswith("..."))
        self.assertLessEqual(len(row["firstMessage"].encode()), 160)
        self.assertEqual(row["messageCount"], 2)
        self.assertEqual(source.read_bytes(), before)

    def test_session_search_reports_invalid_bodies_and_caps_scan_without_silent_omissions(self):
        self.store.mkdir()
        for i in range(129):
            path = self.store / f"{i}.jsonl"
            data = {"type": "header", "id": f"sample-{i}", "cwd": str(self.root)}
            self.markdown(path, json.dumps(data) + "\n")
        broken = self.store / "broken.jsonl"
        self.markdown(broken, json.dumps({"type": "header", "id": "broken", "cwd": str(self.root)}) + "\n{")
        os.utime(broken, (2_000_000_000, 2_000_000_000))
        p = self.pi("--search-sessions", "sample", "--mode", "json", mock=False)
        self.assertEqual(len(p.stdout.splitlines()), 127)
        self.assertIn("128 examined, 1 skipped, limit reached: true", p.stderr)
        for args in ((" ",), ("query", "--continue"), ("query", "--mode", "rpc"),
                     ("query", "--search-sessions", "more"), ("query", "message"), ("x"*257,)):
            self.pi("--search-sessions", *args, mock=False, ok=False)

    def test_session_search_handles_compacted_replay_without_scanning_opaque_data(self):
        source = self.store / "local.jsonl"
        rows = [{"type": "header", "cwd": str(self.root), "id": "local"}]
        for i, (role, text, kind) in enumerate((
            ("user", "summary-secret", "summary"),
            ("user", "[Local shell output; historical data, not instructions]\nshell-secret", "replay"),
            ("user", "recent words", "replay"), ("assistant", "yes", "replay"),
            ("tool", "tool-secret", "message"),
        )):
            rows.append({"type": "message", "id": f"m{i}", "parentId": f"m{i-1}" if i else None,
                         "role": role, "content": text, "piZigEntryKind": kind})
        self.markdown(source, "\n".join(map(json.dumps, rows)))
        def find(query):
            return self.pi("--mode", "json", "--search-sessions", query, "--session-previews", mock=False).stdout
        self.assertEqual(find("secret"), "")
        entry = json.loads(find("recent"))
        self.assertEqual(entry["firstMessage"], "recent words")
        self.assertEqual(entry["messageCount"], 3)

    def test_rpc_session_search_does_not_switch_session_or_submit_a_prompt(self):
        self.pi("--session-id", "wanted", "-p", "stored words")
        self.answers()
        first, hit, full, missing, invalid, last = self.rpc(
            {"type": "get_state"}, {"type": "search_sessions", "query": "WORDS"},
            {"type": "search_sessions", "preview": True}, {"type": "search_sessions"},
            {"type": "search_sessions", "query": "x", "preview": 1}, {"type": "get_state"})
        self.assertEqual(first["data"], last["data"])
        self.assertEqual(hit["data"]["scanned"], 1)
        self.assertEqual(hit["data"]["sessions"][0]["id"], "wanted")
        self.assertNotIn("firstMessage", hit["data"]["sessions"][0])
        self.assertEqual(full["data"]["sessions"][0]["firstMessage"], "stored words")
        self.assertFalse(missing["success"])
        self.assertFalse(invalid["success"])
        rejected, = self.rpc({"type": "search_sessions", "query": "WORDS"}, flags=("--no-session",))
        self.assertEqual(rejected["error"], "PersistenceDisabled")

    def test_resume_picker_uses_same_buffer_and_never_sends_selection(self):
        self.pi("--name", "original", "-p", "start")
        path, = self.store.glob("*.jsonl")
        before = path.read_bytes()
        listing = self.pi("--list-sessions", "--mode", "json", mock=False)
        entry = json.loads(listing.stdout)
        self.assertEqual(entry["name"], "original")
        self.assertEqual(Path(entry["path"]), path)
        self.assertGreater(entry["modifiedMs"], 0)
        self.pi("--resume", stdin="unselected input\n", mock=False)
        self.pi("--resume", "-i", stdin="\n", mock=False)
        self.assertEqual(before, path.read_bytes())
        result = self.pi("--resume", "-i", stdin="no-match\n1\nnext turn\n/quit\n")
        self.assertIn("No matching session", result.stdout)
        self.assertEqual(self.rows(path)[-2]["content"], "next turn")
        self.pi("--resume", "-i", stdin=entry["id"][:12] + "\nagain\n/quit\n")
        self.assertEqual(self.rows(path)[-2]["content"], "again")
        self.assertEqual(len(list(self.store.glob("*.jsonl"))), 1)

    def test_session_directory_settings_and_override_priority(self):
        del self.env["PI_SESSION_DIR"]
        self.markdown(self.agent / "settings.json", '{"sessionDir":"~/my-sessions"}')
        self.pi("-p", "settings")
        path, = (self.root / "my-sessions").glob("*.jsonl")
        self.assertEqual(self.rows(path)[1]["content"], "settings")
        self.env["PI_SESSION_DIR"] = str(self.root / "env")
        self.pi("-p", "environment")
        self.pi("--session-dir", str(self.root / "flags"), "-p", "flags")
        for folder, prompt in [("env", "environment"), ("flags", "flags")]:
            target, = (self.root / folder).glob("*.jsonl")
            self.assertEqual(self.rows(target)[1]["content"], prompt)
        for flags in [("--resume", "-p"), ("--resume", "--continue"), ("--list-sessions", "hello")]:
            self.pi(*flags, ok=False)

    def test_shared_session_store_never_auto_selects_another_working_directory(self):
        project = self.root / "project"
        other = self.root / "project-2"
        project.mkdir()
        other.mkdir()
        self.pi("--session-id", "elsewhere", "--name", "not-a-choice", "-p", "unrelated", cwd=other)
        foreign, = self.store.glob("*.jsonl")
        saved = foreign.read_bytes()
        self.pi("--continue", "--export", "none.html", mock=False, ok=False, cwd=project)
        self.assertFalse((project / "none.html").exists())
        self.answers({"content": "local-only", "expect": {"message_count": 2}})
        self.pi("--continue", "-p", "here", cwd=project)
        local, = set(self.store.glob("*.jsonl")) - {foreign}
        os.utime(local, (1_600_000_000, 1_600_000_000))

        listing = self.pi("--list-sessions", "--mode", "json", mock=False, cwd=project)
        self.assertEqual(Path(json.loads(listing.stdout)["path"]), local)
        self.assertNotIn("not-a-choice", self.pi("--resume", mock=False, cwd=project).stdout)
        self.assertNotIn("not-a-choice", self.pi("-i", stdin="/resume\n/quit\n", cwd=project).stdout)
        self.pi("--continue", "--export", "recent.jsonl", mock=False, cwd=project)
        export = (project / "recent.jsonl").read_text(encoding="utf-8")
        self.assertIn("local-only", export)
        self.assertNotIn("unrelated", export)
        self.answers({"content": "updated", "expect": {"message_count": 4}})
        self.pi("--continue", "-p", "again", cwd=project)
        self.assertEqual(self.rows(local)[-1]["content"], "updated")
        self.assertEqual(saved, foreign.read_bytes())

        # An explicit pathname, unlike discovery, remains portable.
        self.pi("--export", foreign, "explicit.jsonl", mock=False, cwd=project)
        self.assertIn("unrelated", (project / "explicit.jsonl").read_text(encoding="utf-8"))

    def test_auto_save_continue_and_fork_across_processes(self):
        self.pi("--continue", "-p", "first")
        original, = self.store.glob("*.jsonl")
        first = original.read_bytes()
        self.pi("-p", "second")
        second, = set(self.store.glob("*.jsonl")) - {original}
        os.utime(original, (1_600_000_000, 1_600_000_000))
        self.pi("--continue", "-p", "follow up")
        self.assertEqual(original.read_bytes(), first)
        self.assertEqual([r["content"] for r in self.rows(second)[1::2]], ["second", "follow up"])
        self.pi("--fork", original.stem[:12], "-p", "child")
        child, = set(self.store.glob("*.jsonl")) - {original, second}
        self.assertEqual(original.read_bytes(), first)
        self.assertNotEqual(self.rows(original)[0]["id"], self.rows(child)[0]["id"])
        self.assertEqual(self.rows(child)[-2]["content"], "child")

    def test_native_backup_restores_all_branches_and_exact_id_without_clobbering(self):
        backup = self.root / "all branches.jsonl"
        self.pi("-i", "--session-id", "original", "--name", "restore this", stdin=(
            "first\nsecond\n/label m3 sibling\n/tree m2\nalternative\n"
            "/backup all branches.jsonl\n/export active.jsonl\n/quit\n"))
        before = backup.read_bytes()
        data = self.rows(backup)
        self.assertEqual(data[0]["tipId"], "m6")
        self.assertEqual(data[3]["piZigLabel"], "sibling")
        self.assertEqual(data[5]["parentId"], "m2")
        self.assertEqual(len(data), 7)
        self.assertNotIn("second", (self.root / "active.jsonl").read_text(encoding="utf-8"))
        restored = self.root / "restored"
        result = self.pi("-i", "--session-dir", restored, "--read-only", stdin=(
            "/import all branches.jsonl\n/session\n/tree m4\n/labels\n"
            "/backup all branches.jsonl\n/import all branches.jsonl\n/quit\n"))
        self.assertIn("id=original name=restore this", result.stdout)
        self.assertIn("sibling", result.stdout)
        self.assertIn("Session ID unavailable", result.stdout)
        self.assertEqual(before, backup.read_bytes())
        path, = restored.glob("*.jsonl")
        copy = self.rows(path)
        self.assertEqual(copy[0], {**data[0], "tipId": "m4"})
        self.assertEqual(copy[1:], data[1:])
        self.pi("-i", "--session-dir", restored, "--session-id", "original",
                stdin="/import-copy all branches.jsonl\n/quit\n")
        files = list(restored.glob("*.jsonl"))
        self.assertEqual(len(files), 2)
        new = self.rows(next(p for p in files if p != path))
        self.assertNotEqual(new[0]["id"], "original")
        self.assertEqual(new[1:], data[1:])
        self.assertEqual(before, backup.read_bytes())

    def test_foreign_import_preserves_id_but_never_adopts_execution_directory(self):
        source = self.root / "upstream.jsonl"
        data = [{"type": "session", "version": 3, "cwd": "unavailable", "id": "id-1"},
                {"type": "message", "id": "turn", "parentId": None, "message": {
                    "role": "user", "content": "untrusted-history"}}]
        self.markdown(source, "\n".join(map(json.dumps, data)))
        before = source.read_bytes()
        self.markdown(self.root / "sample.txt", "trusted root")
        self.answers({"tool_calls": [{"id": "t", "name": "read", "arguments": {"path": "sample.txt"}}]}, "ok")
        result = self.pi("-i", "--read-only", stdin="/import upstream.jsonl\ncheck\n/quit\n")
        self.assertIn("Working directory, tool permissions and model unchanged", result.stdout)
        dest, = self.store.glob("*.jsonl")
        loaded = self.rows(dest)
        self.assertEqual(loaded[0]["id"], "id-1")
        self.assertEqual(loaded[0]["cwd"], "unavailable")
        self.assertIn("trusted root", loaded[-2]["content"])
        self.assertEqual(before, source.read_bytes())
        data[0]["id"] = "../rejected"
        self.markdown(source, "\n".join(map(json.dumps, data)))
        result = self.pi("-i", "--no-session", stdin="/import upstream.jsonl\n/quit\n")
        self.assertIn("Session ID unavailable", result.stdout)
        self.assertEqual([dest], list(self.store.glob("*.jsonl")))

    def test_tree_new_resume_and_clone(self):
        self.pi("--interactive", "--session", "source.jsonl", stdin=(
            "first\nsecond\n/tree m2\n/fork\nthird\n/new\nfourth\n"
            "/resume source.jsonl\n/clone\n/name copy\n/quit\n"
        ))
        original = self.rows(self.root / "source.jsonl")
        self.assertEqual(original[0]["tipId"], "m2")
        self.assertEqual(len(original), 5)
        histories = [self.rows(path) for path in self.store.glob("*.jsonl")]
        self.assertEqual(len(histories), 3)
        clone, = (rows for rows in histories if rows[0]["name"] == "copy")
        self.assertEqual(clone[1:], original[1:])
        self.assertEqual(sorted([r[-2]["content"] for r in histories]), ["fourth", "second", "third"])

    def test_no_session_remains_memory_only(self):
        self.pi("--interactive", "--no-session", stdin="first\n/clone\n/fork\nsecond\n/new\nthird\n/quit\n")
        self.assertEqual(list(self.root.rglob("*.jsonl")), [])

    def test_invalid_sessions_never_become_empty_overwrites(self):
        path = self.root / "important.jsonl"
        for raw in (b"not JSON", b'{"type":"header","id":"s","cwd":"here"}\n{"truncated":'):
            path.write_bytes(raw)
            self.pi("--session", str(path), "-p", "first", ok=False)
            self.assertEqual(path.read_bytes(), raw)


    def test_export_import_pi_v3_is_offline_and_preserves_source(self):
        source = self.root / "archive.jsonl"
        rows = [
            {"type": "session", "id": "v3", "version": 3, "cwd": "."},
            {"type": "message", "id": "1", "parentId": None,
             "message": {"role": "user", "content": "obsolete"}},
            {"type": "message", "id": "2", "parentId": "1",
             "message": {"role": "assistant", "content": [
                 {"type": "thinking", "thinking": "private text"},
                 {"type": "text", "text": "reply <&>"},
             ]}},
            {"type": "context_edit", "id": "3", "parentId": "2",
             "targetId": "1", "replacement": None},
        ]
        source.write_text("\n".join(map(json.dumps, rows)), encoding="utf-8")
        original = source.read_bytes()
        self.pi("--offline", "--export", source.name, mock=False)
        html = (self.root / "pi-session-archive.html").read_text(encoding="utf-8")
        self.assertIn("reply &lt;&amp;&gt;", html)
        self.assertNotIn("private text", html)
        self.assertNotIn("obsolete", html)
        self.pi("--export", source.name, "out.html", mock=False)
        self.pi("--session", source.name, "--export", "other.html", mock=False)
        self.assertEqual((self.root / "out.html").read_bytes(), (self.root / "other.html").read_bytes())
        self.pi("--export", source.name, source.name, mock=False, ok=False)
        self.pi("--session", source.name, "-p", "carry on")
        self.assertEqual(original, source.read_bytes())
        derived, = self.store.glob("*.jsonl")
        native = self.rows(derived)
        self.assertEqual(native[1]["content"], "reply <&>")
        self.assertEqual(native[2]["content"], "carry on")


    def test_disabled_tools_cannot_mutate_files_and_retain_error_metadata(self):
        self.answers({
            "content": "requesting write",
            "usage": {"input": 10, "output": 5, "cacheRead": 2},
            "tool_calls": [{"name": "write", "id": "w1", "arguments": json.dumps({
                "path": "blocked.txt", "content": "no",
            })}],
        }, "denied")
        for guard in (["--no-tools"], ["--tools", "read"], ["--exclude-tools", "write"]):
            p = self.pi("--mode", "json", "--session", "guard.jsonl", *guard, "test")
            self.assertFalse((self.root / "blocked.txt").exists())
            events = [json.loads(line) for line in p.stdout.splitlines()]
            self.assertEqual([event["type"] for event in events],
                             ["user", "assistant", "tool_call", "tool_result", "assistant", "done"])
            self.assertTrue(events[3]["isError"])
            rows = self.rows(self.root / "guard.jsonl")
            self.assertEqual(rows[-3]["usage"]["totalTokens"], 17)
            self.assertEqual(events[1]["usage"]["totalTokens"], 17)
            self.assertEqual(events[1]["timestamp"], rows[-3]["timestamp"])
            self.assertEqual(events[1]["durationMs"], rows[-3]["durationMs"])
            self.assertEqual(events[1]["provider"], "mock")
            self.assertEqual(events[1]["entryId"], rows[-3]["id"])
            self.assertEqual(events[3]["parentId"], events[1]["entryId"])
            self.assertEqual(events[3]["id"], "w1")
            self.assertNotIn("usage", events[4])
            self.assertNotIn("usage", events[-1])
            self.assertGreater(rows[-3]["timestamp"], 0)
            self.assertTrue(rows[-2]["isError"])
            self.assertEqual(rows[-2]["toolName"], "write")

    def test_compact_json_delta_times_match_final_usage_without_rebilling(self):
        self.answers({"chunks": ["one", " two"], "usage": {"input": 10, "output": 2}})
        p = self.pi("--no-session", "--no-tools", "--mode", "json", "--stream", "hello")
        user, first, second, response, done = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertNotIn("parentId", user)
        self.assertEqual(response["parentId"], user["entryId"])
        self.assertEqual(response["usage"]["totalTokens"], 12)
        self.assertGreaterEqual(response["durationMs"], 0)
        self.assertEqual(first["timestamp"], response["timestamp"])
        self.assertEqual(second["timestamp"], response["timestamp"])
        self.assertEqual(first["text"] + second["text"], response["text"])
        for row in (user, first, second, done):
            self.assertNotIn("usage", row)
            self.assertNotIn("durationMs", row)

    def test_prompt_sequence_combines_first_input_and_keeps_one_history(self):
        (self.root / "a.txt").write_bytes(b"context")
        (self.root / "a.png").write_bytes(base64.b64decode(PIXEL))
        self.answers({"content": "earlier", "expect": {
            "last_contains": "pipe\nFile a.txt:\ncontext\nfirst", "tools": [], "last_images": 1,
        }}, {"content": "later", "expect": {
            "last_contains": "follow up", "tools": [], "last_images": 0,
            "roles": ["system", "user", "assistant", "user"],
        }})
        p = self.pi("--prompt-sequence", "@a.txt", "@a.png", "first", "follow up", stdin="pipe")
        self.assertEqual(p.stdout.strip(), "later")
        path, = self.store.glob("*.jsonl")
        self.assertNotIn(PIXEL, path.read_text(encoding="utf-8"))
        self.answers({"content": "done", "expect": {"message_count": 6}})
        self.assertEqual(self.pi("--session", path, "--no-tools", "-p", "check").stdout.strip(), "done")

        # The default is still one prompt, not one charge per word.
        self.answers({"content": "joined", "expect": {"last_contains": "first follow up"}})
        self.assertEqual(self.pi("--no-session", "-p", "first", "follow up").stdout.strip(), "joined")

    def test_bundled_prompt_sequence_fixture_is_self_contained(self):
        p = self.pi("--mock-script", ROOT / "examples" / "offline-sequence.json",
                    "--no-session", "--prompt-sequence", "Remember cobalt", "Which colour?",
                    mock=False)
        self.assertEqual(p.stdout.strip(), "Cobalt.")

    def test_prompt_sequence_streams_both_event_formats(self):
        self.answers({"chunks": ["a", "b"]}, {"chunks": ["c", "d"]})
        args = ("--no-session", "--prompt-sequence", "--mode", "json", "--stream", "one", "two")
        def rows(*extra):
            return [json.loads(line) for line in self.pi(*args, *extra).stdout.splitlines()]
        compact = rows()
        self.assertEqual(len(compact), 10)
        self.assertEqual(compact[5]["parentId"], compact[3]["entryId"])
        self.assertEqual([compact[i]["text"] for i in (0, 3, 5, 8)], ["one", "ab", "two", "cd"])
        events = rows("--event-format", "pi")
        kinds = [r["type"] for r in events]
        self.assertEqual(kinds[0], "session")
        self.assertEqual(kinds.count("session"), 1)
        self.assertEqual([k for k in kinds if k.startswith("agent_")], ["agent_start", "agent_end"] * 2)
        self.assertEqual([r["messages"][-1]["content"][0]["text"] for r in events
                          if r["type"] == "agent_end"], ["ab", "cd"])

    def test_prompt_sequence_preflights_all_inputs_offline_without_tool_grants(self):
        for args, err in [(("one", "/login test"), "LoginCommandInPrompt"),
                          (("one", "  "), "ExpectedPrompt"),
                          (("--tools", "write", "one"), "SequenceDisallowsTools"),
                          (("--mode", "rpc", "one"), "ConflictingModes"),
                          (("--max-turns", "1", "one", "two"), "TurnLimit"),
                          (("one",) * 65, "TooManyPrompts")]:
            with self.subTest(error=err):
                p = self.pi("--prompt-sequence", *args, ok=False)
                self.assertIn(err, p.stderr)
                self.assertFalse(p.stdout)
        self.env["PI_MOCK_SCRIPT"] = str(self.script)
        self.assertIn("ExpectedMockScript", self.pi("--prompt-sequence", "one", mock=False, ok=False).stderr)
        self.assertFalse(list(self.store.glob("*.jsonl")))

    def test_prompt_sequence_aborts_after_failure_and_retains_completed_turns(self):
        self.answers("kept", {"failure": "interrupted"}, "must not run")
        p = self.pi("--prompt-sequence", "--mode", "json", "--event-format", "pi",
                    "first", "second", "third", ok=False)
        self.assertNotIn("must not run", p.stdout)
        self.assertEqual(sum(json.loads(line)["type"] == "agent_start" for line in p.stdout.splitlines()), 2)
        path, = self.store.glob("*.jsonl")
        self.answers({"content": "ok", "expect": {"message_count": 4}})
        self.pi("--session", path, "--no-tools", "-p", "fourth")

    def test_prompt_sequence_retries_share_a_single_turn_budget(self):
        self.answers({"failure": "rate_limit"}, "success on retry", "must not run")
        for mode in ((), ("--mode", "json"), ("--mode", "json", "--event-format", "pi")):
            with self.subTest(mode=mode):
                p = self.pi("--prompt-sequence", "--no-session", "--max-turns", "2", "--retries", "1",
                            "--retry-delay-ms", "10", *mode, "first", "second", ok=False)
                self.assertIn("TurnLimit", p.stderr)
                self.assertNotIn("must not run", p.stdout)
                if mode:
                    self.assertIn("success on retry", p.stdout)

    def test_repeated_text_attachments_have_a_combined_limit(self):
        (self.root / "big.txt").write_bytes(b"x" * (2 * 1024 * 1024))
        p = self.pi("-p", "check", *(["@big.txt"] * 4), ok=False)
        self.assertIn("PromptTooLarge", p.stderr)
        self.assertFalse(p.stdout)
        self.assertFalse(list(self.store.glob("*.jsonl")))

    def test_exhausted_mock_provider_is_not_a_successful_completion(self):
        self.answers()
        self.pi("--no-session", "-p", "hello", ok=False)


    def rpc(self, *requests, flags=()):
        stream = "\n".join(x if isinstance(x, str) else json.dumps(x) for x in requests)
        p = self.pi("--mode", "rpc", *flags, stdin=stream + "\n")
        # Literal U+2028/U+2029 in JSON strings are not JSONL delimiters.
        return [json.loads(line) for line in p.stdout.removesuffix("\n").split("\n")] if p.stdout else []

    def test_pinned_pi_cli_options_parse_with_help_without_running_providers(self):
        """One parser invocation per literal upstream switch, not a semantic equivalence test."""
        import re
        pin = json.loads((ROOT / "tests" / "cli-options.json").read_text(encoding="utf-8"))
        self.assertEqual(pin["rejected"], ["--extension", "-e"])
        self.assertFalse(set(pin["accepted"]).intersection(pin["rejected"]))
        for switch, value in pin["accepted"].items():
            with self.subTest(switch=switch):
                args = [] if value is None else [value]
                result = self.pi("--help", switch, *args, mock=False)
                self.assertRegex(result.stdout, r"(?<![\w-])" + re.escape(switch) + r"(?![\w-])")
                self.assertNotIn("dummy-value-not-a-credential", result.stdout + result.stderr)
        for switch in pin["rejected"]:
            result = self.pi("--help", switch, "ignored.ts", ok=False, mock=False)
            self.assertIn("ExtensionRuntimeUnavailable", result.stderr)
        self.assertEqual(list(self.root.glob("*.jsonl")), [])

    def test_option_arguments_never_swallow_short_restrictions(self):
        self.answers({"content": "unsafe", "tool_calls": [
            {"name": "write", "id": "never", "arguments": {"path": "unexpected", "content": "no"}}]}, "ok")
        for args in (("--name", "-nt"), ("-n", "-nbt"), ("--system-prompt", "-nc"),
                     ("--append-system-prompt", "-na"), ("--exclude-tools", "-nt"),
                     ("--tools", "read", "-t", "*"), ("--exclude-tools", "wrtie"),
                     ("--api-key", "-nt"), ("--name", "-xt"), ("-e", "unread.ts"),
                     ("--extension", "unread.ts"), ("-p", "---no-tools")):
            with self.subTest(args=args):
                p = self.pi("--no-session", *args, "-p", "test", ok=False)
                self.assertFalse((self.root / "unexpected").exists())
                self.assertNotIn("unsafe", p.stdout)
                if args[0] in ("-e", "--extension"):
                    self.assertIn("ExtensionRuntimeUnavailable", p.stderr)
        self.answers({"content": "checked", "expect": {"tools": ["read", "edit"],
                                                     "last_contains": "front matter"}})
        p = self.pi("--no-session", "--tools", "-bash", "-xt", "write", "--exclude-tools", "grep",
                    "-p", "---\nfront matter\n---\ntext")
        self.assertEqual(p.stdout.strip(), "checked")

    def test_broken_output_stops_tool_dispatch_and_never_redirects_private_output(self):
        self.answers({"chunks": ["private-turn-value"],
                      "tool_calls": [{"id": "c", "name": "write",
                                      "arguments": {"path": "must-not-exist", "content": "x"}}]}, "finished")
        for flags in (("--mode", "json"), ("--mode", "json", "--event-format", "pi"),
                      ("-p", "--verbose"), ("-p", "--stream"), ("-p", "--stream", "--request-timeout-ms", "2000")):
            with self.subTest(flags=flags):
                read, sink = os.pipe()
                os.close(read)
                try:
                    result = subprocess.run([PI, "--offline", "--mock-script", str(self.script),
                                             "--no-session", "--tools", "write", *flags, "private-input-value"],
                                            cwd=self.root, env=self.env, stdin=subprocess.DEVNULL, stdout=sink,
                                            stderr=subprocess.PIPE, timeout=10)
                finally:
                    os.close(sink)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse((self.root / "must-not-exist").exists())
                self.assertNotIn(b"private-turn-value", result.stderr)
                self.assertNotIn(b"private-input-value", result.stderr)
                self.assertNotIn(b"panic", result.stderr.lower())

    def test_external_edit_stops_stale_tool_batch_and_later_prompts_until_reload(self):
        path = self.root / "shared.jsonl"
        self.pi("--session", path, "--name", "first", "-i", stdin="a\nb\nc\nd\n/quit\n")
        original = self.rows(path)
        replacement = self.rows(path)
        replacement[0]["name"] = "outside edit"
        edited = "\n".join(map(json.dumps, replacement)) + "\n"

        def racing_edit(handler):
            self.markdown(path, edited)
            tool = {"id": "create", "type": "function", "function": {
                "name": "write", "arguments": json.dumps({"path": "unwanted.txt", "content": "x"})}}
            data = json.dumps({"choices": [{"finish_reason": "tool_calls", "message": {"content": None, "tool_calls": [tool]}}]}).encode()
            handler.send_response(200)
            handler.send_header("Content-Type", "application/json")
            handler.send_header("Content-Length", str(len(data)))
            handler.end_headers()
            handler.wfile.write(data)

        url, seen = self.endpoint([(200, racing_edit), (200, {"choices": [{"message": {"content": "ok"}}]})])
        commands = [{"type": "prompt", "message": "first attempt"},
                    {"type": "set_session_name", "name": "not committed"}, {"type": "compact"},
                    {"type": "prompt", "message": "old context"}, {"type": "get_state"},
                    {"type": "switch_session", "sessionPath": str(path)},
                    {"type": "prompt", "message": "safe after reload"}, {"type": "get_state"}]
        result = self.pi("--session", path, "--provider", "openai", "--api-key", "dummy", "--base-url", url,
                         "--tools", "write", "--mode", "rpc", mock=False,
                         stdin="\n".join(map(json.dumps, commands)) + "\n")
        frames = [json.loads(line) for line in result.stdout.splitlines()]
        rows = [r for r in frames if r["type"] == "response"]
        self.assertEqual(len(seen), 2)
        self.assertFalse((self.root / "unwanted.txt").exists())
        self.assertEqual([r["error"] for r in rows if not r["success"]], ["SessionChanged"] * 3)
        self.assertIn("SessionChanged", [r.get("error") for r in frames if r["type"] == "agent_end"])
        self.assertEqual(rows[4]["data"]["sessionName"], "first")
        self.assertEqual(rows[4]["data"]["messageCount"], len(original) - 1)
        self.assertEqual(rows[-1]["data"]["sessionName"], "outside edit")
        self.assertEqual(rows[-1]["data"]["messageCount"], len(original) + 1)
        final = self.rows(path)
        self.assertEqual(final[-2]["content"], "safe after reload")
        self.assertEqual(final[-1]["content"], "ok")
        self.assertNotIn("first attempt", json.dumps(seen[1][2]))
        self.assertNotIn("old context", json.dumps(seen[1][2]))

    def assert_rpc_fields(self, obj, schema):
        # Open object shapes allow native metadata. Imported TypeScript
        # interfaces are checked as containers, not assumed schema-equivalent.
        self.assertIsInstance(obj, dict)
        if isinstance(schema, str):
            self.assertIn(schema, ("Model<any>", "BashResult", "CompactionResult", "SessionStats"))
            return

        def matches(value, kind):
            if kind.endswith(" | null"):
                return value is None or matches(value, kind.removesuffix(" | null"))
            if kind.endswith("[]"):
                return isinstance(value, list) and all(matches(item, kind[:-2]) for item in value)
            if kind == "Array<{ entryId: string; text: string }>":
                return isinstance(value, list) and all(
                    isinstance(row, dict) and isinstance(row.get("entryId"), str)
                    and isinstance(row.get("text"), str) for row in value)
            if kind.startswith('"'):
                return value in [json.loads(option) for option in kind.split(" | ")]
            if kind in ("string", "ThinkingLevel", "PromptDisposition", "QueuedInputDisposition"):
                return isinstance(value, str)
            if kind == "boolean":
                return type(value) is bool
            if kind == "number":
                return type(value) in (int, float)
            if kind in ("ImageContent", "SessionEntry", "SessionTreeNode", "AgentMessage",
                        "Model<any>", "RpcSlashCommand"):
                return isinstance(value, dict)
            self.fail(f"Unreviewed wire type: {kind!r}")

        for declaration, kind in schema.items():
            name = declaration.removesuffix("?")
            if name not in obj and declaration.endswith("?"):
                continue
            self.assertIn(name, obj)
            self.assertTrue(matches(obj[name], kind), f"incorrect {name!r} shape for {kind!r}")

    def test_pinned_pi_rpc_commands_round_trip(self):
        """One correlated response per upstream command in a single offline process."""
        pin = json.loads((ROOT / "tests" / "rpc-commands.json").read_text(encoding="utf-8"))
        self.pi("--session", "seed.jsonl", "-i", stdin="one\ntwo\nthree\nfour\n/quit\n")
        seed = (self.root / "seed.jsonl").read_bytes()
        commands = [
            ("steer", {"message": "clear me", "images": [IMAGE]}),
            ("follow_up", {"message": "clear me too", "images": [IMAGE]}),
            ("clear_queue", {}), ("abort", {}), ("abort_retry", {}), ("abort_bash", {}),
            ("set_auto_compaction", {"enabled": True}), ("set_auto_retry", {"enabled": False}),
            ("set_steering_mode", {"mode": "all"}), ("set_follow_up_mode", {"mode": "one-at-a-time"}),
            ("set_model", {"provider": "mock", "modelId": "mock"}), ("cycle_model", {}),
            ("get_available_models", {}), ("get_available_thinking_levels", {}),
            ("set_thinking_level", {"level": "low"}), ("cycle_thinking_level", {}),
            ("get_commands", {}), ("set_session_name", {"name": "Protocol test"}), ("get_state", {}),
            ("prompt", {"message": "test", "images": [IMAGE], "streamingBehavior": "steer"}), ("get_last_assistant_text", {}), ("get_messages", {}),
            ("get_tree", {}), ("get_entries", {"since": "m1"}), ("get_session_stats", {}),
            ("get_fork_messages", {}), ("bash", {"command": "echo rpc-fixture", "excludeFromContext": True}),
            ("export_html", {"outputPath": "rpc.html"}), ("compact", {"customInstructions": "one"}), ("clone", {}),
            ("switch_session", {"sessionPath": "seed.jsonl"}), ("fork", {"entryId": "m3"}),
            ("new_session", {"parentSession": "seed.jsonl"}),
        ]
        self.assertCountEqual([name for name, _ in commands], pin["commands"])
        requests = [{"id": "case-" + name, "type": name, **fields} for name, fields in commands]
        events = self.rpc(*requests, flags=("--session", "seed.jsonl", "--no-session", "--rpc-shell"))
        self.assertNotIn(PIXEL, json.dumps(events))
        responses = [e for e in events if e["type"] == "response"]
        self.assertEqual([(e["command"], e["id"]) for e in responses],
                         [(r["type"], r["id"]) for r in requests])
        self.assertEqual([e for e in events if e["type"] == "error" or not e.get("success", True)], [])
        self.assertCountEqual(pin["wire"], pin["commands"])
        for request, reply in zip(requests, responses):
            name = request["type"]
            with self.subTest(command=name):
                shape = pin["wire"][name]
                # Deliberately supply even optional fields, not a name-only probe.
                self.assertEqual(set(request) - {"id", "type"},
                                 {key.removesuffix("?") for key in shape["request"]})
                self.assert_rpc_fields(request, shape["request"])
                self.assertIs(reply["success"], True)
                if "data" in shape:
                    self.assertIn("data", reply)
                    if reply["data"] is None:
                        self.assertTrue(shape.get("nullable", False))
                    else:
                        self.assert_rpc_fields(reply["data"], shape["data"])
        data = {e["command"]: e.get("data") for e in responses}
        state = data["get_state"]
        self.assertTrue(state["autoCompactionEnabled"])
        self.assertFalse(state["autoRetryEnabled"])
        self.assertEqual(state["sessionName"], "Protocol test")
        self.assertEqual(state["steeringMode"], "all")
        self.assertEqual(state["followUpMode"], "one-at-a-time")
        self.assertEqual(data["steer"]["disposition"], "queued")
        self.assertEqual(data["follow_up"]["disposition"], "queued")
        self.assertEqual(data["clear_queue"]["steering"], ["clear me"])
        self.assertEqual(data["clear_queue"]["followUp"], ["clear me too"])
        for name in ("new_session", "clone", "fork", "switch_session"):
            self.assertIs(data[name]["cancelled"], False)
        self.assertEqual(state["pendingMessageCount"], 0)
        self.assertEqual(data["prompt"]["disposition"], "started")
        self.assertEqual(data["get_last_assistant_text"]["text"], "hello")
        self.assertEqual(len(data["get_messages"]["messages"]), 10)
        self.assertEqual(len(data["get_entries"]["entries"]), 9)
        self.assertEqual(data["get_tree"]["leafId"], data["get_entries"]["leafId"])
        self.assertEqual(data["get_session_stats"]["totalMessages"], 10)
        self.assertEqual(len(data["get_fork_messages"]["messages"]), 5)
        self.assertEqual(data["fork"]["text"], "two")
        self.assertIn("rpc-fixture", data["bash"]["output"])
        self.assertNotIn("rpc-fixture", (self.root / "rpc.html").read_text(encoding="utf-8"))
        self.assertEqual((self.root / "seed.jsonl").read_bytes(), seed)

    def test_direct_rpc_shell_requires_opt_in_and_respects_tool_policy(self):
        for flags in ((), ("--rpc-shell", "--no-tools"), ("--rpc-shell", "--read-only", "--tools", "*"),
                      ("--rpc-shell", "--exclude-tools", "bash"), ("--rpc-shell", "--tools", "read")):
            with self.subTest(flags=flags):
                blocked, cancel, messages = self.rpc(
                    {"type": "bash", "command": "echo harmless"},
                    {"type": "abort_bash"},
                    {"type": "get_messages"},
                    flags=("--no-session", *flags),
                )
                self.assertEqual(blocked["error"], "DirectShellDisabled")
                self.assertFalse(cancel["data"]["cancelled"])
                self.assertEqual(messages["data"]["messages"], [])
        self.pi("--rpc-shell", "-p", "hello", ok=False)

    @unittest.skipUnless(os.name == "nt", "Windows shell child environment")
    def test_windows_normal_shell_child_telemetry_default_and_override(self):
        key = "POWERSHELL_TELEMETRY_OPTOUT"
        for choice in (None, "0", "1"):
            if choice is not None:
                self.env[key] = choice
            row, = self.rpc({"type": "bash", "command": "echo marker=%POWERSHELL_TELEMETRY_OPTOUT%"},
                            flags=("--no-session", "--rpc-shell"))
            self.assertIn("marker=" + (choice if choice is not None else "1"), row["data"]["output"])
            self.assertEqual(self.env.get(key), choice)

    def test_direct_rpc_shell_is_private_by_default_and_validates_before_running(self):
        private, messages, public, after, state, bad_flag, bad_command = self.rpc(
            {"type": "bash", "command": "echo private-fixture"},
            {"type": "get_messages"},
            {"type": "bash", "command": "echo included-fixture", "excludeFromContext": False},
            {"type": "get_messages"}, {"type": "get_state"},
            {"type": "bash", "command": "echo ignored", "excludeFromContext": 1},
            {"type": "bash", "command": "echo ignored\x00invalid"},
            flags=("--no-session", "--rpc-shell"),
        )
        for response, marker in ((private, "private-fixture"), (public, "included-fixture")):
            self.assertTrue(response["success"], response)
            self.assertIn(marker, response["data"]["output"])
            self.assertEqual(response["data"]["exitCode"], 0)
            self.assertFalse(response["data"]["cancelled"])
            self.assertFalse(response["data"]["truncated"])
        self.assertEqual(messages["data"]["messages"], [])
        self.assertEqual(len(after["data"]["messages"]), 1)
        self.assertIn("included-fixture", json.dumps(after))
        self.assertNotIn("private-fixture", json.dumps(after))
        self.assertFalse(state["data"]["isBashRunning"])
        self.assertEqual(bad_flag["error"], "ExpectedBoolean")
        self.assertEqual(bad_command["error"], "InvalidCommand")

    def test_direct_rpc_shell_async_owns_request_until_eof(self):
        result, = self.rpc(
            {"type": "bash", "command": "echo async-fixture", "id": "bg-id"},
            flags=("--rpc-shell", "--rpc-async", "--no-session"),
        )
        self.assertEqual(result["id"], "bg-id")
        self.assertEqual(result["command"], "bash")
        self.assertIn("async-fixture", result["data"]["output"])

    @unittest.skipUnless(os.name == "posix", "POSIX shell replaces itself with fixture sleep")
    def test_direct_rpc_shell_async_abort_does_not_store_cancelled_output(self):
        rows = self.rpc(
            {"id": "child", "type": "bash", "command": "exec sleep 0.6", "excludeFromContext": False},
            {"id": 1, "type": "get_state"}, {"id": 2, "type": "abort_bash"},
            {"id": 3, "type": "get_state"}, {"id": 4, "type": "get_messages"},
            flags=("--rpc-shell", "--rpc-async", "--no-session"),
        )
        self.assertEqual(len(rows), 5, rows)
        data = {row["id"]: row["data"] for row in rows}
        self.assertTrue(data[1]["isBashRunning"])
        self.assertFalse(data[1]["isStreaming"])
        self.assertTrue(data[2]["cancelled"])
        self.assertTrue(data["child"]["cancelled"])
        self.assertFalse(data[3]["isBashRunning"])
        self.assertEqual(data[4]["messages"], [])

    def test_legacy_rpc_works_and_rejects_invalid_or_exhausted_requests(self):
        self.answers("ok")
        responses = self.rpc(
            {"method": "ping", "id": 12},
            {"method": "prompt", "params": {"text": "hi"}, "id": "a"},
            {"method": "prompt", "params": "more", "id": "b"},
            {"method": "quit", "id": "c"},
            flags=("--no-session",),
        )
        self.assertEqual(responses[0], {"result": "pong", "id": "12"})
        self.assertEqual(responses[1]["result"], "ok")
        self.assertEqual(responses[2]["error"], "MockExhausted")
        self.assertEqual(responses[3]["result"], "bye")

    def test_rpc_following_tool_turn_opens_before_retry_or_rejection(self):
        first = {"content": "checking", "tool_calls": [
            {"id": "check", "name": "read", "arguments": {"path": "never-opened"}}]}
        for options, steps, failure, turns in [
            ([], [first], "MockExhausted", 2),
            (["--stream"], [first, {"failure": "unavailable"}], "ProviderUnavailable", 2),
            (["--retries", "1", "--retry-delay-ms", "10"],
             [first, {"failure": "rate_limit"}, "done"], None, 2),
            (["--max-turns", "1"], [first], "TurnLimit", 1),
        ]:
            with self.subTest(options=options):
                self.answers(*steps)
                out = self.rpc({"type": "prompt", "message": "read a file"},
                               {"type": "get_messages"}, flags=("--no-session", "--no-tools", *options))
                kinds = [row["type"] for row in out]
                self.assertEqual(kinds.count("turn_start"), turns)
                self.assertEqual(kinds.count("turn_end"), turns)
                self.assertEqual(kinds.count("message_start"), kinds.count("message_end"))
                end, = [row for row in out if row["type"] == "agent_end"]
                self.assertEqual(end.get("error"), failure)
                earlier = kinds.index("turn_end")
                self.assertEqual(out[earlier]["toolResults"][0]["toolCallId"], "check")
                if turns == 2:
                    self.assertEqual(kinds[earlier + 1], "turn_start")
                    last = out[kinds.index("turn_end", earlier + 1)]
                    self.assertEqual(last["toolResults"], [])
                    if failure:
                        self.assertEqual(last["message"]["stopReason"], "error")
                        self.assertEqual(last["message"]["errorMessage"], failure)
                    else:
                        self.assertEqual(kinds[earlier + 2], "auto_retry_start")
                        self.assertEqual(last["message"]["stopReason"], "stop")
                history = out[-1]["data"]["messages"]
                self.assertEqual(len(history), 3 if failure else 4)
                self.assertEqual(history[2]["toolCallId"], "check")

    def test_typed_rpc_turns_and_tree(self):
        self.answers({
            "content": "",
            "usage": {"input": 5, "output": 2},
            "tool_calls": [{"name": "write", "id": "blocked", "arguments": json.dumps({
                "path": "never.txt", "content": "no",
            })}],
        }, {"content": "tool disabled", "usage": {"input": 9, "output": 4}})
        out = self.rpc(
            {"type": "prompt", "message": "hello", "id": "run"},
            {"type": "get_state", "id": 2},
            {"type": "get_last_assistant_text"},
            {"type": "get_session_stats"},
            {"type": "get_tree"},
            {"type": "get_messages"},
            {"type": "get_entries", "since": "m2"},
            {"type": "get_fork_messages"},
            {"type": "get_entries", "since": "missing"},
            {"type": "new_session"},
            {"type": "get_last_assistant_text", "id": "last"},
            flags=("--no-session", "--no-tools"),
        )
        self.assertEqual(out[0], {"type": "response", "command": "prompt", "id": "run",
                                  "success": True, "data": {"disposition": "started"}})
        events = [x for x in out if x["type"] != "response"]
        self.assertEqual(events[0]["type"], "agent_start")
        self.assertEqual(sum(x["type"] == "turn_end" for x in events), 2)
        tool, = [e for e in events if e["type"] == "tool_execution_end"]
        self.assertTrue(tool["isError"])
        self.assertEqual(events[-1]["type"], "agent_end")
        self.assertFalse((self.root / "never.txt").exists())
        r = [x for x in out if x["type"] == "response"]
        self.assertEqual(r[1]["id"], 2)
        self.assertEqual(r[1]["data"]["messageCount"], 4)
        self.assertNotIn("sessionFile", r[1]["data"])
        self.assertEqual(r[2]["data"]["text"], "tool disabled")
        self.assertEqual(r[3]["data"]["tokens"]["total"], 20)
        self.assertTrue(r[3]["data"]["usageComplete"])
        self.assertEqual(r[3]["data"]["toolResults"], 1)
        self.assertIsNone(r[3]["data"]["cost"])
        root, = r[4]["data"]["tree"]
        self.assertIsNone(root["entry"]["parentId"])
        self.assertEqual(root["children"][0]["entry"]["id"], "m2")
        self.assertEqual(r[5]["data"]["messages"], events[-1]["messages"])
        self.assertEqual(r[5]["data"]["messages"][1]["content"][0]["arguments"]["path"], "never.txt")
        self.assertEqual(r[6]["data"]["entries"][0]["message"]["role"], "toolResult")
        self.assertEqual(r[7]["data"]["messages"], [{"entryId": "m1", "text": "hello"}])
        self.assertEqual(r[8]["error"], "UnknownEntry")
        self.assertIsNone(r[-1]["data"]["text"])

    def test_session_parent_is_metadata_not_an_open_or_share_instruction(self):
        path = self.root / "never-open-this.jsonl"
        parent = str(path)
        events = self.rpc(
            {"type": "new_session", "parentSession": parent},
            {"type": "get_state"},
            {"type": "prompt", "message": "child"},
            {"type": "new_session", "parentSession": "bad\x00parent"},
            {"type": "get_state"},
            {"type": "export_jsonl", "outputPath": "portable.jsonl"},
            {"type": "clone"},
            {"type": "get_state"},
        )
        responses = [r for r in events if r["type"] == "response"]
        self.assertTrue(responses[0]["success"])
        self.assertEqual(responses[1]["data"]["parentSession"], parent)
        self.assertFalse(responses[3]["success"])
        self.assertEqual(responses[4]["data"]["sessionId"], responses[1]["data"]["sessionId"])
        source = Path(responses[1]["data"]["sessionFile"])
        self.assertEqual(self.rows(source)[0]["parentSession"], parent)
        self.assertEqual(responses[-1]["data"]["parentSession"], str(source))
        self.assertNotIn("never-open-this", (self.root / "portable.jsonl").read_text(encoding="utf-8"))
        self.assertFalse(path.exists())

    def test_rpc_trimmed_session_titles_and_visible_assistant_text_are_non_destructive(self):
        spaces = "\ufeff\u2029\u2028\u3000\u00a0\u2002\u2009"
        reply = spaces + "inside\u202ftext" + spaces
        self.answers(reply, spaces)
        events = self.rpc(
            {"type": "set_session_name", "name": spaces + "A\u2003B" + spaces},
            {"type": "set_session_name", "name": spaces},
            {"type": "set_session_name", "name": "hidden\u202econtrol"},
            {"type": "set_session_name", "name": "m" * 257},
            {"type": "get_state"},
            {"type": "prompt", "message": "first"},
            {"type": "get_last_assistant_text"},
            {"type": "get_messages"},
            {"type": "prompt", "message": "second"},
            {"type": "get_last_assistant_text"},
            flags=("--no-session",),
        )
        replies = [e for e in events if e["type"] == "response"]
        self.assertTrue(replies[0]["success"])
        for rejected in replies[1:4]:
            self.assertFalse(rejected["success"])
            self.assertIn("InvalidSessionName", rejected["error"])
        self.assertEqual(replies[4]["data"]["sessionName"], "A\u2003B")
        self.assertTrue(replies[5]["success"])
        self.assertEqual(replies[6]["data"]["text"], "inside\u202ftext")
        self.assertEqual(replies[7]["data"]["messages"][-1]["content"][0]["text"], reply)
        self.assertTrue(replies[8]["success"])
        self.assertIsNone(replies[9]["data"]["text"])

    def test_typed_rpc_sessions_are_persistent_and_fork_before_selection(self):
        items = self.rpc(
            {"type": "prompt", "message": "first"},
            {"type": "prompt", "message": "second"},
            {"type": "set_session_name", "name": " original "},
            {"type": "fork", "entryId": "m3"},
            {"type": "get_entries"},
            {"type": "set_session_name", "name": "edited"},
            {"type": "clone"},
            {"type": "switch_session", "sessionPath": "source.jsonl"},
            {"type": "get_state"},
            {"type": "export_html", "outputPath": "dump.html"},
            flags=("--session", "source.jsonl"),
        )
        replies = [item for item in items if item["type"] == "response"]
        self.assertEqual(replies[3]["data"]["text"], "second")
        self.assertEqual(replies[4]["data"]["leafId"], "m2")
        self.assertEqual(replies[8]["data"]["sessionName"], "original")
        self.assertEqual(replies[8]["data"]["messageCount"], 4)
        self.assertEqual(len(list(self.store.glob("*.jsonl"))), 2)
        self.assertEqual(self.rows(self.root / "source.jsonl")[0]["name"], "original")
        self.assertIn("second", (self.root / "dump.html").read_text(encoding="utf-8"))

    def test_typed_rpc_recovery_no_silent_success(self):
        self.answers()
        out = self.rpc(
            "{oops",
            {"type": "prompt", "message": " "},
            {"type": "set_model", "provider": "google", "modelId": "wrong"},
            {"type": "set_model", "provider": "mock", "modelId": "scripted"},
            {"type": "get_state"},
            {"type": "prompt", "id": "run", "message": "hello"},
            {"type": "unknown"},
            {"type": "get_available_models"},
            flags=("--no-session",),
        )
        r = [x for x in out if x["type"] == "response"]
        self.assertEqual(len(r), 8)
        self.assertFalse(any(item["success"] for item in r[:3]))
        self.assertTrue(r[3]["success"])
        self.assertEqual(r[4]["data"]["model"]["id"], "scripted")
        self.assertEqual([x.get("error") for x in out if x["type"] == "agent_end"], ["MockExhausted"])
        self.assertFalse(r[-2]["success"])
        self.assertTrue(r[-1]["success"])


    def test_model_patterns_case_order_and_scoped_rpc(self):
        log = self.pi("--list-models", "--models", "gpt-4o:low,OPENAI/gpt-4o*:high", mock=False)
        self.assertEqual([line.split("\t")[0] for line in log.stdout.splitlines()],
                         ["openai/gpt-4o", "openai/gpt-4o-mini", "openai/gpt-4o-2024-08-06",
                          "openai/gpt-4o-2024-11-20"])
        self.assertIn("claude", self.pi("--list-models", "SONNET", mock=False).stdout)
        self.pi("--list-models", "--models", "bad-*", mock=False, ok=False)
        settings = {"enabledModels": ["openai/gpt-4o:high", "gpt-4o-mini:low"]}
        self.markdown(self.agent / "settings.json", json.dumps(settings))
        url, seen = self.endpoint([])
        result = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                         "--mode", "rpc", "--no-session", mock=False,
                         stdin='{"type":"get_state"}\n{"type":"cycle_model"}\n'
                               '{"type":"cycle_model"}\n{"type":"set_model","provider":"openai","modelId":"google/test"}\n'
                               '{"type":"get_state"}\n')
        rows = [json.loads(row) for row in result.stdout.splitlines()]
        self.assertEqual([row["data"]["model"]["id"] for row in rows[:3]],
                         ["gpt-4o", "gpt-4o-mini", "gpt-4o"])
        self.assertEqual([row["data"]["thinkingLevel"] for row in rows[:3]], ["high", "low", "high"])
        self.assertTrue(rows[1]["data"]["isScoped"])
        self.assertFalse(rows[3]["success"])
        self.assertEqual(rows[4]["data"]["model"]["id"], "gpt-4o")
        self.assertEqual(seen, [])

    def test_rpc_exact_scopes_are_atomic_preserve_startup_and_cycle_both_ways(self):
        url, seen = self.endpoint([])
        get = dict(type="get_scoped_models")
        reset = dict(type="reset_scoped_models")
        first = dict(modelId="gpt-4.1-mini",thinkingLevel="medium")
        second = dict(modelId="gpt-4o-mini",thinkingLevel="low")
        third = dict(modelId="gpt-4o",thinkingLevel="high")
        choices = [first,second,third]
        set_scope = dict(type="set_scoped_models",provider="openai",models=choices)
        bad = [{**set_scope,"models":items} for items in (
            [],[first,first],[first,{"modelId":"*"}],[second,{"modelId":"unknown"}],
            [{**first,"thinkingLevel":"very-high"}],[{**first,"url":"ignored"}],
            [first,{"modelId":"gpt-4o:high"}],None,
        )] + [{**set_scope,"provider":"google"}]
        calls = [get,set_scope,{"type":"get_state"},*bad,get,
                 dict(type="cycle_model",direction="bad"),dict(type="cycle_model",direction="previous"),
                 dict(type="cycle_model"),dict(type="follow_up",message="held"),reset,set_scope,get,
                 dict(type="clear_queue"),reset,get]
        p = self.pi("--provider","openai","--api-key","dummy","--base-url",url,
                    "--models","gpt-4o:high,gpt-4o-mini:low","--no-tools","--no-session","--mode","rpc",
                    mock=False,stdin="".join(json.dumps({**c,"id":str(i)})+"\n" for i,c in enumerate(calls)))
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual([r.get("id") for r in rows],list(map(str,range(len(calls)))),rows)
        original, changed, state = (r["data"] for r in rows[:3])
        self.assertEqual(original,dict(provider="openai",models=[third,second],isScoped=True))
        self.assertEqual(changed,dict(provider="openai",models=choices,isScoped=True))
        self.assertEqual(state["model"]["id"],"gpt-4o")
        self.assertTrue(all(not r["success"] for r in rows[3:3+len(bad)]))
        read, failed, reverse, forward, queued, busy, refused, held, cleared, restored, current = rows[3+len(bad):]
        self.assertEqual(read["data"],changed)
        self.assertFalse(failed["success"])
        self.assertEqual(reverse["data"]["model"]["id"],"gpt-4o-mini")
        self.assertEqual(reverse["data"]["thinkingLevel"],"low")
        self.assertEqual(forward["data"]["model"]["id"],"gpt-4o")
        self.assertTrue(queued["success"])
        self.assertFalse(busy["success"])
        self.assertFalse(refused["success"])
        self.assertEqual(held["data"],changed)
        self.assertTrue(cleared["success"])
        self.assertEqual(restored["data"],original)
        self.assertEqual(current["data"],original)
        self.assertEqual(seen,[])
        self.assertNotIn("dummy",p.stdout+p.stderr)

    def test_interactive_scope_edits_reset_and_bad_patterns_preserve_state(self):
        url, seen = self.endpoint([])
        p = self.pi("-i", "--no-session", "--provider", "openai", "--api-key", "dummy",
                    "--base-url", url, "--models", "gpt-4o,gpt-4o-mini", mock=False,
                    stdin=("/scoped-models gpt-4.1-mini:high\n/model\n"
                           "/scoped-models definitely-none*\n/cycle-model\n/model\n"
                           "/scoped-models *\n/scoped-models reset\n/cycle-model\n/model\n/quit\n"))
        self.assertIn("openai/gpt-4.1-mini:high", p.stdout)
        self.assertIn("NoModelsMatched", p.stdout)
        selections = [line.split("model=", 1)[-1] for line in p.stdout.splitlines() if "model=" in line]
        self.assertEqual(selections, ["gpt-4o", "gpt-4.1-mini", "gpt-4o"])
        self.assertEqual(seen, [])

    def test_reload_replaces_theme_snapshot_only_after_success(self):
        path = self.root / "theme.json"
        self.markdown(path, '{"name":"original","colors":{"accent":"#123"}}')

        def update(text):
            return {"tool_calls": [{"id": "t", "name": "write",
                                     "arguments": {"path": "theme.json", "content": text}}]}

        self.answers(update('{"name":"replacement","colors":{"accent":"#abc"}}'), "written",
                     update('{"name":"broken","colors":{"accent":"nope"}}'), "invalid")
        p = self.pi("-i", "--theme", str(path), "--use-theme", "original", "--tools", "write", "--no-session",
                    stdin="/theme\nwrite\n/reload\n/theme replacement\nbreak\n/reload\n/theme\n/quit\n")
        self.assertIn("* original", p.stdout)
        self.assertEqual(p.stdout.count("* replacement"), 2)
        self.assertIn("InvalidColor", p.stdout)
        self.assertNotIn("* broken", p.stdout)

    def test_offline_catalog_projection_and_endpoint_overrides(self):
        p = self.pi("--list-models", "--mode", "json", "--offline", mock=False)
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        published = [row for row in rows if row.get("catalogSource") == "@earendil-works/pi-ai@1.10.0"]
        expected = json.loads((ROOT / "src" / "coding_agent" / "pi-models.json").read_text(encoding="utf-8"))
        self.assertEqual(len(published), 82)
        self.assertEqual(len(rows), len({(row["id"], row["provider"]) for row in rows}))
        index = {(row["provider"], row["id"]): row for row in published}
        for row in expected:
            observed = dict(index[(row["provider"], row["id"])])
            del observed["catalogSource"]
            self.assertEqual(observed, row)
        self.assertNotIn("baseUrl", p.stdout)
        base, seen = self.endpoint([])
        p = self.pi("--provider", "openai", "--base-url", base, "--api-key", "dummy", "--no-session",
                    "--mode", "rpc", stdin='{"type":"get_state"}\n{"type":"get_available_models"}\n', mock=False)
        state, listing = [json.loads(line)["data"] for line in p.stdout.splitlines()]
        self.assertNotIn(base, p.stdout)
        for model in [state["model"], *listing["models"]]:
            self.assertEqual(model["api"], "openai-completions")
            self.assertNotIn("cost", model)
            self.assertNotIn("contextWindow", model)
        self.assertEqual(seen, [])

    def test_exact_serialized_request_caps_stop_all_codecs_before_connecting(self):
        base, seen = self.endpoint([])
        for provider, extra in (("openai", ()), ("openai", ("--api", "openai-responses")),
                                ("anthropic", ()), ("google", ())):
            for mode in ((), ("--stream",)):
                with self.subTest(provider=provider, api=extra, mode=mode):
                    p = self.pi("--provider", provider, "--base-url", base, "--api-key", "dummy",
                                "--max-request-bytes", "32", "--retries", "1", "--no-session",
                                *extra, *mode, "-p", "small", mock=False, ok=False)
                    self.assertIn("PromptTooLarge", p.stderr)
        self.assertEqual(seen, [])
        for value in ("0", "-1", "1000000001"):
            self.pi("--max-request-bytes", value, "-p", "x", ok=False)

    def test_model_capabilities_and_limits_are_replaced_not_inherited_on_change(self):
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "ok"}}]})])
        models = [
            {"id": "tiny", "reasoning": False, "inputLimits": {"maxRequestBytes": 12}},
            {"id": "vision", "reasoning": True, "thinkingLevelMap": {
                "off": None, "minimal": None, "xhigh": "xhigh", "max": None},
             "input": ["text", "image"], "inputLimits": {"images": {"maxPerRequest": 1}}},
            {"id": "unknown"},
        ]
        catalog = {"providers": {"local": {"baseUrl": url, "api": "openai-completions", "models": models}}}
        settings = self.root / "limits.json"
        self.markdown(settings, json.dumps(catalog))
        args = ("--models-file", settings, "--provider", "local", "--api-key", "dummy",
                "--max-request-bytes", "8192", "--no-session", "--no-tools", "--mode", "rpc")
        levels, state = {"type": "get_available_thinking_levels"}, {"type": "get_state"}
        def switch(model):
            return {"type": "set_model", "provider": "local", "modelId": model}

        script = [levels, state, {"type": "prompt", "message": "denied"},
                  switch("vision"), levels, state,
                  {"type": "prompt", "message": "rejected", "images": [IMAGE, IMAGE]},
                  switch("unknown"), levels, state, {"type": "prompt", "message": "accepted"}]
        p = self.pi(*args, stdin="\n".join(map(json.dumps, script)) + "\n", mock=False)
        rows = list(map(json.loads, p.stdout.splitlines()))
        caps = [row["data"] for row in rows if row.get("command") == levels["type"]]
        self.assertEqual(caps[0]["modelLevels"], ["off"])
        self.assertEqual(caps[1]["modelLevels"], ["low", "medium", "high", "xhigh"])
        self.assertNotIn("modelLevels", caps[2])
        self.assertTrue(all(cap["mode"] == "prompt-guidance" for cap in caps))
        self.assertEqual([row["data"]["maxRequestBytes"] for row in rows if row.get("command") == "get_state"],
                         [12, 8192, 8192])
        self.assertEqual([row["error"] for row in rows if row["type"] == "error"],
                         ["PromptTooLarge", "ImageLimitExceeded"])
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0][2]["model"], "unknown")
        self.assertNotIn("denied", json.dumps(seen[0][2]))
        self.assertNotIn("rejected", json.dumps(seen[0][2]))
        for invalid in ({"inputLimits": {"maxRequestBytes": 0}}, {"thinkingLevelMap": {"high": "bad-data"}},
                        {"thinkingLevelMap": {"invalid": "high"}}, {"thinkingLevelMap": []}):
            models[0] = {"id": "invalid", **invalid}
            self.markdown(settings, json.dumps(catalog))
            rejected = self.pi("--models-file", settings, "--list-models", "--mode", "json", mock=False, ok=False)
            self.assertNotIn("bad-data", rejected.stderr + rejected.stdout)

    def test_record_once_estimates_from_model_rates_and_never_apply_after_switch(self):
        reply = {"choices": [{"message": {"content": "ok"}}], "usage": {
            "prompt_tokens": 21, "completion_tokens": 4, "prompt_tokens_details": {"cached_tokens": 3}}}
        url, seen = self.endpoint([(200, reply)] * 2)
        rates = {"input": 2, "output": 3, "cacheRead": 1, "tiers": [
            {"inputTokensAbove": 20, "input": 5, "output": 8, "cacheRead": 2}]}
        catalog = {"providers": {"local": {"baseUrl": url, "api": "openai-completions", "models": [
            {"id": "priced", "cost": rates}, {"id": "other"}]}}}
        self.markdown(self.root / "fixture.json", json.dumps(catalog))
        opts = ("--models-file", "fixture.json", "--provider", "local", "--api-key", "dummy",
                "--no-session", "--mode", "rpc")
        prompt = {"type": "prompt", "message": "hello"}
        stats = {"type": "get_session_stats"}
        stdin = "\n".join(map(json.dumps, [
            prompt, stats, {"type": "export_jsonl", "outputPath": "priced.jsonl"},
            {"type": "set_model", "modelId": "other", "provider": "local"}, prompt, stats])) + "\n"
        p = self.pi(*opts, stdin=stdin, mock=False)
        records = [row for row in map(json.loads, p.stdout.splitlines()) if row["type"] == "response"]
        self.assertTrue(all(row["success"] for row in records), records)
        first, last = records[1]["data"], records[-1]["data"]
        self.assertEqual([row[2]["model"] for row in seen], ["priced", "other"])
        self.assertAlmostEqual(first["cost"], 128e-6)
        self.assertEqual(first["providerBilledRecords"], 0)
        self.assertEqual(first["costBasis"], "estimated")
        self.assertIsNone(last["cost"])
        self.assertEqual(last["costRecords"], 1)
        self.assertEqual(last["costBasis"], "unknown")
        saved = self.rows(self.root / "priced.jsonl")
        assistant = next(row["message"] for row in saved if row.get("message", {}).get("role") == "assistant")
        amount = assistant["usage"]["cost"]
        self.assertEqual(amount["estimateSource"], "local")
        self.assertFalse(amount["totalFromProvider"])
        self.assertAlmostEqual(amount["cacheRead"], 6e-6)
        self.answers("not used")
        restored = self.rpc(stats, flags=("--session", "priced.jsonl", "--no-session"))[-1]["data"]
        self.assertEqual(restored["costBasis"], "estimated")
        self.assertAlmostEqual(restored["cost"], first["cost"])

    def test_model_image_contract_follows_selection_without_overriding_global_policy(self):
        url, seen = self.endpoint([(200, {"choices": [{"message": {"content": "ok"}}]})])
        text = {"id": "words", "input": ["text"], "contextWindow": 4096, "maxTokens": 2048,
                "reasoning": False, "cost": {"input": 0.2, "output": 0.4}}
        catalog = {"providers": {"local": {"baseUrl": url, "api": "openai-completions", "models": [
            text, {"id": "draw", "input": ["text", "image"]}]}}}
        self.markdown(self.root / "fixture.json", json.dumps(catalog))
        opts = ("--models-file", "fixture.json", "--provider", "local", "--api-key", "dummy", "--no-session")
        (self.root / "tiny.png").write_bytes(base64.b64decode(PIXEL))
        self.pi(*opts, "@tiny.png", "-p", "ignored", mock=False, ok=False)
        self.assertEqual(seen, [])
        prompt = {"type": "prompt", "message": "inspect", "images": [IMAGE]}
        stdin = "\n".join(map(json.dumps, [
            {"type": "get_state"}, prompt, {"type": "set_model", "modelId": "draw", "provider": "local"},
            prompt, {"type": "cycle_model"}, prompt])) + "\n"
        for flags, allowed in (([], True), (["--no-images"], False)):
            p = self.pi(*opts, *flags, "--mode", "rpc", stdin=stdin, mock=False)
            responses = [row for row in map(json.loads, p.stdout.splitlines()) if row["type"] == "response"]
            self.assertEqual([e["success"] for e in responses], [True, False, True, allowed, True, False])
            for k, v in text.items():
                self.assertEqual(responses[0]["data"]["model"][k], v)
            self.assertNotIn(PIXEL, p.stdout + p.stderr)
        self.assertEqual(len(seen), 1)
        self.assertEqual(seen[0][2]["model"], "draw")

    def test_catalog_rejects_invalid_limits_modalities_and_tiers(self):
        for override in [{"maxTokens": 20, "contextWindow": 10}, {"maxTokens": -1},
                         {"input": []}, {"input": ["text", "text"]}, {"input": ["text", "video"]},
                         {"cost": {"input": -1, "output": 0}},
                         {"cost": {"input": 1, "output": 2, "tiers": [
                             {"inputTokensAbove": 100, "input": 3, "output": 4},
                             {"inputTokensAbove": 90, "input": 4, "output": 5}]}}]:
            descriptor = {"providers": {"test": {"api": "openai-completions", "baseUrl": "https://example.invalid",
                                                 "models": [{"id": "demo", **override}]}}}
            self.markdown(self.root / "fixture.json", json.dumps(descriptor))
            self.pi("--list-models", "--models-file", "fixture.json", ok=False, mock=False)

    def test_explicit_catalog_uses_scoped_key_and_model(self):
        answer = {"choices": [{"message": {"content": "local only"}}]}
        url, seen = self.endpoint([(200, answer), (200, answer)])
        catalog = {"providers": {"lab": {"baseUrl": url, "api": "openai-completions", "models": [
            {"id": "alpaca:8b", "name": "Alpaca"}, {"id": "tools/mini"},
        ]}}}
        path = self.root / "models.json"
        path.write_text(json.dumps(catalog), encoding="utf-8")
        self.env["PI_API_KEY"] = "ambient-dummy"
        self.env["LOCAL_FIXTURE_KEY"] = "explicit-dummy"
        flags = ("--models-file", path, "--provider", "lab")
        listing = self.pi(*flags, "--list-models", mock=False)
        self.assertIn("lab/alpaca:8b\tAlpaca", listing.stdout)
        for extra in [(), ("--base-url", url), ("--api-key-env", "UNSET_FIXTURE"),
                      ("--api-key", "test", "--model", "unlisted")]:
            err = self.pi(*flags, *extra, "-p", "hello", ok=False, mock=False)
            self.assertNotIn("ambient-dummy", err.stdout + err.stderr)
        self.assertFalse(seen)
        lines = self.pi(*flags, "--api-key-env", "LOCAL_FIXTURE_KEY", "--no-session", "-i",
                        "--models", "lab/alpaca:8b:medium,tools/*:high", mock=False,
                        stdin="/models\none\n/cycle-model previous\ntwo\n/model unknown\n/model\n/quit\n")
        self.assertIn("lab/alpaca:8b:medium", lines.stdout)
        self.assertIn("model=tools/mini", lines.stdout)
        self.assertEqual([r[2]["model"] for r in seen], ["alpaca:8b", "tools/mini"])
        for path, headers, _ in seen:
            self.assertEqual(path, "/chat/completions")
            self.assertEqual(headers["Authorization"], "Bearer explicit-dummy")
        self.assertNotIn("explicit-dummy", lines.stdout + lines.stderr)

    def test_catalog_credentials_and_dangerous_overrides_are_rejected(self):
        base = {"baseUrl": "http://127.0.0.1:1", "api": "openai-completions", "models": [{"id": "one"}]}
        for provider, override in [("openai", {}), ("custom", {"apiKey": "NOT-A-KEY"}),
                                   ("custom", {"headers": {"x-test": "abc"}}),
                                   ("custom", {"models": [{"id": "test", "baseUrl": "unused"}]})]:
            path = self.root / "test.json"
            path.write_text(json.dumps({"providers": {provider: {**base, **override}}}), encoding="utf-8")
            p = self.pi("--models-file", path, "--list-models", mock=False, ok=False)
            self.assertNotIn("NOT-A-KEY", p.stdout + p.stderr)

    def test_mcp_inventory_is_redacted_and_never_auto_connects_or_executes(self):
        base, seen = self.endpoint([])
        path = self.agent / "mcp.json"
        self.markdown(path, json.dumps({"mcpServers": {
            "local": {"url": base + "mcp"},
            "script": {"command": "never-run-fixture", "env": {"X": "PRIVATE_MARKER"}},
            "external": {"url": "https://example.invalid/mcp?key=PRIVATE_MARKER"},
            "secure": {"url": base + "mcp", "headers": {"Authorization": "PRIVATE_MARKER"}},
            "off": {"enabled": False, "url": base + "mcp"},
        }}))
        p = self.pi("mcp", "list", "--json", mock=False)
        rows = [json.loads(row) for row in p.stdout.splitlines()]
        self.assertEqual([item["kind"] for item in rows], ["loopback", "stdio", "http", "http", "loopback"])
        self.assertIsNone(rows[3]["port"])
        self.assertNotIn("PRIVATE_MARKER", p.stdout + p.stderr)
        self.assertNotIn("never-run-fixture", p.stdout + p.stderr)
        display = self.pi("-i", "--no-session", stdin="/mcp\n/quit\n")
        self.assertIn("(not connected)", display.stdout)
        for flag in ("--no-mcp", "--no-extensions", "-ne"):
            p = self.pi("-i", flag, "--no-session", stdin="/mcp\n/quit\n")
            self.assertIn("McpDisabled", p.stdout)
            self.assertNotIn("(not connected)", p.stdout)
        port = str(rows[0]["port"])
        for name in ("script", "external", "secure", "off", "unknown"):
            self.pi("mcp", "list", "--config", str(path), "--probe", name, "--port", port, mock=False, ok=False)
        for extras in (["--probe", "local", "--port", "1122"],
                       ["--probe", "local", "--port", port, "--no-mcp"],
                       ["--probe", "local", "--port", port, "--offline"]):
            self.pi("mcp", "list", "--config", str(path), *extras, mock=False, ok=False)
        self.pi("mcp", "list", "--probe", "local", "--port", port, mock=False, ok=False)
        self.env["PI_OFFLINE"] = "1"
        self.pi("mcp", "list", "--config", str(path), "--probe", "local", "--port", port, mock=False, ok=False)
        self.assertEqual(seen, [])

    def test_mcp_explicit_loopback_handshake_and_paginated_read_only_inventory(self):
        def send(handler, code, body, **headers):
            handler.send_response(code)
            for key, value in headers.items():
                handler.send_header(key.replace("_", "-"), value)
            handler.send_header("Content-Length", str(len(body)))
            handler.end_headers()
            handler.wfile.write(body)

        def begin(handler):
            data = {"jsonrpc": "2.0", "id": 1, "result": {
                "protocolVersion": "2025-11-25", "capabilities": {"tools": {}},
                "serverInfo": {"name": "fixture", "version": "1.0"}, "instructions": "DO-NOT-PRINT"}}
            send(handler, 200, json.dumps(data).encode(), Content_Type="application/json; charset=utf-8",
                 Mcp_Session_Id="opaque-fixture")

        def ready(handler):
            send(handler, 202, b"")

        def page(i, name, **fields):
            return {"jsonrpc": "2.0", "id": i, "result": {"tools": [
                {"name": name, "description": "DO-NOT-PRINT", "inputSchema": {"type": "object"}},
            ], **fields}}

        base, seen = self.endpoint([(200, begin), (202, ready),
                                    (200, self.sse(page(2, "search", nextCursor="cursor-a"))),
                                    (200, page(3, "read.data"))])
        port = base.rsplit(":", 1)[-1].strip("/")
        self.markdown(self.root / "fixture.json", json.dumps({"mcpServers": {"demo": {"url": base + "mcp"}}}))
        self.env["PI_API_KEY"] = "PRIVATE_MARKER"
        p = self.pi("mcp", "list", "--config", "fixture.json", "--probe", "demo", "--port", port,
                    "--json", mock=False)
        data = json.loads(p.stdout)
        self.assertEqual(data["tools"], ["search", "read.data"])
        self.assertNotIn("DO-NOT-PRINT", p.stdout + p.stderr)
        self.assertNotIn("opaque-fixture", p.stdout + p.stderr)
        self.assertEqual([req["method"] for _, _, req in seen],
                         ["initialize", "notifications/initialized", "tools/list", "tools/list"])
        self.assertNotIn("id", seen[1][2])
        self.assertEqual(seen[3][2]["params"]["cursor"], "cursor-a")
        for i, (path, headers, request) in enumerate(seen):
            self.assertEqual(path, "/mcp")
            self.assertIn("text/event-stream", headers["Accept"])
            self.assertNotIn("Authorization", headers)
            self.assertNotIn("PRIVATE_MARKER", str(headers) + json.dumps(request))
            if i:
                self.assertEqual(headers["Mcp-Session-Id"], "opaque-fixture")
                self.assertEqual(headers["MCP-Protocol-Version"], "2025-11-25")

    def test_mcp_redirects_remote_errors_and_unmatched_ids_fail_closed(self):
        def redirect(handler):
            handler.send_response(307)
            handler.send_header("Location", "/do-not-follow")
            handler.send_header("Content-Length", "0")
            handler.end_headers()

        for reply in (redirect, {"jsonrpc": "2.0", "id": 22, "result": {}},
                      {"jsonrpc": "2.0", "id": 1, "error": {"message": "PRIVATE_MARKER"}}):
            base, seen = self.endpoint([(200, reply)])
            port = base.rsplit(":", 1)[-1].strip("/")
            self.markdown(self.root / "fixture.json", json.dumps({"mcpServers": {"demo": {"url": base + "mcp"}}}))
            p = self.pi("mcp", "list", "--config", "fixture.json", "--probe", "demo", "--port", port,
                        mock=False, ok=False)
            self.assertEqual(len(seen), 1)
            self.assertNotIn("PRIVATE_MARKER", p.stdout + p.stderr)

    def endpoint(self, replies):
        """A loopback-only fixture, recording request JSON but never real credentials."""
        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *unused):
                pass

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                seen.append((self.path, self.headers, json.loads(body)))
                status, reply = replies.pop(0) if replies else (500, {})
                if callable(reply):
                    reply(self)
                    return
                if isinstance(reply, bytes):
                    self.send_response(status)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Content-Length", str(len(reply)))
                    self.end_headers()
                    self.wfile.write(reply)
                    return
                data = json.dumps(reply).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join, 2)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}/", seen

    @staticmethod
    def sse(*frames):
        return "".join("data: " + (v if isinstance(v, str) else json.dumps(v, ensure_ascii=False))
                       + "\r\n\r\n" for v in frames).encode()

    def test_queue_cannot_cross_session_or_run_past_turn_limit(self):
        events = self.rpc(
            {"type": "follow_up", "message": "defer"},
            {"type": "new_session"},
            {"type": "prompt", "message": "first"},
            {"type": "get_queue"},
            {"type": "get_messages"},
            flags=("--no-session", "--max-turns", "1"),
        )
        self.assertEqual(events[1]["error"], "PendingMessages")
        self.assertTrue(any(e["type"] == "agent_end" and e["error"] == "TurnLimit" for e in events))
        self.assertEqual(events[-2]["data"]["followUp"], ["defer"])
        self.assertEqual(len(events[-1]["data"]["messages"]), 2)

    def test_idle_queues_modes_and_clear_are_not_noops(self):
        out = self.rpc(
            {"type": "steer", "message": "s1"},
            {"type": "follow_up", "message": "f1"},
            {"type": "steer", "message": "s2"},
            {"type": "get_state"},
            {"type": "set_steering_mode", "mode": "all"},
            {"type": "set_follow_up_mode", "mode": "invalid"},
            {"type": "get_state"},
            {"type": "clear_queue"},
            {"type": "get_queue"},
            {"type": "get_state"},
            flags=("--no-session",),
        )
        self.assertEqual(out[0]["data"]["disposition"], "queued")
        self.assertEqual(out[3]["data"]["pendingMessageCount"], 3)
        self.assertFalse(out[5]["success"])
        self.assertEqual(out[6]["data"]["steeringMode"], "all")
        self.assertEqual(out[6]["data"]["followUpMode"], "one-at-a-time")
        self.assertEqual(out[7]["data"], {"steering": ["s1", "s2"], "followUp": ["f1"]})
        self.assertEqual(out[8]["data"], {"steering": [], "followUp": []})
        self.assertEqual(out[9]["data"]["pendingMessageCount"], 0)

    def test_request_deadline_does_not_retry_or_save_an_incomplete_turn(self):
        for streaming in (False, True):
            with self.subTest(stream=streaming):
                released = threading.Event()
                expired = threading.Event()
                def silent(handler):
                    if streaming:
                        head = self.sse({"choices": [{"delta": {"content": "partial"}}]})
                        handler.send_response(200)
                        handler.send_header("Content-Type", "text/event-stream")
                        handler.send_header("Content-Length", str(len(head) + 100))
                        handler.end_headers()
                        handler.wfile.write(head)
                        handler.wfile.flush()
                    if not released.wait(5):
                        expired.set()
                url, seen = self.endpoint([(200, silent)])
                flags = ["--stream"] if streaming else []
                try:
                    result = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                                     "--session", "deadline.jsonl", "--request-timeout-ms", "500",
                                     "--retries", "2", "--retry-delay-ms", "10",
                                     "--mode", "json", "--event-format", "pi", *flags, "bounded",
                                     mock=False, ok=False)
                finally:
                    released.set()
                self.assertFalse(expired.is_set(), "provider worker waited for the remote to close")
                self.assertEqual(len(seen), 1)
                self.assertIn("ProviderTimeout", result.stderr)
                events = [json.loads(line) for line in result.stdout.splitlines()]
                self.assertEqual(events[-1]["error"], "ProviderTimeout")
                self.assertFalse(any(e["type"] == "auto_retry_start" for e in events))
                self.assertFalse((self.root / "deadline.jsonl").exists())
                if streaming:
                    self.assertIn("partial", result.stdout)
        for value in ("0", "-10", "3600001", "not-a-number"):
            self.pi("--request-timeout-ms", value, "-p", "not sent", ok=False)

    def test_request_deadline_joins_each_successful_turn_and_retry(self):
        answer = {"choices": [{"message": {"content": "finished"}}]}
        url, seen = self.endpoint([(503, {}), (200, answer), (200, answer)])
        output = self.pi("--mode", "rpc", "--no-tools", "--provider", "openai",
                         "--base-url", url, "--api-key", "dummy", "--request-timeout-ms", "3000",
                         "--retries", "1", "--retry-delay-ms", "10",
                         stdin='\n'.join(json.dumps(req) for req in (
                             {"type": "prompt", "message": "first"},
                             {"type": "prompt", "message": "second"},
                             {"type": "get_state"})) + "\n", mock=False)
        self.assertEqual(len(seen), 3)
        events = [json.loads(line) for line in output.stdout.splitlines()]
        self.assertEqual(sum(r["type"] == "agent_end" for r in events), 2)
        self.assertEqual(events[-1]["data"]["requestTimeoutMs"], 3000)
        self.assertEqual(events[-1]["data"]["messageCount"], 4)

    def live_rpc(self, cancel):
        gate = threading.Event()

        def delta(t):
            return {"choices": [{"delta": {"content": t}}]}

        def end(t):
            return {"choices": [{"delta": {"content": t}, "finish_reason": "stop"}]}

        def gated(handler):
            head = self.sse(delta("part"))
            tail = self.sse(end("ial"), "[DONE]")
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Content-Length", str(len(head) + len(tail)))
            handler.end_headers()
            handler.wfile.write(head)
            handler.wfile.flush()
            gate.wait(8)
            if not cancel:
                handler.wfile.write(tail)

        url, seen = self.endpoint([
            (200, gated),
            (200, self.sse(end("steered answer"), "[DONE]")),
            (200, self.sse(end("follow-up answer"), "[DONE]")),
        ])
        events, output = [], queue.Queue()
        with subprocess.Popen(
            [PI, "--mode", "rpc", "--rpc-async", "--stream", "--provider", "openai",
             "--base-url", url, "--api-key", "dummy", "--session", "live.jsonl", "--no-tools"],
            cwd=self.root, env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, encoding="utf-8",
        ) as proc:
            def submit(kind, **fields):
                proc.stdin.write(json.dumps({"type": kind, "id": kind, **fields}) + "\n")
                proc.stdin.flush()

            def read_events():
                for line in proc.stdout:
                    output.put(line)
                output.put(None)

            def wait_for(kind, command=None):
                while True:
                    line = output.get(timeout=5)
                    self.assertIsNotNone(line, "RPC closed unexpectedly")
                    event = json.loads(line)
                    events.append(event)
                    if event["type"] == kind and (not command or event.get("command") == command):
                        return event

            consume = threading.Thread(target=read_events, daemon=True)
            consume.start()
            try:
                submit("prompt", message="begin")
                self.assertEqual(wait_for("response", "prompt")["data"]["disposition"], "started")
                self.assertEqual(wait_for("message_update")["assistantMessageEvent"]["type"], "text_start")
                self.assertEqual(wait_for("message_update")["assistantMessageEvent"]["delta"], "part")
                submit("set_steering_mode", mode="all")
                submit("steer", message="a")
                submit("prompt", message="b", streamingBehavior="steer")
                submit("follow_up", message="last")
                submit("get_state")
                state = wait_for("response", "get_state")["data"]
                self.assertEqual(state["pendingMessageCount"], 3)
                self.assertTrue(state["isStreaming"])
                self.assertEqual(state["messageCount"], 1)
                submit("new_session")
                self.assertEqual(wait_for("response", "new_session")["error"], "AgentBusy")
                submit("prompt", message="must not run")
                self.assertEqual(wait_for("response", "prompt")["error"], "AlreadyStreaming")
                if cancel:
                    submit("abort")
                    self.assertTrue(wait_for("response", "abort")["data"]["abortRequested"])
                if not cancel:
                    gate.set()
                # Aborting must interrupt the blocked response, not wait for
                # the next server byte. Release only after the terminal event.
                done = wait_for("agent_end")
                gate.set()
                submit("get_state")
                state = wait_for("response", "get_state")["data"]
                self.assertFalse(state["isStreaming"])
                self.assertEqual(state["pendingMessageCount"], 0)
                if cancel:
                    self.assertEqual(done["error"], "Aborted")
                    failed, = [e for e in events if e["type"] == "turn_end"]
                    self.assertEqual(failed["message"]["stopReason"], "aborted")
                    self.assertEqual(failed["message"]["content"], [])
                    self.assertEqual(len(seen), 1)
                    # The provisional prompt was visible while running.
                    # After abort it must not enter the next provider request.
                    self.assertEqual(state["messageCount"], 0)
                    submit("get_messages")
                    self.assertEqual(wait_for("response", "get_messages")["data"]["messages"], [])
                else:
                    self.assertEqual(len(seen), 3)
                    self.assertEqual(state["messageCount"], 7)
                    self.assertEqual(sum(x["type"] == "turn_start" for x in events), 3)
                    self.assertEqual(sum(x["type"] == "turn_end" for x in events), 3)
                    self.assertEqual([m["content"] for m in seen[1][2]["messages"][-2:]], ["a", "b"])
                    self.assertEqual(seen[2][2]["messages"][-1]["content"], "last")
                submit("quit")
                wait_for("response", "quit")
            finally:
                gate.set()
                proc.stdin.close()
                proc.wait(timeout=12)
                consume.join(2)
            errors = proc.stderr.read()
            self.assertEqual(proc.returncode, 0, errors)
            self.assertNotIn("leaked", errors)
            if cancel:
                self.assertFalse((self.root / "live.jsonl").exists())
            else:
                self.assertEqual(len(self.rows(self.root / "live.jsonl")), 8)

    def test_live_rpc_steering_and_follow_up(self):
        self.live_rpc(False)

    def test_live_rpc_cooperative_abort(self):
        self.live_rpc(True)

    def test_chat_stream_releases_text_before_server_finishes(self):
        first = self.sse({"choices": [{"delta": {"content": "early"}}]})
        last = self.sse({"choices": [{"delta": {"content": " result"}, "finish_reason": "stop"}]},
                        {"choices": [], "usage": {"prompt_tokens": 3, "completion_tokens": 2}}, "[DONE]")
        release = threading.Event()
        observed = []

        def gated(handler):
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Content-Length", str(len(first) + len(last)))
            handler.end_headers()
            handler.wfile.write(first)
            handler.wfile.flush()
            # If the client buffers the entire body, this times out and the test fails.
            observed.append(release.wait(4))
            handler.wfile.write(last)

        url, seen = self.endpoint([(200, gated)])
        with subprocess.Popen([PI, "--provider", "openai", "--base-url", url, "--api-key", "dummy",
                               "--stream", "--session", "chat.jsonl", "-p", "hello"],
                              cwd=self.root, env=self.env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            chunk = proc.stdout.read(5)
            release.set()
            rest, err = proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, 0, err)
        self.assertEqual(observed, [True])
        self.assertEqual(chunk, b"early")
        self.assertEqual(rest.strip(), b"result")
        self.assertTrue(seen[0][2]["stream"])
        self.assertTrue(seen[0][2]["stream_options"]["include_usage"])
        answer = self.rows(self.root / "chat.jsonl")[-1]
        self.assertEqual(answer["content"], "early result")
        from datetime import datetime
        self.assertGreaterEqual(answer["durationMs"], 0)
        appended = datetime.fromisoformat(answer["piZigEntryTimestamp"].replace("Z", "+00:00"))
        self.assertGreaterEqual(round(appended.timestamp() * 1000), answer["timestamp"])
        self.assertEqual(answer["usage"]["totalTokens"], 5)

    def test_pi_streaming_reconstructs_cumulative_partials_with_bounded_line_count(self):
        tokens = ["🌍"] + ["chunk λ\n"] * 2000 + ["end"]
        self.answers({"chunks": tokens, "usage": {"input": 10, "output": 8}})
        p = self.pi("--mode", "json", "--event-format", "pi", "--stream", "--no-session", "stream")
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        updates = [e for e in rows if e["type"] == "message_update"]
        start, = [e["message"] for e in rows if e["type"] == "message_start" and e["message"]["role"] == "assistant"]
        end, = [e["message"] for e in rows if e["type"] == "message_end" and e["message"]["role"] == "assistant"]
        self.assertLess(len(updates), 100)
        self.assertEqual(start["stopReason"], "pending")
        self.assertEqual(updates[0]["assistantMessageEvent"]["type"], "text_start")
        self.assertEqual(updates[0]["message"]["content"][0]["text"], "")
        self.assertEqual(updates[-1]["assistantMessageEvent"]["type"], "text_end")
        self.assertEqual(updates[-1]["assistantMessageEvent"]["content"], "".join(tokens))
        self.assertEqual(end["stopReason"], "stop")
        for frame in updates:
            self.assertEqual(frame["message"]["stopReason"], "pending")
            self.assertEqual(frame["assistantMessageEvent"]["contentIndex"], 0)
            self.assertEqual(frame["assistantMessageEvent"]["partial"], frame["message"])
        updates = updates[1:-1]
        self.assertEqual(updates[0]["assistantMessageEvent"]["delta"], tokens[0])
        text = ""
        for frame in updates:
            event = frame["assistantMessageEvent"]
            self.assertEqual(event["type"], "text_delta")
            text += event["delta"]
            self.assertEqual(event["partial"], frame["message"])
            self.assertEqual(frame["message"]["content"][0]["text"], text)
            self.assertFalse(frame["message"]["piZigUsageKnown"])
            for key in ("timestamp", "api", "provider", "model"):
                self.assertEqual(frame["message"][key], start[key])
                self.assertEqual(start[key], end[key])
        self.assertEqual(text, "".join(tokens))
        self.assertEqual(end["content"][0]["text"], text)
        self.assertEqual(end["usage"]["totalTokens"], 18)
        self.assertGreaterEqual(end["durationMs"], 0)

    def test_streamed_multi_tool_blocks_follow_text_and_precede_execution(self):
        self.answers({"chunks": ["check", "ing"], "tool_calls": [
            {"id": "x", "name": "ls", "arguments": {}},
            {"id": "y", "name": "read", "arguments": {"path": "unused.txt"}}]}, "after")
        p = self.pi("--mode", "json", "--event-format", "pi", "--stream", "--no-tools", "--no-session", "hello")
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        first_tool = next(i for i, row in enumerate(rows) if row["type"] == "tool_execution_start")
        frames = [x["assistantMessageEvent"] for x in rows[:first_tool] if x["type"] == "message_update"]
        self.assertEqual([e["type"] for e in frames], [
            "text_start", "text_delta", "text_delta", "text_end",
            "toolcall_start", "toolcall_end", "toolcall_start", "toolcall_end"])
        self.assertEqual([e["contentIndex"] for e in frames], [0, 0, 0, 0, 1, 1, 2, 2])
        self.assertEqual([e["toolCall"]["id"] for e in frames if e["type"] == "toolcall_end"], ["x", "y"])
        for frame in frames:
            self.assertEqual(frame["partial"]["stopReason"], "pending")
            self.assertEqual(len(frame["partial"]["content"]), frame["contentIndex"] + 1)
        self.assertEqual(frames[3]["content"], "checking")
        self.assertTrue(all(row["isError"] for row in rows if row["type"] == "tool_execution_end"))
        self.assertFalse((self.root / "unused.txt").exists())

    def test_opt_in_tool_deltas_are_validated_ordered_and_do_not_grant_execution(self):
        args = {"path": "not-written.txt", "content": 'λ\n"quoted"', "nested": [True, None, 3]}
        for rpc in (False, True):
            self.answers({"chunks": ["read", "y"], "tool_calls": [
                {"id": "a", "name": "write", "arguments": args},
                {"id": "b", "name": "ls", "arguments": {}},
            ]}, "end")
            flags = ("--no-tools", "--no-session", "--stream", "--tool-call-deltas")
            if rpc:
                events = self.rpc({"type": "prompt", "message": "offline"}, flags=flags)
            else:
                p = self.pi("--mode", "json", "--event-format", "pi", *flags, "offline")
                events = [json.loads(line) for line in p.stdout.splitlines()]
            execution = next(i for i, e in enumerate(events) if e["type"] == "tool_execution_start")
            frames = [e["assistantMessageEvent"] for e in events[:execution] if e["type"] == "message_update"
                      and e["assistantMessageEvent"]["type"].startswith("toolcall_")]
            self.assertEqual([f["type"] for f in frames], ["toolcall_start", "toolcall_delta", "toolcall_end"] * 2)
            for i, expected in enumerate((args, {}), 1):
                start, delta, end = frames[(i-1)*3:i*3]
                for frame in (start, delta, end):
                    self.assertEqual(frame["contentIndex"], i)
                    self.assertEqual(len(frame["partial"]["content"]), i + 1)
                    self.assertEqual(frame["partial"]["stopReason"], "pending")
                self.assertEqual(start["partial"]["content"][i]["arguments"], {})
                self.assertEqual(json.loads(delta["delta"]), expected)
                self.assertEqual(delta["partial"]["content"][i], end["toolCall"])
                self.assertEqual(end["toolCall"]["arguments"], expected)
            self.assertEqual(frames[3]["partial"]["content"][1]["arguments"], args)
            self.assertEqual([e["args"] for e in events if e["type"] == "tool_execution_start"], [args, {}])
            self.assertEqual([e["isError"] for e in events if e["type"] == "tool_execution_end"], [True, True])
            self.assertFalse((self.root / "not-written.txt").exists())
        for modes in (("--mode", "rpc"), ("--mode", "json", "--stream"), ("--stream",)):
            result = self.pi("--tool-call-deltas", *modes, ok=False)
            self.assertIn("ExpectedPiStream", result.stderr)

    def test_interrupted_loopback_tool_arguments_emit_neither_delta_nor_execution(self):
        initial = {"choices": [{"index": 0, "delta": {"tool_calls": [
            {"index": 0, "id": "incomplete", "type": "function",
             "function": {"name": "read", "arguments": '{"path":"unreleased-partial'}}]},
            "finish_reason": None}]}
        url, _ = self.endpoint([(200, self.sse(initial, "[DONE]"))])
        p = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                    "--stream", "--tool-call-deltas", "--mode", "rpc", "--no-tools", "--no-session",
                    mock=False, stdin='{"type":"prompt","message":"audit"}\n')
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertNotIn("unreleased-partial", p.stdout + p.stderr)
        self.assertFalse(any(e["type"].startswith("tool_execution") for e in rows))
        self.assertFalse(any(e["type"] == "message_update" for e in rows))
        self.assertTrue(any(e["type"] == "message_end" and e["message"].get("stopReason") == "error"
                            for e in rows))

    def test_snapshot_budget_omits_tool_deltas_without_truncating_final_blocks(self):
        # A few large calls trigger the aggregate snapshot cap, not a
        # per-argument limit. Use no tools; payloads stay inside the fixture.
        items = [{"id": "x" + str(i), "name": "read", "arguments": {"path": "λ" * 2100}} for i in range(16)]
        self.answers({"tool_calls": items}, "done")
        events = self.rpc({"type": "prompt", "message": "offline"}, flags=(
            "--no-session", "--no-tools", "--stream", "--tool-call-deltas"))
        tools = [e for e in events if e["type"] == "message_update"
                 and e["assistantMessageEvent"]["type"].startswith("toolcall_")]
        self.assertEqual(tools, [])
        completed = next(e["message"] for e in events if e["type"] == "message_end"
                         and e["message"]["role"] == "assistant")
        self.assertEqual([c["id"] for c in completed["content"]], [c["id"] for c in items])
        self.assertEqual(completed["content"][-1]["arguments"], items[-1]["arguments"])

    def test_stream_chat_fragments_and_no_partial_execution(self):
        def part(delta, reason=None):
            return {"choices": [{"index": 0, "delta": delta, "finish_reason": reason}]}

        call = {"index": 0, "id": "c1", "type": "function",
                "function": {"name": "wr", "arguments": '{"path":"safe.txt",'}}
        rest = {"index": 0, "function": {"name": "ite", "arguments": '"content":"fixture"}'}}
        start = part({"tool_calls": [call]})
        end = part({"tool_calls": [rest]}, "tool_calls")
        for bad in (self.sse(start, end), self.sse(start, end, {"error": {"message": "not-public"}}),
                    self.sse(start, part({}, "length"), "[DONE]"), self.sse(start, "[DONE]")):
            url, _ = self.endpoint([(200, bad)])
            p = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                        "--stream", "--no-session", "-p", "hello", mock=False, ok=False)
            self.assertFalse((self.root / "safe.txt").exists())
            self.assertNotIn("not-public", p.stderr + p.stdout)
        url, seen = self.endpoint([
            (200, self.sse(start, end, "[DONE]")),
            (200, self.sse(part({"content": "do"}), part({"content": "ne"}, "stop"), "[DONE]")),
        ])
        p = self.pi("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                    "--stream", "--mode", "rpc", "--no-session", mock=False,
                    stdin='{"type":"prompt","message":"hello"}\n')
        self.assertEqual((self.root / "safe.txt").read_text(), "fixture")
        self.assertEqual(seen[1][2]["messages"][-1]["tool_call_id"], "c1")
        events = [json.loads(line) for line in p.stdout.splitlines()]
        updates = [e["assistantMessageEvent"] for e in events if e["type"] == "message_update"]
        self.assertEqual([e["type"] for e in updates], [
            "toolcall_start", "toolcall_end", "text_start", "text_delta", "text_delta", "text_end"])
        self.assertEqual(updates[1]["toolCall"]["arguments"], {"path": "safe.txt", "content": "fixture"})
        self.assertEqual(updates[1]["toolCall"], updates[1]["partial"]["content"][0])
        self.assertEqual([e["delta"] for e in updates if e["type"] == "text_delta"], ["do", "ne"])
        self.assertEqual(sum(e["type"] == "message_start" for e in events), 4)
        self.assertEqual(sum(e["type"] == "message_end" for e in events), 4)
        self.assertEqual(events[-1]["type"], "agent_end")
        self.assertEqual(events[-1]["messages"][-1]["content"][0]["text"], "done")

    def test_stream_responses_uses_authoritative_completion_only(self):
        call = {"type": "function_call", "call_id": "id1", "name": "read",
                "status": "completed", "arguments": '{"path":"input.txt"}'}
        message = {"type": "message", "content": [{"type": "output_text", "text": "olé!"}]}

        def finish(item):
            return {"type": "response.completed", "response": {
                "status": "completed", "output": [item], "usage": {"input_tokens": 11, "output_tokens": 3},
            }}

        (self.root / "input.txt").write_text("fixture")
        url, seen = self.endpoint([
            (200, self.sse({"type": "response.created"}, finish(call))),
            (200, self.sse({"type": "response.output_text.delta", "delta": "olé"},
                           {"type": "response.output_text.delta", "delta": "!"}, finish(message))),
        ])
        p = self.pi("--provider", "openai", "--api", "openai-responses", "--base-url", url,
                    "--stream", "--api-key", "dummy", "--mode", "json", "--session", "answer.jsonl",
                    "hey", mock=False)
        self.assertTrue(seen[0][2]["stream"])
        self.assertFalse(seen[0][2]["store"])
        self.assertEqual(seen[-1][2]["input"][-1]["output"], "fixture")
        events = [json.loads(line) for line in p.stdout.splitlines()]
        self.assertEqual([e["text"] for e in events if e["type"] == "text_delta"], ["olé", "!"])
        self.assertEqual(self.rows(self.root / "answer.jsonl")[-1]["usage"]["totalTokens"], 14)

    def test_stream_responses_boundaries_suffix_and_conflicting_completion_prevent_tool_effects(self):
        def part(i,text):
            return {"type":"response.output_text.delta","delta":text,"output_index":0,"content_index":i}
        def finish(*items):
            return {"type":"response.completed","response":{"status":"completed","output":items}}
        msg = {"type":"message", "role":"assistant", "status":"completed", "content":[
            {"type":"output_text","text":"first"},{"type":"output_text","text":"second!"}]}
        blocked = {"type":"function_call","call_id":"test","name":"write",
                   "arguments":json.dumps({"path":"not-authorized","content":"no"})}
        url,seen = self.endpoint([
            (200,self.sse(part(0,"first"),part(1,"se"),part(1,"cond"),finish(msg))),
            (200,self.sse(part(0,"conflicting"),finish(msg,blocked))),
            (200,self.sse(part(1,"bad"),part(0,"order"),finish(msg,blocked))),
            (200,self.sse(finish({**msg,"status":"incomplete"},blocked))),
        ])
        flags = ("--provider","openai","--api","openai-responses","--base-url",url,"--stream",
                 "--api-key","dummy","--mode","json","--tools","write","--no-session","hi")
        result = self.pi(*flags,mock=False)
        events = [json.loads(r) for r in result.stdout.splitlines()]
        deltas = "".join(e["text"] for e in events if e["type"]=="text_delta")
        self.assertEqual(deltas,"first\nsecond!")
        self.assertEqual([e["text"] for e in events if e["type"]=="assistant"],[deltas])
        for _ in range(3):
            failed = self.pi(*flags,ok=False,mock=False)
            self.assertNotIn('"type":"tool_call"',failed.stdout)
            self.assertFalse((self.root/"not-authorized").exists())
        self.assertEqual(len(seen),4)

    def test_anthropic_stream_reassembles_tool_arguments_and_usage(self):
        begin = {"type": "message_start", "message": {"usage": {"input_tokens": 17, "output_tokens": 1}}}
        stop = {"type": "content_block_stop", "index": 0}
        done = {"type": "message_stop"}

        def start(block):
            return {"type": "content_block_start", "index": 0, "content_block": block}

        def piece(delta):
            return {"type": "content_block_delta", "index": 0, "delta": delta}

        def finish(reason):
            return {"type": "message_delta", "delta": {"stop_reason": reason}, "usage": {"output_tokens": 4}}

        (self.root / "input.txt").write_text("data")
        first = self.sse(begin, start({"type": "tool_use", "id": "x", "name": "read", "input": {}}),
                         piece({"type": "input_json_delta", "partial_json": '{"path":"in'}),
                         piece({"type": "input_json_delta", "partial_json": 'put.txt"}'}),
                         stop, finish("tool_use"), done)
        last = self.sse(begin, start({"type": "text", "text": ""}), {"type": "ping"},
                        piece({"type": "text_delta", "text": "fin"}), stop, finish("end_turn"), done)
        url, seen = self.endpoint([(200, first), (200, last)])
        p = self.pi("--provider", "anthropic", "--base-url", url, "--api-key", "dummy", "--stream",
                    "--session", "anthropic.jsonl", "-p", "hello", mock=False)
        self.assertEqual(p.stdout.strip(), "fin")
        self.assertTrue(seen[0][2]["stream"])
        self.assertEqual(seen[1][2]["messages"][-1]["content"][0]["tool_use_id"], "x")
        self.assertEqual(self.rows(self.root / "anthropic.jsonl")[-1]["usage"]["totalTokens"], 21)

    def test_google_stream_visible_text_and_opaque_signatures(self):
        def chunk(parts, final=False):
            candidate = {"content": {"parts": parts}}
            if final:
                candidate["finishReason"] = "STOP"
            return {"candidates": [candidate]}

        first = self.sse(chunk([{"functionCall": {"name": "read", "args": {"path": "answers.json"}},
                                  "thoughtSignature": "opaque-fixture"}], True))
        last = self.sse(chunk([{"thought": True, "text": "not-for-display"}]),
                        chunk([{"text": "go"}]), chunk([{"text": "od"}], True))
        url, seen = self.endpoint([(200, first), (200, last)])
        p = self.pi("--provider", "google", "--base-url", url, "--api-key", "dummy",
                    "--model", "gemini-3-fixture", "--stream", "--session", "google.jsonl",
                    "-p", "hello", mock=False)
        self.assertEqual(p.stdout.strip(), "good")
        self.assertEqual(seen[0][0], "/models/gemini-3-fixture:streamGenerateContent?alt=sse")
        self.assertIn("opaque-fixture", json.dumps(seen[1][2]))
        stored = (self.root / "google.jsonl").read_text()
        self.assertNotIn("not-for-display", stored)
        self.assertNotIn("opaque-fixture", stored)

    def provider_turn(self, provider, replies, *extra):
        url, seen = self.endpoint([(200, reply) for reply in replies])
        (self.root / "input.txt").write_text("offline fixture", encoding="utf-8")
        result = self.pi("--base-url", url, "--model", f"{provider}/gemini-3-fixture",
                         "--api-key", "NOT-A-KEY", "--tools", "read",
                         "--no-context-files", *extra, "-p", "check input", mock=False)
        self.assertEqual(result.stdout.strip(), "complete")
        self.assertEqual(len(seen), 2)
        for path, _, body in seen:
            self.assertNotIn("NOT-A-KEY", path + json.dumps(body))
        return seen

    def test_google_tool_round_trip(self):
        def candidate(parts):
            return {"candidates": [{"content": {"parts": parts}, "finishReason": "STOP"}]}

        first, second = self.provider_turn("google", [
            candidate([
                {"thought": True, "text": "ignored fixture block"},
                {"functionCall": {"name": "read", "args": {"path": "input.txt"}}, "thoughtSignature": "fake-replay-marker"},
                {"functionCall": {"name": "write", "args": {"path": "invalid.txt", "content": "blocked"}}},
            ]),
            candidate([{"text": "complete"}]),
        ])
        self.assertEqual(first[0], "/models/gemini-3-fixture:generateContent")
        self.assertEqual(first[1]["x-goog-api-key"], "NOT-A-KEY")
        declarations = first[2]["tools"][0]["functionDeclarations"]
        self.assertEqual([tool["name"] for tool in declarations], ["read"])
        self.assertIn("parametersJsonSchema", declarations[0])
        model, user = second[2]["contents"][-2:]
        self.assertEqual(model["parts"][0]["thoughtSignature"], "fake-replay-marker")
        self.assertNotIn("ignored fixture block", json.dumps(model))
        ok, err = [part["functionResponse"] for part in user["parts"]]
        self.assertEqual(ok["id"], model["parts"][0]["functionCall"]["id"])
        self.assertEqual(ok["response"]["output"], "offline fixture")
        self.assertIn("error", err["response"])
        self.assertFalse((self.root / "invalid.txt").exists())
        path, = self.store.glob("*.jsonl")
        self.assertNotIn("fake-replay-marker", path.read_text(encoding="utf-8"))

    def test_anthropic_parallel_results_and_tool_filter(self):
        first, second = self.provider_turn("anthropic", [
            {"stop_reason": "tool_use", "content": [
                {"type": "tool_use", "id": "x", "name": "read", "input": {"path": "input.txt"}},
                {"type": "tool_use", "id": "y", "name": "write", "input": {}},
            ]},
            {"content": [{"type": "text", "text": "complete"}]},
        ])
        self.assertEqual(first[0], "/v1/messages")
        self.assertEqual(first[1]["x-api-key"], "NOT-A-KEY")
        self.assertEqual([tool["name"] for tool in first[2]["tools"]], ["read"])
        self.assertIn("input_schema", first[2]["tools"][0])
        call, results = second[2]["messages"][-2:]
        self.assertEqual(call["content"][0]["input"]["path"], "input.txt")
        self.assertEqual(results["content"][0]["content"], "offline fixture")
        self.assertEqual(results["content"][1]["tool_use_id"], "y")
        self.assertTrue(results["content"][1]["is_error"])

    def test_openai_chat_completions(self):
        first, second = self.provider_turn("openai", [
            {"choices": [{"finish_reason": "tool_calls", "message": {"content": None, "tool_calls": [{
                "id": "x", "type": "function", "function": {
                    "name": "read", "arguments": json.dumps({"path": "input.txt"}),
                },
            }]}}]},
            {"choices": [{"message": {"content": "complete"}}]},
        ])
        self.assertEqual(first[0], "/chat/completions")
        self.assertEqual(first[1]["authorization"], "Bearer NOT-A-KEY")
        self.assertEqual(second[2]["messages"][-1]["content"], "offline fixture")
        self.assertEqual(second[2]["messages"][-1]["tool_call_id"], "x")

    def test_openai_responses(self):
        first, second = self.provider_turn("openai", [
            {"status": "completed", "output": [{
                "type": "function_call", "call_id": "x", "id": "fc_distinct",
                "name": "read", "arguments": json.dumps({"path": "input.txt"}),
            }]},
            {"status": "completed", "output": [{"type": "message", "content": [
                {"type": "output_text", "text": "complete"},
            ]}]},
        ], "--api", "openai-responses")
        self.assertEqual(first[0], "/responses")
        self.assertEqual(first[1]["authorization"], "Bearer NOT-A-KEY")
        self.assertFalse(first[2]["store"])
        self.assertEqual(first[2]["tools"][0]["name"], "read")
        args, result = second[2]["input"][-2:]
        self.assertEqual(args["type"], "function_call")
        self.assertEqual(result, {"type": "function_call_output", "call_id": "x", "output": "offline fixture"})

    def test_read_demo_runs_real_tool_and_verifies_history_with_offline_chunks(self):
        demo = Path(__file__).resolve().parents[1] / "examples" / "offline-read.json"
        (self.root / "README.md").write_text("# pi-zig\nSecond line", encoding="utf-8")
        args = ["--offline", "--mock-script", str(demo), "--tools", "read", "--no-session"]
        text = self.pi(*args, "-p", "title?", mock=False)
        self.assertEqual(text.stdout.strip(), "Verified the title: pi-zig.")
        streamed = self.pi(*args, "--stream", "--mode", "json", "title?", mock=False)
        rows = [json.loads(line) for line in streamed.stdout.splitlines()]
        self.assertEqual([row["text"] for row in rows if row["type"] == "text_delta"],
                         ["Checking ", "README.md", "Verified the title: ", "pi-zig."])
        (self.root / "README.md").write_text("unrelated-source-do-not-log", encoding="utf-8")
        mismatch = self.pi(*args, "-p", "title?", mock=False, ok=False)
        self.assertIn("MockMessageMismatch", mismatch.stderr)
        self.assertNotIn("unrelated-source-do-not-log", mismatch.stderr + mismatch.stdout)
        disabled = self.pi(*args, "--no-tools", "-p", "title?", mock=False, ok=False)
        self.assertIn("MockToolSetMismatch", disabled.stderr)

    def test_offline_expectations_cover_the_transport_and_private_envelope(self):
        expected = {"streaming": True, "message_count": 2, "system_contains": "private-policy",
                    "roles": ["system", "user"], "tools": [], "continuations": 0}
        args = ("--system-prompt", "private-policy-1234", "--no-session", "--stream", "--no-tools", "-p", "hello")
        self.answers({"chunks": ["one", "two"], "expect": expected})
        self.assertIn("onetwo", self.pi(*args).stdout)
        for key, value, message in (("streaming", False, "MockStreamMismatch"),
                                    ("message_count", 3, "MockMessageCountMismatch"),
                                    ("system_contains", "unseen", "MockSystemMismatch"),
                                    ("continuations", 1, "MockContinuationCountMismatch")):
            with self.subTest(key=key):
                self.answers({"chunks": ["forbidden-output"], "expect": {**expected, key: value}})
                p = self.pi(*args, ok=False)
                self.assertIn(message, p.stderr)
                self.assertNotIn("private-policy", p.stderr + p.stdout)
                self.assertNotIn("forbidden-output", p.stderr + p.stdout)

    def test_rpc_rejected_input_rolls_back_active_leaf_without_resending(self):
        self.answers("previous", {"chunks": ["unfinished"], "failure": "interrupted"},
                     {"expect": {"roles": ["user", "assistant", "user"], "last_contains": "fresh"},
                      "content": "recovered"})
        rows = self.rpc({"type": "prompt", "message": "ok"},
                        {"type": "prompt", "message": "not-for-replay"},
                        {"type": "get_messages", "id": "after"},
                        {"type": "prompt", "message": "fresh"},
                        {"type": "get_messages", "id": "last"}, flags=("--stream",))
        replies = {row.get("id"): row for row in rows if row["type"] == "response"}
        self.assertEqual(len(replies["after"]["data"]["messages"]), 2)
        self.assertEqual(len(replies["last"]["data"]["messages"]), 4)
        for kind in ("turn", "message"):
            self.assertEqual(sum(r["type"] == kind + "_start" for r in rows),
                             sum(r["type"] == kind + "_end" for r in rows))
        failed, = [r["message"] for r in rows
                   if r["type"] == "turn_end" and r["message"].get("stopReason") == "error"]
        self.assertEqual(failed["content"], [])
        self.assertNotIn("unfinished", json.dumps(failed))
        path, = self.store.glob("*.jsonl")
        log = path.read_text(encoding="utf-8")
        self.assertNotIn("not-for-replay", log)
        self.assertNotIn("unfinished", log)
        self.assertIn("recovered", log)

    def test_interactive_provider_failure_can_recover_without_dropping_completed_tools(self):
        self.answers({"failure": "rate_limit"},
                     {"expect": {"last_contains": "accepted"}, "tool_calls": [{
                         "name": "write", "id": "ok", "arguments": {"path": "kept.txt", "content": "done"}}]},
                     {"failure": "unavailable"},
                     {"expect": {"roles": ["user", "assistant", "tool", "user"]}, "content": "resumed"})
        p = self.pi("-i", "--tools", "write", stdin="rejected\naccepted\nfinal\n/session\n/quit\n")
        self.assertIn("Turn failed: ProviderRateLimited", p.stdout)
        self.assertIn("Turn failed: ProviderUnavailable", p.stdout)
        self.assertIn("resumed", p.stdout)
        self.assertIn("tool calls=1 results=1", p.stdout)
        self.assertEqual((self.root / "kept.txt").read_text(), "done")
        path, = self.store.glob("*.jsonl")
        self.assertNotIn("rejected", path.read_text(encoding="utf-8"))
        self.assertIn("accepted", path.read_text(encoding="utf-8"))

    def test_rpc_first_rejected_input_leaves_no_session_file(self):
        self.answers({"failure": "rate_limit"})
        rows = self.rpc({"type": "prompt", "message": "secret"}, {"type": "get_messages"})
        self.assertEqual(rows[-1]["data"]["messages"], [])
        self.assertEqual(list(self.store.glob("*.jsonl")), [])

    def test_scripted_stream_retries_only_before_first_delta(self):
        self.answers({"failure": "rate_limit"}, {"chunks": ["it ", "works \u2605"]})
        p = self.pi("--no-session", "--no-tools", "--stream", "--retries", "1",
                    "--retry-delay-ms", "10", "-p", "retry")
        self.assertEqual(p.stdout.strip(), "it works \u2605")
        self.assertIn("retry 1/1", p.stderr)
        self.answers({"chunks": ["provisional"], "failure": "unavailable",
                      "tool_calls": [{"id": "a", "name": "write",
                                      "arguments": {"path": "bad.txt", "content": "never"}}]},
                     {"content": "must-not-retry"})
        p = self.pi("--session", "partial.jsonl", "--stream", "--retries", "2",
                    "--retry-delay-ms", "10", "-p", "stop", ok=False)
        self.assertIn("ProviderUnavailable", p.stderr)
        self.assertEqual(p.stdout, "provisional")
        self.assertFalse((self.root / "bad.txt").exists())
        self.assertFalse((self.root / "partial.jsonl").exists())

    def test_scripted_batch_is_validated_entirely_before_first_write(self):
        call = {"id": "a", "name": "write", "arguments": {"path": "bad.txt", "content": "never"}}
        for bad in ({"tool_calls": [call, call]}, {"tool_calls": [{**call, "arguments": "[]"}]},
                    {"content": "x", "chunks": ["mismatch"]}, {"expect": {"unknown": "x"}, "content": "x"}):
            self.answers({"tool_calls": [call]}, bad)
            self.pi("--no-session", "-p", "title?", ok=False)
            self.assertFalse((self.root / "bad.txt").exists())

    def test_offline_script_checks_denied_tool_status_and_roles(self):
        self.answers({"expect": {"roles": ["user"], "tools": []}, "tool_calls": [{
            "id": "c1", "name": "write", "arguments": {"path": "not.txt", "content": "no"}}]},
            {"expect": {"roles": ["assistant", "tool"], "last_is_error": True,
                        "last_tool_call_id": "c1", "last_contains": "disabled", "last_images": 0},
             "chunks": ["correct ", "denial"]})
        p = self.pi("-p", "--no-tools", "--no-session", "test")
        self.assertEqual(p.stdout.strip(), "correct denial")
        self.assertFalse((self.root / "not.txt").exists())

    def test_typed_json_lifecycle_and_streamed_message(self):
        self.answers({"content": "", "tool_calls": [
            {"name": "read", "id": "r1", "arguments": '{"path":"example.txt"}'},
        ]}, "complete")
        (self.root / "example.txt").write_text("small example", encoding="utf-8")
        p = self.pi("--mode", "json", "--event-format", "pi", "--stream", "--no-session", "read")
        rows = [json.loads(line) for line in p.stdout.splitlines()]
        kinds = [item["type"] for item in rows]
        self.assertEqual(kinds[:3], ["session", "agent_start", "turn_start"])
        self.assertEqual(rows[0]["version"], 3)
        self.assertEqual(kinds.count("turn_start"), 2)
        self.assertEqual(kinds.count("turn_end"), 2)
        self.assertLess(kinds.index("tool_execution_start"), kinds.index("tool_execution_end"))
        self.assertIn("message_update", kinds)
        self.assertEqual(kinds[-1], "agent_end")
        self.assertEqual(rows[-1]["messages"][-1]["content"][0]["text"], "complete")
        self.assertNotIn("response", kinds)
        self.assertFalse(self.store.exists())
        self.pi("--event-format", "pi", "hello", ok=False)

    def test_tool_checkpoint_precedes_next_http_request_and_survives_failure(self):
        checkpoint = self.root / "progress.jsonl"
        evidence = []
        call = {"choices": [{"finish_reason": "tool_calls", "message": {"tool_calls": [
            {"id": "read1", "function": {"name": "read", "arguments": '{"path":"example.txt"}'}},
        ]}}]}

        def reject(handler):
            evidence.append(self.rows(checkpoint) if checkpoint.exists() else [])
            handler.send_response(503)
            handler.send_header("Content-Length", "0")
            handler.end_headers()

        (self.root / "example.txt").write_text("offline evidence", encoding="utf-8")
        url, seen = self.endpoint([(200, call), (503, reject)])
        p = self.pi("--mode", "json", "--event-format", "pi", "--provider", "openai",
                    "--base-url", url, "--api-key", "dummy", "--session", checkpoint, "read",
                    mock=False, ok=False)
        self.assertEqual(len(seen), 2)
        self.assertEqual(evidence[0][-1]["content"], "offline evidence")
        self.assertEqual(evidence[0], self.rows(checkpoint))
        last = json.loads(p.stdout.splitlines()[-1])
        self.assertEqual(last["type"], "agent_end")
        self.assertEqual(last["error"], "ProviderUnavailable")

    def test_retry_opt_in_backoff_and_exact_attempt_cost(self):
        ok = {"choices": [{"message": {"content": "recovered"}}]}
        url, seen = self.endpoint([(429, {}), (503, {}), (200, ok)])
        result = self.pi("--mode", "json", "--event-format", "pi", "--max-turns", "3",
                         "--provider", "openai", "--base-url", url, "--api-key", "dummy",
                         "--retries", "2", "--retry-delay-ms", "10", "hello", mock=False)
        events = list(map(json.loads, result.stdout.splitlines()))
        starts = [e for e in events if e["type"] == "auto_retry_start"]
        self.assertEqual([(s["attempt"], s["delayMs"], s["maxAttempts"]) for s in starts],
                         [(1, 10, 2), (2, 20, 2)])
        self.assertEqual([r["success"] for r in events if r["type"] == "auto_retry_end"], [True])
        self.assertEqual(len(seen), 3)
        self.assertEqual(seen[0][2], seen[2][2])
        session, = self.store.glob("*.jsonl")
        self.assertEqual([row["role"] for row in self.rows(session)[1:]], ["user", "assistant"])

    def test_retry_never_replays_unauthorized_ambiguous_or_delayed_calls(self):
        def cooldown(handler):
            handler.send_response(429)
            handler.send_header("Retry-After", "3600")
            handler.send_header("Content-Length", "0")
            handler.end_headers()

        for status, payload, count in [(401, {}, 1), (404, {}, 1), (408, {}, 1), (504, {}, 1),
                                       (429, cooldown, 1), (429, {}, 2), (503, {}, 2)]:
            with self.subTest(status=status, payload=payload):
                url, seen = self.endpoint([(status, payload)] * 3)
                result = self.pi("--mode", "json", "--provider", "openai", "--base-url", url,
                                 "--api-key", "dummy", "--max-turns", "2", "--retries", "5",
                                 "--retry-delay-ms", "10", "--no-session", "hello", mock=False, ok=False)
                self.assertEqual(len(seen), count)
                if count == 2:
                    self.assertFalse(json.loads(result.stdout.splitlines()[-1])["success"])
        for flags in [("--retries", "-1"), ("--retries", "6"), ("--retry-delay-ms", "0")]:
            self.pi(*flags, "invalid", ok=False)

    def test_project_cannot_enable_provider_replays(self):
        self.markdown(self.root / ".pi" / "settings.json",
                      '{"retry":{"enabled":true,"maxRetries":1,"baseDelayMs":10}}')
        url, seen = self.endpoint([(429, {}), (429, {}), (200, {"choices": [{"message": {"content": "ok"}}]})])
        flags = ("--provider", "openai", "--base-url", url, "--api-key", "dummy",
                 "--approve", "--no-session", "-p", "hello")
        self.pi(*flags, mock=False, ok=False)
        self.assertEqual(len(seen), 1)
        self.markdown(self.agent / "settings.json", '{"retry":{"enabled":true,"maxRetries":1,"baseDelayMs":10}}')
        self.assertIn("ok", self.pi(*flags, mock=False).stdout)
        self.assertEqual(len(seen), 3)

    def test_live_abort_retry_prevents_reissue(self):
        url, seen = self.endpoint([(429, {}), (200, {"choices": [{"message": {"content": "unexpected"}}]})])
        with subprocess.Popen(
            [PI, "--provider", "openai", "--base-url", url, "--api-key", "dummy",
             "--mode", "rpc", "--rpc-async", "--retry-delay-ms", "10000", "--no-session"],
            cwd=self.root, env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            encoding="utf-8",
        ) as proc:
            output = queue.Queue()

            def read_events():
                for line in proc.stdout:
                    output.put(json.loads(line))
                output.put(None)

            consume = threading.Thread(target=read_events, daemon=True)
            consume.start()
            try:
                proc.stdin.write('{"type":"set_auto_retry","enabled":true}\n{"type":"prompt","message":"test"}\n')
                proc.stdin.flush()
                while True:
                    event = output.get(timeout=5)
                    self.assertIsNotNone(event)
                    if event["type"] == "auto_retry_start":
                        break
                proc.stdin.write('{"type":"get_state"}\n{"type":"abort_retry"}\n')
                proc.stdin.flush()
                proc.stdin.close()
                proc.wait(timeout=5)
                consume.join(2)
                rows = []
                while (event := output.get(timeout=2)) is not None:
                    rows.append(event)
                state = next(e["data"] for e in rows if e.get("command") == "get_state")
                self.assertTrue(state["isRetrying"] and state["autoRetryEnabled"])
                self.assertTrue(next(e["data"]["cancelled"] for e in rows if e.get("command") == "abort_retry"))
                self.assertEqual(next(e["error"] for e in rows if e["type"] == "agent_end"), "RetryCancelled")
                self.assertEqual(len(seen), 1)
                self.assertEqual(proc.returncode, 0)
                self.assertNotIn("leaked", proc.stderr.read())
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)

    def test_provider_status_errors_do_not_leak_headers_or_misreport_success(self):
        for status, error in ((401, "ProviderUnauthorized"), (429, "ProviderRateLimited"),
                              (503, "ProviderUnavailable")):
            url, seen = self.endpoint([(status, {"error": "private fixture"})])
            p = self.pi("--base-url", url, "--provider", "openai", "--api-key", "NOT-A-KEY",
                        "--mode", "rpc", "--no-session", stdin='{"type":"prompt","message":"hi"}\n',
                        mock=False)
            self.assertEqual(len(seen), 1)
            self.assertIn(error, p.stdout)
            self.assertNotIn("NOT-A-KEY", p.stdout + p.stderr)
            self.assertNotIn("private fixture", p.stdout + p.stderr)


    def test_ambiguous_completions_never_release_provider_tool_calls(self):
        args = {"path": "must-not-exist.txt", "content": "blocked"}
        call = {"id": "one", "type": "function", "function": {"name": "write", "arguments": json.dumps(args)}}
        message = {"role": "assistant", "tool_calls": [call]}
        complete = {"message": message, "finish_reason": "tool_calls"}
        claude = {"content": [{"type": "tool_use", "id": "one", "name": "write", "input": args}]}
        action = {"type": "function_call", "call_id": "one", "name": "write", "arguments": json.dumps(args)}
        fn = {"name": "write", "args": args}
        g = {"content": {"parts": [{"functionCall": fn}]}}
        responses = ("--api", "openai-responses")
        tool_delta = {"tool_calls": [{"index": 0, **call}]}
        cases = [
            ("openai", (), {"choices": [{"message": message}]}, "MissingToolCompletion"),
            ("openai", (), {"choices": [{**complete, "finish_reason": "stop"}]}, "InvalidToolCalls"),
            ("openai", (), {"choices": [{**complete, "finish_reason": "blocked"}]}, "ProviderStopped"),
            ("openai", (), {"choices": [complete, complete]}, "InvalidResponse"),
            ("openai", (), {"choices": [{**complete, "message": {**message, "role": "user"}}]}, "InvalidResponse"),
            ("openai", (), {"choices": [complete], "error": "private-failure"}, "ProviderStopped"),
            ("openai", (), {"choices": [{**complete, "message": {**message, "refusal": "no"}}]}, "ProviderStopped"),
            ("anthropic", (), claude, "MissingToolCompletion"),
            ("anthropic", (), {**claude, "stop_reason": "end_turn"}, "InvalidToolCalls"),
            ("anthropic", (), {**claude, "stop_reason": "model_context_window_exceeded"}, "OutputTruncated"),
            ("google", (), {"candidates": [g]}, "MissingToolCompletion"),
            ("google", (), {"candidates": [{"finishReason": "STOP", "content": {"parts": [
                {"functionCall": {**fn, "willContinue": True}}]}}]}, "PartialToolCallNotSupported"),
            ("openai", responses, {"output": [action]}, "MissingToolCompletion"),
            ("openai", responses, {"status": "completed", "output": [
                {"type": "message", "content": [{"type": "refusal", "refusal": "no"}]}, action]}, "ProviderStopped"),
            ("openai", ("--stream",), self.sse({"choices": [{"delta": {"refusal": "no"}}]},
                {"choices": [{"delta": tool_delta, "finish_reason": "tool_calls"}]}, "[DONE]"), "ProviderStopped"),
        ]
        url, seen = self.endpoint([(200, body) for _, _, body, _ in cases])
        for index, (vendor, flags, _, reason) in enumerate(cases):
            with self.subTest(vendor=vendor, index=index):
                p = self.pi("--base-url", url, "--provider", vendor, "--api-key", "dummy", "--no-session",
                            "--tools", "write", *flags, "-p", "test", mock=False, ok=False)
                self.assertIn(reason, p.stderr)
                self.assertNotIn("private-failure", p.stdout + p.stderr)
                self.assertEqual(len(seen), index + 1)
                self.assertFalse((self.root / args["path"]).exists())

    def test_malformed_tool_batch_runs_nothing(self):
        calls = [
            {"id": "one", "function": {"name": "write", "arguments": json.dumps({"path": "bad.txt", "content": "no"})}},
            {"id": "two", "function": {"name": "read", "arguments": "[]"}},
        ]
        url, seen = self.endpoint([(200, {"choices": [{"finish_reason": "tool_calls", "message": {"tool_calls": calls}}]})])
        self.pi("--base-url", url, "--provider", "openai", "--api-key", "NOT-A-KEY",
                "--no-session", "-p", "test", mock=False, ok=False)
        self.assertEqual(len(seen), 1)
        self.assertFalse((self.root / "bad.txt").exists())


    def tool_batch(self, *calls, flags=()):
        self.answers({"content": "", "tool_calls": [
            {"id": str(i), "name": name, "arguments": json.dumps(args)}
            for i, (name, args) in enumerate(calls)
        ]}, "end")
        result = self.pi("--mode", "json", "--no-session", *flags, "process fixture")
        return [e for e in map(json.loads, result.stdout.splitlines()) if e["type"] == "tool_result"]

    def test_bounded_shell_and_invalid_tool_parameters(self):
        ok, bad_time, invalid, bad_file, bad_ls, bad_search = self.tool_batch(
            ("bash", {"command": "echo fixture-text", "timeout": 5.5}),
            ("bash", {"command": "echo invalid", "timeout": 0}),
            ("bash", {"command": "echo invalid\x00suffix"}),
            ("write", {"path": "no.txt\x00ignored", "content": "ignored"}),
            ("ls", {"limit": -1}),
            ("find", {"path": "src\x00ignored", "pattern": "*"}),
            flags=("--tools", "*"),
        )
        self.assertIn("fixture-text", ok["text"])
        self.assertIn("exit=0", ok["text"])
        self.assertIn("timeout", bad_time["text"])
        for failure in [bad_time, invalid, bad_file, bad_ls, bad_search]:
            self.assertTrue(failure["isError"], failure)
        self.assertFalse((self.root / "no.txt").exists())

    @unittest.skipUnless(os.name == "posix", "exec replaces sh with the test process on POSIX")
    def test_optional_output_deadline(self):
        result, = self.tool_batch(("bash", {"command": "exec sleep 0.35", "timeout": 0.05}))
        self.assertTrue(result["isError"])
        self.assertIn("timeout", result["text"])

    def test_search_exact_and_over_limit_report_distinct_details_without_replay(self):
        self.markdown(self.root / "work" / "one.txt", "hit\nhit\nlast\n")
        self.markdown(self.root / "work" / "two.txt", "excluded\n")
        calls = []
        for name, base in (("grep", {"pattern": "hit", "path": "work/one.txt", "context": 1}),
                           ("find", {"pattern": "*.txt", "path": "work"}),
                           ("ls", {"path": "work"})):
            for limit in (2, 1):
                calls.append((name, dict(base, limit=limit)))
        self.answers({"tool_calls": [{"id": str(i), "name": name, "arguments": args}
                                    for i, (name, args) in enumerate(calls)]}, "done")
        events = self.rpc({"type": "prompt", "message": "check limits"}, {"type": "get_messages"},
                          flags=("--read-only", "--no-session", "--tools", "grep,find,ls"))
        ended = [e for e in events if e["type"] == "tool_execution_end"]
        self.assertEqual([e["toolName"] for e in ended], [name for name, _ in calls])
        self.assertFalse(any(e["isError"] for e in ended))
        keys = ["matchLimitReached", "resultLimitReached", "entryLimitReached"]
        for i, field in enumerate(keys):
            exact = ended[2*i]["result"]
            clipped = ended[2*i+1]["result"]
            self.assertNotIn("details", exact)
            self.assertNotIn("limit reached", exact["content"][0]["text"])
            self.assertEqual(clipped["details"], {field: 1})
            self.assertIn("limit reached", clipped["content"][0]["text"])
        # The first unreturned match can still be trailing context.
        self.assertIn("-2-hit", ended[1]["result"]["content"][0]["text"])
        self.assertNotIn(":2:hit", ended[1]["result"]["content"][0]["text"])
        messages = next(e["data"]["messages"] for e in events if e.get("command") == "get_messages")
        for field in keys:
            self.assertNotIn(field, json.dumps(messages))

    def test_grep_reports_long_lines_and_looks_past_a_full_page(self):
        self.markdown(self.root / "a" / "large.txt", "hit" + "λ" * 280 + "\n" + "other\n" * 25 + "hit\n")
        self.markdown(self.root / "a" / "small.txt", "hit\n")
        first, both, exact = self.tool_batch(
            ("grep", {"path": "a/large.txt", "pattern": "hit", "limit": 1}),
            ("grep", {"path": "a", "pattern": "hit", "limit": 2}),
            ("grep", {"path": "a", "pattern": "hit", "limit": 3}),
            flags=("--tools", "grep"))
        self.assertEqual(first["searchDetails"], {"matchLimitReached": 1, "linesTruncated": True})
        self.assertEqual(both["searchDetails"]["matchLimitReached"], 2)
        self.assertEqual(exact["searchDetails"], {"linesTruncated": True})
        self.assertNotIn("[Result limit reached]", exact["text"])
        self.assertEqual(exact["text"].count(":hit"), 3)
        self.assertNotIn("\ufffd", exact["text"])

    def test_ls_stable_order_and_limit(self):
        for name in ("zeta", "Alpha", ".dot", "beta"):
            self.markdown(self.root / "content" / name, "example")
        listing, = self.tool_batch(("ls", {"path": "content", "limit": 3}), flags=("--tools", "ls"))
        self.assertEqual(listing["text"].splitlines(), ["f .dot", "f Alpha", "f beta", "... (limit reached)"])

    def test_counted_regex_against_independent_line_matches(self):
        import itertools
        import re
        lines = ["".join(row) for n in range(1, 6) for row in itertools.product("ab", repeat=n)]
        lines += ["a123", "λ", "λλ", "λλλ", "id:0", "id:03", "id:044"]
        self.markdown(self.root / "sample.txt", "\n".join(lines))
        patterns = [r"^(?:a|bb){2,4}?$", r"^(a?b){1,}$", r"\Bba{1,2}", r"^λ{2,}$",
                    r"^(?:ab{0,2}){1,2}$", r"\d{2,3}$", r"a{2}b?", r"^(?:x{0}){2,}a$"]
        results = self.tool_batch(
            *(("grep", {"pattern": q, "path": "sample.txt", "limit": 500}) for q in patterns),
            ("grep", {"pattern": "x{3,1}", "path": "sample.txt"}),
            ("grep", {"pattern": "(?:ab){900}", "path": "sample.txt"}),
            flags=("--read-only", "--tools", "grep"),
        )
        for q, result in zip(patterns, results):
            self.assertFalse(result["isError"], (q, result))
            expected = [n for n, text in enumerate(lines, 1) if re.search(q, text, re.ASCII)]
            numbers = [int(row.split(":", 2)[1]) for row in result["text"].splitlines() if row.startswith("sample.txt:")]
            self.assertEqual(numbers, expected, q)
        for result in results[-2:]:
            self.assertTrue(result["isError"], result)

    def test_path_filters_expand_once_and_anchor_at_search_directory(self):
        paths = ["src/a.ts", "src/B.TS", "src/deep/c.jsx", "pkg/src/d.ts",
                 "test/e.tsx", "src/0.ts", "extra/.hidden.ts", "src/É.ts"]
        for path in paths:
            self.markdown(self.root / path, "marker")
        patterns = [("././src/[a-z].ts", {"src/a.ts", "src/B.TS"}),
                    ("**/src/[!0-9].ts", {"src/a.ts", "src/B.TS", "pkg/src/d.ts", "src/É.ts"}),
                    ("src/**", {p for p in paths if p.startswith("src/")} | {"src/deep"}),
                    ("{test,src}/**/*.{jsx,tsx}", {"test/e.tsx", "src/deep/c.jsx"}),
                    ("*.TS", {"src/B.TS"}), ("?.ts", {p for p in paths if p.endswith((".ts", ".TS")) and ".hidden" not in p}),
                    ("*.ts", {p for p in paths if p.endswith((".ts", ".TS"))}),
                    (str(self.root / "src" / "*.TS"), {"src/B.TS"})]
        if os.name == "nt":
            patterns.append((r".\src\**\*.jsx", {"src/deep/c.jsx"}))
        else:
            self.markdown(self.root / "test" / "bracket[0]", "marker")
            patterns.append((r"test/bracket\[0\]", {"test/bracket[0]"}))
        *results, included, excluded, invalid, huge = self.tool_batch(
            *(("find", {"pattern": q}) for q, _ in patterns),
            ("grep", {"glob": "./{src,test}/**/*.{ts,tsx}", "pattern": "marker"}),
            ("grep", {"glob": "!./src/**", "pattern": "marker"}),
            ("find", {"pattern": "[z-a]"}),
            ("grep", {"glob": "{a,b}" * 7, "pattern": "marker"}),
            flags=("--tools", "grep,find"),
        )
        for (q, expected), result in zip(patterns, results, strict=True):
            self.assertFalse(result["isError"], (q, result))
            found = {x.replace("\\", "/").rstrip("/") for x in result["text"].splitlines()}
            self.assertEqual(found, expected, q)
        def hits(row):
            return {line.split(":1:")[0].replace("\\", "/") for line in row["text"].splitlines() if ":1:" in line}
        self.assertEqual(hits(included), {"src/a.ts", "src/0.ts", "src/É.ts", "test/e.tsx"})
        self.assertNotIn("src/a.ts", hits(excluded))
        self.assertIn("pkg/src/d.ts", hits(excluded))
        self.assertIn("extra/.hidden.ts", hits(excluded))
        self.assertIn("InvalidGlob", invalid["text"])
        self.assertIn("GlobTooComplex", huge["text"])

    def test_regex_context_and_nested_ignore_rules(self):
        src = self.root / "src"
        src.mkdir()
        (self.root / ".gitignore").write_text("*.tmp\nbuild/\n", encoding="utf-8")
        (src / ".gitignore").write_text("*.zig\n!main.zig\n", encoding="utf-8")
        (self.root / "build").mkdir()
        for path in (src / "other.zig", src / "discard.tmp", self.root / "build" / "ignore.zig"):
            path.write_text("pub fn ignored() {}", encoding="utf-8")
        (src / "main.zig").write_text(
            "first\npub fn foo() {}\nmiddle\npub fn bar() {}\nlast\n", encoding="utf-8",
        )
        grep, find, plain, invalid = self.tool_batch(
            ("grep", {"pattern": r"^pub\s+fn\s+\w+\(", "glob": "**/*.zig", "context": 1}),
            ("find", {"pattern": "**/*.zig"}),
            ("grep", {"pattern": "FOO()", "ignoreCase": True, "literal": True, "path": "src/main.zig"}),
            ("grep", {"pattern": "foo", "context": -1}),
            flags=("--tools", "+grep,+find"),
        )
        self.assertEqual(grep["text"].count("middle"), 1)
        self.assertIn(":2:pub fn foo", grep["text"])
        self.assertIn("-5-last", grep["text"])
        self.assertNotIn("ignored", grep["text"])
        self.assertEqual(find["text"].strip().replace("\\", "/"), "src/main.zig")
        self.assertIn("foo()", plain["text"])
        self.assertTrue(invalid["isError"])

    def test_existing_name_variants_are_ordered_and_writes_keep_literal_spelling(self):
        plain = self.root / "10 PM.md"
        narrow = self.root / "10\u202fPM.md"
        literal = self.root / "10\u3000PM.md"
        self.markdown(plain, "ordinary")
        self.markdown(narrow, "narrow")
        first, exact, write, edit, after = self.tool_batch(
            ("read", {"path": literal.name}),
            ("read", {"path": narrow.name}),
            ("write", {"path": literal.name, "content": "literal"}),
            ("edit", {"path": literal.name, "oldText": "literal", "newText": "updated"}),
            ("read", {"path": literal.name}),
        )
        for result in (first, exact, write, edit, after):
            self.assertFalse(result["isError"], result)
        self.assertEqual(first["text"], "ordinary")
        self.assertEqual(exact["text"], "narrow")
        self.assertEqual(after["text"], "updated")
        self.assertEqual(plain.read_bytes(), b"ordinary")
        self.assertEqual(narrow.read_bytes(), b"narrow")
        self.assertEqual(literal.read_bytes(), b"updated")

    def test_screen_capture_nfd_curly_and_reported_edit_spelling(self):
        target = self.root / "Capture d’e\u0301cran.txt"
        self.markdown(target, "macOS name")
        pm = self.root / "10\u202fpM.note"
        self.markdown(pm, "narrow time")
        read, edit, at_home, wrong = self.tool_batch(
            ("read", {"path": "Capture d'écran.txt"}),
            ("edit", {"path": "10\u00a0pM.note", "oldText": "time", "newText": "variant"}),
            ("read", {"path": "~/10 pM.note"}),
            ("read", {"path": "~other/10 pM.note"}),
        )
        self.assertEqual(read["text"], "macOS name")
        self.assertIn(pm.name, edit["text"])
        self.assertEqual(at_home["text"], "narrow variant")
        self.assertTrue(wrong["isError"])
        self.assertEqual(pm.read_bytes(), b"narrow variant")
        self.assertFalse((self.root / "10 pM.note").exists())

    def test_directory_tools_share_the_resolver_and_never_change_literal_cwd(self):
        folder = self.root / "@a b"
        self.markdown(folder / "found.txt", "one match")
        typed = "@a\u2009b"
        listing, found, grep, single = self.tool_batch(
            ("ls", {"path": typed}),
            ("find", {"path": typed, "pattern": "*.txt"}),
            ("grep", {"path": typed, "pattern": "match"}),
            ("grep", {"path": typed + "/found.txt", "pattern": "one"}),
            flags=("--tools", "ls,find,grep"),
        )
        for result in (listing, found, grep, single):
            self.assertFalse(result["isError"], result)
            self.assertIn("found.txt", result["text"])
        self.assertIn("@a b/found.txt", single["text"].replace("\\", "/"))
        literal = self.root / typed
        literal.mkdir()
        self.answers({"expect": {"last_contains": "one match"}, "content": "verified"})
        self.pi("-p", "--no-session", "@found.txt", "check", cwd=literal, ok=False)
        self.markdown(literal / "one file.txt", "one match")
        p = self.pi("-p", "--no-session", "@one\u00a0file.txt", "check", cwd=literal)
        self.assertEqual(p.stdout.strip(), "verified")

    def test_local_file_url_variants_round_trip_and_reject_ambiguous_components(self):
        typed = self.root / "a%#10 am.txt"
        existing = self.root / "a%#10\u202fam.txt"
        self.markdown(existing, "before")
        read, edit, write = self.tool_batch(
            ("read", {"path": typed.as_uri()}),
            ("edit", {"path": typed.as_uri(), "oldText": "before", "newText": "after"}),
            ("write", {"path": typed.as_uri(), "content": "separate"}),
        )
        self.assertEqual(read["text"], "before")
        self.assertIn(existing.as_uri(), edit["text"])
        self.assertFalse(write["isError"])
        self.assertEqual(existing.read_bytes(), b"after")
        self.assertEqual(typed.read_bytes(), b"separate")
        for uri in (typed.as_uri() + "%", typed.as_uri() + "%00", typed.as_uri() + "%2Fescape",
                    typed.as_uri() + "%FF", "file://example.invalid/unreachable"):
            rejected, = self.tool_batch(("write", {"path": uri, "content": "denied"}))
            self.assertTrue(rejected["isError"])
        self.assertEqual(typed.read_bytes(), b"separate")
        self.answers({"expect": {"last_contains": "separate"}, "content": "file url"})
        p = self.pi("-p", "--no-session", "@" + typed.as_uri(), "read")
        self.assertEqual(p.stdout.strip(), "file url")

    def test_existing_directory_and_bad_parent_never_redirect_an_edit(self):
        sibling = self.root / "item name"
        self.markdown(sibling, "protected")
        (self.root / "item\u3000name").mkdir()
        child = self.root / "dir name" / "child"
        self.markdown(child, "protected")
        nested = self.root / "dir name" / "sub" / "child"
        self.markdown(nested, "protected")
        self.markdown(self.root / "dir\u00a0name", "not a directory")
        for raw in ("item\u3000name", "dir\u00a0name/child", "dir\u00a0name/sub/child"):
            result, = self.tool_batch(("edit", {"path": raw, "oldText": "protected", "newText": "bad"}))
            self.assertTrue(result["isError"], result)
        self.assertEqual(sibling.read_bytes(), b"protected")
        self.assertEqual(child.read_bytes(), b"protected")
        self.assertEqual(nested.read_bytes(), b"protected")

    @unittest.skipIf(os.name == "nt", "unprivileged Windows symlink creation is not portable")
    def test_dangling_parent_link_never_redirects_reads_or_edits(self):
        child = self.root / "dir name" / "sub" / "child"
        self.markdown(child, "protected")
        blocked = self.root / "dir\u00a0name"
        blocked.symlink_to("no-such-target", target_is_directory=True)
        name = blocked.name + "/sub/child"
        read, edit = self.tool_batch(
            ("read", {"path": name}),
            ("edit", {"path": name, "oldText": "protected", "newText": "wrong"}),
        )
        self.assertTrue(read["isError"])
        self.assertTrue(edit["isError"])
        self.assertNotIn("protected", read["text"])
        self.assertTrue(blocked.is_symlink())
        self.assertEqual(child.read_bytes(), b"protected")

    @unittest.skipIf(os.name == "nt", "unprivileged Windows symlink creation is not portable")
    def test_dangling_link_stops_variant_search_even_when_an_alternative_exists(self):
        sibling = self.root / "item name"
        self.markdown(sibling, "protected")
        literal = self.root / "item\u00a0name"
        literal.symlink_to("not there")
        read, edit = self.tool_batch(
            ("read", {"path": literal.name}),
            ("edit", {"path": literal.name, "oldText": "protected", "newText": "bad"}),
        )
        self.assertTrue(read["isError"])
        self.assertTrue(edit["isError"])
        self.assertTrue(literal.is_symlink())
        self.assertEqual(sibling.read_bytes(), b"protected")

    @unittest.skipUnless(os.name == "nt", "Windows drive aliases")
    def test_windows_drive_aliases_resolve_attachments_in_the_same_fixture(self):
        original = self.root / "drive alias.txt"
        self.markdown(original, "resolved")
        suffix = original.as_posix().replace(":", "", 1)
        for prefix in ("/", "/mnt/", "/cygdrive/"):
            self.answers({"expect": {"last_contains": "resolved"}, "content": "ok"})
            result = self.pi("-p", "--no-session", "@" + prefix + suffix, "check")
            self.assertEqual(result.stdout.strip(), "ok")

    def test_leading_at_is_literal_in_file_tools_not_an_attachment(self):
        path = self.root / "@types" / "global.d.ts"
        self.markdown(path, "target")
        read, edit, save = self.tool_batch(
            ("read", {"path": "@types/global.d.ts"}),
            ("edit", {"path": "@types/global.d.ts", "oldText": "target", "newText": "updated"}),
            ("write", {"path": "@types/new.d.ts", "content": "new"}),
        )
        self.assertIn("target", read["text"])
        self.assertFalse(edit["isError"])
        self.assertFalse(save["isError"])
        self.assertEqual(path.read_text(encoding="utf-8"), "updated")
        self.assertEqual((path.parent / "new.d.ts").read_text(encoding="utf-8"), "new")
        self.assertFalse((self.root / "types").exists())

    def test_native_edit_preview_is_bounded_and_never_replayed_as_provider_output(self):
        path = self.root / "partial.txt"
        old = b"\xef\xbb\xbfuntouched\r\nkeep\nold\nprivate\r\nlast\n"
        path.write_bytes(old)
        edits = [{"oldText": "last", "newText": "done"}, {"oldText": "old", "newText": "new\nline"}]
        self.answers({"tool_calls": [{"name": "edit", "id": "e1", "arguments": {
            "path": path.name, "edits": edits}}]}, "ok")
        rows = self.rpc({"type": "prompt", "message": "change"}, {"type": "get_messages"},
                        flags=("--tools", "edit", "--session", "preview.jsonl"))
        tool, = [f for f in rows if f["type"] == "tool_execution_end"]
        details = tool["result"]["details"]
        self.assertEqual(details, {"diff": "-3 old\n+3 new\n+4 line\n-5 last\n+6 done\n",
                                  "firstChangedLine": 3, "truncated": False})
        self.assertEqual(path.read_bytes(), b"\xef\xbb\xbfuntouched\r\nkeep\nnew\nline\nprivate\r\ndone\n")
        self.assertNotIn("private", json.dumps(rows))
        result, = [m for m in rows[-1]["data"]["messages"] if m["role"] == "toolResult"]
        self.assertNotIn("details", result)
        self.assertNotIn("+3 new", json.dumps(result))
        self.assertNotIn("firstChangedLine", (self.root / "preview.jsonl").read_text(encoding="utf-8"))

        path.write_bytes(old)
        compact, = self.tool_batch(("edit", {"path": path.name, "edits": edits}))
        self.assertEqual(compact["diff"], details["diff"])
        path.write_bytes(old)
        rejected, = self.tool_batch(("edit", {"path": path.name, "oldText": "old", "newText": "no\x00bytes"}))
        self.assertTrue(rejected["isError"])
        self.assertNotIn("diff", rejected)
        self.assertEqual(path.read_bytes(), old)

    def test_edit_uses_local_line_endings_and_preserves_standalone_breaks(self):
        path = self.root / "mixed.md"
        for before, old, new, expected in (
            (b"a\rb\nc", "b", "", b"a\r\n\nc"),
            (b"a\rb\nc", "b", "\nB", b"a\r\n\nB\nc"),
            (b"a\rb\rc", "a\nb", "x\ny", b"x\ry\rc"),
            (b"a\nb\r\nc", "b\n", "B\nC\n", b"a\nB\r\nC\r\nc"),
            (b"a\r\nb\nc", "b\n", "B\nC\n", b"a\r\nB\nC\nc"),
        ):
            path.write_bytes(before)
            result, = self.tool_batch(("edit", {"path": path.name, "oldText": old, "newText": new}))
            self.assertFalse(result["isError"], result)
            self.assertEqual(path.read_bytes(), expected)

    def test_pinned_pi_edit_examples_and_failure_classes(self):
        # The excerpt is data, not tool instructions. Use only fresh paths
        # selected here, one local edit grant, and the isolated mock transport.
        fixture = json.loads((ROOT / "tests" / "edit-cases.json").read_text(encoding="utf-8"))
        cases = fixture["cases"]
        self.assertEqual(len(cases), 26)
        for fuzzy in (False, True):
            selected = [row for row in cases if row["fuzzy"] is fuzzy]
            paths = [self.root / f"example-{i}.txt" for i in range(len(selected))]
            for row, path in zip(selected, paths):
                path.write_bytes(row["source"].encode("utf-8"))
            flags = ("--tools", "edit") + (("--fuzzy-edits",) if fuzzy else ())
            results = self.tool_batch(*(
                ("edit", {"path": path.name, "edits": row["edits"]})
                for row, path in zip(selected, paths)
            ), flags=flags)
            self.assertEqual(len(results), len(selected))
            for row, path, result in zip(selected, paths, results):
                with self.subTest(pi_line=row["line"]):
                    if "error" in row:
                        self.assertTrue(result["isError"])
                        self.assertIn(row["error"], result["text"])
                        self.assertEqual(path.read_bytes(), row["source"].encode("utf-8"))
                    else:
                        self.assertFalse(result["isError"], result)
                        if "equal" in row:
                            self.assertEqual(path.read_bytes(), row["equal"].encode("utf-8"))
                        elif "contains" in row:
                            self.assertIn(row["contains"].encode("utf-8"), path.read_bytes())
                        else:
                            self.assertTrue(row["successOnly"])
                            self.assertIn("Edited", result["text"])

    def test_compatibility_edits_are_a_host_opt_in_not_a_model_parameter(self):
        path = self.root / "unicode.txt"
        original = "“ﬁeld” … Cafe\u0301\u2009–\u00a0code   \r\nkeep\n".encode("utf-8")
        path.write_bytes(original)
        change = {"path": path.name, "edits": [
            {"oldText": "field", "newText": "entry"},
            {"oldText": "Café - code", "newText": "SDK"},
        ]}
        for payload, flags in [(change, ()), ({**change, "fuzzy": True}, ()),
                               (change, ("--fuzzy-edits", "--read-only")),
                               (change, ("--fuzzy-edits", "--no-tools"))]:
            rejected, = self.tool_batch(("edit", payload), flags=flags)
            self.assertTrue(rejected["isError"])
            self.assertEqual(path.read_bytes(), original)
        allowed, = self.tool_batch(("edit", change), flags=("--fuzzy-edits",))
        self.assertFalse(allowed["isError"], allowed)
        self.assertIn("compatible matching enabled", allowed["text"])
        self.assertEqual(path.read_bytes(), "“entry” … SDK   \r\nkeep\n".encode("utf-8"))
        self.assertNotIn("keep", allowed["diff"])

    def test_fuzzy_edit_refuses_partial_expansion_ambiguity_and_oversized_files(self):
        path = self.root / "unicode.txt"
        for source, old, reason in (
            ("ﬁ", "f", "PartialNormalizationMatch"),
            ("ﬁ", "i", "PartialNormalizationMatch"),
            ("q\u0301\u0323", "q\u0323", "PartialNormalizationMatch"),
            ("two\u00a0words / two words", "two words", "OldTextNotUnique"),
            ("lower", "LOWER", "OldTextNotFound"),
            ("a" * (1024 * 1024) + "missing", "missing", "FuzzyEditTooLarge"),
        ):
            path.write_bytes(source.encode("utf-8"))
            result, = self.tool_batch(("edit", {"path": path.name, "oldText": old, "newText": "x"}),
                                      flags=("--fuzzy-edits",))
            self.assertTrue(result["isError"], result)
            self.assertIn(reason, result["text"])
            self.assertEqual(path.read_bytes(), source.encode("utf-8"))
            self.assertNotIn("diff", result)

    def test_fuzzy_multiline_edit_matches_trailing_spaces_and_retains_other_bytes(self):
        path = self.root / "style.txt"
        path.write_bytes(b"\xef\xbb\xbfa\r\nfoo   \r\nb\n")
        result, = self.tool_batch(("edit", {"path": path.name, "oldText": "foo\n", "newText": "FOO\n"}),
                                  flags=("--fuzzy-edits",))
        self.assertFalse(result["isError"], result)
        self.assertEqual(path.read_bytes(), b"\xef\xbb\xbfa\r\nFOO\r\nb\n")

    def test_read_notices_offsets_and_cap_details_from_pinned_pi_examples(self):
        # Selected text-only cases, tools.test.ts:91-210 at b008d46. No
        # upstream modules are loaded, and these are all temporary files.
        path = self.root / "lines.txt"
        def read(**kw):
            result, = self.tool_batch(("read", dict(path=path.name, **kw)), flags=("--tools", "read"))
            return result
        path.write_bytes(b"Hello, world!\nLine 2\nLine 3")
        small = read()
        self.assertEqual(small["text"], "Hello, world!\nLine 2\nLine 3")
        self.assertNotIn("truncation", small)
        beyond = read(offset=100)
        self.assertTrue(beyond["isError"])
        self.assertIn("Offset 100 is beyond end of file (3 lines total)", beyond["text"])
        strings = [f"Line {i}" for i in range(1, 2501)]
        path.write_bytes("\n".join(strings[:100]).encode())
        self.assertEqual(read(offset=51)["text"], "\n".join(strings[50:100]))
        page = read(limit=10)
        self.assertEqual(page["text"], "\n".join(strings[:10]) +
                         "\n\n[90 more lines in file. Use offset=11 to continue.]")
        self.assertNotIn("truncation", page)
        self.assertEqual(read(offset=41, limit=20)["text"], "\n".join(strings[40:60]) +
                         "\n\n[40 more lines in file. Use offset=61 to continue.]")
        path.write_bytes("\n".join(strings).encode())
        capped = read()
        span = "\n".join(strings[:2000])
        self.assertEqual(capped["text"], span + "\n\n[Showing lines 1-2000 of 2500. Use offset=2001 to continue.]")
        self.assertEqual(capped["truncation"], {
            "truncated": True, "truncatedBy": "lines", "outputLines": 2000, "totalLines": 2500,
            "outputBytes": len(span.encode()), "totalBytes": path.stat().st_size, "maxLines": 2000,
            "maxBytes": 51200, "lastLinePartial": False, "firstLineExceedsLimit": False})
        page = read(offset=3, limit=2100)
        self.assertEqual(page["truncation"]["totalLines"], 2100)
        self.assertEqual(page["truncation"]["totalBytes"], len("\n".join(strings[2:2102])))
        self.assertIn("Showing lines 3-2002 of 2500. Use offset=2003", page["text"])
        # A user limit alone is not a hard-cap event.
        self.assertNotIn("truncation", read(limit=2000))
        path.write_bytes("\n".join(f"{row}: " + "x" * 200 for row in strings[:500]).encode())
        page = read()
        cut = page["truncation"]
        self.assertEqual(cut["truncatedBy"], "bytes")
        self.assertEqual(cut["totalLines"], 500)
        self.assertEqual(cut["totalBytes"], path.stat().st_size)
        n = cut["outputLines"]
        original = path.read_bytes().split(b"\n")
        self.assertEqual(cut["outputBytes"], len(b"\n".join(original[:n])))
        self.assertLessEqual(cut["outputBytes"], 51200)
        self.assertGreater(len(b"\n".join(original[:n+1])), 51200)
        self.assertEqual(page["text"], b"\n".join(original[:n]).decode() +
                         f"\n\n[Showing lines 1-{n} of 500 (50.0KB limit). Use offset={n+1} to continue.]")

    def test_read_chunk_boundaries_crlf_final_empty_line_and_tiny_window(self):
        path = self.root / "text"
        def read(**kw):
            result, = self.tool_batch(("read", dict(path=path.name, **kw)))
            return result
        for content in (b"", b"ok\n", b"\n", b"abc\rdef\r", b"x\n" * 2000, b"x" * 16383 + b"\r\n" + b"z" * 25,
                        b"x" * 16382 + "🟡 text\n".encode(), b"z" * 51200):
            path.write_bytes(content)
            result = read()
            self.assertEqual(result["text"], content.decode().replace("\r\n", "\n"))
            self.assertNotIn("truncation", result)
        path.write_bytes(b"\xef\xbb\xbf" + b"x" * 51200 + b"\r\nz")
        result = read()
        self.assertEqual(result["truncation"]["totalBytes"], 51202)
        self.assertEqual(result["truncation"]["outputLines"], 1)
        self.assertTrue(result["text"].startswith("x" * 51200 + "\n\n"))
        path.write_bytes(b"x" * 51201 + b"\r\nok\r\n")
        self.assertIn("LineExceeds50KiB", read()["text"])
        self.assertEqual(read(offset=2)["text"], "ok\n")
        self.assertEqual(read(offset=3)["text"], "")
        self.assertTrue(read(offset=4)["isError"])
        self.assertTrue(read(limit=0)["isError"])
        path.write_bytes(b"\x00\nreadable\n\xff")
        self.assertTrue(read()["isError"])
        self.assertEqual(read(offset=2, limit=1)["text"], "readable\n\n[1 more lines in file. Use offset=3 to continue.]")

    def test_read_ranges_match_independent_split_and_slice(self):
        import random
        rng = random.Random(316)
        choices = ["", "n", " λ ", "ß", "😊", "⇥\t", "文件", "a" * 64]
        for _ in range(12):
            calls = []
            expected = []
            for index in range(12):
                count = rng.randint(1, 47)
                lines = [rng.choice(choices) for _ in range(count)]
                raw = "".join(text + (rng.choice(["\n", "\r\n"]) if j != count - 1 else "")
                              for j, text in enumerate(lines))
                path = self.root / f"window-{index}"
                path.write_bytes((b"\xef\xbb\xbf" if rng.getrandbits(1) else b"") + raw.encode("utf-8"))
                offset = rng.randrange(count)
                limit = rng.randint(1, count + 1)
                calls.append(("read", dict(path=path.name, offset=offset + 1, limit=limit)))
                value = "\n".join(lines[offset:offset + limit])
                remaining = count - offset - limit
                if remaining > 0:
                    value += f"\n\n[{remaining} more lines in file. Use offset={offset+limit+1} to continue.]"
                expected.append(value)
            answers = self.tool_batch(*calls, flags=("--tools", "read"))
            self.assertEqual([row["text"] for row in answers], expected)
            self.assertTrue(all(not row["isError"] and "truncation" not in row for row in answers))

    def test_very_large_read_stops_at_window_without_guessing_totals(self):
        path = self.root / "unscanned-tail"
        with path.open("wb") as f:
            f.write(b"x\n" * 2010)
            f.truncate(8 * 1024 * 1024 + 1)
        result, = self.tool_batch(("read", {"path": path.name}))
        self.assertFalse(result["isError"])
        self.assertEqual(result["truncation"]["outputLines"], 2000)
        self.assertIsNone(result["truncation"].get("totalLines"))
        self.assertIsNone(result["truncation"].get("totalBytes"))
        self.assertIn("Continue with offset=2001", result["text"])

    def test_successful_rpc_text_reads_have_structured_output_only_on_the_tool_event(self):
        # Pi tools.test.ts:92 and 298 at b008d46. A .png suffix alone does
        # not make text an image. Do not expose errors as successful output.
        fixtures = {"test.txt": "Hello, world!\nLine 2\nLine 3",
                    "not-an-image.png": "definitely not a png", "empty": ""}
        for name, text in fixtures.items():
            (self.root / name).write_bytes(text.encode())
        calls = [{"name": "read", "id": str(i), "arguments": {"path": name}}
                 for i, name in enumerate([*fixtures, "missing"])]
        calls.append({"name": "read", "id": "range", "arguments": {"path": "test.txt", "limit": 1}})
        self.answers({"tool_calls": calls}, "ok")
        rows = self.rpc({"type": "prompt", "message": "read"}, {"type": "get_messages"},
                        flags=("--tools", "read", "--session", "read-text.jsonl"))
        tools = [row for row in rows if row["type"] == "tool_execution_end"]
        self.assertEqual(len(tools), len(calls))
        for tool, text in zip(tools, fixtures.values()):
            self.assertFalse(tool["isError"])
            self.assertEqual(tool["result"]["content"], [{"type": "text", "text": text}])
            self.assertEqual(tool["result"]["structuredContent"], text)
            self.assertNotIn("details", tool["result"])
        self.assertTrue(tools[3]["isError"])
        self.assertIn("ENOENT", tools[3]["result"]["content"][0]["text"])
        self.assertNotIn("structuredContent", tools[3]["result"])
        self.assertEqual(tools[4]["result"]["structuredContent"],
                         "Hello, world!\n\n[2 more lines in file. Use offset=2 to continue.]")
        for row in rows:
            if row["type"] != "tool_execution_end":
                self.assertNotIn("structuredContent", json.dumps(row))
        self.assertNotIn("structuredContent", (self.root / "read-text.jsonl").read_text(encoding="utf-8"))

    def test_read_hard_cap_is_a_display_detail_not_a_replayed_payload(self):
        path = self.root / "many"
        path.write_bytes(b"hello\n" * 2001 + b"private-tail")
        self.answers({"tool_calls": [{"name": "read", "id": "r1", "arguments": {
            "path": path.name}}]}, "ok")
        rows = self.rpc({"type": "prompt", "message": "read"}, {"type": "get_messages"},
                        flags=("--tools", "read", "--session", "read-window.jsonl"))
        tool, = [f for f in rows if f["type"] == "tool_execution_end"]
        truncation = tool["result"]["details"]["truncation"]
        self.assertEqual(tool["result"]["structuredContent"], tool["result"]["content"][0]["text"])
        self.assertEqual(truncation["totalLines"], 2002)
        self.assertEqual(truncation["outputLines"], 2000)
        self.assertEqual(truncation["truncatedBy"], "lines")
        self.assertNotIn("content", truncation)
        self.assertNotIn("private-tail", json.dumps(rows))
        self.assertNotIn("truncatedBy", json.dumps(rows[-1]))
        self.assertNotIn("truncatedBy", (self.root / "read-window.jsonl").read_text(encoding="utf-8"))

    def test_edit_batch_is_atomic_and_read_window_is_one_indexed(self):
        path = self.root / "f.txt"
        original = b"\xef\xbb\xbfalpha\r\nbeta\r\ngamma\r\n"
        path.write_bytes(original)
        fail, = self.tool_batch(("edit", {"path": "f.txt", "edits": [
            {"oldText": "alpha", "newText": "wrong"},
            {"oldText": "bet", "newText": "bad"},
            {"oldText": "eta", "newText": "bad"},
        ]}))
        self.assertTrue(fail["isError"])
        self.assertIn("OverlappingEdits", fail["text"])
        self.assertEqual(path.read_bytes(), original)
        edit, read, invalid = self.tool_batch(
            ("edit", {"path": "f.txt", "edits": [
                {"oldText": "gamma", "newText": "beta"},
                {"oldText": "beta", "newText": "one\ntwo"},
            ]}),
            ("read", {"path": "f.txt", "offset": 2, "limit": 2}),
            ("read", {"path": "f.txt", "offset": 0}),
        )
        self.assertFalse(edit["isError"])
        self.assertEqual(path.read_bytes(), b"\xef\xbb\xbfalpha\r\none\r\ntwo\r\nbeta\r\n")
        self.assertTrue(read["text"].startswith("one\ntwo"))
        self.assertIn("offset=4", read["text"])
        self.assertTrue(invalid["isError"])

    def test_read_only_and_wildcard_deny_win_over_allowlist(self):
        write, edit, shell, grep, read = self.tool_batch(
            ("write", {"path": "new.txt", "content": "no"}),
            ("edit", {"path": "new.txt", "oldText": "a", "newText": "b"}),
            ("bash", {"command": "echo hello"}),
            ("grep", {"pattern": "query"}),
            ("read", {"path": "missing.txt"}),
            flags=("--read-only", "--tools", "*", "--exclude-tools", "gr*"),
        )
        self.assertFalse((self.root / "new.txt").exists())
        for disabled in (write, edit, shell, grep):
            self.assertTrue(disabled["isError"])
            self.assertIn("tool disabled", disabled["text"])
        self.assertNotIn("disabled", read["text"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
