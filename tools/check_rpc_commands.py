"""Compare the offline RPC exercise against Pi's public RpcCommand names.

Pass the root of a separate upstream checkout. No network, installs, generated
code or execution of the TypeScript source. This checks names, not schema or
semantic equivalence; the executable tests own the behavior checks.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path)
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
    print(f"{len(saved)} RpcCommand names match. rpc-types.ts (LF): {digest}")


if __name__ == "__main__":
    main()
