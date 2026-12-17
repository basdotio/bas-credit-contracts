// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";

/// @notice What the deploy, hand-over and verify scripts share: which profile a chain gets, the values of each
///         profile (spec §4.5 for mainnet, §12.3 for testnet and local), the deployment record, and the hand-over's
///         timelock operations.
/// @dev The profile comes from `block.chainid` alone (security design V-5). No environment variable can put the
///      testnet values on chain 56.
abstract contract Config is Script {
    enum Profile {
        Local,
        Testnet,
        Mainnet
    }

    uint256 internal constant CHAIN_MAINNET = 56;
    uint256 internal constant CHAIN_TESTNET = 97;

    /// Binance-Peg USD Coin; `name()`, `symbol()` and `decimals()` as read from chain 56 on 2026-12-09.
    address internal constant USDC_MAINNET = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    string internal constant USDC_NAME = "USD Coin";
    string internal constant USDC_SYMBOL = "USDC";
    address internal constant REGISTRY_MAINNET = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    address internal constant REGISTRY_TESTNET = 0x8004A818BFB912233c491871b3d84c89A494BD9e;

    uint256 internal constant UNIT = 1e18; // the asset has 18 decimals on every profile
    uint256 internal constant MIN_STAKE_UNITS = 100; // spec §4.5 `minStake`; also what the deployer stakes (§4.6 step 11)
    uint256 internal constant DEPOSIT_CAP_UNITS = 5_000;
    uint256 internal constant BOND_UNITS = 5;
    uint256 internal constant MAINNET_TIMELOCK_DELAY = 48 hours;

    struct Deployed {
        address asset;
        address registry;
        address timelock;
        address pool;
        address poolImpl;
        address poolLib; // linked into the pool implementation and DELEGATECALLed by it (V-11)
        address treasury;
        address treasuryImpl;
        address bond;
        address lens;
        address poolProxyAdmin; // created by each proxy, owned by the timelock; the backend watches both (spec §9.2)
        address treasuryProxyAdmin;
        address deployer;
        uint256 rootId;
        uint256 startBlock;
    }

    /// @dev One timelock operation as the Safe sends it.
    struct Operation {
        bytes32 id;
        bytes scheduleData; // the Safe sends this to the timelock first
        bytes executeData; // and this once `delay` has passed
    }

    // ------------------------------------------------------------------
    // Profile
    // ------------------------------------------------------------------

    function _profileOf(uint256 chainId) internal pure returns (Profile) {
        if (chainId == CHAIN_MAINNET) return Profile.Mainnet;
        if (chainId == CHAIN_TESTNET) return Profile.Testnet;
        return Profile.Local;
    }

    function _profileName(Profile p) internal pure returns (string memory) {
        if (p == Profile.Mainnet) return "mainnet";
        if (p == Profile.Testnet) return "testnet";
        return "local";
    }

    /// @notice The profile of this chain. `named` (the PROFILE variable) only confirms it: an unknown name, or one
    ///         that is not this chain's profile, reverts.
    function _profile(string memory named) internal view returns (Profile p) {
        p = _profileOf(block.chainid);
        bytes32 h = keccak256(bytes(named));
        require(
            h == keccak256("mainnet") || h == keccak256("testnet") || h == keccak256("local"),
            string.concat("Deploy: PROFILE ", named, " is not a profile (mainnet, testnet or local)")
        );
        require(
            h == keccak256(bytes(_profileName(p))),
            string.concat(
                "Deploy: PROFILE ", named, " but chain ", vm.toString(block.chainid), " is ", _profileName(p)
            )
        );
    }

    // ------------------------------------------------------------------
    // Values per profile
    // ------------------------------------------------------------------

    function _timelockDelay(Profile p) internal pure returns (uint256) {
        return p == Profile.Mainnet ? MAINNET_TIMELOCK_DELAY : 0;
    }

    function _bondUnusedAfter(Profile p) internal pure returns (uint64) {
        return p == Profile.Mainnet ? 4 days : 1 hours;
    }

    function _poolParams(Profile p) internal pure returns (CreditPool.Params memory params) {
        bool mainnet = p == Profile.Mainnet;
        params = CreditPool.Params({
            minLoan: 5 * UNIT,
            maxLoan: 25 * UNIT,
            minTerm: mainnet ? 1 days : 1 hours,
            maxTerm: 30 days,
            grace: mainnet ? 3 days : 1 days, // MIN_GRACE is 1 day
            minScoreTerm: mainnet ? 7 days : 20 minutes,
            feeBps: 100,
            sponsorFeeBps: 2500,
            protocolFeeBps: 2500,
            minStake: MIN_STAKE_UNITS * UNIT,
            maxUtilizationBps: 10_000,
            keeperBounty: 0
        });
    }

    function _treasuryRules(Profile p) internal pure returns (TreasurySponsor.Rules memory r) {
        bool mainnet = p == Profile.Mainnet;
        r = TreasurySponsor.Rules({
            reserveBps: 0,
            firstLine: 5 * UNIT,
            secondLine: 25 * UNIT,
            epochLength: 7 days,
            minSeasoning: mainnet ? 14 days : 1 hours,
            minQualified: 3,
            minScore: mainnet ? 100 : 50,
            idleAfter: mainnet ? 30 days : 2 hours
        });
    }

    function _caps() internal pure returns (uint256 epochCap, uint256 trustCap, uint256 raiseCap) {
        return (200 * UNIT, 100 * UNIT, 100 * UNIT);
    }

    /// @notice Whether the root's backing is `want`, or above it by less than one whole unit (spec §4.6 steps 12
    ///         and 15). Anyone can send the asset to the treasury, and `sweep()` stakes whatever the treasury holds:
    ///         an exact comparison would fail on a stranger's wei. A whole unit more is not dust, it is money that
    ///         arrived out of order; any amount short is a failure.
    function _backingIs(uint256 backing, uint256 want) internal pure returns (bool) {
        return backing >= want && backing - want < UNIT;
    }

    // ------------------------------------------------------------------
    // Deployment record
    // ------------------------------------------------------------------

    /// @dev Tests override this so that they never touch the records of real chains.
    function _dir() internal view virtual returns (string memory) {
        return "deployments";
    }

    function _recordPath() internal view returns (string memory) {
        return string.concat(_dir(), "/", vm.toString(block.chainid), ".json");
    }

    /// @notice Reads `deployments/<chainid>.json`. Keys that older records lack (`poolLib`, `deployer`) read as zero.
    function _readRecord(string memory path) internal view returns (Deployed memory d) {
        require(vm.exists(path), string.concat("no deployment record at ", path));
        string memory json = vm.readFile(path);
        d.asset = vm.parseJsonAddress(json, ".asset");
        d.registry = vm.parseJsonAddress(json, ".registry");
        d.timelock = vm.parseJsonAddress(json, ".timelock");
        d.pool = vm.parseJsonAddress(json, ".pool");
        d.poolImpl = vm.parseJsonAddress(json, ".poolImpl");
        d.treasury = vm.parseJsonAddress(json, ".treasury");
        d.treasuryImpl = vm.parseJsonAddress(json, ".treasuryImpl");
        d.bond = vm.parseJsonAddress(json, ".bond");
        d.lens = vm.parseJsonAddress(json, ".lens");
        d.poolProxyAdmin = vm.parseJsonAddress(json, ".poolProxyAdmin");
        d.treasuryProxyAdmin = vm.parseJsonAddress(json, ".treasuryProxyAdmin");
        d.rootId = vm.parseJsonUint(json, ".rootId");
        d.startBlock = vm.parseJsonUint(json, ".startBlock");
        if (vm.keyExistsJson(json, ".poolLib")) d.poolLib = vm.parseJsonAddress(json, ".poolLib");
        if (vm.keyExistsJson(json, ".deployer")) d.deployer = vm.parseJsonAddress(json, ".deployer");
    }

    function _slot(address proxy, bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, slot))));
    }

    function _implementation(address proxy) internal view returns (address) {
        return _slot(proxy, ERC1967Utils.IMPLEMENTATION_SLOT);
    }

    function _proxyAdmin(address proxy) internal view returns (address) {
        return _slot(proxy, ERC1967Utils.ADMIN_SLOT);
    }

    // ------------------------------------------------------------------
    // The hand-over's timelock operations: script/Handover.s.sol writes them, script/Verify.s.sol requires that
    // the timelock has run these and nothing else. One definition, so that the two agree on the ids.
    // ------------------------------------------------------------------

    /// @dev `target.acceptOwnership()` as one operation, scheduled with `delay`.
    function _acceptOperation(
        TimelockController timelock,
        address target,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) internal pure returns (Operation memory op) {
        bytes memory accept = abi.encodeCall(Ownable2StepUpgradeable.acceptOwnership, ());
        op.scheduleData = abi.encodeCall(TimelockController.schedule, (target, 0, accept, predecessor, salt, delay));
        op.executeData = abi.encodeCall(TimelockController.execute, (target, 0, accept, predecessor, salt));
        op.id = timelock.hashOperation(target, 0, accept, predecessor, salt);
    }

    /// @dev The zero-delay path: `pool.acceptOwnership()`, `treasury.acceptOwnership()` and
    ///      `timelock.updateDelay(delayAfter)` as one batch, scheduled with `delay`.
    function _handoverBatch(
        TimelockController timelock,
        address pool,
        address treasury,
        uint256 delayAfter,
        bytes32 predecessor,
        bytes32 salt,
        uint256 delay
    ) internal pure returns (Operation memory op) {
        address[] memory targets = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory payloads = new bytes[](3);
        (targets[0], targets[1], targets[2]) = (pool, treasury, address(timelock));
        payloads[0] = abi.encodeCall(Ownable2StepUpgradeable.acceptOwnership, ());
        payloads[1] = payloads[0];
        payloads[2] = abi.encodeCall(TimelockController.updateDelay, (delayAfter));
        op.scheduleData =
            abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, predecessor, salt, delay));
        op.executeData = abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, predecessor, salt));
        op.id = timelock.hashOperationBatch(targets, values, payloads, predecessor, salt);
    }

    /// @dev One Safe transaction as the plan files carry it: `{to, value: 0, data}`.
    function _txJson(string memory key, address to, bytes memory data) internal returns (string memory) {
        vm.serializeAddress(key, "to", to);
        vm.serializeUint(key, "value", 0);
        return vm.serializeBytes(key, "data", data);
    }

    /// @dev An externally owned account that delegated to a contract (EIP-7702) has 23 bytes of code, 0xef0100 and
    ///      the delegate's address: it "has code" and is still a single key.
    function _isDelegatedAccount(address a) internal view returns (bool) {
        bytes memory code = a.code;
        return code.length == 23 && code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00;
    }

    /// @dev Whether `code` contains the 20 bytes of `a` (a linked library's address sits in the code as PUSH20).
    function _contains(bytes memory code, address a) internal pure returns (bool) {
        if (code.length < 20) return false;
        bytes32 needle = bytes32(bytes20(a));
        bytes32 mask = bytes32(bytes20(type(uint160).max));
        uint256 last = code.length - 20;
        for (uint256 i = 0; i <= last; i++) {
            bytes32 word;
            assembly {
                word := mload(add(add(code, 0x20), i))
            }
            if (word & mask == needle) return true;
        }
        return false;
    }
}
