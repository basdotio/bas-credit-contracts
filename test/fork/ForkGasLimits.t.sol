// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {CreditPool} from "../../src/CreditPool.sol";
import {TreasurySponsor} from "../../src/TreasurySponsor.sol";
import {InviteBond} from "../../src/InviteBond.sol";
import {ForkGasBase} from "./ForkGasBase.t.sol";

/// @notice Gas limits for the backend's and the keeper's transactions, measured as real transactions on a BSC mainnet
///         fork (see ForkGasBase). Skipped unless BSC_RPC_URL is set.
///
///         For each transaction the log gives the gas used, the lowest transaction gas limit that succeeds
///         (bisected), and the suggestion: the larger of that limit and 1.3 x the gas used, rounded up to 50,000. A
///         path that calls the treasury's hook needs far more limit than it uses, because the pool requires HOOK_GAS
///         (300,000) plus overhead to be left before each hook call and reverts with HookStarved otherwise.
///
///         Each measurement is the costliest case we know of: the agent's first repayment, the pool's first repayment
///         and default, a fee sink and bond contract that start empty, a bond closed from the middle of the list.
///         Rows marked "steady state" repeat a repayment once the pool has had repayments and the sponsor fees were
///         just collected. CT-24 (ForkGas.t.sol) measures without isolation, inside one transaction with warm
///         storage, and reads lower.
///
///         The asset is Binance-Peg USDC, the mainnet asset. The limits were first measured with $U; a transaction
///         that touches the token uses 6,500 to 9,800 gas less with USDC (2026-12-10, fork block 138,499,454:
///         approve 53,440 against 60,257, the agent's first repayment 329,657 against 336,852). The rows that do
///         not move the token read the same, and no suggested limit changed.
///
///         Measured again on 2026-12-16 on main 0fdee78 (fork block 139,661,075; the same figures at 139,661,453).
///         The pre-launch fixes in src (e320b4d) add 180 to 460 gas to firstLine, borrow and the paths that call the
///         treasury's hook: borrow uses 532,877 and needs a limit of at least 869,070 (868,617 before), firstLine
///         uses 407,768 (lowest limit 419,753). The other rows read the same, and no suggested limit changed.
/// forge-config: default.isolate = true
contract ForkGasLimitsTest is ForkGasBase {
    // gas limits in use before this test (docs and backend config)
    uint256 internal constant CUR_APPROVE = 100_000;
    uint256 internal constant CUR_DEPOSIT = 300_000;
    uint256 internal constant CUR_KEEPER = 800_000; // raise, trim, closeTransferred, reclaim
    uint256 internal constant CUR_BOND_TREASURY = 300_000; // slash, release, collect
    uint256 internal constant CUR_REPAY = 350_000;
    uint256 internal constant CUR_REPAY_RELEASE = 800_000; // gas.repay_release
    uint256 internal constant CUR_MARK_DEFAULT = 800_000;
    uint256 internal constant CUR_FIRST_LINE = 600_000;
    uint256 internal constant CUR_BORROW = 1_000_000;

    // suggested transaction gas limits: the larger of the lowest limit that succeeds and 1.3 x the gas used, rounded
    // up to 50,000, for the costliest case measured below
    uint256 internal constant SUG_APPROVE = 100_000;
    uint256 internal constant SUG_DEPOSIT = 350_000;
    uint256 internal constant SUG_RAISE = 250_000;
    uint256 internal constant SUG_UNVOUCH = 500_000; // trim, closeTransferred, reclaim
    uint256 internal constant SUG_BOND_CLOSE = 200_000; // slash, release
    uint256 internal constant SUG_COLLECT = 200_000;
    uint256 internal constant SUG_REPAY = 450_000;
    uint256 internal constant SUG_REPAY_RELEASE = 750_000;
    uint256 internal constant SUG_MARK_DEFAULT = 600_000; // 550,000 while the keeper bounty is 0
    uint256 internal constant SUG_FIRST_LINE = 550_000;
    uint256 internal constant SUG_BORROW = 900_000;

    /// Bonded lane end to end: approve and deposit the bond, first line, borrow (to a wallet holding no USDC), approve
    /// and repay; then the idle line is reclaimed, the bond released (to a depositor holding no USDC, from ahead of
    /// Bob's in the bond list) and the sponsor fees collected. Last, Bob's first repayment in a pool that has had one
    /// and whose fees were just collected (steady state).
    function test_gas_bondedLineLifecycle() public {
        uint256 id = _register(alice);
        _measure(
            "USDC.approve (bond)",
            false,
            alice,
            USDC_MAINNET,
            _approveData(address(bond), 5 * U),
            CUR_APPROVE,
            SUG_APPROVE
        );
        _measure(
            "bond.deposit",
            false,
            alice,
            address(bond),
            abi.encodeCall(InviteBond.deposit, (id)),
            CUR_DEPOSIT,
            SUG_DEPOSIT
        );
        uint256 bobId = _register(bob);
        _bond(bobId, bob);
        bytes memory line = _firstLineData(id, alice, alicePk, 5 * U, true);
        _measure("treasury.firstLine (bonded)", false, keeper, address(treasury), line, CUR_FIRST_LINE, SUG_FIRST_LINE);
        bytes memory borrow = _borrowData(id, makeAddr("bas-credit-gas-payee"), 5 * U, 8 days);
        bytes memory ret = _measure("pool.borrow", true, alice, address(pool), borrow, CUR_BORROW, SUG_BORROW);
        uint256 loanId = abi.decode(ret, (uint256));

        vm.warp(_now() + 7 days);
        bytes memory approve = _approveData(address(pool), _due(loanId));
        _measure("USDC.approve (repay)", false, alice, USDC_MAINNET, approve, CUR_APPROVE, SUG_APPROVE);
        _measure("pool.repay", false, alice, address(pool), _repayData(loanId, id), CUR_REPAY, SUG_REPAY);

        vm.warp(_now() + 30 days);
        bytes memory reclaim = abi.encodeCall(TreasurySponsor.reclaim, (id));
        _measure("treasury.reclaim", true, keeper, address(treasury), reclaim, CUR_KEEPER, SUG_UNVOUCH);
        deal(USDC_MAINNET, alice, 0);
        bytes memory release = abi.encodeCall(InviteBond.release, (id));
        _measure("bond.release", false, keeper, address(bond), release, CUR_BOND_TREASURY, SUG_BOND_CLOSE);
        bytes memory collect = abi.encodeCall(TreasurySponsor.collect, ());
        _measure("treasury.collect", false, keeper, address(treasury), collect, CUR_BOND_TREASURY, SUG_COLLECT);
        assertEq(pool.getAgent(id).sponsor, 0);
        assertFalse(bond.isBonded(id));

        _firstLine(bobId, bob, bobPk, 5 * U, true);
        uint256 bobLoan = _borrow(bobId, bob, 5 * U, 8 days);
        vm.warp(_now() + 7 days);
        _approveDue(bobLoan, bob);
        _measure(
            "pool.repay (steady state)", false, bob, address(pool), _repayData(bobLoan, bobId), CUR_REPAY, SUG_REPAY
        );
    }

    /// Three qualified loans earn a raise; the keeper raises, trims back to the first tier, and closes the line once
    /// the agent is sold; the buyer's bond replaces the seller's, refunded to a seller holding no USDC.
    function test_gas_raiseTrimCloseTransferred() public {
        uint256 id = _register(alice);
        _bond(id, alice);
        _firstLine(id, alice, alicePk, 5 * U, true);
        for (uint256 i; i < 3; i++) {
            uint256 loanId = _borrow(id, alice, 5 * U, 8 days);
            vm.warp(_now() + 7 days);
            _repay(loanId, id, alice);
        }
        assertTrue(treasury.eligibleForRaise(id), "eligible");

        bytes memory raise = abi.encodeCall(TreasurySponsor.raise, (id));
        _measure("treasury.raise", false, keeper, address(treasury), raise, CUR_KEEPER, SUG_RAISE);
        assertEq(pool.getAgent(id).delegatedIn, 25 * U);
        bytes memory trim = abi.encodeCall(TreasurySponsor.trim, (id));
        _measure("treasury.trim", true, keeper, address(treasury), trim, CUR_KEEPER, SUG_UNVOUCH);
        assertEq(pool.getAgent(id).delegatedIn, 5 * U);

        vm.prank(alice);
        registry.safeTransferFrom(alice, bob, id);
        bytes memory close = abi.encodeCall(TreasurySponsor.closeTransferred, (id));
        _measure("treasury.closeTransferred", true, keeper, address(treasury), close, CUR_KEEPER, SUG_UNVOUCH);
        assertEq(pool.getAgent(id).sponsor, 0);

        _send(bob, USDC_MAINNET, _approveData(address(bond), 5 * U));
        deal(USDC_MAINNET, alice, 0);
        bytes memory deposit = abi.encodeCall(InviteBond.deposit, (id));
        _measure("bond.deposit (replaces)", false, bob, address(bond), deposit, CUR_DEPOSIT, SUG_DEPOSIT);
        assertEq(bond.bonds(id).depositor, bob);
    }

    /// The guardian freezes a drawn line; the repayment hands the line back and calls the hook. Then the same once the
    /// pool has had a repayment and the fees were collected (steady state).
    function test_gas_repayFrozen() public {
        _frozenRepay("pool.repay (frozen, releases)", _register(alice), alice, alicePk);
        _collect();
        _frozenRepay("pool.repay (frozen, releases, steady state)", _register(bob), bob, bobPk);
    }

    function _frozenRepay(string memory name, uint256 id, address owner, uint256 ownerPk) internal {
        _firstLine(id, owner, ownerPk, 5 * U, false);
        uint256 loanId = _borrow(id, owner, 5 * U, 8 days);
        _send(safe, address(treasury), abi.encodeCall(TreasurySponsor.freeze, (id)));
        vm.warp(_now() + 7 days);
        _approveDue(loanId, owner);
        _measure(name, true, owner, address(pool), _repayData(loanId, id), CUR_REPAY_RELEASE, SUG_REPAY_RELEASE);
        assertEq(pool.getAgent(id).sponsor, 0);
    }

    /// A second-tier line with two loans: the first defaults (the hook hears of it), and repaying the last one returns
    /// the dead agent's leftover line through the hook. Then the same in steady state.
    function test_gas_defaultThenLastRepay() public {
        _defaultThenRepay("", _register(alice), alice, alicePk);
        _collect();
        _defaultThenRepay(", steady state", _register(bob), bob, bobPk);
    }

    function _defaultThenRepay(string memory tag, uint256 id, address owner, uint256 ownerPk) internal {
        _firstLine(id, owner, ownerPk, 25 * U, false);
        uint256 bad = _borrow(id, owner, 5 * U, 1 days);
        uint256 good = _borrow(id, owner, 5 * U, 30 days);
        vm.warp(pool.getLoan(bad).defaultableAt + 1);
        bytes memory mark = abi.encodeCall(CreditPool.markDefault, (bad));
        string memory name = string.concat("pool.markDefault (a loan left", tag, ")");
        _measure(name, true, keeper, address(pool), mark, CUR_MARK_DEFAULT, SUG_MARK_DEFAULT);
        assertTrue(pool.getAgent(id).defaulted);

        _approveDue(good, owner);
        name = string.concat("pool.repay (defaulted, last loan, releases", tag, ")");
        _measure(name, true, owner, address(pool), _repayData(good, id), CUR_REPAY_RELEASE, SUG_REPAY_RELEASE);
        assertEq(pool.getAgent(id).sponsor, 0);
    }

    /// A bonded line fully drawn defaults on its only loan: the hook hears of the default and of the (empty) leftover
    /// release. Then the bond, ahead of Bob's in the list, is slashed.
    function test_gas_markDefaultLastLoanAndSlash() public {
        uint256 id = _register(alice);
        _bond(id, alice);
        _bond(_register(bob), bob);
        _firstLine(id, alice, alicePk, 5 * U, true);
        uint256 bad = _borrow(id, alice, 5 * U, 1 days);
        vm.warp(pool.getLoan(bad).defaultableAt + 1);
        bytes memory mark = abi.encodeCall(CreditPool.markDefault, (bad));
        _measure("pool.markDefault (last loan)", true, keeper, address(pool), mark, CUR_MARK_DEFAULT, SUG_MARK_DEFAULT);
        assertEq(pool.getAgent(id).sponsor, 0);
        bytes memory slash = abi.encodeCall(InviteBond.slash, (id));
        _measure("bond.slash", false, keeper, address(bond), slash, CUR_BOND_TREASURY, SUG_BOND_CLOSE);
        assertFalse(bond.isBonded(id));
    }

    /// A second-tier line partly drawn defaults on its only loan: the rest of the line goes back through the hook.
    function test_gas_markDefaultWithResidual() public {
        uint256 id = _register(alice);
        _firstLine(id, alice, alicePk, 25 * U, false);
        uint256 bad = _borrow(id, alice, 5 * U, 1 days);
        vm.warp(pool.getLoan(bad).defaultableAt + 1);
        bytes memory mark = abi.encodeCall(CreditPool.markDefault, (bad));
        string memory name = "pool.markDefault (last loan, leftover line)";
        _measure(name, true, keeper, address(pool), mark, CUR_MARK_DEFAULT, SUG_MARK_DEFAULT);
        assertEq(pool.getAgent(id).sponsor, 0);
    }

    /// Mainnet starts with no keeper bounty; if the timelock sets one, markDefault also pays the caller from the
    /// reserve before calling the hook.
    function test_gas_markDefaultWithKeeperBounty() public {
        CreditPool.Params memory p = _poolParams();
        p.keeperBounty = U / 10;
        pool.setParams(p);
        usdc.approve(address(pool), 10 * U);
        pool.fundReserve(10 * U);
        uint256 id = _register(alice);
        _firstLine(id, alice, alicePk, 25 * U, false);
        uint256 bad = _borrow(id, alice, 5 * U, 1 days);
        vm.warp(pool.getLoan(bad).defaultableAt + 1);
        bytes memory mark = abi.encodeCall(CreditPool.markDefault, (bad));
        string memory name = "pool.markDefault (last loan, leftover line, keeper bounty)";
        _measure(name, true, keeper, address(pool), mark, CUR_MARK_DEFAULT, SUG_MARK_DEFAULT);
        assertEq(usdc.balanceOf(keeper), U / 10);
    }
}
