// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {ITransparentUpgradeableProxy, ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";

/// @notice Prepares an upgrade of the pool or the treasury through the timelock (spec F-12): deploys the new
///         implementation and writes the Safe's two timelock calls. It sends nothing on the Safe's behalf.
///
/// Environment:
///   TARGET       pool | treasury
///   INIT_DATA    optional calldata for `upgradeAndCall` (for example a reinitializer); default empty
///   SALT         optional timelock salt (bytes32); default 0
///   PREDECESSOR  optional timelock predecessor operation id (bytes32); default 0
///
/// Reads `deployments/<chainid>.json` (from script/Deploy.s.sol). The ProxyAdmin comes from the proxy's ERC-1967
/// admin slot and must be owned by the timelock; the delay is the timelock's `getMinDelay()`. Writes the plan to
/// `deployments/<chainid>-upgrade-<target>-<timestamp>.json`. Compare storage layouts first with
/// `python3 tools/check.py layout`.
contract Upgrade is Script {
    struct Plan {
        string target;
        string file; // where the plan was written
        address proxy;
        address proxyAdmin;
        address timelock;
        address oldImplementation;
        address newImplementation;
        bytes initData;
        bytes upgradeCall; // ProxyAdmin.upgradeAndCall(proxy, newImplementation, initData)
        bytes32 predecessor;
        bytes32 salt;
        uint256 delay;
        bytes32 operationId;
        bytes scheduleData; // the Safe sends this to the timelock first
        bytes executeData; // and this once `delay` has passed
    }

    function run() external returns (Plan memory) {
        return prepare(vm.envOr("TARGET", string("")));
    }

    /// @notice The same with the target as an argument (tests; `forge script --sig "prepare(string)" <target>`).
    function prepare(string memory target) public returns (Plan memory p) {
        bool isPool = _isPool(target);
        (address proxy, address timelock) = _locate(isPool);
        address admin = _slot(proxy, ERC1967Utils.ADMIN_SLOT);
        _checkControl(proxy, admin, timelock);

        p.target = target;
        p.proxy = proxy;
        p.proxyAdmin = admin;
        p.timelock = timelock;
        p.oldImplementation = _slot(proxy, ERC1967Utils.IMPLEMENTATION_SLOT);
        p.initData = vm.envOr("INIT_DATA", bytes(""));
        p.predecessor = vm.envOr("PREDECESSOR", bytes32(0));
        p.salt = vm.envOr("SALT", bytes32(0));
        p.delay = TimelockController(payable(timelock)).getMinDelay();
        p.newImplementation = _deployImplementation(isPool);
        (p.upgradeCall, p.scheduleData, p.executeData, p.operationId) = _timelockCalls(p);
        require(
            !TimelockController(payable(timelock)).isOperation(p.operationId),
            "Upgrade: this operation is already scheduled; set another SALT"
        );
        p.file = _write(p);
        _print(p);
    }

    function _isPool(string memory target) internal pure returns (bool) {
        bytes32 t = keccak256(bytes(target));
        if (t == keccak256("pool")) return true;
        if (t == keccak256("treasury")) return false;
        revert(string.concat("Upgrade: TARGET must be pool or treasury, got ", target));
    }

    function _locate(bool isPool) internal view returns (address proxy, address timelock) {
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        string memory json = vm.readFile(path);
        proxy = vm.parseJsonAddress(json, isPool ? ".pool" : ".treasury");
        timelock = vm.parseJsonAddress(json, ".timelock");
    }

    function _slot(address proxy, bytes32 slot) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, slot))));
    }

    function _checkControl(address proxy, address admin, address timelock) internal view {
        require(proxy.code.length > 0, "Upgrade: no contract at the proxy address in the deployment file");
        require(admin.code.length > 0, "Upgrade: no ProxyAdmin in the proxy's ERC-1967 admin slot");
        require(timelock.code.length > 0, "Upgrade: no contract at the timelock address in the deployment file");
        require(ProxyAdmin(admin).owner() == timelock, "Upgrade: the ProxyAdmin is not owned by the timelock");
    }

    function _deployImplementation(bool isPool) internal returns (address impl) {
        vm.startBroadcast();
        impl = isPool ? address(new CreditPool()) : address(new TreasurySponsor());
        vm.stopBroadcast();
    }

    function _timelockCalls(Plan memory p)
        internal
        pure
        returns (bytes memory upgradeCall, bytes memory scheduleData, bytes memory executeData, bytes32 id)
    {
        upgradeCall = abi.encodeCall(
            ProxyAdmin.upgradeAndCall, (ITransparentUpgradeableProxy(p.proxy), p.newImplementation, p.initData)
        );
        scheduleData =
            abi.encodeCall(TimelockController.schedule, (p.proxyAdmin, 0, upgradeCall, p.predecessor, p.salt, p.delay));
        executeData = abi.encodeCall(TimelockController.execute, (p.proxyAdmin, 0, upgradeCall, p.predecessor, p.salt));
        id = TimelockController(payable(p.timelock)).hashOperation(p.proxyAdmin, 0, upgradeCall, p.predecessor, p.salt);
    }

    function _txJson(string memory key, address to, bytes memory data) internal returns (string memory) {
        vm.serializeAddress(key, "to", to);
        vm.serializeUint(key, "value", 0);
        return vm.serializeBytes(key, "data", data);
    }

    function _write(Plan memory p) internal returns (string memory path) {
        string memory k = "upgrade";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeString(k, "target", p.target);
        vm.serializeAddress(k, "proxy", p.proxy);
        vm.serializeAddress(k, "proxyAdmin", p.proxyAdmin);
        vm.serializeAddress(k, "timelock", p.timelock);
        vm.serializeAddress(k, "oldImplementation", p.oldImplementation);
        vm.serializeAddress(k, "newImplementation", p.newImplementation);
        vm.serializeBytes(k, "initData", p.initData);
        vm.serializeBytes(k, "upgradeCall", p.upgradeCall);
        vm.serializeBytes32(k, "predecessor", p.predecessor);
        vm.serializeBytes32(k, "salt", p.salt);
        vm.serializeUint(k, "delay", p.delay);
        vm.serializeBytes32(k, "operationId", p.operationId);
        vm.serializeString(k, "schedule", _txJson("schedule", p.timelock, p.scheduleData));
        string memory json = vm.serializeString(k, "execute", _txJson("execute", p.timelock, p.executeData));
        path = string.concat(
            "deployments/",
            vm.toString(block.chainid),
            "-upgrade-",
            p.target,
            "-",
            vm.toString(block.timestamp),
            ".json"
        );
        vm.createDir("deployments", true);
        vm.writeJson(json, path);
    }

    function _print(Plan memory p) internal pure {
        console.log("upgrade", p.target);
        console.log("  proxy               ", p.proxy);
        console.log("  ProxyAdmin          ", p.proxyAdmin);
        console.log("  timelock            ", p.timelock);
        console.log("  old implementation  ", p.oldImplementation);
        console.log("  new implementation  ", p.newImplementation);
        console.log("  delay (seconds)     ", p.delay);
        console.log("  operation id        ", vm.toString(p.operationId));
        console.log("1. Safe -> timelock (value 0), schedule:");
        console.log(vm.toString(p.scheduleData));
        console.log("2. after the delay, Safe -> timelock (value 0), execute:");
        console.log(vm.toString(p.executeData));
        console.log("written", p.file);
        console.log("Before scheduling: python3 tools/check.py layout (storage only appends) and publish the diff.");
    }
}
