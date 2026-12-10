// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {PoolLib} from "../src/libraries/PoolLib.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {Checks} from "./Checks.sol";

/// @notice Checks that the code on chain is what this checkout builds (security design V-11).
///
/// The code hashes in the deployment record are read from the chain by `record()`. They show that nothing changed
/// since; they do not show that the right thing was deployed. Whoever holds the deployer key can put another
/// contract at an address of the draft before `record()` runs, and that contract then answers the state checks
/// itself. So every contract is built again here, in the script's own simulation and with the same constructor
/// arguments, and its runtime code is compared with the chain's.
///
/// Run it from a checkout whose `src/`, `lib/` and compiler settings are those of the record's `commit`: any other
/// source gives other code, and every line fails.
abstract contract Build is Checks {
    function _checkBuild(Profile profile, Deployed memory d, address safe) internal {
        // forge links PoolLib at its CREATE2 address, which commits to the library's creation code: the same
        // address is the same library. (On a chain without the CREATE2 deployer this only compares addresses.)
        _eq(address(PoolLib), d.poolLib, "build: poolLib is this build's PoolLib");
        // the implementation carries the library's address, so this also says which library it calls
        _sameCode(address(new CreditPool()), d.poolImpl, "build: poolImpl is this build's CreditPool");
        _sameCode(address(new TreasurySponsor()), d.treasuryImpl, "build: treasuryImpl is this build's TreasurySponsor");
        address[] memory roles = new address[](1);
        roles[0] = safe;
        _sameCode(
            address(new TimelockController(0, roles, roles, address(0))),
            d.timelock,
            "build: timelock is this build's TimelockController"
        );
        _checkLensAndBond(profile, d, safe);
        _checkProxyAdmins(d);
        string memory proxy = " proxy is this build's TransparentUpgradeableProxy";
        _sameProxy(d.pool, d.poolImpl, d.poolProxyAdmin, d.timelock, string.concat("build: pool", proxy));
        _sameProxy(d.treasury, d.treasuryImpl, d.treasuryProxyAdmin, d.timelock, string.concat("build: treasury", proxy));
    }

    /// @dev Both keep their constructor arguments in the code, so the comparison covers those as well.
    function _checkLensAndBond(Profile profile, Deployed memory d, address safe) internal {
        string memory lens = "build: lens is this build's CreditLens";
        try new CreditLens(CreditPool(d.pool)) returns (CreditLens fresh) {
            _sameCode(address(fresh), d.lens, lens);
        } catch {
            _ok(false, lens);
        }
        string memory bond = "build: bond is this build's InviteBond";
        address registry = profile == Profile.Mainnet ? REGISTRY_MAINNET : d.registry;
        try new InviteBond(
            CreditPool(d.pool),
            IERC8004Identity(registry),
            ITreasuryRoot(d.treasury),
            safe,
            BOND_UNITS * UNIT,
            _bondUnusedAfter(profile)
        ) returns (InviteBond fresh) {
            _sameCode(address(fresh), d.bond, bond);
        } catch {
            _ok(false, bond);
        }
    }

    function _checkProxyAdmins(Deployed memory d) internal {
        string memory pool = "build: pool ProxyAdmin is this build's ProxyAdmin";
        string memory treasury = "build: treasury ProxyAdmin is this build's ProxyAdmin";
        try new ProxyAdmin(d.timelock) returns (ProxyAdmin fresh) {
            _sameCode(address(fresh), d.poolProxyAdmin, pool);
            _sameCode(address(fresh), d.treasuryProxyAdmin, treasury);
        } catch {
            _ok(false, pool);
            _ok(false, treasury);
        }
    }

    function _sameCode(address fresh, address onChain, string memory what) internal {
        _ok(onChain.code.length > 0 && fresh.codehash == onChain.codehash, what);
    }

    /// @dev A transparent proxy keeps its ProxyAdmin's address in its code, and that address, not the ERC-1967 admin
    ///      slot, is what lets an upgrade through. The fresh proxy made its own ProxyAdmin: put the recorded one in
    ///      its place, then the two codes have to be equal.
    function _sameProxy(address proxy, address implementation, address admin, address timelock, string memory what)
        internal
    {
        try new TransparentUpgradeableProxy(implementation, timelock, "") returns (TransparentUpgradeableProxy fresh) {
            bytes memory want = _withAddress(address(fresh).code, _proxyAdmin(address(fresh)), admin);
            _ok(proxy.code.length > 0 && keccak256(want) == proxy.codehash, what);
        } catch {
            _ok(false, what);
        }
    }

    /// @dev A copy of `code` in which every occurrence of the 20 bytes of `from` is `to`.
    function _withAddress(bytes memory code, address from, address to) internal pure returns (bytes memory out) {
        out = bytes.concat(code);
        bytes20 find = bytes20(from);
        bytes20 put = bytes20(to);
        for (uint256 i = 0; i + 20 <= out.length; i++) {
            bool here = true;
            for (uint256 j = 0; j < 20 && here; j++) {
                here = out[i + j] == find[j];
            }
            if (!here) continue;
            for (uint256 j = 0; j < 20; j++) {
                out[i + j] = put[j];
            }
        }
    }
}
