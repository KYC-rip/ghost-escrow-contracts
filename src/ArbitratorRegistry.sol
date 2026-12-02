// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @dev Minimal view interface the registry uses to authenticate escrows: the
///      matched factory (set once, ownerlessly) records each escrow it deploys.
interface IRegistryAuth {
    function isEscrow(address) external view returns (bool);
}

/**
 * @title ArbitratorRegistry — Phase B (staked, anonymous, permissionless)
 * @notice Ownerless, immutable, no upgrade, no selfdestruct, no admin, no drain
 *         path. Arbitrators bond USDC and register a pseudonymous address +
 *         chat pubkey; eligibility for a deal of `dealAmount` is
 *         `stake * STAKE_MULTIPLE >= dealAmount`.
 *
 * @dev Phase B additions (design §5g + fold-ins):
 *      - ACTIVE-CASE-AWARE UNBONDING (§5f fix): requestUnbond/withdraw revert
 *        while openCases[arb] > 0 — an arbitrator can't unbond out from under
 *        an open dispute, closing the withdraw-then-rule exploit (harmless in
 *        A only because A had no slashing) and delivering the round-1
 *        concurrent-exposure ask.
 *      - SLA-TIMEOUT SLASH: any escrow (via its own slashForTimeout) can slash
 *        an arbitrator who hasn't ruled SLA_DURATION after assignment. Proceeds
 *        go to the dispute opener (compensation), and the deal is cleared for
 *        replacement. Idempotent per deal; a late rule() is impossible because
 *        the escrow clears the arbitrator when slashed.
 *      - Assignment hooks callable ONLY by a genuine factory-deployed escrow:
 *        the matched EscrowFactoryV2 records isEscrow[escrow]=true at deploy
 *        (append-only) and the factory sets itself as this registry's auth in
 *        its own constructor. Registry + factory are a matched immutable pair.
 *
 *      Slashing is otherwise Phases B(partial)/C (AppealCourt overturn) — this
 *      contract will never have an owner or a human slash path.
 */
