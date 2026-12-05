"""Unit tests for tools/check.py that need no forge: python3 -m unittest discover -s tools -p 'test_*.py'"""
import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stdout

import check

BORROWED = {
    "type": "event",
    "name": "Borrowed",
    "inputs": [
        {"name": "loanId", "type": "uint256", "indexed": True, "internalType": "uint256"},
        {"name": "to", "type": "address", "indexed": False, "internalType": "address"},
    ],
    "anonymous": False,
}
GET_LOAN = {
    "type": "function",
    "name": "getLoan",
    "inputs": [{"name": "loanId", "type": "uint256", "internalType": "uint256"}],
    "outputs": [
        {
            "name": "",
            "type": "tuple",
            "internalType": "struct CreditPool.Loan",
            "components": [
                {"name": "agentId", "type": "uint256", "internalType": "uint256"},
                {"name": "owner", "type": "address", "internalType": "address"},
            ],
        }
    ],
    "stateMutability": "view",
}
SET_PARAMS = {
    "type": "function",
    "name": "setParams",
    "inputs": [
        {
            "name": "p",
            "type": "tuple[]",
            "internalType": "struct P[]",
            "components": [{"name": "a", "type": "uint64", "internalType": "uint64"}],
        }
    ],
    "outputs": [],
    "stateMutability": "nonpayable",
}


def with_indexed(event, index, indexed):
    inputs = [dict(p, indexed=indexed) if i == index else p for i, p in enumerate(event["inputs"])]
    return dict(event, inputs=inputs)


class SignatureTest(unittest.TestCase):
    def test_key_spells_out_tuples(self):
        self.assertEqual(check.abi_key(SET_PARAMS), "function setParams((uint64)[])")
        self.assertEqual(check.abi_key(BORROWED), "event Borrowed(uint256,address)")

    def test_constructor_and_fallback_have_keys(self):
        self.assertEqual(check.abi_key({"type": "constructor", "inputs": []}), "constructor()")
        self.assertEqual(check.abi_key({"type": "fallback", "stateMutability": "payable"}), "fallback()")


class AbiDiffTest(unittest.TestCase):
    def test_same_entries_in_another_order_match(self):
        self.assertEqual(check.abi_diff([BORROWED, GET_LOAN], [GET_LOAN, BORROWED]), [])

    def test_entry_missing_from_build_is_reported(self):
        diff = check.abi_diff([BORROWED, GET_LOAN], [GET_LOAN])
        self.assertEqual(diff, ["  - event Borrowed(uint256,address)  (in abi/, not in the build)"])

    def test_entry_new_in_build_is_reported(self):
        diff = check.abi_diff([GET_LOAN], [GET_LOAN, BORROWED])
        self.assertEqual(diff, ["  + event Borrowed(uint256,address)  (in the build, not in abi/)"])

    def test_changed_indexed_flag_is_reported(self):
        diff = check.abi_diff([BORROWED], [with_indexed(BORROWED, 1, True)])
        self.assertEqual(diff, ["  ~ event Borrowed(uint256,address): inputs[1].indexed: false -> true"])

    def test_changed_tuple_component_name_is_reported(self):
        renamed = json.loads(json.dumps(GET_LOAN).replace('"owner"', '"holder"'))
        diff = check.abi_diff([GET_LOAN], [renamed])
        self.assertEqual(diff, ['  ~ function getLoan(uint256): outputs[0].components[1].name: "owner" -> "holder"'])

    def test_changed_mutability_is_reported(self):
        diff = check.abi_diff([GET_LOAN], [dict(GET_LOAN, stateMutability="nonpayable")])
        self.assertEqual(diff, ['  ~ function getLoan(uint256): stateMutability: "view" -> "nonpayable"'])

    def test_duplicate_entries_are_reported(self):
        diff = check.abi_diff([GET_LOAN, GET_LOAN], [GET_LOAN])
        self.assertEqual(diff, ["  ! function getLoan(uint256) appears 2 times in abi/"])


class CheckAbiTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)

    def write(self, name, content):
        path = os.path.join(self.dir.name, f"{name}.json")
        with open(path, "w") as f:
            f.write(content if isinstance(content, str) else json.dumps(content))
        return path

    def run_check(self, paths, compiled):
        out = io.StringIO()
        with redirect_stdout(out):
            ok = check.check_abi(paths, compiled)
        return ok, out.getvalue()

    def test_matching_files_pass(self):
        path = self.write("CreditPool", [BORROWED, GET_LOAN])
        ok, out = self.run_check([path], lambda name: [GET_LOAN, BORROWED])
        self.assertTrue(ok)
        self.assertIn("CreditPool: abi ok (2 entries)", out)

    def test_mismatch_fails_and_prints_the_difference(self):
        path = self.write("CreditPool", [BORROWED, GET_LOAN])
        ok, out = self.run_check([path], lambda name: [GET_LOAN])
        self.assertFalse(ok)
        self.assertIn(f"CreditPool: {path} differs from the build", out)
        self.assertIn("- event Borrowed(uint256,address)", out)

    def test_contract_name_comes_from_the_file_name(self):
        seen = []
        path = self.write("InviteBond", [BORROWED])
        self.run_check([path], lambda name: seen.append(name) or [BORROWED])
        self.assertEqual(seen, ["InviteBond"])

    def test_unreadable_file_fails(self):
        path = self.write("CreditLens", "{not json")
        ok, out = self.run_check([path], lambda name: [])
        self.assertFalse(ok)
        self.assertIn(f"CreditLens: cannot read {path}", out)

    def test_file_that_is_not_a_list_fails(self):
        path = self.write("CreditLens", {"abi": []})
        ok, out = self.run_check([path], lambda name: [])
        self.assertFalse(ok)
        self.assertIn(f"CreditLens: {path} is not a JSON array of ABI entries", out)

    def test_contract_the_build_lacks_fails(self):
        path = self.write("Gone", [BORROWED])

        def compiled(name):
            raise LookupError(f"forge inspect {name} failed: no such contract")

        ok, out = self.run_check([path], compiled)
        self.assertFalse(ok)
        self.assertIn("Gone: forge inspect Gone failed: no such contract", out)

    def test_no_files_fails(self):
        ok, out = self.run_check([], lambda name: [])
        self.assertFalse(ok)
        self.assertIn("no ABI files", out)


# ---- storage layout (spec P-0, CT-20) ----

# Elementary types as `forge inspect <C> storageLayout --json` describes them.
TYPES = {
    "t_bool": {"encoding": "inplace", "label": "bool", "numberOfBytes": "1"},
    "t_uint64": {"encoding": "inplace", "label": "uint64", "numberOfBytes": "8"},
    "t_uint256": {"encoding": "inplace", "label": "uint256", "numberOfBytes": "32"},
    "t_address": {"encoding": "inplace", "label": "address", "numberOfBytes": "20"},
    "t_bytes32": {"encoding": "inplace", "label": "bytes32", "numberOfBytes": "32"},
    "t_string_storage": {"encoding": "bytes", "label": "string", "numberOfBytes": "32"},
    "t_bytes_storage": {"encoding": "bytes", "label": "bytes", "numberOfBytes": "32"},
    "t_array(t_uint256)dyn_storage": {"encoding": "dynamic_array", "label": "uint256[]", "base": "t_uint256",
                                      "numberOfBytes": "32"},
    "t_array(t_uint256)2_storage": {"encoding": "inplace", "label": "uint256[2]", "base": "t_uint256",
                                    "numberOfBytes": "64"},
    "t_mapping(t_uint256,t_uint256)": {"encoding": "mapping", "label": "mapping(uint256 => uint256)",
                                       "key": "t_uint256", "value": "t_uint256", "numberOfBytes": "32"},
}
AGENT = [("enrolled", "t_bool"), ("defaulted", "t_bool"), ("sponsor", "t_uint256"), ("delegatedIn", "t_uint256")]
LOAN = [("agentId", "t_uint256"), ("principal", "t_uint256"), ("owner", "t_address"), ("dueAt", "t_uint64")]
SLOT = {"t_bool": 1, "t_uint64": 8, "t_address": 20}  # bytes; anything else takes a whole slot


