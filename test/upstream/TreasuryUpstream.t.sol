// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Ported from Priors test/TreasurySponsorV5.t.sol (f1eca46, MIT) onto TreasuryUpstreamBase. Tests of removed features (move, seeded, v1
// import, the Pons escrow, the launch-token recipient) are dropped; the list is in the commit message. Tests whose
// outcome changes by design are marked [changed: <spec item>].

import {Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CreditPool, IBackerHook} from "../../src/CreditPool.sol";
import {TreasurySponsor} from "../../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../../src/InviteBond.sol";
import {MockU} from "../../src/mocks/MockU.sol";
import {IERC8004Identity} from "../../src/interfaces/IERC8004Identity.sol";
import {TreasuryV5Base} from "./TreasuryUpstreamBase.t.sol";

contract TreasurySponsorV5Test is TreasuryV5Base {
    uint256 constant ALT_PK = 0xA3; // the same person's second wallet, in the collusion tests
    address alt = vm.addr(ALT_PK);
    bytes32 constant HOOK_FAILED = keccak256("HookFailed(uint256,bytes4)");

    function setUp() public override {
        super.setUp();
        usdc.mint(alt, 10_000 * USDC);
        vm.startPrank(alt);
        usdc.approve(address(pool), type(uint256).max);
        usdc.approve(address(bond), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Raises have their own budget (audit 2026-10-10 M6)
    // ------------------------------------------------------------------

    /// Two raises to 25 in one week, with first lines capped at 20 a week: the raises spend the raise budget, never
    /// the first lines' room, so a newcomer's first line still opens right after them. On a shared cap the second
    /// raise reverted EpochCapReached, and with the cap at 40 both raises would have left nothing for first lines.
    function test_raises_neverSpendTheFirstLinesRoom() public {
        _funded();
        URules memory r = _rules();
        r.secondLine = 25 * USDC;
        r.epochCap = 20 * USDC;
        _applyRules(r);
        // two agents with a $5 line each, qualified for a raise (3 loans of 7 days, 21 days on the line)
        _firstLine(AGENT, AGENT_PK);
        _firstLine(AGENT2, AGENT2_PK);
        for (uint256 i = 0; i < 3; i++) {
            uint256 a = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
            uint256 b = _borrow(agentOp2, AGENT2, 5 * USDC, 7 days);
            vm.warp(vm.getBlockTimestamp() + 7 days);
            _repay(agentOp, a);
            _repay(agentOp2, b);
        }
        assertTrue(treasury.eligibleForRaise(AGENT) && treasury.eligibleForRaise(AGENT2), "both qualify");
        uint256 room = treasury.epochRoom();
        _raise(AGENT);
        _raise(AGENT2);
        assertEq(_line(AGENT), 25 * USDC);
        assertEq(_line(AGENT2), 25 * USDC);
        assertEq(treasury.epochRoom(), room, "the raises spent none of the first lines' room");
        // a newcomer's first line opens right after them
        vm.prank(agentOp);
        uint256 third = reg.register("ipfs://agent3");
        _firstLine(third, AGENT_PK);
        assertEq(_line(third), 5 * USDC);
        assertEq(treasury.epochRoom(), room - 5 * USDC);
    }

    /// The raise budget bounds what raised lines can add in a week: past it a raise reverts RaiseCapReached until the
    /// next epoch, and a budget of 0 stops raises. The owner sets it; nobody else can.
    function test_raiseCap_boundsRaisesPerEpoch() public {
        _funded();
        URules memory r = _rules();
        r.secondLine = 25 * USDC;
        _applyRules(r);
        _setRaiseCap(20 * USDC); // one raise of 20 a week
        vm.prank(anyone);
        vm.expectRevert();
        treasury.setCaps(0, 0, 1000 * USDC);
        _firstLine(AGENT, AGENT_PK);
        _firstLine(AGENT2, AGENT2_PK);
        for (uint256 i = 0; i < 3; i++) {
            uint256 a = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
            uint256 b = _borrow(agentOp2, AGENT2, 5 * USDC, 7 days);
            vm.warp(vm.getBlockTimestamp() + 7 days);
            _repay(agentOp, a);
            _repay(agentOp2, b);
        }
        _raise(AGENT);
        assertEq(treasury.raiseRoom(), 0);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.RaiseCapReached.selector, 20 * USDC, 0));
        _raise(AGENT2);
        // the next epoch: room again
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertEq(treasury.raiseRoom(), 20 * USDC);
        // a budget of 0 stops raises
        _setRaiseCap(0);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.RaiseCapReached.selector, 20 * USDC, 0));
        _raise(AGENT2);
        _setRaiseCap(20 * USDC);
        _raise(AGENT2);
        assertEq(_line(AGENT2), 25 * USDC);
    }

    // ------------------------------------------------------------------
    // move: an agent the previous treasury lined gets its first line here, bonded (2026-10-14)
    // ------------------------------------------------------------------

    // ------------------------------------------------------------------
    // The hook is in place before any line exists, and stays
    // ------------------------------------------------------------------

    /// Adopted but not yet a root: no hook, and no line can be opened. The sweep that enrolls the root sets the hook
    /// in the same call, at once (no 48 h queue). Nobody, the treasury's owner and the pool's timelock included, can
    /// move it afterwards.
    function test_hook_setByTheEnrollingSweep_beforeAnyLine() public {
        assertEq(pool.hook(TREASURY_ID), address(0), "adopted, not a root: no hook yet");
        bytes memory inv = _invite(AGENT, _far());
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotRoot.selector, TREASURY_ID));
        _fl(AGENT, _far(), inv, c, sig); // no line before the root, so none before the hook

        _creatorFees(400 * USDC);
        vm.expectEmit(address(pool));
        emit CreditPool.HookSet(TREASURY_ID, address(treasury));
        treasury.sweep();
        assertTrue(pool.getAgent(TREASURY_ID).isRoot);
        assertEq(pool.hook(TREASURY_ID), address(treasury), "the treasury is its root's hook");
        assertEq(pool.pendingHook(TREASURY_ID), address(0), "applied, not queued");
        assertEq(pool.hookEta(TREASURY_ID), 0);

        address[3] memory who = [owner, timelock, anyone];
        for (uint256 i = 0; i < who.length; i++) {
            vm.prank(who[i]);
            vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, who[i]));
            pool.setHook(TREASURY_ID, address(0));
            vm.prank(who[i]);
            vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, who[i]));
            pool.retireRoot(TREASURY_ID);
        }
        // later sweeps add stake and leave the hook alone
        _creatorFees(40 * USDC);
        treasury.sweep();
        assertEq(pool.hook(TREASURY_ID), address(treasury));
    }

    /// [changed: T-3, T-6] The answer needs a treasury line, and the borrowing owner must be the line's owner; then, as
    /// upstream: yes with no bond, yes for the depositor, no for anyone else.
    function test_canBorrow_readsTheBondAgainstTheOwnerAtBorrowTime() public {
        assertFalse(treasury.canBorrow(TREASURY_ID, AGENT, 5 * USDC, 7 days, 0, agentOp, agentOp, agentOp), "no line");
        _funded();
        _firstLine(AGENT, AGENT_PK);
        assertTrue(treasury.canBorrow(TREASURY_ID, AGENT, 5 * USDC, 7 days, 0, agentOp, agentOp, agentOp), "no bond");
        _deposit(agentOp, AGENT);
        assertTrue(treasury.canBorrow(TREASURY_ID, AGENT, 5 * USDC, 7 days, 0, agentOp, agentOp, agentOp), "depositor");
        assertFalse(
            treasury.canBorrow(TREASURY_ID, AGENT, 5 * USDC, 7 days, 0, agentOp, agentOp2, agentOp), "another owner"
        );
        // only `owner` counts: the caller (a delegate, a relayer) and the receiver do not
        assertTrue(treasury.canBorrow(TREASURY_ID, AGENT, 5 * USDC, 7 days, 0, anyone, agentOp, anyone));
        assertFalse(treasury.canBorrow(TREASURY_ID, AGENT, 5 * USDC, 7 days, 0, agentOp, anyone, agentOp));
        // and only for this treasury's own root
        assertFalse(treasury.canBorrow(TREASURY_ID + 99, AGENT, 5 * USDC, 7 days, 0, agentOp, agentOp, agentOp));
    }

    // ------------------------------------------------------------------
    // GHSA-w9xg, path 1: the line was open before the sale
    // ------------------------------------------------------------------

    function test_w9xg_lineOpenBeforeSale_buyerCannotBorrow_sellerBondComesBack() public {
        _funded();
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        uint256 sellerBefore = usdc.balanceOf(agentOp);
        uint256 buyerBefore = usdc.balanceOf(agentOp2);

        _sell(AGENT, agentOp, agentOp2);
        vm.prank(agentOp2);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 7 days, agentOp2, type(uint256).max);
        // a delegate of the buyer is refused the same way: the owner is what counts
        vm.prank(agentOp2);
        pool.setDelegate(AGENT, anyone);
        vm.prank(anyone);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 7 days, anyone, type(uint256).max);

        // the seller's bond is untouched, and the line is intact
        InviteBond.Bond memory b = bond.bonds(AGENT);
        assertEq(b.depositor, agentOp);
        assertEq(b.amount, BOND);
        assertEq(usdc.balanceOf(address(bond)), BOND);
        assertEq(_line(AGENT), 5 * USDC);
        assertEq(pool.getAgent(AGENT).activeLoans, 0);
        assertFalse(bond.slashable(AGENT));

        // the bond comes back to the seller by the bond's own path: the unused line is reclaimed, then released
        vm.warp(vm.getBlockTimestamp() + _idle());
        treasury.reclaim(AGENT);
        assertTrue(bond.releasable(AGENT));
        vm.prank(anyone);
        bond.release(AGENT);
        assertEq(usdc.balanceOf(agentOp), sellerBefore + BOND, "the seller got its bond back");
        assertEq(usdc.balanceOf(agentOp2), buyerBefore, "the buyer got nothing");
        assertEq(pool.getAgent(TREASURY_ID).delegatedOut, 0, "the treasury lost nothing");
        assertEq(pool.getAgent(TREASURY_ID).childrenDefaulted, 0);
    }

    // ------------------------------------------------------------------
    // GHSA-w9xg, path 2: the buyer redeems the seller's unused invite (the reporter's PoC, TrackTStaleBond)
    // ------------------------------------------------------------------

    /// [changed: T-4] The seller's invite names the seller: the buyer cannot redeem it at all (upstream opened the line
    /// and then refused the borrow). The seller's bond is untouched and comes home after the unused wait.
    function test_w9xg_buyerRedeemsSellersInvite_refused_sellerBondComesBack() public {
        _funded();
        _deposit(agentOp, AGENT);
        bytes memory inv = _invite(AGENT, _far()); // signed for the seller, who bonded
        uint256 sellerBefore = usdc.balanceOf(agentOp);
        _sell(AGENT, agentOp, agentOp2);

        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT2_PK);
        vm.prank(relayer);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, _far(), inv, c, sig);
        assertEq(_line(AGENT), 0);
        assertEq(bond.bonds(AGENT).depositor, agentOp, "the seller's bond is untouched");

        vm.warp(vm.getBlockTimestamp() + UNUSED);
        bond.release(AGENT);
        assertEq(usdc.balanceOf(agentOp), sellerBefore + BOND);
        assertEq(usdc.balanceOf(safe), 0);
    }

    // ------------------------------------------------------------------
    // The depositor, and a new owner with its own bond
    // ------------------------------------------------------------------

    /// The owner who posted the bond borrows as on v4, itself or through its delegate.
    function test_depositorBorrows_itselfOrThroughItsDelegate() public {
        _funded();
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        assertEq(pool.getLoan(loan).owner, agentOp);
        _repay(agentOp, loan);
        vm.prank(agentOp);
        pool.setDelegate(AGENT, anyone);
        loan = _borrow(anyone, AGENT, 5 * USDC, 7 days);
        assertEq(pool.getLoan(loan).owner, agentOp, "a delegate borrows for the depositor");
    }

    /// The buyer posts its own bond: the seller's comes back in the same transaction, the buyer borrows, and a default
    /// now forfeits the buyer's bond, not the seller's.
    function test_newOwnerPostsItsOwnBond_borrows_sellerRefunded() public {
        _funded();
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        _sell(AGENT, agentOp, agentOp2);
        vm.prank(agentOp2);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 7 days, agentOp2, type(uint256).max);

        uint256 sellerBefore = usdc.balanceOf(agentOp);
        uint256 buyerBefore = usdc.balanceOf(agentOp2);
        _deposit(agentOp2, AGENT);
        assertEq(usdc.balanceOf(agentOp), sellerBefore + BOND, "the seller got the old bond back");
        assertEq(usdc.balanceOf(agentOp2), buyerBefore - BOND);
        assertEq(bond.bonds(AGENT).depositor, agentOp2);
        // [changed: T-3] the buyer borrows only on its own line: the keeper closes the seller's, the buyer reopens
        vm.prank(agentOp2);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 7 days, agentOp2, type(uint256).max);
        vm.prank(keeper);
        treasury.closeTransferred(AGENT);
        _firstLine(AGENT, AGENT2_PK);

        uint256 loan = _borrow(agentOp2, AGENT, 5 * USDC, 7 days);
        assertEq(pool.getLoan(loan).owner, agentOp2);
        _default(loan);
        bond.slash(AGENT);
        assertEq(usdc.balanceOf(safe), BOND, "the buyer's bond covers the buyer's default");
        assertEq(usdc.balanceOf(agentOp), sellerBefore + BOND, "the seller is out of it");
        assertEq(pool.ownerDefaults(agentOp), 0);
        assertEq(pool.ownerDefaults(agentOp2), 1);
    }

    // ------------------------------------------------------------------
    // Self-transfer collusion: the reason the bond is not refunded on transfer
    // ------------------------------------------------------------------

    /// Bond, move the agent to one's own second wallet, borrow, default. The second wallet cannot borrow without a
    /// bond of its own; with one, its default forfeits it. The pair never ends with more USDG than it started with.
    function test_selfTransferCollusion_secondWalletNeedsItsOwnBond_netsNothing() public {
        _funded();
        uint256 start = usdc.balanceOf(agentOp) + usdc.balanceOf(alt);
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        _sell(AGENT, agentOp, alt);

        vm.prank(alt);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 30 days, alt, type(uint256).max);

        _deposit(alt, AGENT); // the first wallet's bond comes back, the second's goes in
        // [changed: T-3] the second wallet needs a line of its own too
        vm.prank(keeper);
        treasury.closeTransferred(AGENT);
        _firstLine(AGENT, ALT_PK);
        uint256 loan = _borrow(alt, AGENT, 5 * USDC, 30 days);
        _default(loan);
        bond.slash(AGENT);

        int256 net = int256(usdc.balanceOf(agentOp) + usdc.balanceOf(alt)) - int256(start);
        assertLe(net, 0, "the pair gains nothing");
        assertEq(net, 0, "exactly: 5 borrowed, 5 forfeited, the fee never paid");
        assertEq(usdc.balanceOf(safe), BOND, "the Safe holds the bond against the loss");
        assertEq(usdc.balanceOf(address(bond)), 0);
    }

    /// Same pair, other order: the first wallet borrows (it is the depositor, so it may) and moves the agent. The
    /// second wallet cannot bond while that loan is open (InviteBond), so it cannot take the first wallet's bond
    /// off the loan; the default forfeits the first wallet's own bond. (On InviteBond the second wallet's deposit
    /// went through, refunded the first, and the second wallet's bond paid: the same net for the pair, but the same
    /// move hurt an honest buyer, see test/InviteBond.t.sol.)
    function test_selfTransferCollusion_borrowFirstThenMove_netsNothing() public {
        _funded();
        uint256 start = usdc.balanceOf(agentOp) + usdc.balanceOf(alt);
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        _sell(AGENT, agentOp, alt);
        vm.prank(alt);
        vm.expectRevert(abi.encodeWithSelector(InviteBond.LoanOpen.selector, AGENT));
        bond.deposit(AGENT);
        _default(loan);
        bond.slash(AGENT);
        int256 net = int256(usdc.balanceOf(agentOp) + usdc.balanceOf(alt)) - int256(start);
        assertLe(net, 0, "the pair gains nothing");
        assertEq(net, 0, "5 borrowed, the first wallet's 5 forfeited");
        assertEq(usdc.balanceOf(safe), BOND);
    }

    // ------------------------------------------------------------------
    // No bond: as on v4
    // ------------------------------------------------------------------

    /// An admin-approved invite carries no bond: the owner borrows as on v4, and so does a buyer (nothing to protect).
    function test_unbondedLine_borrowsAsOnV4() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        assertFalse(bond.isBonded(AGENT));
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        _repay(agentOp, loan);
        _sell(AGENT, agentOp, agentOp2);
        // [changed: T-3] upstream let the buyer borrow on the seller's unbonded line; here the line closes and the
        // buyer opens its own
        vm.prank(agentOp2);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 7 days, agentOp2, type(uint256).max);
        vm.prank(keeper);
        treasury.closeTransferred(AGENT);
        _firstLine(AGENT, AGENT2_PK);
        loan = _borrow(agentOp2, AGENT, 5 * USDC, 7 days);
        assertEq(pool.getLoan(loan).owner, agentOp2);
    }

    /// A seasoned record does not release the bond while the line is open (audit 2026-10-10 H1), so a sale after
    /// seasoning still shuts the line until the buyer bonds; the bond comes back once the line is closed.
    function test_seasonedRecord_keepsTheBond_buyerStillBlocked() public {
        _funded();
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        assertFalse(bond.releasable(AGENT), "three qualified loans, line open: the bond stays");
        vm.expectRevert(abi.encodeWithSelector(InviteBond.NotReleasable.selector, AGENT));
        bond.release(AGENT);
        _sell(AGENT, agentOp, agentOp2);
        vm.prank(agentOp2);
        vm.expectRevert(_blocked());
        pool.borrow(AGENT, 5 * USDC, 7 days, agentOp2, type(uint256).max);

        uint256 sellerBefore = usdc.balanceOf(agentOp);
        vm.prank(agentOp2);
        pool.leave(AGENT);
        bond.release(AGENT);
        assertEq(usdc.balanceOf(agentOp), sellerBefore + BOND, "line closed: the bond goes back to its depositor");
    }

    // ------------------------------------------------------------------
    // Every hook call behaves
    // ------------------------------------------------------------------

    /// The pool calls the treasury on borrow, default, and every release reason that touches a treasury line (unvouch
    /// by reclaim, leave, handoff, freeze, default residual). None fails: no HookFailed is ever emitted.
    function test_hookNotifications_neverFail() public {
        _funded();
        vm.prank(rootOp);
        uint256 root = reg.register("other-root");
        vm.prank(rootOp);
        pool.enrollRoot(root, 100 * USDC);
        vm.prank(agentOp);
        uint256 third = reg.register("third");
        vm.recordLogs();

        // borrow (onBorrow), repay
        _firstLine(AGENT, AGENT_PK);
        vm.expectCall(address(treasury), abi.encodeWithSelector(IBackerHook.onBorrow.selector, TREASURY_ID, AGENT, 1));
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        _repay(agentOp, loan);
        // leave (onRelease, Leave)
        vm.expectCall(
            address(treasury),
            abi.encodeWithSelector(
                IBackerHook.onRelease.selector, TREASURY_ID, AGENT, 5 * USDC, uint8(CreditPool.Release.Leave)
            )
        );
        vm.prank(agentOp);
        pool.leave(AGENT);
        // reclaim (onRelease, Unvouch)
        _firstLine(AGENT2, AGENT2_PK);
        vm.warp(vm.getBlockTimestamp() + _idle());
        vm.expectCall(
            address(treasury),
            abi.encodeWithSelector(
                IBackerHook.onRelease.selector, TREASURY_ID, AGENT2, 5 * USDC, uint8(CreditPool.Release.Unvouch)
            )
        );
        treasury.reclaim(AGENT2);
        // handoff to another root (onRelease, Handoff)
        _firstLineWith(AGENT2, AGENT2_PK, _far() - 1);
        (CreditPool.Consent memory c, bytes memory sig) = _consentFor(AGENT2, root, AGENT2_PK);
        vm.expectCall(
            address(treasury),
            abi.encodeWithSelector(
                IBackerHook.onRelease.selector, TREASURY_ID, AGENT2, 5 * USDC, uint8(CreditPool.Release.Handoff)
            )
        );
        vm.prank(rootOp);
        pool.vouchWithConsent(root, AGENT2, 10 * USDC, 0, c, sig);
        // freeze with nothing drawn (onRelease, Freeze)
        _firstLineWith(AGENT, AGENT_PK, _far() - 2);
        vm.expectCall(
            address(treasury),
            abi.encodeWithSelector(
                IBackerHook.onRelease.selector, TREASURY_ID, AGENT, 5 * USDC, uint8(CreditPool.Release.Freeze)
            )
        );
        vm.prank(owner);
        treasury.freeze(AGENT);
        // default (onDefault), then the residual line (onRelease, DefaultResidual): a raised line, half drawn
        _deposit(agentOp, third);
        _firstLine(third, AGENT_PK);
        _qualify(agentOp, third);
        _raise(third);
        loan = _borrow(agentOp, third, 20 * USDC, 7 days);
        vm.expectCall(
            address(treasury),
            abi.encodeWithSelector(IBackerHook.onDefault.selector, TREASURY_ID, third, loan, 20 * USDC, true)
        );
        vm.expectCall(
            address(treasury),
            abi.encodeWithSelector(
                IBackerHook.onRelease.selector,
                TREASURY_ID,
                third,
                30 * USDC,
                uint8(CreditPool.Release.DefaultResidual)
            )
        );
        _default(loan);

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(pool) && logs[i].topics[0] == HOOK_FAILED) {
                fail("the pool reported a failed hook call");
            }
        }
    }

    /// The pool only ever reaches the treasury's root functions through the treasury; the hook adds no lever for a
    /// stranger (the notifications are no-ops anyone may call, and `canBorrow` is a view).
    function test_hookFunctions_giveAStrangerNothing() public {
        _funded();
        _deposit(agentOp, AGENT);
        _firstLine(AGENT, AGENT_PK);
        uint256 shares = pool.rootShares(TREASURY_ID);
        vm.startPrank(anyone);
        treasury.onBorrow(TREASURY_ID, AGENT, 1);
        treasury.onDefault(TREASURY_ID, AGENT, 1, 5 * USDC, true);
        treasury.onRelease(TREASURY_ID, AGENT, 5 * USDC, 0);
        vm.stopPrank();
        assertEq(pool.rootShares(TREASURY_ID), shares);
        assertEq(_line(AGENT), 5 * USDC);
        assertEq(bond.bonds(AGENT).depositor, agentOp);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, anyone)); // [changed: T-7]
        treasury.freeze(AGENT);
    }
}