contract ArbitratorRegistry is ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ─── Immutable parameters ────────────────────────────────────────────────

    IERC20 public immutable STAKING_TOKEN; // USDC
    /// Stake multiple: stake * STAKE_MULTIPLE >= dealAmount for eligibility.
    uint256 public immutable STAKE_MULTIPLE;
    /// Minimum wait between requestUnbond() and withdraw() (e.g. 21 days).
    uint256 public immutable UNBONDING_DELAY;
    /// Time an arbitrator has to rule after being assigned a dispute.
    uint256 public immutable SLA_DURATION;
    /// Fraction of stake slashed on an SLA miss (e.g. 1000 = 10%).
    uint256 public immutable SLA_SLASH_BPS;
    /// Fraction of stake slashed on an appeal OVERTURN (e.g. 10000 = 100%, C-4).
    uint256 public immutable OVERTURN_SLASH_BPS;
    /// Minimum total stake to enter/stay in the draw list (F4: raises the cost
    /// of dust-sybil bloating of the panel-draw walk). 0 disables (tests only).
    uint256 public immutable MIN_STAKE;

    /// The matched factory (set ONCE by the deployer, post-deploy) AND the
    /// AppealCourt (also set once by the deployer). Ownerless post-bind:
    /// `deployer` is a one-shot bootstrap (records who deployed the registry)
    /// with no ongoing power — the only things it can ever do are bind the
    /// factory and the court once each, before any hook/slash can run.
    address public immutable deployer;
    IRegistryAuth public factory;
    address public court; // AppealCourt — sole caller of slashOnOverturn (C-5)

    // ─── State ───────────────────────────────────────────────────────────────

    struct Arbitrator {
        uint192 stake; // USDC, base units (packed with stakedSinceBlock: 1 slot)
        uint64 stakedSinceBlock; // v5 R5/R9: block the stake went 0 -> >0 (0 = not staked)
        uint256 pendingTotal; // v5 D5: sum of all open unbond tranches
        string chatPubkey; // for dispute-time CK encryption (Shamir rev 3)
    }

    /// @dev Historical free-stake checkpoint (anti-JIT-top-up): records an arbitrator's
    ///      free stake at the end of each block where `stake` or `pendingTotal` changed.
    struct StakeCheckpoint {
        uint64 blockNumber;
        uint192 freeStake;
    }

    /// v5 D5: each withdrawal request is its own tranche with its own clock.
    struct Tranche {
        uint256 amount;
        uint256 since;
    }

    /// Most open withdrawal tranches per arbitrator (bounds the withdraw loop).
    uint256 public constant MAX_TRANCHES = 8;

    mapping(address => Arbitrator) private _arbitrators;
    mapping(address => Tranche[]) private _tranches;
    mapping(address => StakeCheckpoint[]) private _stakeCheckpoints;
    /// v5 F3/R3: slash compensation a recipient couldn't receive (e.g. a token blocklist); pull via withdrawOwed.
    /// Audit note: sum(owed) is held on top of sum(stake) — slashes move stake into owed, never mint it.
    mapping(address => uint256) public owed;

    /// @dev Enumerable append-only arbitrator set (C-1) for panel draws.
    address[] private _arbList;
    mapping(address => uint256) private _arbIndex; // position + 1; 0 = absent

    /// @dev Open (assigned, unruled) disputes per arbitrator — gates unbonding.
    mapping(address => uint256) public openCases;

    struct Assignment {
        bool assigned;
        address arb;
        address escrow; // which escrow opened the case (slash authority scoping)
        address opener; // dispute opener — slash compensation recipient
        uint256 assignedAt; // SLA anchor
    }
    mapping(address => Assignment) private _assignments; // by deal address
    mapping(address => bool) public slashed; // per deal — idempotent slash

    // ─── Events (reputation read-model source) ───────────────────────────────

    event Staked(address indexed arb, uint256 amount, string chatPubkey);
    event ChatPubkeyUpdated(address indexed arb, string chatPubkey);
    event UnbondRequested(address indexed arb, uint256 amount, uint256 since);
    event Unbonded(address indexed arb, uint256 amount);
    event OwedCredited(address indexed to, uint256 amount);
    event OwedWithdrawn(address indexed to, uint256 amount);
    event Assigned(address indexed deal, address indexed arb, address escrow);
    event Resolved(address indexed deal, address indexed arb);
    event Slashed(address indexed deal, address indexed arb, uint256 amount, address opener);
    event OverturnSlashed(address indexed arb, uint256 amount);

    // ─── Constructor ─────────────────────────────────────────────────────────

    constructor(
        IERC20 _stakingToken,
        uint256 _stakeMultiple,
        uint256 _unbondingDelay,
        uint256 _slaDuration,
        uint256 _slaSlashBps,
        uint256 _overturnSlashBps,
        uint256 _minStake,
        address _deployer
    ) {
        require(address(_stakingToken) != address(0), "zero token");
        require(_stakeMultiple > 0, "zero multiple");
        require(_unbondingDelay > 0, "zero delay");
        require(_slaDuration > 0, "zero sla");
        require(_slaSlashBps > 0 && _slaSlashBps <= 10000, "bad slash");
        require(_overturnSlashBps > 0 && _overturnSlashBps <= 10000, "bad overturn");
        require(_minStake <= type(uint192).max, "min stake overflow");
        STAKING_TOKEN = _stakingToken;
        STAKE_MULTIPLE = _stakeMultiple;
        UNBONDING_DELAY = _unbondingDelay;
        SLA_DURATION = _slaDuration;
        SLA_SLASH_BPS = _slaSlashBps;
        OVERTURN_SLASH_BPS = _overturnSlashBps;
        MIN_STAKE = _minStake;
        // Explicit arg, not msg.sender: under a CREATE3 deploy the constructor
        // runs from an ephemeral proxy that can never call again — the one-shot
        // bind gate must name the real ops key. Semantics unchanged otherwise.
        require(_deployer != address(0), "zero deployer");
        deployer = _deployer;
    }

    /// @notice One-time auth binding: the DEPLOYER (recorded at construction)
    ///         binds the matched factory AFTER it is deployed. Gate prevents a
    ///         front-run of setFactory from hijacking the hook/slash auth
    ///         (Phase B review — MEDIUM-HIGH). Ownerless post-bind: the
    ///         deployer can do nothing else, ever. Reverts if already bound.
    function setFactory(address _factory) external {
        require(msg.sender == deployer, "not deployer");
        require(address(factory) == address(0), "locked");
        require(_factory != address(0), "zero");
        factory = IRegistryAuth(_factory);
    }

    /// @notice One-time court binding, same deployer-gated discipline as
    ///         setFactory (C-5). The court is the SOLE caller of slashOnOverturn,
    ///         so this gate is fund-critical: a front-run must not be able to
    ///         install a rogue court that slashes staked USDC. Ownerless
    ///         post-bind — reverts if already set.
    function setCourt(address _court) external {
        require(msg.sender == deployer, "not deployer");
        require(court == address(0), "locked");
        require(_court != address(0), "zero");
        court = _court;
    }

    // ─── Staking / registration ──────────────────────────────────────────────

    function stake(uint256 amount, string calldata chatPubkey) external nonReentrant {
        require(amount > 0, "zero");
        Arbitrator storage a = _arbitrators[msg.sender];
        uint256 newStake = uint256(a.stake) + amount;
        require(newStake <= type(uint192).max, "stake overflow");
        require(block.number <= type(uint64).max, "block overflow");
        // Enforce MIN_STAKE against post-stake FREE stake (not gross stake), blocking the
        // stake(MIN) -> requestUnbond(MIN) -> stake(1 wei) -> withdraw() sub-floor stub bloat vector.
        require(newStake >= a.pendingTotal + MIN_STAKE, "below min stake");
        if (a.stake == 0) {
            require(bytes(chatPubkey).length > 0, "no pubkey");
            a.chatPubkey = chatPubkey;
            // R5: the draw admits only arbitrators staked strictly before a deal's creation block.
            a.stakedSinceBlock = uint64(block.number);
            if (_arbIndex[msg.sender] == 0) {
                _arbList.push(msg.sender);
                _arbIndex[msg.sender] = _arbList.length;
            }
        }
        STAKING_TOKEN.safeTransferFrom(msg.sender, address(this), amount);
        a.stake = uint192(newStake);
        _writeStakeCheckpoint(msg.sender);
        emit Staked(msg.sender, amount, a.chatPubkey);
    }

    /// @dev F4: swap-and-pop an arb out of the draw list the moment their stake
    ///      hits 0 (full withdraw / slash-to-zero) so `_arbList` stays bounded by
    ///      arbs with skin in the game. Re-staking re-enters via `_arbIndex == 0`
    ///      in `stake()`. No-op when absent.
    function _removeFromList(address arb) internal {
        uint256 pos = _arbIndex[arb]; // position + 1
        if (pos == 0) return;
        uint256 lastIdx = _arbList.length - 1;
        address last = _arbList[lastIdx];
        if (pos - 1 != lastIdx) {
            _arbList[pos - 1] = last;
            _arbIndex[last] = pos;
        }
        _arbList.pop();
        _arbIndex[arb] = 0;
    }

    function setChatPubkey(string calldata chatPubkey) external {
        require(bytes(chatPubkey).length > 0, "no pubkey");
        require(_arbitrators[msg.sender].stake > 0, "not staked");
        _arbitrators[msg.sender].chatPubkey = chatPubkey;
        emit ChatPubkeyUpdated(msg.sender, chatPubkey);
    }

    // ─── Assignment hooks (escrow → registry; CEI-safe, escrow-authenticated) ─

    function _requireEscrow() internal view {
        require(address(factory) != address(0), "no factory");
        require(factory.isEscrow(msg.sender), "not escrow");
    }

    function _assign(address arb, address deal) internal {
        Assignment storage asg = _assignments[deal];
        require(!asg.assigned, "already assigned");
        openCases[arb] += 1;
        asg.assigned = true;
        asg.arb = arb;
        asg.escrow = msg.sender;
        asg.assignedAt = block.timestamp;
        emit Assigned(deal, arb, msg.sender);
    }

    /// @notice A dispute opened: record the case + the SLA anchor + the opener
    ///         (slash compensation recipient).
    function onDisputeOpened(address arb, address opener) external {
        _requireEscrow();
        Assignment storage asg = _assignments[msg.sender];
        asg.opener = opener;
        _assign(arb, msg.sender);
    }

    /// @notice An arbitrator was (re)assigned to an open dispute (mutual replace
    ///         while Disputed). Resets the SLA clock for the new arbitrator.
    function onAssigned(address arb, address deal) external {
        _requireEscrow();
        require(msg.sender == deal, "deal != escrow");
        _assign(arb, deal);
    }

    /// @notice A case resolved (ruled / mutually settled / slashed-and-cleared).
    ///         Guarded by assigned[deal] so an Active-only terminal path (no
    ///         dispute ever opened) NO-OPS — never underflows openCases.
    function onResolved(address arb, address deal) external {
        _requireEscrow();
        require(msg.sender == deal, "deal != escrow");
        Assignment storage asg = _assignments[deal];
        if (!asg.assigned) return; // no open case — no-op (underflow guard)
        require(asg.escrow == msg.sender, "wrong escrow");
        openCases[asg.arb] -= 1;
        delete _assignments[deal];
        emit Resolved(deal, arb);
    }

    // ─── SLA-timeout slash (permissionless via the escrow) ───────────────────

    /// @notice Slash an arbitrator who hasn't ruled SLA_DURATION after
    ///         assignment. Called by the escrow (its slashForTimeout) so the
    ///         escrow can also clear its arbitrator + return the fee pot. The
    ///         escrow's auth scopes this to the deal's own escrow.
    function slashTimeoutStake(address deal) external returns (uint256 slashedAmount) {
        _requireEscrow();
        Assignment storage asg = _assignments[deal];
        require(!slashed[deal], "already slashed");
        require(msg.sender == asg.escrow && asg.assigned, "not assigned");
        require(block.timestamp > asg.assignedAt + SLA_DURATION, "too early");

        address arb = asg.arb;
        address opener = asg.opener; // capture BEFORE delete (delete zeroes the struct)
        slashedAmount = (uint256(_arbitrators[arb].stake) * SLA_SLASH_BPS) / 10000;
        require(_arbitrators[arb].stake >= slashedAmount, "low stake");

        openCases[arb] -= 1;
        _arbitrators[arb].stake -= uint192(slashedAmount);
        _writeStakeCheckpoint(arb);
        delete _assignments[deal];
        slashed[deal] = true;

        if (_arbitrators[arb].stake == 0) _exit(arb);
        _payOrOwe(opener, slashedAmount);
        emit Slashed(deal, arb, slashedAmount, opener);
    }

    // ─── Panel locks (AppealCourt only, F3) ──────────────────────────────────

    /// @notice A panel was drawn for a case: lock every member's unbonding for
    ///         the life of the case (openCases++ each). Without this a drawn
    ///         member could requestUnbond mid-case and evade the overturn-slash
    ///         deterrent entirely — the 21d UNBONDING_DELAY was the only guard.
    function onPanelSeated(address[3] calldata panel, uint8 len) external {
        require(msg.sender == court, "not court");
        for (uint8 i = 0; i < len; i++) openCases[panel[i]] += 1;
    }

    /// @notice The case turned terminal (settled or dismissed): release the
    ///         drawn members. The court pairs this 1:1 with onPanelSeated via
    ///         its per-case `panelCleared` flag, so no underflow is reachable.
    function onPanelCleared(address[3] calldata panel, uint8 len) external {
        require(msg.sender == court, "not court");
        for (uint8 i = 0; i < len; i++) openCases[panel[i]] -= 1;
    }

    // ─── Overturn slash (AppealCourt only) ───────────────────────────────────

    /// @notice Slash OVERTURN_SLASH_BPS of an arbitrator's stake on an appeal
    ///         overturn. Callable ONLY by the bound court (C-5). Proceeds are
    ///         transferred to the court (msg.sender), which pays the appeal
    ///         panel. CEI: stake reduced before the transfer. `amount <= stake`
    ///         always (BPS <= 10000), so no underflow. Reputation read-model
    ///         emits OverturnSlashed. (If the arb has a pending unbond, the
    ///         UNBONDING_DELAY is sized to outlast the 48h appeal window so the
    ///         slash lands before any withdrawal completes.)
    function slashOnOverturn(address arb) external returns (uint256 amount) {
        require(msg.sender == court, "not court");
        amount = (uint256(_arbitrators[arb].stake) * OVERTURN_SLASH_BPS) / 10000;
        if (amount == 0) return 0; // F8: nothing at stake: no transfer
        _arbitrators[arb].stake -= uint192(amount);
        _writeStakeCheckpoint(arb);
        if (_arbitrators[arb].stake == 0) _exit(arb);
        STAKING_TOKEN.safeTransfer(msg.sender, amount); // the court itself
        emit OverturnSlashed(arb, amount);
    }

    // ─── Unbonding (blocked while any case is open) ──────────────────────────

    /// @notice v5 D5: queue a withdrawal tranche. After every open tranche the remaining stake must stay at
    ///         least MIN_STAKE, or be exactly 0 (full exit) — F4: no sub-floor stubs in the draw list.
    function requestUnbond(uint256 amount) external {
        require(openCases[msg.sender] == 0, "open cases");
        Arbitrator storage a = _arbitrators[msg.sender];
        require(amount > 0 && a.pendingTotal + amount <= a.stake, "bad amount");
        uint256 remaining = uint256(a.stake) - a.pendingTotal - amount;
        require(remaining == 0 || remaining >= MIN_STAKE, "leave min or all");
        require(_tranches[msg.sender].length < MAX_TRANCHES, "too many tranches");
        _tranches[msg.sender].push(Tranche({amount: amount, since: block.timestamp}));
        a.pendingTotal += amount;
        _writeStakeCheckpoint(msg.sender);
        emit UnbondRequested(msg.sender, amount, block.timestamp);
    }

    /// @notice Pay every matured tranche (UNBONDING_DELAY passed) while no case is open. Each payout is capped
    ///         to the current stake: a slash may legitimately have beaten the exit (C-REV-2).
    function withdraw() external nonReentrant {
        require(openCases[msg.sender] == 0, "open cases");
        Arbitrator storage a = _arbitrators[msg.sender];
        Tranche[] storage ts = _tranches[msg.sender];
        uint256 paid;
        uint256 removed;
        uint256 i;
        while (i < ts.length) {
            if (block.timestamp < ts[i].since + UNBONDING_DELAY) {
                i++;
                continue;
            }
            uint256 amt = ts[i].amount;
            a.pendingTotal -= amt;
            uint256 pay = amt > a.stake ? uint256(a.stake) : amt;
            a.stake -= uint192(pay);
            paid += pay;
            ts[i] = ts[ts.length - 1]; // swap-pop; re-examine index i
            ts.pop();
            removed++;
        }
        require(removed > 0, "nothing matured");
        // If a prior slash left a sub-floor residual after all unbond tranches matured, sweep it cleanly
        // so zero sub-MIN_STAKE stubs remain in `_arbList`.
        if (a.stake > 0 && a.stake < MIN_STAKE && ts.length == 0) {
            paid += uint256(a.stake);
            a.stake = 0;
        }
        if (a.stake == 0) _exit(msg.sender);
        _writeStakeCheckpoint(msg.sender);
        if (paid > 0) STAKING_TOKEN.safeTransfer(msg.sender, paid);
        emit Unbonded(msg.sender, paid);
    }

    /// @dev Record `arb`'s current free stake at `block.number`, coalescing same-block writes and
    ///      skipping no-op cross-block pushes when freeStake is unchanged.
    function _writeStakeCheckpoint(address arb) internal {
        uint256 free = freeStakeOf(arb);
        require(block.number <= type(uint64).max, "block overflow");
        require(free <= type(uint192).max, "stake overflow");
        StakeCheckpoint[] storage cps = _stakeCheckpoints[arb];
        uint256 len = cps.length;
        if (len > 0 && cps[len - 1].blockNumber == uint64(block.number)) {
            cps[len - 1].freeStake = uint192(free);
            return;
        }
        if (len > 0 && cps[len - 1].freeStake == uint192(free)) return;
        cps.push(StakeCheckpoint({blockNumber: uint64(block.number), freeStake: uint192(free)}));
    }

    /// @dev Stake reached 0: leave the draw list, forget staking block, and clear any stale unbond tranches
    ///      (e.g. from a slash-to-zero while tranches were pending) so a later stake starts completely fresh.
    function _exit(address arb) internal {
        _removeFromList(arb);
        _arbitrators[arb].stakedSinceBlock = 0;
        if (_arbitrators[arb].pendingTotal != 0) {
            _arbitrators[arb].pendingTotal = 0;
            delete _tranches[arb];
        }
    }

    /// @dev F3/R3: never let a recipient's blocklist revert a slash; park it for withdrawOwed.
    function _payOrOwe(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (!STAKING_TOKEN.trySafeTransfer(to, amount)) {
            owed[to] += amount;
            emit OwedCredited(to, amount);
        }
    }

    function withdrawOwed() external nonReentrant {
        uint256 amount = owed[msg.sender];
        require(amount > 0, "nothing owed");
        owed[msg.sender] = 0;
        STAKING_TOKEN.safeTransfer(msg.sender, amount);
        emit OwedWithdrawn(msg.sender, amount);
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    /// @notice F1: eligibility counts only stake NOT queued for withdrawal.
    function isEligible(address arb, uint256 dealAmount) public view returns (bool) {
        if (dealAmount == 0) return true;
        return freeStakeOf(arb) >= _minStakeRequired(dealAmount);
    }

    function freeStakeOf(address arb) public view returns (uint256) {
        Arbitrator storage a = _arbitrators[arb];
        return a.stake > a.pendingTotal ? uint256(a.stake) - a.pendingTotal : 0;
    }

    function stakedSinceBlockOf(address arb) external view returns (uint256) {
        return _arbitrators[arb].stakedSinceBlock;
    }

    /// @notice Historical free stake of `arb` strictly before `blockNum` (i.e., at block `blockNum - 1`).
    ///         Returns 0 if `blockNum == 0` or `arb` had no checkpoint strictly before `blockNum`.
    function freeStakeBeforeBlock(address arb, uint256 blockNum) public view returns (uint256) {
        if (blockNum == 0) return 0;
        StakeCheckpoint[] storage cps = _stakeCheckpoints[arb];
        uint256 len = cps.length;
        if (len == 0) return 0;
        if (cps[len - 1].blockNumber < blockNum) return cps[len - 1].freeStake;
        if (cps[0].blockNumber >= blockNum) return 0;
        uint256 lo = 0;
        uint256 hi = len - 1;
        while (lo + 1 < hi) {
            uint256 mid = (lo + hi) >> 1;
            if (cps[mid].blockNumber < blockNum) {
                lo = mid;
            } else {
                hi = mid;
            }
        }
        return cps[lo].freeStake;
    }

    /// @notice Effective stake usable for a deal created at `createdAtBlock`: enforces the
    ///         strict `stakedSinceBlock < createdAtBlock` gate and returns the minimum of
    ///         current free stake (respects post-creation slashes/unbonds) and historical free
    ///         stake strictly before `createdAtBlock` (blocks JIT staking and $50 pre-park top-ups).
    function effectiveStakeBefore(address arb, uint256 createdAtBlock) public view returns (uint256) {
        uint64 since = _arbitrators[arb].stakedSinceBlock;
        if (since == 0 || since >= createdAtBlock) return 0;
        uint256 currentFree = freeStakeOf(arb);
        if (currentFree == 0) return 0;
        uint256 histFree = freeStakeBeforeBlock(arb, createdAtBlock);
        return currentFree < histFree ? currentFree : histFree;
    }

    /// @notice v5 B (hardened): single arbitrator selection via Rendezvous / HRW hashing
    ///         (`min keccak256(seed, c)` over all eligible candidates), or address(0).
    ///         Uniform per eligible address given an unbiased seed and fixed eligible set;
    ///         immune to list-order bias, `arbCount()` grinding, JIT staking, pre-park top-ups,
    ///         and post-`drawBlock` selective top-up re-entry.
    function drawEligible(
        bytes32 seed,
        uint256 dealAmount,
        address buyer,
        address seller,
        uint256 createdAtBlock,
        uint256 drawBlock
    ) external view returns (address best) {
        require(createdAtBlock > 0 && createdAtBlock <= block.number, "bad createdAtBlock");
        require(drawBlock <= block.number, "bad drawBlock");
        uint256 n = _arbList.length;
        if (n == 0) return address(0);
        uint256 minStakeReq = _minStakeRequired(dealAmount);
        uint256 bestScore;
        for (uint256 i = 0; i < n; i++) {
            address c = _arbList[i];
            if (!_drawable(c, minStakeReq, buyer, seller, address(0), createdAtBlock, drawBlock)) continue;
            uint256 score = uint256(keccak256(abi.encode(seed, c)));
            if (best == address(0) || score < bestScore || (score == bestScore && c < best)) {
                best = c;
                bestScore = score;
            }
        }
    }

    /// @notice Hardened 3-arbitrator panel draw via Rendezvous / HRW hashing: selects the 3 distinct
    ///         eligible arbitrators with the lowest `keccak256(seed, c)` scores. Enforces strict
    ///         pre-`createdAtBlock` AND pre-`drawBlock` historical free-stake checkpoints, eliminates
    ///         contiguous-index clustering, and is invariant to `arbCount()` and `_arbList` order.
    function drawPanel(
        bytes32 seed,
        uint256 dealAmount,
        address buyer,
        address seller,
        address excludeArb,
        uint256 createdAtBlock,
        uint256 drawBlock
    ) external view returns (address[3] memory panel, uint8 len) {
        require(createdAtBlock > 0 && createdAtBlock <= block.number, "bad createdAtBlock");
        require(drawBlock <= block.number, "bad drawBlock");
        uint256 n = _arbList.length;
        if (n == 0) return (panel, 0);
        uint256 minStakeReq = _minStakeRequired(dealAmount);
        uint256[3] memory bestScores;
        for (uint256 i = 0; i < n; i++) {
            address c = _arbList[i];
            if (!_drawable(c, minStakeReq, buyer, seller, excludeArb, createdAtBlock, drawBlock)) continue;
            uint256 score = uint256(keccak256(abi.encode(seed, c)));
            if (len == 0) {
                panel[0] = c;
                bestScores[0] = score;
                len = 1;
            } else if (score < bestScores[0] || (score == bestScores[0] && c < panel[0])) {
                panel[2] = panel[1];
                bestScores[2] = bestScores[1];
                panel[1] = panel[0];
                bestScores[1] = bestScores[0];
                panel[0] = c;
                bestScores[0] = score;
                if (len < 3) len++;
            } else if (len < 2 || score < bestScores[1] || (score == bestScores[1] && c < panel[1])) {
                panel[2] = panel[1];
                bestScores[2] = bestScores[1];
                panel[1] = c;
                bestScores[1] = score;
                if (len < 3) len++;
            } else if (len < 3 || score < bestScores[2] || (score == bestScores[2] && c < panel[2])) {
                panel[2] = c;
                bestScores[2] = score;
                if (len < 3) len++;
            }
        }
    }

    function _minStakeRequired(uint256 dealAmount) internal view returns (uint256) {
        if (dealAmount == 0) return 1;
        return (dealAmount - 1) / STAKE_MULTIPLE + 1;
    }

    function _drawable(
        address c,
        uint256 minStakeReq,
        address buyer,
        address seller,
        address excludeArb,
        uint256 createdAtBlock,
        uint256 drawBlock
    ) internal view returns (bool) {
        if (c == buyer || c == seller || c == excludeArb) return false;
        Arbitrator storage a = _arbitrators[c];
        // Fast single-slot reject: staked strictly before deal creation AND total stake >= required.
        uint64 since = a.stakedSinceBlock;
        uint192 totalStake = a.stake;
        if (since == 0 || since >= createdAtBlock || totalStake < minStakeReq) return false;
        uint256 pending = a.pendingTotal;
        if (totalStake <= pending || uint256(totalStake) - pending < minStakeReq) return false;
        if (freeStakeBeforeBlock(c, createdAtBlock) < minStakeReq) return false;
        // Also require eligibility strictly before `drawBlock` (blocks post-drawBlock selective top-up re-entry).
        if (drawBlock > createdAtBlock && freeStakeBeforeBlock(c, drawBlock) < minStakeReq) return false;
        return true;
    }

    function stakeOf(address arb) external view returns (uint256) {
        return _arbitrators[arb].stake;
    }

    function chatPubkeyOf(address arb) external view returns (string memory) {
        return _arbitrators[arb].chatPubkey;
    }

    /// @notice Total queued for withdrawal and the oldest tranche's request time (v4-compatible shape).
    function pendingUnbondOf(address arb) external view returns (uint256 total, uint256 oldestSince) {
        Tranche[] storage ts = _tranches[arb];
        for (uint256 i = 0; i < ts.length; i++) if (oldestSince == 0 || ts[i].since < oldestSince) oldestSince = ts[i].since;
        return (_arbitrators[arb].pendingTotal, oldestSince);
    }

    /// @notice Every open withdrawal tranche (amount, request time). Order changes as tranches are paid.
    function pendingTranches(address arb) external view returns (uint256[] memory amounts, uint256[] memory sinces) {
        Tranche[] storage ts = _tranches[arb];
        amounts = new uint256[](ts.length);
        sinces = new uint256[](ts.length);
        for (uint256 i = 0; i < ts.length; i++) {
            amounts[i] = ts[i].amount;
            sinces[i] = ts[i].since;
        }
    }

    function assignmentOf(address deal)
        external
        view
        returns (bool assigned, address arb, address escrow, address opener, uint256 assignedAt)
    {
        Assignment storage a = _assignments[deal];
        return (a.assigned, a.arb, a.escrow, a.opener, a.assignedAt);
    }

    // ─── Enumerable arb set (C-1: panel draws) ───────────────────────────────

    function arbCount() external view returns (uint256) {
        return _arbList.length;
    }

    function arbAt(uint256 i) external view returns (address) {
        return _arbList[i];
    }
}
