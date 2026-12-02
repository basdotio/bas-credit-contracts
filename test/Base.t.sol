// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {MockU} from "../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";

/// @notice Deploys the whole system in the order of spec §4.6 with the mainnet parameters of §4.5.
/// @dev Tests compile in the pool's via-IR job, where `block.timestamp` can be cached across `vm.warp` inside one
///      function; always read time with `vm.getBlockTimestamp()`.
abstract contract Base is Test {
    uint256 internal constant U = 1e18;
    bytes32 internal constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    MockU internal u;
    MockIdentityRegistry internal registry;
    CreditPool internal pool;
    TreasurySponsor internal treasury;
    InviteBond internal bond;
    CreditLens internal lens;

    address internal timelock = makeAddr("timelock");
    address internal safe = makeAddr("safe");
    address internal keeper = makeAddr("keeper");
    uint256 internal inviterPk = 0xA11CE;
    address internal inviter;
    uint256 internal rootId;

    function setUp() public virtual {
        inviter = vm.addr(inviterPk);
        u = new MockU();
        registry = new MockIdentityRegistry();

        // 2. pool behind a transparent proxy; the test contract is the temporary owner
        CreditPool poolImpl = new CreditPool();
        pool = CreditPool(
            address(
                new TransparentUpgradeableProxy(
                    address(poolImpl),
                    timelock,
                    abi.encodeCall(
                        CreditPool.initialize,
                        (IERC20(address(u)), IERC8004Identity(address(registry)), address(this), safe, _poolParams())
                    )
                )
            )
        );
        // 3. seed
        u.mint(address(this), U);
        u.approve(address(pool), U);
        pool.seed();

        // 4-6. treasury implementation, bond naming the treasury proxy's future address, treasury proxy
        TreasurySponsor treasuryImpl = new TreasurySponsor();
        address treasuryProxy = vm.computeCreateAddress(address(this), vm.getNonce(address(this)) + 1);
        bond = new InviteBond(pool, IERC8004Identity(address(registry)), ITreasuryRoot(treasuryProxy), safe, 5 * U, 4 days);
        treasury = TreasurySponsor(
            address(
                new TransparentUpgradeableProxy(
                    address(treasuryImpl),
                    timelock,
                    abi.encodeCall(
                        TreasurySponsor.initialize,
                        (pool, address(this), safe, safe, bond, _rules(), 200 * U, 100 * U, 100 * U)
                    )
                )
            )
        );
        assertEq(address(treasury), treasuryProxy, "predicted treasury address");

        // 7. lens
        lens = new CreditLens(pool);

        // 8. allowlist and cap
        pool.setDepositor(address(treasury), true);
        pool.setDepositCap(5_000 * U);

        // 9. the treasury's own identity
        rootId = registry.register(address(treasury));
        treasury.adopt(rootId);

        // 10. keys
        treasury.setInviter(inviter, true);
        treasury.setKeeper(keeper);

        // 11. fund
        u.mint(address(treasury), 2_000 * U);
        treasury.sweep();
    }

    function _poolParams() internal pure returns (CreditPool.Params memory p) {
        p = CreditPool.Params({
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

    function _rules() internal pure returns (TreasurySponsor.Rules memory r) {
        r = TreasurySponsor.Rules({
            reserveBps: 0,
            firstLine: 5 * U,
            secondLine: 25 * U,
            epochLength: 7 days,
            minSeasoning: 14 days,
            minQualified: 3,
            minScore: 100,
            idleAfter: 30 days
        });
    }

    // ------------------------------------------------------------------
    // Helpers
    // ------------------------------------------------------------------

    function _newAgent(uint256 ownerPk) internal returns (uint256 id, address owner) {
        owner = vm.addr(ownerPk);
        id = registry.register(owner);
        u.mint(owner, 1_000 * U);
    }

    function _consent(uint256 id, uint256 ownerPk)
        internal
        view
        returns (CreditPool.Consent memory c, bytes memory sig)
    {
        c = CreditPool.Consent({
            agentId: id,
            sponsorId: rootId,
            owner: vm.addr(ownerPk),
            maxPremiumBps: 0,
            nonce: pool.nonces(id),
            deadline: vm.getBlockTimestamp() + 1 hours
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(ownerPk, pool.consentDigest(c));
        sig = abi.encodePacked(r, s, v);
    }

    function _invite(uint256 id, address owner, uint256 amount, bool bonded, uint64 expiry)
        internal
        view
        returns (bytes memory)
    {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(inviterPk, treasury.inviteDigest(id, owner, amount, bonded, expiry));
        return abi.encodePacked(r, s, v);
    }

    function _open(uint256 id, uint256 ownerPk, uint256 amount, bool bonded) internal {
        uint64 expiry = uint64(vm.getBlockTimestamp() + 15 minutes);
        bytes memory inv = _invite(id, vm.addr(ownerPk), amount, bonded, expiry);
        (CreditPool.Consent memory c, bytes memory sig) = _consent(id, ownerPk);
        treasury.firstLine(id, amount, bonded, expiry, inv, c, sig);
    }

    function _bond(uint256 id, address owner) internal {
        vm.startPrank(owner);
        u.approve(address(bond), 5 * U);
        bond.deposit(id);
        vm.stopPrank();
    }

    function _borrow(uint256 id, address owner, uint256 amount, uint64 term) internal returns (uint256 loanId) {
        (uint256 fee,,,) = pool.quoteFee(id, amount, term);
        vm.prank(owner);
        loanId = pool.borrow(id, amount, term, owner, fee);
    }

    function _repay(uint256 loanId, address payer) internal {
        CreditPool.Loan memory l = pool.getLoan(loanId);
        uint256 due = l.principal + l.fee;
        vm.startPrank(payer);
        u.approve(address(pool), due);
        pool.repay(loanId, l.agentId, due);
        vm.stopPrank();
    }

    function _proxyAdmin(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ADMIN_SLOT))));
    }
}
