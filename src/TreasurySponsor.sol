// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {Ownable2StepUpgradeable} from "@openzeppelin/contracts-upgradeable/access/Ownable2StepUpgradeable.sol";
import {CreditPool, IBackerHook} from "./CreditPool.sol";
import {InviteBond} from "./InviteBond.sol";
import {ScoreLib} from "./libraries/ScoreLib.sol";
import {IERC8004Identity} from "./interfaces/IERC8004Identity.sol";

/// @title TreasurySponsor
/// @notice Our backer on the pool: it holds one ERC-8004 identity as its root, stakes our funds behind it, and opens
///         lines by rule. Ported from Priors `TreasurySponsorV5` (commit f1eca46, MIT; see NOTICE). Changes against
///         upstream, by the spec's numbering (§4.3):
///           T-0  upgradeable behind a transparent proxy; rules and caps written explicitly at initialization
///           T-1  Pons escrow, launch-token factory, previous treasury, legacy bond, `move` and `seeded` removed
///           T-2  `sweep` stakes at most the pool's deposit-cap room; the rest waits
///           T-3  a line is bound to the owner who consented (`lineOwner`)
///           T-4  an invite names the owner, the amount and the lane (bonded or not); unbonded lines have their own
///                per-epoch budget (`trustCap`) and refuse a bond someone else posted (`StaleBond`)
///           T-5  amounts in the asset's units; EIP-712 domain "BAS Credit Treasury" / "1" from constants
///           T-6  the hook answers only for its own root
///           T-7  owner (a 48 h timelock) loosens, guardian (the Safe) tightens at once
///           T-8  a keeper role: `raise`, `trim` and `closeTransferred` are keeper-only
///           T-9  a raise needs the line's owner to still hold the agent
///           T-10 the three caps live outside `Rules`, so a queued `setRules` cannot undo a guardian's lowering
///           T-11 events for every setting
///         and from the contract security review (2026-12-09), made before the first deployment:
///           V-8  an invite may expire at most `MAX_INVITE_TTL` (1 hour) ahead
///
///         Every line is 100% the treasury's own stake, and a default burns the treasury's shares worth the principal
///         and the unpaid fee. Lenders never take a loss.
contract TreasurySponsor is Initializable, Ownable2StepUpgradeable, IERC721Receiver, IBackerHook {
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------
    // Constants
    // ------------------------------------------------------------------

    bytes32 public constant INVITE_TYPEHASH =
        keccak256("Invite(uint256 agentId,address owner,uint256 amount,bool bonded,uint64 expiry)");
    bytes32 private constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("BAS Credit Treasury");
    bytes32 private constant VERSION_HASH = keccak256("1");
    uint64 public constant MAX_EPOCH = 365 days;
    /// @dev An invite may expire at most this far ahead (V-8). The backend signs 15 minutes. Private, so the ABI stays.
    uint64 private constant MAX_INVITE_TTL = 1 hours;

    // ------------------------------------------------------------------
    // Types
    // ------------------------------------------------------------------

    /// @dev Upstream `Rules` without `epochCap` (T-10).
    struct Rules {
        uint256 reserveBps; // share of each sweep sent to the pool's reserve; the rest is staked
        uint256 firstLine; // the first tier: every bonded line, and the basic unbonded line
        uint256 secondLine; // the second tier: raises, and unbonded lines with a work record
        uint64 epochLength; // seconds
        uint64 minSeasoning; // seconds since enrollment before a raise
        uint256 minQualified; // qualified loans repaid before a raise
        uint256 minScore; // on-chain score before a raise
        uint64 idleAfter; // seconds without a borrow, repayment or line change before a line can be reclaimed
    }

    // ------------------------------------------------------------------
    // Storage (append-only: a new implementation may only add variables after these)
    // ------------------------------------------------------------------

    CreditPool public pool;
    IERC20 public asset;
    IERC8004Identity public registry;
    InviteBond public bond;

    uint256 public agentId; // the treasury's own ERC-8004 identity (its root), once adopted
    address public feeSink; // where collected sponsor fees go
    address public guardian; // the Safe: tightening only
    address public keeper; // the keeper key: raise, trim, closeTransferred

    Rules internal _rules;
    uint256 public epochCap; // first lines per epoch, both lanes
    uint256 public trustCap; // unbonded first lines per epoch
    uint256 public raiseCap; // raises per epoch

    uint64 public epochStart;
    uint256 public vouchedThisEpoch;
    uint256 public trustedThisEpoch;
    uint256 public raisedThisEpoch;

    mapping(address => bool) public inviters; // keys whose signature seats an agent
    mapping(bytes32 => bool) public inviteUsed; // an invite seats an agent once
    mapping(uint256 => bool) public firstLined; // ever lined by this treasury
    mapping(uint256 => uint64) public lineAt; // when the line was last opened or raised (activity for reclaim)
    mapping(uint256 => address) public lineOwner; // the owner who consented to the line (T-3)
    mapping(uint256 => bool) public lineBonded; // the line was opened on the bonded lane (T-4)

    uint256 public pendingStake; // asset waiting to be staked
    uint256 public totalToReserve;
    uint256 public totalStaked;
    uint256 public totalCollected;

    // ------------------------------------------------------------------
    // Events and errors
    // ------------------------------------------------------------------

    event Adopted(uint256 indexed agentId);
    event Swept(address indexed caller, uint256 toReserve, uint256 toStake);
    event FirstLine(uint256 indexed agentId, uint256 amount, bool bonded, address indexed owner, address caller);
    event Invited(uint256 indexed agentId, address indexed inviter, uint64 expiry);
    event Raised(uint256 indexed agentId, uint256 added, uint256 lineNow);
    event Trimmed(uint256 indexed agentId, uint256 removed, uint256 lineNow);
    event ClosedTransferred(uint256 indexed agentId, address indexed lineOwner, uint256 amount);
    event Reclaimed(uint256 indexed agentId, uint256 amount, address indexed caller);
    event Collected(uint256 amount, address indexed to);
    event InviterSet(address indexed inviter, bool allowed);
    event KeeperSet(address indexed keeper);
    event GuardianSet(address indexed guardian);
    event FeeSinkUpdated(address indexed feeSink);
    event RulesUpdated(Rules rules);
    event CapsUpdated(uint256 epochCap, uint256 trustCap, uint256 raiseCap, bool byGuardian);
    event Retired(uint256 shares, uint256 assets, address indexed to);
    event Rescued(address indexed token, address indexed to, uint256 amount);

    error NotAdopted();
    error AlreadyAdopted();
    error NotOurs(uint256 agentId);
    error AlreadyLined(uint256 agentId);
    error NotEligible(uint256 agentId);
    error OwnerDefaulted(address owner);
    error EpochCapReached(uint256 wanted, uint256 left);
    error TrustCapReached(uint256 wanted, uint256 left);
    error RaiseCapReached(uint256 wanted, uint256 left);
    error NotInvited(uint256 agentId, address signer);
    error InviteExpired(uint256 agentId, uint64 expiry);
    error InviteUsed(uint256 agentId);
    error BadAmount(uint256 amount);
    error BondRequired(uint256 agentId);
    error StaleBond(uint256 agentId, address depositor);
    error NotIdle(uint256 agentId, uint256 reclaimableAt);
    error LoanOpen(uint256 agentId);
    error NothingToReclaim(uint256 agentId);
    error NothingToTrim(uint256 agentId);
    error OwnerUnchanged(uint256 agentId);
    error NotKeeper(address caller);
    error NotGuardian(address caller);
    error CapNotLower();
    error InvalidRules();
    error InvalidAddress();
    error Renounce();

    // ------------------------------------------------------------------
    // Construction
    // ------------------------------------------------------------------

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @param pool_ the pool proxy
    /// @param owner_ the deployer while setting up, then the 48 h timelock
    /// @param guardian_ the Safe
    /// @param feeSink_ where sponsor fees go (the Safe)
    /// @param bond_ the InviteBond that names this treasury's proxy
    /// @param rules_ written as given (spec §4.5 on mainnet), never upstream's defaults
    function initialize(
        CreditPool pool_,
        address owner_,
        address guardian_,
        address feeSink_,
        InviteBond bond_,
        Rules calldata rules_,
        uint256 epochCap_,
        uint256 trustCap_,
        uint256 raiseCap_
    ) external initializer {
        if (
            address(pool_) == address(0) || guardian_ == address(0) || feeSink_ == address(0)
                || address(bond_) == address(0) || address(bond_.pool()) != address(pool_)
                || address(bond_.registry()) != address(pool_.registry()) || address(bond_.treasury()) != address(this)
        ) revert InvalidAddress();
        __Ownable_init(owner_);
        __Ownable2Step_init();
        pool = pool_;
        asset = pool_.asset();
        registry = pool_.registry();
        bond = bond_;
        guardian = guardian_;
        feeSink = feeSink_;
        _setRules(rules_);
        _setCaps(epochCap_, trustCap_, raiseCap_, false);
        epochStart = uint64(block.timestamp);
        asset.forceApprove(address(pool_), type(uint256).max);
        emit GuardianSet(guardian_);
        emit FeeSinkUpdated(feeSink_);
    }

    modifier onlyGuardian() {
        if (msg.sender != guardian) revert NotGuardian(msg.sender);
        _;
    }

    modifier onlyKeeper() {
        if (msg.sender != keeper || keeper == address(0)) revert NotKeeper(msg.sender);
        _;
    }

    function renounceOwnership() public pure override {
        revert Renounce();
    }

    // ------------------------------------------------------------------
    // Identity
    // ------------------------------------------------------------------

    /// @notice Bind the treasury to a fresh ERC-8004 identity it owns: register one, transfer it here, adopt. Once.
    function adopt(uint256 id) external onlyOwner {
        if (agentId != 0) revert AlreadyAdopted();
        if (registry.ownerOf(id) != address(this)) revert NotOurs(id);
        CreditPool.Agent memory a = pool.getAgent(id);
        if (a.enrolledAt != 0 || a.isRoot) revert NotOurs(id); // fresh: no record, no hook, no line
        agentId = id;
        emit Adopted(id);
    }

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }

    // ------------------------------------------------------------------
    // Money in: asset sent here -> reserve + stake
    // ------------------------------------------------------------------

    /// @notice Split what arrived since the last sweep: a share to the reserve, the rest staked behind the root, up to
    ///         the pool's deposit-cap room (T-2). Whatever cannot be staked now waits as `pendingStake`: no identity
    ///         yet, the pool paused, below the minimum stake on first enrollment, or no room under the cap. The sweep
    ///         that enrolls the root also makes this contract the root's hook. Permissionless; never reverts on a
    ///         full pool.
    function sweep() external returns (uint256 toReserve, uint256 toStake) {
        uint256 bal = asset.balanceOf(address(this));
        if (bal == 0) {
            emit Swept(msg.sender, 0, 0);
            return (0, 0);
        }
        // only money that arrived since the last sweep is split (upstream v3 audit)
        uint256 fresh = bal > pendingStake ? bal - pendingStake : 0;
        toReserve = fresh * _rules.reserveBps / 10_000;
        if (toReserve > 0) {
            pool.fundReserve(toReserve); // never paused, not a share mint
            totalToReserve += toReserve;
        }
        uint256 avail = bal - toReserve;
        if (avail > 0 && agentId != 0 && block.timestamp >= pool.pausedUntil()) {
            uint256 ta = pool.totalAssets();
            uint256 cap = pool.depositCap();
            uint256 room = cap > ta ? cap - ta : 0;
            uint256 amount = avail < room ? avail : room;
            if (amount > 0 && pool.convertToShares(amount) > 0) {
                if (!pool.getAgent(agentId).isRoot) {
                    if (amount >= pool.getParams().minStake) {
                        pool.enrollRoot(agentId, amount);
                        // the root backs nothing yet, so the hook is set at once rather than after 48 hours
                        pool.setHook(agentId, address(this));
                        toStake = amount;
                    }
                } else {
                    pool.addStake(agentId, amount);
                    toStake = amount;
                }
            }
        }
        totalStaked += toStake;
        pendingStake = avail - toStake;
        emit Swept(msg.sender, toReserve, toStake);
    }

    // ------------------------------------------------------------------
    // Vouching by rule
    // ------------------------------------------------------------------

    /// @notice The EIP-712 digest an inviter signs to seat `id` for `owner` with `amount` on the given lane until
    ///         `expiry`. Domain: "BAS Credit Treasury", "1", this chain, this proxy.
    function inviteDigest(uint256 id, address owner_, uint256 amount, bool bonded, uint64 expiry)
        public
        view
        returns (bytes32)
    {
        return MessageHashUtils.toTypedDataHash(
            DOMAIN_SEPARATOR(), keccak256(abi.encode(INVITE_TYPEHASH, id, owner_, amount, bonded, expiry))
        );
    }

    function DOMAIN_SEPARATOR() public view returns (bytes32) {
        return keccak256(abi.encode(DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
    }

    /// @notice Open a first line behind `id`. Two people agreed: an inviter signed `Invite(id, owner, amount, bonded,
    ///         expiry)` for the owner in `c`, and that owner signed the pool consent `c` naming this treasury's root.
    ///         Anyone may submit both; the pool checks that `c.owner` holds the agent now and signed. Because the invite
    ///         names the owner, an agent sold after it was reviewed cannot redeem the reviewer's invite (T-4).
    ///         The invite must not have expired, nor expire more than `MAX_INVITE_TTL` ahead (V-8).
    ///
    ///         Bonded lane: only the first tier, and only with the consenting owner's own bond. Unbonded lane: the
    ///         first or second tier, charged to `trustCap` as well, and refused while someone else's bond sits on the
    ///         agent: such a line could not be borrowed (the hook refuses a stranger's bond) and the stale bond could
    ///         not be released while the line is open.
    function firstLine(
        uint256 id,
        uint256 amount,
        bool bonded,
        uint64 expiry,
        bytes calldata invite,
        CreditPool.Consent calldata c,
        bytes calldata consentSig
    ) external {
        uint256 root = agentId;
        if (root == 0) revert NotAdopted();
        if (pool.getAgent(id).sponsor == root) revert AlreadyLined(id);
        if (block.timestamp > expiry || expiry > block.timestamp + MAX_INVITE_TTL) revert InviteExpired(id, expiry);
        if (amount != _rules.firstLine && amount != _rules.secondLine) revert BadAmount(amount);
        if (bonded && amount != _rules.firstLine) revert BadAmount(amount);
        bytes32 digest = inviteDigest(id, c.owner, amount, bonded, expiry);
        if (inviteUsed[digest]) revert InviteUsed(id);
        address signer = ECDSA.recover(digest, invite);
        if (!inviters[signer]) revert NotInvited(id, signer);
        if (pool.ownerDefaults(c.owner) != 0 && !pool.custodian(c.owner)) revert OwnerDefaulted(c.owner);
        address depositor = bond.bonds(id).depositor;
        if (bonded && depositor != c.owner) revert BondRequired(id);
        if (!bonded && depositor != address(0) && depositor != c.owner) revert StaleBond(id, depositor);
        inviteUsed[digest] = true;
        _spend(amount);
        if (!bonded) _spendTrust(amount);
        firstLined[id] = true;
        lineAt[id] = uint64(block.timestamp);
        lineOwner[id] = c.owner;
        lineBonded[id] = bonded;
        pool.vouchWithConsent(root, id, amount, 0, c, consentSig);
        emit Invited(id, signer, expiry);
        emit FirstLine(id, amount, bonded, c.owner, msg.sender);
    }

    /// @notice Take back the line of a treasury agent with no loan open that has not borrowed, repaid, or had its line
    ///         opened or raised for `idleAfter`. Anyone. The identity keeps its record and may apply again.
    function reclaim(uint256 id) external returns (uint256 amount) {
        uint256 root = agentId;
        if (root == 0) revert NotAdopted();
        CreditPool.Agent memory a = pool.getAgent(id);
        if (a.sponsor != root || a.defaulted || a.delegatedIn == 0) revert NothingToReclaim(id);
        if (a.activeLoans != 0) revert LoanOpen(id);
        uint256 at = _idleSince(id, a) + _rules.idleAfter;
        if (block.timestamp < at) revert NotIdle(id, at);
        amount = a.delegatedIn;
        pool.unvouch(root, id, amount);
        emit Reclaimed(id, amount, msg.sender);
    }

    /// @notice When `reclaim(id)` succeeds if nothing else happens; 0 if there is nothing to reclaim or a loan is open.
    function reclaimableAt(uint256 id) external view returns (uint256) {
        CreditPool.Agent memory a = pool.getAgent(id);
        if (agentId == 0 || a.sponsor != agentId || a.defaulted || a.delegatedIn == 0 || a.activeLoans != 0) {
            return 0;
        }
        return _idleSince(id, a) + _rules.idleAfter;
    }

    function _idleSince(uint256 id, CreditPool.Agent memory a) internal view returns (uint256 t) {
        t = lineAt[id];
        if (a.lastBorrowAt > t) t = a.lastBorrowAt;
        if (a.lastRepayAt > t) t = a.lastRepayAt;
    }

    /// @notice Top up a qualifying line to the second tier. Keeper only (T-8): the keeper also checks off-chain that
    ///         the agent never repaid late, which the pool does not tell this contract.
    function raise(uint256 id) external onlyKeeper {
        if (!eligibleForRaise(id)) revert NotEligible(id);
        uint256 lineNow = pool.getAgent(id).delegatedIn;
        uint256 add = _rules.secondLine - lineNow;
        _spendRaise(add);
        lineAt[id] = uint64(block.timestamp);
        pool.vouch(agentId, id, add);
        emit Raised(id, add, lineNow + add);
    }

    /// @notice Whether `raise(id)` would pass the record checks now (it still needs raise room and free backing).
    function eligibleForRaise(uint256 id) public view returns (bool) {
        uint256 root = agentId;
        if (root == 0) return false;
        CreditPool.Agent memory a = pool.getAgent(id);
        if (
            a.sponsor != root || a.defaulted || a.frozen || a.childrenDefaulted != 0 || a.delegatedIn == 0
                || a.delegatedIn >= _rules.secondLine || a.qualifiedRepaid < _rules.minQualified
                || block.timestamp < uint256(a.enrolledAt) + _rules.minSeasoning || _score(a) < _rules.minScore
        ) return false;
        try registry.ownerOf(id) returns (address o) {
            if (o != lineOwner[id]) return false; // T-9
            return pool.ownerDefaults(o) == 0 || pool.custodian(o);
        } catch {
            return false;
        }
    }

    /// @notice Take a line back down towards the first tier after a late repayment. Keeper only. Takes only the undrawn
    ///         part; a line still drawn above the first tier is trimmed again after its loans close. Does not touch
    ///         `lineAt`: a trim is not the borrower's activity and must not delay a reclaim.
    function trim(uint256 id) external onlyKeeper {
        CreditPool.Agent memory a = pool.getAgent(id);
        if (a.sponsor != agentId || agentId == 0 || a.delegatedIn <= _rules.firstLine) revert NothingToTrim(id);
        uint256 excess = a.delegatedIn - _rules.firstLine;
        uint256 undrawn = a.delegatedIn > a.principalOut ? a.delegatedIn - a.principalOut : 0;
        uint256 cut = excess < undrawn ? excess : undrawn;
        if (cut == 0) revert NothingToTrim(id);
        pool.unvouch(agentId, id, cut);
        emit Trimmed(id, cut, a.delegatedIn - cut);
    }

    /// @notice Close a line whose consenting owner no longer holds the agent (or whose identity is gone), once no loan
    ///         is open. Keeper only. The whole line returns to the treasury and the sponsorship ends.
    function closeTransferred(uint256 id) external onlyKeeper {
        CreditPool.Agent memory a = pool.getAgent(id);
        if (agentId == 0 || a.sponsor != agentId || a.delegatedIn == 0) revert NothingToReclaim(id);
        if (a.activeLoans != 0) revert LoanOpen(id);
        (bool ok, bytes memory r) = address(registry).staticcall(abi.encodeCall(IERC8004Identity.ownerOf, (id)));
        if (ok && r.length >= 32 && abi.decode(r, (address)) == lineOwner[id]) revert OwnerUnchanged(id);
        uint256 amount = a.delegatedIn;
        pool.unvouch(agentId, id, amount);
        emit ClosedTransferred(id, lineOwner[id], amount);
    }

    /// @notice The on-chain score (same formula as CreditLens).
    function score(uint256 id) external view returns (uint256) {
        return _score(pool.getAgent(id));
    }

    function _score(CreditPool.Agent memory a) internal view returns (uint256) {
        if (a.enrolledAt == 0) return 0;
        return ScoreLib.score(
            ScoreLib.Inputs({
                defaulted: a.defaulted,
                qualifiedRepaid: a.qualifiedRepaid,
                dollarSecondsRepaid: a.dollarSecondsRepaid,
                backing: a.delegatedIn,
                childrenDefaulted: a.childrenDefaulted,
                ageSeconds: block.timestamp - a.enrolledAt,
                unit: pool.UNIT()
            })
        );
    }

    // ------------------------------------------------------------------
    // Budgets: one epoch clock for three counters
    // ------------------------------------------------------------------

    function rules() external view returns (Rules memory) {
        return _rules;
    }

    function epochRoom() public view returns (uint256) {
        return _room(epochCap, vouchedThisEpoch);
    }

    function trustRoom() public view returns (uint256) {
        return _room(trustCap, trustedThisEpoch);
    }

    function raiseRoom() public view returns (uint256) {
        return _room(raiseCap, raisedThisEpoch);
    }

    function _room(uint256 cap, uint256 usedThisEpoch) internal view returns (uint256) {
        uint256 used = block.timestamp >= epochStart + _rules.epochLength ? 0 : usedThisEpoch;
        return cap > used ? cap - used : 0;
    }

    function _roll() internal {
        if (block.timestamp >= epochStart + _rules.epochLength) {
            epochStart = uint64(block.timestamp);
            vouchedThisEpoch = 0;
            trustedThisEpoch = 0;
            raisedThisEpoch = 0;
        }
    }

    function _spend(uint256 amount) internal {
        _roll();
        uint256 left = epochCap > vouchedThisEpoch ? epochCap - vouchedThisEpoch : 0;
        if (amount > left) revert EpochCapReached(amount, left);
        vouchedThisEpoch += amount;
    }

    function _spendTrust(uint256 amount) internal {
        _roll();
        uint256 left = trustCap > trustedThisEpoch ? trustCap - trustedThisEpoch : 0;
        if (amount > left) revert TrustCapReached(amount, left);
        trustedThisEpoch += amount;
    }

    function _spendRaise(uint256 amount) internal {
        _roll();
        uint256 left = raiseCap > raisedThisEpoch ? raiseCap - raisedThisEpoch : 0;
        if (amount > left) revert RaiseCapReached(amount, left);
        raisedThisEpoch += amount;
    }

    // ------------------------------------------------------------------
    // Backer hook
    // ------------------------------------------------------------------

    /// @notice The pool asks before every borrow on a line this treasury backs. Yes only for this treasury's own root
    ///         (T-6), only when the borrowing owner is the line's consenting owner (T-3), and, on a bonded line, only
    ///         with that owner's own bond; on an unbonded line, no bond or the owner's own.
    function canBorrow(uint256 rootId, uint256 id, uint256, uint64, uint256, address, address owner_, address)
        external
        view
        returns (bool)
    {
        if (rootId != agentId) return false;
        if (owner_ != lineOwner[id]) return false;
        address depositor = bond.bonds(id).depositor;
        if (lineBonded[id]) return depositor == owner_;
        return depositor == address(0) || depositor == owner_;
    }

    function onBorrow(uint256, uint256, uint256) external pure {}

    function onDefault(uint256, uint256, uint256, uint256, bool) external pure {}

    function onRelease(uint256, uint256, uint256, uint8) external pure {}

    // ------------------------------------------------------------------
    // Money out
    // ------------------------------------------------------------------

    /// @notice Send the sponsor fees the treasury's agents have paid to the fee sink. Anyone; 0 if none.
    function collect() external returns (uint256 amount) {
        uint256 root = agentId;
        if (root == 0) revert NotAdopted();
        if (pool.sponsorFees(root) == 0) return 0;
        amount = pool.claimSponsorFees(root, feeSink);
        totalCollected += amount;
        emit Collected(amount, feeSink);
    }

    // ------------------------------------------------------------------
    // Guardian (the Safe): tightening, at once
    // ------------------------------------------------------------------

    function revokeInviter(address who) external onlyGuardian {
        inviters[who] = false;
        emit InviterSet(who, false);
    }

    function revokeKeeper() external onlyGuardian {
        keeper = address(0);
        emit KeeperSet(address(0));
    }

    /// @notice Lower any of the caps; none may rise. A cap lowered below what this epoch has used leaves no room.
    function lowerCaps(uint256 epochCap_, uint256 trustCap_, uint256 raiseCap_) external onlyGuardian {
        if (epochCap_ > epochCap || trustCap_ > trustCap || raiseCap_ > raiseCap) revert CapNotLower();
        _setCaps(epochCap_, trustCap_, raiseCap_, true);
    }

    /// @notice Stop new borrows on a treasury line. With no loan open the pool ends the sponsorship at once; otherwise
    ///         loans run to term and the line comes back as they close. The backend blocks the agent from reapplying.
    function freeze(uint256 id) external onlyGuardian {
        pool.freeze(id, true);
    }

    /// @notice Take out stake that backs nothing, as cash, to the Safe only.
    function retire(uint256 shares) external onlyGuardian returns (uint256 assets) {
        assets = pool.unlock(agentId, shares, guardian);
        emit Retired(shares, assets, guardian);
    }

    // ------------------------------------------------------------------
    // Owner (the 48 h timelock): loosening
    // ------------------------------------------------------------------

    function setInviter(address who, bool allowed) external onlyOwner {
        inviters[who] = allowed;
        emit InviterSet(who, allowed);
    }

    function setKeeper(address who) external onlyOwner {
        keeper = who;
        emit KeeperSet(who);
    }

    function setGuardian(address who) external onlyOwner {
        if (who == address(0)) revert InvalidAddress();
        guardian = who;
        emit GuardianSet(who);
    }

    function setFeeSink(address sink) external onlyOwner {
        if (sink == address(0)) revert InvalidAddress();
        feeSink = sink;
        emit FeeSinkUpdated(sink);
    }

    function setRules(Rules calldata r) external onlyOwner {
        _setRules(r);
    }

    function setCaps(uint256 epochCap_, uint256 trustCap_, uint256 raiseCap_) external onlyOwner {
        _setCaps(epochCap_, trustCap_, raiseCap_, false);
    }

    function unfreeze(uint256 id) external onlyOwner {
        pool.freeze(id, false);
    }

    /// @notice Withdraw any token other than the pool asset that ended up here. The pool asset only leaves by `sweep`.
    function rescue(address token, address to) external onlyOwner {
        if (token == address(asset) || to == address(0)) revert InvalidAddress();
        uint256 bal = IERC20(token).balanceOf(address(this));
        IERC20(token).safeTransfer(to, bal);
        emit Rescued(token, to, bal);
    }

    function _setRules(Rules calldata r) internal {
        if (
            r.reserveBps > 10_000 || r.epochLength == 0 || r.epochLength > MAX_EPOCH || r.firstLine == 0
                || r.secondLine < r.firstLine || r.idleAfter == 0
        ) revert InvalidRules();
        _rules = r;
        emit RulesUpdated(r);
    }

    function _setCaps(uint256 e, uint256 t, uint256 r, bool byGuardian) internal {
        epochCap = e;
        trustCap = t;
        raiseCap = r;
        emit CapsUpdated(e, t, r, byGuardian);
    }
}
