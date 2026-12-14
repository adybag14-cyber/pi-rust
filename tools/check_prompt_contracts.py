"""Compare the native fixtures with literal assertions in Pi's prompt tests.

No dependency installs, TypeScript execution or environment interpolation.
Only the hash-pinned source and inert literal arguments are accepted. Dynamic
tests and references to local variables are deliberately not evaluated.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re

REVISION = "b008d46c1c1fd04c06ba26689613cc7a0b1c58ca"
SOURCE = "packages/coding-agent/test/prompt-templates.test.ts"
DIGEST = "b3600e2d17f3c27fc2e07ff1eaf2c8b00c95ae214cce2071cc90d1083cebf12a"
TARGET = Path(__file__).resolve().parent.parent / "src" / "coding_agent" / "prompt_cases.json"

STRING = r"""(?:"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\\n]|\\.)*`)"""
ARRAY = rf"\[\s*(?:{STRING}(?:,\s*{STRING})*,?\s*)?\]"
SUB = re.compile(rf"expect\(substituteArgs\(({STRING}), ({ARRAY})\)\)\.toBe\(\s*({STRING}),?\s*\);")
PARSE = re.compile(rf"expect\(parseCommandArgs\(({STRING})\)\)\.toEqual\(({ARRAY})\);")


def literal(value):
    if value.startswith('"'):
        return json.loads(value)
    if value.startswith("`") and re.search(r"(?<!\\)\$\{", value):
        raise ValueError("template interpolation is not data")
    escapes = {"n": "\n", "r": "\r", "t": "\t", "'": "'", '"': '"', "\\": "\\", "$": "$"}
    return re.sub(r"\\(.)", lambda match: escapes[match[1]], value[1:-1])


def array(value):
    return [literal(match[0]) for match in re.finditer(STRING, value)]


def generate(checkout):
    source = (checkout / SOURCE).read_text(encoding="utf-8")
    if hashlib.sha256(source.encode("utf-8")).hexdigest() != DIGEST:
        raise SystemExit("review the changed Pi prompt source before repinning")
    def line(match):
        return 1 + source.count("\n", 0, match.start())

    subs = [{"line": line(m), "template": literal(m[1]), "args": array(m[2]),
             "output": literal(m[3])} for m in SUB.finditer(source)]
    parsed = [{"line": line(m), "input": literal(m[1]), "args": array(m[2])}
              for m in PARSE.finditer(source)]
    print(f"Compared {len(subs)} substitutions and {len(parsed)} argument lists")
    if (len(subs), len(parsed)) != (80, 29):
        raise SystemExit("unexpected number of direct literal cases")
    return {"reference": f"https://github.com/earendil-works/pi/blob/{REVISION}/{SOURCE}",
            "license": "LICENSES/pi.txt", "sha256LF": DIGEST, "substitute": subs, "parse": parsed}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    # A single line per assertion keeps source reviews small.
    lines = ["{"]
    for key, value in generate(args.checkout).items():
        prefix = "  " + json.dumps(key) + ": "
        if isinstance(value, list):
            lines.append(prefix + "[")
            lines.append(",\n".join("    " + json.dumps(row, ensure_ascii=False) for row in value))
            lines.append("  ],")
        else:
            lines.append(prefix + json.dumps(value) + ",")
    lines[-1] = lines[-1].removesuffix(",")
    body = "\n".join(lines + ["}", ""])
    if args.write:
        TARGET.write_text(body, encoding="utf-8", newline="\n")
    elif TARGET.read_text(encoding="utf-8") != body:
        raise SystemExit("unexpected change to prompt fixtures")


if __name__ == "__main__":
    main()
