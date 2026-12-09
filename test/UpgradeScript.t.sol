// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ITransparentUpgradeableProxy, ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {MockU} from "../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Upgrade} from "../script/Upgrade.s.sol";
import {Base} from "./Base.t.sol";

/// @notice Runs script/Deploy.s.sol, then script/Upgrade.s.sol, then the Safe's two timelock calls (spec F-12, C12).
/// @dev Each test deploys on its own chain id so that the parallel tests write separate `deployments/<chainid>.json`
///      files (the scripts derive their paths from the chain id); each removes its files at the end (a failed test
///      leaves them behind; git ignores `deployments/31337*.json`). The deployment's inputs are passed as arguments
///      and only one test sets the TARGET environment variable: the environment is shared.
contract UpgradeScriptTest is Base {
    uint256 internal constant ALICE = 0xA1;
    uint256 internal constant DELAY = 48 hours; // mainnet's timelock delay; local deploys start at 0 (spec §4.6)

    Upgrade internal upgrader;
    uint256 internal chain;

    struct Opened {
        uint256 id;
        address owner;
        uint256 loanId;
    }

    function setUp() public override {
        inviter = vm.addr(inviterPk);
        upgrader = new Upgrade();
    }

    // ------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------

    function test_poolUpgradeThroughTimelockKeepsState() public {
        _deploy(3_133_701);
        Opened memory o = _openLineLoanAndBond();
        bytes memory poolBefore = _poolState(o);
        bytes memory treasuryBefore = _treasuryState(o.id);
        address implBefore = _implementation(address(pool));

        Upgrade.Plan memory p = upgrader.prepare("pool");
        assertEq(p.proxy, address(pool), "proxy");
        assertEq(p.oldImplementation, implBefore, "old implementation");
        _assertPlan(p);
        _scheduleWaitExecute(p);

        assertEq(_implementation(address(pool)), p.newImplementation, "implementation replaced");
        assertTrue(p.newImplementation != implBefore, "a new implementation");
        assertEq(_poolState(o), poolBefore, "line, loan, bond and pool totals read back unchanged");
        assertEq(_treasuryState(o.id), treasuryBefore, "treasury unchanged");
        _repay(o.loanId, o.owner); // the loan still closes through the new implementation
        assertEq(uint8(pool.getLoan(o.loanId).status), uint8(CreditPool.LoanStatus.Repaid));
        _removeFiles(p);
    }

    function test_treasuryUpgradeFromEnvironmentKeepsState() public {
        _deploy(3_133_702);
        Opened memory o = _openLineLoanAndBond();
        bytes memory poolBefore = _poolState(o);
        bytes memory treasuryBefore = _treasuryState(o.id);

        vm.setEnv("TARGET", "treasury");
        Upgrade.Plan memory p = upgrader.run();
        assertEq(p.proxy, address(treasury), "proxy");
        assertEq(keccak256(bytes(p.target)), keccak256("treasury"), "target");
        _assertPlan(p);
        _scheduleWaitExecute(p);

        assertEq(_implementation(address(treasury)), p.newImplementation, "implementation replaced");
        assertTrue(p.newImplementation != p.oldImplementation, "a new implementation");
        assertEq(_treasuryState(o.id), treasuryBefore, "treasury reads back unchanged");
        assertEq(_poolState(o), poolBefore, "pool unchanged");
        _removeFiles(p);
    }

    function test_executeBeforeDelayReverts() public {
        _deploy(3_133_703);
        Upgrade.Plan memory p = upgrader.prepare("pool");
        _callTimelock(p.scheduleData, "schedule");
        uint256 readyAt = vm.getBlockTimestamp() + p.delay;
        assertEq(TimelockController(payable(timelock)).getTimestamp(p.operationId), readyAt, "ready time");

        vm.warp(readyAt - 1);
        vm.prank(safe);
        (bool ok, bytes memory ret) = timelock.call(p.executeData);
        assertFalse(ok, "executed before the delay");
        bytes32 readyState = bytes32(uint256(1) << uint8(TimelockController.OperationState.Ready));
        assertEq(
            ret,
            abi.encodeWithSelector(
                TimelockController.TimelockUnexpectedOperationState.selector, p.operationId, readyState
            ),
            "revert reason"
        );
        assertEq(_implementation(address(pool)), p.oldImplementation, "still the old implementation");

        vm.warp(readyAt);
        _callTimelock(p.executeData, "execute");
        assertEq(_implementation(address(pool)), p.newImplementation, "upgraded once the delay has passed");
        _removeFiles(p);
    }

    /// @notice The deployment record names both ProxyAdmins (the backend watches them, spec §9.2) and the timelock owns them.
    function test_deployRecordsProxyAdmins() public {
        _deploy(3_133_704);
        string memory path = string.concat("deployments/", vm.toString(chain), ".json");
        string memory json = vm.readFile(path);
        address poolAdmin = vm.parseJsonAddress(json, ".poolProxyAdmin");
        address treasuryAdmin = vm.parseJsonAddress(json, ".treasuryProxyAdmin");
        assertEq(poolAdmin, _admin(address(pool)), "pool ProxyAdmin");
        assertEq(treasuryAdmin, _admin(address(treasury)), "treasury ProxyAdmin");
        assertTrue(poolAdmin != treasuryAdmin, "one ProxyAdmin per proxy");
        assertEq(ProxyAdmin(poolAdmin).owner(), timelock, "timelock owns the pool's ProxyAdmin");
        assertEq(ProxyAdmin(treasuryAdmin).owner(), timelock, "timelock owns the treasury's ProxyAdmin");
        vm.removeFile(path);
    }

    function test_rejectsUnknownTarget() public {
        vm.expectRevert(bytes("Upgrade: TARGET must be pool or treasury, got lens"));
        upgrader.prepare("lens");
    }

    // ------------------------------------------------------------------
    // Deploy and state
    // ------------------------------------------------------------------

    /// @dev script/Deploy.s.sol with the local profile and its record, then the timelock's delay raised to mainnet's
    ///      48 hours through the timelock itself, so that the upgrade has a delay to wait out.
    function _deploy(uint256 chainId) internal {
        chain = chainId;
        vm.chainId(chainId);
        // a real clock: at the test chain's default time 1, a timelock operation scheduled with delay 0 would read
        // as done (TimelockController marks done operations with timestamp 1)
        vm.warp(1_767_225_600);
        Deploy.Inputs memory in_;
        in_.profile = "local";
        in_.safe = safe;
        in_.inviter = inviter;
        in_.keeper = keeper;
        in_.fundUnits = 2000;
        Deploy script = new Deploy();
        Deploy.Deployed memory d = script.deploy(in_);
        script.record(); // deployments/<chainid>.json, which script/Upgrade.s.sol reads
        u = MockU(d.asset);
        registry = MockIdentityRegistry(d.registry);
        pool = CreditPool(d.pool);
        treasury = TreasurySponsor(d.treasury);
        bond = InviteBond(d.bond);
        lens = CreditLens(d.lens);
        timelock = d.timelock;
        rootId = d.rootId;
        _raiseTimelockDelay();
    }

    function _raiseTimelockDelay() internal {
        bytes memory data = abi.encodeCall(TimelockController.updateDelay, (DELAY));
        _callTimelock(
            abi.encodeCall(TimelockController.schedule, (timelock, 0, data, bytes32(0), bytes32(0), 0)), "schedule"
        );
        _callTimelock(
            abi.encodeCall(TimelockController.execute, (timelock, 0, data, bytes32(0), bytes32(0))), "execute"
        );
        assertEq(TimelockController(payable(timelock)).getMinDelay(), DELAY, "timelock delay");
    }

    /// @dev A bonded first line with a loan open, the state the upgrade must carry over.
    function _openLineLoanAndBond() internal returns (Opened memory o) {
        (o.id, o.owner) = _newAgent(ALICE);
        _bond(o.id, o.owner);
        _open(o.id, ALICE, 5 * U, true);
        o.loanId = _borrow(o.id, o.owner, 5 * U, 8 days);
        assertEq(pool.getAgent(o.id).activeLoans, 1, "loan open");
    }

    function _poolState(Opened memory o) internal view returns (bytes memory) {
        return abi.encode(
            pool.getAgent(o.id),
            pool.getLoan(o.loanId),
            bond.bonds(o.id),
            pool.getAgent(rootId),
            pool.totalShares(),
            pool.totalAssets(),
            pool.freeBacking(rootId),
            pool.feeLocked(rootId),
            pool.owner(),
            pool.guardian()
        );
    }

    function _treasuryState(uint256 id) internal view returns (bytes memory) {
        return abi.encode(
            treasury.lineOwner(id),
            treasury.lineBonded(id),
            treasury.agentId(),
            treasury.keeper(),
            treasury.inviters(inviter),
            treasury.rules(),
            treasury.epochCap(),
            treasury.trustCap(),
            treasury.raiseCap(),
            treasury.vouchedThisEpoch(),
            treasury.trustedThisEpoch(),
            treasury.owner()
        );
    }

    // ------------------------------------------------------------------
    // Timelock
    // ------------------------------------------------------------------

    /// @dev The plan targets the proxy's ProxyAdmin with `upgradeAndCall`, uses the timelock's own minimum delay, and
    ///      the file the script wrote carries the same calls.
    function _assertPlan(Upgrade.Plan memory p) internal view {
        assertEq(p.proxyAdmin, _proxyAdmin(p.proxy), "ProxyAdmin from the ERC-1967 admin slot");
        assertEq(p.timelock, timelock, "timelock");
        assertEq(p.delay, DELAY, "delay = getMinDelay()");
        assertGt(p.newImplementation.code.length, 0, "implementation deployed");
        bytes memory upgradeCall = abi.encodeCall(
            ProxyAdmin.upgradeAndCall, (ITransparentUpgradeableProxy(p.proxy), p.newImplementation, bytes(""))
        );
        assertEq(p.upgradeCall, upgradeCall, "upgradeAndCall data");
        assertEq(
            p.scheduleData,
            abi.encodeCall(TimelockController.schedule, (p.proxyAdmin, 0, upgradeCall, bytes32(0), bytes32(0), DELAY)),
            "schedule data"
        );
        assertEq(
            p.executeData,
            abi.encodeCall(TimelockController.execute, (p.proxyAdmin, 0, upgradeCall, bytes32(0), bytes32(0))),
            "execute data"
        );
        TimelockController tl = TimelockController(payable(timelock));
        assertEq(p.operationId, tl.hashOperation(p.proxyAdmin, 0, upgradeCall, bytes32(0), bytes32(0)), "operation id");

        string memory json = vm.readFile(p.file);
        assertEq(vm.parseJsonAddress(json, ".schedule.to"), timelock, "file: schedule.to");
        assertEq(vm.parseJsonBytes(json, ".schedule.data"), p.scheduleData, "file: schedule.data");
        assertEq(vm.parseJsonAddress(json, ".execute.to"), timelock, "file: execute.to");
        assertEq(vm.parseJsonBytes(json, ".execute.data"), p.executeData, "file: execute.data");
        assertEq(vm.parseJsonBytes32(json, ".operationId"), p.operationId, "file: operationId");
    }

    /// @dev The Safe sends the two calls exactly as the script wrote them to the file.
    function _scheduleWaitExecute(Upgrade.Plan memory p) internal {
        string memory json = vm.readFile(p.file);
        _callTimelock(vm.parseJsonBytes(json, ".schedule.data"), "schedule");
        vm.warp(vm.getBlockTimestamp() + p.delay);
        _callTimelock(vm.parseJsonBytes(json, ".execute.data"), "execute");
    }

    function _callTimelock(bytes memory data, string memory what) internal {
        vm.prank(safe);
        (bool ok, bytes memory ret) = timelock.call(data);
        assertTrue(ok, string.concat(what, " reverted: ", vm.toString(ret)));
    }

    function _implementation(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    function _admin(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT))));
    }

    function _removeFiles(Upgrade.Plan memory p) internal {
        vm.removeFile(p.file);
        vm.removeFile(string.concat("deployments/", vm.toString(chain), ".json"));
    }
}
