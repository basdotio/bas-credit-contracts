// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

// A stand-in for Priors' TreasuryV5Base (test/TreasurySponsorV5.t.sol, f1eca46, MIT) on our contracts, so the
// upstream treasury and bond tests can run with few edits. It keeps upstream's fixture numbers (5 U first line,
// 50 U second line, 100 U epoch cap, reserveBps 5000, 5 U bond, 4 days unusedAfter) and maps the upstream calls:
//   - an upstream invite is our unbonded first-tier invite for the agent's current owner (trustCap = epochCap,
//     so the unbonded budget never binds before upstream's epoch cap does)
//   - `treasury.raise` goes through the keeper (`_raise`)
//   - `setRules` with an epoch cap goes through `_applyRules` (caps live outside Rules here, T-10)
//   - creator fees from the Pons escrow are plain transfers to the treasury
//   - the guardian is `owner`, so upstream's owner-only freeze and retire keep their caller
// Deposits are opened on the pool (our allowlist and cap, P-4, are tested in test/Credit.t.sol).

import {Test, Vm} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {CreditPool, IBackerHook} from "../../src/CreditPool.sol";
import {CreditLens} from "../../src/CreditLens.sol";
import {TreasurySponsor} from "../../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../../src/InviteBond.sol";
import {MockU} from "../../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../../src/mocks/MockIdentityRegistry.sol";
import {IERC8004Identity} from "../../src/interfaces/IERC8004Identity.sol";

