// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ITransparentUpgradeableProxy, ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {ScoreLib} from "../src/libraries/ScoreLib.sol";
import {Base} from "./Base.t.sol";

/// @notice A pool implementation with one storage variable appended, for the upgrade test (CT-20).
contract CreditPoolNext is CreditPool {
    uint256 public extra;

    function setExtra(uint256 v) external {
        extra = v;
    }
}

/// @notice A treasury implementation with one storage variable appended (CT-20b).
contract TreasurySponsorNext is TreasurySponsor {
    uint256 public extra;
}

contract CreditTest is Base {
    uint256 internal constant ALICE = 0xA1;
    uint256 internal constant BOB = 0xB0B;

    // ------------------------------------------------------------------
    // Deployment
    // ------------------------------------------------------------------

    function test_deploymentState() public view {
        assertTrue(pool.getAgent(rootId).isRoot);
        assertEq(pool.hook(rootId), address(treasury));
        assertEq(pool.freeBacking(rootId), 2_000 * U);
        TreasurySponsor.Rules memory r = treasury.rules();
        assertEq(r.reserveBps, 0);
        assertEq(r.secondLine, 25 * U);
        assertEq(treasury.epochCap(), 200 * U);
        assertEq(treasury.trustCap(), 100 * U);
        assertEq(treasury.raiseCap(), 100 * U);
        assertEq(pool.UNIT(), U);
    }

    function test_implementationsCannotBeInitialized() public {
        CreditPool impl = new CreditPool();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(IERC20(address(u)), IERC8004Identity(address(registry)), address(this), safe, _poolParams());
        TreasurySponsor timpl = new TreasurySponsor();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        timpl.initialize(pool, address(this), safe, safe, bond, _rules(), 1, 1, 1);
    }

    // ------------------------------------------------------------------
    // Fees and score (CT-1, CT-2)
    // ------------------------------------------------------------------

    function test_feeExample() public {
        (uint256 id,) = _newAgent(ALICE);
        (uint256 fee, uint256 sponsorCut, uint256 reserveCut, uint256 premium) = pool.quoteFee(id, 5 * U, 14 days);
        assertEq(fee, 23333333333333333);
        assertEq(sponsorCut, 5833333333333333);
        assertEq(reserveCut, 5833333333333333);
        assertEq(premium, 0);
        assertEq(fee - sponsorCut - reserveCut, 11666666666666667);
    }

    function test_scoreExamples() public pure {
        ScoreLib.Inputs memory i = ScoreLib.Inputs({
            defaulted: false,
            qualifiedRepaid: 3,
            dollarSecondsRepaid: 3 * 5 * U * 7 days,
            backing: 5 * U,
            childrenDefaulted: 0,
            ageSeconds: 21 days,
            unit: U
        });
        assertEq(ScoreLib.score(i), 113);
        i.ageSeconds = 14 days;
        assertEq(ScoreLib.score(i), 99);
    }

    // ------------------------------------------------------------------
    // Lines, borrows, repayments
    // ------------------------------------------------------------------

    function test_unbondedLine_borrowAndRepay() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        assertEq(pool.getAgent(id).delegatedIn, 5 * U);
        assertEq(treasury.lineOwner(id), alice);
        assertFalse(treasury.lineBonded(id));
        assertEq(treasury.trustedThisEpoch(), 5 * U);
        assertEq(treasury.vouchedThisEpoch(), 5 * U);

        uint256 loanId = _borrow(id, alice, 5 * U, 14 days);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        _repay(loanId, alice);
        CreditPool.Agent memory a = pool.getAgent(id);
        assertEq(a.qualifiedRepaid, 1);
        assertEq(a.principalOut, 0);
    }

    function test_bondedLine_requiresOwnBond() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id, alice, 5 * U, true, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, ALICE);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.BondRequired.selector, id));
        treasury.firstLine(id, 5 * U, true, expiry, inv, c, sig);

        _bond(id, alice);
        treasury.firstLine(id, 5 * U, true, expiry, inv, c, sig);
        assertTrue(treasury.lineBonded(id));
        assertEq(treasury.trustedThisEpoch(), 0, "bonded lines do not use trustCap");
        _borrow(id, alice, 5 * U, 8 days);
    }

    function test_bondedLaneOnlyFirstTier() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _bond(id, alice);
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id, alice, 25 * U, true, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, ALICE);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.BadAmount.selector, 25 * U));
        treasury.firstLine(id, 25 * U, true, expiry, inv, c, sig);
    }

    // E-34a: an invite reviewed for one owner cannot be redeemed after the agent changes hands
    function test_inviteBoundToOwner() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id, alice, 5 * U, false, expiry);
        address bob = vm.addr(BOB);
        vm.prank(alice);
        registry.transferFrom(alice, bob, id);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, BOB);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        treasury.firstLine(id, 5 * U, false, expiry, inv, c, sig);
    }

    // E-34b: an unbonded line is refused while a previous owner's bond sits on the agent
    function test_staleBondRefused() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _bond(id, alice);
        address bob = vm.addr(BOB);
        vm.prank(alice);
        registry.transferFrom(alice, bob, id);
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id, bob, 5 * U, false, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, BOB);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.StaleBond.selector, id, alice));
        treasury.firstLine(id, 5 * U, false, expiry, inv, c, sig);

        // once the old bond is released, the new owner gets the line
        vm.warp(vm.getBlockTimestamp() + 4 days);
        bond.release(id);
        expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        inv = _invite(id, bob, 5 * U, false, expiry);
        (c, sig) = _consent(id, BOB);
        treasury.firstLine(id, 5 * U, false, expiry, inv, c, sig);
        assertEq(treasury.lineOwner(id), bob);
    }

    function test_trustCapAndEpochRoll() public {
        // 20 unbonded lines of 5 U use the whole 100 U trustCap
        for (uint256 k = 0; k < 20; k++) {
            (uint256 id,) = _newAgent(0x1000 + k);
            _open(id, 0x1000 + k, 5 * U, false);
        }
        assertEq(treasury.trustRoom(), 0);
        (uint256 id21, address o21) = _newAgent(0x2000);
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id21, o21, 5 * U, false, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id21, 0x2000);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.TrustCapReached.selector, 5 * U, 0));
        treasury.firstLine(id21, 5 * U, false, expiry, inv, c, sig);

        // the bonded lane still has epochCap room
        _bond(id21, o21);
        _open(id21, 0x2000, 5 * U, true);

        // a new epoch empties the counters
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertEq(treasury.trustRoom(), 100 * U);
        (uint256 id22,) = _newAgent(0x2001);
        _open(id22, 0x2001, 5 * U, false);
    }

    // CT-15b: caps live outside Rules; only the guardian lowers them at once
    function test_capsIndependentOfRules() public {
        vm.prank(safe);
        treasury.lowerCaps(50 * U, 10 * U, 0);
        treasury.setRules(_rules()); // a queued setRules executing later
        assertEq(treasury.epochCap(), 50 * U);
        assertEq(treasury.trustCap(), 10 * U);
        assertEq(treasury.raiseCap(), 0);

        vm.prank(safe);
        vm.expectRevert(TreasurySponsor.CapNotLower.selector);
        treasury.lowerCaps(60 * U, 10 * U, 0);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, keeper));
        treasury.lowerCaps(0, 0, 0);
    }

    // ------------------------------------------------------------------
    // Changes of hands
    // ------------------------------------------------------------------

    function test_transferBlocksBorrowAndKeeperCloses() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        address bob = vm.addr(BOB);
        vm.prank(alice);
        registry.transferFrom(alice, bob, id);

        (uint256 fee,,,) = pool.quoteFee(id, 5 * U, 8 days);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.BorrowBlockedByBacker.selector, rootId));
        pool.borrow(id, 5 * U, 8 days, bob, fee);

        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, address(this)));
        treasury.closeTransferred(id);

        vm.prank(keeper);
        treasury.closeTransferred(id);
        assertEq(pool.getAgent(id).sponsor, 0);
        assertEq(pool.getAgent(id).delegatedIn, 0);
    }

    function test_closeTransferredRefusesUnchangedOwner() public {
        (uint256 id,) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.OwnerUnchanged.selector, id));
        treasury.closeTransferred(id);
    }

    // ------------------------------------------------------------------
    // Raise and trim
    // ------------------------------------------------------------------

    function _buildRecord(uint256 id, address owner) internal {
        for (uint256 k = 0; k < 3; k++) {
            uint256 loanId = _borrow(id, owner, 5 * U, 8 days);
            vm.warp(vm.getBlockTimestamp() + 7 days);
            _repay(loanId, owner);
        }
    }

    function test_raiseKeeperOnlyAfterRecord() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        _buildRecord(id, alice); // day 21: score 113, three qualified loans
        assertEq(lens.score(id), 113);
        assertTrue(treasury.eligibleForRaise(id));

        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, address(this)));
        treasury.raise(id);

        vm.prank(keeper);
        treasury.raise(id);
        assertEq(pool.getAgent(id).delegatedIn, 25 * U);
        assertEq(treasury.raisedThisEpoch(), 20 * U);
    }

    function test_raiseNotEligibleAfterTransfer() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        _buildRecord(id, alice);
        vm.prank(alice);
        registry.transferFrom(alice, vm.addr(BOB), id);
        assertFalse(treasury.eligibleForRaise(id));
    }

    function test_trimPartialThenFullAndKeepsLineAt() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 25 * U, false); // unbonded second tier (work record lane)
        uint64 openedAt = treasury.lineAt(id);
        uint256 loanId = _borrow(id, alice, 20 * U, 8 days);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        vm.prank(keeper);
        treasury.trim(id); // only the undrawn 5 U can go
        assertEq(pool.getAgent(id).delegatedIn, 20 * U);
        assertEq(treasury.lineAt(id), openedAt, "trim must not refresh lineAt");

        _repay(loanId, alice);
        vm.prank(keeper);
        treasury.trim(id);
        assertEq(pool.getAgent(id).delegatedIn, 5 * U);

        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NothingToTrim.selector, id));
        treasury.trim(id);
    }

    // ------------------------------------------------------------------
    // Defaults and pause
    // ------------------------------------------------------------------

    function test_defaultBurnsTreasurySharesAndSlashesBond() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _bond(id, alice);
        _open(id, ALICE, 5 * U, true);
        uint256 loanId = _borrow(id, alice, 5 * U, 7 days);
        uint256 backingBefore = pool.backing(rootId);
        uint256 priceBefore = pool.convertToAssets(1e18);

        CreditPool.Loan memory l = pool.getLoan(loanId);
        vm.warp(l.defaultableAt);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.LoanNotDue.selector, loanId, l.defaultableAt));
        pool.markDefault(loanId);

        vm.warp(l.defaultableAt + 1);
        pool.markDefault(loanId);
        assertTrue(pool.getAgent(id).defaulted);
        assertEq(pool.ownerDefaults(alice), 1);
        assertLt(pool.backing(rootId), backingBefore);
        assertGe(pool.convertToAssets(1e18), priceBefore, "share price never falls");
        assertEq(pool.totalBadDebt(), 0);

        uint256 safeBefore = u.balanceOf(safe);
        bond.slash(id);
        assertEq(u.balanceOf(safe) - safeBefore, 5 * U);
    }

    // CT-5
    function test_markDefaultStopsWhilePaused() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        uint256 loanId = _borrow(id, alice, 5 * U, 7 days);
        vm.warp(pool.getLoan(loanId).defaultableAt + 1);
        vm.prank(safe);
        pool.pause();
        vm.expectRevert(CreditPool.Paused.selector);
        pool.markDefault(loanId);
        // repayment still works while paused
        _repay(loanId, alice);
        assertEq(uint8(pool.getLoan(loanId).status), uint8(CreditPool.LoanStatus.Repaid));
    }

    // CT-15e
    function test_freezeWithoutLoanEndsSponsorship() public {
        (uint256 id,) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        vm.prank(safe);
        treasury.freeze(id);
        CreditPool.Agent memory a = pool.getAgent(id);
        assertEq(a.sponsor, 0);
        assertFalse(a.frozen);
        assertEq(a.delegatedIn, 0);
    }

    function test_freezeWithLoanStopsBorrowsUntilClosed() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 25 * U, false);
        uint256 loanId = _borrow(id, alice, 5 * U, 8 days);
        vm.prank(safe);
        treasury.freeze(id);
        CreditPool.Agent memory a = pool.getAgent(id);
        assertTrue(a.frozen);
        assertEq(a.delegatedIn, 5 * U, "undrawn part returned");
        _repay(loanId, alice);
        assertEq(pool.getAgent(id).sponsor, 0);
    }

    // ------------------------------------------------------------------
    // Deposits and sweep (CT-3, CT-4, CT-15c)
    // ------------------------------------------------------------------

    function test_depositAllowlist() public {
        address stranger = makeAddr("stranger");
        u.mint(stranger, 10 * U);
        vm.startPrank(stranger);
        u.approve(address(pool), 10 * U);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotDepositor.selector, stranger));
        pool.deposit(10 * U, stranger, 0);
        vm.stopPrank();
    }

    function test_depositCapExactAndOver() public {
        pool.setDepositor(address(this), true);
        uint256 room = pool.depositCap() - pool.totalAssets();
        u.mint(address(this), room + 1);
        u.approve(address(pool), room + 1);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.CapExceeded.selector, room + 1, pool.depositCap()));
        pool.deposit(room + 1, address(this), 0);
        pool.deposit(room, address(this), 0);
        assertEq(pool.totalAssets(), pool.depositCap());
    }

    function test_sweepStakesOnlyCapRoom() public {
        pool.setDepositCap(pool.totalAssets() + 100 * U);
        u.mint(address(treasury), 500 * U); // anyone can send funds here
        (, uint256 toStake) = treasury.sweep();
        assertEq(toStake, 100 * U);
        assertEq(treasury.pendingStake(), 400 * U);
        // a second sweep with no room does not revert
        (, toStake) = treasury.sweep();
        assertEq(toStake, 0);
        assertEq(treasury.pendingStake(), 400 * U);
    }

    // ------------------------------------------------------------------
    // Upgrades (CT-20, CT-20b). CT-20 in full, with fields appended to `getAgent`'s `Agent` and a defaulted loan on
    // the books: test/PoolUpgrade.t.sol
    // ------------------------------------------------------------------

    function test_poolUpgradeKeepsStateAndBondReadsIt() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _bond(id, alice);
        _open(id, ALICE, 5 * U, true);
        uint256 loanId = _borrow(id, alice, 5 * U, 8 days);
        uint256 shares = pool.totalShares();
        uint256 backing = pool.backing(rootId);

        CreditPoolNext next = new CreditPoolNext();
        vm.prank(timelock);
        ProxyAdmin(_proxyAdmin(address(pool))).upgradeAndCall(
            ITransparentUpgradeableProxy(address(pool)), address(next), ""
        );

        assertEq(pool.totalShares(), shares);
        assertEq(pool.backing(rootId), backing);
        assertEq(pool.getLoan(loanId).agentId, id);
        CreditPoolNext(address(pool)).setExtra(7);
        assertEq(CreditPoolNext(address(pool)).extra(), 7);
        // the bond, deployed before the upgrade, still reads the pool correctly
        assertFalse(bond.releasable(id), "loan open: bond stays");
        _repay(loanId, alice);
        assertEq(lens.score(id) > 0, true);
    }

    function test_treasuryUpgradeKeepsState() public {
        (uint256 id,) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        address ownerBefore = treasury.lineOwner(id);
        uint256 trusted = treasury.trustedThisEpoch();

        TreasurySponsorNext next = new TreasurySponsorNext();
        vm.prank(timelock);
        ProxyAdmin(_proxyAdmin(address(treasury))).upgradeAndCall(
            ITransparentUpgradeableProxy(address(treasury)), address(next), ""
        );

        assertEq(treasury.lineOwner(id), ownerBefore);
        assertEq(treasury.trustedThisEpoch(), trusted);
        assertEq(treasury.keeper(), keeper);
        assertTrue(treasury.inviters(inviter));
        assertEq(treasury.trustCap(), 100 * U);
    }
}
