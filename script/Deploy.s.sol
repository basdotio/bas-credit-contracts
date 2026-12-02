// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {MockU} from "../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";

/// @notice Deploys the system in the order of spec §4.6.
///
/// Environment:
///   PROFILE         mainnet | testnet | local   (parameters: spec §4.5 for mainnet, §12.3 for testnet and local)
///   SAFE            the Safe (guardian, fee sink, bond beneficiary, timelock proposer and executor)
///   INVITER         the invite key's address
///   KEEPER          the keeper key's address
///   ASSET           $U (mainnet, testnet with a real token); local deploys MockU when unset
///   REGISTRY        the ERC-8004 identity registry; local deploys a mock when unset
///   FUND            amount to stake behind the treasury, in whole units (default 2000)
///   TRANSFER_OWNERSHIP  true to start the hand-over to the timelock (step 13); acceptance is a timelock call
///
/// The broadcaster is the deployer key and stays the temporary owner of the pool and the treasury until step 13.
contract Deploy is Script {
    address internal constant U_MAINNET = 0xcE24439F2D9C6a2289F741120FE202248B666666;
    address internal constant REGISTRY_MAINNET = 0x8004A169FB4a3325136EB29fA0ceB6D2e539a432;
    address internal constant REGISTRY_TESTNET = 0x8004A818BFB912233c491871b3d84c89A494BD9e;

    struct Deployed {
        address asset;
        address registry;
        address timelock;
        address pool;
        address poolImpl;
        address treasury;
        address treasuryImpl;
        address bond;
        address lens;
        address poolProxyAdmin; // created by each proxy, owned by the timelock; the backend watches both (spec §9.2)
        address treasuryProxyAdmin;
        uint256 rootId;
        uint256 startBlock;
    }

    function run() external returns (Deployed memory d) {
        string memory profile = vm.envOr("PROFILE", string("local"));
        bool mainnet = keccak256(bytes(profile)) == keccak256("mainnet");
        bool local = keccak256(bytes(profile)) == keccak256("local");
        address safe = vm.envAddress("SAFE");
        address inviter = vm.envAddress("INVITER");
        address keeper = vm.envAddress("KEEPER");
        uint256 fundUnits = vm.envOr("FUND", uint256(2000));
        d.startBlock = block.number;

        vm.startBroadcast();
        // The broadcaster, not msg.sender: they differ when run() is called by another contract (a test).
        (, address deployer,) = vm.readCallers();

        // assets and registry
        d.asset = vm.envOr("ASSET", local ? address(0) : (mainnet ? U_MAINNET : address(0)));
        if (d.asset == address(0)) d.asset = address(new MockU());
        d.registry = vm.envOr("REGISTRY", local ? address(0) : (mainnet ? REGISTRY_MAINNET : REGISTRY_TESTNET));
        if (d.registry == address(0)) d.registry = address(new MockIdentityRegistry());
        if (mainnet) {
            require(d.asset == U_MAINNET, "mainnet asset");
            require(d.registry == REGISTRY_MAINNET, "mainnet registry");
            require(keccak256(bytes(IERC20Metadata(d.asset).name())) == keccak256("United Stables"), "asset name");
        }
        require(IERC20Metadata(d.asset).decimals() == 18, "asset decimals");
        uint256 unit = 1e18;

        // 1. timelock: Safe proposes and executes, no admin
        address[] memory roles = new address[](1);
        roles[0] = safe;
        d.timelock = address(new TimelockController(mainnet ? 48 hours : 0, roles, roles, address(0)));

        // 2. pool; the proxy admin belongs to the timelock
        d.poolImpl = address(new CreditPool());
        d.pool = address(
            new TransparentUpgradeableProxy(
                d.poolImpl,
                d.timelock,
                abi.encodeCall(
                    CreditPool.initialize,
                    (IERC20(d.asset), IERC8004Identity(d.registry), deployer, safe, _poolParams(mainnet, unit))
                )
            )
        );
        CreditPool pool = CreditPool(d.pool);

        // 3. seed (1 unit of dead shares)
        if (local) MockU(d.asset).mint(deployer, (fundUnits + 1) * unit);
        IERC20(d.asset).approve(d.pool, unit);
        pool.seed();

        // 4-6. treasury implementation, bond naming the treasury proxy, treasury proxy
        d.treasuryImpl = address(new TreasurySponsor());
        address predicted = vm.computeCreateAddress(deployer, vm.getNonce(deployer) + 1);
        d.bond = address(
            new InviteBond(pool, IERC8004Identity(d.registry), ITreasuryRoot(predicted), safe, 5 * unit, mainnet ? 4 days : 1 hours)
        );
        (TreasurySponsor.Rules memory rules, uint256 epochCap, uint256 trustCap, uint256 raiseCap) =
            _treasuryRules(mainnet, unit);
        d.treasury = address(
            new TransparentUpgradeableProxy(
                d.treasuryImpl,
                d.timelock,
                abi.encodeCall(
                    TreasurySponsor.initialize,
                    (pool, deployer, safe, safe, InviteBond(d.bond), rules, epochCap, trustCap, raiseCap)
                )
            )
        );
        require(d.treasury == predicted, "treasury address");
        TreasurySponsor treasury = TreasurySponsor(d.treasury);

        // 7. lens
        d.lens = address(new CreditLens(pool));

        // 8. allowlist and cap
        pool.setDepositor(d.treasury, true);
        pool.setDepositCap(5_000 * unit);

        // 9. the treasury's own identity
        if (local) {
            d.rootId = MockIdentityRegistry(d.registry).register(d.treasury);
        } else {
            d.rootId = vm.envUint("ROOT_ID"); // registered beforehand and transferred to the treasury proxy
        }
        treasury.adopt(d.rootId);

        // 10. keys; read back rules and caps
        treasury.setInviter(inviter, true);
        treasury.setKeeper(keeper);
        TreasurySponsor.Rules memory back = treasury.rules();
        require(back.firstLine == rules.firstLine && back.secondLine == rules.secondLine, "rules");
        require(back.reserveBps == 0, "reserveBps");
        require(treasury.epochCap() == epochCap && treasury.trustCap() == trustCap, "caps");

        // 11. fund and sweep
        IERC20(d.asset).transfer(d.treasury, fundUnits * unit);
        treasury.sweep();

        // 12. checks
        require(pool.getAgent(d.rootId).isRoot, "root");
        require(pool.hook(d.rootId) == d.treasury, "hook");
        require(pool.freeBacking(d.rootId) == fundUnits * unit, "backing");
        d.poolProxyAdmin = _proxyAdmin(d.pool);
        d.treasuryProxyAdmin = _proxyAdmin(d.treasury);
        require(Ownable(d.poolProxyAdmin).owner() == d.timelock, "pool ProxyAdmin owner");
        require(Ownable(d.treasuryProxyAdmin).owner() == d.timelock, "treasury ProxyAdmin owner");

        // 13. start the hand-over; the timelock must call acceptOwnership on both
        if (vm.envOr("TRANSFER_OWNERSHIP", false)) {
            pool.transferOwnership(d.timelock);
            treasury.transferOwnership(d.timelock);
        }
        vm.stopBroadcast();

        _write(d);
    }

    function _poolParams(bool mainnet, uint256 unit) internal pure returns (CreditPool.Params memory p) {
        p = CreditPool.Params({
            minLoan: 5 * unit,
            maxLoan: 25 * unit,
            minTerm: mainnet ? 1 days : 1 hours,
            maxTerm: 30 days,
            grace: 3 days, // MIN_GRACE is 1 day; testnet uses 1 day
            minScoreTerm: mainnet ? 7 days : 20 minutes,
            feeBps: 100,
            sponsorFeeBps: 2500,
            protocolFeeBps: 2500,
            minStake: 100 * unit,
            maxUtilizationBps: 10_000,
            keeperBounty: 0
        });
        if (!mainnet) p.grace = 1 days;
    }

    function _treasuryRules(bool mainnet, uint256 unit)
        internal
        pure
        returns (TreasurySponsor.Rules memory r, uint256 epochCap, uint256 trustCap, uint256 raiseCap)
    {
        r = TreasurySponsor.Rules({
            reserveBps: 0,
            firstLine: 5 * unit,
            secondLine: 25 * unit,
            epochLength: 7 days,
            minSeasoning: mainnet ? 14 days : 1 hours,
            minQualified: 3,
            minScore: mainnet ? 100 : 50,
            idleAfter: mainnet ? 30 days : 2 hours
        });
        (epochCap, trustCap, raiseCap) = (200 * unit, 100 * unit, 100 * unit);
    }

    /// @dev OZ 5 proxies create their own ProxyAdmin and keep it in the ERC-1967 admin slot.
    function _proxyAdmin(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967Utils.ADMIN_SLOT))));
    }

    function _write(Deployed memory d) internal {
        string memory k = "deployment";
        vm.serializeAddress(k, "asset", d.asset);
        vm.serializeAddress(k, "registry", d.registry);
        vm.serializeAddress(k, "timelock", d.timelock);
        vm.serializeAddress(k, "pool", d.pool);
        vm.serializeAddress(k, "poolImpl", d.poolImpl);
        vm.serializeAddress(k, "treasury", d.treasury);
        vm.serializeAddress(k, "treasuryImpl", d.treasuryImpl);
        vm.serializeAddress(k, "bond", d.bond);
        vm.serializeAddress(k, "lens", d.lens);
        vm.serializeAddress(k, "poolProxyAdmin", d.poolProxyAdmin);
        vm.serializeAddress(k, "treasuryProxyAdmin", d.treasuryProxyAdmin);
        vm.serializeUint(k, "rootId", d.rootId);
        string memory json = vm.serializeUint(k, "startBlock", d.startBlock);
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        vm.createDir("deployments", true); // a fresh checkout has none: the records in it are not tracked
        vm.writeJson(json, path);
        console.log("written", path);
    }
}
