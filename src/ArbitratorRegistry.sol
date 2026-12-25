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

/// @dev Minimal view interface on authenticated escrows used to scope slashes
///      and concurrent stake reservations to the deal's value (v5.2 C-01/L-03).
interface IEscrowDealInfo {
    function dealAmount() external view returns (uint256);
}

/**
 * @title ArbitratorRegistry — v5.2 (staked, anonymous, permissionless)
 * @notice Ownerless, immutable, no upgrade, no selfdestruct, no admin, no drain
 *         path. Arbitrators bond USDC and register a pseudonymous address +
 *         chat pubkey; eligibility for a deal of `dealAmount` is
 *         `freeStake * STAKE_MULTIPLE >= dealAmount` and `freeStake >= MIN_STAKE`.
 *
 * @dev v5.2 security hardenings:
 *      - DEAL-SCOPED SLASHING (C-01): both SLA-timeout and appeal-overturn
 *        slashes compute their base against `min(stake, _minStakeRequired(dealAmount))`
 *        and cap the slash at `dealAmount`, so high-stake arbitrators servicing
 *        small deals never risk their global bond on micro-deals.
 *      - CONCURRENT EXPOSURE RESERVATION (L-03): active assignments and seated
 *        court panels reserve `_minStakeRequired(dealAmount)` in `lockedStake[arb]`,
 *        deducted from `freeStakeOf(arb)` for current eligibility/draw checks
 *        without polluting historical anti-JIT unbonded checkpoints.
 *      - SUB-FLOOR PRUNING & BOUNDED DRAW WALK (M-03): `_minStakeRequired`
 *        enforces `MIN_STAKE`, `_arbList` is capped at `MAX_ARBITRATORS = 512`
 *        (well below EIP-7825's 16.77M per-tx gas cap), and slashed sub-floor
 *        arbitrators are pruned from `_arbList` once `openCases == 0` while
 *        keeping any remaining funds subject to `UNBONDING_DELAY`.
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
    /// Fraction of deal-tier stake slashed on an SLA miss (e.g. 1000 = 10%).
    uint256 public immutable SLA_SLASH_BPS;
    /// Fraction of deal-tier stake slashed on an appeal OVERTURN (e.g. 5000 = 50%).
    uint256 public immutable OVERTURN_SLASH_BPS;
    /// Minimum free stake to enter/stay in the draw list and remain eligible. 0 disables (tests only).
    uint256 public immutable MIN_STAKE;

    /// Most open withdrawal tranches per arbitrator (bounds the withdraw loop).
    uint256 public constant MAX_TRANCHES = 8;
    /// Hard upper bound on enumerable `_arbList` entries so `drawEligible` / `drawPanel`
    /// always execute comfortably under Ethereum's EIP-7825 16.77M transaction gas limit.
    uint256 public constant MAX_ARBITRATORS = 512;

    /// The matched factory (set ONCE by the deployer, post-deploy) AND the
    /// AppealCourt (also set once by the deployer). Ownerless post-bind.
    address public immutable deployer;
    IRegistryAuth public factory;
    address public court; // AppealCourt — sole caller of slashOnOverturn (C-5)

    // ─── State ───────────────────────────────────────────────────────────────

    struct Arbitrator {
        uint192 stake; // USDC, base units (packed with stakedSinceBlock: 1 slot)
        uint64 stakedSinceBlock; // v5 R5/R9: block the arb entered active list (0 = not listed)
        uint256 pendingTotal; // v5 D5: sum of all open unbond tranches
        string chatPubkey; // for dispute-time CK encryption (Shamir rev 3)
    }

    /// @dev Historical unbonded-stake checkpoint (anti-JIT-top-up): records an arbitrator's
    ///      unbonded stake (`stake - pendingTotal`) at the end of each block where it changed.
    struct StakeCheckpoint {
        uint64 blockNumber;
        uint192 freeStake;
    }

    /// v5 D5: each withdrawal request is its own tranche with its own clock.
    struct Tranche {
        uint256 amount;
        uint256 since;
    }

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
    ///      Note (L-03 / anti-pool-starvation): active cases lock unbonding/withdrawal
    ///      (`openCases > 0`) without depleting `freeStakeOf`, so an attacker opening
    ///      concurrent self-disputes cannot starve legitimate deals of eligible referees.
    mapping(address => uint256) public openCases;

    struct Assignment {
        bool assigned;
        address arb;
        address escrow; // which escrow opened the case (slash authority scoping)
        address opener; // dispute opener — slash compensation recipient
        uint256 assignedAt; // SLA anchor
        uint256 dealAmount; // v5.2 C-01: deal value scoping SLA slash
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
        require(_deployer != address(0), "zero deployer");
        deployer = _deployer;
    }

    /// @notice One-time auth binding: the DEPLOYER binds the matched factory.
    function setFactory(address _factory) external {
        require(msg.sender == deployer, "not deployer");
        require(address(factory) == address(0), "locked");
        require(_factory != address(0), "zero");
        factory = IRegistryAuth(_factory);
    }

    /// @notice One-time court binding, same deployer-gated discipline as setFactory (C-5).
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
        // Enforce MIN_STAKE against post-stake unbonded stake (not gross stake), blocking sub-floor stub bloat.
        require(newStake >= a.pendingTotal + MIN_STAKE, "below min stake");
        if (a.stake == 0) {
            require(bytes(chatPubkey).length > 0, "no pubkey");
            a.chatPubkey = chatPubkey;
        } else if (bytes(chatPubkey).length > 0) {
            a.chatPubkey = chatPubkey;
        }
        // Enter (or re-enter after a sub-floor slash prune) the active draw list.
        if (_arbIndex[msg.sender] == 0) {
            require(_arbList.length < MAX_ARBITRATORS, "registry full");
            a.stakedSinceBlock = uint64(block.number);
            _arbList.push(msg.sender);
            _arbIndex[msg.sender] = _arbList.length;
        }
        STAKING_TOKEN.safeTransferFrom(msg.sender, address(this), amount);
        a.stake = uint192(newStake);
        _writeStakeCheckpoint(msg.sender);
        emit Staked(msg.sender, amount, a.chatPubkey);
    }

    /// @dev F4: swap-and-pop an arb out of the draw list when their stake hits 0
    ///      or is pruned sub-floor after a slash.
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

    /// @dev v5.2 M-03: if a slash dropped an arbitrator's gross stake below MIN_STAKE,
    ///      unlist them once all their open cases clear so sub-floor stubs cannot occupy
    ///      `_arbList` slots. Remaining tokens stay subject to `UNBONDING_DELAY` (no instant exit bypass).
    function _pruneIfSubFloor(address arb) internal {
        if (MIN_STAKE == 0 || openCases[arb] != 0) return;
        Arbitrator storage a = _arbitrators[arb];
        if (a.stake > 0 && a.stake < MIN_STAKE) {
            _removeFromList(arb);
            a.stakedSinceBlock = 0;
        }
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
        uint256 dealAmt = IEscrowDealInfo(deal).dealAmount();
        openCases[arb] += 1;
        asg.assigned = true;
        asg.arb = arb;
        asg.escrow = msg.sender;
        asg.assignedAt = block.timestamp;
        asg.dealAmount = dealAmt;
        emit Assigned(deal, arb, msg.sender);
    }

    /// @notice A dispute opened: record the case + the SLA anchor + the opener.
    function onDisputeOpened(address arb, address opener) external {
        _requireEscrow();
        Assignment storage asg = _assignments[msg.sender];
        asg.opener = opener;
        _assign(arb, msg.sender);
    }

    /// @notice An arbitrator was (re)assigned to an open dispute (legacy mutual replace).
    function onAssigned(address arb, address deal) external {
        _requireEscrow();
        require(msg.sender == deal, "deal != escrow");
        _assign(arb, deal);
    }

    /// @notice A case resolved (ruled / mutually settled / slashed-and-cleared).
    ///         Guarded by assigned[deal] so an Active-only terminal path NO-OPS.
    function onResolved(address arb, address deal) external {
        _requireEscrow();
        require(msg.sender == deal, "deal != escrow");
        Assignment storage asg = _assignments[deal];
        if (!asg.assigned) return; // no open case — no-op (underflow guard)
        require(asg.escrow == msg.sender, "wrong escrow");
        address assignedArb = asg.arb;
        openCases[assignedArb] -= 1;
        delete _assignments[deal];
        _pruneIfSubFloor(assignedArb);
        emit Resolved(deal, arb);
    }

    // ─── SLA-timeout slash (permissionless via the escrow) ───────────────────

    /// @notice Slash an arbitrator who hasn't ruled SLA_DURATION after assignment.
    ///         v5.2 C-01: slash base is capped to `_minStakeRequired(dealAmount)`
    ///         and total compensation is capped to `dealAmount`.
    function slashTimeoutStake(address deal) external returns (uint256 slashedAmount) {
        _requireEscrow();
        Assignment storage asg = _assignments[deal];
        require(!slashed[deal], "already slashed");
        require(msg.sender == asg.escrow && asg.assigned, "not assigned");
        require(block.timestamp > asg.assignedAt + SLA_DURATION, "too early");

        address arb = asg.arb;
        address opener = asg.opener; // capture BEFORE delete
        uint256 dealAmt = asg.dealAmount;

        uint256 stakeAtRisk = _minStakeRequired(dealAmt);
        uint256 currentStake = _arbitrators[arb].stake;
        uint256 base = currentStake < stakeAtRisk ? currentStake : stakeAtRisk;
        slashedAmount = (base * SLA_SLASH_BPS) / 10000;
        if (dealAmt > 0 && slashedAmount > dealAmt) slashedAmount = dealAmt;
        require(currentStake >= slashedAmount, "low stake");

        openCases[arb] -= 1;
        _arbitrators[arb].stake -= uint192(slashedAmount);
        _writeStakeCheckpoint(arb);
        delete _assignments[deal];
        slashed[deal] = true;

        if (_arbitrators[arb].stake == 0) _exit(arb);
        else _pruneIfSubFloor(arb);
        _payOrOwe(opener, slashedAmount);
        emit Slashed(deal, arb, slashedAmount, opener);
    }

    // ─── Panel locks (AppealCourt only, F3 + L-03) ───────────────────────────

    /// @notice A panel was drawn for a case: lock every member's unbonding for the life of the case.
    function onPanelSeated(address[3] calldata panel, uint8 len) external {
        require(msg.sender == court, "not court");
        for (uint8 i = 0; i < len; i++) {
            openCases[panel[i]] += 1;
        }
    }

    /// @notice The case turned terminal (settled, dismissed, or cancelled on mutual exit):
    ///         release the drawn members' `openCases`.
    function onPanelCleared(address[3] calldata panel, uint8 len) external {
        require(msg.sender == court, "not court");
        for (uint8 i = 0; i < len; i++) {
            openCases[panel[i]] -= 1;
            _pruneIfSubFloor(panel[i]);
        }
    }

    // ─── Overturn slash (AppealCourt only) ───────────────────────────────────

    /// @notice Slash OVERTURN_SLASH_BPS of an arbitrator's deal-committed stake on a
    ///         material appeal overturn (v5.2 C-01). Callable ONLY by the bound court (C-5).
    function slashOnOverturn(address arb, uint256 dealAmount) external returns (uint256 amount) {
        require(msg.sender == court, "not court");
        uint256 stakeAtRisk = _minStakeRequired(dealAmount);
        uint256 currentStake = _arbitrators[arb].stake;
        uint256 base = currentStake < stakeAtRisk ? currentStake : stakeAtRisk;
        amount = (base * OVERTURN_SLASH_BPS) / 10000;
        if (dealAmount > 0 && amount > dealAmount) amount = dealAmount;
        if (amount == 0) return 0; // F8: nothing at stake: no transfer
        _arbitrators[arb].stake -= uint192(amount);
        _writeStakeCheckpoint(arb);
        if (_arbitrators[arb].stake == 0) _exit(arb);
        else _pruneIfSubFloor(arb);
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
        // so zero sub-MIN_STAKE stubs remain.
        if (a.stake > 0 && a.stake < MIN_STAKE && ts.length == 0) {
            paid += uint256(a.stake);
            a.stake = 0;
        }
        if (a.stake == 0) _exit(msg.sender);
        _writeStakeCheckpoint(msg.sender);
        if (paid > 0) STAKING_TOKEN.safeTransfer(msg.sender, paid);
        emit Unbonded(msg.sender, paid);
    }

    /// @dev Record `arb`'s current unbonded stake (`stake - pendingTotal`) at `block.number`,
    ///      coalescing same-block writes and skipping no-op cross-block pushes when unchanged.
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

    /// @dev Stake reached 0: leave the draw list, forget staking block, and clear any stale unbond tranches.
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

    /// @notice F1 + M-03: eligibility counts only stake NOT queued for withdrawal, floored at MIN_STAKE.
    function isEligible(address arb, uint256 dealAmount) public view returns (bool) {
        if (dealAmount == 0) return MIN_STAKE == 0 || freeStakeOf(arb) >= MIN_STAKE;
        return freeStakeOf(arb) >= _minStakeRequired(dealAmount);
    }

    function freeStakeOf(address arb) public view returns (uint256) {
        Arbitrator storage a = _arbitrators[arb];
        return a.stake > a.pendingTotal ? uint256(a.stake) - a.pendingTotal : 0;
    }

    function stakedSinceBlockOf(address arb) external view returns (uint256) {
        return _arbitrators[arb].stakedSinceBlock;
    }

    /// @notice Historical unbonded stake of `arb` strictly before `blockNum` (i.e., at block `blockNum - 1`).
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
    ///         current free stake (respects post-creation slashes, unbonds, and concurrent case locks)
    ///         and historical unbonded stake strictly before `createdAtBlock`.
    function effectiveStakeBefore(address arb, uint256 createdAtBlock) public view returns (uint256) {
        uint64 since = _arbitrators[arb].stakedSinceBlock;
        if (since == 0 || since >= createdAtBlock) return 0;
        uint256 currentFree = freeStakeOf(arb);
        if (currentFree == 0) return 0;
        uint256 histFree = freeStakeBeforeBlock(arb, createdAtBlock);
        return currentFree < histFree ? currentFree : histFree;
    }

    /// @notice Single arbitrator selection via Rendezvous / HRW hashing.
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

    /// @notice Hardened 3-arbitrator panel draw via Rendezvous / HRW hashing.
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

    function _minStakeRequired(uint256 dealAmount) internal view returns (uint256 req) {
        req = dealAmount == 0 ? 1 : (dealAmount - 1) / STAKE_MULTIPLE + 1;
        if (req < MIN_STAKE) req = MIN_STAKE;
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
        uint64 since = a.stakedSinceBlock;
        uint192 totalStake = a.stake;
        if (since == 0 || since >= createdAtBlock || totalStake < minStakeReq) return false;
        uint256 pending = a.pendingTotal;
        if (totalStake <= pending || uint256(totalStake) - pending < minStakeReq) return false;
        if (freeStakeBeforeBlock(c, createdAtBlock) < minStakeReq) return false;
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
