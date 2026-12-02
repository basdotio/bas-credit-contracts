#!/usr/bin/env python3
"""CI checks for the contracts (spec CT-20, CT-23; ABI freeze, exec plan C10).

  python3 tools/check.py sizes            CreditPool runtime < 24,576 bytes (EIP-170)
  python3 tools/check.py layout           storage layouts of CreditPool and TreasurySponsor only append to the snapshot
  python3 tools/check.py layout --update  rewrite the snapshots under storage-layout/
  python3 tools/check.py abi              every abi/<Contract>.json equals the ABI the current source compiles to

Extra forge flags (for example `--use /path/to/solc --offline`) go in the FORGE_FLAGS environment variable.
"""
import glob, json, os, shlex, subprocess, sys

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


def abi_type(param):
    """The canonical type of an ABI parameter, tuples spelled out: `(uint64,address)[]`."""
    t = param["type"]
    if t.startswith("tuple"):
        return "(" + ",".join(abi_type(c) for c in param["components"]) + ")" + t[len("tuple"):]
    return t


def abi_key(entry):
    """What identifies an ABI entry: kind, name and input types, e.g. `event Borrowed(uint256,address)`."""
    name = entry.get("name", "")
    head = f"{entry['type']} {name}" if name else entry["type"]
    return head + "(" + ",".join(abi_type(p) for p in entry.get("inputs", [])) + ")"


def _index(entries, where):
    index, problems = {}, []
    for e in entries:
        index.setdefault(abi_key(e), []).append(e)
    for key, same in sorted(index.items()):
        if len(same) > 1:
            problems.append(f"  ! {key} appears {len(same)} times in {where}")
    return {k: v[0] for k, v in index.items()}, problems


def _changes(old, new, path=""):
    """`field: old -> new` for every differing field; parameter lists of equal length are compared one by one."""
    if isinstance(old, dict) and isinstance(new, dict):
        keys = sorted(set(old) | set(new))
        parts = [_changes(old.get(k), new.get(k), f"{path}.{k}" if path else k) for k in keys]
    elif isinstance(old, list) and isinstance(new, list) and len(old) == len(new):
        parts = [_changes(o, n, f"{path}[{i}]") for i, (o, n) in enumerate(zip(old, new))]
    else:
        parts = [] if old == new else [f"{path}: {json.dumps(old, sort_keys=True)} -> {json.dumps(new, sort_keys=True)}"]
    return "; ".join(p for p in parts if p)


def abi_diff(expected, actual):
    """How the compiled ABI `actual` differs from the frozen `expected`, one line per entry; empty if they match.
    Entry order does not matter: bindings are generated from the set of entries."""
    exp, problems = _index(expected, "abi/")
    act, more = _index(actual, "the build")
    lines = problems + more
    lines += [f"  - {k}  (in abi/, not in the build)" for k in sorted(exp.keys() - act.keys())]
    lines += [f"  + {k}  (in the build, not in abi/)" for k in sorted(act.keys() - exp.keys())]
    lines += [f"  ~ {k}: {_changes(exp[k], act[k])}" for k in sorted(exp.keys() & act.keys()) if exp[k] != act[k]]
    return lines


def compiled_abi(name):
    try:
        return json.loads(forge("inspect", name, "abi", "--json"))
    except subprocess.CalledProcessError as e:
        raise LookupError(f"forge inspect {name} failed: {(e.stderr or '').strip() or e}") from e


def _load_abi(path):
    """The entries in `path`, or an error message."""
    try:
        with open(path) as f:
            entries = json.load(f)
    except (OSError, ValueError) as e:
        return None, f"cannot read {path}: {e}"
    if not isinstance(entries, list) or not all(isinstance(e, dict) and "type" in e for e in entries):
        return None, f"{path} is not a JSON array of ABI entries"
    return entries, None


def check_abi(paths, compiled=compiled_abi):
    """Compare each abi/<Contract>.json with `compiled(<Contract>)`; print the differences; True if all match."""
    if not paths:
        print("no ABI files found under abi/")
        return False
    ok = True
    for path in paths:
        name = os.path.splitext(os.path.basename(path))[0]
        frozen, error = _load_abi(path)
        if error:
            print(f"{name}: {error}")
            ok = False
            continue
        try:
            built = compiled(name)
        except LookupError as e:
            print(f"{name}: {e}")
            ok = False
            continue
        diff = abi_diff(frozen, built)
        if diff:
            print(f"{name}: {path} differs from the build")
            print("\n".join(diff))
            ok = False
        else:
            print(f"{name}: abi ok ({len(frozen)} entries)")
    return ok


def abi():
    if not check_abi(sorted(glob.glob("abi/*.json"))):
        sys.exit("abi/ does not match the build. The ABI is frozen (tag abi-v1) and the backend bindings are generated "
                 "from it: undo the interface change, or agree a new ABI version with the backend and re-export abi/.")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "sizes":
        sizes()
    elif cmd == "layout":
        layout("--update" in sys.argv)
    elif cmd == "abi":
        abi()
    else:
        sys.exit(__doc__)
