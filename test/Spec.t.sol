// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../src/InviteBond.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {Base} from "./Base.t.sol";

/// @notice The spec's test items not covered by test/Credit.t.sol or the ported upstream suites:
///         CT-13, CT-14, CT-15d, CT-16, CT-18, CT-22 and I-13 (spec §12.1, §5.5).
contract SpecTest is Base {
    uint256 internal constant ALICE = 0xA1;
    uint256 internal constant BOB = 0xB0B;
    bytes32 internal constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");

    // ------------------------------------------------------------------
    // I-13: the hand-computed domains equal the standard EIP-712 computation
    // ------------------------------------------------------------------

    function test_I13_domainSeparatorsAreStandard() public {
        bytes32 poolDs = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("BAS Credit"), keccak256("1"), block.chainid, address(pool))
        );
        assertEq(pool.DOMAIN_SEPARATOR(), poolDs, "pool domain");
        bytes32 treasuryDs = keccak256(
            abi.encode(DOMAIN_TYPEHASH, keccak256("BAS Credit Treasury"), keccak256("1"), block.chainid, address(treasury))
        );
        assertEq(treasury.DOMAIN_SEPARATOR(), treasuryDs, "treasury domain");

        // the consent digest is the standard typed-data hash over that domain
        CreditPool.Consent memory c = CreditPool.Consent({
            agentId: 7, sponsorId: rootId, owner: vm.addr(ALICE), maxPremiumBps: 0, nonce: 0, deadline: 123
        });
        bytes32 structHash = keccak256(
            abi.encode(pool.CONSENT_TYPEHASH(), c.agentId, c.sponsorId, c.owner, c.maxPremiumBps, c.nonce, c.deadline)
        );
        assertEq(pool.consentDigest(c), MessageHashUtils.toTypedDataHash(poolDs, structHash), "consent digest");

        // the domain follows the chain id (a fork gets a new domain)
        vm.chainId(block.chainid + 1);
        assertTrue(pool.DOMAIN_SEPARATOR() != poolDs, "chain id bound");
    }

    // ------------------------------------------------------------------
    // CT-13: the hook answers only for its own root
    // ------------------------------------------------------------------

    function test_CT13_hookAnswersOnlyForItsRoot() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 5 * U, false);
        assertTrue(treasury.canBorrow(rootId, id, 5 * U, 8 days, 0, alice, alice, alice));
        assertFalse(treasury.canBorrow(rootId + 1, id, 5 * U, 8 days, 0, alice, alice, alice));

        // a second root pointing its hook at our treasury gets "no" for every borrow
        address rootOp = makeAddr("otherRoot");
        uint256 other = registry.register(rootOp);
        pool.setDepositor(rootOp, true);
        u.mint(rootOp, 200 * U);
        vm.startPrank(rootOp);
        u.approve(address(pool), 200 * U);
        pool.enrollRoot(other, 100 * U);
        pool.setHook(other, address(treasury));
        vm.stopPrank();
        (uint256 id2, address bob) = _newAgent(BOB);
        (CreditPool.Consent memory c, bytes memory sig) = _consentFor(id2, other, BOB);
        vm.prank(rootOp);
        pool.vouchWithConsent(other, id2, 10 * U, 0, c, sig);
        (uint256 fee,,,) = pool.quoteFee(id2, 5 * U, 8 days);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.BorrowBlockedByBacker.selector, other));
        pool.borrow(id2, 5 * U, 8 days, bob, fee);
    }

    function _consentFor(uint256 id, uint256 sponsor, uint256 pk)
        internal
        view
        returns (CreditPool.Consent memory c, bytes memory sig)
    {
        c = CreditPool.Consent({
            agentId: id,
            sponsorId: sponsor,
            owner: vm.addr(pk),
            maxPremiumBps: 0,
            nonce: pool.nonces(id),
            deadline: vm.getBlockTimestamp() + 1 hours
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, pool.consentDigest(c));
        sig = abi.encodePacked(r, s, v);
    }

    // ------------------------------------------------------------------
    // CT-15d: initialization refuses a bond wired elsewhere
    // ------------------------------------------------------------------

    function test_CT15d_initRefusesAMiswiredBond() public {
        TreasurySponsor impl = new TreasurySponsor();
        // a bond naming another treasury (here: the live one)
        vm.expectRevert(TreasurySponsor.InvalidAddress.selector);
        new TransparentUpgradeableProxy(
            address(impl),
            timelock,
            abi.encodeCall(TreasurySponsor.initialize, (pool, address(this), safe, safe, bond, _rules(), 1, 1, 1))
        );
        // a bond on another pool
        CreditPool otherImpl = new CreditPool();
        CreditPool other = CreditPool(
            address(
                new TransparentUpgradeableProxy(
                    address(otherImpl),
                    timelock,
                    abi.encodeCall(
                        CreditPool.initialize,
                        (IERC20(address(u)), IERC8004Identity(address(registry)), address(this), safe, _poolParams())
                    )
                )
            )
        );
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        InviteBond elsewhere =
            new InviteBond(other, IERC8004Identity(address(registry)), ITreasuryRoot(next), safe, 5 * U, 4 days);
        vm.expectRevert(TreasurySponsor.InvalidAddress.selector);
        new TransparentUpgradeableProxy(
            address(impl),
            timelock,
            abi.encodeCall(TreasurySponsor.initialize, (pool, address(this), safe, safe, elsewhere, _rules(), 1, 1, 1))
        );
        // invalid rules are refused at initialization too
        TreasurySponsor.Rules memory r = _rules();
        r.secondLine = r.firstLine - 1;
        next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        InviteBond fresh = new InviteBond(pool, IERC8004Identity(address(registry)), ITreasuryRoot(next), safe, 5 * U, 4 days);
        vm.expectRevert(TreasurySponsor.InvalidRules.selector);
        new TransparentUpgradeableProxy(
            address(impl),
            timelock,
            abi.encodeCall(TreasurySponsor.initialize, (pool, address(this), safe, safe, fresh, r, 1, 1, 1))
        );
    }

    // ------------------------------------------------------------------
    // CT-14, CT-16: the permission matrix of spec §3.3
    // ------------------------------------------------------------------

    function test_CT16_treasuryPermissionMatrix() public {
        (uint256 id,) = _newAgent(ALICE);
        _open(id, ALICE, 25 * U, false);
        address owner_ = address(this); // the deployer, until step 13 hands over to the timelock
        address stranger = makeAddr("stranger");

        // guardian-only: tightening
        address[3] memory notGuardian = [owner_, keeper, stranger];
        for (uint256 k = 0; k < 3; k++) {
            address who = notGuardian[k];
            vm.startPrank(who);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, who));
            treasury.revokeInviter(inviter);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, who));
            treasury.revokeKeeper();
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, who));
            treasury.lowerCaps(0, 0, 0);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, who));
            treasury.freeze(id);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotGuardian.selector, who));
            treasury.retire(1);
            vm.stopPrank();
        }

        // owner-only: loosening
        address[3] memory notOwner = [safe, keeper, stranger];
        for (uint256 k = 0; k < 3; k++) {
            address who = notOwner[k];
            bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
            vm.startPrank(who);
            vm.expectRevert(err);
            treasury.setInviter(who, true);
            vm.expectRevert(err);
            treasury.setKeeper(who);
            vm.expectRevert(err);
            treasury.setGuardian(who);
            vm.expectRevert(err);
            treasury.setFeeSink(who);
            vm.expectRevert(err);
            treasury.setRules(_rules());
            vm.expectRevert(err);
            treasury.setCaps(1, 1, 1);
            vm.expectRevert(err);
            treasury.unfreeze(id);
            vm.expectRevert(err);
            treasury.rescue(address(0xdead), who);
            vm.expectRevert(err);
            treasury.adopt(id);
            vm.stopPrank();
        }

        // keeper-only (CT-14 includes trim)
        address[3] memory notKeeper = [owner_, safe, stranger];
        for (uint256 k = 0; k < 3; k++) {
            address who = notKeeper[k];
            vm.startPrank(who);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, who));
            treasury.raise(id);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, who));
            treasury.trim(id);
            vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, who));
            treasury.closeTransferred(id);
            vm.stopPrank();
        }

        // retire pays the guardian only
        uint256 safeBefore = u.balanceOf(safe);
        uint256 sh = pool.convertToShares(100 * U); // read before the prank
        vm.prank(safe);
        uint256 out = treasury.retire(sh);
        assertEq(u.balanceOf(safe) - safeBefore, out);

        // a revoked keeper and a revoked inviter stop at once
        vm.startPrank(safe);
        treasury.revokeKeeper();
        treasury.revokeInviter(inviter);
        vm.stopPrank();
        vm.prank(keeper);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotKeeper.selector, keeper));
        treasury.trim(id);
        (uint256 id2,) = _newAgent(BOB);
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id2, vm.addr(BOB), 5 * U, false, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id2, BOB);
        vm.expectRevert(abi.encodeWithSelector(TreasurySponsor.NotInvited.selector, id2, inviter));
        treasury.firstLine(id2, 5 * U, false, expiry, inv, c, sig);
    }

    function test_CT16_poolPermissionMatrix() public {
        address[2] memory notOwner = [safe, makeAddr("stranger")];
        for (uint256 k = 0; k < 2; k++) {
            address who = notOwner[k];
            bytes memory err = abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, who);
            vm.startPrank(who);
            vm.expectRevert(err);
            pool.setDepositor(who, true);
            vm.expectRevert(err);
            pool.setDepositCap(1);
            vm.expectRevert(err);
            pool.setOpenDeposits(true);
            vm.expectRevert(err);
            pool.setParams(_poolParams());
            vm.expectRevert(err);
            pool.setGuardian(who);
            vm.expectRevert(err);
            pool.setCustodian(who, true);
            vm.expectRevert(err);
            pool.withdrawReserve(0, who);
            vm.expectRevert(err);
            pool.reserveToStake(rootId, 1);
            vm.stopPrank();
        }
        // the guardian pauses and unpauses; a stranger cannot
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(CreditPool.NotGuardian.selector);
        pool.pause();
        vm.prank(safe);
        pool.pause();
        vm.prank(safe);
        pool.unpause();
        // both proxies are administered by the timelock
        assertEq(Ownable(_proxyAdmin(address(pool))).owner(), timelock);
        assertEq(Ownable(_proxyAdmin(address(treasury))).owner(), timelock);
    }

    // ------------------------------------------------------------------
    // CT-18: one of several loans defaults
    // ------------------------------------------------------------------

    function test_CT18_oneOfSeveralLoansDefaults() public {
        (uint256 id, address alice) = _newAgent(ALICE);
        _open(id, ALICE, 25 * U, false);
        uint256 shortLoan = _borrow(id, alice, 5 * U, 1 days);
        uint256 longLoan = _borrow(id, alice, 10 * U, 30 days);
        vm.warp(pool.getLoan(shortLoan).defaultableAt + 1);
        pool.markDefault(shortLoan);

        CreditPool.Agent memory a = pool.getAgent(id);
        assertTrue(a.defaulted);
        assertEq(a.activeLoans, 1, "the other loan stays open");
        assertEq(a.delegatedIn, 20 * U, "the defaulted principal left the line");
        assertEq(a.sponsor, rootId, "the sponsorship lasts until the last loan closes");

        // no new borrow, but the open loan can still be repaid
        (uint256 fee,,,) = pool.quoteFee(id, 5 * U, 8 days);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CreditPool.AgentDefaulted.selector, id));
        pool.borrow(id, 5 * U, 8 days, alice, fee);
        uint256 freeBefore = pool.freeBacking(rootId);
        _repay(longLoan, alice);
        a = pool.getAgent(id);
        assertEq(a.activeLoans, 0);
        assertEq(a.sponsor, 0, "residual returned, sponsorship over");
        assertEq(a.delegatedIn, 0);
        assertGt(pool.freeBacking(rootId), freeBefore, "the residual line is free backing again");
    }

    // ------------------------------------------------------------------
    // CT-22: a full shutdown (spec F-11) leaves only the seed's value in the pool
    // ------------------------------------------------------------------

    function test_CT22_fullShutdown() public {
        (uint256 a1, address alice) = _newAgent(ALICE);
        (uint256 a2, address bob) = _newAgent(BOB);
        _bond(a2, bob);
        _open(a1, ALICE, 5 * U, false);
        _open(a2, BOB, 5 * U, true);
        uint256 good = _borrow(a1, alice, 5 * U, 8 days);
        uint256 bad = _borrow(a2, bob, 5 * U, 8 days);

        // 1-2. stop invites, freeze every line
        vm.startPrank(safe);
        treasury.revokeInviter(inviter);
        treasury.freeze(a1);
        treasury.freeze(a2);
        vm.stopPrank();
        // 3. loans close: one repaid, one defaulted
        vm.warp(vm.getBlockTimestamp() + 7 days);
        _repay(good, alice);
        vm.warp(pool.getLoan(bad).defaultableAt + 1);
        pool.markDefault(bad);
        bond.slash(a2);
        assertEq(pool.getAgent(rootId).delegatedOut, 0, "every line back");
        // 4. take everything out
        treasury.collect();
        uint256 all = pool.rootShares(rootId); // read before the prank
        vm.prank(safe);
        treasury.retire(all);
        pool.withdrawReserve(pool.reserve(), safe); // the owner (the deployer here, the timelock on mainnet)
        assertEq(pool.rootShares(rootId), 0);
        assertEq(pool.unclaimedSponsorFees(), 0);
        assertEq(pool.totalPrincipalOut(), 0);
        // what remains is the dead seed shares' value, to rounding
        assertApproxEqAbs(u.balanceOf(address(pool)), pool.convertToAssets(pool.shares(pool.DEAD())), 2);
        assertEq(pool.totalShares(), pool.shares(pool.DEAD()));
        // 5. bonds: the slashed one went to the Safe; nothing else is held
        assertEq(u.balanceOf(address(bond)), 0);
    }
}
