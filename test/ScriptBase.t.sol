// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Handover} from "../script/Handover.s.sol";
import {Verify} from "../script/Verify.s.sol";

/// @dev Stands in for Binance-Peg USDC at its mainnet address. Name, symbol and decimals come from code, not from
///      storage, so the contract can be placed with `vm.etch`. `flaw` makes one of the three wrong.
contract MockUSDC is ERC20 {
    uint8 internal immutable flaw; // 0 none, 1 name, 2 symbol, 3 decimals

    constructor(uint8 flaw_) ERC20("", "") {
        flaw = flaw_;
    }

    function name() public view override returns (string memory) {
        return flaw == 1 ? "United Stables" : "USD Coin";
    }

    function symbol() public view override returns (string memory) {
        return flaw == 2 ? "U" : "USDC";
    }

    function decimals() public view override returns (uint8) {
        return flaw == 3 ? 6 : 18;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @dev An identity registry that can be placed with `vm.etch`: ids start at 1 without any constructor storage.
contract EtchableRegistry is ERC721 {
    uint256 public count;

    constructor() ERC721("", "") {}

    function register(address to) external returns (uint256 id) {
        id = ++count;
        _mint(to, id);
    }
}

// Where a Safe 1.3.0 or 1.4.1 proxy keeps its guard and its fallback handler (the singleton is in slot 0).
bytes32 constant GUARD_SLOT_OF_A_SAFE = keccak256("guard_manager.guard.address");
bytes32 constant FALLBACK_HANDLER_SLOT_OF_A_SAFE = keccak256("fallback_manager.handler.address");
// Chain 56, github.com/safe-global/safe-deployments src/assets/v1.4.1/safe_l2.json and
// compatibility_fallback_handler.json: what the Safe wallet creates by default.
address constant CANONICAL_SAFE_L2_1_4_1 = 0x29fcB43b46531BcA003ddC8FCB67FFE91900C762;
address constant CANONICAL_FALLBACK_HANDLER_1_4_1 = 0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99;

/// @dev What the scripts read from a Safe, kept where a Safe proxy keeps it: the singleton in slot 0, the guard and
///      the fallback handler in their own slots. By default a 2-of-3 SafeL2 1.4.1 with the canonical fallback
///      handler, no module and no guard. Tests change the slots with `vm.store` and add modules with `enableModule`.
contract MockSafe {
    address internal singleton; // slot 0, as in a Safe proxy
    address[] internal owners;
    uint256 internal threshold;
    address[] internal modules;

    constructor(address[] memory owners_, uint256 threshold_) {
        singleton = CANONICAL_SAFE_L2_1_4_1;
        owners = owners_;
        threshold = threshold_;
        bytes32 slot = FALLBACK_HANDLER_SLOT_OF_A_SAFE;
        address handler = CANONICAL_FALLBACK_HANDLER_1_4_1;
        assembly {
            sstore(slot, handler)
        }
    }

    function getOwners() external view returns (address[] memory) {
        return owners;
    }

    function getThreshold() external view returns (uint256) {
        return threshold;
    }

    /// @dev One page holds them all here; the sentinel ends the list, as in a Safe.
    function getModulesPaginated(address start, uint256 pageSize)
        external
        view
        returns (address[] memory array, address next)
    {
        require(start == address(1) && pageSize > 0, "MockSafe: start at the sentinel");
        return (modules, address(1));
    }

    function enableModule(address module) external {
        modules.push(module);
    }
}

/// @dev Answers `pool()` like the lens does and is not the lens.
contract LookAlikeLens {
    CreditPool public immutable pool;

    constructor(CreditPool pool_) {
        pool = pool_;
    }
}

/// @dev The scripts, writing under a directory of the test's own instead of `deployments/`.
contract DeployAt is Deploy {
    string internal dir;

    constructor(string memory dir_) {
        dir = dir_;
    }

    function _dir() internal view override returns (string memory) {
        return dir;
    }

    function seed(CreditPool pool) external {
        _seed(pool);
    }

    function checkRoot(Deployed memory d, uint256 staked) external view {
        _checkRoot(d, staked);
    }
}

contract HandoverAt is Handover {
    string internal dir;

    constructor(string memory dir_) {
        dir = dir_;
    }

    function _dir() internal view override returns (string memory) {
        return dir;
    }
}

/// @dev Reads the logs the test recorded instead of asking an RPC endpoint for them.
contract VerifyAt is Verify {
    string internal dir;
    Vm.Log[] internal seen;

    constructor(string memory dir_) {
        dir = dir_;
    }

    function _dir() internal view override returns (string memory) {
        return dir;
    }

    function feed(Vm.Log[] memory logs) external {
        for (uint256 i = 0; i < logs.length; i++) {
            seen.push(logs[i]);
        }
    }

    function _logs(address target, uint256, uint256, uint256) internal view override returns (Vm.Log[] memory out) {
        uint256 n;
        for (uint256 i = 0; i < seen.length; i++) {
            if (seen[i].emitter == target) n++;
        }
        out = new Vm.Log[](n);
        n = 0;
        for (uint256 i = 0; i < seen.length; i++) {
            if (seen[i].emitter == target) out[n++] = seen[i];
        }
    }
}

/// @notice Runs script/Deploy.s.sol, script/Handover.s.sol and script/Verify.s.sol the way an operator does, on
///         chain 56 with stand-ins for USDC and the registry at their mainnet addresses, or on chain 97.
/// @dev Tests run in parallel and share the process environment and the file system: every test passes its inputs
///      as arguments and writes under `deployments/test/<its own name>/`, never the records of real chains.
abstract contract ScriptBase is Test {
    uint256 internal constant U = 1e18;
    address internal constant USDC = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d;
    address internal constant REGISTRY_MAINNET = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    string internal constant COMMIT = "c3e8b3c5f0a94f6d8b2e17a3d4c5b6a798001234";

    address internal deployerKey = DEFAULT_SENDER; // what vm.startBroadcast() uses in a test
    address internal inviter = makeAddr("invite key");
    address internal keeper = makeAddr("keeper key");
    address internal funder = makeAddr("funding wallet");
    address internal stranger = makeAddr("stranger");
    address[] internal signers;
    MockSafe internal safe;
    MockUSDC internal usdc;
    EtchableRegistry internal registry;

    string internal dir;
    DeployAt internal deployScript;
    HandoverAt internal handoverScript;
    VerifyAt internal verifyScript;

    Deploy.Deployed internal d;
    CreditPool internal pool;
    TreasurySponsor internal treasury;
    TimelockController internal timelock;

    // ------------------------------------------------------------------
    // Setting up a chain
    // ------------------------------------------------------------------

    function _start(string memory name, uint256 chainId) internal {
        vm.chainId(chainId);
        // a real clock: at time 1 a timelock operation scheduled with delay 0 reads as done
        vm.warp(1_767_225_600);
        vm.roll(1_000);
        dir = string.concat("deployments/test/", name);
        if (vm.exists(dir)) vm.removeDir(dir, true); // left by a failed run
        deployScript = new DeployAt(dir);
        handoverScript = new HandoverAt(dir);
        verifyScript = new VerifyAt(dir);
        signers = [makeAddr("signer 1"), makeAddr("signer 2"), makeAddr("signer 3")];
        safe = new MockSafe(signers, 2);
        vm.recordLogs();
    }

    /// @dev Chain 56 with a USDC and a registry at the mainnet addresses; the deployer holds 1 + 100 units.
    function _mainnet(string memory name) internal {
        _start(name, 56);
        vm.etch(USDC, address(new MockUSDC(0)).code);
        vm.etch(REGISTRY_MAINNET, address(new EtchableRegistry()).code);
        usdc = MockUSDC(USDC);
        registry = EtchableRegistry(REGISTRY_MAINNET);
        usdc.mint(deployerKey, 101 * U);
    }

    function _inputs() internal view returns (Deploy.Inputs memory in_) {
        in_.profile = "mainnet";
        in_.safe = address(safe);
        in_.inviter = inviter;
        in_.keeper = keeper;
        in_.fundUnits = 100;
        in_.transferOwnership = true;
        in_.commit = COMMIT;
    }

    /// @dev The operator's first step: ask where the treasury will be and send the root identity there.
    function _rootAtPredictedAddress() internal returns (uint256 rootId) {
        rootId = registry.register(deployScript.predictFor("mainnet", address(0), address(0)));
    }

    function _deployMainnet(string memory name) internal {
        _mainnet(name);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        _deploy(in_);
    }

    /// @dev The broadcast, then `record()` once it has been mined.
    function _deploy(Deploy.Inputs memory in_) internal {
        _broadcast(in_);
        deployScript.record();
    }

    /// @dev The broadcast alone: the draft is written, the record is not.
    function _broadcast(Deploy.Inputs memory in_) internal {
        d = deployScript.deploy(in_);
        pool = CreditPool(d.pool);
        treasury = TreasurySponsor(d.treasury);
        timelock = TimelockController(payable(d.timelock));
    }

    /// @dev The optional path of spec §4.6: the timelock is deployed with delay 0 and the hand-over is one batch.
    function _deployMainnetWithZeroDelay(string memory name) internal {
        _mainnet(name);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        in_.zeroDelayHandover = true;
        _deploy(in_);
        assertEq(timelock.getMinDelay(), 0, "deployed with delay 0");
    }

    function _broadcastMainnet(string memory name) internal {
        _mainnet(name);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        _broadcast(in_);
    }

    /// @dev A revert inside the script leaves its broadcast open in a test; close it so the test can go on.
    function _deployFails(Deploy.Inputs memory in_, string memory message) internal {
        vm.expectRevert(bytes(message));
        deployScript.deploy(in_);
        (VmSafe.CallerMode mode,,) = vm.readCallers();
        if (mode != VmSafe.CallerMode.None) vm.stopBroadcast();
    }

    // ------------------------------------------------------------------
    // The Safe
    // ------------------------------------------------------------------

    function _asSafe(bytes memory data) internal {
        vm.prank(address(safe));
        (bool ok, bytes memory ret) = address(timelock).call(data);
        assertTrue(ok, string.concat("the Safe's timelock call reverted: ", vm.toString(ret)));
    }

    /// @dev The Safe sends the plan of script/Handover.s.sol and waits out the delay, then `check()`.
    function _handOver() internal {
        Handover.Plan memory p = handoverScript.prepare(bytes32(0), bytes32(0));
        if (p.batch) {
            _asSafe(p.batchOp.scheduleData);
            _asSafe(p.batchOp.executeData);
        } else {
            _asSafe(p.poolOp.scheduleData);
            _asSafe(p.treasuryOp.scheduleData);
            vm.warp(vm.getBlockTimestamp() + p.delay);
            _asSafe(p.poolOp.executeData);
            _asSafe(p.treasuryOp.executeData);
        }
        handoverScript.check();
    }

    // ------------------------------------------------------------------
    // Verification
    // ------------------------------------------------------------------

    function _expect() internal view returns (Verify.Expect memory e) {
        e.safe = address(safe);
        e.inviter = inviter;
        e.keeper = keeper;
        e.safeOwners = signers;
        e.safeThreshold = 2;
        e.logChunk = 5_000;
    }

    function _verify(Verify.Expect memory e) internal {
        verifyScript.feed(vm.getRecordedLogs());
        verifyScript.verify(e);
    }

    function _verifyFails(Verify.Expect memory e, string memory message) internal {
        verifyScript.feed(vm.getRecordedLogs());
        vm.expectRevert(bytes(message));
        verifyScript.verify(e);
    }

    function _cleanup() internal {
        vm.removeDir(dir, true);
    }
}
