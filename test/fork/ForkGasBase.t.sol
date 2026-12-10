// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {CreditPool} from "../../src/CreditPool.sol";
import {TreasurySponsor} from "../../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../../src/InviteBond.sol";
import {IERC8004Identity} from "../../src/interfaces/IERC8004Identity.sol";

interface IRegistry8004Gas is IERC8004Identity {
    function register() external returns (uint256);
    function safeTransferFrom(address from, address to, uint256 id) external;
}

/// @notice The whole system on a BSC mainnet fork (real USDC, the mainnet asset; real ERC-8004 registry; the mainnet
///         parameters of script/Config.sol), and a gas meter for transactions. Skipped unless BSC_RPC_URL is set.
///
///         The meter expects isolation (inline config `default.isolate = true` on the test contract): every top-level
///         call is then its own transaction, with cold storage and the intrinsic 21,000 gas and calldata charged, as
///         on chain. Under isolation `{gas: g}` is a transaction gas limit of `g + 21,000`, and
///         `lastCallGas().gasTotalUsed` is the receipt's gasUsed (after refunds).
abstract contract ForkGasBase is Test {
    address internal constant USDC_MAINNET = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d; // Binance-Peg USD Coin, 18 decimals
    address internal constant REGISTRY_MAINNET = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    uint256 internal constant U = 1e18; // one whole unit of the asset
    uint256 internal constant TX_BASE = 21_000; // isolation adds this to `{gas: g}`
    uint256 internal constant MAX_LIMIT = 3_000_000;

    IERC20 internal usdc = IERC20(USDC_MAINNET);
    IRegistry8004Gas internal registry = IRegistry8004Gas(REGISTRY_MAINNET);
    CreditPool internal pool;
    TreasurySponsor internal treasury;
    InviteBond internal bond;
    address internal safe = makeAddr("bas-credit-gas-safe");
    // keccak-derived keys and unique labels: small keys and common labels map to mainnet addresses that may carry
    // EIP-7702 code refusing ERC-721 transfers
    uint256 internal inviterPk = uint256(keccak256("bas-credit-gas-inviter"));
    uint256 internal keeperPk = uint256(keccak256("bas-credit-gas-keeper"));
    uint256 internal alicePk = uint256(keccak256("bas-credit-gas-alice"));
    uint256 internal bobPk = uint256(keccak256("bas-credit-gas-bob"));
    address internal keeper;
    address internal alice;
    address internal bob;
    uint256 internal rootId;

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        assertEq(IERC20Metadata(USDC_MAINNET).decimals(), 18, "the asset's unit");
        keeper = vm.addr(keeperPk);
        alice = vm.addr(alicePk);
        bob = vm.addr(bobPk);
        _deploySystem();
        _adoptRoot();
        deal(USDC_MAINNET, alice, 100 * U);
        deal(USDC_MAINNET, bob, 100 * U);
        console.log("fork block", block.number);
        assertTrue(_isolated(), "needs isolation: inline config default.isolate = true");
    }

    function _poolParams() internal pure returns (CreditPool.Params memory) {
        return CreditPool.Params({
            minLoan: 5 * U,
            maxLoan: 25 * U,
            minTerm: 1 days,
            maxTerm: 30 days,
            grace: 3 days,
            minScoreTerm: 7 days,
            feeBps: 100,
            sponsorFeeBps: 2500,
            protocolFeeBps: 2500,
            minStake: 100 * U,
            maxUtilizationBps: 10_000,
            keeperBounty: 0
        });
    }

    function _deploySystem() internal {
        pool = CreditPool(
            address(
                new TransparentUpgradeableProxy(
                    address(new CreditPool()),
                    safe,
                    abi.encodeCall(
                        CreditPool.initialize,
                        (usdc, IERC8004Identity(REGISTRY_MAINNET), address(this), safe, _poolParams())
                    )
                )
            )
        );
        deal(USDC_MAINNET, address(this), 3_000 * U);
        usdc.approve(address(pool), U);
        pool.seed();

        TreasurySponsor impl = new TreasurySponsor();
        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        bond = new InviteBond(pool, IERC8004Identity(REGISTRY_MAINNET), ITreasuryRoot(next), safe, 5 * U, 4 days);
        TreasurySponsor.Rules memory r = TreasurySponsor.Rules({
            reserveBps: 0,
            firstLine: 5 * U,
            secondLine: 25 * U,
            epochLength: 7 days,
            minSeasoning: 14 days,
            minQualified: 3,
            minScore: 100,
            idleAfter: 30 days
        });
        treasury = TreasurySponsor(
            address(
                new TransparentUpgradeableProxy(
                    address(impl),
                    safe,
                    abi.encodeCall(
                        TreasurySponsor.initialize,
                        (pool, address(this), safe, safe, bond, r, 200 * U, 100 * U, 100 * U)
                    )
                )
            )
        );
        require(address(treasury) == next, "treasury address");
        pool.setDepositor(address(treasury), true);
        pool.setDepositCap(5_000 * U);
    }

    function _adoptRoot() internal {
        address deployer = makeAddr("bas-credit-gas-deployer");
        vm.prank(deployer);
        rootId = registry.register();
        vm.prank(deployer);
        registry.safeTransferFrom(deployer, address(treasury), rootId);
        treasury.adopt(rootId);
        treasury.setInviter(vm.addr(inviterPk), true);
        treasury.setKeeper(keeper);
        usdc.transfer(address(treasury), 2_000 * U);
        treasury.sweep();
    }

    // ------------------------------------------------------------------
    // Gas meter
    // ------------------------------------------------------------------

    /// Under isolation even a view call is charged the intrinsic 21,000.
    function _isolated() internal returns (bool) {
        (bool ok,) = address(pool).call(abi.encodeCall(CreditPool.loanCount, ()));
        require(ok, "probe");
        return vm.lastCallGas().gasTotalUsed >= TX_BASE;
    }

    /// The lowest transaction gas limit (to 100 gas) at which `from` calling `to` with `data` succeeds. The state is
    /// restored after each try.
    function _minLimit(address from, address to, bytes memory data) internal returns (uint256 hi) {
        uint256 snap = vm.snapshotState();
        uint256 lo = TX_BASE + 4_000;
        hi = MAX_LIMIT;
        while (hi - lo > 100) {
            uint256 mid = (lo + hi) / 2;
            vm.prank(from);
            (bool ok,) = to.call{gas: mid - TX_BASE}(data);
            vm.revertToState(snap);
            if (ok) hi = mid;
            else lo = mid;
        }
        vm.deleteStateSnapshot(snap);
        require(hi < MAX_LIMIT, "never succeeds");
    }

    /// The larger of the lowest limit and 1.3 x the gas used, rounded up to 50,000.
    function _suggest(uint256 minLimit, uint256 used) internal pure returns (uint256) {
        uint256 want = used * 13 / 10;
        if (minLimit > want) want = minLimit;
        return (want + 49_999) / 50_000 * 50_000;
    }

    /// Bisect the lowest limit, send the transaction at `suggested`, log the figures, and check that `suggested`
    /// covers both the lowest limit and 1.3 x the gas used.
    function _measure(
        string memory name,
        bool viaHook,
        address from,
        address to,
        bytes memory data,
        uint256 current,
        uint256 suggested
    ) internal returns (bytes memory ret) {
        uint256 minLimit = _minLimit(from, to, data);
        bool ok;
        vm.prank(from);
        (ok, ret) = to.call{gas: suggested - TX_BASE}(data);
        assertTrue(ok, string.concat(name, ": reverts at the suggested limit"));
        uint256 used = vm.lastCallGas().gasTotalUsed;
        uint256 formula = _suggest(minLimit, used);
        _log(name, viaHook, used, minLimit, formula, suggested, current);
        assertLe(minLimit, suggested, string.concat(name, ": suggested limit too low"));
        assertLe(formula, suggested, string.concat(name, ": suggested limit under 1.3x the gas used"));
    }

    function _log(
        string memory name,
        bool viaHook,
        uint256 used,
        uint256 minLimit,
        uint256 formula,
        uint256 suggested,
        uint256 current
    ) internal pure {
        string memory verdict = current < minLimit
            ? "REVERTS"
            : current < formula ? "enough, under 1.3x the gas used" : "ok";
        console.log(
            string.concat(
                name,
                viaHook ? " | hook yes" : " | hook no",
                " | used ",
                vm.toString(used),
                " | min limit ",
                vm.toString(minLimit),
                " | formula ",
                vm.toString(formula),
                " | suggested ",
                vm.toString(suggested),
                " | current ",
                vm.toString(current),
                " (",
                verdict,
                ")"
            )
        );
    }

    // ------------------------------------------------------------------
    // Building blocks (not measured)
    // ------------------------------------------------------------------

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function _send(address from, address to, bytes memory data) internal returns (bytes memory ret) {
        bool ok;
        vm.prank(from);
        (ok, ret) = to.call(data);
        require(ok, "call failed");
    }

    function _register(address owner) internal returns (uint256 id) {
        vm.prank(owner);
        id = registry.register();
    }

    function _approveData(address spender, uint256 amount) internal pure returns (bytes memory) {
        return abi.encodeCall(IERC20.approve, (spender, amount));
    }

    function _firstLineData(uint256 id, address owner, uint256 ownerPk, uint256 amount, bool bonded)
        internal
        view
        returns (bytes memory)
    {
        uint64 expiry = uint64(_now() + 15 minutes);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(inviterPk, treasury.inviteDigest(id, owner, amount, bonded, expiry));
        bytes memory invite = abi.encodePacked(r, s, v);
        CreditPool.Consent memory c = CreditPool.Consent({
            agentId: id,
            sponsorId: rootId,
            owner: owner,
            maxPremiumBps: 0,
            nonce: pool.nonces(id),
            deadline: _now() + 1 hours
        });
        (v, r, s) = vm.sign(ownerPk, pool.consentDigest(c));
        return
            abi.encodeCall(
                TreasurySponsor.firstLine, (id, amount, bonded, expiry, invite, c, abi.encodePacked(r, s, v))
            );
    }

    function _firstLine(uint256 id, address owner, uint256 ownerPk, uint256 amount, bool bonded) internal {
        _send(keeper, address(treasury), _firstLineData(id, owner, ownerPk, amount, bonded));
    }

    function _bond(uint256 id, address owner) internal {
        _send(owner, USDC_MAINNET, _approveData(address(bond), 5 * U));
        _send(owner, address(bond), abi.encodeCall(InviteBond.deposit, (id)));
    }

    function _borrowData(uint256 id, address to, uint256 amount, uint64 term) internal pure returns (bytes memory) {
        return abi.encodeCall(CreditPool.borrow, (id, amount, term, to, type(uint256).max));
    }

    function _borrow(uint256 id, address owner, uint256 amount, uint64 term) internal returns (uint256) {
        return abi.decode(_send(owner, address(pool), _borrowData(id, owner, amount, term)), (uint256));
    }

    function _due(uint256 loanId) internal view returns (uint256) {
        CreditPool.Loan memory l = pool.getLoan(loanId);
        return l.principal + l.fee;
    }

    function _approveDue(uint256 loanId, address payer) internal {
        _send(payer, USDC_MAINNET, _approveData(address(pool), _due(loanId)));
    }

    function _repayData(uint256 loanId, uint256 id) internal view returns (bytes memory) {
        return abi.encodeCall(CreditPool.repay, (loanId, id, _due(loanId)));
    }

    function _repay(uint256 loanId, uint256 id, address payer) internal {
        _approveDue(loanId, payer);
        _send(payer, address(pool), _repayData(loanId, id));
    }

    function _collect() internal {
        _send(keeper, address(treasury), abi.encodeCall(TreasurySponsor.collect, ()));
    }
}
