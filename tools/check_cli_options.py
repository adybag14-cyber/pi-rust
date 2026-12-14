"""Audit Pi's literal named CLI switches against the executable parser cases.

Give a separately obtained source checkout. No TypeScript execution, HTTP
requests or option values from upstream are used to run the native binary.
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
    pin = json.loads((root / "tests" / "cli-options.json").read_text(encoding="utf-8"))
    path = args.checkout / "packages" / "coding-agent" / "src" / "cli" / "args.ts"
    source = path.read_text(encoding="utf-8")
    digest = hashlib.sha256(source.encode("utf-8")).hexdigest()
    body = source[source.index("export function parseArgs"):]
    upstream = re.findall(r'\barg\s*===\s*"(-{1,2}[a-z][a-z-]*)"', body)
    names = list(pin["accepted"]) + pin["rejected"]
    for switches in (upstream, names):
        if not switches or len(set(switches)) != len(switches):
            raise SystemExit("Empty or repeated switches, review the parser and pin")
    if set(upstream) != set(names):
        raise SystemExit(f"Only upstream: {sorted(set(upstream) - set(names))}; "
                         f"only fixture: {sorted(set(names) - set(upstream))}")
    if pin["sha256LF"] != digest:
        raise SystemExit("Names match, but the source changed. Review semantics before repinning.")
    print(f"{len(names)} spellings: {len(pin['accepted'])} accepted + {len(pin['rejected'])} "
          f"deliberately unsupported in fixture. args.ts (LF): {digest}")


if __name__ == "__main__":
    main()
