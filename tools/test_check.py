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


if __name__ == "__main__":
    unittest.main()