contract TreasuryV5Base is Test {
    uint256 constant USDC = 1e18; // the asset's unit
    uint256 constant BOND = 5 * USDC;
    uint64 constant UNUSED = 4 days;

    /// The furthest expiry the treasury takes, read when the invite is signed and again when it is used: an invite
    /// may expire at most an hour ahead (V-8). Upstream's tests used `type(uint64).max`.
    function _far() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp() + 1 hours);
    }

    /// Upstream's Rules, with the epoch cap inside, for the ported tests.
    struct URules {
        uint256 reserveBps;
        uint256 firstLine;
        uint256 secondLine;
        uint256 epochCap;
        uint64 epochLength;
        uint64 minSeasoning;
        uint256 minQualified;
        uint256 minScore;
        uint64 idleAfter;
    }

    MockU usdc;
    MockIdentityRegistry reg;
    CreditPool pool;
    CreditLens lens;
    TreasurySponsor treasury;
    InviteBond bond;

    address timelock = makeAddr("timelock");
    address owner = makeAddr("owner");
    address sink = makeAddr("buyback");
    address lender = makeAddr("lender");
    address anyone = makeAddr("anyone");
    address relayer = makeAddr("relayer");
    address safe = makeAddr("safe");
    address keeper = makeAddr("keeper");

    uint256 constant INVITER_PK = 0xA11CE;
    uint256 constant AGENT_PK = 0xA1;
    uint256 constant AGENT2_PK = 0xA2;
    uint256 constant ROOT_PK = 0xB0B;
    address inviter = vm.addr(INVITER_PK);
    address agentOp = vm.addr(AGENT_PK);
    address agentOp2 = vm.addr(AGENT2_PK);
    address rootOp = vm.addr(ROOT_PK);

    uint256 TREASURY_ID;
    /// cached first tier: `_fl` must make no call before `firstLine`, or it would use up a pending prank or
    /// expectRevert
    uint256 FIRST_LINE;
    uint256 AGENT;
    uint256 AGENT2;

    function _poolParams() internal pure returns (CreditPool.Params memory) {
        return CreditPool.Params({
            minLoan: 5 * USDC,
            maxLoan: 500 * USDC,
            minTerm: 1 days,
            maxTerm: 30 days,
            grace: 3 days,
            minScoreTerm: 7 days,
            feeBps: 100,
            sponsorFeeBps: 2500,
            protocolFeeBps: 1500,
            minStake: 10 * USDC,
            maxUtilizationBps: 9000,
            keeperBounty: USDC / 10
        });
    }

    function _upstreamRules() internal pure returns (TreasurySponsor.Rules memory) {
        return TreasurySponsor.Rules({
            reserveBps: 5000,
            firstLine: 5 * USDC,
            secondLine: 50 * USDC,
            epochLength: 7 days,
            minSeasoning: 14 days,
            minQualified: 3,
            minScore: 100,
            idleAfter: 30 days
        });
    }

    function _deployPool() internal {
        CreditPool impl = new CreditPool();
        pool = CreditPool(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    timelock,
                    abi.encodeCall(
                        CreditPool.initialize,
                        (IERC20(address(usdc)), IERC8004Identity(address(reg)), timelock, timelock, _poolParams())
                    )
                )
            )
        );
        vm.startPrank(timelock);
        pool.setOpenDeposits(true);
        pool.setDepositCap(type(uint256).max);
        vm.stopPrank();
        lens = new CreditLens(pool);
        usdc.mint(address(this), 1 * USDC);
        usdc.approve(address(pool), 1 * USDC);
        pool.seed();
    }

    /// A treasury proxy with its bond, owned by `owner`, guarded by `owner`, upstream's rules and caps.
    function _newTreasury() internal returns (TreasurySponsor t) {
        TreasurySponsor impl = new TreasurySponsor();
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        InviteBond b = new InviteBond(pool, IERC8004Identity(address(reg)), ITreasuryRoot(next), safe, BOND, UNUSED);
        t = TreasurySponsor(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    timelock,
                    abi.encodeCall(
                        TreasurySponsor.initialize,
                        (pool, owner, owner, sink, b, _upstreamRules(), 100 * USDC, 100 * USDC, 100 * USDC)
                    )
                )
            )
        );
        assertEq(address(t), next, "the bond names this treasury");
        vm.prank(owner);
        t.setKeeper(keeper);
    }

    function setUp() public virtual {
        usdc = new MockU();
        reg = new MockIdentityRegistry();
        _deployPool();
        _setUpTreasury();
    }

    function _setUpTreasury() internal {
        treasury = _newTreasury();
        bond = treasury.bond();
        FIRST_LINE = treasury.rules().firstLine;

        address[5] memory who = [lender, agentOp, agentOp2, rootOp, anyone];
        for (uint256 i = 0; i < who.length; i++) {
            usdc.mint(who[i], 10_000 * USDC);
            vm.startPrank(who[i]);
            usdc.approve(address(pool), type(uint256).max);
            usdc.approve(address(bond), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(lender);
        pool.deposit(10_000 * USDC, lender, 0);

        vm.startPrank(owner);
        TREASURY_ID = reg.register("bas-credit-treasury");
        reg.safeTransferFrom(owner, address(treasury), TREASURY_ID);
        treasury.adopt(TREASURY_ID);
        treasury.setInviter(inviter, true);
        vm.stopPrank();

        vm.prank(agentOp);
        AGENT = reg.register("ipfs://agent");
        vm.prank(agentOp2);
        AGENT2 = reg.register("ipfs://agent2");
    }

    // ------------------------------------------------------------------
    // Signatures
    // ------------------------------------------------------------------

    /// An upstream invite: our unbonded first-tier invite for the agent's owner right now.
    function _invite(uint256 id, uint64 expiry) internal view returns (bytes memory) {
        return _inviteBy(INVITER_PK, id, expiry);
    }

    function _inviteBy(uint256 pk, uint256 id, uint64 expiry) internal view returns (bytes memory) {
        return _inviteFor(pk, id, reg.ownerOf(id), expiry);
    }

    function _inviteFor(uint256 pk, uint256 id, address forOwner, uint64 expiry) internal view returns (bytes memory) {
        bytes32 digest = treasury.inviteDigest(id, forOwner, treasury.rules().firstLine, false, expiry);
        (uint8 v, bytes32 r, bytes32 s_) = vm.sign(pk, digest);
        return abi.encodePacked(r, s_, v);
    }

    /// Upstream's `inviteDigest(id, expiry)`: our unbonded first-tier digest for the agent's current owner.
    function _idg(TreasurySponsor t, uint256 id, uint64 expiry) internal view returns (bytes32) {
        return t.inviteDigest(id, reg.ownerOf(id), t.rules().firstLine, false, expiry);
    }

    function _consentFor(uint256 id, uint256 sponsorId, uint256 pk)
        internal
        view
        returns (CreditPool.Consent memory c, bytes memory sig)
    {
        c = CreditPool.Consent({
            agentId: id,
            sponsorId: sponsorId,
            owner: vm.addr(pk),
            maxPremiumBps: 0,
            nonce: pool.nonces(id),
            deadline: vm.getBlockTimestamp() + 1 days
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, pool.consentDigest(c));
        sig = abi.encodePacked(r, s, v);
    }

    function _consent(uint256 id, uint256 pk) internal view returns (CreditPool.Consent memory, bytes memory) {
        return _consentFor(id, TREASURY_ID, pk);
    }

    /// Upstream's `firstLine(id, expiry, invite, consent, sig)`: our unbonded first tier.
    function _fl(uint256 id, uint64 expiry, bytes memory inv, CreditPool.Consent memory c, bytes memory sig) internal {
        treasury.firstLine(id, FIRST_LINE, false, expiry, inv, c, sig);
    }

    function _firstLine(uint256 id, uint256 pk) internal {
        _firstLineWith(id, pk, _far());
    }

    function _firstLineWith(uint256 id, uint256 pk, uint64 expiry) internal {
        bytes memory inv = _invite(id, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, pk);
        vm.prank(relayer);
        _fl(id, expiry, inv, c, sig);
    }

    // ------------------------------------------------------------------
    // Money and loans
    // ------------------------------------------------------------------

    /// Upstream's creator fees from the Pons escrow; here, a plain transfer to the treasury.
    function _creatorFees(uint256 amount) internal {
        usdc.mint(address(treasury), amount);
    }

    function _funded() internal {
        _creatorFees(400 * USDC);
        treasury.sweep();
    }

    function _borrow(address who, uint256 id, uint256 amount, uint64 term) internal returns (uint256) {
        vm.prank(who);
        return pool.borrow(id, amount, term, who, type(uint256).max);
    }

    function _repay(address who, uint256 loanId) internal {
        uint256 id = pool.getLoan(loanId).agentId;
        vm.prank(who);
        pool.repay(loanId, id, type(uint256).max);
    }

    function _default(uint256 loanId) internal {
        vm.warp(pool.getLoan(loanId).defaultableAt + 1);
        pool.markDefault(loanId);
    }

    function _line(uint256 id) internal view returns (uint256) {
        return pool.getAgent(id).delegatedIn;
    }

    function _idle() internal view returns (uint64) {
        return treasury.rules().idleAfter;
    }

    function _qualify(address op, uint256 id) internal {
        for (uint256 i = 0; i < 3; i++) {
            uint256 loan = _borrow(op, id, 5 * USDC, 7 days);
            vm.warp(vm.getBlockTimestamp() + 7 days);
            _repay(op, loan);
        }
    }

    function _raise(uint256 id) internal {
        vm.prank(keeper);
        treasury.raise(id);
    }

    function _rules() internal view returns (URules memory r) {
        TreasurySponsor.Rules memory x = treasury.rules();
        r = URules({
            reserveBps: x.reserveBps,
            firstLine: x.firstLine,
            secondLine: x.secondLine,
            epochCap: treasury.epochCap(),
            epochLength: x.epochLength,
            minSeasoning: x.minSeasoning,
            minQualified: x.minQualified,
            minScore: x.minScore,
            idleAfter: x.idleAfter
        });
    }

    /// Upstream's `setRules(r)` by the owner: rules, and the epoch cap (also as the unbonded cap).
    function _applyRules(URules memory r) internal {
        vm.startPrank(owner);
        treasury.setRules(
            TreasurySponsor.Rules({
                reserveBps: r.reserveBps,
                firstLine: r.firstLine,
                secondLine: r.secondLine,
                epochLength: r.epochLength,
                minSeasoning: r.minSeasoning,
                minQualified: r.minQualified,
                minScore: r.minScore,
                idleAfter: r.idleAfter
            })
        );
        treasury.setCaps(r.epochCap, r.epochCap, treasury.raiseCap());
        vm.stopPrank();
        FIRST_LINE = r.firstLine;
    }

    function _setRaiseCap(uint256 cap) internal {
        (uint256 e, uint256 t) = (treasury.epochCap(), treasury.trustCap()); // read before the prank
        vm.prank(owner);
        treasury.setCaps(e, t, cap);
    }

    // ------------------------------------------------------------------
    // Bonds
    // ------------------------------------------------------------------

    function _deposit(address who, uint256 id) internal {
        vm.prank(who);
        bond.deposit(id);
    }

    function _sell(uint256 id, address from, address to) internal {
        vm.prank(from);
        reg.transferFrom(from, to, id);
    }

    function _blocked() internal view returns (bytes memory) {
        return abi.encodeWithSelector(CreditPool.BorrowBlockedByBacker.selector, TREASURY_ID);
    }
}
