// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {Config} from "./Config.sol";

/// @notice A checklist: every check prints one line, and the run fails at the end naming each check that did not
///         hold, so that one run shows everything that is wrong.
abstract contract Checks is Config {
    uint256 private _passed;
    uint256 private _failed;
    string private _failures;

    function _ok(bool holds, string memory what) internal {
        if (holds) {
            _passed++;
            console.log("  ok   ", what);
        } else {
            _failures = _failed == 0 ? what : string.concat(_failures, "; ", what);
            _failed++;
            console.log("  FAIL ", what);
        }
    }

    function _eq(address got, address want, string memory what) internal {
        _ok(got == want, what);
        if (got != want) console.log("        got", got, "want", want);
    }

    function _eq(uint256 got, uint256 want, string memory what) internal {
        _ok(got == want, what);
        if (got != want) console.log("        got", got, "want", want);
    }

    /// @dev Reverts with the failed checks, if any.
    function _finish(string memory name) internal {
        console.log(_passed, "checks passed,", _failed, "failed");
        require(
            _failed == 0, string.concat(name, ": ", vm.toString(_failed), " checks failed: ", _failures)
        );
        _passed = 0;
    }

    /// @dev The same addresses, in any order, with no repeats in `b`.
    function _sameSet(address[] memory a, address[] memory b) internal pure returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i = 0; i < b.length; i++) {
            for (uint256 j = 0; j < i; j++) {
                if (b[j] == b[i]) return false;
            }
            bool found;
            for (uint256 j = 0; j < a.length; j++) {
                found = found || a[j] == b[i];
            }
            if (!found) return false;
        }
        return true;
    }
}
