// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ITransparentUpgradeableProxy, ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Handover} from "../script/Handover.s.sol";
import {Verify} from "../script/Verify.s.sol";
import {
    ScriptBase,
    MockSafe,
    LookAlikeLens,
    GUARD_SLOT_OF_A_SAFE,
    FALLBACK_HANDLER_SLOT_OF_A_SAFE
} from "./ScriptBase.t.sol";

/// @notice script/Verify.s.sol against the two tables of the security design §7 (V-15): the state, and the events
///         that are the only trace of an address added to a mapping. Each test names the checks that must fail.
contract VerifyScriptTest is ScriptBase {
    address internal hidden = makeAddr("an address the deployer slipped in");

    string internal constant ONLY_THE_TWO =
        "timelock CallScheduled: the hand-over's two operations, any other cancelled and never executed";
    string internal constant ONLY_THE_BATCH =
        "timelock CallScheduled: the hand-over batch, any other cancelled and never executed";
    string internal constant NOTHING_ELSE = "timelock: no other operation pending, ready or executed";

    function test_passesAfterTheHandoverAndBeforeFunding() public {
        _deployMainnet("verify-pass");
        _handOver();
        Verify.Expect memory e = _expect();
        (e.checkBacking, e.backingUnits) = (true, 100);
        _verify(e);
        _cleanup();
    }

    /// Run too early, it says so: the script's own checks passed, yet the deployer is still the owner.
    function test_failsWhileTheDeployerIsStillTheOwner() public {
        _deployMainnet("verify-early");
        _verifyFails(
            _expect(),
            "Verify: 5 checks failed: pool.owner() is the timelock; treasury.owner() is the timelock; "
            "pool.pendingOwner() is zero; treasury.pendingOwner() is zero; "
            "timelock: the hand-over's two operations executed"
        );
        _cleanup();
    }

    // ------------------------------------------------------------------
    // V-1: what the deployer key can leave behind, found from the events
    // ------------------------------------------------------------------

    /// An invite key added before the hand-over keeps working after it, and no view lists it.
    function test_V1_hiddenInviteKeyIsFound() public {
        _deployMainnet("verify-inviter");
        vm.prank(deployerKey);
        treasury.setInviter(hidden, true);
        _handOver();
        assertTrue(treasury.inviters(hidden), "still an invite key, with the timelock as owner");
        _verifyFails(_expect(), "Verify: 1 checks failed: treasury InviterSet: the invite key, once");
        _cleanup();
    }

    function test_V1_hiddenDepositorAndCustodianAreFound() public {
        _deployMainnet("verify-allowlist");
        vm.startPrank(deployerKey);
        pool.setDepositor(hidden, true);
        pool.setCustodian(hidden, true);
        vm.stopPrank();
        _handOver();
        _verifyFails(
            _expect(), "Verify: 2 checks failed: pool DepositorSet: the treasury, once; pool CustodianSet: none"
        );
        _cleanup();
    }

    /// Open deposits switched on and off again reads `false`; the two events remain.
    function test_V1_openDepositsSwitchedOnAndOffIsFound() public {
        _deployMainnet("verify-open");
        vm.startPrank(deployerKey);
        pool.setOpenDeposits(true);
        pool.setOpenDeposits(false);
        vm.stopPrank();
        _handOver();
        assertFalse(pool.openDeposits());
        _verifyFails(_expect(), "Verify: 1 checks failed: pool OpenDepositsSet: none");
        _cleanup();
    }

    /// The hand-over pointed elsewhere and back again ends in the right state with one event too many.
    function test_V1_redirectedThenRestoredHandoverIsFound() public {
        _deployMainnet("verify-redirect");
        vm.startPrank(deployerKey);
        pool.transferOwnership(hidden);
        pool.transferOwnership(d.timelock);
        vm.stopPrank();
        _handOver();
        _verifyFails(_expect(), "Verify: 1 checks failed: pool OwnershipTransferStarted: deployer to timelock, once");
        _cleanup();
    }

    function test_V1_changedGuardiansAndCapsAreFound() public {
        _deployMainnet("verify-guardian");
        vm.startPrank(deployerKey);
        pool.setGuardian(hidden);
        treasury.setGuardian(hidden);
        treasury.setCaps(1_000 * U, 100 * U, 100 * U);
        vm.stopPrank();
        _handOver();
        _verifyFails(
            _expect(),
            "Verify: 5 checks failed: pool.guardian() is the Safe; treasury.guardian() is the Safe; "
            "treasury.epochCap(); pool GuardianSet: none; treasury GuardianSet: the Safe, once"
        );
        _cleanup();
    }

    // ------------------------------------------------------------------
    // The timelock runs the hand-over and nothing else
    // ------------------------------------------------------------------

    /// The ProxyAdmins belong to the timelock from the start: an upgrade the Safe schedules next to the hand-over
    /// matures with it, and while it waits no state check can see it. Cancelled before it ran, it is a corrected
    /// mistake: Verify prints it and passes.
    function test_failsOnAnUpgradeScheduledNextToTheHandover() public {
        _deployMainnet("verify-extra-upgrade");
        bytes32 upgrade = _scheduleUpgrade(48 hours);
        _handOver();
        assertTrue(timelock.isOperationReady(upgrade), "ready together with the hand-over");
        _verifyFails(_expect(), string.concat("Verify: 2 checks failed: ", ONLY_THE_TWO, "; ", NOTHING_ELSE));

        vm.prank(address(safe));
        timelock.cancel(upgrade);
        _verify(_expect());
        _cleanup();
    }

    /// The zero-delay path: an operation scheduled with delay 0 before the batch keeps its timestamp, so it can run
    /// at once even after the batch has set the delay to 48 hours; timelock operations never expire.
    function test_failsOnAnOperationScheduledBeforeTheZeroDelayBatch() public {
        _deployMainnetWithZeroDelay("verify-extra-zero-delay");
        bytes32 upgrade = _scheduleUpgrade(0);
        _handOver();
        assertEq(timelock.getMinDelay(), 48 hours);
        assertTrue(timelock.isOperationReady(upgrade), "executable at once, 48 hours or not");
        _verifyFails(_expect(), string.concat("Verify: 2 checks failed: ", ONLY_THE_BATCH, "; ", NOTHING_ELSE));
        _cleanup();
    }

    /// The operation ids depend on Handover.s.sol's SALT and PREDECESSOR, so Verify has to be given the same ones:
    /// with others the hand-over reads as two operations that are not the hand-over's.
    function test_findsAHandoverScheduledWithASalt() public {
        _deployMainnet("verify-salt");
        bytes32 salt = keccak256("another salt");
        Handover.Plan memory p = handoverScript.prepare(salt, bytes32(0));
        _asSafe(p.poolOp.scheduleData);
        _asSafe(p.treasuryOp.scheduleData);
        vm.warp(vm.getBlockTimestamp() + p.delay);
        _asSafe(p.poolOp.executeData);
        _asSafe(p.treasuryOp.executeData);
        handoverScript.check();
        _verifyFails(
            _expect(),
            string.concat(
                "Verify: 3 checks failed: ",
                ONLY_THE_TWO,
                "; timelock: the hand-over's two operations executed; ",
                NOTHING_ELSE
            )
        );
        Verify.Expect memory e = _expect();
        e.handoverSalt = salt;
        _verify(e);
        _cleanup();
    }

    /// @dev The Safe schedules an upgrade of the pool to another implementation; returns the operation's id.
    function _scheduleUpgrade(uint256 delay) internal returns (bytes32 id) {
        bytes memory upgrade = abi.encodeCall(
            ProxyAdmin.upgradeAndCall, (ITransparentUpgradeableProxy(d.pool), address(new CreditPool()), "")
        );
        _asSafe(
            abi.encodeCall(TimelockController.schedule, (d.poolProxyAdmin, 0, upgrade, bytes32(0), bytes32(0), delay))
        );
        id = timelock.hashOperation(d.poolProxyAdmin, 0, upgrade, bytes32(0), bytes32(0));
    }

    // ------------------------------------------------------------------
    // The Safe: what its signers and threshold do not show
    // ------------------------------------------------------------------

    /// An enabled module sends transactions from the Safe without a signature.
    function test_failsOnASafeWithAModule() public {
        _deployMainnet("verify-safe-module");
        _handOver();
        safe.enableModule(hidden);
        _verifyFails(_expect(), "Verify: 1 checks failed: Safe: no module is enabled");
        _cleanup();
    }

    /// A transaction guard decides which of the signers' transactions go through, the guardian's pause among them.
    function test_failsOnASafeWithAGuard() public {
        _deployMainnet("verify-safe-guard");
        _handOver();
        vm.store(address(safe), GUARD_SLOT_OF_A_SAFE, _word(hidden));
        _verifyFails(_expect(), "Verify: 1 checks failed: Safe: no transaction guard");
        _cleanup();
    }

    /// The singleton is the code every call to the Safe runs; the getters above are only as good as it is.
    function test_failsOnASafeWithAnotherSingleton() public {
        _deployMainnet("verify-safe-singleton");
        _handOver();
        vm.store(address(safe), bytes32(0), _word(hidden));
        _verifyFails(_expect(), "Verify: 1 checks failed: Safe: the singleton is a canonical Safe 1.3.0 or 1.4.1");
        _cleanup();
    }

    /// The fallback handler answers every call the singleton does not know, ERC-1271 signature checks among them.
    function test_failsOnASafeWithAnotherFallbackHandler() public {
        _deployMainnet("verify-safe-handler");
        _handOver();
        vm.store(address(safe), FALLBACK_HANDLER_SLOT_OF_A_SAFE, _word(hidden));
        _verifyFails(
            _expect(),
            "Verify: 1 checks failed: Safe: the fallback handler is none or a canonical CompatibilityFallbackHandler"
        );
        _cleanup();
    }

    /// A plain 2-of-3 on any canonical singleton of Safe 1.3.0 and 1.4.1 (Safe and SafeL2, both 1.3.0 deployments),
    /// with any canonical CompatibilityFallbackHandler or none. Chain 56, from github.com/safe-global/safe-deployments.
    function test_passesOnEveryCanonicalSafe() public {
        _deployMainnet("verify-safe-canonical");
        _handOver();
        address[6] memory singletons = [
            0xd9Db270c1B5E3Bd161E8c8503c55cEABeE709552, // v1.3.0/gnosis_safe.json canonical
            0x69f4D1788e39c87893C980c06EdF4b7f686e2938, // v1.3.0/gnosis_safe.json eip155
            0x3E5c63644E683549055b9Be8653de26E0B4CD36E, // v1.3.0/gnosis_safe_l2.json canonical
            0xfb1bffC9d739B8D520DaF37dF666da4C687191EA, // v1.3.0/gnosis_safe_l2.json eip155
            0x41675C099F32341bf84BFc5382aF534df5C7461a, // v1.4.1/safe.json
            0x29fcB43b46531BcA003ddC8FCB67FFE91900C762 // v1.4.1/safe_l2.json
        ];
        address[4] memory handlers = [
            address(0),
            0xf48f2B2d2a534e402487b3ee7C18c33Aec0Fe5e4, // v1.3.0/compatibility_fallback_handler.json canonical
            0x017062a1dE2FE6b99BE3d9d37841FeD19F573804, // v1.3.0/compatibility_fallback_handler.json eip155
            0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99 // v1.4.1/compatibility_fallback_handler.json
        ];
        for (uint256 i = 0; i < singletons.length; i++) {
            vm.store(address(safe), bytes32(0), _word(singletons[i]));
            _verify(_expect());
        }
        for (uint256 i = 0; i < handlers.length; i++) {
            vm.store(address(safe), FALLBACK_HANDLER_SLOT_OF_A_SAFE, _word(handlers[i]));
            _verify(_expect());
        }
        _cleanup();
    }

    function _word(address a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }

    // ------------------------------------------------------------------
    // V-11: the code on chain is this checkout's build
    // ------------------------------------------------------------------

    /// The record's code hashes are read from the chain by `record()`: whoever holds the deployer key can put
    /// something else at an address of the draft before that, and it answers the state checks itself. Only the
    /// comparison with a fresh build tells.
    function test_V11_lookAlikeContractDeployedBeforeTheRecordIsFound() public {
        _broadcastMainnet("verify-lookalike");
        vm.etch(d.lens, address(new LookAlikeLens(pool)).code);
        deployScript.record();
        _handOver();
        _verifyFails(_expect(), "Verify: 1 checks failed: build: lens is this build's CreditLens");
        _cleanup();
    }

    /// A proxy with other code keeps the ERC-1967 slots the state checks read, and forwards every call.
    function test_V11_lookAlikeProxyDeployedBeforeTheRecordIsFound() public {
        _broadcastMainnet("verify-lookalike-proxy");
        vm.etch(d.treasury, address(new ERC1967Proxy(d.treasuryImpl, "")).code);
        deployScript.record();
        _handOver();
        _verifyFails(
            _expect(), "Verify: 1 checks failed: build: treasury proxy is this build's TransparentUpgradeableProxy"
        );
        _cleanup();
    }

    /// The treasury's `initialize` reverts on the implementation whatever its state (the bond names the proxy), so
    /// "the call reverts" proves nothing: the check is that it reverts because initializers are disabled.
    function test_failsWhenAnImplementationCanBeInitialized() public {
        _deployMainnet("verify-initializable");
        _handOver();
        bytes32 initializable = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;
        vm.store(d.treasuryImpl, initializable, bytes32(0));
        _verifyFails(_expect(), "Verify: 1 checks failed: treasury implementation: initializers are disabled");
        vm.store(d.poolImpl, initializable, bytes32(0));
        _verifyFails(
            _expect(),
            "Verify: 2 checks failed: pool implementation: initializers are disabled; "
            "treasury implementation: initializers are disabled"
        );
        _cleanup();
    }

    // ------------------------------------------------------------------
    // The Safe, the keys, the stake, the record
    // ------------------------------------------------------------------

    function test_failsWhenTheSignersAreNotTheExpectedOnes() public {
        _deployMainnet("verify-signers");
        _handOver();
        Verify.Expect memory e = _expect();
        e.safeOwners[2] = hidden;
        _verifyFails(e, "Verify: 1 checks failed: Safe: the signers are SAFE_OWNERS");
        _cleanup();
    }

    /// The address named as the Safe is a contract, but not a Safe: that is one failed line among the others it
    /// causes, not a run that breaks off.
    function test_failsOnASafeThatDoesNotAnswer() public {
        _deployMainnet("verify-not-a-safe");
        _handOver();
        Verify.Expect memory e = _expect();
        e.safe = d.lens;
        verifyScript.feed(vm.getRecordedLogs());
        try verifyScript.verify(e) {
            fail();
        } catch Error(string memory reason) {
            string memory first = "Verify: 11 checks failed: Safe: answers getThreshold() and getOwners(); ";
            assertEq(
                _head(reason, bytes(first).length), first, "then the roles, guardians, bond and events it does not hold"
            );
        }
        _cleanup();
    }

    function _head(string memory s, uint256 n) internal pure returns (string memory) {
        bytes memory out = new bytes(n);
        for (uint256 i = 0; i < n && i < bytes(s).length; i++) {
            out[i] = bytes(s)[i];
        }
        return string(out);
    }

    function test_failsOnAOneOfThreeSafe() public {
        _mainnet("verify-threshold");
        safe = new MockSafe(signers, 1);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        _deploy(in_);
        _handOver();
        _verifyFails(_expect(), "Verify: 1 checks failed: Safe: threshold");
        _cleanup();
    }

    function test_failsOnASafeWithFourSigners() public {
        _mainnet("verify-four");
        signers.push(hidden);
        safe = new MockSafe(signers, 2);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        _deploy(in_);
        _handOver();
        _verifyFails(_expect(), "Verify: 1 checks failed: Safe: three signers");
        _cleanup();
    }

    function test_failsWhenTheKeysAreNotTheExpectedOnes() public {
        _deployMainnet("verify-keys");
        _handOver();
        Verify.Expect memory e = _expect();
        e.inviter = hidden;
        _verifyFails(
            e,
            "Verify: 2 checks failed: treasury.inviters(invite key) is true; "
            "treasury InviterSet: the invite key, once"
        );
        e = _expect();
        e.keeper = hidden;
        _verifyFails(
            e,
            "Verify: 2 checks failed: treasury.keeper() is the keeper key; treasury KeeperSet: the keeper key, once"
        );
        _cleanup();
    }

    /// The deployer key as keeper would keep raise, trim and closeTransferred after the hand-over.
    function test_failsWhenTheKeeperIsTheDeployer() public {
        _deployMainnet("verify-keeper-deployer");
        vm.prank(deployerKey);
        treasury.setKeeper(deployerKey);
        _handOver();
        Verify.Expect memory e = _expect();
        e.keeper = deployerKey;
        _verifyFails(
            e,
            "Verify: 2 checks failed: treasury.keeper() is not the deployer; "
            "treasury KeeperSet: the keeper key, once"
        );
        _cleanup();
    }

    /// Money sent to the treasury while the pool is paused is not staked (it waits in the treasury).
    function test_failsWhileThePoolIsPaused() public {
        _deployMainnet("verify-paused");
        _handOver();
        vm.prank(address(safe));
        pool.pause();
        _verifyFails(_expect(), "Verify: 1 checks failed: pool is not paused");
        _cleanup();
    }

    function test_failsWhenTheStakeIsNotTheExpectedOne() public {
        _deployMainnet("verify-backing");
        _handOver();
        Verify.Expect memory e = _expect();
        (e.checkBacking, e.backingUnits) = (true, 2_000);
        _verifyFails(e, "Verify: 1 checks failed: pool.freeBacking(root) is BACKING, or less than 1 unit above it");
        _cleanup();
    }

    /// Anyone can send the asset to the treasury and sweep it in. Less than one unit above BACKING passes; a whole
    /// unit above fails, and so does a single wei short.
    function test_stakeCheckAllowsLessThanOneUnitAbove() public {
        _deployMainnet("verify-dust");
        _handOver();
        string memory fails = "Verify: 1 checks failed: pool.freeBacking(root) is BACKING, or less than 1 unit above it";
        Verify.Expect memory e = _expect();
        (e.checkBacking, e.backingUnits) = (true, 100);

        _sendToTreasuryAndSweep(1);
        assertEq(pool.freeBacking(d.rootId), 100 * U + 1);
        _verify(e);

        _sendToTreasuryAndSweep(U - 2);
        assertEq(pool.freeBacking(d.rootId), 101 * U - 1, "one wei less than a unit above");
        _verify(e);
        e.backingUnits = 101;
        _verifyFails(e, fails); // one wei short of 101

        _sendToTreasuryAndSweep(1);
        assertEq(pool.freeBacking(d.rootId), 101 * U, "a whole unit above 100");
        _verify(e);
        e.backingUnits = 100;
        _verifyFails(e, fails);
        _cleanup();
    }

    function _sendToTreasuryAndSweep(uint256 amount) internal {
        usdc.mint(d.treasury, amount);
        vm.prank(stranger);
        treasury.sweep();
    }

    function test_failsWhenAnImplementationIsNotTheRecordedOne() public {
        _deployMainnet("verify-impl");
        _handOver();
        address other = address(new CreditPool());
        vm.prank(d.timelock);
        ProxyAdmin(d.poolProxyAdmin).upgradeAndCall(ITransparentUpgradeableProxy(d.pool), other, "");
        _verifyFails(
            _expect(), "Verify: 1 checks failed: pool: implementation slot is the recorded implementation"
        );
        _cleanup();
    }

    /// V-11: the record names the library the pool implementation delegatecalls, and the chain is checked for it.
    function test_failsWhenTheRecordedLibraryIsNotTheLinkedOne() public {
        _deployMainnet("verify-lib");
        _handOver();
        vm.writeJson(string.concat('"', vm.toString(hidden), '"'), string.concat(dir, "/56.json"), ".poolLib");
        _verifyFails(
            _expect(),
            "Verify: 3 checks failed: record: poolLib is linked into poolImpl; "
            "record: poolLib has code with the recorded code hash; build: poolLib is this build's PoolLib"
        );
        _cleanup();
    }
}
