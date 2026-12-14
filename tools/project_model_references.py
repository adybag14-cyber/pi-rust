"""Rebuild the 38 inert model-reference cases reviewed from earendil-works/pi.

Pin: b008d46c1c1fd04c06ba26689613cc7a0b1c58ca, packages/coding-agent.
See LICENSES/pi.txt. No subprocess, network, npm import or TypeScript execution.
The other pins record the matching list, selector and thinking-level semantics;
only the referenceCatalog and referenceCases tables are projected.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re

TARGET = Path(__file__).resolve().parents[1] / "src/coding_agent/model_reference_cases.json"
PINS = {
    "coding-agent/src/core/model-resolver.ts": "a5d540932a79218bf8d958ea635e3d978d7debbb97a81caa61aa5659092bc89a",
    "coding-agent/test/model-resolver.test.ts": "90a5725c670a370e9c77c151a18259398820155ccf17e4a2ecbdc0e4a3ee8e03",
    "coding-agent/src/modes/interactive/model-search.ts": "11a8ecb91f99a9138f5a94d400149154fc978bc07d7f32a53461b137efbc71c8",
    "coding-agent/test/model-search.test.ts": "1a2a86f52ceabd6353ddc97651ca926e2540e6fce3a66ce2b0935122560fefbc",
    "coding-agent/src/cli/list-models.ts": "c3f20cb2bfeb25de8e9bc66e80a999cd6ddbafdadc8abffe9c7268bdc1d41b3d",
    "coding-agent/src/cli/args.ts": "9675e9b4a3d6ebdeceb3707ad814c8007f55505f0d14d623a71614e2f983df70",
    "tui/src/fuzzy.ts": "0bd2b29072e5824ce6e6f350dbffb7781ddbc636e6ef26041cf59bb32134ceb2",
    "tui/test/fuzzy.test.ts": "45ba592277fd15504c446fde14f98c1b8c8b5fcda6aa9e1818780c5d61952ea4",
}


def verified(root):
    fixtures = None
    for name, expected in PINS.items():
        path = root / "packages" / name
        if path.stat().st_size > 128 * 1024:
            raise ValueError(f"unexpected size: {name}")
        text = path.read_text(encoding="utf8")
        if hashlib.sha256(text.encode("utf8")).hexdigest() != expected:
            raise ValueError(f"source pin changed: {name}")
        if name == "coding-agent/test/model-resolver.test.ts":
            fixtures = text
    return fixtures


def interior(text, marker):
    body = text.split(marker, 1)[1].split("\n];", 1)[0]
    return "\n".join(s for s in body.splitlines() if not s.strip().startswith("//"))


def literals(fragment):
    # This small grammar handles the two reviewed data tables only.
    # No property access, function calls, interpolation or other operators.
    pattern = re.compile(r"""(?:"(?:[^"\\]|\\.)*"|'[^'\\]*'|[a-zA-Z]+|\d+|[][{}:,]|\s+)""")
    tokens = []
    at = 0
    while at < len(fragment):
        match = pattern.match(fragment, at)
        if not match:
            raise ValueError("unexpected token")
        at = match.end()
        token = match.group()
        if token.isspace():
            continue
        if token in ("}", "]") and tokens and tokens[-1] == ",":
            tokens.pop()
        if token.startswith("'"):
            token = json.dumps(token[1:-1])
        elif token.isalpha() and token not in ("true", "false"):
            if not fragment[at:].lstrip().startswith(":"):
                raise ValueError("unexpected identifier")
            token = json.dumps(token)
        tokens.append(token)
    return json.loads("".join(tokens))


def project(text):
    catalog = []
    raw = interior(text, "const referenceCatalog = [")
    for row in raw.splitlines():
        if not row.strip():
            continue
        match = re.fullmatch(r"\s*referenceModel\((.+)\),\s*", row)
        if not match:
            raise ValueError("unexpected model declaration")
        provider, identifier, *ranks = literals("[" + match[1] + "]")
        catalog.append(dict(provider=provider, id=identifier, name=identifier, rank=ranks[0] if ranks else 0))

    raw = interior(text, "const referenceCases: ReferenceCase[] = [")
    rows = []
    for case in literals("[" + raw + "]"):
        request = dict(text=case["text"])
        for source, key in [("thinkingSuffix", "thinking_suffix"), ("fuzzy", "fuzzy"),
                            ("provider", "provider"), ("usable", "preferred_providers")]:
            if source in case:
                request[key] = case[source]
        expected = case["expected"]
        if expected == "not-found":
            expected = {"not_found": True}
        rows.append({"request": request, "expected": expected})
    if (len(catalog), len(rows)) != (22, 38):
        raise ValueError("projection size changed")
    return json.dumps({"catalog": catalog, "cases": rows}, indent=2, ensure_ascii=False) + "\n"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pi", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    result = project(verified(args.pi))
    if args.check:
        if result != TARGET.read_text(encoding="utf8"):
            raise SystemExit("pinned reference data changed")
    else:
        TARGET.write_text(result, encoding="utf8", newline="\n")
    print(f"{len(PINS)} LF source pins; 22 descriptors and 38 reference cases")
