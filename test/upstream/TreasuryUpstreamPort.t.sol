// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// Ported from Priors test/TreasurySponsorV5Port.t.sol (f1eca46, MIT) onto TreasuryUpstreamBase. Tests of removed features (move, seeded, v1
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

contract TreasurySponsorV5PortTest is TreasuryV5Base {
    // ------------------------------------------------------------------
    // Identity
    // ------------------------------------------------------------------

    function test_adopt_onceOwnedAndFresh() public {
        TreasurySponsor t = _newTreasury();
        vm.prank(agentOp);
        uint256 other = reg.register("other");
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotOurs.selector, other));
        t.adopt(other);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, anyone));
        t.adopt(other);
        // an identity with a record (here: a root already) is refused even when it is ours
        vm.prank(rootOp);
        uint256 root = reg.register("root");
        vm.prank(rootOp);
        pool.enrollRoot(root, 10 * USDC);
        vm.prank(rootOp);
        reg.safeTransferFrom(rootOp, address(t), root);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotOurs.selector, root));
        t.adopt(root);
        // a fresh one, once
        vm.prank(owner);
        uint256 fresh = reg.register("fresh");
        vm.prank(owner);
        reg.safeTransferFrom(owner, address(t), fresh);
        vm.prank(owner);
        t.adopt(fresh);
        assertEq(t.agentId(), fresh);
        vm.prank(owner);
        vm.expectRevert(TreasurySponsor.AlreadyAdopted.selector);
        t.adopt(fresh);
    }

    // ------------------------------------------------------------------
    // Sweep
    // ------------------------------------------------------------------

    function test_sweep_holdsStakeUntilAdopted() public {
        TreasurySponsor fresh = _newTreasury();
        usdc.mint(address(fresh), 40 * USDC);
        (uint256 toReserve, uint256 toStake) = fresh.sweep();
        assertEq(toReserve, 20 * USDC);
        assertEq(toStake, 0);
        assertEq(fresh.pendingStake(), 20 * USDC);
        assertEq(usdc.balanceOf(address(fresh)), 20 * USDC, "the stake half waits for an identity");
    }

    /// A paused pool refuses new stake; the sweep still funds the reserve and keeps the stake share waiting.
    function test_sweep_holdsStakeWhilePoolPaused() public {
        _creatorFees(100 * USDC);
        treasury.sweep();
        vm.prank(timelock);
        pool.pause();
        _creatorFees(40 * USDC);
        (uint256 toReserve, uint256 toStake) = treasury.sweep();
        assertEq(toReserve, 20 * USDC);
        assertEq(toStake, 0);
        assertEq(treasury.pendingStake(), 20 * USDC);
        vm.warp(vm.getBlockTimestamp() + 14 days);
        (toReserve, toStake) = treasury.sweep();
        assertEq(toReserve, 0, "the waiting share is not split again");
        assertEq(toStake, 20 * USDC);
        assertEq(treasury.totalStaked(), 70 * USDC);
    }

    /// The stake share that waits below the minimum stake is not split again on the next sweep (v3 audit).
    function test_sweep_keepsAWaitingStakeShareOutOfTheReserve() public {
        TreasurySponsor t = _newTreasury();
        vm.startPrank(owner);
        uint256 id = reg.register("priors-treasury-2");
        reg.safeTransferFrom(owner, address(t), id);
        t.adopt(id);
        vm.stopPrank();
        usdc.mint(address(t), 10 * USDC);
        uint256 reserve0 = pool.reserve();
        (uint256 toReserve, uint256 toStake) = t.sweep();
        assertEq(toReserve, 5 * USDC);
        assertEq(toStake, 0, "below the minimum: waits");
        for (uint256 i = 0; i < 25; i++) {
            vm.prank(anyone);
            (toReserve, toStake) = t.sweep();
            assertEq(toReserve, 0);
            assertEq(toStake, 0);
        }
        assertEq(pool.reserve(), reserve0 + 5 * USDC, "the reserve got its half once");
        usdc.mint(address(t), 10 * USDC);
        (toReserve, toStake) = t.sweep();
        assertEq(toReserve, 5 * USDC);
        assertEq(toStake, 10 * USDC);
        assertEq(t.pendingStake(), 0);
        assertTrue(pool.getAgent(id).isRoot);
        assertEq(t.totalToReserve(), 10 * USDC);
        assertEq(t.totalStaked(), 10 * USDC);
    }

    /// A unit of dust that would mint no share does not brick the permissionless sweep.
    function test_sweep_dustWaitsInsteadOfReverting() public {
        _funded();
        // raise the share price a little so one unit mints zero shares
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        _repay(agentOp, loan);
        assertEq(pool.convertToShares(1), 0);
        URules memory r = _rules();
        r.reserveBps = 0;
        _applyRules(r);
        usdc.mint(address(treasury), 1);
        (uint256 toReserve, uint256 toStake) = treasury.sweep();
        assertEq(toReserve + toStake, 0);
        assertEq(treasury.pendingStake(), 1);
    }

    // ------------------------------------------------------------------
    // First line: invite + consent
    // ------------------------------------------------------------------

    /// One signature for the agent's owner: the inviter signed the invite, the owner signs the pool consent,
    /// anyone submits. The line opens and the agent can borrow at once.
    function test_firstLine_inviteAndConsent_anyoneSubmits() public {
        _funded();
        uint256 room = treasury.epochRoom();
        _firstLine(AGENT, AGENT_PK);
        CreditPool.Agent memory a = pool.getAgent(AGENT);
        assertEq(a.sponsor, TREASURY_ID);
        assertEq(a.delegatedIn, 5 * USDC);
        assertEq(a.premiumBps, 0, "treasury lines carry no premium");
        assertEq(pool.nonces(AGENT), 1, "the consent was used");
        assertTrue(treasury.firstLined(AGENT));
        assertEq(treasury.lineAt(AGENT), vm.getBlockTimestamp());
        assertEq(treasury.epochRoom(), room - 5 * USDC);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        assertEq(pool.getLoan(loan).sponsorId, TREASURY_ID);
        // a line open now cannot be opened again, whatever the signatures
        bytes memory inv = _invite(AGENT, _far() - 1);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.AlreadyLined.selector, AGENT));
        _fl(AGENT, _far() - 1, inv, c, sig);
    }

    /// Registration is permissionless; treasury money is not. Without an invite from a named inviter there is
    /// no line, whoever signs the consent.
    function test_firstLine_needsAnInvite() public {
        _funded();
        uint256 room = treasury.epochRoom();
        uint256 strangerPk = 0xBAD;
        bytes memory inv = _inviteBy(strangerPk, AGENT, _far());
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.prank(agentOp);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotInvited.selector, AGENT, vm.addr(strangerPk)));
        _fl(AGENT, _far(), inv, c, sig);
        assertEq(treasury.epochRoom(), room, "nothing spent");
        assertEq(pool.getAgent(AGENT).sponsor, 0);
    }

    /// The cheapest attack on the cap is lining identities that already exist. An invite alone does not do it:
    /// the identity's owner has to sign the consent, and a stranger's signature or a consent for another
    /// sponsor is refused by the pool. Nothing is spent.
    function test_firstLine_strangersCannotBurnTheCapOnOtherPeoplesIdentities() public {
        _funded();
        uint256 room = treasury.epochRoom();
        bytes memory inv = _invite(AGENT, _far());
        // signed by a stranger claiming to own it
        // [changed: T-4] the invite names the real owner, so a stranger's consent fails at the invite (NotInvited)
        // before the pool's own consent check
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, 0xBAD);
        vm.prank(anyone);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, _far(), inv, c, sig);
        // the owner's real signature, but naming another sponsor
        vm.prank(rootOp);
        uint256 root = reg.register("root");
        (c, sig) = _consentFor(AGENT, root, AGENT_PK);
        vm.prank(anyone);
        vm.expectRevert(CreditPool.BadConsent.selector);
        _fl(AGENT, _far(), inv, c, sig);
        // a consent for another agent does not carry over either
        (c, sig) = _consent(AGENT2, AGENT2_PK);
        vm.prank(anyone);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector); // [changed: T-4] another owner in the consent
        _fl(AGENT, _far(), inv, c, sig);
        assertEq(treasury.epochRoom(), room, "nothing spent");
        assertFalse(treasury.inviteUsed(_idg(treasury, AGENT, _far())), "the invite is still good");
        // and the real pair works
        _firstLine(AGENT, AGENT_PK);
        assertEq(_line(AGENT), 5 * USDC);
    }

    /// A consent does not survive the NFT changing hands, and a delegate cannot consent for the owner.
    function test_firstLine_consentFollowsTheOwnerNotTheDelegate() public {
        _funded();
        bytes memory inv = _invite(AGENT, _far());
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.prank(agentOp);
        reg.transferFrom(agentOp, agentOp2, AGENT);
        vm.expectRevert(CreditPool.BadConsent.selector);
        _fl(AGENT, _far(), inv, c, sig);
        // [changed: T-4] the old invite named the seller: the new owner needs an invite of its own
        inv = _invite(AGENT, _far() - 1);
        // the new owner's delegate signs: refused, consent is the owner's alone (here caught by the invite binding)
        uint256 hotPk = 0x407;
        vm.prank(agentOp2);
        pool.setDelegate(AGENT, vm.addr(hotPk));
        (c, sig) = _consent(AGENT, hotPk);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, _far() - 1, inv, c, sig);
        (c, sig) = _consent(AGENT, AGENT2_PK);
        _fl(AGENT, _far() - 1, inv, c, sig);
        assertEq(_line(AGENT), 5 * USDC);
    }

    /// An invite names one identity and one deadline; it seats an agent once.
    function test_invite_isBoundToTheIdentityAndTheDeadline() public {
        _funded();
        uint64 far = _far();
        bytes memory forAgent = _invite(AGENT, far);
        (CreditPool.Consent memory c2, bytes memory sig2) = _consent(AGENT2, AGENT2_PK);
        vm.expectRevert(); // recovers to a different, un-named signer
        _fl(AGENT2, far, forAgent, c2, sig2);
        uint64 soon = uint64(vm.getBlockTimestamp() + 1 minutes); // the far one may be an hour ahead at most (V-8)
        bytes memory brief = _invite(AGENT, soon);
        vm.warp(soon + 1);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.InviteExpired.selector, AGENT, soon));
        _fl(AGENT, soon, brief, c, sig);
        _fl(AGENT, far, forAgent, c, sig);
        assertTrue(treasury.inviteUsed(_idg(treasury, AGENT, far)));
    }

    function test_owner_revokesAnInviter() public {
        _funded();
        bytes memory inv = _invite(AGENT, _far());
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.prank(owner);
        treasury.setInviter(inviter, false);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotInvited.selector, AGENT, inviter));
        _fl(AGENT, _far(), inv, c, sig);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, anyone));
        treasury.setInviter(anyone, true);
    }

    /// An agent backed elsewhere with no loan open moves to the treasury (the pool's handoff); with a loan open
    /// it cannot, and nothing is spent.
    function test_firstLine_handsOffFromAnotherSponsorOnlyWithNoLoanOpen() public {
        _funded();
        vm.prank(rootOp);
        uint256 root = reg.register("root");
        vm.prank(rootOp);
        pool.enrollRoot(root, 100 * USDC);
        (CreditPool.Consent memory c, bytes memory sig) = _consentFor(AGENT, root, AGENT_PK);
        vm.prank(rootOp);
        pool.vouchWithConsent(root, AGENT, 20 * USDC, 0, c, sig);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        uint256 room = treasury.epochRoom();
        bytes memory inv = _invite(AGENT, _far());
        (c, sig) = _consent(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.LoanOpen.selector, AGENT));
        _fl(AGENT, _far(), inv, c, sig);
        assertEq(treasury.epochRoom(), room);
        _repay(agentOp, loan);
        _fl(AGENT, _far(), inv, c, sig);
        assertEq(pool.getAgent(AGENT).sponsor, TREASURY_ID);
        assertEq(_line(AGENT), 5 * USDC);
        assertEq(pool.getAgent(root).delegatedOut, 0, "the old sponsor got its line back");
    }

    /// An owner a default marked cannot borrow, so the treasury does not spend a line on it; a defaulted agent
    /// is refused by the pool.
    function test_firstLine_refusesMarkedOwnersAndDefaultedAgents() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 1 days);
        _default(loan);
        vm.prank(agentOp);
        uint256 fresh = reg.register("fresh");
        bytes memory inv = _invite(fresh, _far());
        (CreditPool.Consent memory c, bytes memory sig) = _consent(fresh, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.OwnerDefaulted.selector, agentOp));
        _fl(fresh, _far(), inv, c, sig);
        vm.prank(agentOp);
        reg.transferFrom(agentOp, agentOp2, AGENT);
        inv = _invite(AGENT, _far() - 1); // [changed: T-4] signed for the new owner
        (c, sig) = _consent(AGENT, AGENT2_PK);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.AgentDefaulted.selector, AGENT));
        _fl(AGENT, _far() - 1, inv, c, sig);
    }

    function test_epochCap_boundsWhatASybilCanDrain() public {
        _creatorFees(2_000 * USDC);
        treasury.sweep();
        uint256 n = 100 * USDC / (5 * USDC);
        uint256 pk = 0x5000;
        for (uint256 i = 0; i < n; i++) {
            vm.prank(vm.addr(pk + i));
            uint256 id = reg.register("sybil");
            _firstLine(id, pk + i);
        }
        vm.prank(vm.addr(pk + n));
        uint256 extra = reg.register("sybil");
        bytes memory inv = _invite(extra, _far());
        (CreditPool.Consent memory c, bytes memory sig) = _consent(extra, pk + n);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.EpochCapReached.selector, 5 * USDC, 0));
        _fl(extra, _far(), inv, c, sig);
        assertEq(treasury.epochRoom(), 0);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        assertEq(treasury.epochRoom(), 100 * USDC);
        inv = _invite(extra, _far()); // the first one expired within the hour (V-8)
        (c, sig) = _consent(extra, pk + n);
        _fl(extra, _far(), inv, c, sig);
    }

    /// Lines stand on the treasury's free backing: past it, the pool refuses and nothing is spent.
    function test_firstLine_boundedByTheTreasurysStake() public {
        _creatorFees(20 * USDC);
        treasury.sweep(); // 10 staked
        _firstLine(AGENT, AGENT_PK);
        _firstLine(AGENT2, AGENT2_PK);
        vm.prank(anyone);
        uint256 third = reg.register("third");
        uint256 room = treasury.epochRoom();
        bytes memory inv = _invite(third, _far());
        uint256 thirdPk = 0x333;
        vm.prank(anyone);
        reg.transferFrom(anyone, vm.addr(thirdPk), third);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(third, thirdPk);
        vm.expectRevert();
        _fl(third, _far(), inv, c, sig);
        assertEq(treasury.epochRoom(), room);
    }

    // ------------------------------------------------------------------
    // Reclaim: the pool's own timestamps, no watermark
    // ------------------------------------------------------------------

    function test_reclaim_anIdleLineGoesBackToTheTreasury() public {
        _funded();
        uint64 spent = _far(); // the expiry `_firstLine` signs
        _firstLine(AGENT, AGENT_PK);
        uint256 freeBefore = pool.freeBacking(TREASURY_ID);
        uint256 at = vm.getBlockTimestamp() + _idle();
        assertEq(treasury.reclaimableAt(AGENT), at);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotIdle.selector, AGENT, at));
        treasury.reclaim(AGENT);
        vm.warp(at);
        vm.prank(anyone);
        assertEq(treasury.reclaim(AGENT), 5 * USDC);
        CreditPool.Agent memory a = pool.getAgent(AGENT);
        assertEq(a.delegatedIn, 0, "the vouch is gone");
        assertEq(a.sponsor, 0, "the sponsorship ended");
        assertTrue(a.enrolledAt != 0, "the record stays");
        assertEq(pool.freeBacking(TREASURY_ID), freeBefore + 5 * USDC, "capacity is back");
        assertEq(treasury.reclaimableAt(AGENT), 0);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NothingToReclaim.selector, AGENT));
        treasury.reclaim(AGENT);
        // the spent invite does not reopen the seat. [changed: V-8] It is used up, and 30 days on it has also expired,
        // which is checked first
        assertTrue(treasury.inviteUsed(_idg(treasury, AGENT, spent)));
        bytes memory old = _invite(AGENT, spent);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.InviteExpired.selector, AGENT, spent));
        _fl(AGENT, spent, old, c, sig);
    }

    /// Borrowing or repaying is activity (read from the pool); an open loan is never idle.
    function test_reclaim_sparesAnAgentThatUsesItsLine() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 lined = vm.getBlockTimestamp();
        vm.warp(lined + 20 days);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        // 31 days after the borrow the idle clock has run out, but the loan is still open (late, not yet marked)
        vm.warp(lined + 51 days);
        assertEq(treasury.reclaimableAt(AGENT), 0);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.LoanOpen.selector, AGENT));
        treasury.reclaim(AGENT);
        _repay(agentOp, loan);
        uint256 at = lined + 51 days + _idle();
        assertEq(treasury.reclaimableAt(AGENT), at, "the clock runs from the repayment");
        vm.warp(at - 1);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotIdle.selector, AGENT, at));
        treasury.reclaim(AGENT);
        vm.warp(at);
        assertEq(treasury.reclaim(AGENT), 5 * USDC);
    }

    /// The borrow clock alone also counts: a loan borrowed and still inside its term keeps the line.
    function test_reclaim_lastBorrowCountsEvenBeforeARepayment() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        vm.warp(vm.getBlockTimestamp() + 25 days);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        vm.warp(vm.getBlockTimestamp() + 10 days);
        _repay(agentOp, loan); // repaid early, 35 days after the line opened
        assertEq(treasury.reclaimableAt(AGENT), vm.getBlockTimestamp() + _idle());
    }

    function test_reclaim_hasNothingToTakeFromADefault() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        _default(loan);
        vm.warp(vm.getBlockTimestamp() + 60 days);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NothingToReclaim.selector, AGENT));
        treasury.reclaim(AGENT);
    }

    /// Reopening a reclaimed seat is a person's fresh decision: a new invite (and a new consent) works, the
    /// old invite does not, and the reopened line is the first line with a new idle clock.
    function test_firstLine_reopensAReclaimedSeatOnlyWithAFreshInvite() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        vm.warp(vm.getBlockTimestamp() + _idle());
        assertEq(treasury.reclaim(AGENT), 5 * USDC);
        uint64 later = _far();
        uint256 room = treasury.epochRoom();
        _firstLineWith(AGENT, AGENT_PK, later);
        assertEq(_line(AGENT), 5 * USDC);
        assertEq(treasury.epochRoom(), room - 5 * USDC);
        assertEq(treasury.reclaimableAt(AGENT), vm.getBlockTimestamp() + _idle());
    }

    // ------------------------------------------------------------------
    // Raise: a top-up vouch out of the treasury's own stake
    // ------------------------------------------------------------------

    function test_raise_onlyAfterACleanSeasonedRecord() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotEligible.selector, AGENT));
        _raise(AGENT);
        _qualify(agentOp, AGENT);
        CreditPool.Agent memory a = pool.getAgent(AGENT);
        assertEq(a.qualifiedRepaid, 3);
        assertGe(treasury.score(AGENT), 100);
        assertEq(treasury.score(AGENT), lens.score(AGENT), "same formula as the lens");
        assertTrue(treasury.eligibleForRaise(AGENT), "three qualified loans over 21 days, clean");
    }

    function test_raise_needsSeasoningAndQualifiedLoans() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        URules memory r = _rules();
        r.minSeasoning = 30 days;
        _applyRules(r);
        _qualify(agentOp, AGENT);
        assertFalse(treasury.eligibleForRaise(AGENT), "21 days is not 30");
        vm.warp(vm.getBlockTimestamp() + 9 days);
        assertTrue(treasury.eligibleForRaise(AGENT));
        r.minQualified = 4;
        _applyRules(r);
        assertFalse(treasury.eligibleForRaise(AGENT));
        r.minQualified = 3;
        r.minScore = 1001;
        _applyRules(r);
        assertFalse(treasury.eligibleForRaise(AGENT));
    }

    function test_raise_topsUpToTheSecondTierAndChargesTheRaiseBudget() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertTrue(treasury.eligibleForRaise(AGENT));
        uint256 room = treasury.epochRoom();
        uint256 raiseRoom = treasury.raiseRoom();
        uint256 free = pool.freeBacking(TREASURY_ID);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, anyone)); // [changed: T-8]
        treasury.raise(AGENT);
        _raise(AGENT);
        assertEq(_line(AGENT), 50 * USDC);
        assertEq(treasury.raiseRoom(), raiseRoom - 45 * USDC, "only the top-up is charged");
        assertEq(treasury.epochRoom(), room, "the first lines' room is untouched (M6)");
        assertEq(pool.freeBacking(TREASURY_ID), free - 45 * USDC, "out of the treasury's own stake");
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotEligible.selector, AGENT));
        _raise(AGENT);
        // the raised line is usable at once
        _borrow(agentOp, AGENT, 50 * USDC, 7 days);
    }

    function test_raise_boundedByTheRaiseCap() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        _setRaiseCap(30 * USDC);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.RaiseCapReached.selector, 45 * USDC, 30 * USDC));
        _raise(AGENT);
    }

    /// A reclaimed seat is closed: raise() does not reopen it, so reclaim/raise cannot be alternated to spend
    /// the epoch's budget on a line nobody holds (v3 audit).
    function test_raise_doesNotReopenAReclaimedSeat() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        vm.warp(vm.getBlockTimestamp() + _idle());
        assertEq(treasury.reclaim(AGENT), 5 * USDC);
        uint256 room = treasury.epochRoom();
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotEligible.selector, AGENT));
        _raise(AGENT);
        assertEq(treasury.epochRoom(), room, "nothing spent");
    }

    /// A raise is activity: the bigger line gets its own idleAfter before anyone can take it back.
    function test_raise_refreshesTheIdleClock() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        vm.warp(vm.getBlockTimestamp() + _idle() - 1 days);
        _raise(AGENT);
        uint256 at = vm.getBlockTimestamp() + _idle();
        assertEq(treasury.reclaimableAt(AGENT), at);
        vm.warp(at - 1);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotIdle.selector, AGENT, at));
        treasury.reclaim(AGENT);
        vm.warp(at);
        assertEq(treasury.reclaim(AGENT), 50 * USDC);
    }

    /// A frozen line is on its way back; it is never raised.
    function test_raise_refusesAFrozenLine() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        vm.prank(owner);
        treasury.freeze(AGENT);
        assertFalse(treasury.eligibleForRaise(AGENT));
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotEligible.selector, AGENT));
        _raise(AGENT);
    }

    /// An agent whose owner a default marked (with another identity) is not raised.
    function test_raise_refusesAMarkedOwner() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        _qualify(agentOp, AGENT);
        vm.prank(agentOp);
        uint256 other = reg.register("other");
        _firstLine(other, AGENT_PK);
        uint256 bad = _borrow(agentOp, other, 5 * USDC, 1 days);
        _default(bad);
        assertFalse(treasury.eligibleForRaise(AGENT));
    }

    // ------------------------------------------------------------------
    // Defaults, fees
    // ------------------------------------------------------------------

    /// A default burns the treasury's own shares worth the principal and the unpaid fee (fee lock, 2026-09-24).
    /// Lenders do not move by a unit.
    function test_default_slashesTheTreasuryLendersUntouched() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        uint256 backing0 = pool.backing(TREASURY_ID) - 5 * USDC - pool.getLoan(loan).fee;
        uint256 lenderValue = pool.convertToAssets(pool.shares(lender));
        _default(loan);
        backing0 += pool.getLoan(loan).fee * pool.rootShares(TREASURY_ID) / pool.totalShares(); // its cut of the fee
        assertApproxEqAbs(pool.backing(TREASURY_ID), backing0, 1, "the treasury pays");
        assertGe(pool.convertToAssets(pool.shares(lender)), lenderValue, "lenders whole");
        assertEq(pool.totalBadDebt(), 0);
        assertEq(pool.getAgent(TREASURY_ID).childrenDefaulted, 1);
        assertEq(pool.getAgent(TREASURY_ID).delegatedOut, 0, "the leftover came back");
    }

    function test_collect_sendsSponsorFeesToTheBuybackWallet() public {
        _funded();
        assertEq(treasury.collect(), 0, "nothing yet: no revert");
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        _repay(agentOp, loan);
        uint256 owed = pool.sponsorFees(TREASURY_ID);
        assertEq(owed, pool.getLoan(loan).sponsorCut);
        assertEq(pool.feesFrom(TREASURY_ID, AGENT), owed);
        vm.prank(anyone);
        assertEq(treasury.collect(), owed);
        assertEq(usdc.balanceOf(sink), owed);
        assertEq(treasury.totalCollected(), owed);
    }

    /// The treasury's stake earns the pool's lender yield; the owner takes free stake back as cash.
    function test_retire_unlocksFreeStakeWithItsYield() public {
        _creatorFees(200 * USDC);
        treasury.sweep(); // 100 staked
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        _repay(agentOp, loan);
        assertGt(pool.backing(TREASURY_ID), 100 * USDC, "lender yield on the stake");
        uint256 all = pool.rootShares(TREASURY_ID);
        vm.prank(owner);
        vm.expectRevert(); // 5 is still vouched
        treasury.retire(all);
        uint256 free = pool.convertToShares(pool.freeBacking(TREASURY_ID));
        vm.prank(owner); // [changed: T-7] the guardian retires, always to itself (owner is the guardian here)
        uint256 out = treasury.retire(free);
        assertGt(out, 95 * USDC);
        assertEq(usdc.balanceOf(owner), out);
        assertGe(pool.backing(TREASURY_ID), 5 * USDC);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, anyone));
        treasury.retire(1);
    }

    /// The treasury holds its root NFT, so only it can move the root's money or lines; nobody else, including
    /// the treasury's owner, can go around the rules at the pool.
    function test_rootIsOnlyReachableThroughTheTreasury() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        vm.startPrank(owner);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, owner));
        pool.unlock(TREASURY_ID, 1, owner);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, owner));
        pool.vouch(TREASURY_ID, AGENT, 1 * USDC);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, owner));
        pool.unvouch(TREASURY_ID, AGENT, 1 * USDC);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, owner));
        pool.freeze(AGENT, true);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, owner));
        pool.claimSponsorFees(TREASURY_ID, owner);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------
    // Owner
    // ------------------------------------------------------------------

    /// Wind-down: freeze stops new borrows; loans out run to term and the line comes back as they close.
    function test_freeze_windsDownALineWithALoanOut() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, anyone)); // [changed: T-7]
        treasury.freeze(AGENT);
        vm.prank(owner); // the guardian here
        treasury.freeze(AGENT);
        vm.prank(agentOp);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.IsFrozen.selector, AGENT));
        pool.borrow(AGENT, 5 * USDC, 7 days, agentOp, type(uint256).max);
        _repay(agentOp, loan);
        assertEq(pool.getAgent(AGENT).sponsor, 0);
        assertEq(pool.getAgent(TREASURY_ID).delegatedOut, 0);
        // a frozen seat is reopened only by a fresh invite
        _firstLineWith(AGENT, AGENT_PK, _far() - 7);
        assertEq(_line(AGENT), 5 * USDC);
    }

    /// [changed: T-7, T-10] setRules carries no cap; rescue refuses the pool asset with InvalidAddress and has no ETH
    /// path; the launch-token recipient is gone with the Pons escrow.
    function test_ownerControls_rulesSinkRescue() public {
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, anyone));
        treasury.setFeeSink(anyone);
        vm.startPrank(owner);
        vm.expectRevert(TreasurySponsor.InvalidAddress.selector);
        treasury.setFeeSink(address(0));
        treasury.setFeeSink(anyone);
        assertEq(treasury.feeSink(), anyone);
        TreasurySponsor.Rules memory r = TreasurySponsor.Rules({
            reserveBps: 3000,
            firstLine: 10 * USDC,
            secondLine: 80 * USDC,
            epochLength: 1 days,
            minSeasoning: 1 days,
            minQualified: 1,
            minScore: 50,
            idleAfter: 10 days
        });
        treasury.setRules(r);
        assertEq(_rules().reserveBps, 3000);
        assertEq(treasury.epochCap(), 100 * USDC, "setRules leaves the caps alone");
        r.secondLine = 1 * USDC;
        vm.expectRevert(TreasurySponsor.InvalidRules.selector);
        treasury.setRules(r);
        r.secondLine = 80 * USDC;
        r.idleAfter = 0;
        vm.expectRevert(TreasurySponsor.InvalidRules.selector);
        treasury.setRules(r);
        r.idleAfter = 10 days;
        r.epochLength = 366 days;
        vm.expectRevert(TreasurySponsor.InvalidRules.selector);
        treasury.setRules(r);
        r.epochLength = 1 days;
        r.reserveBps = 10_001;
        vm.expectRevert(TreasurySponsor.InvalidRules.selector);
        treasury.setRules(r);
        vm.expectRevert(TreasurySponsor.InvalidAddress.selector);
        treasury.rescue(address(usdc), owner);
        vm.stopPrank();
        MockU other = new MockU();
        other.mint(address(treasury), 7);
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, anyone));
        treasury.rescue(address(other), anyone);
        vm.prank(owner);
        treasury.rescue(address(other), owner);
        assertEq(other.balanceOf(owner), 7);
    }
}

