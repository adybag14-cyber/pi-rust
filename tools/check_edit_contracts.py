"""Project inert edit inputs and assertions from one reviewed Pi test snapshot.

Usage: python -I -B tools/check_edit_contracts.py /path/to/pi
Add --write to regenerate. Never import upstream JS/TS, read fixture paths from
it, or execute code. Only the explicitly checked text digest is accepted.
"""
import argparse
import collections
import hashlib
import json
from pathlib import Path
import re

SOURCE = "packages/coding-agent/test/tools.test.ts"
REVISION = "b008d46c1c1fd04c06ba26689613cc7a0b1c58ca"
DIGEST = "f575bdba695825babcc82823af2cc0ecfcee24ff75033137555a98af913ac4a8"
TARGET = Path(__file__).resolve().parent.parent / "tests" / "edit-cases.json"
STRING = r"""(?:"(?:[^"\\]|\\.)*"|'[^'\\\n]*')"""


def literal(text):
    if not re.fullmatch(STRING, text):
        raise ValueError("expected an inert string literal")
    return text[1:-1] if text[0] == "'" else json.loads(text)


def lines(body, name):
    fields = re.search(r"const " + name + r' = \[(.*?)\]\.join\("\\n"\);', body, re.S)
    if not fields:
        raise ValueError(f"missing literal line array: {name}")
    return "\n".join(literal(value) for value in re.findall(STRING, fields[1]))


def fixture(number, body):
    raw = re.search(r"writeFileSync\(testFile, (" + STRING + r")\);", body)
    source = literal(raw[1]) if raw else lines(body, "originalContent")
    edits = [{"oldText": literal(old), "newText": literal(new)}
             for old, new in re.findall(r"oldText: (" + STRING + "), newText: (" + STRING + r")", body)]
    if not edits or len(edits) > 2:
        raise ValueError(f"unexpected edit count at line {number}")
    row = {"line": number, "fuzzy": number < 2452 or number == 2619, "source": source, "edits": edits}
    if "expectedContent" in body:
        row["equal"] = lines(body, "expectedContent")
    elif ".rejects.toThrow(/Found 2 occurrences/)" in body:
        row["error"] = "OldTextNotUnique"
    elif ".rejects.toThrow(/Could not find the exact text/)" in body:
        row["error"] = "OldTextNotFound"
    elif match := re.search(r"(?:\.toBe|Buffer\.from)\((" + STRING + r")\)", body):
        row["equal"] = literal(match[1])
    elif match := re.search(r"expect\(content\)\.toContain\((" + STRING + r")\)", body):
        row["contains"] = literal(match[1])
    elif number == 2464 and "Successfully replaced" in body:
        # Pi asserts a human-facing acknowledgement. Native wording differs.
        row["successOnly"] = True
    else:
        raise ValueError(f"unrecognized expectation at line {number}")
    return row


def generate(folder):
    source = (folder / SOURCE).read_text(encoding="utf-8")
    digest = hashlib.sha256(source.encode("utf-8")).hexdigest()
    if digest != DIGEST:
        raise ValueError(f"review changed upstream test source before repinning: {digest}")
    rows = source.splitlines()
    starts = [n for n in range(2237, 2629) if rows[n - 1].strip().startswith('it("')]
    cases = [fixture(left, "\n".join(rows[left - 1:right - 1]))
             for left, right in zip(starts, starts[1:] + [2629])]
    kinds = collections.Counter(key for row in cases for key in ("equal", "contains", "error", "successOnly") if key in row)
    if dict(kinds) != {"equal": 18, "contains": 4, "error": 3, "successOnly": 1}:
        raise ValueError(f"review coverage: {kinds}")
    print(f"{len(cases)} selected Pi cases: {dict(kinds)}")
    return {"reference": f"https://github.com/earendil-works/pi/blob/{REVISION}/{SOURCE}",
            "license": "LICENSES/pi.txt", "sha256LF": digest, "cases": cases}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkout", type=Path)
    parser.add_argument("--write", action="store_true")
    args = parser.parse_args()
    body = json.dumps(generate(args.checkout), indent=2, ensure_ascii=True) + "\n"
    if args.write:
        TARGET.write_text(body, encoding="utf-8", newline="\n")
    elif TARGET.read_text(encoding="utf-8") != body:
        raise SystemExit("unexpected change to edit fixtures")


if __name__ == "__main__":
    main()
