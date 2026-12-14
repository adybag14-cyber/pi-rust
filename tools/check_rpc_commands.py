"""Compare the offline RPC exercise with Pi's hash-pinned JSONL contract.

Parse only this reviewed declaration layout, not arbitrary TypeScript. No
network, package installs, or execution of checked-out code. Model, session,
and other imported interface bodies are not inspected. The offline executable
test checks real request/response pairs against this projection.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re


def fields(block):
    """Split the pinned interface at top-level semicolons only."""
    block = block.strip()
    if not (block.startswith("{") and block.endswith("}")):
        raise ValueError("expected an object declaration")
    text = block[1:-1].strip() + ";"
    depth = start = 0
    result = {}
    for i, ch in enumerate(text):
        if ch in "{<":
            depth += 1
        elif ch in "}>":
            depth -= 1
            if depth < 0:
                raise ValueError("unbalanced field type")
        elif ch == ";" and depth == 0:
            decl = " ".join(text[start:i].split())
            start = i + 1
            if decl:
                key, _, value = decl.partition(": ")
                if not re.fullmatch(r"\w+\??", key) or not value or key in result:
                    raise ValueError(f"unrecognized or duplicate field {key!r}")
                result[key] = value
    if depth or start != len(text):
        raise ValueError("unfinished field type")
    return result


def arms(section, key):
    body = re.sub(r"//[^\n]*", "", section)
    prefix, *variants = re.split(r"\|\s*(?=\{\s*id\?:)", body)
    if prefix.strip() or not variants:
        raise ValueError("union layout changed")
    result = {}
    for part in variants:
        row = fields(part.strip().removesuffix(";"))
        name = json.loads(row.pop(key))
        if not re.fullmatch(r"[a-z_]+", name) or name in result or row.pop("id?") != "string":
            raise ValueError("unexpected command name or ID type")
        result[name] = row
    return result


def projection(data):
    requests = arms(data.split("export type RpcCommand =", 1)[1].split("// RPC Slash Command", 1)[0], "type")
    successes = arms(data.split("export type RpcResponse =", 1)[1].split("// Error response", 1)[0], "command")
    state = fields(data.split("export interface RpcSessionState ", 1)[1].split("\n}", 1)[0] + "}")
    if requests.keys() != successes.keys():
        raise ValueError("successful responses do not cover the same commands")
    result = {}
    for command, request in requests.items():
        row = successes[command]
        payload = row.pop("data", None)
        if row != {"type": '"response"', "success": "true"}:
            raise ValueError(f"{command}: envelope changed")
        contract = {"request": request}
        if payload is not None:
            if payload.endswith(" | null"):
                contract["nullable"] = True
                payload = payload.removesuffix(" | null")
            if payload == "RpcSessionState":
                contract["data"] = state
            elif payload.startswith("{"):
                contract["data"] = fields(payload)
            else:
                # Imported declarations are objects. Do not claim their
                # complete shape merely from an import.
                if payload not in {"Model<any>", "CompactionResult", "BashResult", "SessionStats"}:
                    raise ValueError(f"unchecked payload type {payload!r}")
                contract["data"] = payload
        result[command] = contract
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path)
    parser.add_argument("--write-shapes", action="store_true",
                        help="regenerate only after confirming the reviewed source hash")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    pin = json.loads((root / "tests" / "rpc-commands.json").read_text(encoding="utf-8"))
    path = args.checkout / "packages" / "coding-agent" / "src" / "modes" / "rpc" / "rpc-types.ts"
    data = path.read_text(encoding="utf-8")  # Normalize CRLF in Windows checkouts
    digest = hashlib.sha256(data.encode("utf-8")).hexdigest()
    start = data.index("export type RpcCommand =")
    stop = data.index("// RPC Slash Command", start)
    names = re.findall(r'\btype:\s*"([a-z_]+)"', data[start:stop])
    saved = pin["commands"]
    if not names or len(names) != len(set(names)):
        raise SystemExit("Unrecognized command union")
    if set(saved) != set(names):
        raise SystemExit(f"Only upstream: {sorted(set(names) - set(saved))}; "
                         f"only fixture: {sorted(set(saved) - set(names))}")
    if pin["sha256LF"] != digest or names != saved:
        raise SystemExit("Names match, but the source changed. Review types and update the pin.")
    wire = projection(data)
    if args.write_shapes:
        pin["wire"] = wire
        output = root / "tests" / "rpc-commands.json"
        output.write_text(json.dumps(pin, indent=2) + "\n", encoding="utf-8", newline="\n")
    if pin.get("wire") != wire:
        raise SystemExit("RPC field projection differs. Review both the fixture and the reviewed source.")
    print(f"{len(wire)} request and success declarations match. rpc-types.ts (LF): {digest}")


if __name__ == "__main__":
    main()
