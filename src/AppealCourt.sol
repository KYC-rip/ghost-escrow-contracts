// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ArbitratorRegistry} from "./ArbitratorRegistry.sol";

/// @dev F8 / v5.2: the exact surface the court needs from ANY escrow template.
interface IEscrowCourtHooks {
    function buyer() external view returns (address);
    function seller() external view returns (address);
    function dealAmount() external view returns (uint256);
    function createdAtBlock() external view returns (uint256);
    function token() external view returns (address);
    function applyFirstRuling(
        address p0, address p1, address p2, uint256 buyerAmount, uint256 sellerAmount, bytes32 rationaleHash
    ) external;
    function settleAppealUphold() external;
    function settleAppealOverturn(
        uint256 buyerAmount, uint256 sellerAmount, bytes32 rationaleHash, bool slashArb
    ) external;
    /// v5 D4: credit the keeper tip to whoever made a successful drawPanel / dismiss call.
    function creditKeeperTip(address keeper) external;
}

/**
 * @title AppealCourt — Arbitrator Model v2 (v5.2 hardened)
 * @notice Ownerless, immutable, no admin, no drain. Hosts high-value / escalated
 *         first-ruling panels and appeal panels. Holds appeal bonds (and,
 *         transiently, overturn-slash proceeds) and distributes them per the
 *         incentive-compatible mechanism:
 *         - panel majority (2/3) upholds the exact ruling → appellant forfeits
 *           the bond to the panel; original ruling stands.
 *         - panel majority shifts the ruling by >= OVERTURN_THRESHOLD_BPS (10%
 *           of dealAmount) IN FAVOR OF THE APPELLANT (`challenger`) → the
 *           original arb is slashed on their deal-tier stake (`slashOnOverturn`),
 *           the escrow re-settles per the panel split + rationale, the appellant's
 *           bond is refunded in full, and slash proceeds go to the panel.
 *         - panel majority shifts the ruling by < 10% of dealAmount OR makes the
 *           appellant worse off → the escrow settles per the panel's split +
 *           rationale, the original arb is NOT slashed (keeps their fee), and
 *           the appellant's bond goes to the panel (eliminating 1-wei slash
 *           bounties and perverse losing-appeal bond refunds, H-03).
 */
