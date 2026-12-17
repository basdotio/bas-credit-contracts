// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {Checks} from "./Checks.sol";

interface ISafe {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
    function getModulesPaginated(address start, uint256 pageSize)
        external
        view
        returns (address[] memory array, address next);
}

/// @notice The Safe: guardian of both contracts, fee sink, bond beneficiary, and the timelock's only proposer,
///         executor and canceller (security design §7). Its signers and threshold are not all of it. An enabled
///         module sends transactions from the Safe without a signature; a transaction guard decides which of the
///         signers' transactions go through; the singleton (slot 0 of the proxy) is the code every call runs; the
///         fallback handler answers every call the singleton does not know, ERC-1271 signature checks among them.
abstract contract SafeChecks is Checks {
    /// The start (and end) of a Safe's module list.
    address internal constant SAFE_SENTINEL = address(0x1);
    /// keccak256("guard_manager.guard.address"): GuardManager, Safe 1.3.0 and 1.4.1.
    bytes32 internal constant SAFE_GUARD_STORAGE_SLOT =
        0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;
    /// keccak256("fallback_manager.handler.address"): FallbackManager, Safe 1.3.0 and 1.4.1.
    bytes32 internal constant SAFE_FALLBACK_HANDLER_STORAGE_SLOT =
        0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;

    // The canonical deployments on chain 56, from github.com/safe-global/safe-deployments (main at 908626e,
    // 2026-12-16): src/assets/v1.3.0/{gnosis_safe,gnosis_safe_l2,compatibility_fallback_handler}.json, whose
    // `networkAddresses."56"` lists both the "canonical" and the "eip155" deployment, and
    // src/assets/v1.4.1/{safe,safe_l2,compatibility_fallback_handler}.json, "canonical" only. Chain 97 lists the
    // canonical ones of both versions.
    address internal constant SAFE_1_3_0 = 0xd9Db270c1B5E3Bd161E8c8503c55cEABeE709552;
    address internal constant SAFE_1_3_0_EIP155 = 0x69f4D1788e39c87893C980c06EdF4b7f686e2938;
    address internal constant SAFE_L2_1_3_0 = 0x3E5c63644E683549055b9Be8653de26E0B4CD36E;
    address internal constant SAFE_L2_1_3_0_EIP155 = 0xfb1bffC9d739B8D520DaF37dF666da4C687191EA;
    address internal constant SAFE_1_4_1 = 0x41675C099F32341bf84BFc5382aF534df5C7461a;
    address internal constant SAFE_L2_1_4_1 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
    address internal constant FALLBACK_HANDLER_1_3_0 = 0xf48f2B2d2a534e402487b3ee7C18c33Aec0Fe5e4;
    address internal constant FALLBACK_HANDLER_1_3_0_EIP155 = 0x017062a1dE2FE6b99BE3d9d37841FeD19F573804;
    address internal constant FALLBACK_HANDLER_1_4_1 = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;

    /// @dev `signers` and `threshold` are what the operator expects; mainnet requires 2 of exactly 3 in any case.
    function _checkSafe(Profile profile, address safe, address[] memory signers, uint256 threshold) internal {
        if (profile == Profile.Local && safe.code.length == 0) {
            console.log("  skip  Safe: a plain address on a local chain");
            return;
        }
        _ok(safe.code.length > 0 && !_isDelegatedAccount(safe), "Safe: is a contract");
        (bool answers, uint256 got, address[] memory owners) = _readSafe(safe);
        _ok(answers, "Safe: answers getThreshold() and getOwners()");
        if (!answers) return;
        _eq(got, profile == Profile.Mainnet ? 2 : threshold, "Safe: threshold");
        if (profile == Profile.Mainnet) _eq(owners.length, 3, "Safe: three signers");
        _ok(_sameSet(owners, signers), "Safe: the signers are SAFE_OWNERS");
        _checkSafeSetup(profile, safe);
    }

    /// @dev Modules, guard, singleton and fallback handler. A local chain has no canonical Safe deployments: there
    ///      only the first two are checked.
    function _checkSafeSetup(Profile profile, address safe) internal {
        (bool answers, uint256 modules) = _moduleCount(safe);
        _ok(answers && modules == 0, "Safe: no module is enabled");
        if (!answers) console.log("        getModulesPaginated(0x1, 10) reverted");
        _eq(_slot(safe, SAFE_GUARD_STORAGE_SLOT), address(0), "Safe: no transaction guard");
        if (profile == Profile.Local) {
            console.log("  skip  Safe: singleton and fallback handler (no canonical Safe deployments on a local chain)");
            return;
        }
        address singleton = _slot(safe, bytes32(0));
        _ok(_isCanonicalSingleton(singleton), "Safe: the singleton is a canonical Safe 1.3.0 or 1.4.1");
        if (!_isCanonicalSingleton(singleton)) console.log("        got", singleton);
        address handler = _slot(safe, SAFE_FALLBACK_HANDLER_STORAGE_SLOT);
        bool handlerOk = handler == address(0) || _isCanonicalFallbackHandler(handler);
        _ok(handlerOk, "Safe: the fallback handler is none or a canonical CompatibilityFallbackHandler");
        if (!handlerOk) console.log("        got", handler);
    }

    function _readSafe(address safe) internal view returns (bool answers, uint256 threshold, address[] memory owners) {
        if (safe.code.length == 0) return (false, 0, owners);
        try ISafe(safe).getThreshold() returns (uint256 t) {
            threshold = t;
        } catch {
            return (false, 0, owners);
        }
        try ISafe(safe).getOwners() returns (address[] memory o) {
            return (true, threshold, o);
        } catch {
            return (false, 0, owners);
        }
    }

    /// @dev The first page of the module list: a page of 10 that comes back empty means there are none.
    function _moduleCount(address safe) internal view returns (bool answers, uint256 count) {
        try ISafe(safe).getModulesPaginated(SAFE_SENTINEL, 10) returns (address[] memory page, address) {
            return (true, page.length);
        } catch {
            return (false, 0);
        }
    }

    function _isCanonicalSingleton(address a) internal pure returns (bool) {
        return a == SAFE_1_3_0 || a == SAFE_1_3_0_EIP155 || a == SAFE_L2_1_3_0 || a == SAFE_L2_1_3_0_EIP155
            || a == SAFE_1_4_1 || a == SAFE_L2_1_4_1;
    }

    function _isCanonicalFallbackHandler(address a) internal pure returns (bool) {
        return a == FALLBACK_HANDLER_1_3_0 || a == FALLBACK_HANDLER_1_3_0_EIP155 || a == FALLBACK_HANDLER_1_4_1;
    }
}
