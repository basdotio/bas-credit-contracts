// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond, ITreasuryRoot} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {PoolLib} from "../src/libraries/PoolLib.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {MockU} from "../src/mocks/MockU.sol";
import {MockIdentityRegistry} from "../src/mocks/MockIdentityRegistry.sol";
import {Config} from "./Config.sol";

/// @notice Steps 1 to 13 of spec §4.6: deploys and configures the system, stakes the minimum, and starts the
///         hand-over to the timelock. The order of the whole procedure is
///         deploy and configure -> hand-over completed -> verify -> fund (security design V-1):
///         the deployer key never owns more than the 100 U it staked itself. The hand-over is completed with
///         script/Handover.s.sol, checked with script/Verify.s.sol, and only then is the rest of the stake sent.
///
/// The profile is this chain's: 56 mainnet, 97 testnet, anything else local (V-5).
///
/// Environment of `run()`:
///   PROFILE         must name this chain's profile: mainnet | testnet | local (default local)
///   SAFE            the Safe (guardian, fee sink, bond beneficiary, timelock proposer and executor)
///   INVITER         the invite key's address
///   KEEPER          the keeper key's address
///   ROOT_ID         mainnet, testnet: the treasury's identity, already held by the address `predict()` prints
///   COMMIT          mainnet, testnet: the source commit being deployed, `git rev-parse HEAD` on a clean tree
///   ASSET           testnet: the asset (required). Mainnet is USDC, fixed. Local deploys MockU when unset
///   REGISTRY        testnet, local: another ERC-8004 registry. Mainnet is fixed. Local deploys a mock when unset
///   FUND            whole units staked by the deployer (default 100). Mainnet and testnet accept only 100
///   TRANSFER_OWNERSHIP   local only: true to start the hand-over. Mainnet and testnet always start it
///   ZERO_DELAY_HANDOVER  mainnet only: true deploys the timelock with delay 0; the hand-over then has to be the
///                        batch that also sets the delay to 48 hours (spec §4.6, script/Handover.s.sol)
///
/// Other entry points (`--sig`):
///   predict()   prints the treasury proxy's future address. Needs DEPLOYER and `--sender`; no `--broadcast`
///   record()    after the broadcast: checks the draft against the chain and writes `deployments/<chainid>.json`
///
/// A dry run writes nothing. A broadcast writes `deployments/<chainid>.draft.json`, which `record()` turns into the
/// record once every address in it has code on chain. An existing record of chain 56 or 97 is never replaced.
contract Deploy is Config {
    struct Inputs {
        string profile;
        address safe;
        address inviter;
        address keeper;
        address asset;
        address registry;
        uint256 rootId;
        uint256 fundUnits;
        bool transferOwnership;
        bool zeroDelayHandover;
        string commit;
    }

    function run() external returns (Deployed memory) {
        return deploy(inputs());
    }

    function inputs() public view returns (Inputs memory in_) {
        in_.profile = vm.envOr("PROFILE", string("local"));
        in_.safe = vm.envAddress("SAFE");
        in_.inviter = vm.envAddress("INVITER");
        in_.keeper = vm.envAddress("KEEPER");
        in_.asset = vm.envOr("ASSET", address(0));
        in_.registry = vm.envOr("REGISTRY", address(0));
        in_.rootId = vm.envOr("ROOT_ID", uint256(0));
        in_.fundUnits = vm.envOr("FUND", MIN_STAKE_UNITS);
        in_.transferOwnership = vm.envOr("TRANSFER_OWNERSHIP", _profileOf(block.chainid) != Profile.Local);
        in_.zeroDelayHandover = vm.envOr("ZERO_DELAY_HANDOVER", false);
        in_.commit = vm.envOr("COMMIT", string(""));
    }

    /// @notice The same with the inputs as an argument (tests: the process environment is shared between them).
    function deploy(Inputs memory in_) public returns (Deployed memory d) {
        Profile profile = _profile(in_.profile);
        bool local = profile == Profile.Local;
        require(local || !vm.exists(_recordPath()), string.concat("Deploy: ", _recordPath(), " already exists"));
        d.startBlock = block.number;

        vm.startBroadcast();
        // The broadcaster, not msg.sender: they differ when deploy() is called by another contract (a test).
        (, d.deployer,) = vm.readCallers();
        _checkInputs(profile, in_, d.deployer);
        address expected = _predictTreasury(profile, d.deployer, in_.asset, in_.registry);
        (d.asset, d.registry) = _assetAndRegistry(profile, in_);
        if (!local) {
            require(
                IERC8004Identity(d.registry).ownerOf(in_.rootId) == expected,
                "Deploy: ROOT_ID is not held by the treasury's future address; see predict()"
            );
        }

        d.timelock = _deployTimelock(profile, in_); // 1
        CreditPool pool = _deployPool(profile, d, in_.safe); // 2
        if (local) MockU(d.asset).mint(d.deployer, (in_.fundUnits + 1) * UNIT);
        _seed(pool); // 3
        TreasurySponsor treasury = _deployTreasury(profile, d, in_.safe); // 4-6
        require(d.treasury == expected, "Deploy: the treasury is not where predict() puts it");
        d.lens = address(new CreditLens(pool)); // 7
        pool.setDepositor(d.treasury, true); // 8
        pool.setDepositCap(DEPOSIT_CAP_UNITS * UNIT);
        // 9. the treasury's own identity: registered beforehand and transferred to the treasury's future address
        d.rootId = local ? MockIdentityRegistry(d.registry).register(d.treasury) : in_.rootId;
        treasury.adopt(d.rootId);
        treasury.setInviter(in_.inviter, true); // 10
        treasury.setKeeper(in_.keeper);
        _checkConfiguration(profile, in_, d);
        // 11. the minimum stake only; the rest goes in after the hand-over and the verification (step 15)
        require(IERC20(d.asset).transfer(d.treasury, in_.fundUnits * UNIT), "Deploy: transfer to the treasury");
        treasury.sweep();
        _checkRoot(d, in_.fundUnits * UNIT); // 12
        if (in_.transferOwnership) _startHandover(pool, treasury, d.timelock); // 13
        vm.stopBroadcast();

        d.poolLib = address(PoolLib);
        require(_contains(d.poolImpl.code, d.poolLib), "Deploy: the pool implementation does not link PoolLib");
        // Not on a dry run. A broadcast simulates first, so this is a draft: record() checks it against the chain.
        if (!vm.isContext(VmSafe.ForgeContext.ScriptDryRun)) _write(d, in_.commit, _draftPath(), false);
        _print(d, in_.fundUnits * UNIT, in_.transferOwnership);
    }

    // ------------------------------------------------------------------
    // predict() and record()
    // ------------------------------------------------------------------

    /// @notice Where the treasury proxy will be if DEPLOYER runs `run()` next, with no transaction of its own in
    ///         between. Transfer the root identity there, then deploy. Run it without `--broadcast`: forge counts
    ///         PoolLib's deployment as the deployer's first transaction, here as in `run()`, and would send it.
    function predict() external returns (address) {
        (, address sender,) = vm.readCallers();
        require(sender == vm.envAddress("DEPLOYER"), "Deploy: run predict() with --sender <DEPLOYER>");
        return predictFor(
            vm.envOr("PROFILE", string("local")), vm.envOr("ASSET", address(0)), vm.envOr("REGISTRY", address(0))
        );
    }

    function predictFor(string memory profileName, address asset, address registry) public returns (address treasury) {
        (, address deployer,) = vm.readCallers();
        treasury = _predictTreasury(_profile(profileName), deployer, asset, registry);
        console.log("deployer                    ", deployer);
        // forge has already deployed PoolLib from the deployer in this simulation, unless PoolLib is on chain
        console.log("deployer nonce incl. PoolLib", vm.getNonce(deployer));
        console.log("  (one above `cast nonce` while forge still has to deploy PoolLib; run() sends that first)");
        console.log("treasury proxy (predicted)  ", treasury);
        console.log("Transfer the root identity to the predicted address, then run the deployment.");
        console.log("Any other transaction from the deployer in between moves the address: predict again.");
    }

    /// @notice After the broadcast has been mined: checks the draft against the chain and writes the record, with
    ///         the code hash of every contract (V-11, V-13).
    function record() external returns (Deployed memory d) {
        string memory draft = _draftPath();
        string memory path = _recordPath();
        bool local = _profileOf(block.chainid) == Profile.Local;
        require(vm.exists(draft), string.concat("Deploy: no draft at ", draft, "; a broadcast run writes it"));
        require(local || !vm.exists(path), string.concat("Deploy: ", path, " already exists"));
        d = _readRecord(draft);
        _checkOnChain(d, local);
        _write(d, vm.parseJsonString(vm.readFile(draft), ".commit"), path, true);
        vm.removeFile(draft);
        console.log("written", path);
    }

    // ------------------------------------------------------------------
    // Steps
    // ------------------------------------------------------------------

    function _checkInputs(Profile profile, Inputs memory in_, address deployer) internal view {
        require(in_.safe != address(0), "Deploy: SAFE is zero");
        if (profile == Profile.Local) return;
        require(in_.safe.code.length > 0, "Deploy: SAFE has no code on this chain");
        require(!_isDelegatedAccount(in_.safe), "Deploy: SAFE is an EIP-7702 delegated account, not a contract");
        require(in_.safe != deployer, "Deploy: SAFE is the deployer");
        require(in_.inviter != address(0) && in_.keeper != address(0), "Deploy: INVITER or KEEPER is zero");
        require(in_.inviter != in_.keeper, "Deploy: INVITER and KEEPER are the same key");
        require(in_.inviter != deployer, "Deploy: INVITER is the deployer");
        require(in_.keeper != deployer, "Deploy: KEEPER is the deployer");
        require(in_.transferOwnership, "Deploy: the hand-over is mandatory on this chain; unset TRANSFER_OWNERSHIP");
        require(
            in_.fundUnits == MIN_STAKE_UNITS,
            "Deploy: FUND must be 100 on this chain; the rest is sent after the hand-over and the verification"
        );
        require(_isCommit(in_.commit), "Deploy: COMMIT must be the 40-hex source commit (git rev-parse HEAD)");
    }

    function _assetAndRegistry(Profile profile, Inputs memory in_) internal returns (address asset, address registry) {
        if (profile == Profile.Mainnet) {
            require(in_.asset == address(0) || in_.asset == USDC_MAINNET, "Deploy: the asset on chain 56 is USDC");
            require(
                in_.registry == address(0) || in_.registry == REGISTRY_MAINNET, "Deploy: the registry on chain 56 is fixed"
            );
            (asset, registry) = (USDC_MAINNET, REGISTRY_MAINNET);
        } else if (profile == Profile.Testnet) {
            require(in_.asset != address(0), "Deploy: ASSET is required on chain 97");
            (asset, registry) = (in_.asset, in_.registry == address(0) ? REGISTRY_TESTNET : in_.registry);
        } else {
            asset = in_.asset == address(0) ? address(new MockU()) : in_.asset;
            registry = in_.registry == address(0) ? address(new MockIdentityRegistry()) : in_.registry;
        }
        require(asset.code.length > 0, "Deploy: no code at the asset");
        require(registry.code.length > 0, "Deploy: no code at the registry");
        require(IERC20Metadata(asset).decimals() == 18, "Deploy: asset decimals");
        if (profile == Profile.Mainnet) {
            require(_same(IERC20Metadata(asset).name(), USDC_NAME), "Deploy: asset name");
            require(_same(IERC20Metadata(asset).symbol(), USDC_SYMBOL), "Deploy: asset symbol");
        }
    }

    /// @dev 1. Safe proposes, executes and cancels; nobody administers the timelock but itself.
    function _deployTimelock(Profile profile, Inputs memory in_) internal returns (address timelock) {
        address[] memory roles = new address[](1);
        roles[0] = in_.safe;
        uint256 delay = profile == Profile.Mainnet && in_.zeroDelayHandover ? 0 : _timelockDelay(profile);
        timelock = address(new TimelockController(delay, roles, roles, address(0)));
        require(TimelockController(payable(timelock)).getMinDelay() == delay, "Deploy: timelock delay");
    }

    /// @dev 2. The proxy admin belongs to the timelock; the deployer is the owner until the hand-over.
    function _deployPool(Profile profile, Deployed memory d, address safe) internal returns (CreditPool) {
        d.poolImpl = address(new CreditPool());
        bytes memory init = abi.encodeCall(
            CreditPool.initialize,
            (IERC20(d.asset), IERC8004Identity(d.registry), d.deployer, safe, _poolParams(profile))
        );
        d.pool = address(new TransparentUpgradeableProxy(d.poolImpl, d.timelock, init));
        return CreditPool(d.pool);
    }

    /// @dev 3. One unit of dead shares. `seed()` is open to anyone, once: if someone already paid for it, go on (V-7).
    function _seed(CreditPool pool) internal {
        if (!pool.seeded()) {
            pool.asset().approve(address(pool), UNIT);
            pool.seed();
        }
        require(pool.seeded() && pool.shares(pool.DEAD()) == UNIT, "Deploy: seed");
    }

    /// @dev 4-6. Treasury implementation, the bond naming the treasury proxy's future address, the treasury proxy.
    function _deployTreasury(Profile profile, Deployed memory d, address safe) internal returns (TreasurySponsor) {
        d.treasuryImpl = address(new TreasurySponsor());
        address predicted = vm.computeCreateAddress(d.deployer, vm.getNonce(d.deployer) + 1);
        d.bond = address(
            new InviteBond(
                CreditPool(d.pool),
                IERC8004Identity(d.registry),
                ITreasuryRoot(predicted),
                safe,
                BOND_UNITS * UNIT,
                _bondUnusedAfter(profile)
            )
        );
        (uint256 epochCap, uint256 trustCap, uint256 raiseCap) = _caps();
        bytes memory init = abi.encodeCall(
            TreasurySponsor.initialize,
            (
                CreditPool(d.pool),
                d.deployer,
                safe,
                safe,
                InviteBond(d.bond),
                _treasuryRules(profile),
                epochCap,
                trustCap,
                raiseCap
            )
        );
        d.treasury = address(new TransparentUpgradeableProxy(d.treasuryImpl, d.timelock, init));
        require(d.treasury == predicted, "Deploy: treasury address");
        return TreasurySponsor(d.treasury);
    }

    /// @dev 10. Reads everything back and compares it with the profile's values, field for field.
    function _checkConfiguration(Profile profile, Inputs memory in_, Deployed memory d) internal view {
        CreditPool pool = CreditPool(d.pool);
        TreasurySponsor treasury = TreasurySponsor(d.treasury);
        require(_hash(abi.encode(pool.getParams())) == _hash(abi.encode(_poolParams(profile))), "Deploy: pool params");
        require(pool.depositCap() == DEPOSIT_CAP_UNITS * UNIT && !pool.openDeposits(), "Deploy: deposit cap");
        require(pool.depositor(d.treasury) && !pool.depositor(d.deployer), "Deploy: allowlist");
        require(pool.guardian() == in_.safe && treasury.guardian() == in_.safe, "Deploy: guardian");
        TreasurySponsor.Rules memory rules = treasury.rules();
        require(_hash(abi.encode(rules)) == _hash(abi.encode(_treasuryRules(profile))), "Deploy: rules");
        require(rules.reserveBps == 0, "Deploy: reserveBps");
        (uint256 epochCap, uint256 trustCap, uint256 raiseCap) = _caps();
        require(treasury.epochCap() == epochCap, "Deploy: epochCap");
        require(treasury.trustCap() == trustCap, "Deploy: trustCap");
        require(treasury.raiseCap() == raiseCap, "Deploy: raiseCap");
        require(treasury.inviters(in_.inviter) && treasury.keeper() == in_.keeper, "Deploy: keys");
        require(InviteBond(d.bond).unusedAfter() == _bondUnusedAfter(profile), "Deploy: bond window");
    }

    /// @dev 12. The root is enrolled behind what the deployer staked (see `_backingIs` for a stranger's dust), and the
    ///      timelock owns both ProxyAdmins.
    function _checkRoot(Deployed memory d, uint256 staked) internal view {
        CreditPool pool = CreditPool(d.pool);
        require(pool.getAgent(d.rootId).isRoot, "Deploy: root");
        require(pool.hook(d.rootId) == d.treasury, "Deploy: hook");
        require(_backingIs(pool.freeBacking(d.rootId), staked), "Deploy: backing");
        d.poolProxyAdmin = _proxyAdmin(d.pool);
        d.treasuryProxyAdmin = _proxyAdmin(d.treasury);
        require(Ownable(d.poolProxyAdmin).owner() == d.timelock, "Deploy: pool ProxyAdmin owner");
        require(Ownable(d.treasuryProxyAdmin).owner() == d.timelock, "Deploy: treasury ProxyAdmin owner");
    }

    /// @dev 13. Starts the hand-over. It takes effect when the timelock calls acceptOwnership on both.
    function _startHandover(CreditPool pool, TreasurySponsor treasury, address timelock) internal {
        pool.transferOwnership(timelock);
        treasury.transferOwnership(timelock);
        require(pool.pendingOwner() == timelock, "Deploy: pool pendingOwner");
        require(treasury.pendingOwner() == timelock, "Deploy: treasury pendingOwner");
    }

    // ------------------------------------------------------------------
    // Prediction
    // ------------------------------------------------------------------

    /// @dev The deployer's transactions before the treasury proxy: [MockU] [mock registry] timelock, pool
    ///      implementation, pool proxy, [mint] approve, seed, treasury implementation, bond. `deploy()` requires
    ///      that the proxy lands where this says, so the count cannot drift from the steps above.
    function _predictTreasury(Profile profile, address deployer, address asset, address registry)
        internal
        view
        returns (address)
    {
        uint256 before = 7;
        if (profile == Profile.Local) {
            before += 1; // mint
            if (asset == address(0)) before += 1;
            if (registry == address(0)) before += 1;
        }
        return vm.computeCreateAddress(deployer, vm.getNonce(deployer) + before);
    }

    // ------------------------------------------------------------------
    // Record
    // ------------------------------------------------------------------

    function _draftPath() internal view returns (string memory) {
        return string.concat(_dir(), "/", vm.toString(block.chainid), ".draft.json");
    }

    /// @dev Every contract of the draft is on chain and wired as deployed; the last transactions have been mined.
    function _checkOnChain(Deployed memory d, bool local) internal view {
        _requireCode(d.timelock, "timelock");
        _requireCode(d.poolLib, "poolLib");
        _requireCode(d.poolImpl, "poolImpl");
        _requireCode(d.pool, "pool");
        _requireCode(d.treasuryImpl, "treasuryImpl");
        _requireCode(d.treasury, "treasury");
        _requireCode(d.bond, "bond");
        _requireCode(d.lens, "lens");
        _requireCode(d.poolProxyAdmin, "poolProxyAdmin");
        _requireCode(d.treasuryProxyAdmin, "treasuryProxyAdmin");
        require(_implementation(d.pool) == d.poolImpl && _proxyAdmin(d.pool) == d.poolProxyAdmin, "Deploy: pool proxy");
        require(
            _implementation(d.treasury) == d.treasuryImpl && _proxyAdmin(d.treasury) == d.treasuryProxyAdmin,
            "Deploy: treasury proxy"
        );
        require(_contains(d.poolImpl.code, d.poolLib), "Deploy: the pool implementation does not link poolLib");
        TreasurySponsor treasury = TreasurySponsor(d.treasury);
        require(address(treasury.pool()) == d.pool && address(treasury.bond()) == d.bond, "Deploy: treasury wiring");
        require(address(CreditLens(d.lens).pool()) == d.pool, "Deploy: lens wiring");
        require(treasury.agentId() == d.rootId && CreditPool(d.pool).getAgent(d.rootId).isRoot, "Deploy: root");
        if (!local) {
            // the last two transactions of the broadcast
            require(_headedTo(d.pool, d.timelock), "Deploy: the pool's hand-over has not been started");
            require(_headedTo(d.treasury, d.timelock), "Deploy: the treasury's hand-over has not been started");
        }
    }

    function _headedTo(address ownable, address timelock) internal view returns (bool) {
        return CreditPool(ownable).pendingOwner() == timelock || CreditPool(ownable).owner() == timelock;
    }

    function _requireCode(address a, string memory name) internal view {
        require(a.code.length > 0, string.concat("Deploy: no code on chain at ", name, " ", vm.toString(a)));
    }

    function _write(Deployed memory d, string memory commit, string memory path, bool final_) internal {
        string memory k = final_ ? "record" : "draft";
        vm.serializeUint(k, "chainId", block.chainid);
        vm.serializeString(k, "commit", commit);
        vm.serializeAddress(k, "deployer", d.deployer);
        vm.serializeAddress(k, "asset", d.asset);
        vm.serializeAddress(k, "registry", d.registry);
        vm.serializeAddress(k, "timelock", d.timelock);
        vm.serializeAddress(k, "pool", d.pool);
        vm.serializeAddress(k, "poolImpl", d.poolImpl);
        vm.serializeAddress(k, "poolLib", d.poolLib);
        vm.serializeAddress(k, "treasury", d.treasury);
        vm.serializeAddress(k, "treasuryImpl", d.treasuryImpl);
        vm.serializeAddress(k, "bond", d.bond);
        vm.serializeAddress(k, "lens", d.lens);
        vm.serializeAddress(k, "poolProxyAdmin", d.poolProxyAdmin);
        vm.serializeAddress(k, "treasuryProxyAdmin", d.treasuryProxyAdmin);
        vm.serializeUint(k, "rootId", d.rootId);
        if (final_) vm.serializeString(k, "codehash", _codehashes(d));
        string memory json = vm.serializeUint(k, "startBlock", d.startBlock);
        vm.createDir(_dir(), true); // a fresh checkout may have none
        vm.writeJson(json, path);
    }

    function _codehashes(Deployed memory d) internal returns (string memory) {
        string memory k = "codehash";
        vm.serializeBytes32(k, "timelock", d.timelock.codehash);
        vm.serializeBytes32(k, "pool", d.pool.codehash);
        vm.serializeBytes32(k, "poolImpl", d.poolImpl.codehash);
        vm.serializeBytes32(k, "poolLib", d.poolLib.codehash);
        vm.serializeBytes32(k, "poolProxyAdmin", d.poolProxyAdmin.codehash);
        vm.serializeBytes32(k, "treasury", d.treasury.codehash);
        vm.serializeBytes32(k, "treasuryImpl", d.treasuryImpl.codehash);
        vm.serializeBytes32(k, "treasuryProxyAdmin", d.treasuryProxyAdmin.codehash);
        vm.serializeBytes32(k, "bond", d.bond.codehash);
        return vm.serializeBytes32(k, "lens", d.lens.codehash);
    }

    function _print(Deployed memory d, uint256 staked, bool handoverStarted) internal view {
        console.log("chain", block.chainid, _profileName(_profileOf(block.chainid)));
        console.log("  deployer   ", d.deployer);
        console.log("  timelock   ", d.timelock);
        console.log("  pool       ", d.pool);
        console.log("  treasury   ", d.treasury);
        console.log("  bond       ", d.bond);
        console.log("  lens       ", d.lens);
        console.log("  PoolLib    ", d.poolLib);
        console.log("  root id    ", d.rootId);
        console.log("Staked by the deployer:", staked / UNIT, "units. Send no more yet.");
        uint256 backing = CreditPool(d.pool).freeBacking(d.rootId);
        if (backing != staked) {
            console.log("  The root's backing is higher than that, by (wei):", backing - staked);
            console.log("  Somebody else sent it to the treasury's address; less than one unit is let through.");
        }
        if (!handoverStarted) {
            console.log("The hand-over was NOT started: the deployer still owns the pool and the treasury.");
            return;
        }
        console.log("Next, once every transaction is mined:");
        console.log("  1. forge script script/Deploy.s.sol --sig 'record()'    writes the deployment record");
        console.log("  2. forge script script/Handover.s.sol                   the Safe's timelock calls");
        console.log("  3. forge script script/Verify.s.sol                     must pass before any funding");
    }

    // ------------------------------------------------------------------
    // Small helpers
    // ------------------------------------------------------------------

    function _hash(bytes memory data) internal pure returns (bytes32) {
        return keccak256(data);
    }

    function _same(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    function _isCommit(string memory commit) internal pure returns (bool) {
        bytes memory b = bytes(commit);
        if (b.length != 40) return false;
        for (uint256 i = 0; i < 40; i++) {
            bool digit = b[i] >= "0" && b[i] <= "9";
            bool letter = b[i] >= "a" && b[i] <= "f";
            if (!digit && !letter) return false;
        }
        return true;
    }
}