contract TreasuryV5PortExploitsTest is TreasuryV5Base {
    uint256 constant MALLORY_PK = 0xBAD;
    address mallory = vm.addr(MALLORY_PK);

    // ------------------------------------------------------------------
    // helpers
    // ------------------------------------------------------------------

    /// A second treasury on the same pool, wired to `e`, adopted and named the same inviter.
    function _treasuryAlt() internal returns (TreasurySponsor t, uint256 rootId) {
        t = _newTreasury(); // with its own InviteBond
        vm.startPrank(owner);
        rootId = reg.register("priors-treasury-alt");
        reg.safeTransferFrom(owner, address(t), rootId);
        t.adopt(rootId);
        t.setInviter(inviter, true);
        vm.stopPrank();
    }

    function _digestFor(
        string memory name,
        string memory version,
        uint256 chainId,
        address verifying,
        uint256 id,
        uint64 expiry
    ) internal view returns (bytes32) {
        bytes32 ds = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256(bytes(name)),
                keccak256(bytes(version)),
                chainId,
                verifying
            )
        );
        bytes32 th = treasury.INVITE_TYPEHASH();
        return keccak256(
            abi.encodePacked(
                "\x19\x01", ds, keccak256(abi.encode(th, id, reg.ownerOf(id), treasury.rules().firstLine, false, expiry))
            )
        );
    }

    function _sign(uint256 pk, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    // ==================================================================
    // T01  USDG drain of the treasury: no path for a stranger or even the owner via rescue
    // ==================================================================
    function test_T01_refuted_noStrangerPathMovesTreasuryUsdgAnywhereButThePool() public {
        _creatorFees(400 * USDC);
        usdc.mint(address(treasury), 100 * USDC); // direct funding (runbook 6.6)
        uint256 poolBefore = usdc.balanceOf(address(pool));
        uint256 strangerBefore = usdc.balanceOf(anyone);

        vm.startPrank(anyone);
        treasury.sweep();
        treasury.collect();
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, anyone));
        treasury.retire(1);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, anyone));
        treasury.rescue(address(usdc), anyone);
        vm.stopPrank();

        // the owner cannot pull the pool asset through rescue either
        vm.prank(owner);
        vm.expectRevert(TreasurySponsor.InvalidAddress.selector); // [changed: T-1]
        treasury.rescue(address(usdc), owner);

        assertEq(usdc.balanceOf(address(treasury)), 0, "all swept");
        assertEq(usdc.balanceOf(address(pool)) - poolBefore, 500 * USDC, "every unit went to the pool");
        assertEq(usdc.balanceOf(anyone), strangerBefore, "stranger got nothing");
        assertEq(treasury.totalToReserve() + treasury.totalStaked(), 500 * USDC);
    }

    // ==================================================================
    // T02  fee theft / misrouting: collect always pays the sink, whoever calls
    // ==================================================================
    function test_T02_refuted_sponsorFeesOnlyReachTheSink() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _repay(agentOp, loan);
        uint256 owed = pool.sponsorFees(TREASURY_ID);
        assertGt(owed, 0);

        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, anyone));
        treasury.setFeeSink(anyone);
        // nobody but the treasury can claim its root's sponsor fees on the pool
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, anyone));
        pool.claimSponsorFees(TREASURY_ID, anyone);

        uint256 sinkBefore = usdc.balanceOf(sink);
        vm.prank(anyone);
        treasury.collect();
        assertEq(usdc.balanceOf(sink) - sinkBefore, owed, "fees to the sink");
        assertEq(treasury.collect(), 0, "nothing twice");
    }

    // ==================================================================
    // T07  invite signature: cross-contract (v4 domain), other deployment, other chain, replay, malleability
    // ==================================================================
    /// [changed: T-5] Upstream's domain ("Priors Treasury", "5") is refused; ours ("BAS Credit Treasury", "1") works.
    /// No eip712Domain() here: the domain separator is checked against the standard computation instead (I-13).
    function test_T07_refuted_upstreamDomainInviteIsRejected_ourDomainWorks() public {
        _funded();
        uint64 expiry = _far();
        bytes memory v4Sig =
            _sign(INVITER_PK, _digestFor("Priors Treasury", "5", block.chainid, address(treasury), AGENT, expiry));
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, expiry, v4Sig, c, sig);

        // the correct domain works with the same key
        bytes memory ours =
            _sign(INVITER_PK, _digestFor("BAS Credit Treasury", "1", block.chainid, address(treasury), AGENT, expiry));
        _fl(AGENT, expiry, ours, c, sig);
        assertEq(_line(AGENT), 5 * USDC);
    }

    function test_T07_refuted_inviteBoundToContractAndChain() public {
        _funded();
        (TreasurySponsor other,) = _treasuryAlt();
        uint64 expiry = _far();
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);

        // signed for another V4 deployment with the same inviter key
        bytes memory forOther = _sign(INVITER_PK, _idg(other, AGENT, expiry));
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, expiry, forOther, c, sig);

        // signed for this contract on another chain id
        bytes memory otherChain =
            _sign(INVITER_PK, _digestFor("BAS Credit Treasury", "1", 1, address(treasury), AGENT, expiry));
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, expiry, otherChain, c, sig);

        // after a chain fork the domain is recomputed: an invite signed pre-fork dies on the fork
        bytes memory here = _sign(INVITER_PK, _idg(treasury, AGENT, expiry));
        vm.chainId(block.chainid + 1);
        (c, sig) = _consent(AGENT, AGENT_PK); // pool consent re-signed for the new chain, still valid
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, expiry, here, c, sig);
    }

    function test_T07_refuted_replayAndMalleability() public {
        _funded();
        uint64 expiry = _far();
        bytes32 digest = _idg(treasury, AGENT, expiry);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(INVITER_PK, digest);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, AGENT_PK);
        _fl(AGENT, expiry, abi.encodePacked(r, s, v), c, sig);

        // the agent leaves, then tries the same invite again (and its malleated twin)
        vm.prank(agentOp);
        pool.leave(AGENT);
        (c, sig) = _consent(AGENT, AGENT_PK);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.InviteUsed.selector, AGENT));
        _fl(AGENT, expiry, abi.encodePacked(r, s, v), c, sig);

        uint256 n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;
        bytes memory twin = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.InviteUsed.selector, AGENT));
        _fl(AGENT, expiry, twin, c, sig); // keyed by digest, so the twin is dead too

        // a fresh (unused) digest with a high-s signature is refused by OZ ECDSA outright
        uint64 expiry2 = expiry - 1; // `expiry` is already the furthest allowed (V-8)
        (v, r, s) = vm.sign(INVITER_PK, _idg(treasury, AGENT, expiry2));
        twin = abi.encodePacked(r, bytes32(n - uint256(s)), v == 27 ? uint8(28) : uint8(27));
        vm.expectRevert(abi.encodeWithSelector(ECDSA.ECDSAInvalidSignatureS.selector, bytes32(n - uint256(s))));
        _fl(AGENT, expiry2, twin, c, sig);
    }

    // ==================================================================
    // T08  EXPLOIT (Low): an invite is bound to the agent id, not to the person the inviter vetted.
    //      After the NFT changes hands, the buyer redeems the old invite, borrows and defaults.
    // ==================================================================
    /// [changed: T-4] Upstream's T08 exploit is closed: the invite names the owner the inviter vetted, so after a sale
    /// the buyer's consent no longer matches it and the treasury recovers another signer.
    function test_T08_refuted_nftBuyerCannotRedeemSomeoneElsesInvite() public {
        _funded();
        uint64 expiry = _far();
        bytes memory inviteForAlice = _invite(AGENT, expiry); // the inviter vetted agentOp (Alice)
        vm.prank(agentOp);
        reg.transferFrom(agentOp, mallory, AGENT);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, MALLORY_PK);
        vm.prank(mallory);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, expiry, inviteForAlice, c, sig);
        assertEq(_line(AGENT), 0);
        assertEq(treasury.epochRoom(), 100 * USDC, "nothing charged");
    }

    // ==================================================================
    // T09  cap burning by strangers: a failing firstLine never charges the epoch
    // ==================================================================
    function test_T09_refuted_failedFirstLineDoesNotBurnTheCap() public {
        _funded();
        uint256 roomBefore = treasury.epochRoom();
        uint64 expiry = _far();
        bytes memory inv = _invite(AGENT, expiry);
        // a stranger holding a leaked invite but no owner consent
        (CreditPool.Consent memory c, bytes memory sig) = _consent(AGENT, MALLORY_PK);
        vm.prank(mallory);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector); // [changed: T-4] caught at the invite
        _fl(AGENT, expiry, inv, c, sig);
        // a stranger self-signing an invite
        (c, sig) = _consent(AGENT, AGENT_PK);
        bytes memory selfSigned = _inviteBy(MALLORY_PK, AGENT, expiry); // computed before the cheatcodes
        vm.prank(mallory);
        vm.expectPartialRevert(TreasurySponsor.NotInvited.selector);
        _fl(AGENT, expiry, selfSigned, c, sig);
        assertEq(treasury.epochRoom(), roomBefore, "cap untouched");
        assertFalse(treasury.inviteUsed(_idg(treasury, AGENT, expiry)), "invite not burnt");
    }

    // ==================================================================
    // T10  EXPLOIT (Medium, economic): one invite -> a few cents of fees -> a permissionless raise to the second
    //      tier -> default. The treasury loses `secondLine` (50 USDG) per invite, 10x the first line.
    // ==================================================================
    function test_T10_exploit_farmRaiseThenDefault() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        uint256 opStart = usdc.balanceOf(agentOp);
        uint256 stakeStart = pool.backing(TREASURY_ID);

        // the cheapest record that passes the rules: 3 x minLoan (5 USDG) held exactly minScoreTerm (7 days)
        _qualify(agentOp, AGENT);
        assertTrue(treasury.eligibleForRaise(AGENT), "eligible after 21 days and ~3.5 cents of fees");
        assertGe(treasury.score(AGENT), 100);

        // [changed: T-8] the raise is the keeper's, not anyone's; the economics of T10 are unchanged (spec §14)
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, mallory));
        treasury.raise(AGENT);
        _raise(AGENT);
        assertEq(_line(AGENT), 50 * USDC);

        uint256 loan = _borrow(agentOp, AGENT, 50 * USDC, 30 days);
        vm.prank(agentOp);
        usdc.transfer(mallory, 50 * USDC); // walk away with it
        _default(loan);

        uint256 opEnd = usdc.balanceOf(agentOp) + usdc.balanceOf(mallory);
        uint256 profit = opEnd - opStart;
        emit log_named_decimal_uint("attacker net profit (U)", profit, 18);
        emit log_named_decimal_uint("treasury stake lost (U)", stakeStart - pool.backing(TREASURY_ID), 18);
        assertGt(profit, 49_900_000_000_000_000_000, "attacker nets ~50 U for one invite");
        assertGe(stakeStart - pool.backing(TREASURY_ID), 49 * USDC, "treasury loses the whole second line");
    }

    // ==================================================================
    // T11  reclaim / retire abuse
    // ==================================================================
    function test_T11_refuted_reclaimAndRetireCannotBeAbused() public {
        _funded();
        _firstLine(AGENT, AGENT_PK);
        // a stranger cannot reclaim a live line before it is idle
        vm.prank(mallory);
        vm.expectPartialRevert(TreasurySponsor.NotIdle.selector);
        treasury.reclaim(AGENT);
        // an open loan blocks reclaim even when "idle" by the clock
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 30 days);
        vm.warp(vm.getBlockTimestamp() + 31 days);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.LoanOpen.selector, AGENT));
        treasury.reclaim(AGENT);
        _repay(agentOp, loan);
        // reclaim only returns the line to the treasury's own free backing; a stranger gains nothing
        uint256 malloryBefore = usdc.balanceOf(mallory);
        vm.warp(vm.getBlockTimestamp() + 31 days);
        vm.prank(mallory);
        treasury.reclaim(AGENT);
        assertEq(usdc.balanceOf(mallory), malloryBefore);
        assertEq(_line(AGENT), 0);
        // retire is owner-only and the pool refuses to unlock backing a line still uses
        vm.prank(mallory);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, mallory)); // [changed: T-7]
        treasury.retire(1);
        _firstLineWith(AGENT2, AGENT2_PK, _far());
        uint256 all = pool.rootShares(TREASURY_ID);
        vm.prank(owner);
        vm.expectPartialRevert(CreditPool.InsufficientBacking.selector);
        treasury.retire(all);
    }

    // ==================================================================
    // T12  adopt() front-running / making the adopted id non-fresh before its first sweep
    // ==================================================================
    function test_T12_refuted_nobodyCanTouchTheAdoptedIdBeforeEnrollment() public {
        // TREASURY_ID is adopted but not yet a root (no sweep yet). A hostile root tries to seat it as a child.
        vm.startPrank(rootOp);
        uint256 hostile = reg.register("hostile-root");
        pool.enrollRoot(hostile, 20 * USDC);
        CreditPool.Consent memory c = CreditPool.Consent({
            agentId: TREASURY_ID,
            sponsorId: hostile,
            owner: address(treasury),
            maxPremiumBps: 0,
            nonce: 0,
            deadline: vm.getBlockTimestamp() + 1 days
        });
        vm.expectRevert(); // the treasury has no EIP-1271: no consent can ever validate for its id
        pool.vouchWithConsent(hostile, TREASURY_ID, 5 * USDC, 0, c, hex"");
        vm.stopPrank();
        // the owner cannot be tricked into adopting a second, foreign id
        vm.prank(owner);
        vm.expectRevert(TreasurySponsor.AlreadyAdopted.selector);
        treasury.adopt(AGENT);
        // and the first sweep enrolls the root
        _funded();
        assertTrue(pool.getAgent(TREASURY_ID).isRoot);
    }

    // ==================================================================
    // T14  pool hooks: the treasury root's hook is the treasury itself, nobody can repoint it, and it never blocks exits
    // ==================================================================
    /// v5: v4 asserted the root had no hook. On v5 the hook is the treasury (set by the enrolling sweep); the rest of
    /// the test is v4's: nobody else can point it elsewhere, borrows and repayments pass for an unbonded agent, and
    /// leaving is never gated (a release notification cannot block, and the treasury's never fails).
    function test_T14_refuted_hookIsTheTreasuryItself_exitsNeverGated() public {
        _funded();
        vm.prank(anyone);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotOwnerOf.selector, TREASURY_ID, anyone));
        pool.setHook(TREASURY_ID, address(bond));
        assertEq(pool.hook(TREASURY_ID), address(treasury));
        _firstLine(AGENT, AGENT_PK);
        uint256 loan = _borrow(agentOp, AGENT, 5 * USDC, 7 days);
        _repay(agentOp, loan);
        vm.prank(agentOp);
        pool.leave(AGENT); // exit is never gated by the treasury
        assertEq(pool.getAgent(AGENT).sponsor, 0);
    }

    // ==================================================================
    // T15  rescue cannot pull the pool asset or the staked funds
    // ==================================================================
    function test_T15_refuted_rescueCannotReachAssetOrStake() public {
        _funded();
        uint256 shares = pool.rootShares(TREASURY_ID);
        vm.startPrank(owner);
        vm.expectRevert(TreasurySponsor.InvalidAddress.selector); // [changed: T-1] no UseSweep, no ETH path
        treasury.rescue(address(usdc), owner);
        vm.expectRevert(); // pool shares are not a token: nothing to transfer
        treasury.rescue(address(pool), owner);
        vm.stopPrank();
        assertEq(pool.rootShares(TREASURY_ID), shares);
    }

    // ==================================================================
    // T17  the pool cannot lose lender USDG through the treasury: a default burns only treasury shares
    // ==================================================================
    function test_T17_refuted_treasuryDefaultsNeverReachLenders() public {
        _funded();
        uint256 lenderAssets = pool.convertToAssets(pool.shares(lender));
        _firstLine(AGENT, AGENT_PK);
        _firstLine(AGENT2, AGENT2_PK);
        _default(_borrow(agentOp, AGENT, 5 * USDC, 30 days));
        _default(_borrow(agentOp2, AGENT2, 5 * USDC, 30 days));
        assertGe(pool.convertToAssets(pool.shares(lender)), lenderAssets, "lender value never falls");
        assertEq(pool.totalBadDebt(), 0);
    }
}
