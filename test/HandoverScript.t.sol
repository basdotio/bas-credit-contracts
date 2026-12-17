// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {MockU} from "../src/mocks/MockU.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Handover} from "../script/Handover.s.sol";
import {Verify} from "../script/Verify.s.sol";
import {ScriptBase, EtchableRegistry} from "./ScriptBase.t.sol";

/// @notice script/Handover.s.sol: the timelock's `acceptOwnership` on the pool and the treasury, as the Safe sends
///         it (security design V-1, spec §4.6 step 13), and the optional delay-0 batch of the same section.
contract HandoverScriptTest is ScriptBase {
    bytes internal accept = abi.encodeCall(Ownable2StepUpgradeable.acceptOwnership, ());

    /// Two operations, one per contract, scheduled with the timelock's 48 hours; the Safe sends them exactly as
    /// the plan file carries them.
    function test_planIsOneOperationPerContract() public {
        _deployMainnet("handover-plan");
        Handover.Plan memory p = handoverScript.prepare(bytes32(0), bytes32(0));

        assertFalse(p.batch);
        assertEq(p.delay, 48 hours, "delay = getMinDelay()");
        assertEq(p.delayAfter, 48 hours);
        assertEq(p.timelock, d.timelock);
        _assertOperation(p.poolOp, d.pool);
        _assertOperation(p.treasuryOp, d.treasury);
        assertTrue(p.poolOp.id != p.treasuryOp.id);

        string memory json = vm.readFile(p.file);
        assertEq(vm.parseJsonString(json, ".mode"), "operations");
        assertEq(vm.parseJsonUint(json, ".chainId"), 56);
        assertEq(vm.parseJsonUint(json, ".delay"), 172_800);
        assertEq(vm.parseJsonAddress(json, ".poolOperation.schedule.to"), d.timelock, "file: schedule.to");
        assertEq(vm.parseJsonUint(json, ".poolOperation.schedule.value"), 0);
        assertEq(vm.parseJsonBytes32(json, ".poolOperation.operationId"), p.poolOp.id);
        assertEq(vm.parseJsonBytes(json, ".poolOperation.schedule.data"), p.poolOp.scheduleData);
        assertEq(vm.parseJsonBytes(json, ".poolOperation.execute.data"), p.poolOp.executeData);
        assertEq(vm.parseJsonAddress(json, ".treasuryOperation.execute.to"), d.timelock, "file: execute.to");
        assertEq(vm.parseJsonBytes32(json, ".treasuryOperation.operationId"), p.treasuryOp.id);
        assertEq(vm.parseJsonBytes(json, ".treasuryOperation.schedule.data"), p.treasuryOp.scheduleData);
        assertEq(vm.parseJsonBytes(json, ".treasuryOperation.execute.data"), p.treasuryOp.executeData);

        _asSafe(vm.parseJsonBytes(json, ".poolOperation.schedule.data"));
        _asSafe(vm.parseJsonBytes(json, ".treasuryOperation.schedule.data"));
        uint256 readyAt = vm.getBlockTimestamp() + 48 hours;
        assertEq(timelock.getTimestamp(p.poolOp.id), readyAt);

        vm.warp(readyAt - 1);
        vm.prank(address(safe));
        (bool early,) = d.timelock.call(p.poolOp.executeData);
        assertFalse(early, "executed before the delay");
        assertEq(pool.owner(), deployerKey, "nothing changes hands for 48 hours");

        vm.warp(readyAt);
        _asSafe(vm.parseJsonBytes(json, ".poolOperation.execute.data"));
        _asSafe(vm.parseJsonBytes(json, ".treasuryOperation.execute.data"));
        handoverScript.check();
        assertEq(pool.owner(), d.timelock);
        assertEq(treasury.owner(), d.timelock);
        assertEq(pool.pendingOwner(), address(0));
        assertEq(treasury.pendingOwner(), address(0));
        _cleanup();
    }

    function _assertOperation(Handover.Operation memory op, address target) internal view {
        assertEq(
            op.scheduleData,
            abi.encodeCall(TimelockController.schedule, (target, 0, accept, bytes32(0), bytes32(0), 48 hours)),
            "schedule data"
        );
        assertEq(
            op.executeData,
            abi.encodeCall(TimelockController.execute, (target, 0, accept, bytes32(0), bytes32(0))),
            "execute data"
        );
        assertEq(op.id, timelock.hashOperation(target, 0, accept, bytes32(0), bytes32(0)), "operation id");
    }

    /// "Only one of the two was accepted" is a state check() names.
    function test_checkFailsUntilBothHaveAccepted() public {
        _deployMainnet("handover-check");
        vm.expectRevert(bytes("Handover: the pool's owner is not the timelock"));
        handoverScript.check();

        Handover.Plan memory p = handoverScript.prepare(bytes32(0), bytes32(0));
        _asSafe(p.poolOp.scheduleData);
        _asSafe(p.treasuryOp.scheduleData);
        vm.warp(vm.getBlockTimestamp() + p.delay);
        _asSafe(p.poolOp.executeData);
        vm.expectRevert(bytes("Handover: the treasury's owner is not the timelock"));
        handoverScript.check();

        _asSafe(p.treasuryOp.executeData);
        handoverScript.check();
        _cleanup();
    }

    function test_prepareRefusesAHandoverThatWasNotStarted() public {
        _start("handover-not-started", 3_133_721);
        Deploy.Inputs memory in_ = _inputs();
        in_.profile = "local"; // a local deployment may leave the deployer in charge
        in_.transferOwnership = false;
        _deploy(in_);
        vm.expectRevert(
            bytes("Handover: the pool's pendingOwner is not the timelock (not started, redirected, or already accepted)")
        );
        handoverScript.prepare(bytes32(0), bytes32(0));
        _cleanup();
    }

    /// V-1: while it is still the owner, the deployer can point the hand-over elsewhere; the queued acceptOwnership
    /// would then revert. The script refuses to write a plan for it.
    function test_prepareRefusesARedirectedHandover() public {
        _deployMainnet("handover-redirected");
        vm.prank(deployerKey);
        treasury.transferOwnership(stranger);
        vm.expectRevert(
            bytes(
                "Handover: the treasury's pendingOwner is not the timelock (not started, redirected, or already accepted)"
            )
        );
        handoverScript.prepare(bytes32(0), bytes32(0));
        _cleanup();
    }

    function test_prepareRefusesAnOperationAlreadyScheduled() public {
        _deployMainnet("handover-twice");
        Handover.Plan memory p = handoverScript.prepare(bytes32(0), bytes32(0));
        _asSafe(p.poolOp.scheduleData);
        vm.expectRevert(bytes("Handover: this operation is already scheduled; execute it, or set another SALT"));
        handoverScript.prepare(bytes32(0), bytes32(0));

        vm.warp(vm.getBlockTimestamp() + 1); // a second plan file: the name carries the time
        Handover.Plan memory again = handoverScript.prepare(bytes32(uint256(1)), bytes32(0));
        assertTrue(again.poolOp.id != p.poolOp.id, "another salt, another operation");
        _cleanup();
    }

    /// Chain 97: the timelock's delay is 0, so the same two operations run at once.
    function test_testnetPlanRunsWithoutWaiting() public {
        _start("handover-testnet", 97);
        MockU token = new MockU();
        token.mint(deployerKey, 101 * U);
        EtchableRegistry reg = new EtchableRegistry();
        Deploy.Inputs memory in_ = _inputs();
        in_.profile = "testnet";
        in_.asset = address(token);
        in_.registry = address(reg);
        in_.rootId = reg.register(deployScript.predictFor("testnet", in_.asset, in_.registry));
        _deploy(in_);

        Handover.Plan memory p = handoverScript.prepare(bytes32(0), bytes32(0));
        assertFalse(p.batch);
        assertEq(p.delay, 0);
        _asSafe(p.poolOp.scheduleData);
        _asSafe(p.poolOp.executeData);
        _asSafe(p.treasuryOp.scheduleData);
        _asSafe(p.treasuryOp.executeData);
        handoverScript.check();
        _cleanup();
    }

    // ------------------------------------------------------------------
    // The optional path of spec §4.6: timelock deployed with delay 0, one batch
    // ------------------------------------------------------------------

    /// One batch accepts both and sets the delay to 48 hours; the Safe can send schedule and execute together.
    function test_zeroDelayPlanIsOneBatchThatAlsoSetsTheDelay() public {
        _deployMainnetWithZeroDelay("handover-batch");
        Handover.Plan memory p = handoverScript.prepare(bytes32(0), bytes32(0));

        assertTrue(p.batch);
        assertEq(p.delay, 0);
        assertEq(p.delayAfter, 48 hours);
        address[] memory targets = new address[](3);
        (targets[0], targets[1], targets[2]) = (d.pool, d.treasury, d.timelock);
        bytes[] memory payloads = new bytes[](3);
        (payloads[0], payloads[1]) = (accept, accept);
        payloads[2] = abi.encodeCall(TimelockController.updateDelay, (48 hours));
        uint256[] memory values = new uint256[](3);
        assertEq(
            p.batchOp.scheduleData,
            abi.encodeCall(TimelockController.scheduleBatch, (targets, values, payloads, bytes32(0), bytes32(0), 0))
        );
        assertEq(
            p.batchOp.executeData,
            abi.encodeCall(TimelockController.executeBatch, (targets, values, payloads, bytes32(0), bytes32(0)))
        );
        string memory json = vm.readFile(p.file);
        assertEq(vm.parseJsonString(json, ".mode"), "batch");
        assertEq(vm.parseJsonUint(json, ".delayAfter"), 172_800);
        assertEq(vm.parseJsonBytes(json, ".batchOperation.schedule.data"), p.batchOp.scheduleData);
        assertEq(vm.parseJsonBytes(json, ".batchOperation.execute.data"), p.batchOp.executeData);

        _asSafe(vm.parseJsonBytes(json, ".batchOperation.schedule.data"));
        _asSafe(vm.parseJsonBytes(json, ".batchOperation.execute.data")); // no waiting
        assertEq(pool.owner(), d.timelock);
        assertEq(treasury.owner(), d.timelock);
        assertEq(timelock.getMinDelay(), 172_800, "and loosening waits 48 hours from here on");
        handoverScript.check();
        _verify(_expect());
        _cleanup();
    }

    /// What the spec warns about: accept both but forget updateDelay, and the delay stays 0. Both the hand-over
    /// check and the verification refuse it; the verification also finds that the timelock ran two operations
    /// that are not the batch, and that the delay was never raised.
    function test_zeroDelayWithoutUpdateDelayIsCaught() public {
        _deployMainnetWithZeroDelay("handover-batch-forgot");
        _asSafe(abi.encodeCall(TimelockController.schedule, (d.pool, 0, accept, bytes32(0), bytes32(0), 0)));
        _asSafe(abi.encodeCall(TimelockController.execute, (d.pool, 0, accept, bytes32(0), bytes32(0))));
        _asSafe(abi.encodeCall(TimelockController.schedule, (d.treasury, 0, accept, bytes32(0), bytes32(0), 0)));
        _asSafe(abi.encodeCall(TimelockController.execute, (d.treasury, 0, accept, bytes32(0), bytes32(0))));
        assertEq(pool.owner(), d.timelock);
        assertEq(timelock.getMinDelay(), 0);

        vm.expectRevert(bytes("Handover: the timelock's delay is not 48 hours"));
        handoverScript.check();
        _verifyFails(
            _expect(),
            "Verify: 5 checks failed: timelock.getMinDelay(); "
            "timelock MinDelayChange: deployed with 0, then 48 hours from the hand-over batch, nothing else; "
            "timelock CallScheduled: the hand-over batch, any other cancelled and never executed; "
            "timelock: the hand-over batch executed; "
            "timelock: no other operation pending, ready or executed"
        );
        _cleanup();
    }
}
