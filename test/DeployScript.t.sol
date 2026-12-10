// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond} from "../src/InviteBond.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {MockU} from "../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {Deploy} from "../script/Deploy.s.sol";
import {Verify} from "../script/Verify.s.sol";
import {ScriptBase, MockUSDC, EtchableRegistry, DeployAt} from "./ScriptBase.t.sol";

/// @notice script/Deploy.s.sol: the order of spec §4.6 and the findings of the security design it answers
///         (V-1, V-5, V-6, V-7, V-11, V-13). The two V- tests that open the file are the regressions of
///         `DeployScriptPoC.t.sol`: they used to show the flaw and now assert that it is gone.
contract DeployScriptTest is ScriptBase {
    // ------------------------------------------------------------------
    // V-1: hand over first, fund afterwards
    // ------------------------------------------------------------------

    /// The script ends with the hand-over started and only the minimum stake in; the rest arrives after the
    /// timelock owns both contracts and the verification has passed, and the deployer key never touches it.
    function test_V1_deployerNeverOwnsAFundedSystem() public {
        _deployMainnet("deploy-v1");

        assertEq(pool.owner(), deployerKey, "the deployer is still the owner when the script ends");
        assertEq(treasury.owner(), deployerKey);
        assertEq(pool.pendingOwner(), d.timelock, "but the hand-over has been started");
        assertEq(treasury.pendingOwner(), d.timelock);
        assertEq(pool.freeBacking(d.rootId), 100 * U, "and all it could take is the 100 U it staked itself");
        assertEq(usdc.balanceOf(d.pool), 101 * U, "the seed and the minimum stake, nothing else");
        assertEq(usdc.balanceOf(d.treasury), 0);
        assertEq(timelock.getMinDelay(), 48 hours);

        _handOver();
        Verify.Expect memory e = _expect();
        (e.checkBacking, e.backingUnits) = (true, 100);
        _verify(e);

        // step 15: the funding wallet sends the rest straight to the treasury and anyone sweeps
        usdc.mint(funder, 1_900 * U);
        vm.prank(funder);
        usdc.transfer(d.treasury, 1_900 * U);
        vm.prank(stranger);
        treasury.sweep();
        assertEq(pool.freeBacking(d.rootId), 2_000 * U, "funded");
        e.backingUnits = 2_000;
        _verify(e);

        // what the proof of concept did with a funded system: all of it reverts now
        bytes memory notOwner = abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, deployerKey);
        vm.startPrank(deployerKey);
        vm.expectRevert(notOwner);
        treasury.setGuardian(stranger);
        vm.expectRevert(notOwner);
        treasury.setInviter(stranger, true);
        vm.expectRevert(notOwner);
        pool.transferOwnership(stranger);
        vm.expectRevert(notOwner);
        pool.setDepositor(stranger, true);
        vm.expectRevert(CreditPool.NotGuardian.selector);
        pool.unpause();
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, deployerKey));
        treasury.retire(1);
        vm.stopPrank();
        assertEq(usdc.balanceOf(deployerKey), 0, "the deployer key held 101 U in all and none of the 1,900");
        _cleanup();
    }

    function test_V1_handoverCannotBeSkippedOffLocal() public {
        _mainnet("deploy-v1-skip");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        in_.transferOwnership = false;
        _deployFails(in_, "Deploy: the hand-over is mandatory on this chain; unset TRANSFER_OWNERSHIP");
    }

    function test_V1_onlyTheMinimumStakeGoesInBeforeTheHandover() public {
        _mainnet("deploy-v1-fund");
        usdc.mint(deployerKey, 1_900 * U);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        in_.fundUnits = 2_000;
        _deployFails(in_, "Deploy: FUND must be 100 on this chain; the rest is sent after the hand-over and the verification");
    }

    // ------------------------------------------------------------------
    // V-5: the chain decides the profile
    // ------------------------------------------------------------------

    /// Chain 56 with PROFILE mistyped as "Mainnet" used to deploy the testnet configuration without a word.
    function test_V5_mistypedProfileOnChain56() public {
        _mainnet("deploy-v5-mistyped");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();

        in_.profile = "Mainnet";
        _deployFails(in_, "Deploy: PROFILE Mainnet is not a profile (mainnet, testnet or local)");
        in_.profile = "prod";
        _deployFails(in_, "Deploy: PROFILE prod is not a profile (mainnet, testnet or local)");
        in_.profile = "testnet"; // a testnet environment file pointed at mainnet
        _deployFails(in_, "Deploy: PROFILE testnet but chain 56 is mainnet");
        in_.profile = "local"; // what an unset PROFILE means
        _deployFails(in_, "Deploy: PROFILE local but chain 56 is mainnet");
        assertFalse(vm.exists(string.concat(dir, "/56.draft.json")), "nothing was deployed");
    }

    function test_V5_profileMustMatchEveryChain() public {
        _start("deploy-v5-chains", 97);
        Deploy.Inputs memory in_ = _inputs();
        _deployFails(in_, "Deploy: PROFILE mainnet but chain 97 is testnet");
        vm.chainId(31_337);
        _deployFails(in_, "Deploy: PROFILE mainnet but chain 31337 is local");
    }

    /// Chain 56 gets spec §4.5, value by value. The numbers are written out here, not read from the script.
    function test_V5_chain56GetsTheMainnetValues() public {
        _deployMainnet("deploy-v5-mainnet");
        assertEq(timelock.getMinDelay(), 172_800, "timelock delay");
        assertEq(address(pool.asset()), USDC);
        assertEq(address(pool.registry()), REGISTRY_MAINNET);

        CreditPool.Params memory p = pool.getParams();
        assertEq(p.minLoan, 5 * U);
        assertEq(p.maxLoan, 25 * U);
        assertEq(p.minTerm, 1 days);
        assertEq(p.maxTerm, 30 days);
        assertEq(p.grace, 3 days);
        assertEq(p.minScoreTerm, 7 days);
        assertEq(p.feeBps, 100);
        assertEq(p.sponsorFeeBps, 2500);
        assertEq(p.protocolFeeBps, 2500);
        assertEq(p.minStake, 100 * U);
        assertEq(p.maxUtilizationBps, 10_000);
        assertEq(p.keeperBounty, 0);
        assertEq(pool.depositCap(), 5_000 * U);
        assertFalse(pool.openDeposits());
        assertTrue(pool.depositor(d.treasury));

        TreasurySponsor.Rules memory r = treasury.rules();
        assertEq(r.reserveBps, 0);
        assertEq(r.firstLine, 5 * U);
        assertEq(r.secondLine, 25 * U);
        assertEq(r.epochLength, 7 days);
        assertEq(r.minSeasoning, 14 days);
        assertEq(r.minQualified, 3);
        assertEq(r.minScore, 100);
        assertEq(r.idleAfter, 30 days);
        assertEq(treasury.epochCap(), 200 * U);
        assertEq(treasury.trustCap(), 100 * U);
        assertEq(treasury.raiseCap(), 100 * U);

        InviteBond bond = InviteBond(d.bond);
        assertEq(bond.amount(), 5 * U);
        assertEq(bond.unusedAfter(), 345_600, "4 days");
        assertEq(bond.beneficiary(), address(safe));
        assertEq(pool.guardian(), address(safe));
        assertEq(treasury.guardian(), address(safe));
        assertEq(treasury.feeSink(), address(safe));
        _cleanup();
    }

    /// Chain 97 gets spec §12.3, and the same mandatory hand-over.
    function test_V5_chain97GetsTheTestnetValues() public {
        _start("deploy-v5-testnet", 97);
        MockU token = new MockU();
        token.mint(deployerKey, 101 * U);
        EtchableRegistry reg = new EtchableRegistry();
        Deploy.Inputs memory in_ = _inputs();
        in_.profile = "testnet";
        in_.asset = address(token);
        in_.registry = address(reg);
        in_.rootId = reg.register(deployScript.predictFor("testnet", in_.asset, in_.registry));
        _deploy(in_);

        assertEq(timelock.getMinDelay(), 0);
        CreditPool.Params memory p = pool.getParams();
        assertEq(p.minTerm, 1 hours);
        assertEq(p.grace, 1 days);
        assertEq(p.minScoreTerm, 20 minutes);
        TreasurySponsor.Rules memory r = treasury.rules();
        assertEq(r.minSeasoning, 1 hours);
        assertEq(r.minScore, 50);
        assertEq(r.idleAfter, 2 hours);
        assertEq(InviteBond(d.bond).unusedAfter(), 1 hours);
        assertEq(pool.pendingOwner(), d.timelock, "hand-over started");
        assertEq(treasury.pendingOwner(), d.timelock);
        assertEq(pool.freeBacking(d.rootId), 100 * U);

        _handOver();
        _verify(_expect());
        _cleanup();
    }

    function test_V5_safeMustBeAContractOffLocal() public {
        _mainnet("deploy-v5-safe");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();

        in_.safe = makeAddr("a Safe that is a plain address");
        _deployFails(in_, "Deploy: SAFE has no code on this chain");
        in_.safe = address(0);
        _deployFails(in_, "Deploy: SAFE is zero");
        vm.etch(deployerKey, hex"00");
        in_.safe = deployerKey;
        _deployFails(in_, "Deploy: SAFE is the deployer");
        // a plain key that delegated to a contract has 23 bytes of code and is still a single key
        in_.safe = makeAddr("a delegated account");
        vm.etch(in_.safe, abi.encodePacked(hex"ef0100", address(safe)));
        _deployFails(in_, "Deploy: SAFE is an EIP-7702 delegated account, not a contract");
    }

    function test_V5_keysMustBeSetAndDistinctOffLocal() public {
        _mainnet("deploy-v5-keys");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();

        in_.keeper = address(0);
        _deployFails(in_, "Deploy: INVITER or KEEPER is zero");
        in_.keeper = inviter;
        _deployFails(in_, "Deploy: INVITER and KEEPER are the same key");
        in_.keeper = keeper;
        in_.inviter = deployerKey;
        _deployFails(in_, "Deploy: INVITER is the deployer");
        in_.inviter = inviter;
        in_.keeper = deployerKey; // would keep raise, trim and closeTransferred after the hand-over
        _deployFails(in_, "Deploy: KEEPER is the deployer");
        in_.keeper = keeper;
        in_.commit = "c3e8b3c";
        _deployFails(in_, "Deploy: COMMIT must be the 40-hex source commit (git rev-parse HEAD)");
    }

    // ------------------------------------------------------------------
    // V-6: the mainnet asset is USDC
    // ------------------------------------------------------------------

    function test_V6_mainnetAssetIsUsdc() public {
        _mainnet("deploy-v6");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();

        in_.asset = 0xcE24439F2D9C6a2289F741120FE202248B666666; // $U, what the script used to pin
        _deployFails(in_, "Deploy: the asset on chain 56 is USDC");
        in_.asset = address(0);
        in_.registry = address(new MockIdentityRegistry());
        _deployFails(in_, "Deploy: the registry on chain 56 is fixed");
        in_.registry = address(0);

        vm.etch(USDC, address(new MockUSDC(1)).code);
        _deployFails(in_, "Deploy: asset name");
        vm.etch(USDC, address(new MockUSDC(2)).code);
        _deployFails(in_, "Deploy: asset symbol");
        vm.etch(USDC, address(new MockUSDC(3)).code);
        _deployFails(in_, "Deploy: asset decimals");
        vm.etch(USDC, "");
        _deployFails(in_, "Deploy: no code at the asset");
    }

    // ------------------------------------------------------------------
    // V-7: seed() already called by someone else
    // ------------------------------------------------------------------

    function test_V7_seedAlreadyCalledIsTolerated() public {
        _start("deploy-v7", 31_337);
        MockU token = new MockU();
        CreditPool fresh = _unseededPool(token);

        token.mint(stranger, U);
        vm.startPrank(stranger);
        token.approve(address(fresh), U);
        fresh.seed(); // in front of the script
        vm.stopPrank();
        vm.expectRevert(CreditPool.AlreadySeeded.selector);
        fresh.seed(); // what the script's own seed() used to hit

        token.mint(address(deployScript), U);
        deployScript.seed(fresh);
        assertTrue(fresh.seeded());
        assertEq(token.balanceOf(address(deployScript)), U, "the script paid nothing and went on");

        CreditPool other = _unseededPool(token);
        deployScript.seed(other);
        assertTrue(other.seeded(), "seeds when nobody has");
        assertEq(token.balanceOf(address(deployScript)), 0);
        assertEq(other.shares(other.DEAD()), U);
    }

    function _unseededPool(MockU token) internal returns (CreditPool) {
        CreditPool.Params memory p = CreditPool.Params(5 * U, 25 * U, 1 days, 30 days, 3 days, 7 days, 100, 2500, 2500, 100 * U, 10_000, 0);
        bytes memory init = abi.encodeCall(
            CreditPool.initialize,
            (IERC20(address(token)), IERC8004Identity(address(new MockIdentityRegistry())), address(this), address(safe), p)
        );
        return CreditPool(address(new TransparentUpgradeableProxy(address(new CreditPool()), address(this), init)));
    }

    // ------------------------------------------------------------------
    // Step 12: the root's backing is what the deployer staked, or less than one unit above it
    // ------------------------------------------------------------------

    /// Once the root identity sits at the treasury's future address, that address is public, and sweep() stakes
    /// whatever the treasury holds. One wei sent there must not stop the deployment.
    function test_dustAtTheTreasuryAddressDoesNotStopTheDeployment() public {
        _mainnet("deploy-dust");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        usdc.mint(registry.ownerOf(in_.rootId), 1);
        _deploy(in_);
        assertEq(pool.freeBacking(d.rootId), 100 * U + 1, "the deployer's 100 U and the stranger's wei");
        _cleanup();
    }

    /// A whole unit is not dust: the treasury was funded before the hand-over, which the order of spec §4.6 forbids.
    function test_aWholeUnitAtTheTreasuryAddressStopsTheDeployment() public {
        _mainnet("deploy-not-dust");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        usdc.mint(registry.ownerOf(in_.rootId), U);
        _deployFails(in_, "Deploy: backing");
    }

    /// The edges of the range, on one deployment that staked exactly 100 U.
    function test_backingRangeIsFromTheStakeToLessThanOneUnitAbove() public {
        _deployMainnet("deploy-backing-range");
        assertEq(pool.freeBacking(d.rootId), 100 * U);
        deployScript.checkRoot(d, 100 * U); // exactly the stake
        deployScript.checkRoot(d, 99 * U + 1); // one wei less than a unit above
        vm.expectRevert(bytes("Deploy: backing"));
        deployScript.checkRoot(d, 99 * U); // a whole unit above
        vm.expectRevert(bytes("Deploy: backing"));
        deployScript.checkRoot(d, 100 * U + 1); // one wei short
        _cleanup();
    }

    // ------------------------------------------------------------------
    // V-13: predict(), and the record
    // ------------------------------------------------------------------

    function test_V13_predictNamesTheTreasuryAddress() public {
        _mainnet("deploy-v13-predict");
        address predicted = deployScript.predictFor("mainnet", address(0), address(0));
        assertEq(predicted.code.length, 0, "nothing there yet");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = registry.register(predicted);
        _deploy(in_);
        assertEq(d.treasury, predicted);
        assertEq(registry.ownerOf(d.rootId), d.treasury);
        assertEq(treasury.agentId(), d.rootId);
        _cleanup();
    }

    function test_V13_predictOnALocalChain() public {
        _start("deploy-v13-predict-local", 3_133_711);
        address predicted = deployScript.predictFor("local", address(0), address(0));
        Deploy.Inputs memory in_ = _inputs();
        in_.profile = "local";
        d = deployScript.deploy(in_);
        assertEq(d.treasury, predicted);
        _cleanup();
    }

    function test_V13_rootMustAlreadySitAtThePredictedAddress() public {
        _mainnet("deploy-v13-root");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = registry.register(stranger);
        _deployFails(in_, "Deploy: ROOT_ID is not held by the treasury's future address; see predict()");
    }

    /// The run itself leaves a draft, not the record; record() writes the record from what is on chain, with the
    /// library, the commit and every code hash (V-11).
    function test_V13_recordIsWrittenByRecordFromTheChain() public {
        _mainnet("deploy-v13-record");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        string memory path = string.concat(dir, "/56.json");
        string memory draft = string.concat(dir, "/56.draft.json");

        d = deployScript.deploy(in_);
        assertFalse(vm.exists(path), "deploy() does not write the record");
        assertTrue(vm.exists(draft));

        deployScript.record();
        assertFalse(vm.exists(draft), "the draft became the record");
        string memory json = vm.readFile(path);
        assertEq(vm.parseJsonUint(json, ".chainId"), 56);
        assertEq(vm.parseJsonString(json, ".commit"), COMMIT);
        assertEq(vm.parseJsonAddress(json, ".deployer"), deployerKey);
        assertEq(vm.parseJsonAddress(json, ".pool"), d.pool);
        assertEq(vm.parseJsonAddress(json, ".treasury"), d.treasury);
        assertEq(vm.parseJsonAddress(json, ".timelock"), d.timelock);
        assertEq(vm.parseJsonUint(json, ".rootId"), d.rootId);
        assertEq(vm.parseJsonUint(json, ".startBlock"), 1_000);

        address lib = vm.parseJsonAddress(json, ".poolLib");
        assertEq(lib, d.poolLib);
        assertGt(lib.code.length, 0, "PoolLib is a deployed library");
        assertEq(vm.parseJsonBytes32(json, ".codehash.poolLib"), lib.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.poolImpl"), d.poolImpl.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.pool"), d.pool.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.treasuryImpl"), d.treasuryImpl.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.treasury"), d.treasury.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.bond"), d.bond.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.lens"), d.lens.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.timelock"), d.timelock.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.poolProxyAdmin"), d.poolProxyAdmin.codehash);
        assertEq(vm.parseJsonBytes32(json, ".codehash.treasuryProxyAdmin"), d.treasuryProxyAdmin.codehash);
        _cleanup();
    }

    function test_V13_existingRecordIsNeverReplaced() public {
        _deployMainnet("deploy-v13-keep");
        string memory path = string.concat(dir, "/56.json");
        string memory before = vm.readFile(path);

        usdc.mint(deployerKey, 101 * U);
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        _deployFails(in_, string.concat("Deploy: ", path, " already exists"));

        vm.writeFile(string.concat(dir, "/56.draft.json"), before); // a draft from some later run
        vm.expectRevert(bytes(string.concat("Deploy: ", path, " already exists")));
        deployScript.record();
        assertEq(vm.readFile(path), before, "untouched");
        _cleanup();
    }

    /// A broadcast that stopped half way leaves a draft that record() refuses.
    function test_V13_recordRefusesABroadcastThatDidNotFinish() public {
        _mainnet("deploy-v13-half");
        Deploy.Inputs memory in_ = _inputs();
        in_.rootId = _rootAtPredictedAddress();
        d = deployScript.deploy(in_);
        string memory path = string.concat(dir, "/56.json");

        uint256 snap = vm.snapshotState();
        vm.prank(deployerKey);
        CreditPool(d.pool).transferOwnership(address(0)); // as if the last transactions were never mined
        vm.expectRevert(bytes("Deploy: the pool's hand-over has not been started"));
        deployScript.record();
        vm.revertToState(snap);

        vm.etch(d.lens, "");
        vm.expectRevert(bytes(string.concat("Deploy: no code on chain at lens ", vm.toString(d.lens))));
        deployScript.record();
        assertFalse(vm.exists(path), "no record");

        vm.removeFile(string.concat(dir, "/56.draft.json"));
        vm.expectRevert(
            bytes(string.concat("Deploy: no draft at ", dir, "/56.draft.json; a broadcast run writes it"))
        );
        deployScript.record();
        _cleanup();
    }

    // ------------------------------------------------------------------
    // run(): the environment
    // ------------------------------------------------------------------

    /// @dev The only test that sets the deployment's environment variables: the process environment is shared.
    function test_runReadsTheEnvironment() public {
        _start("deploy-env", 3_133_712);
        vm.setEnv("PROFILE", "local");
        vm.setEnv("SAFE", vm.toString(address(safe)));
        vm.setEnv("INVITER", vm.toString(inviter));
        vm.setEnv("KEEPER", vm.toString(keeper));
        vm.setEnv("FUND", "250");
        vm.setEnv("TRANSFER_OWNERSHIP", "true");
        vm.setEnv("COMMIT", COMMIT);

        d = deployScript.run();
        pool = CreditPool(d.pool);
        treasury = TreasurySponsor(d.treasury);
        assertEq(pool.guardian(), address(safe));
        assertTrue(treasury.inviters(inviter));
        assertEq(treasury.keeper(), keeper);
        assertEq(pool.freeBacking(d.rootId), 250 * U, "FUND");
        assertEq(pool.pendingOwner(), d.timelock, "TRANSFER_OWNERSHIP");
        assertEq(TimelockController(payable(d.timelock)).getMinDelay(), 0);
        assertEq(vm.parseJsonString(vm.readFile(string.concat(dir, "/3133712.draft.json")), ".commit"), COMMIT);
        _cleanup();
    }

    function test_localDefaultsLeaveTheDeployerInCharge() public {
        _start("deploy-local", 3_133_713);
        Deploy.Inputs memory in_;
        in_.profile = "local";
        in_.safe = makeAddr("a plain address is fine on a local chain");
        in_.inviter = inviter;
        in_.keeper = keeper;
        in_.fundUnits = 2_000;
        d = deployScript.deploy(in_);
        assertEq(CreditPool(d.pool).pendingOwner(), address(0), "no hand-over unless asked for");
        assertEq(CreditPool(d.pool).freeBacking(d.rootId), 2_000 * U);
        deployScript.record();
        assertTrue(vm.exists(string.concat(dir, "/3133713.json")), "a local record needs no hand-over");
        _cleanup();
    }
}
