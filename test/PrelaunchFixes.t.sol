// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {OwnableUpgradeable} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {Base} from "./Base.t.sol";

/// A contract to point a backer hook at. The pool only checks that the address has code; nothing calls it here.
contract StubHook {}

/// @notice Regressions for the six fixes made in src/ before the mainnet deployment, from the contract security
///         review of 2026-12-09: V-14 (identity 0 as a backer), V-13 (pool `setGuardian`, `borrow` to the pool,
///         `retireRoot` and the hook ETA) and V-8 (invite lifetime). Each test walks the path the review reproduced
///         and shows that it now reverts, or that the state it left behind is gone.
contract PrelaunchFixesTest is Base {
    uint256 internal constant ALICE = 0xA1;
    uint256 internal constant MALLORY = 0xBAD;
    uint256 internal constant BACKER = 0xB0B;
    uint256 internal constant HOLDER_OF_ZERO = 0x2E20;
    uint64 internal constant MAX_INVITE_TTL = 1 hours; // TreasurySponsor's, which is private

    // storage-layout/CreditPool.json: `_agents` is slot 28; `Agent.isRoot` is byte 1 of the struct's first slot
    uint256 internal constant AGENTS_SLOT = 28;
    uint256 internal constant IS_ROOT_BYTE = 1;

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _consentTo(uint256 id, uint256 ownerPk, uint256 sponsorId)
        internal
        view
        returns (CreditPool.Consent memory c, bytes memory sig)
    {
        c = CreditPool.Consent({
            agentId: id,
            sponsorId: sponsorId,
            owner: vm.addr(ownerPk),
            maxPremiumBps: 0,
            nonce: pool.nonces(id),
            deadline: vm.getBlockTimestamp() + 1 hours
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerPk, pool.consentDigest(c));
        sig = abi.encodePacked(r, s, v);
    }

    /// Identity 0 exists on the mainnet registry. Its holder is put on the deposit allowlist: the one precondition
    /// the phase-1 configuration does not meet, and the one the review's reproduction lifted.
    function _identityZero() internal returns (address holder) {
        holder = vm.addr(HOLDER_OF_ZERO);
        registry.registerZero(holder);
        assertEq(registry.ownerOf(0), holder);
        pool.setDepositor(holder, true);
        u.mint(holder, 200 * U);
        vm.prank(holder);
        u.approve(address(pool), 200 * U);
    }

    /// Mark identity 0 a backer by writing the pool's storage, as a pool upgraded from code without the `enrollRoot`
    /// check might hold it. No call can get there any more.
    function _forceIdentityZeroRoot() internal {
        bytes32 slot = keccak256(abi.encode(uint256(0), AGENTS_SLOT));
        uint256 word = uint256(vm.load(address(pool), slot));
        vm.store(address(pool), slot, bytes32(word | (uint256(1) << (8 * IS_ROOT_BYTE))));
        assertTrue(pool.getAgent(0).isRoot, "identity 0 forced to be a backer");
    }

    /// A backer other than the treasury: a fresh identity whose holder may deposit, enrolled with `stake`.
    function _backer(uint256 stake) internal returns (uint256 id, address holder) {
        (id, holder) = _newAgent(BACKER);
        pool.setDepositor(holder, true);
        vm.startPrank(holder);
        u.approve(address(pool), stake);
        pool.enrollRoot(id, stake);
        vm.stopPrank();
    }

    function _firstLine(uint256 id, uint256 ownerPk, uint64 expiry) internal {
        bytes memory inv = _invite(id, vm.addr(ownerPk), 5 * U, false, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, ownerPk);
        treasury.firstLine(id, 5 * U, false, expiry, inv, c, sig);
    }

    function _expectFirstLineRefused(uint256 id, uint256 ownerPk, uint64 expiry) internal {
        bytes memory inv = _invite(id, vm.addr(ownerPk), 5 * U, false, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, ownerPk);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.InviteExpired.selector, id, expiry));
        treasury.firstLine(id, 5 * U, false, expiry, inv, c, sig);
    }

    // ------------------------------------------------------------------
    // V-14 (fixes 1 and 2): identity 0 can never be a backer, and nothing is vouched from sponsor 0
    // ------------------------------------------------------------------

    /// Fix 1. The review's `test_V14_rootZeroNeedsTheAllowlistToday`: on the allowlist, or with deposits open to all,
    /// `enrollRoot(0, ...)` went through. Now it reverts either way, before any money moves.
    function test_V14_enrollRootRefusesIdentityZero() public {
        address holder = _identityZero();
        uint256 sharesBefore = pool.totalShares();

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.InvalidAgent.selector, 0));
        pool.enrollRoot(0, 100 * U);

        pool.setOpenDeposits(true);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.InvalidAgent.selector, 0));
        pool.enrollRoot(0, 100 * U);

        assertFalse(pool.getAgent(0).isRoot, "not a backer");
        assertEq(pool.rootShares(0), 0);
        assertEq(pool.totalShares(), sharesBefore);
        assertEq(u.balanceOf(holder), 200 * U, "nothing taken");

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.NotRoot.selector, 0));
        pool.addStake(0, 100 * U); // and stake cannot be put behind it
    }

    /// Fix 2. Even a pool that already counts identity 0 as a backer, with stake behind it, refuses to vouch from it.
    /// Before the fix this left the agent with a 60 U line and sponsor 0 (step 2 of the review's reproduction).
    function test_V14_vouchWithConsentRefusesSponsorZero() public {
        address holder = _identityZero();
        _forceIdentityZeroRoot();
        vm.prank(holder);
        pool.addStake(0, 100 * U);
        assertEq(pool.freeBacking(0), 100 * U, "root 0 could back 100 U");

        (uint256 a,) = _newAgent(MALLORY);
        (CreditPool.Consent memory c, bytes memory sig) = _consentTo(a, MALLORY, 0);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.InvalidAgent.selector, 0));
        pool.vouchWithConsent(0, a, 60 * U, 0, c, sig);

        CreditPool.Agent memory ag = pool.getAgent(a);
        assertEq(ag.sponsor, 0);
        assertEq(ag.delegatedIn, 0, "no line without a sponsor");
        assertEq(pool.getAgent(0).delegatedOut, 0);
        assertEq(pool.nonces(a), c.nonce, "consent not used up");
    }

    /// The review's `test_V14_phantomLineLeaveUnderstatesTheTreasury`, start to end: both steps that built the phantom
    /// line revert, so the agent's ordinary first line is exactly the treasury's 5 U, and leaving gives back 5 U.
    function test_V14_phantomLineCannotBeBuilt() public {
        address holder = _identityZero();
        (uint256[] memory ids, address[] memory owners) = (new uint256[](3), new address[](3));
        for (uint256 i; i < 3; ++i) {
            (ids[i], owners[i]) = _newAgent(0x1000 + i);
            _open(ids[i], 0x1000 + i, 5 * U, false);
        }
        (uint256 a, address mallory) = _newAgent(MALLORY);

        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.InvalidAgent.selector, 0));
        pool.enrollRoot(0, 100 * U);
        (CreditPool.Consent memory c0, bytes memory s0) = _consentTo(a, MALLORY, 0);
        vm.prank(holder);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.InvalidAgent.selector, 0));
        pool.vouchWithConsent(0, a, 60 * U, 0, c0, s0);

        _open(a, MALLORY, 5 * U, false);
        assertEq(pool.getAgent(a).sponsor, rootId);
        assertEq(pool.getAgent(a).delegatedIn, 5 * U, "the treasury's 5 U and nothing else");
        assertEq(pool.getAgent(rootId).delegatedOut, 20 * U);

        uint256 freeBefore = pool.freeBacking(rootId);
        vm.prank(mallory);
        pool.leave(a);
        assertEq(pool.getAgent(rootId).delegatedOut, 15 * U, "the books match the three honest lines");
        assertEq(pool.freeBacking(rootId), freeBefore + 5 * U);
        for (uint256 i; i < 3; ++i) {
            vm.prank(owners[i]);
            pool.leave(ids[i]); // every honest agent can still leave
        }
        assertEq(pool.getAgent(rootId).delegatedOut, 0);
    }

    // ------------------------------------------------------------------
    // V-13 (fixes 3, 4 and 5)
    // ------------------------------------------------------------------

    /// Fix 3. A zero guardian would leave only the 48-hour timelock able to pause. The treasury's check already exists.
    function test_V13_poolSetGuardianRefusesZeroAddress() public {
        vm.expectRevert(CreditPool.ZeroAddress.selector);
        pool.setGuardian(address(0));
        assertEq(pool.guardian(), safe, "unchanged");

        address next = makeAddr("next guardian");
        pool.setGuardian(next);
        assertEq(pool.guardian(), next);

        vm.prank(next);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, next));
        pool.setGuardian(address(0)); // still owner only
    }

    /// Fix 4. The review's `test_V13_borrowToPoolStrandsPrincipal`: the principal stayed in the pool but left the
    /// books. Now the borrow reverts and nothing changes; borrowing to the owner still works.
    function test_V13_borrowToThePoolReverts() public {
        (uint256 a, address alice) = _newAgent(ALICE);
        _open(a, ALICE, 5 * U, false);
        uint256 balBefore = u.balanceOf(address(pool));
        uint256 liqBefore = pool.poolLiquidity();
        (uint256 fee,,,) = pool.quoteFee(a, 5 * U, 7 days);

        vm.prank(alice);
        vm.expectRevert(CreditPool.InvalidParams.selector);
        pool.borrow(a, 5 * U, 7 days, address(pool), fee);
        assertEq(u.balanceOf(address(pool)), balBefore);
        assertEq(pool.poolLiquidity(), liqBefore);
        assertEq(pool.getAgent(a).principalOut, 0);
        assertEq(pool.loanCount(), 0);

        _borrow(a, alice, 5 * U, 7 days);
        assertEq(pool.poolLiquidity(), liqBefore - 5 * U);
        assertEq(u.balanceOf(address(pool)), balBefore - 5 * U);
    }

    /// Fix 5. A hook queued while the root backed a line used to outlive `retireRoot`: its ETA stayed, and anyone could
    /// still call `applyHook`. Retiring now clears the queued hook and its ETA.
    function test_V13_retireRootClearsTheQueuedHook() public {
        (uint256 r, address holder) = _backer(100 * U);
        (uint256 a,) = _newAgent(ALICE);
        (CreditPool.Consent memory c, bytes memory sig) = _consentTo(a, ALICE, r);
        vm.prank(holder);
        pool.vouchWithConsent(r, a, 5 * U, 0, c, sig);

        address h = address(new StubHook());
        vm.prank(holder);
        pool.setHook(r, h); // the root backs a line, so the hook waits HOOK_DELAY
        assertEq(pool.pendingHook(r), h);
        assertEq(pool.hookEta(r), vm.getBlockTimestamp() + pool.HOOK_DELAY());

        vm.startPrank(holder);
        pool.unvouch(r, a, 5 * U);
        pool.unlock(r, pool.rootShares(r), holder);
        pool.retireRoot(r);
        vm.stopPrank();
        assertFalse(pool.getAgent(r).isRoot);
        assertEq(pool.hook(r), address(0));
        assertEq(pool.pendingHook(r), address(0));
        assertEq(pool.hookEta(r), 0, "ETA cleared");

        vm.warp(vm.getBlockTimestamp() + pool.HOOK_DELAY() + 1);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.HookNotReady.selector, uint64(0)));
        pool.applyHook(r);
    }

    /// Fix 5, the other order: a root that is re-enrolled after retiring starts with no hook queued.
    function test_V13_reenrolledRootStartsWithNoQueuedHook() public {
        (uint256 r, address holder) = _backer(100 * U);
        (uint256 a,) = _newAgent(ALICE);
        (CreditPool.Consent memory c, bytes memory sig) = _consentTo(a, ALICE, r);
        address h = address(new StubHook());
        vm.startPrank(holder);
        pool.vouchWithConsent(r, a, 5 * U, 0, c, sig);
        pool.setHook(r, h);
        pool.unvouch(r, a, 5 * U);
        pool.unlock(r, pool.rootShares(r), holder);
        pool.retireRoot(r);
        u.approve(address(pool), 100 * U);
        pool.enrollRoot(r, 100 * U);
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + pool.HOOK_DELAY() + 1);
        assertEq(pool.hookEta(r), 0);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.HookNotReady.selector, uint64(0)));
        pool.applyHook(r);
        assertEq(pool.hook(r), address(0));
    }

    // ------------------------------------------------------------------
    // V-8 (fix 6): an invite lives at most an hour
    // ------------------------------------------------------------------

    /// One second past the hour is refused, and so is the 30-day invite a faulty backend or a leaked inviter key could
    /// sign. The backend signs 15 minutes.
    function test_V8_inviteOverAnHourIsRefused() public {
        (uint256 a,) = _newAgent(ALICE);
        uint64 nowTs = uint64(vm.getBlockTimestamp());
        _expectFirstLineRefused(a, ALICE, nowTs + MAX_INVITE_TTL + 1);
        _expectFirstLineRefused(a, ALICE, nowTs + 30 days);
        _expectFirstLineRefused(a, ALICE, type(uint64).max);
        assertEq(pool.getAgent(a).delegatedIn, 0);
        assertEq(treasury.vouchedThisEpoch(), 0, "nothing charged");
    }

    function test_V8_inviteOfExactlyAnHourWorks() public {
        (uint256 a,) = _newAgent(ALICE);
        _firstLine(a, ALICE, uint64(vm.getBlockTimestamp()) + MAX_INVITE_TTL);
        assertEq(pool.getAgent(a).delegatedIn, 5 * U);
    }

    /// The contract sees only when an invite expires, not when it was signed. A far-dated invite is refused until the
    /// last hour before its expiry, and works only within that hour.
    function test_V8_farDatedInviteOnlyWorksInItsLastHour() public {
        (uint256 a,) = _newAgent(ALICE);
        uint64 expiry = uint64(vm.getBlockTimestamp()) + 30 days;
        vm.warp(expiry - MAX_INVITE_TTL - 1);
        _expectFirstLineRefused(a, ALICE, expiry);
        vm.warp(expiry - MAX_INVITE_TTL);
        _firstLine(a, ALICE, expiry);
        assertEq(pool.getAgent(a).delegatedIn, 5 * U);
    }

    /// Unchanged: an invite past its expiry is refused.
    function test_V8_expiredInviteStillRefused() public {
        (uint256 a,) = _newAgent(ALICE);
        uint64 expiry = uint64(vm.getBlockTimestamp()) + 15 minutes;
        vm.warp(expiry + 1);
        _expectFirstLineRefused(a, ALICE, expiry);
    }
}
