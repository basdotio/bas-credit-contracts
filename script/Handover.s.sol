// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {Config} from "./Config.sol";

/// @notice The second half of the hand-over (spec §4.6 step 13, security design V-1). script/Deploy.s.sol ends with
///         `transferOwnership(timelock)` on the pool and the treasury; nothing changes hands until the timelock
///         calls `acceptOwnership()` on each. This script writes the Safe's timelock calls for that and, with
///         `--sig "check()"`, asserts the result. It sends nothing.
///
/// Two shapes, chosen from the timelock's own delay:
///   - the delay is already the profile's (48 hours on mainnet, 0 elsewhere): two operations, one per contract,
///     each a `schedule` and, once the delay has passed, an `execute`;
///   - the timelock was deployed with delay 0 on mainnet (ZERO_DELAY_HANDOVER, the optional path of spec §4.6):
///     one batch of `pool.acceptOwnership()`, `treasury.acceptOwnership()` and `timelock.updateDelay(48 hours)`,
///     a `scheduleBatch` and an `executeBatch` that the Safe can send in one transaction. The plan never leaves
///     the delay at 0.
///
/// Environment:
///   SALT         optional timelock salt (bytes32); default 0
///   PREDECESSOR  optional timelock predecessor operation id (bytes32); default 0
///
/// Reads `deployments/<chainid>.json`, writes `deployments/<chainid>-handover-<timestamp>.json`.
contract Handover is Config {
    struct Operation {
        bytes32 id;
        bytes scheduleData; // the Safe sends this to the timelock first
        bytes executeData; // and this once `delay` has passed
    }

    struct Plan {
        string file; // where the plan was written
        address timelock;
        address pool;
        address treasury;
        uint256 delay; // what the operations are scheduled with: the timelock's getMinDelay() now
        uint256 delayAfter; // the timelock's delay once the plan has been executed
        bool batch; // one batch that also raises the timelock's delay
        bytes32 predecessor;
        bytes32 salt;
        Operation poolOp; // not a batch: pool.acceptOwnership()
        Operation treasuryOp; // not a batch: treasury.acceptOwnership()
        Operation batchOp; // batch: both, and timelock.updateDelay(delayAfter)
    }

    function run() external returns (Plan memory) {
        return prepare(vm.envOr("SALT", bytes32(0)), vm.envOr("PREDECESSOR", bytes32(0)));
    }

    /// @notice The same with the salt and the predecessor as arguments (tests).
    function prepare(bytes32 salt, bytes32 predecessor) public returns (Plan memory p) {
        Deployed memory d = _readRecord(_recordPath());
        _requireStarted(d);
        TimelockController timelock = TimelockController(payable(d.timelock));
        uint256 required = _timelockDelay(_profileOf(block.chainid));

        (p.timelock, p.pool, p.treasury) = (d.timelock, d.pool, d.treasury);
        (p.salt, p.predecessor) = (salt, predecessor);
        p.delay = timelock.getMinDelay();
        p.batch = p.delay < required;
        p.delayAfter = p.batch ? required : p.delay;
        if (p.batch) {
            p.batchOp = _batch(timelock, p);
        } else {
            p.poolOp = _single(timelock, p.pool, p);
            p.treasuryOp = _single(timelock, p.treasury, p);
        }
        p.file = _write(p);
        _print(p);
    }

    /// @notice After the Safe has executed the plan: the timelock owns both, nothing is pending, and on mainnet the
    ///         timelock's delay is 48 hours.
    function check() external view {
        Deployed memory d = _readRecord(_recordPath());
        Ownable2StepUpgradeable pool = Ownable2StepUpgradeable(d.pool);
        Ownable2StepUpgradeable treasury = Ownable2StepUpgradeable(d.treasury);
        require(pool.owner() == d.timelock, "Handover: the pool's owner is not the timelock");
        require(treasury.owner() == d.timelock, "Handover: the treasury's owner is not the timelock");
        require(pool.pendingOwner() == address(0), "Handover: the pool still has a pendingOwner");
        require(treasury.pendingOwner() == address(0), "Handover: the treasury still has a pendingOwner");
        uint256 delay = TimelockController(payable(d.timelock)).getMinDelay();
        if (_profileOf(block.chainid) == Profile.Mainnet) {
            require(delay == MAINNET_TIMELOCK_DELAY, "Handover: the timelock's delay is not 48 hours");
        }
        console.log("hand-over complete: the timelock owns the pool and the treasury, nothing is pending");
        console.log("  timelock            ", d.timelock);
        console.log("  delay (seconds)     ", delay);
        console.log("Next: forge script script/Verify.s.sol. Fund only after it passes.");
    }

    // ------------------------------------------------------------------
    // Plan
    // ------------------------------------------------------------------

    /// @dev Deploy's step 13 has been mined for both, and nobody has pointed either hand-over elsewhere since.
    function _requireStarted(Deployed memory d) internal view {
        require(d.timelock.code.length > 0, "Handover: no contract at the timelock address in the deployment file");
        require(d.pool.code.length > 0, "Handover: no contract at the pool address in the deployment file");
        require(d.treasury.code.length > 0, "Handover: no contract at the treasury address in the deployment file");
        require(
            Ownable2StepUpgradeable(d.pool).pendingOwner() == d.timelock,
            "Handover: the pool's pendingOwner is not the timelock (not started, redirected, or already accepted)"
        );
        require(
            Ownable2StepUpgradeable(d.treasury).pendingOwner() == d.timelock,
            "Handover: the treasury's pendingOwner is not the timelock (not started, redirected, or already accepted)"
        );
    }

    function _single(TimelockController timelock, address target, Plan memory p)
        internal
        view
        returns (Operation memory op)
    {
        bytes memory accept = abi.encodeCall(Ownable2StepUpgradeable.acceptOwnership, ());
        op.scheduleData = abi.encodeCall(TimelockController.schedule, (target, 0, accept, p.predecessor, p.salt, p.delay));
        op.executeData = abi.encodeCall(TimelockController.execute, (target, 0, accept, p.predecessor, p.salt));
        op.id = timelock.hashOperation(target, 0, accept, p.predecessor, p.salt);
        _requireNew(timelock, op.id);
    }

    function _batch(TimelockController timelock, Plan memory p) internal view returns (Operation memory op) {
        address[] memory targets = new address[](3);
        uint256[] memory values = new uint256[](3);
        bytes[] memory payloads = new bytes[](3);
        (targets[0], targets[1], targets[2]) = (p.pool, p.treasury, p.timelock);
        payloads[0] = abi.encodeCall(Ownable2StepUpgradeable.acceptOwnership, ());
        payloads[1] = payloads[0];
        payloads[2] = abi.encodeCall(TimelockController.updateDelay, (p.delayAfter));
        op.scheduleData =
            abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, p.predecessor, p.salt, p.delay));
        op.executeData = abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, p.predecessor, p.salt));
        op.id = timelock.hashOperationBatch(targets, values, payloads, p.predecessor, p.salt);
        _requireNew(timelock, op.id);
    }

    function _requireNew(TimelockController timelock, bytes32 id) internal view {
        require(!timelock.isOperation(id), "Handover: this operation is already scheduled; execute it, or set another SALT");
    }

    // ------------------------------------------------------------------
    // Output
    // ------------------------------------------------------------------

    function _opJson(string memory key, address timelock, Operation memory op) internal returns (string memory) {
        vm.serializeBytes32(key, "operationId", op.id);
        vm.serializeString(key, "schedule", _txJson(string.concat(key, ".schedule"), timelock, op.scheduleData));
        return vm.serializeString(key, "execute", _txJson(string.concat(key, ".execute"), timelock, op.executeData));
    }

    function _write(Plan memory p) internal returns (string memory path) {
        string memory k = "handover";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeAddress(k, "timelock", p.timelock);
        vm.serializeAddress(k, "pool", p.pool);
        vm.serializeAddress(k, "treasury", p.treasury);
        vm.serializeUint(k, "delay", p.delay);
        vm.serializeUint(k, "delayAfter", p.delayAfter);
        vm.serializeBytes32(k, "predecessor", p.predecessor);
        vm.serializeBytes32(k, "salt", p.salt);
        string memory json;
        if (p.batch) {
            vm.serializeString(k, "mode", "batch");
            json = vm.serializeString(k, "batchOperation", _opJson("batchOperation", p.timelock, p.batchOp));
        } else {
            vm.serializeString(k, "mode", "operations");
            vm.serializeString(k, "poolOperation", _opJson("poolOperation", p.timelock, p.poolOp));
            json = vm.serializeString(k, "treasuryOperation", _opJson("treasuryOperation", p.timelock, p.treasuryOp));
        }
        path = string.concat(
            _dir(), "/", vm.toString(block.chainid), "-handover-", vm.toString(block.timestamp), ".json"
        );
        vm.createDir(_dir(), true);
        vm.writeJson(json, path);
    }

    function _print(Plan memory p) internal pure {
        console.log("hand-over to the timelock", p.timelock);
        console.log("  pool                ", p.pool);
        console.log("  treasury            ", p.treasury);
        console.log("  delay (seconds)     ", p.delay);
        if (p.batch) {
            console.log("  the batch also sets the timelock's delay (seconds) to", p.delayAfter);
            console.log("  operation id        ", vm.toString(p.batchOp.id));
            console.log("1. Safe -> timelock (value 0), scheduleBatch:");
            console.log(vm.toString(p.batchOp.scheduleData));
            console.log("2. Safe -> timelock (value 0), executeBatch (the same Safe transaction can carry both):");
            console.log(vm.toString(p.batchOp.executeData));
        } else {
            console.log("  pool operation id    ", vm.toString(p.poolOp.id));
            console.log("  treasury operation id", vm.toString(p.treasuryOp.id));
            console.log("1. Safe -> timelock (value 0), schedule pool.acceptOwnership():");
            console.log(vm.toString(p.poolOp.scheduleData));
            console.log("2. Safe -> timelock (value 0), schedule treasury.acceptOwnership():");
            console.log(vm.toString(p.treasuryOp.scheduleData));
            console.log("3. after the delay, Safe -> timelock (value 0), execute pool.acceptOwnership():");
            console.log(vm.toString(p.poolOp.executeData));
            console.log("4. after the delay, Safe -> timelock (value 0), execute treasury.acceptOwnership():");
            console.log(vm.toString(p.treasuryOp.executeData));
        }
        console.log("written", p.file);
        console.log("Then: forge script script/Handover.s.sol --sig 'check()'");
    }
}
