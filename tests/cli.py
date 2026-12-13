"""Black-box, network-free checks. Build with Zig 0.16 first, then python tests/cli.py."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PI = ROOT / "zig-out" / "bin" / ("pi.exe" if os.name == "nt" else "pi")


class Cli(unittest.TestCase):
    def setUp(self):
        sandbox = tempfile.TemporaryDirectory()
        self.addCleanup(sandbox.cleanup)
        self.root = Path(sandbox.name)
        self.store = self.root / "sessions"
        self.agent = self.root / "agent"
        # No developer credentials, global Pi state, or real provider endpoints.
        inherit = ("SYSTEMROOT", "WINDIR", "PATH", "PATHEXT", "COMSPEC", "LANG")
        self.env = {k: v for k, v in os.environ.items() if k.upper() in inherit}
        self.env.update(
            HOME=sandbox.name,
            USERPROFILE=sandbox.name,
            TMP=sandbox.name,
            TEMP=sandbox.name,
            TMPDIR=sandbox.name,
            PI_AGENT_DIR=str(self.agent),
            PI_SESSION_DIR=str(self.store),
        )
        self.script = self.root / "answers.json"
        self.answers("hello", "second", "third", "fourth")

    def answers(self, *answers):
        items = [{"content": x} if isinstance(x, str) else x for x in answers]
        self.script.write_text(json.dumps(items), encoding="utf-8")

    def pi(self, *args, stdin="", ok=True, mock=True):
        flags = ["--offline", "--mock-script", str(self.script)] if mock else []
        p = subprocess.run(
            [PI, *flags, *args], cwd=self.root, env=self.env,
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

    def test_tree_new_resume_and_clone(self):
        self.pi("--session", "source.jsonl", stdin=(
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
        self.pi("--no-session", stdin="first\n/clone\n/fork\nsecond\n/new\nthird\n/quit\n")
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
            self.assertGreater(rows[-3]["timestamp"], 0)
            self.assertTrue(rows[-2]["isError"])
            self.assertEqual(rows[-2]["toolName"], "write")

    def test_exhausted_mock_provider_is_not_a_successful_completion(self):
        self.answers()
        self.pi("--no-session", "-p", "hello", ok=False)


    def rpc(self, *requests, flags=()):
        stream = "\n".join(x if isinstance(x, str) else json.dumps(x) for x in requests)
        p = self.pi("--mode", "rpc", *flags, stdin=stream + "\n")
        return [json.loads(line) for line in p.stdout.splitlines()]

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


if __name__ == "__main__":
    unittest.main(verbosity=2)
