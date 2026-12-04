// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ITransparentUpgradeableProxy, ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {CreditPoolExtended} from "./upgrade/CreditPoolExtended.sol";
import {Base} from "./Base.t.sol";

/// @notice CT-20 (spec §12.1, P-0): upgrade the pool while it holds a line, a loan out, a defaulted loan and bonds, to
///         `CreditPoolExtended`, which appends a storage variable and appends two fields to the end of the `Agent`
///         that `getAgent` returns. The InviteBond, CreditLens and TreasurySponsor deployed before the upgrade were
///         compiled against the old `Agent` and decode the longer tuple with it. Everything they and the pool report
///         stays the same, no storage slot read before the upgrade changes, the invariants hold (I-12), and the old
///         contracts keep working on the new implementation: bond slashing and release, lens reports, a raise, a new
///         default.
/// @dev `_upgrade` writes non-zero values into the appended fields of every agent before anything is read, so each
///      later read by an old contract gets non-zero words past the end of the layout it knows.
contract PoolUpgradeTest is Base {
    uint256 internal constant ALICE = 0xA1; // bonded line with a loan out
    uint256 internal constant BOB = 0xB0B; // bonded line whose loan defaulted; the bond is not slashed yet
    uint256 internal constant CAROL = 0xCA201; // unbonded line and three repaid loans: due a raise
    uint256 internal constant DAVE = 0xDA7E; // a bond and never a line: releasable
    uint256 internal constant AGENT_WORDS = 20; // CreditPool.Agent has 20 static fields, one ABI word each
    uint256 internal constant APPENDED_WORDS = 2; // CreditPoolExtended.Agent appends `note` and `flagged`
    uint256 internal constant NOTE = 0xC720;
    uint256 internal constant EXTRA = 7;
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    uint256 internal alice;
    address internal aliceOwner;
    uint256 internal aliceLoan;
    uint256 internal bob;
    address internal bobOwner;
    uint256 internal carol;
    address internal carolOwner;
    uint256 internal dave;
    address internal daveOwner;

    function setUp() public override {
        super.setUp();

        // Carol: an unbonded first line and three repaid loans (21 days)
        (carol, carolOwner) = _newAgent(CAROL);
        _open(carol, CAROL, 5 * U, false);
        for (uint256 k = 0; k < 3; k++) {
            uint256 loanId = _borrow(carol, carolOwner, 5 * U, 8 days);
            vm.warp(vm.getBlockTimestamp() + 7 days);
            _repay(loanId, carolOwner);
        }

        // Dave: a bond, never a line
        (dave, daveOwner) = _newAgent(DAVE);
        _bond(dave, daveOwner);

        // Bob: a bonded line whose loan is marked defaulted (10 days); the bond is left for after the upgrade
        (bob, bobOwner) = _newAgent(BOB);
        _bond(bob, bobOwner);
        _open(bob, BOB, 5 * U, true);
        uint256 bobLoan = _borrow(bob, bobOwner, 5 * U, 7 days);
        vm.warp(pool.getLoan(bobLoan).defaultableAt + 1);
        pool.markDefault(bobLoan);

        // Alice: a bonded line with a loan out
        (alice, aliceOwner) = _newAgent(ALICE);
        _bond(alice, aliceOwner);
        _open(alice, ALICE, 5 * U, true);
        aliceLoan = _borrow(alice, aliceOwner, 5 * U, 8 days);

        // the state CT-20 asks for: lines, a loan out, a default, bonds
        assertTrue(pool.getAgent(bob).defaulted, "bob defaulted");
        assertTrue(bond.slashable(bob), "bob's bond slashable");
        assertEq(pool.getAgent(alice).activeLoans, 1, "alice has a loan out");
        assertFalse(bond.releasable(alice), "alice's bond held");
        assertTrue(bond.releasable(dave), "dave's bond releasable");
        assertEq(lens.available(carol), 5 * U, "carol's line undrawn");
        assertTrue(treasury.eligibleForRaise(carol), "carol due a raise");
        assertEq(pool.getAgent(rootId).childrenDefaulted, 1, "one default under the root");
    }

    // ------------------------------------------------------------------
    // Tests
    // ------------------------------------------------------------------

    function test_upgradeKeepsEveryReadAndEveryStorageSlot() public {
        (bytes[] memory before, string[] memory what) = _reads();
        (bytes32[] memory slots, bytes32[] memory values) = _recordPoolSlots();
        _assertInvariants();

        CreditPoolExtended next = _upgrade();

        // the old contracts now get a longer tuple than they were compiled for, ending in non-zero words
        uint256[] memory ids = _ids();
        for (uint256 i = 0; i < ids.length; i++) {
            (bool ok, bytes memory raw) = address(pool).staticcall(abi.encodeCall(CreditPool.getAgent, (ids[i])));
            assertTrue(ok, "getAgent");
            assertEq(raw.length, (AGENT_WORDS + APPENDED_WORDS) * 32, "getAgent returns the appended fields");
            CreditPoolExtended.Agent memory x = next.getAgent(ids[i]);
            assertEq(x.note, NOTE + ids[i], "note");
            assertTrue(x.flagged, "flagged");
        }
        assertEq(next.extra(), EXTRA, "appended storage variable");

        _assertSameReads(before, what);
        _assertSlotsUnchanged(slots, values);
        _assertInvariants();
    }

    function test_oldBondLensAndTreasuryKeepWorkingAfterUpgrade() public {
        uint256 price = pool.convertToAssets(1e18);
        CreditPoolExtended next = _upgrade();

        // bond: the defaulted agent's bond goes to the beneficiary, and its owner cannot bond it again
        uint256 safeBefore = u.balanceOf(safe);
        bond.slash(bob);
        assertEq(u.balanceOf(safe) - safeBefore, 5 * U, "bob's bond slashed");
        vm.startPrank(bobOwner);
        u.approve(address(bond), 5 * U);
        vm.expectRevert(abi.encodeWithSelector(InviteBond.AgentDefaulted.selector, bob));
        bond.deposit(bob);
        vm.stopPrank();

        // bond: a loan out holds alice's bond; dave's comes back
        vm.expectRevert(abi.encodeWithSelector(InviteBond.NotReleasable.selector, alice));
        bond.release(alice);
        uint256 daveBefore = u.balanceOf(daveOwner);
        bond.release(dave);
        assertEq(u.balanceOf(daveOwner) - daveBefore, 5 * U, "dave's bond released");

        // pool and lens: alice repays through the new implementation, which leaves the appended fields alone
        _repay(aliceLoan, aliceOwner);
        CreditLens.CreditReport memory r = lens.creditReport(alice);
        assertEq(r.activeLoans, 0, "alice: no loan open");
        assertEq(r.loansRepaid, 1, "alice: one loan repaid");
        assertEq(r.available, 5 * U, "alice: line free again");
        assertFalse(bond.releasable(alice), "alice's bond held while the line is open");
        assertEq(next.getAgent(alice).note, NOTE + alice, "appended field kept through a repayment");

        // treasury: the keeper raises carol to the second tier
        vm.prank(keeper);
        treasury.raise(carol);
        assertEq(lens.creditReport(carol).line, 25 * U, "carol raised");
        assertEq(lens.available(carol), 25 * U, "carol's raised line undrawn");

        // a new loan on alice's bonded line (I-10) defaults under the new implementation; the old bond takes it
        assertEq(bond.bonds(alice).depositor, aliceOwner, "I-10 bond");
        assertEq(treasury.lineOwner(alice), aliceOwner, "I-10 owner");
        uint256 loanId = _borrow(alice, aliceOwner, 5 * U, 7 days);
        vm.warp(pool.getLoan(loanId).defaultableAt + 1);
        pool.markDefault(loanId);
        assertTrue(lens.creditReport(alice).defaulted, "alice defaulted");
        assertEq(lens.creditReport(rootId).childrenDefaulted, 2, "two defaults under the root");
        assertEq(pool.ownerDefaults(aliceOwner), 1, "alice's owner marked");
        assertTrue(bond.slashable(alice), "alice's bond slashable");
        bond.slash(alice);
        assertEq(bond.activeCount(), 0, "every bond closed");

        assertGe(pool.convertToAssets(1e18), price, "I-6");
        _assertInvariants();
    }

    // ------------------------------------------------------------------
    // Upgrade
    // ------------------------------------------------------------------

    /// @dev Upgrade through the timelock-owned ProxyAdmin, then write the appended fields of every agent.
    function _upgrade() internal returns (CreditPoolExtended next) {
        CreditPoolExtended impl = new CreditPoolExtended();
        vm.prank(timelock);
        ProxyAdmin(_proxyAdmin(address(pool))).upgradeAndCall(
            ITransparentUpgradeableProxy(address(pool)), address(impl), ""
        );
        assertEq(
            address(uint160(uint256(vm.load(address(pool), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            address(impl),
            "implementation replaced"
        );
        next = CreditPoolExtended(address(pool));
        uint256[] memory ids = _ids();
        for (uint256 i = 0; i < ids.length; i++) {
            next.setExtension(ids[i], NOTE + ids[i], true, EXTRA);
        }
    }

    function _ids() internal view returns (uint256[] memory ids) {
        ids = new uint256[](5);
        (ids[0], ids[1], ids[2], ids[3], ids[4]) = (rootId, alice, bob, carol, dave);
    }

    // ------------------------------------------------------------------
    // Reads, through the interfaces compiled before the upgrade
    // ------------------------------------------------------------------

    /// @dev Everything the pool, lens, bond and treasury report about the scene, one labelled entry per group.
    function _reads() internal view returns (bytes[] memory r, string[] memory what) {
        uint256[] memory ids = _ids();
        uint256 loans = pool.loanCount();
        r = new bytes[](4 + 4 * ids.length + loans);
        what = new string[](r.length);
        (r[0], what[0]) = (_poolTotals(), "pool totals");
        (r[1], what[1]) = (_poolSettings(), "pool settings");
        (r[2], what[2]) = (_rootReads(), "root");
        (r[3], what[3]) = (_treasuryAndBondTotals(), "treasury and bond totals");
        for (uint256 i = 0; i < ids.length; i++) {
            string memory id = vm.toString(ids[i]);
            (r[4 + 4 * i], what[4 + 4 * i]) = (_agentReads(ids[i]), string.concat("pool agent ", id));
            (r[5 + 4 * i], what[5 + 4 * i]) = (_lensReads(ids[i]), string.concat("lens agent ", id));
            (r[6 + 4 * i], what[6 + 4 * i]) = (_bondReads(ids[i]), string.concat("bond agent ", id));
            (r[7 + 4 * i], what[7 + 4 * i]) = (_lineReads(ids[i]), string.concat("treasury line ", id));
        }
        for (uint256 k = 0; k < loans; k++) {
            uint256 at = 4 + 4 * ids.length + k;
            (r[at], what[at]) = (abi.encode(pool.getLoan(k + 1)), string.concat("loan ", vm.toString(k + 1)));
        }
    }

    function _poolTotals() internal view returns (bytes memory) {
        return abi.encode(
            pool.totalShares(),
            pool.poolLiquidity(),
            pool.totalPrincipalOut(),
            pool.reserve(),
            pool.unclaimedSponsorFees(),
            pool.totalFeesEarned(),
            pool.totalSlashed(),
            pool.totalBadDebt(),
            pool.totalAssets(),
            pool.convertToAssets(1e18),
            pool.loanCount(),
            pool.shares(pool.DEAD())
        );
    }

    function _poolSettings() internal view returns (bytes memory) {
        return abi.encode(
            pool.owner(),
            pool.guardian(),
            pool.pausedUntil(),
            pool.seeded(),
            pool.asset(),
            pool.registry(),
            pool.UNIT(),
            pool.DOMAIN_SEPARATOR(),
            pool.getParams(),
            pool.depositCap(),
            pool.openDeposits(),
            pool.depositor(address(treasury))
        );
    }

    function _rootReads() internal view returns (bytes memory) {
        return abi.encode(
            pool.backing(rootId),
            pool.freeBacking(rootId),
            pool.rootShares(rootId),
            pool.feeLocked(rootId),
            pool.sponsorFees(rootId),
            pool.hook(rootId),
            pool.pendingHook(rootId),
            pool.hookEta(rootId)
        );
    }

    function _treasuryAndBondTotals() internal view returns (bytes memory) {
        return abi.encode(
            treasury.rules(),
            treasury.epochCap(),
            treasury.trustCap(),
            treasury.raiseCap(),
            treasury.vouchedThisEpoch(),
            treasury.trustedThisEpoch(),
            treasury.raisedThisEpoch(),
            treasury.trustRoom(),
            treasury.pendingStake(),
            treasury.agentId(),
            bond.activeCount(),
            bond.activeIds(0, 10)
        );
    }

    function _agentReads(uint256 id) internal view returns (bytes memory) {
        address o = registry.ownerOf(id);
        return abi.encode(
            pool.getAgent(id),
            pool.nonces(id),
            pool.loansOf(id),
            pool.delegateOf(id),
            pool.feesFrom(rootId, id),
            pool.ownerDefaults(o),
            pool.custodian(o),
            pool.isController(id, o)
        );
    }

    function _lensReads(uint256 id) internal view returns (bytes memory) {
        return abi.encode(lens.creditReport(id), lens.score(id), lens.available(id));
    }

    function _bondReads(uint256 id) internal view returns (bytes memory) {
        return abi.encode(
            bond.bonds(id), bond.isBonded(id), bond.releasable(id), bond.slashable(id), bond.unusedReleaseAt(id)
        );
    }

    function _lineReads(uint256 id) internal view returns (bytes memory) {
        return abi.encode(
            treasury.lineOwner(id),
            treasury.lineBonded(id),
            treasury.lineAt(id),
            treasury.score(id),
            treasury.eligibleForRaise(id),
            treasury.reclaimableAt(id)
        );
    }

    function _assertSameReads(bytes[] memory before, string[] memory what) internal view {
        (bytes[] memory now_,) = _reads();
        assertEq(now_.length, before.length, "number of reads");
        for (uint256 i = 0; i < before.length; i++) {
            assertEq(now_[i], before[i], what[i]);
        }
    }

    // ------------------------------------------------------------------
    // Raw storage
    // ------------------------------------------------------------------

    /// @dev Every storage slot of the pool proxy that the reads touch, with its value now.
    function _recordPoolSlots() internal returns (bytes32[] memory slots, bytes32[] memory values) {
        vm.record();
        _reads();
        (slots,) = vm.accesses(address(pool));
        vm.stopRecord();
        values = new bytes32[](slots.length);
        for (uint256 i = 0; i < slots.length; i++) {
            values[i] = vm.load(address(pool), slots[i]);
        }
        assertGt(slots.length, 100, "the reads touch the pool's storage");
    }

    /// @dev Only the implementation pointer may differ: the appended fields went to slots nothing used before.
    function _assertSlotsUnchanged(bytes32[] memory slots, bytes32[] memory values) internal view {
        for (uint256 i = 0; i < slots.length; i++) {
            if (slots[i] == ERC1967Utils.IMPLEMENTATION_SLOT) continue;
            assertEq(vm.load(address(pool), slots[i]), values[i], string.concat("slot ", vm.toString(slots[i])));
        }
    }

    // ------------------------------------------------------------------
    // Invariants (spec §5.5) over this scene: I-1 to I-5, I-7, I-8, I-11, I-13
    // ------------------------------------------------------------------

    function _assertInvariants() internal view {
        assertGe(
            u.balanceOf(address(pool)), pool.poolLiquidity() + pool.reserve() + pool.unclaimedSponsorFees(), "I-1"
        );
        assertEq(pool.shares(pool.DEAD()) + pool.rootShares(rootId), pool.totalShares(), "I-2");

        uint256 principal;
        uint256 delegated;
        uint256 secondLine = treasury.rules().secondLine;
        uint256[] memory ids = _ids();
        for (uint256 i = 1; i < ids.length; i++) {
            CreditPool.Agent memory a = pool.getAgent(ids[i]);
            principal += a.principalOut;
            if (a.sponsor == rootId) delegated += a.delegatedIn;
            else assertEq(a.delegatedIn, 0, "line without a sponsor");
            assertLe(a.principalOut, a.delegatedIn, "I-5");
            assertLe(a.delegatedIn, secondLine, "I-11");
        }
        assertEq(principal, pool.totalPrincipalOut(), "I-3");
        assertEq(delegated, pool.getAgent(rootId).delegatedOut, "I-4");
        assertEq(pool.totalBadDebt(), 0, "I-7");

        uint256 locked;
        for (uint256 k = 1; k <= pool.loanCount(); k++) {
            CreditPool.Loan memory l = pool.getLoan(k);
            if (l.status == CreditPool.LoanStatus.Active) locked += l.fee;
        }
        assertEq(locked, pool.feeLocked(rootId), "I-8");

        bytes32 domain = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("BAS Credit"), keccak256("1"), block.chainid, address(pool))
        );
        assertEq(pool.DOMAIN_SEPARATOR(), domain, "I-13");
    }
}