contract AppealCourt is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant DRAW_DELAY = 4;
    uint256 public constant PANEL_SIZE = 3;
    /// v5.2 M-02: cap horizon misses on panel draws (matching GhostEscrow's MAX_REARMS).
    uint8 public constant MAX_REARMS = 2;
    /// v5.2 H-03: minimum directional gain (in bps of dealAmount) in the appellant's favor
    /// required to trigger an overturn slash and refund the appellant's bond.
    uint256 public constant OVERTURN_THRESHOLD_BPS = 1000;

    ArbitratorRegistry public immutable registry;
    IERC20 public immutable STAKING_TOKEN;

    enum Outcome { None, Uphold, Overturn }

    struct Case {
        bool active;
        bool isAppeal; // false = high-value / escalated first-ruling panel
        uint8 stage; // 0 = first ruling, 1 = appeal panel (FINAL)
        address originalArb; // arb whose ruling is challenged (single-arb appeals) / excluded arb
        address[3] challengedArbs; // who gets slashed on overturn (len 1)
        uint8 challengedLen;
        address challenger; // appellant (appeals) / 0 (first-ruling)
        uint256 bond; // appeal bond (0 for first-ruling)
        uint256 drawBlock; // C-1 future block
        uint256 requestedAt; // request timestamp — not-drawn (pool-too-small) timeout anchor
        uint8 rearms; // v5.2 M-02: missed-horizon re-arm counter
        bool exhausted; // v5.2 M-02: true after MAX_REARMS+1 horizon misses (immediately dismissable)
        bool drawn;
        address[3] panel;
        uint8 panelLen;
        uint256 drawDeadline; // no-majority timeout anchor (SLA_DURATION)
        bool settled;
        bool panelCleared; // F3: onPanelSeated/onPanelCleared paired exactly once
        // votes (a member's latest vote; re-vote overwrites)
        address[3] voters;
        uint256[3] voteB;
        uint256[3] voteS;
        uint8 voteCount;
        // majority rule
        uint256 rulingBuyer;
        uint256 rulingSeller;
        bytes32 rulingRationale;
        uint256 origBuyer; // the ruling being challenged (appeals)
        uint256 origSeller;
        uint256 slashedForPanel; // overturn: slash proceeds destined for the panel
    }

    mapping(address => Case) internal cases; // by deal (escrow) address

    event PanelRequested(address indexed deal, bool isAppeal, uint256 drawBlock);
    event PanelExhausted(address indexed deal);
    event PanelCancelled(address indexed deal, bool wasDrawn);
    event PanelDrawn(address indexed deal, address[3] panel);
    event PanelVoted(address indexed deal, address member, uint256 buyerAmount, uint256 sellerAmount);
    event AppealResolved(address indexed deal, Outcome outcome, uint256 panelPayout, uint256 appellantRefund);
    event FirstRulingApplied(address indexed deal);
    event OwedCredited(address indexed to, uint256 amount);
    event OwedTokenCredited(address indexed token, address indexed to, uint256 amount);
    event OwedWithdrawn(address indexed to, uint256 amount);
    event OwedTokenWithdrawn(address indexed token, address indexed to, uint256 amount);

    /// v5.3: per-token pull fallback for panel pay / bond refunds a recipient couldn't receive
    /// (e.g. USDC or USDT blocklist) so multi-token appeal bonds are strictly isolated per token.
    mapping(IERC20 => mapping(address => uint256)) public owedByToken;

    /// @notice Backwards-compatible view returning STAKING_TOKEN owed balance.
    function owed(address who) external view returns (uint256) {
        return owedByToken[STAKING_TOKEN][who];
    }

    constructor(ArbitratorRegistry _registry) {
        require(address(_registry) != address(0), "zero registry");
        registry = _registry;
        STAKING_TOKEN = _registry.STAKING_TOKEN();
    }

    // ─── Panel request (called by the escrow) ────────────────────────────────

    /// @notice High-value / escalated first-ruling panel (C-2). No bond.
    function prepareFirstPanel(address deal, address arb) external {
        require(msg.sender == deal, "deal != escrow");
        _requireEscrow(deal); // F2: only factory-deployed clones open cases
        _request(deal, false, arb, address(0), 0);
    }

    /// @notice Appeal: escrow.appeal() transfers the appeal bond here and calls
    ///         this with the ruling being challenged.
    function onAppeal(
        address deal,
        address originalArb,
        address challenger,
        uint256 bond,
        uint256 origBuyer,
        uint256 origSeller
    ) external {
        require(msg.sender == deal, "deal != escrow");
        _requireEscrow(deal); // F2
        require(bond > 0, "no bond");
        _request(deal, true, originalArb, challenger, bond);
        Case storage c = cases[deal];
        c.origBuyer = origBuyer;
        c.origSeller = origSeller;
        c.challengedArbs[0] = originalArb;
        c.challengedLen = 1;
    }

    /// @notice v5.2 H-04: called by the escrow when buyer & seller mutually settle
    ///         (`release` / `refund` / `mutualSplit`) while a first-ruling panel case is active.
    ///         Unlocks seated panelists' `openCases` and `lockedStake` immediately and returns
    ///         whether a panel was already drawn so the escrow can pay their fee pot.
    function cancelFirstPanel(address deal)
        external
        nonReentrant
        returns (bool wasDrawn, address[3] memory panel)
    {
        require(msg.sender == deal, "deal != escrow");
        _requireEscrow(deal);
        Case storage c = cases[deal];
        if (!c.active || c.isAppeal) return (false, panel);
        wasDrawn = c.drawn;
        panel = c.panel;
        c.settled = true;
        c.active = false;
        _clearPanel(c);
        emit PanelCancelled(deal, wasDrawn);
    }

    function _request(address deal, bool isAppeal, address arb, address challenger, uint256 bond) internal {
        Case storage c = cases[deal];
        require(!c.active, "case in flight");
        if (c.settled) delete cases[deal];
        c = cases[deal];
        c.active = true;
        c.isAppeal = isAppeal;
        c.originalArb = arb;
        c.challenger = challenger;
        c.bond = bond;
        c.drawBlock = block.number + DRAW_DELAY; // C-1
        c.requestedAt = block.timestamp; // not-drawn timeout anchor (C-REV-1)
        emit PanelRequested(deal, isAppeal, c.drawBlock);
    }

    // ─── C-1 panel draw (permissionless) ─────────────────────────────────────

    /// @notice Permissionless draw: after drawBlock, seed from its blockhash
    ///         (within the 256-block horizon). Missed the horizon → re-arm at
    ///         most MAX_REARMS times; beyond that mark exhausted (v5.2 M-02).
    function drawPanel(address deal) external nonReentrant {
        Case storage c = cases[deal];
        require(c.active && !c.drawn && !c.exhausted, "not drawable");
        require(block.number > c.drawBlock, "too early");
        if (block.number - c.drawBlock > 256) {
            if (c.rearms >= MAX_REARMS) {
                c.exhausted = true;
                emit PanelExhausted(deal);
                return;
            }
            c.rearms++;
            c.drawBlock = block.number + DRAW_DELAY; // re-arm
            emit PanelRequested(deal, c.isAppeal, c.drawBlock);
            return;
        }

        bytes32 seed = keccak256(abi.encode(deal, blockhash(c.drawBlock)));
        uint256 dealAmt = IEscrowCourtHooks(deal).dealAmount();
        (address[3] memory panel, uint8 len) = _select(deal, dealAmt, seed, c.originalArb, c.drawBlock);
        require(len == PANEL_SIZE, "pool too small");
        c.panel = panel;
        c.panelLen = len;
        c.drawn = true;
        c.drawDeadline = block.timestamp + registry.SLA_DURATION();
        registry.onPanelSeated(panel, len); // F3: lock members' unbonding for the case
        emit PanelDrawn(deal, panel);
        _tip(deal); // D4: a successful draw (never a re-arm) earns the tip
    }

    function _select(address deal, uint256 dealAmt, bytes32 seed, address excludeArb, uint256 drawBlock)
        internal
        view
        returns (address[3] memory panel, uint8 len)
    {
        IEscrowCourtHooks h = IEscrowCourtHooks(deal);
        return registry.drawPanel(seed, dealAmt, h.buyer(), h.seller(), excludeArb, h.createdAtBlock(), drawBlock);
    }

    // ─── Voting (panel members) ──────────────────────────────────────────────

    function vote(address deal, uint256 buyerAmount, uint256 sellerAmount, bytes32 rationaleHash) external nonReentrant {
        Case storage c = cases[deal];
        require(c.active && c.drawn && !c.settled, "not votable");
        _requireEscrow(deal); // F2 defense in depth
        require(_isMember(c, msg.sender), "not member");
        require(buyerAmount + sellerAmount == IEscrowCourtHooks(deal).dealAmount(), "sum != dealAmount");

        _recordVote(c, msg.sender, buyerAmount, sellerAmount);
        emit PanelVoted(deal, msg.sender, buyerAmount, sellerAmount);

        (uint256 b, uint256 s, bool found) = _majority(c);
        if (!found) return;
        _settle(c, deal, b, s, rationaleHash);
    }

    function _recordVote(Case storage c, address member, uint256 b, uint256 s) internal {
        for (uint8 i = 0; i < c.voteCount; i++) {
            if (c.voters[i] == member) {
                c.voteB[i] = b; // re-vote overwrites
                c.voteS[i] = s;
                return;
            }
        }
        require(c.voteCount < PANEL_SIZE, "vote slots full");
        c.voters[c.voteCount] = member;
        c.voteB[c.voteCount] = b;
        c.voteS[c.voteCount] = s;
        c.voteCount++;
    }

    /// @dev Two DISTINCT members with the same (buyerAmount, sellerAmount).
    function _majority(Case storage c) internal view returns (uint256 b, uint256 s, bool found) {
        for (uint8 i = 0; i < c.voteCount; i++) {
            for (uint8 j = i + 1; j < c.voteCount; j++) {
                if (c.voteB[i] == c.voteB[j] && c.voteS[i] == c.voteS[j]) {
                    return (c.voteB[i], c.voteS[i], true);
                }
            }
        }
        return (0, 0, false);
    }

    function _settle(Case storage c, address deal, uint256 b, uint256 s, bytes32 rationale) internal {
        c.settled = true;
        c.active = false;
        c.rulingBuyer = b;
        c.rulingSeller = s;
        c.rulingRationale = rationale;
        _clearPanel(c); // F3: case terminal — release the members
        if (c.isAppeal) {
            _settleAppeal(c, deal, b, s, rationale);
        } else {
            _settleFirstPanel(deal, c, b, s, rationale);
            emit FirstRulingApplied(deal); // v5.2 L-01
        }
    }

    /// @dev B6 + v5.2 H-03 / L-02: enforces directional materiality before slashing
    ///      `originalArb` or refunding `challenger`'s bond, and forwards `rationale`.
    function _settleAppeal(Case storage c, address deal, uint256 b, uint256 s, bytes32 rationale) internal {
        IEscrowCourtHooks hooks = IEscrowCourtHooks(deal);
        IERC20 dealToken = IERC20(hooks.token());
        if (b == c.origBuyer && s == c.origSeller) {
            _settleUphold(deal); // original ruling stands; bond → panel (deal token)
            if (c.bond > 0) _payPanel(c, dealToken, c.bond);
            emit AppealResolved(deal, Outcome.Uphold, c.bond, 0);
            return;
        }

        uint256 dealAmt = hooks.dealAmount();
        uint256 minGain = (dealAmt * OVERTURN_THRESHOLD_BPS) / 10_000;
        if (minGain == 0) minGain = 1;
        uint256 gain;
        if (c.challenger == hooks.buyer()) {
            gain = b > c.origBuyer ? b - c.origBuyer : 0;
        } else {
            gain = s > c.origSeller ? s - c.origSeller : 0;
        }

        if (gain >= minGain) {
            _settleOverturn(deal, c, dealAmt, b, s, rationale);
            uint256 payout = c.slashedForPanel;
            if (payout > 0) _payPanel(c, STAKING_TOKEN, payout); // slash → panel (USDC)
            if (c.bond > 0 && c.challenger != address(0)) _payOrOwe(dealToken, c.challenger, c.bond); // bond refund
            emit AppealResolved(deal, Outcome.Overturn, payout, c.bond);
        } else {
            // Immaterial (<10%) shift or ruling worse for the appellant: apply the panel's split
            // and rationale, do NOT slash originalArb, and forfeit appellant's bond to the panel.
            hooks.settleAppealOverturn(b, s, rationale, false);
            if (c.bond > 0) _payPanel(c, dealToken, c.bond);
            emit AppealResolved(deal, Outcome.Uphold, c.bond, 0);
        }
    }

    function _settleUphold(address deal) internal {
        IEscrowCourtHooks(deal).settleAppealUphold();
    }

    function _settleOverturn(
        address deal,
        Case storage c,
        uint256 dealAmt,
        uint256 b,
        uint256 s,
        bytes32 rationale
    ) internal {
        uint256 total;
        for (uint8 i = 0; i < c.challengedLen; i++) {
            total += registry.slashOnOverturn(c.challengedArbs[i], dealAmt);
        }
        c.slashedForPanel = total;
        IEscrowCourtHooks(deal).settleAppealOverturn(b, s, rationale, true);
    }

    function _settleFirstPanel(address deal, Case storage c, uint256 b, uint256 s, bytes32 rationale) internal {
        for (uint8 i = 0; i < c.panelLen; i++) c.challengedArbs[i] = c.panel[i];
        c.challengedLen = c.panelLen;
        IEscrowCourtHooks(deal).applyFirstRuling(c.panel[0], c.panel[1], c.panel[2], b, s, rationale);
    }

    function _payPanel(Case storage c, IERC20 tkn, uint256 amount) internal {
        uint256 third = amount / 3;
        _payOrOwe(tkn, c.panel[0], third + (amount - third * 3)); // dust to member[0]
        if (c.panelLen > 1) _payOrOwe(tkn, c.panel[1], third);
        if (c.panelLen > 2) _payOrOwe(tkn, c.panel[2], third);
    }

    /// @dev D4: best effort — a template without the hook or a reverting tip must never block draw or dismiss.
    function _tip(address deal) internal {
        try IEscrowCourtHooks(deal).creditKeeperTip(msg.sender) {} catch {}
    }

    /// @dev F3/R3 + v5.3: a recipient's blocklist must never revert a settlement; credit per-token pull balance.
    function _payOrOwe(IERC20 tkn, address to, uint256 amount) internal {
        if (amount == 0) return;
        if (!tkn.trySafeTransfer(to, amount)) {
            owedByToken[tkn][to] += amount;
            if (tkn == STAKING_TOKEN) emit OwedCredited(to, amount);
            emit OwedTokenCredited(address(tkn), to, amount);
        }
    }

    function withdrawOwed() external nonReentrant {
        _withdrawOwed(STAKING_TOKEN);
    }

    function withdrawOwedToken(IERC20 tkn) external nonReentrant {
        _withdrawOwed(tkn);
    }

    function _withdrawOwed(IERC20 tkn) internal {
        uint256 amount = owedByToken[tkn][msg.sender];
        require(amount > 0, "nothing owed");
        owedByToken[tkn][msg.sender] = 0;
        tkn.safeTransfer(msg.sender, amount);
        if (tkn == STAKING_TOKEN) emit OwedWithdrawn(msg.sender, amount);
        emit OwedTokenWithdrawn(address(tkn), msg.sender, amount);
    }

    // ─── Timeout escapes (bounded liveness) ──────────────────────────────────

    /// @notice Bounded liveness timeouts resolving to UPHOLD (for appeals) or clearing
    ///         dead first-ruling panels:
    ///         (1) DRAWN but no 2/3 majority within SLA_DURATION → bond refunded to appellant.
    ///         (2) NEVER DRAWN past requestedAt + SLA_DURATION (or immediately once MAX_REARMS
    ///             is exhausted, v5.2 M-02) → bond refunded to appellant / first-panel cleared.
    function dismiss(address deal) external nonReentrant {
        Case storage c = cases[deal];
        require(c.active && !c.settled, "not dismissable");
        if (c.drawn) {
            require(block.timestamp >= c.drawDeadline, "too early");
        } else if (!c.exhausted) {
            require(block.timestamp >= c.requestedAt + registry.SLA_DURATION(), "too early");
        }
        c.settled = true;
        c.active = false;
        _clearPanel(c); // F3: no-op when never drawn

        if (!c.isAppeal) {
            _tip(deal); // D4: un-sticking a dead first panel
            return; // first-ruling: clear only; escrow stays Disputed (stalemate / re-request paths)
        }

        _tip(deal);
        _settleUphold(deal);
        if (c.bond > 0 && c.challenger != address(0)) {
            _payOrOwe(IERC20(IEscrowCourtHooks(deal).token()), c.challenger, c.bond);
            emit AppealResolved(deal, Outcome.Uphold, 0, c.bond);
        } else {
            emit AppealResolved(deal, Outcome.Uphold, 0, 0);
        }
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    function caseOf(address deal)
        external
        view
        returns (
            bool active,
            bool isAppeal,
            bool drawn,
            bool settled,
            address challenger,
            uint256 bond,
            uint256 drawBlock,
            uint256 drawDeadline
        )
    {
        Case storage c = cases[deal];
        return (c.active, c.isAppeal, c.drawn, c.settled, c.challenger, c.bond, c.drawBlock, c.drawDeadline);
    }

    function rearmsOf(address deal) external view returns (uint8 rearms, bool exhausted) {
        Case storage c = cases[deal];
        return (c.rearms, c.exhausted);
    }

    function panelOf(address deal) external view returns (address[3] memory panel, uint8 panelLen) {
        Case storage c = cases[deal];
        return (c.panel, c.panelLen);
    }

    function origRulingOf(address deal) external view returns (uint256 origBuyer, uint256 origSeller) {
        Case storage c = cases[deal];
        return (c.origBuyer, c.origSeller);
    }

    function isPanelMember(address deal, address who) external view returns (bool) {
        return _isMember(cases[deal], who);
    }

    function isCaseActive(address deal) external view returns (bool) {
        return cases[deal].active;
    }

    function requestedAtOf(address deal) external view returns (uint256) {
        return cases[deal].requestedAt;
    }

    // ─── Internal helpers ────────────────────────────────────────────────────

    function _requireEscrow(address deal) internal view {
        require(address(registry.factory()) != address(0), "no factory");
        require(registry.factory().isEscrow(deal), "not escrow");
    }

    function _clearPanel(Case storage c) internal {
        if (!c.drawn || c.panelCleared) return;
        c.panelCleared = true;
        registry.onPanelCleared(c.panel, c.panelLen);
    }

    function _isMember(Case storage c, address who) internal view returns (bool) {
        for (uint8 i = 0; i < c.panelLen; i++) if (c.panel[i] == who) return true;
        return false;
    }
}
