#!/usr/bin/env python3
"""CI checks for the upgradeable contracts (spec CT-20, CT-23).

  python3 tools/check.py sizes            CreditPool runtime < 24,576 bytes (EIP-170)
  python3 tools/check.py layout           storage layouts of CreditPool and TreasurySponsor only append to the snapshot
  python3 tools/check.py layout --update  rewrite the snapshots under storage-layout/

Extra forge flags (for example `--use /path/to/solc --offline`) go in the FORGE_FLAGS environment variable.
"""
import json, os, shlex, subprocess, sys

LIMIT = 24_576
UPGRADEABLE = ["CreditPool", "TreasurySponsor"]
FLAGS = shlex.split(os.environ.get("FORGE_FLAGS", ""))


def forge(*args):
    return subprocess.run(["forge", *args, *FLAGS], check=True, capture_output=True, text=True).stdout


def sizes():
    out = json.loads(forge("build", "--sizes", "--json"))
    size = out["CreditPool"]["runtime_size"]
    print(f"CreditPool runtime {size} bytes, margin {LIMIT - size}")
    if size >= LIMIT:
        sys.exit("CreditPool exceeds the EIP-170 limit")


def layout_of(name):
    data = json.loads(forge("inspect", name, "storageLayout", "--json"))
    types = data.get("types") or {}
    return [
        {"label": e["label"], "slot": e["slot"], "offset": e["offset"], "type": types.get(e["type"], {}).get("label", e["type"])}
        for e in data["storage"]
    ]


def layout(update):
    os.makedirs("storage-layout", exist_ok=True)
    failed = False
    for name in UPGRADEABLE:
        path = f"storage-layout/{name}.json"
        now = layout_of(name)
        if update or not os.path.exists(path):
            json.dump(now, open(path, "w"), indent=2)
            print(f"{name}: snapshot written ({len(now)} variables)")
            continue
        before = json.load(open(path))
        if len(now) < len(before):
            print(f"{name}: {len(before) - len(now)} variable(s) removed")
            failed = True
        for i, old in enumerate(before[: len(now)]):
            if old != now[i]:
                print(f"{name}: variable {i} changed: {old} -> {now[i]}")
                failed = True
        if not failed:
            print(f"{name}: layout ok ({len(before)} kept, {len(now) - len(before)} appended)")
    if failed:
        sys.exit("storage layout is not append-only")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "sizes":
        sizes()
    elif cmd == "layout":
        layout("--update" in sys.argv)
    else:
        sys.exit(__doc__)