def members(fields):
    """Struct members with solc-style packing: small types share a slot, 32-byte ones start a new one."""
    out, slot, offset = [], 0, 0
    for label, tid in fields:
        size = SLOT.get(tid, 32)
        if offset + size > 32 or (size == 32 and offset):
            slot, offset = slot + 1, 0
        out.append({"label": label, "type": tid, "slot": str(slot), "offset": offset})
        offset += size
        if size == 32:
            slot, offset = slot + 1, 0
    return out


def inspect(agent=AGENT, loan=LOAN, extra_types=None):
    """A CreditPool-shaped layout: `_agents` and `_loans` mappings to the two structs."""
    types = dict(TYPES)
    types["t_struct(Agent)101_storage"] = {"encoding": "inplace", "label": "struct CreditPool.Agent",
                                           "members": members(agent), "numberOfBytes": "128"}
    types["t_struct(Loan)202_storage"] = {"encoding": "inplace", "label": "struct CreditPool.Loan",
                                          "members": members(loan), "numberOfBytes": "128"}
    types["t_mapping(t_uint256,t_struct(Agent)101_storage)"] = {
        "encoding": "mapping", "label": "mapping(uint256 => struct CreditPool.Agent)", "key": "t_uint256",
        "value": "t_struct(Agent)101_storage", "numberOfBytes": "32"}
    types["t_mapping(t_uint256,t_struct(Loan)202_storage)"] = {
        "encoding": "mapping", "label": "mapping(uint256 => struct CreditPool.Loan)", "key": "t_uint256",
        "value": "t_struct(Loan)202_storage", "numberOfBytes": "32"}
    types.update(extra_types or {})
    return {
        "storage": [
            {"label": "asset", "slot": "0", "offset": 0, "type": "t_address"},
            {"label": "_agents", "slot": "1", "offset": 0, "type": "t_mapping(t_uint256,t_struct(Agent)101_storage)"},
            {"label": "_loans", "slot": "2", "offset": 0, "type": "t_mapping(t_uint256,t_struct(Loan)202_storage)"},
        ],
        "types": types,
    }


