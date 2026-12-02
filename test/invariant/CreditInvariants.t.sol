// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {CreditPool} from "../../src/CreditPool.sol";
import {TreasurySponsor} from "../../src/TreasurySponsor.sol";
import {InviteBond} from "../../src/InviteBond.sol";
import {MockU} from "../../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../../src/mocks/MockIdentityRegistry.sol";
import {Base} from "../Base.t.sol";

/// @notice Drives the system with random lines, loans, repayments, defaults, raises, trims, transfers, reclaims,
///         freezes and cap changes. Checks I-6, I-9 and I-10 inline (they are about transitions), the rest as
///         invariants over the state.
contract CreditHandler is Test {
    uint256 internal constant U = 1e18;

    CreditPool internal pool;
    TreasurySponsor internal treasury;
    InviteBond internal bond;
    MockU internal u;
    MockIdentityRegistry internal registry;
    uint256 internal inviterPk;
    uint256 internal rootId;
    address internal keeper;
    address internal safe;

    uint256[] public agents;
    mapping(uint256 => uint256) public ownerPkOf; // agent => current owner's key
    uint256[] public loans;
    uint256 internal nextPk = 0x10_000;
    uint256 public lastPrice;
    uint256 public opened;
    uint256 public borrowed;
    uint256 public repaid;
    uint256 public defaulted;
    uint256 public raised;
    uint256 public trimmed;
    uint256 public closed;
    uint256 public capsLowered;

    constructor(
        CreditPool pool_,
        TreasurySponsor treasury_,
        InviteBond bond_,
        MockU u_,
        MockIdentityRegistry registry_,
        uint256 inviterPk_,
        uint256 rootId_,
        address keeper_,
        address safe_
    ) {
        pool = pool_;
        treasury = treasury_;
        bond = bond_;
        u = u_;
        registry = registry_;
        inviterPk = inviterPk_;
        rootId = rootId_;
        keeper = keeper_;
        safe = safe_;
        lastPrice = pool.convertToAssets(1e18);
    }

    function agentCount() external view returns (uint256) {
        return agents.length;
    }

    function loanCount() external view returns (uint256) {
        return loans.length;
    }

    // I-6 after every action
    modifier checkPrice() {
        _;
        uint256 p = pool.convertToAssets(1e18);
        assertGe(p, lastPrice, "I-6 share price fell");
        lastPrice = p;
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function openLine(uint256 seed, bool bonded, bool second) external checkPrice {
        uint256 pk = nextPk++;
        address owner = vm.addr(pk);
        uint256 id = registry.register(owner);
        ownerPkOf[id] = pk;
        agents.push(id);
        u.mint(owner, 1_000 * U);
        uint256 amount = (!bonded && second) ? 25 * U : 5 * U;
        if (bonded) {
            vm.startPrank(owner);
            u.approve(address(bond), 5 * U);
            bond.deposit(id);
            vm.stopPrank();
        }
        uint64 expiry = uint64(_now() + 15 minutes);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(inviterPk, treasury.inviteDigest(id, owner, amount, bonded, expiry));
        bytes memory inv = abi.encodePacked(r, s, v);
        CreditPool.Consent memory c = CreditPool.Consent({
            agentId: id,
            sponsorId: rootId,
            owner: owner,
            maxPremiumBps: 0,
            nonce: pool.nonces(id),
            deadline: _now() + 1 hours
        });
        (v, r, s) = vm.sign(pk, pool.consentDigest(c));
        try treasury.firstLine(id, amount, bonded, expiry, inv, c, abi.encodePacked(r, s, v)) {
            // I-9: a counter that just grew is within its cap
            assertLe(treasury.vouchedThisEpoch(), treasury.epochCap(), "I-9 epoch");
            assertLe(treasury.trustedThisEpoch(), treasury.trustCap(), "I-9 trust");
            opened++;
        } catch {}
        seed;
    }

    function borrow(uint256 i, uint256 amount, uint256 term) external checkPrice {
        if (agents.length == 0) return;
        uint256 id = agents[i % agents.length];
        address owner = vm.addr(ownerPkOf[id]);
        amount = bound(amount, 5 * U, 25 * U);
        term = bound(term, 1 days, 30 days);
        (uint256 fee,,,) = pool.quoteFee(id, amount, uint64(term));
        vm.prank(owner);
        try pool.borrow(id, amount, uint64(term), owner, fee) returns (uint256 loanId) {
            loans.push(loanId);
            borrowed++;
            // I-10: a bonded line only lends to its consenting owner, on that owner's own bond
            assertEq(treasury.lineOwner(id), owner, "I-10 owner");
            if (treasury.lineBonded(id)) assertEq(bond.bonds(id).depositor, owner, "I-10 bond");
        } catch {}
    }

    function repay(uint256 j, bool byOther) external checkPrice {
        if (loans.length == 0) return;
        uint256 loanId = loans[j % loans.length];
        CreditPool.Loan memory l = pool.getLoan(loanId);
        if (l.status != CreditPool.LoanStatus.Active) return;
        address payer = byOther ? makeAddr("payer") : vm.addr(ownerPkOf[l.agentId]);
        uint256 due = l.principal + l.fee;
        u.mint(payer, due);
        vm.startPrank(payer);
        u.approve(address(pool), due);
        pool.repay(loanId, l.agentId, due);
        vm.stopPrank();
        repaid++;
    }

    function warp(uint256 dt) external checkPrice {
        vm.warp(_now() + bound(dt, 1 hours, 10 days));
    }

    function markDefault(uint256 j) external checkPrice {
        if (loans.length == 0) return;
        uint256 loanId = loans[j % loans.length];
        try pool.markDefault(loanId) {
            defaulted++;
            uint256 id = pool.getLoan(loanId).agentId;
            if (bond.slashable(id)) bond.slash(id);
        } catch {}
    }

    function raise(uint256 i) external checkPrice {
        if (agents.length == 0) return;
        vm.prank(keeper);
        try treasury.raise(agents[i % agents.length]) {
            assertLe(treasury.raisedThisEpoch(), treasury.raiseCap(), "I-9 raise");
            raised++;
        } catch {}
    }

    function trim(uint256 i) external checkPrice {
        if (agents.length == 0) return;
        vm.prank(keeper);
        try treasury.trim(agents[i % agents.length]) {
            trimmed++;
        } catch {}
    }

    function transferAndClose(uint256 i) external checkPrice {
        if (agents.length == 0) return;
        uint256 id = agents[i % agents.length];
        address from = vm.addr(ownerPkOf[id]);
        uint256 pk = nextPk++;
        vm.prank(from);
        registry.transferFrom(from, vm.addr(pk), id);
        ownerPkOf[id] = pk;
        u.mint(vm.addr(pk), 1_000 * U);
        vm.prank(keeper);
        try treasury.closeTransferred(id) {
            closed++;
        } catch {}
    }

    function reclaim(uint256 i) external checkPrice {
        if (agents.length == 0) return;
        try treasury.reclaim(agents[i % agents.length]) {} catch {}
    }

    function freeze(uint256 i) external checkPrice {
        if (agents.length == 0 || i % 7 != 0) return;
        vm.prank(safe);
        try treasury.freeze(agents[i % agents.length]) {} catch {}
    }

    function lowerCaps(uint256 i) external checkPrice {
        if (i % 13 != 0) return;
        // read first: a view call between vm.prank and the target call would use up the prank
        (uint256 e, uint256 t, uint256 r) = (treasury.epochCap() / 2, treasury.trustCap() / 2, treasury.raiseCap() / 2);
        vm.prank(safe);
        treasury.lowerCaps(e, t, r);
        capsLowered++;
    }
}

contract CreditInvariants is Base {
    CreditHandler internal handler;

    function setUp() public override {
        super.setUp();
        handler = new CreditHandler(pool, treasury, bond, u, registry, inviterPk, rootId, keeper, safe);
        targetContract(address(handler));
    }

    /// @notice A fixed sequence through the handler: every action the invariants rely on actually succeeds.
    function test_handlerExercisesEveryPath() public {
        handler.openLine(0, false, false); // agent 0, unbonded 5 U
        handler.openLine(0, true, false); // agent 1, bonded 5 U
        handler.openLine(0, false, true); // agent 2, unbonded 25 U
        assertEq(handler.opened(), 3);
        for (uint256 k = 0; k < 3; k++) {
            handler.borrow(0, 5 * 1e18, 8 days);
            handler.warp(7 days);
            handler.repay(handler.loanCount() - 1, false);
        }
        handler.warp(1 days); // past the 14-day seasoning at day 22
        handler.raise(0);
        assertEq(handler.raised(), 1);
        handler.borrow(2, 20 * 1e18, 8 days);
        handler.trim(2);
        assertEq(handler.trimmed(), 1);
        handler.borrow(1, 5 * 1e18, 1 days);
        handler.warp(5 days);
        handler.markDefault(handler.loanCount() - 1);
        assertEq(handler.defaulted(), 1);
        handler.transferAndClose(0);
        assertEq(handler.closed(), 1);
        handler.lowerCaps(0);
        assertEq(handler.capsLowered(), 1);
        assertEq(handler.borrowed(), 5);
        assertEq(handler.repaid(), 3);
    }

    // I-1
    function invariant_balanceCoversAccounting() public view {
        assertGe(
            u.balanceOf(address(pool)), pool.poolLiquidity() + pool.reserve() + pool.unclaimedSponsorFees(), "I-1"
        );
    }

    // I-2: the only share holders here are the dead seed shares and the treasury's root
    function invariant_sharesAddUp() public view {
        assertEq(pool.shares(pool.DEAD()) + pool.rootShares(rootId), pool.totalShares(), "I-2");
    }

    // I-3, I-4, I-5, I-11
    function invariant_linesAndPrincipal() public view {
        uint256 principal;
        uint256 delegated;
        uint256 n = handler.agentCount();
        TreasurySponsor.Rules memory r = treasury.rules();
        for (uint256 k = 0; k < n; k++) {
            CreditPool.Agent memory a = pool.getAgent(handler.agents(k));
            principal += a.principalOut;
            if (a.sponsor == rootId) delegated += a.delegatedIn;
            else assertEq(a.delegatedIn, 0, "line without a sponsor");
            assertLe(a.principalOut, a.delegatedIn, "I-5");
            assertLe(a.delegatedIn, r.secondLine, "I-11");
        }
        assertEq(principal, pool.totalPrincipalOut(), "I-3");
        assertEq(delegated, pool.getAgent(rootId).delegatedOut, "I-4");
    }

    // I-7
    function invariant_noBadDebt() public view {
        assertEq(pool.totalBadDebt(), 0, "I-7");
    }

    // I-8
    function invariant_feeLockMatchesOpenLoans() public view {
        uint256 locked;
        uint256 m = handler.loanCount();
        for (uint256 k = 0; k < m; k++) {
            CreditPool.Loan memory l = pool.getLoan(handler.loans(k));
            if (l.status == CreditPool.LoanStatus.Active) locked += l.fee;
        }
        assertEq(locked, pool.feeLocked(rootId), "I-8");
    }
}
