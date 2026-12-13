#!/usr/bin/env python3
"""Project pinned Pi AI chat metadata. No npm installation, network or TS execution.

Pass the original registry.npmjs.org/@earendil-works/pi-ai/-/pi-ai-1.10.0.tgz
archive as the only argument. Use --check to compare instead of writing.
The original Pi license is in LICENSES/pi.txt.
"""
import argparse
import base64
import hashlib
import io
import json
import tarfile
from pathlib import Path

INTEGRITY = "hLqgzg3X5kNHgNAHo38LX/er0U3nDpsoO/bWRpGu79LcHzXv95oN1kuGx3xJBBIOu4TdEWhbZ0os2Bz7DEon8g=="
TARGET = Path(__file__).resolve().parents[1] / "src" / "coding_agent" / "pi-models.json"
APIS = {"openai": "openai-responses", "anthropic": "anthropic-messages", "google": "google-generative-ai"}
FIELDS = ("provider", "id", "name", "api", "input", "reasoning", "contextWindow", "maxTokens", "cost")


def project(archive):
    with archive.open("rb") as stream:
        payload = stream.read(6_000_001)
    if len(payload) > 6_000_000 or hashlib.sha512(payload).digest() != base64.b64decode(INTEGRITY):
        raise ValueError("Expected the exact @earendil-works/pi-ai@1.10.0 registry tarball")
    rows = []
    with tarfile.open(fileobj=io.BytesIO(payload), mode="r:gz") as tar:
        for provider, api in APIS.items():
            member = tar.getmember(f"package/dist/providers/data/{provider}.json")
            if not member.isfile() or member.size > 1_000_000:
                raise ValueError(member.name)
            catalog = json.loads(tar.extractfile(member).read())
            for key, item in catalog[api].items():
                if not key.startswith("chat:"):
                    continue
                if key != "chat:" + item["id"] or provider != item["provider"] or api != item["api"]:
                    raise ValueError(key)
                row = {field: item[field] for field in FIELDS}
                if "thinkingLevelMap" in item:
                    row["thinkingLevelMap"] = item["thinkingLevelMap"]
                limits = item["inputLimits"]
                row["inputLimits"] = {"maxRequestBytes": limits["maxRequestBytes"],
                                      "images": {"maxPerRequest": limits["images"]["maxPerRequest"]}}
                rows.append(json.dumps(row, ensure_ascii=False, allow_nan=False, separators=(",", ":")))
    return ("[\n" + ",\n".join(rows) + "\n]\n").encode("utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    result = project(args.archive)
    if args.check:
        if TARGET.read_bytes() != result:
            raise SystemExit("Catalog differs from the pinned projection")
        print(f"Verified {len(json.loads(result))} Pi chat model records.")
    else:
        TARGET.write_bytes(result)