class LayoutTest(unittest.TestCase):
    def problems(self, now, before=None):
        before = check.parse_layout(before or inspect())
        return check.compare_layouts("CreditPool", before, check.parse_layout(now))

    def test_snapshot_records_struct_members_by_label(self):
        parsed = check.parse_layout(inspect())
        self.assertEqual(sorted(parsed["structs"]), ["struct CreditPool.Agent", "struct CreditPool.Loan"])
        self.assertEqual([m["label"] for m in parsed["structs"]["struct CreditPool.Agent"]],
                         ["enrolled", "defaulted", "sponsor", "delegatedIn"])
        self.assertEqual(parsed["structs"]["struct CreditPool.Agent"][2]["type"], "uint256")

    def test_unchanged_layout_passes(self):
        self.assertEqual(self.problems(inspect()), [])

    def test_appending_a_static_member_passes(self):
        for extra in (("note", "t_uint256"), ("flagged", "t_bool"), ("who", "t_address"), ("tag", "t_bytes32"),
                      ("pair", "t_array(t_uint256)2_storage")):
            self.assertEqual(self.problems(inspect(agent=AGENT + [extra])), [], extra)
            self.assertEqual(self.problems(inspect(loan=LOAN + [extra])), [], extra)

    def test_inserting_a_member_in_the_middle_fails(self):
        # The CT-20 counterexample: a field inserted inside Agent shifts every member after it, and the variable
        # check alone passes because `_agents` keeps its type label.
        mid = AGENT[:2] + [("note", "t_uint256")] + AGENT[2:]
        out = self.problems(inspect(agent=mid))
        self.assertTrue(any("struct CreditPool.Agent member 2 changed" in p for p in out), out)
        out = self.problems(inspect(loan=LOAN[:1] + [("x", "t_uint256")] + LOAN[1:]))
        self.assertTrue(any("struct CreditPool.Loan member 1 changed" in p for p in out), out)

    def test_swapping_two_members_fails(self):
        swapped = [AGENT[1], AGENT[0]] + AGENT[2:]
        out = self.problems(inspect(agent=swapped))
        self.assertTrue(any("struct CreditPool.Agent member 0 changed" in p for p in out), out)
        out = self.problems(inspect(loan=[LOAN[1], LOAN[0]] + LOAN[2:]))
        self.assertTrue(any("struct CreditPool.Loan member 0 changed" in p for p in out), out)

    def test_changing_a_member_type_fails(self):
        out = self.problems(inspect(agent=AGENT[:3] + [("delegatedIn", "t_uint64")]))
        self.assertTrue(any("struct CreditPool.Agent member 3 changed" in p for p in out), out)
        out = self.problems(inspect(loan=LOAN[:3] + [("dueAt", "t_uint256")]))
        self.assertTrue(any("struct CreditPool.Loan member 3 changed" in p for p in out), out)

    def test_removing_a_member_fails(self):
        out = self.problems(inspect(agent=AGENT[:3]))
        self.assertTrue(any("1 member(s) removed" in p for p in out), out)

    def test_appending_a_dynamic_member_fails(self):
        for extra in (("note", "t_string_storage"), ("blob", "t_bytes_storage"),
                      ("list", "t_array(t_uint256)dyn_storage"), ("map", "t_mapping(t_uint256,t_uint256)")):
            out = self.problems(inspect(agent=AGENT + [extra]))
            self.assertTrue(any(f"appended member `{extra[0]}`" in p and "not a static type" in p for p in out),
                            (extra, out))
            out = self.problems(inspect(loan=LOAN + [extra]))
            self.assertTrue(any("struct CreditPool.Loan: appended member" in p for p in out), (extra, out))

    def test_appending_a_struct_with_a_dynamic_member_fails(self):
        inner = {"t_struct(Meta)303_storage": {"encoding": "inplace", "label": "struct CreditPool.Meta",
                                               "members": members([("a", "t_uint256"), ("s", "t_string_storage")]),
                                               "numberOfBytes": "64"}}
        out = self.problems(inspect(agent=AGENT + [("meta", "t_struct(Meta)303_storage")], extra_types=inner))
        self.assertTrue(any("appended member `meta`" in p for p in out), out)

    def test_other_structs_may_append_any_type(self):
        params = {"t_struct(Params)404_storage": {"encoding": "inplace", "label": "struct CreditPool.Params",
                                                  "members": members([("minLoan", "t_uint256")]),
                                                  "numberOfBytes": "32"}}

        def with_params(fields):
            data = inspect(extra_types={"t_struct(Params)404_storage": dict(params["t_struct(Params)404_storage"],
                                                                            members=members(fields))})
            data["storage"].append({"label": "params", "slot": "3", "offset": 0, "type": "t_struct(Params)404_storage"})
            return data

        before = with_params([("minLoan", "t_uint256")])
        self.assertEqual(self.problems(with_params([("minLoan", "t_uint256"), ("name", "t_string_storage")]), before),
                         [])

    def test_old_snapshot_format_checks_variables_only(self):
        before = check.snapshot_of(check.parse_layout(inspect())["storage"])
        self.assertEqual(before["structs"], {})
        self.assertEqual(check.compare_layouts("CreditPool", before, check.parse_layout(inspect())), [])
        moved = inspect()
        moved["storage"][1] = dict(moved["storage"][1], slot="9")
        out = check.compare_layouts("CreditPool", before, check.parse_layout(moved))
        self.assertTrue(any("variable 1 changed" in p for p in out), out)

    def test_variable_removed_fails(self):
        less = inspect()
        less["storage"].pop()
        self.assertTrue(any("1 variable(s) removed" in p for p in self.problems(less)))


if __name__ == "__main__":
    unittest.main()
