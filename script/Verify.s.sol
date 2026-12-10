// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Script.sol";
import {Vm, VmSafe} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {CreditPool} from "../src/CreditPool.sol";
import {TreasurySponsor} from "../src/TreasurySponsor.sol";
import {InviteBond} from "../src/InviteBond.sol";
import {CreditLens} from "../src/CreditLens.sol";
import {IERC8004Identity} from "../src/interfaces/IERC8004Identity.sol";
import {Build} from "./Build.sol";

interface ISafe {
    function getThreshold() external view returns (uint256);
    function getOwners() external view returns (address[] memory);
}

/// @notice Read-only check of a deployment against the two tables of the security design §7 (V-15, spec §4.6 step
///         14). Run it after the hand-over has been completed and before any funding; it sends nothing.
///
/// The deploy script's own `require`s only hold for its local simulation: the broadcast is a dozen separate
/// transactions. This reads the chain as it is. First the state: owners and pending owners, both ProxyAdmins and
/// implementations, the timelock's delay and roles, guardians, parameters, rules, the three caps, the deposit
/// allowlist, the root, the bond and the lens. Then the code: every contract is what this checkout builds
/// (script/Build.sol), so the answers above come from our contracts and not from something that imitates them.
/// Then the events since the record's `startBlock`: the deposit allowlist, the custodians and the invite keys are
/// mappings with no view that lists them, so only the events show an address added before the hand-over.
///
/// Every line is printed; any mismatch fails the run after all of them have been checked.
///
/// Environment:
///   SAFE, INVITER, KEEPER   what was deployed with; the chain is compared with these, not with the record
///   SAFE_OWNERS             the Safe's signers, comma separated (mainnet: exactly three, threshold 2)
///   SAFE_THRESHOLD          testnet, local: the Safe's threshold (default 2)
///   BACKING                 optional: `pool.freeBacking(root)` in whole units, 100 before funding and 2000 after;
///                           less than one unit above it passes (anyone can send the treasury dust)
///   LOG_CHUNK               blocks per `eth_getLogs` request (default 5000)
///
/// Reads `deployments/<chainid>.json`. The RPC endpoint has to serve `eth_getLogs` from `startBlock`. Run it from
/// the record's `commit` (the record itself may be newer): the code is compared with this checkout's build.
contract Verify is Build {
    struct Expect {
        address safe;
        address inviter;
        address keeper;
        address[] safeOwners;
        uint256 safeThreshold;
        bool checkBacking;
        uint256 backingUnits;
        uint256 logChunk;
    }

    struct Entry {
        bytes32[] topics; // without topic 0
        bytes data;
    }

    uint256 internal constant LOG_ATTEMPTS = 8;

    function run() external {
        verify(expectations());
    }

    function expectations() public view returns (Expect memory e) {
        e.safe = vm.envAddress("SAFE");
        e.inviter = vm.envAddress("INVITER");
        e.keeper = vm.envAddress("KEEPER");
        e.safeOwners = vm.envOr("SAFE_OWNERS", ",", new address[](0));
        e.safeThreshold = vm.envOr("SAFE_THRESHOLD", uint256(2));
        e.checkBacking = vm.envExists("BACKING");
        e.backingUnits = vm.envOr("BACKING", uint256(0));
        e.logChunk = vm.envOr("LOG_CHUNK", uint256(5000));
    }

    /// @notice The same with the expectations as an argument (tests). Reverts unless every check passes.
    function verify(Expect memory e) public {
        Profile profile = _profileOf(block.chainid);
        Deployed memory d = _readRecord(_recordPath());
        console.log("verify chain", block.chainid, _profileName(profile));
        _checkRecord(d);
        _checkSafe(profile, e);
        _checkOwnership(d);
        _checkTimelock(profile, d, e.safe);
        _checkPool(profile, d, e.safe);
        _checkTreasury(profile, d, e);
        _checkBondAndLens(profile, d, e.safe);
        _checkImplementations(profile, d, e.safe);
        _checkBuild(profile, d, e.safe);
        _checkEvents(d, e);
        if (e.checkBacking) _checkBacking(CreditPool(d.pool).freeBacking(d.rootId), e.backingUnits * UNIT);
        _finish("Verify");
    }

    /// @dev Spec §4.6 steps 12 and 15, with the range of `_backingIs`.
    function _checkBacking(uint256 got, uint256 want) internal {
        bool holds = _backingIs(got, want);
        _ok(holds, "pool.freeBacking(root) is BACKING, or less than 1 unit above it");
        if (!holds) {
            console.log("        got", got);
            console.log("        want at least", want, "and less than", want + UNIT);
        } else if (got != want) {
            console.log("        above BACKING by (wei)", got - want);
        }
    }

    // ------------------------------------------------------------------
    // State (security design §7, first table)
    // ------------------------------------------------------------------

    /// @dev The record is complete and still describes the code on chain (V-11).
    function _checkRecord(Deployed memory d) internal {
        string memory json = vm.readFile(_recordPath());
        _ok(
            vm.keyExistsJson(json, ".chainId") && vm.parseJsonUint(json, ".chainId") == block.chainid,
            "record: chainId is this chain"
        );
        _ok(d.deployer != address(0), "record: names the deployer");
        _ok(d.rootId != 0, "record: rootId is not 0");
        _ok(d.poolLib != address(0) && _contains(d.poolImpl.code, d.poolLib), "record: poolLib is linked into poolImpl");
        _codehash(json, "timelock", d.timelock);
        _codehash(json, "pool", d.pool);
        _codehash(json, "poolImpl", d.poolImpl);
        _codehash(json, "poolLib", d.poolLib);
        _codehash(json, "poolProxyAdmin", d.poolProxyAdmin);
        _codehash(json, "treasury", d.treasury);
        _codehash(json, "treasuryImpl", d.treasuryImpl);
        _codehash(json, "treasuryProxyAdmin", d.treasuryProxyAdmin);
        _codehash(json, "bond", d.bond);
        _codehash(json, "lens", d.lens);
    }

    function _codehash(string memory json, string memory name, address a) internal {
        string memory key = string.concat(".codehash.", name);
        bool same = a.code.length > 0 && vm.keyExistsJson(json, key) && vm.parseJsonBytes32(json, key) == a.codehash;
        _ok(same, string.concat("record: ", name, " has code with the recorded code hash"));
    }

    function _checkSafe(Profile profile, Expect memory e) internal {
        if (profile == Profile.Local && e.safe.code.length == 0) {
            console.log("  skip  Safe: a plain address on a local chain");
            return;
        }
        _ok(e.safe.code.length > 0 && !_isDelegatedAccount(e.safe), "Safe: is a contract");
        (bool answers, uint256 threshold, address[] memory owners) = _readSafe(e.safe);
        _ok(answers, "Safe: answers getThreshold() and getOwners()");
        if (!answers) return;
        _eq(threshold, profile == Profile.Mainnet ? 2 : e.safeThreshold, "Safe: threshold");
        if (profile == Profile.Mainnet) _eq(owners.length, 3, "Safe: three signers");
        _ok(_sameSet(owners, e.safeOwners), "Safe: the signers are SAFE_OWNERS");
    }

    function _readSafe(address safe) internal view returns (bool answers, uint256 threshold, address[] memory owners) {
        if (safe.code.length == 0) return (false, 0, owners);
        try ISafe(safe).getThreshold() returns (uint256 t) {
            threshold = t;
        } catch {
            return (false, 0, owners);
        }
        try ISafe(safe).getOwners() returns (address[] memory o) {
            return (true, threshold, o);
        } catch {
            return (false, 0, owners);
        }
    }

    function _checkOwnership(Deployed memory d) internal {
        _eq(Ownable(d.pool).owner(), d.timelock, "pool.owner() is the timelock");
        _eq(Ownable(d.treasury).owner(), d.timelock, "treasury.owner() is the timelock");
        _eq(Ownable2StepUpgradeable(d.pool).pendingOwner(), address(0), "pool.pendingOwner() is zero");
        _eq(Ownable2StepUpgradeable(d.treasury).pendingOwner(), address(0), "treasury.pendingOwner() is zero");
        _eq(_proxyAdmin(d.pool), d.poolProxyAdmin, "pool: admin slot is the recorded ProxyAdmin");
        _eq(_proxyAdmin(d.treasury), d.treasuryProxyAdmin, "treasury: admin slot is the recorded ProxyAdmin");
        _ownedBy(_proxyAdmin(d.pool), d.timelock, "pool: the ProxyAdmin's owner is the timelock");
        _ownedBy(_proxyAdmin(d.treasury), d.timelock, "treasury: the ProxyAdmin's owner is the timelock");
        _eq(_implementation(d.pool), d.poolImpl, "pool: implementation slot is the recorded implementation");
        _eq(_implementation(d.treasury), d.treasuryImpl, "treasury: implementation slot is the recorded implementation");
    }

    function _ownedBy(address admin, address owner, string memory what) internal {
        _ok(admin.code.length > 0 && Ownable(admin).owner() == owner, what);
    }

    /// @dev Who holds a role in full is settled together with the RoleGranted events (exactly four, see _checkEvents).
    function _checkTimelock(Profile profile, Deployed memory d, address safe) internal {
        TimelockController t = TimelockController(payable(d.timelock));
        _eq(t.getMinDelay(), _timelockDelay(profile), "timelock.getMinDelay()");
        bytes32[4] memory roles = [t.PROPOSER_ROLE(), t.EXECUTOR_ROLE(), t.CANCELLER_ROLE(), t.DEFAULT_ADMIN_ROLE()];
        _ok(t.hasRole(roles[0], safe), "timelock: the Safe is a proposer");
        _ok(t.hasRole(roles[1], safe), "timelock: the Safe is an executor");
        _ok(t.hasRole(roles[2], safe), "timelock: the Safe is a canceller");
        _ok(t.hasRole(roles[3], d.timelock), "timelock: administers itself");
        _ok(!t.hasRole(roles[3], safe), "timelock: the Safe is not its admin");
        bool deployerHasOne;
        bool zeroHasOne;
        for (uint256 i = 0; i < roles.length; i++) {
            deployerHasOne = deployerHasOne || t.hasRole(roles[i], d.deployer);
            zeroHasOne = zeroHasOne || t.hasRole(roles[i], address(0));
        }
        _ok(!deployerHasOne, "timelock: the deployer has no role");
        _ok(!zeroHasOne, "timelock: the zero address has no role (execution is not open)");
    }

    function _checkPool(Profile profile, Deployed memory d, address safe) internal {
        CreditPool pool = CreditPool(d.pool);
        bool mainnet = profile == Profile.Mainnet;
        _eq(address(pool.asset()), mainnet ? USDC_MAINNET : d.asset, "pool.asset()");
        _eq(address(pool.registry()), mainnet ? REGISTRY_MAINNET : d.registry, "pool.registry()");
        _eq(pool.UNIT(), UNIT, "pool.UNIT() is 1e18");
        _eq(pool.guardian(), safe, "pool.guardian() is the Safe");
        _checkParams(pool.getParams(), _poolParams(profile));
        _eq(pool.depositCap(), DEPOSIT_CAP_UNITS * UNIT, "pool.depositCap() is 5,000");
        _ok(!pool.openDeposits(), "pool.openDeposits() is false");
        _ok(pool.depositor(d.treasury), "pool.depositor(treasury) is true");
        _ok(!pool.depositor(d.deployer), "pool.depositor(deployer) is false");
        _ok(!pool.depositor(safe), "pool.depositor(Safe) is false");
        _ok(pool.pausedUntil() <= vm.getBlockTimestamp(), "pool is not paused");
        _ok(pool.seeded(), "pool.seeded()");
        _eq(pool.shares(pool.DEAD()), UNIT, "pool: the dead address holds 1 unit of shares");
        _ok(pool.getAgent(d.rootId).isRoot, "pool: the root is enrolled");
        _eq(pool.hook(d.rootId), d.treasury, "pool.hook(root) is the treasury");
    }

    function _checkParams(CreditPool.Params memory got, CreditPool.Params memory want) internal {
        _eq(got.minLoan, want.minLoan, "params.minLoan");
        _eq(got.maxLoan, want.maxLoan, "params.maxLoan");
        _eq(got.minTerm, want.minTerm, "params.minTerm");
        _eq(got.maxTerm, want.maxTerm, "params.maxTerm");
        _eq(got.grace, want.grace, "params.grace");
        _eq(got.minScoreTerm, want.minScoreTerm, "params.minScoreTerm");
        _eq(got.feeBps, want.feeBps, "params.feeBps");
        _eq(got.sponsorFeeBps, want.sponsorFeeBps, "params.sponsorFeeBps");
        _eq(got.protocolFeeBps, want.protocolFeeBps, "params.protocolFeeBps");
        _eq(got.minStake, want.minStake, "params.minStake");
        _eq(got.maxUtilizationBps, want.maxUtilizationBps, "params.maxUtilizationBps");
        _eq(got.keeperBounty, 0, "params.keeperBounty is 0");
    }

    function _checkTreasury(Profile profile, Deployed memory d, Expect memory e) internal {
        TreasurySponsor treasury = TreasurySponsor(d.treasury);
        _eq(address(treasury.pool()), d.pool, "treasury.pool() is the pool");
        _eq(address(treasury.bond()), d.bond, "treasury.bond() is the bond");
        _eq(treasury.guardian(), e.safe, "treasury.guardian() is the Safe");
        _eq(treasury.feeSink(), e.safe, "treasury.feeSink() is the Safe");
        _ok(d.rootId != 0 && treasury.agentId() == d.rootId, "treasury.agentId() is the recorded root");
        _eq(_ownerOf(address(treasury.registry()), d.rootId), d.treasury, "registry.ownerOf(root) is the treasury");
        _checkRules(treasury.rules(), _treasuryRules(profile));
        (uint256 epochCap, uint256 trustCap, uint256 raiseCap) = _caps();
        _eq(treasury.epochCap(), epochCap, "treasury.epochCap()");
        _eq(treasury.trustCap(), trustCap, "treasury.trustCap()");
        _eq(treasury.raiseCap(), raiseCap, "treasury.raiseCap()");
        _ok(treasury.inviters(e.inviter), "treasury.inviters(invite key) is true");
        _ok(!treasury.inviters(d.deployer), "treasury.inviters(deployer) is false");
        _eq(treasury.keeper(), e.keeper, "treasury.keeper() is the keeper key");
        _ok(treasury.keeper() != d.deployer, "treasury.keeper() is not the deployer");
    }

    function _checkRules(TreasurySponsor.Rules memory got, TreasurySponsor.Rules memory want) internal {
        _eq(got.reserveBps, 0, "rules.reserveBps is 0");
        _eq(got.firstLine, want.firstLine, "rules.firstLine");
        _eq(got.secondLine, want.secondLine, "rules.secondLine");
        _eq(got.epochLength, want.epochLength, "rules.epochLength");
        _eq(got.minSeasoning, want.minSeasoning, "rules.minSeasoning");
        _eq(got.minQualified, want.minQualified, "rules.minQualified");
        _eq(got.minScore, want.minScore, "rules.minScore");
        _eq(got.idleAfter, want.idleAfter, "rules.idleAfter");
    }

    function _checkBondAndLens(Profile profile, Deployed memory d, address safe) internal {
        InviteBond bond = InviteBond(d.bond);
        _eq(address(bond.pool()), d.pool, "bond.pool() is the pool");
        _eq(address(bond.treasury()), d.treasury, "bond.treasury() is the treasury");
        _eq(address(bond.asset()), address(CreditPool(d.pool).asset()), "bond.asset() is the pool's asset");
        _eq(address(bond.registry()), address(CreditPool(d.pool).registry()), "bond.registry() is the pool's registry");
        _eq(bond.beneficiary(), safe, "bond.beneficiary() is the Safe");
        _eq(bond.amount(), BOND_UNITS * UNIT, "bond.amount() is 5");
        _eq(bond.unusedAfter(), _bondUnusedAfter(profile), "bond.unusedAfter()");
        _eq(address(CreditLens(d.lens).pool()), d.pool, "lens.pool() is the pool");
    }

    /// @dev Nobody can initialize an implementation: `initialize` reverts, and it reverts because initializers are
    ///      disabled. The reason matters. On the implementation the treasury's `initialize` reverts in any case (the
    ///      bond names the proxy), and somebody else's bond would get past that. The calls run in the script's
    ///      simulation only.
    function _checkImplementations(Profile profile, Deployed memory d, address safe) internal {
        (uint256 epochCap, uint256 trustCap, uint256 raiseCap) = _caps();
        (bool poolOk, bytes memory poolRet) = d.poolImpl.call(
            abi.encodeCall(
                CreditPool.initialize,
                (IERC20(d.asset), IERC8004Identity(d.registry), d.timelock, safe, _poolParams(profile))
            )
        );
        (bool treasuryOk, bytes memory treasuryRet) = d.treasuryImpl.call(
            abi.encodeCall(
                TreasurySponsor.initialize,
                (
                    CreditPool(d.pool),
                    d.timelock,
                    safe,
                    safe,
                    InviteBond(d.bond),
                    _treasuryRules(profile),
                    epochCap,
                    trustCap,
                    raiseCap
                )
            )
        );
        bytes4 disabled = Initializable.InvalidInitialization.selector;
        _ok(!poolOk && bytes4(poolRet) == disabled, "pool implementation: initializers are disabled");
        _ok(!treasuryOk && bytes4(treasuryRet) == disabled, "treasury implementation: initializers are disabled");
    }

    function _ownerOf(address registry, uint256 id) internal view returns (address owner) {
        try IERC8004Identity(registry).ownerOf(id) returns (address o) {
            owner = o;
        } catch {}
    }

    // ------------------------------------------------------------------
    // Events (security design §7, second table)
    // ------------------------------------------------------------------

    function _checkEvents(Deployed memory d, Expect memory e) internal {
        uint256 last = vm.getBlockNumber();
        console.log("events from block", d.startBlock, "to", last);
        Vm.Log[] memory poolLogs = _logs(d.pool, d.startBlock, last, e.logChunk);
        Vm.Log[] memory treasuryLogs = _logs(d.treasury, d.startBlock, last, e.logChunk);
        Vm.Log[] memory timelockLogs = _logs(d.timelock, d.startBlock, last, e.logChunk);
        bytes memory yes = abi.encode(true);

        _events(poolLogs, CreditPool.DepositorSet.selector, _one(_entry(d.treasury, yes)), "pool DepositorSet: the treasury, once");
        _events(poolLogs, CreditPool.CustodianSet.selector, new Entry[](0), "pool CustodianSet: none");
        _events(poolLogs, CreditPool.OpenDepositsSet.selector, new Entry[](0), "pool OpenDepositsSet: none");
        _events(poolLogs, CreditPool.GuardianSet.selector, new Entry[](0), "pool GuardianSet: none");
        _events(treasuryLogs, TreasurySponsor.InviterSet.selector, _one(_entry(e.inviter, yes)), "treasury InviterSet: the invite key, once");
        _events(treasuryLogs, TreasurySponsor.KeeperSet.selector, _one(_entry(e.keeper, "")), "treasury KeeperSet: the keeper key, once");
        _events(treasuryLogs, TreasurySponsor.GuardianSet.selector, _one(_entry(e.safe, "")), "treasury GuardianSet: the Safe, once");
        bytes32 started = Ownable2StepUpgradeable.OwnershipTransferStarted.selector;
        Entry[] memory toTimelock = _one(_entry(d.deployer, d.timelock));
        _events(poolLogs, started, toTimelock, "pool OwnershipTransferStarted: deployer to timelock, once");
        _events(treasuryLogs, started, toTimelock, "treasury OwnershipTransferStarted: deployer to timelock, once");
        _events(timelockLogs, IAccessControl.RoleGranted.selector, _roleGrants(d, e.safe), "timelock RoleGranted: itself as admin and the Safe's three roles, nothing else");
    }

    /// @dev What the TimelockController's constructor grants when the deployer creates it with no admin.
    function _roleGrants(Deployed memory d, address safe) internal view returns (Entry[] memory want) {
        TimelockController t = TimelockController(payable(d.timelock));
        want = new Entry[](4);
        want[0] = _grant(t.DEFAULT_ADMIN_ROLE(), d.timelock, d.deployer);
        want[1] = _grant(t.PROPOSER_ROLE(), safe, d.deployer);
        want[2] = _grant(t.CANCELLER_ROLE(), safe, d.deployer);
        want[3] = _grant(t.EXECUTOR_ROLE(), safe, d.deployer);
    }

    /// @notice Every log `target` emitted in the block range, in `chunk`-block requests. Tests override this.
    function _logs(address target, uint256 fromBlock, uint256 toBlock, uint256 chunk)
        internal
        virtual
        returns (Vm.Log[] memory out)
    {
        require(chunk > 0, "Verify: LOG_CHUNK is 0");
        for (uint256 from = fromBlock; from <= toBlock; from += chunk) {
            uint256 to = from + chunk - 1 < toBlock ? from + chunk - 1 : toBlock;
            Vm.EthGetLogs[] memory part = _getLogs(from, to, target);
            Vm.Log[] memory grown = new Vm.Log[](out.length + part.length);
            for (uint256 i = 0; i < out.length; i++) {
                grown[i] = out[i];
            }
            for (uint256 i = 0; i < part.length; i++) {
                grown[out.length + i] = VmSafe.Log(part[i].topics, part[i].data, part[i].emitter);
            }
            out = grown;
        }
    }

    /// @dev One request, tried again when the endpoint drops it: the range is dozens of requests long and a single
    ///      transport error would otherwise end the run. The last failure is passed on as forge reports it.
    function _getLogs(uint256 from, uint256 to, address target) internal returns (Vm.EthGetLogs[] memory part) {
        bytes32[] memory anyTopic = new bytes32[](0);
        for (uint256 attempt = 1;; attempt++) {
            try vm.eth_getLogs(from, to, target, anyTopic) returns (Vm.EthGetLogs[] memory got) {
                return got;
            } catch (bytes memory reason) {
                console.log("        eth_getLogs failed for blocks", from, to, attempt < LOG_ATTEMPTS ? "- again" : "- giving up");
                if (attempt == LOG_ATTEMPTS) {
                    assembly {
                        revert(add(reason, 0x20), mload(reason))
                    }
                }
            }
        }
    }

    /// @dev The logs with this topic 0 are exactly `want`, in any order.
    function _events(Vm.Log[] memory logs, bytes32 topic0, Entry[] memory want, string memory what) internal {
        uint256 found;
        uint256 matched;
        bool[] memory used = new bool[](want.length);
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != topic0) continue;
            found++;
            bytes32 h = _fingerprint(logs[i]);
            for (uint256 j = 0; j < want.length; j++) {
                if (!used[j] && h == keccak256(abi.encode(want[j].topics, want[j].data))) {
                    used[j] = true;
                    matched++;
                    break;
                }
            }
        }
        bool exact = found == want.length && matched == want.length;
        _ok(exact, what);
        if (exact) return;
        console.log("        expected", want.length, "found", found);
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != topic0) continue;
            for (uint256 j = 1; j < logs[i].topics.length; j++) {
                console.log("        topic", j, vm.toString(logs[i].topics[j]));
            }
            console.log("        data", vm.toString(logs[i].data));
        }
    }

    function _fingerprint(Vm.Log memory log) internal pure returns (bytes32) {
        bytes32[] memory rest = new bytes32[](log.topics.length - 1);
        for (uint256 i = 0; i < rest.length; i++) {
            rest[i] = log.topics[i + 1];
        }
        return keccak256(abi.encode(rest, log.data));
    }

    function _one(Entry memory e) internal pure returns (Entry[] memory list) {
        list = new Entry[](1);
        list[0] = e;
    }

    function _entry(address indexed1, bytes memory data) internal pure returns (Entry memory e) {
        e.topics = new bytes32[](1);
        e.topics[0] = bytes32(uint256(uint160(indexed1)));
        e.data = data;
    }

    function _entry(address indexed1, address indexed2) internal pure returns (Entry memory e) {
        e.topics = new bytes32[](2);
        e.topics[0] = bytes32(uint256(uint160(indexed1)));
        e.topics[1] = bytes32(uint256(uint160(indexed2)));
    }

    function _grant(bytes32 role, address account, address sender) internal pure returns (Entry memory e) {
        e.topics = new bytes32[](3);
        e.topics[0] = role;
        e.topics[1] = bytes32(uint256(uint160(account)));
        e.topics[2] = bytes32(uint256(uint160(sender)));
    }
}
