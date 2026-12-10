// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {CreditPool} from "../../src/CreditPool.sol";
import {TreasurySponsor} from "../../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../../src/InviteBond.sol";
import {IERC8004Identity} from "../../src/interfaces/IERC8004Identity.sol";

interface IRegistry8004 is IERC8004Identity {
    function register() external returns (uint256);
    function safeTransferFrom(address from, address to, uint256 id) external;
}

/// @notice CT-24: on a BSC mainnet fork, with the real USDC and the real ERC-8004 registry, the suggested gas limits
///         (spec F-1, F-2, §9.7: firstLine 600k, borrow 1,000k, markDefault 800k; borrow was 700k before this test) are enough, and the measured costs are
///         logged. Skipped unless BSC_RPC_URL is set. Measured inside one transaction (warm storage, no intrinsic gas),
///         so the figures read low; ForkGasLimits.t.sol measures each call as its own transaction.
contract ForkGasTest is Test {
    address internal constant USDC_MAINNET = 0x8AC76a51cc950d9822D68b83fE1Ad97B32Cd580d; // Binance-Peg USD Coin, 18 decimals
    address internal constant REGISTRY_MAINNET = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    uint256 internal constant U = 1e18;

    IERC20 internal usdc = IERC20(USDC_MAINNET);
    IRegistry8004 internal registry = IRegistry8004(REGISTRY_MAINNET);
    CreditPool internal pool;
    TreasurySponsor internal treasury;
    InviteBond internal bond;
    address internal safe = makeAddr("safe");
    address internal keeper = makeAddr("keeper");
    uint256 internal inviterPk = uint256(keccak256("bas-credit-fork-inviter"));
    // not a small key: small keys are public, and on mainnet some carry EIP-7702 code that refuses ERC-721 mints
    uint256 internal alicePk = uint256(keccak256("bas-credit-fork-alice"));
    address internal alice;
    uint256 internal rootId;
    uint256 internal agentId;

    function setUp() public {
        string memory rpc = vm.envOr("BSC_RPC_URL", string(""));
        if (bytes(rpc).length == 0) {
            vm.skip(true);
            return;
        }
        vm.createSelectFork(rpc);
        alice = vm.addr(alicePk);

        CreditPool.Params memory p = CreditPool.Params({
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
        pool = CreditPool(
            address(
                new TransparentUpgradeableProxy(
                    address(new CreditPool()),
                    safe,
                    abi.encodeCall(
                        CreditPool.initialize, (usdc, IERC8004Identity(REGISTRY_MAINNET), address(this), safe, p)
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
                        TreasurySponsor.initialize, (pool, address(this), safe, safe, bond, r, 200 * U, 100 * U, 100 * U)
                    )
                )
            )
        );
        require(address(treasury) == next, "treasury address");
        pool.setDepositor(address(treasury), true);
        pool.setDepositCap(5_000 * U);

        // the treasury's identity and an agent, on the real registry
        address deployer = makeAddr("bas-credit-fork-deployer"); // makeAddr("deployer") carries EIP-7702 code on mainnet
        vm.prank(deployer);
        rootId = registry.register();
        vm.prank(deployer);
        registry.safeTransferFrom(deployer, address(treasury), rootId);
        treasury.adopt(rootId);
        treasury.setInviter(vm.addr(inviterPk), true);
        treasury.setKeeper(keeper);
        usdc.transfer(address(treasury), 2_000 * U);
        treasury.sweep();

        vm.prank(alice);
        agentId = registry.register();
        deal(USDC_MAINNET, alice, 100 * U);
    }

    function _now() internal view returns (uint256) {
        return vm.getBlockTimestamp();
    }

    function test_CT24_suggestedGasLimitsAreEnough() public {
        // firstLine under 600k
        uint64 expiry = uint64(_now() + 15 minutes);
        (uint8 v, bytes32 rr, bytes32 s) =
            vm.sign(inviterPk, treasury.inviteDigest(agentId, alice, 5 * U, false, expiry));
        bytes memory inv = abi.encodePacked(rr, s, v);
        CreditPool.Consent memory c = CreditPool.Consent({
            agentId: agentId,
            sponsorId: rootId,
            owner: alice,
            maxPremiumBps: 0,
            nonce: pool.nonces(agentId),
            deadline: _now() + 1 hours
        });
        (v, rr, s) = vm.sign(alicePk, pool.consentDigest(c));
        treasury.firstLine{gas: 600_000}(agentId, 5 * U, false, expiry, inv, c, abi.encodePacked(rr, s, v));
        console.log("firstLine gas", vm.lastCallGas().gasTotalUsed);

        // borrow under 700k (the pool needs ~317k left before the hook and again before the notification)
        (uint256 fee,,,) = pool.quoteFee(agentId, 5 * U, 8 days);
        // find the smallest gas limit that borrows (the pool keeps ~317k in reserve for its hook calls, so the limit
        // must exceed what the call consumes), on a snapshot so the state stays as before
        uint256 snap = vm.snapshotState();
        uint256 lo = 300_000;
        uint256 hi = 2_000_000;
        while (hi - lo > 1_000) {
            uint256 mid = (lo + hi) / 2;
            vm.prank(alice);
            try pool.borrow{gas: mid}(agentId, 5 * U, 8 days, alice, fee) {
                hi = mid;
            } catch {
                lo = mid;
            }
            vm.revertToState(snap);
        }
        console.log("borrow minimum gas limit", hi);
        vm.prank(alice);
        uint256 loanId = pool.borrow{gas: 1_000_000}(agentId, 5 * U, 8 days, alice, fee);
        console.log("borrow gas used", vm.lastCallGas().gasTotalUsed);
        assertLt(hi, 1_000_000, "the suggested 1,000,000 limit is enough");

        // repay
        vm.warp(_now() + 7 days);
        vm.startPrank(alice);
        usdc.approve(address(pool), 5 * U + fee);
        pool.repay{gas: 300_000}(loanId, agentId, 5 * U + fee);
        vm.stopPrank();
        console.log("repay gas", vm.lastCallGas().gasTotalUsed);

        // markDefault under 800k
        vm.prank(alice);
        uint256 bad = pool.borrow{gas: 1_000_000}(agentId, 5 * U, 1 days, alice, type(uint256).max);
        vm.warp(pool.getLoan(bad).defaultableAt + 1);
        pool.markDefault{gas: 800_000}(bad);
        console.log("markDefault gas", vm.lastCallGas().gasTotalUsed);
        assertTrue(pool.getAgent(agentId).defaulted);
    }
}
