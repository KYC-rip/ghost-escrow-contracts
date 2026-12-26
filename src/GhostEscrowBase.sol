// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ArbitratorRegistry} from "./ArbitratorRegistry.sol";

interface IAppeal {
    function onAppeal(
        address deal,
        address originalArb,
        address challenger,
        uint256 bond,
        uint256 origBuyer,
        uint256 origSeller
    ) external;
    function prepareFirstPanel(address deal, address arb) external;
    function cancelFirstPanel(address deal) external returns (bool wasDrawn, address[3] memory panel);
    function isCaseActive(address deal) external view returns (bool);
}

/**
 * @title GhostEscrowBase — shared v5.2 escrow state machine for EIP-1167 clone templates
 * @notice Implements the full deposit, mutual-settlement, random arbitrator draw,
 *         staged single-arb ruling, immediate-finality 3-panel ruling, appeal,
 *         SLA-timeout slash/escalation, 14-day stalemate split, pull-fallback
 *         payouts, and post-expiry uncredited swap recovery.
 */
abstract contract GhostEscrowBase is ReentrancyGuard {
    using SafeERC20 for IERC20;
    using ECDSA for bytes32;

    // ─── Types ───────────────────────────────────────────────────────────────

    enum State {
        Created, // waiting for deposit
        PartiallyDeposited, // some funds in, not enough
        Active, // exact amount locked
        Disputed,
        Completed,
        Cancelled,
        Expired,
        RuledPendingAppeal // staged single-arb ruling hold during the 48h appeal window
    }

    enum ArbPhase {
        None, // no dispute
        Drawing, // low-value dispute: waiting for drawArbitrator()
        Seated, // a drawn single arbitrator holds the case
        Slashed, // the seated arbitrator was SLA-slashed and cleared
        Exhausted, // the draw missed its horizon MAX_REARMS+1 times
        Panel // high-value or escalated: the court owns the case
    }

    // ─── Implementation immutables (shared by every clone) ──────────────────

    address public immutable FACTORY;
    ArbitratorRegistry public immutable ARBITRATOR_REGISTRY;
    /// v5.3: optional second allowed 6-decimal USD deal token (e.g. Mainnet USDT; address(0) disables).
    address public immutable SECONDARY_TOKEN;
    uint256 public immutable HIGH_VALUE_THRESHOLD;
    uint256 public immutable ARB_FEE_BPS;
    uint256 public immutable MIN_ARB_FEE;
    /// v5.2 C-01: minimum deal size (`2 * MIN_ARB_FEE`, e.g. $10 USDC when MIN_ARB_FEE = $5).
    uint256 public immutable MIN_DEAL_AMOUNT;
    uint256 public immutable TIP_BPS;
    uint256 public immutable MIN_TIP;

    uint256 public constant DRAW_DELAY = 4;
    uint256 public constant DRAW_HORIZON = 256;
    uint8 public constant MAX_REARMS = 2;
    uint256 public constant NO_ARB_TIMEOUT = 14 days;
    uint256 public constant APPEAL_WINDOW = 48 hours;
    uint256 public constant APPEAL_BOND_BPS = 2000;
    uint256 public constant MIN_AUTO_RELEASE = 1 days;
    uint256 public constant MAX_AUTO_RELEASE = 90 days;
    uint256 public constant MIN_DEPOSIT_TIMEOUT = 1 hours;
    uint256 public constant MAX_DEPOSIT_TIMEOUT = 30 days;
    uint256 public constant STRANDED_POT_DELAY = 30 days;

    // ─── Per-deal parameters & mutable state ─────────────────────────────────

    IERC20 public token;
    address public buyer;
    address public seller;
    address public feeRecipient;
    uint256 public dealAmount;
    uint256 public platformFeeBps;
    uint256 public arbitratorFee;
    uint256 public depositDeadline;
    uint256 public autoReleaseDelay;
    bool internal _initialized;

    address public arbitrator;
    State public state;
    uint256 public deposited;
    uint256 public arbitratorFeePot;
    uint256 public autoReleaseDeadline;
    address public disputeOpener;
    uint256 public nonce;
    uint256 public appealDeadline;
    bool public appealed;
    uint8 public rulingStage;
    uint256 public rulingBuyerAmount;
    uint256 public rulingSellerAmount;
    bytes32 public rulingRationale;
    address public timeoutSlashedArb;
    uint256 public timeoutSlashedAt;

    mapping(address => uint256) public depositedBy;

    ArbPhase public arbPhase;
    uint256 public createdAtBlock;
    uint256 public disputeOpenedAt;
    uint256 public drawBlock;
    uint8 public rearms;
    mapping(address => uint256) public owed;
    uint256 public owedTotal;
    mapping(address => uint256) public tipOwed;
    uint256 public tipsTotal;

    // ─── EIP-712 domain & typehashes ─────────────────────────────────────────

    bytes32 private constant EIP712_DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 private constant NAME_HASH = keccak256("GhostEscrow");
    bytes32 private constant VERSION_HASH = keccak256("1");
    bytes32 internal constant RELEASE_TYPEHASH = keccak256("Release(uint256 nonce,uint256 deadline)");
    bytes32 internal constant REFUND_TYPEHASH = keccak256("Refund(uint256 nonce,uint256 deadline)");
    bytes32 internal constant SPLIT_TYPEHASH = keccak256("Split(uint256 buyerAmount,uint256 nonce,uint256 deadline)");
    bytes32 internal constant RESCUE_TYPEHASH =
        keccak256("RescueToken(address token,address to,uint256 nonce,uint256 deadline)");

    // ─── Events ──────────────────────────────────────────────────────────────

    event Deposited(address indexed from, uint256 amount, uint256 total);
    event ExcessRefunded(address indexed to, uint256 amount);
    event StateChanged(State previous, State current);
    event DisputeOpened(address indexed opener);
    event Released(address indexed to, uint256 amount, uint256 platformFee);
    event Refunded(address indexed to, uint256 amount, uint256 platformFee);
    event Split(uint256 buyerAmount, uint256 sellerAmount, uint256 platformFee, bool byArbitrator);
    event Ruled(uint256 buyerAmount, uint256 sellerAmount, uint256 platformFee, bytes32 rationaleHash);
    event ArbitratorDrawn(address indexed arb);
    event DrawRearmed(uint256 drawBlock);
    event DrawExhausted();
    event StalemateSplit(uint256 toBuyer, uint256 toSeller);
    event KeeperTip(address indexed keeper, uint256 amount);
    event OwedCredited(address indexed to, uint256 amount);
    event OwedWithdrawn(address indexed to, uint256 amount);
    event ArbitratorFeeSettled(address indexed to, uint256 amount, bool openerWon);
    event ArbitratorSlashed(address indexed arb, uint256 amount);
    event Expired(uint256 held);
    event ExpiredClaimed(address indexed to, uint256 amount);
    event UncreditedClaimed(address indexed to, uint256 amount);
    event TokenRescued(address indexed token, address indexed to, uint256 amount);

    // ─── Constructor ─────────────────────────────────────────────────────────

    constructor(
        address _factory,
        ArbitratorRegistry _registry,
        uint256 _highValueThreshold,
        uint256 _arbFeeBps,
        uint256 _minArbFee,
        uint256 _tipBps,
        uint256 _minTip,
        address _secondaryToken
    ) {
        require(_factory != address(0), "zero factory");
        require(address(_registry) != address(0), "zero registry");
        require(_highValueThreshold > 0, "zero threshold");
        require(_arbFeeBps <= 1000 && _tipBps <= 100, "bad fee params");
        FACTORY = _factory;
        ARBITRATOR_REGISTRY = _registry;
        SECONDARY_TOKEN = _secondaryToken;
        HIGH_VALUE_THRESHOLD = _highValueThreshold;
        ARB_FEE_BPS = _arbFeeBps;
        MIN_ARB_FEE = _minArbFee;
        MIN_DEAL_AMOUNT = _minArbFee * 2;
        TIP_BPS = _tipBps;
        MIN_TIP = _minTip;
        _initialized = true; // lock bare implementation
    }

    // ─── Shared init helper & compact guards ─────────────────────────────────

    function _onlyParty() internal view {
        require(msg.sender == buyer || msg.sender == seller, "not party");
    }

    function _onlyCourt() internal view {
        require(msg.sender == ARBITRATOR_REGISTRY.court(), "not court");
    }

    function isSupportedToken(address _token) public view returns (bool) {
        if (_token == address(0)) return false;
        return _token == address(ARBITRATOR_REGISTRY.STAKING_TOKEN())
            || (_token == SECONDARY_TOKEN && SECONDARY_TOKEN != address(0));
    }

    function _initCommon(
        address _token,
        address _feeRecipient,
        uint256 _platformFeeBps,
        address _arbitrator,
        uint256 _arbitratorFee,
        uint256 _dealAmount,
        uint256 _depositTimeout,
        uint256 _autoReleaseDelay
    ) internal {
        require(_arbitrator == address(0) && _arbitratorFee == 0, "no arb at init");
        require(_dealAmount > 0, "zero amount");
        require(_dealAmount >= MIN_DEAL_AMOUNT, "below min deal");
        require(_platformFeeBps <= 1000, "fee too high");
        require(_autoReleaseDelay >= MIN_AUTO_RELEASE && _autoReleaseDelay <= MAX_AUTO_RELEASE, "bad auto-release");
        require(_depositTimeout >= MIN_DEPOSIT_TIMEOUT && _depositTimeout <= MAX_DEPOSIT_TIMEOUT, "bad deposit timeout");
        require(ARBITRATOR_REGISTRY.court() != address(0), "no court");
        require(isSupportedToken(_token), "token != staking token");

        token = IERC20(_token);
        feeRecipient = _feeRecipient;
        dealAmount = _dealAmount;
        platformFeeBps = _platformFeeBps;
        uint256 pctFee = (_dealAmount * ARB_FEE_BPS) / 10_000;
        arbitratorFee = pctFee > MIN_ARB_FEE ? pctFee : MIN_ARB_FEE;
        createdAtBlock = block.number;
        depositDeadline = block.timestamp + _depositTimeout;
        autoReleaseDelay = _autoReleaseDelay;
        state = State.Created;
    }

    // ─── Deposit ─────────────────────────────────────────────────────────────

    function _requireFundable() internal view virtual {
        require(state == State.Created || state == State.PartiallyDeposited, "bad state");
        require(block.timestamp <= depositDeadline, "deposit window closed");
    }

    function _pullToken(uint256 amount) internal returns (uint256 credited) {
        uint256 before = token.balanceOf(address(this));
        token.safeTransferFrom(msg.sender, address(this), amount);
        credited = token.balanceOf(address(this)) - before;
    }

    function deposit(uint256 amount) external nonReentrant {
        _requireFundable();
        require(amount > 0, "zero");

        uint256 credited = _pullToken(amount);
        require(credited > 0, "zero credited");

        _credit(msg.sender, credited);
    }

    function syncDeposit() external nonReentrant {
        _requireFundable();
        require(msg.sender == buyer, "not buyer");
        uint256 uncredited = token.balanceOf(address(this)) - deposited;
        require(uncredited > 0, "nothing to sync");

        _credit(buyer, uncredited);
    }

    function _credit(address depositor, uint256 credited) internal {
        deposited += credited;
        depositedBy[depositor] += credited;
        emit Deposited(depositor, credited, deposited);

        if (deposited >= dealAmount) {
            uint256 excess = deposited - dealAmount;
            if (excess > 0) {
                deposited = dealAmount;
                depositedBy[depositor] -= excess;
                token.safeTransfer(depositor, excess);
                emit ExcessRefunded(depositor, excess);
            }
            autoReleaseDeadline = block.timestamp + autoReleaseDelay;
            _setState(State.Active);
        } else {
            _setState(State.PartiallyDeposited);
        }
    }

    // ─── Mutual actions ──────────────────────────────────────────────────────

    function release(uint256 deadline, bytes calldata buyerSig, bytes calldata sellerSig) external nonReentrant {
        require(state == State.Active || state == State.Disputed, "bad state");
        bool fromDisputed = state == State.Disputed;
        _consumeMutual(keccak256(abi.encode(RELEASE_TYPEHASH, nonce, deadline)), deadline, buyerSig, sellerSig);

        (uint256 toSeller, uint256 fee) = _split(dealAmount);
        _setState(State.Completed);
        if (fromDisputed) _resolveDisputeOnMutualExit();
        _payDeal(seller, toSeller);
        _payFee(fee);
        emit Released(seller, toSeller, fee);
    }

    function refund(uint256 deadline, bytes calldata buyerSig, bytes calldata sellerSig) external nonReentrant {
        require(state == State.Active || state == State.Disputed, "bad state");
        bool fromDisputed = state == State.Disputed;
        _consumeMutual(keccak256(abi.encode(REFUND_TYPEHASH, nonce, deadline)), deadline, buyerSig, sellerSig);

        (uint256 toBuyer, uint256 fee) = _split(dealAmount);
        _setState(State.Cancelled);
        if (fromDisputed) _resolveDisputeOnMutualExit();
        _payDeal(buyer, toBuyer);
        _payFee(fee);
        emit Refunded(buyer, toBuyer, fee);
    }

    function mutualSplit(uint256 buyerAmount, uint256 deadline, bytes calldata buyerSig, bytes calldata sellerSig)
        external
        nonReentrant
    {
        require(state == State.Active || state == State.Disputed, "bad state");
        require(buyerAmount <= dealAmount, "over amount");
        bool fromDisputed = state == State.Disputed;
        _consumeMutual(
            keccak256(abi.encode(SPLIT_TYPEHASH, buyerAmount, nonce, deadline)), deadline, buyerSig, sellerSig
        );

        _setState(State.Completed);
        if (fromDisputed) _resolveDisputeOnMutualExit();
        _paySplit(buyerAmount, false);
    }

    function _authorizeRescue(
        address stray,
        address to,
        uint256 deadline,
        bytes calldata buyerSig,
        bytes calldata sellerSig
    ) internal virtual {
        require(to == buyer || to == seller, "bad dest");
        _consumeMutual(
            keccak256(abi.encode(RESCUE_TYPEHASH, stray, to, nonce, deadline)), deadline, buyerSig, sellerSig
        );
    }

    function rescueToken(address stray, address to, uint256 deadline, bytes calldata buyerSig, bytes calldata sellerSig)
        external
        nonReentrant
    {
        if (stray == address(token)) {
            require(
                (state == State.Completed || state == State.Cancelled || state == State.Expired) && deposited == 0
                    && arbitratorFeePot == 0 && owedTotal == 0,
                "deal token not settled"
            );
        }
        _authorizeRescue(stray, to, deadline, buyerSig, sellerSig);

        uint256 bal = IERC20(stray).balanceOf(address(this));
        IERC20(stray).safeTransfer(to, bal);
        emit TokenRescued(stray, to, bal);
    }

    // ─── Dispute ─────────────────────────────────────────────────────────────

    function openDispute() external nonReentrant {
        require(state == State.Active, "not active");
        _onlyParty();

        if (arbitratorFee > 0) {
            require(_pullToken(arbitratorFee) == arbitratorFee, "fee short");
            arbitratorFeePot = arbitratorFee;
        }
        disputeOpener = msg.sender;
        disputeOpenedAt = block.timestamp;
        autoReleaseDeadline = type(uint256).max;
        _setState(State.Disputed);
        if (dealAmount >= HIGH_VALUE_THRESHOLD) {
            arbPhase = ArbPhase.Panel;
            IAppeal(ARBITRATOR_REGISTRY.court()).prepareFirstPanel(address(this), address(0));
        } else {
            arbPhase = ArbPhase.Drawing;
            drawBlock = block.number + DRAW_DELAY;
        }
        emit DisputeOpened(msg.sender);
    }

    function drawArbitrator() external nonReentrant {
        require(state == State.Disputed && arbPhase == ArbPhase.Drawing, "not drawing");
        require(block.number > drawBlock, "too early");
        if (block.number - drawBlock > DRAW_HORIZON) {
            if (rearms >= MAX_REARMS) {
                arbPhase = ArbPhase.Exhausted;
                emit DrawExhausted();
                return;
            }
            rearms++;
            drawBlock = block.number + DRAW_DELAY;
            emit DrawRearmed(drawBlock);
            return;
        }
        address arb = ARBITRATOR_REGISTRY.drawEligible(
            keccak256(abi.encode(address(this), blockhash(drawBlock))),
            dealAmount,
            buyer,
            seller,
            createdAtBlock,
            drawBlock
        );
        require(arb != address(0), "no eligible arb");
        arbitrator = arb;
        arbPhase = ArbPhase.Seated;
        _accrueTip(msg.sender);
        ARBITRATOR_REGISTRY.onDisputeOpened(arb, disputeOpener);
        emit ArbitratorDrawn(arb);
    }

    function rule(uint256 buyerAmount, uint256 sellerAmount, bytes32 rationaleHash) external nonReentrant {
        require(state == State.Disputed, "not disputed");
        require(arbPhase == ArbPhase.Seated && msg.sender == arbitrator, "not arbitrator");
        require(buyerAmount + sellerAmount == dealAmount, "sum != dealAmount");
        _setState(State.RuledPendingAppeal);
        _recordRuling(buyerAmount, sellerAmount, rationaleHash);
    }

    function _recordRuling(uint256 buyerAmount, uint256 sellerAmount, bytes32 rationaleHash) internal {
        rulingBuyerAmount = buyerAmount;
        rulingSellerAmount = sellerAmount;
        rulingRationale = rationaleHash;
        rulingStage = 0;
        appealDeadline = block.timestamp + APPEAL_WINDOW;
    }

    /// @notice v5.2 L-01 / H-05: 3-panel first rulings (high-value and escalated) are FINAL
    ///         and settle immediately to `State.Completed` without a dead 48h hold.
    function applyFirstRuling(
        address p0,
        address p1,
        address p2,
        uint256 buyerAmount,
        uint256 sellerAmount,
        bytes32 rationaleHash
    ) external nonReentrant {
        _onlyCourt();
        require(state == State.Disputed, "not disputed");
        require(buyerAmount + sellerAmount == dealAmount, "sum != dealAmount");
        rulingBuyerAmount = buyerAmount;
        rulingSellerAmount = sellerAmount;
        rulingRationale = rationaleHash;
        rulingStage = 0;

        uint256 pot = arbitratorFeePot;
        arbitratorFeePot = 0;
        (uint256 finalBuyer, uint256 finalSeller, uint256 fee) = _computeRulingPayouts(buyerAmount, pot, pot > 0);
        _setState(State.Completed);
        if (pot > 0) _payPanelFeePot(p0, p1, p2, pot);
        _finishRulingPayouts(buyerAmount, sellerAmount, finalBuyer, finalSeller, fee);
    }

    /// @notice v5.2 C-01: appeal bond is `max(dealAmount * 20%, min(dealAmount, MIN_STAKE * OVERTURN_SLASH_BPS / 1e4))`
    ///         so `maxOverturnSlash <= appealBond` holds across every deal tier.
    function appealBondRequired() public view returns (uint256 bond) {
        bond = (dealAmount * APPEAL_BOND_BPS) / 10_000;
        uint256 minFloor = (ARBITRATOR_REGISTRY.MIN_STAKE() * ARBITRATOR_REGISTRY.OVERTURN_SLASH_BPS()) / 10_000;
        if (minFloor > dealAmount) minFloor = dealAmount;
        if (bond < minFloor) bond = minFloor;
        if (bond == 0 && dealAmount > 0) bond = 1;
    }

    function appeal() external nonReentrant {
        require(state == State.RuledPendingAppeal, "not ruled-pending");
        require(dealAmount < HIGH_VALUE_THRESHOLD && arbPhase == ArbPhase.Seated, "panel final");
        require(rulingStage == 0 && !appealed, "already appealed");
        _onlyParty();
        require(block.timestamp <= appealDeadline, "appeal closed");
        uint256 bond = appealBondRequired();
        address c = ARBITRATOR_REGISTRY.court();
        token.safeTransferFrom(msg.sender, c, bond);
        IAppeal(c).onAppeal(address(this), arbitrator, msg.sender, bond, rulingBuyerAmount, rulingSellerAmount);
        appealed = true;
        rulingStage = 1;
    }

    function finalize() external nonReentrant {
        require(state == State.RuledPendingAppeal, "not ruled-pending");
        require(!appealed, "appealed");
        require(block.timestamp > appealDeadline, "too early");
        _accrueTip(msg.sender);
        // v5.2 H-05: seated arbitrator always earns `arbitratorFeePot`; winning opener is reimbursed proportionally.
        _settleRuling(rulingBuyerAmount, rulingSellerAmount, arbitrator, true);
        ARBITRATOR_REGISTRY.onResolved(arbitrator, address(this));
    }

    function settleAppealUphold() external nonReentrant {
        _onlyCourt();
        require(state == State.RuledPendingAppeal && appealed, "not appealable");
        _settleRuling(rulingBuyerAmount, rulingSellerAmount, arbitrator, true);
        ARBITRATOR_REGISTRY.onResolved(arbitrator, address(this));
    }

    function settleAppealOverturn(
        uint256 buyerAmount,
        uint256 sellerAmount,
        bytes32 rationaleHash,
        bool slashArb
    ) external nonReentrant {
        _onlyCourt();
        require(state == State.RuledPendingAppeal && appealed, "not appealable");
        require(buyerAmount + sellerAmount == dealAmount, "sum != dealAmount");
        rulingBuyerAmount = buyerAmount;
        rulingSellerAmount = sellerAmount;
        rulingRationale = rationaleHash; // v5.2 L-02: store appeal panel's rationale
        if (slashArb) {
            // Slashed arbitrator forfeits the fee pot to the prevailing party on appeal (or opener on 50/50 tie).
            address potWinner = buyerAmount == sellerAmount
                ? disputeOpener
                : (buyerAmount > sellerAmount ? buyer : seller);
            _settleRuling(buyerAmount, sellerAmount, potWinner, false);
        } else {
            // Immaterial (<10%) tweak or worse-for-appellant ruling: arbitrator keeps fee pot + proportional shift.
            _settleRuling(buyerAmount, sellerAmount, arbitrator, true);
        }
        ARBITRATOR_REGISTRY.onResolved(arbitrator, address(this));
    }

    function _computeRulingPayouts(uint256 buyerAmount, uint256 pot, bool reimburseOpener)
        internal
        view
        returns (uint256 finalBuyer, uint256 finalSeller, uint256 fee)
    {
        fee = (dealAmount * platformFeeBps) / 10_000;
        uint256 remaining = dealAmount - fee;
        finalBuyer = (buyerAmount * remaining) / dealAmount;
        finalSeller = remaining - finalBuyer;
        if (reimburseOpener && pot > 0) {
            uint256 openerGross = disputeOpener == buyer ? buyerAmount : dealAmount - buyerAmount;
            uint256 reimburse = (pot * openerGross) / dealAmount;
            if (disputeOpener == buyer) {
                uint256 shift = reimburse < finalSeller ? reimburse : finalSeller;
                finalBuyer += shift;
                finalSeller -= shift;
            } else {
                uint256 shift = reimburse < finalBuyer ? reimburse : finalBuyer;
                finalSeller += shift;
                finalBuyer -= shift;
            }
        }
    }

    function _settleRuling(uint256 buyerAmount, uint256 sellerAmount, address potTo, bool reimburseOpener) internal {
        uint256 pot = arbitratorFeePot;
        arbitratorFeePot = 0;
        (uint256 finalBuyer, uint256 finalSeller, uint256 fee) =
            _computeRulingPayouts(buyerAmount, pot, reimburseOpener);
        _setState(State.Completed);
        if (pot > 0 && potTo != address(0)) {
            _payOrOwe(potTo, pot);
            emit ArbitratorFeeSettled(potTo, pot, potTo == disputeOpener);
        }
        _finishRulingPayouts(buyerAmount, sellerAmount, finalBuyer, finalSeller, fee);
    }

    function _finishRulingPayouts(
        uint256 buyerAmount,
        uint256 sellerAmount,
        uint256 finalBuyer,
        uint256 finalSeller,
        uint256 fee
    ) internal {
        if (finalBuyer > 0) _payDeal(buyer, finalBuyer);
        if (finalSeller > 0) _payDeal(seller, finalSeller);
        _payFee(fee);
        emit Split(finalBuyer, finalSeller, fee, true);
        emit Ruled(buyerAmount, sellerAmount, fee, rulingRationale);
    }

    function _payPanelFeePot(address p0, address p1, address p2, uint256 pot) internal {
        uint256 third = pot / 3;
        uint256 third0 = third + (pot - third * 3);
        _payOrOwe(p0, third0);
        _payOrOwe(p1, third);
        _payOrOwe(p2, third);
        emit ArbitratorFeeSettled(p0, third0, false);
        emit ArbitratorFeeSettled(p1, third, false);
        emit ArbitratorFeeSettled(p2, third, false);
    }

    // ─── Timeout & Stalemate Escapes ─────────────────────────────────────────

    function slashForTimeout() external nonReentrant {
        require(state == State.Disputed && arbPhase == ArbPhase.Seated, "no seated arb");
        address cleared = arbitrator;
        uint256 slashedAmt = ARBITRATOR_REGISTRY.slashTimeoutStake(address(this));
        timeoutSlashedArb = cleared;
        timeoutSlashedAt = block.timestamp;
        arbitrator = address(0);
        arbPhase = ArbPhase.Slashed;
        _accrueTip(msg.sender);
        emit ArbitratorSlashed(cleared, slashedAmt);
    }

    function requestFirstPanel() external nonReentrant {
        require(state == State.Disputed && arbPhase == ArbPhase.Panel, "not panel deal");
        require(block.timestamp < disputeOpenedAt + NO_ARB_TIMEOUT, "use stalemateSplit");
        _onlyParty();
        IAppeal(ARBITRATOR_REGISTRY.court()).prepareFirstPanel(address(this), timeoutSlashedArb);
    }

    function escalateAfterTimeout() external nonReentrant {
        require(state == State.Disputed && arbPhase == ArbPhase.Slashed, "not slashed");
        _onlyParty();
        arbPhase = ArbPhase.Panel;
        IAppeal(ARBITRATOR_REGISTRY.court()).prepareFirstPanel(address(this), timeoutSlashedArb);
    }

    function claimStrandedPot() external nonReentrant {
        require(state == State.Disputed && arbPhase == ArbPhase.Slashed && timeoutSlashedAt != 0, "not stranded");
        require(msg.sender == disputeOpener, "not opener");
        require(block.timestamp >= timeoutSlashedAt + STRANDED_POT_DELAY, "too early");
        require(!IAppeal(ARBITRATOR_REGISTRY.court()).isCaseActive(address(this)), "case in flight");
        uint256 pot = arbitratorFeePot;
        require(pot > 0, "no pot");
        arbitratorFeePot = 0;
        _payOrOwe(disputeOpener, pot);
        emit ArbitratorFeeSettled(disputeOpener, pot, true);
    }

    function stalemateSplit() external nonReentrant {
        require(state == State.Disputed, "not disputed");
        _onlyParty();
        require(block.timestamp >= disputeOpenedAt + NO_ARB_TIMEOUT, "too early");
        ArbPhase ph = arbPhase;
        require(
            ph == ArbPhase.Drawing || ph == ArbPhase.Exhausted
                || ((ph == ArbPhase.Panel || ph == ArbPhase.Slashed)
                    && !IAppeal(ARBITRATOR_REGISTRY.court()).isCaseActive(address(this))),
            "decidable"
        );
        _setState(State.Completed);
        _settleFeePotToOpener();
        uint256 net = dealAmount - tipsTotal;
        uint256 toBuyer = net / 2;
        _payDeal(buyer, toBuyer);
        _payDeal(seller, net - toBuyer);
        emit StalemateSplit(toBuyer, net - toBuyer);
    }

    function creditKeeperTip(address keeper) external {
        _onlyCourt();
        if (state == State.Disputed || state == State.RuledPendingAppeal) _accrueTip(keeper);
    }

    function claimTip() external nonReentrant {
        require(state == State.Completed || state == State.Cancelled, "not settled");
        uint256 amount = tipOwed[msg.sender];
        require(amount > 0, "no tip");
        tipOwed[msg.sender] = 0;
        deposited -= amount;
        token.safeTransfer(msg.sender, amount);
    }

    function withdrawOwed() external nonReentrant {
        uint256 amount = owed[msg.sender];
        require(amount > 0, "nothing owed");
        owed[msg.sender] = 0;
        owedTotal -= amount;
        token.safeTransfer(msg.sender, amount);
        emit OwedWithdrawn(msg.sender, amount);
    }

    // ─── Permissionless timeouts ─────────────────────────────────────────────

    function expire() public virtual nonReentrant {
        require(state == State.Created || state == State.PartiallyDeposited, "bad state");
        require(block.timestamp > depositDeadline, "too early");
        _setState(State.Expired);
        emit Expired(deposited);
    }

    function claimExpired() external nonReentrant {
        require(state == State.Expired, "not expired");
        uint256 amount = depositedBy[msg.sender];
        require(amount > 0, "nothing to claim");

        depositedBy[msg.sender] = 0;
        deposited -= amount;
        token.safeTransfer(msg.sender, amount);
        emit ExpiredClaimed(msg.sender, amount);
    }

    function _uncreditedExpiryRecipient() internal view virtual returns (address) {
        return buyer;
    }

    /// @notice v5.2 M-01: recover direct deal-token transfers (e.g. a late cross-chain swap)
    ///         that arrived after `depositDeadline` without requiring counterparty cooperation.
    function claimUncreditedAfterExpiry() external nonReentrant {
        require(state == State.Expired, "not expired");
        address recipient = _uncreditedExpiryRecipient();
        require(recipient != address(0) && msg.sender == recipient, "not buyer");
        uint256 uncredited = token.balanceOf(address(this)) - deposited - owedTotal;
        require(uncredited > 0, "nothing uncredited");
        _payOrOwe(recipient, uncredited);
        emit UncreditedClaimed(recipient, uncredited);
    }

    function autoRelease() external nonReentrant {
        require(state == State.Active, "not active");
        require(block.timestamp >= autoReleaseDeadline, "too early");

        _accrueTip(msg.sender);
        (uint256 toSeller, uint256 fee) = _split(dealAmount);
        _setState(State.Completed);
        _payDeal(seller, toSeller);
        _payFee(fee);
        emit Released(seller, toSeller, fee);
    }

    // ─── Internal helpers ────────────────────────────────────────────────────

    /// @dev v5.2 H-04: settle active dispute state on cooperative exit (`release`/`refund`/`mutualSplit`).
    ///      Pays seated single arbitrators or drawn first-ruling panels (blocking mempool ruling front-running)
    ///      and cancels active `AppealCourt` first-panel cases immediately so panelists' stakes never remain locked.
    function _resolveDisputeOnMutualExit() internal {
        ArbPhase ph = arbPhase;
        if (ph == ArbPhase.Seated) {
            address seated = arbitrator;
            if (arbitratorFeePot > 0 && seated != address(0)) {
                uint256 pot = arbitratorFeePot;
                arbitratorFeePot = 0;
                _payOrOwe(seated, pot);
                emit ArbitratorFeeSettled(seated, pot, false);
            }
            ARBITRATOR_REGISTRY.onResolved(seated, address(this));
        } else if (ph == ArbPhase.Panel) {
            (bool wasDrawn, address[3] memory p) =
                IAppeal(ARBITRATOR_REGISTRY.court()).cancelFirstPanel(address(this));
            if (wasDrawn && arbitratorFeePot > 0) {
                uint256 pot = arbitratorFeePot;
                arbitratorFeePot = 0;
                _payPanelFeePot(p[0], p[1], p[2], pot);
            } else {
                _settleFeePotToOpener();
            }
        } else {
            _settleFeePotToOpener();
        }
    }

    function _split(uint256 amount) internal view returns (uint256 net, uint256 fee) {
        fee = (amount * platformFeeBps) / 10_000;
        net = amount - fee;
    }

    function _paySplit(uint256 buyerAmount, bool byArbitrator) internal returns (uint256 fee) {
        fee = (dealAmount * platformFeeBps) / 10_000;
        uint256 remaining = dealAmount - fee;
        uint256 finalBuyer = (buyerAmount * remaining) / dealAmount;
        uint256 finalSeller = remaining - finalBuyer;

        if (finalBuyer > 0) _payDeal(buyer, finalBuyer);
        if (finalSeller > 0) _payDeal(seller, finalSeller);
        _payFee(fee);
        emit Split(finalBuyer, finalSeller, fee, byArbitrator);
    }

    function _settleFeePotToOpener() internal {
        if (arbitratorFeePot > 0) {
            uint256 pot = arbitratorFeePot;
            arbitratorFeePot = 0;
            _payOrOwe(disputeOpener, pot);
            emit ArbitratorFeeSettled(disputeOpener, pot, true);
        }
    }

    function _payFee(uint256 fee) internal {
        if (fee > tipsTotal) _payDeal(feeRecipient, fee - tipsTotal);
    }

    function _accrueTip(address keeper) internal {
        uint256 cap = (dealAmount * platformFeeBps) / 10_000;
        if (keeper == address(0) || tipsTotal >= cap) return;
        uint256 t = (dealAmount * TIP_BPS) / 10_000;
        if (t < MIN_TIP) t = MIN_TIP;
        if (t > cap - tipsTotal) t = cap - tipsTotal;
        tipOwed[keeper] += t;
        tipsTotal += t;
        emit KeeperTip(keeper, t);
    }

    function _payOrOwe(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (!token.trySafeTransfer(to, amount)) {
            owed[to] += amount;
            owedTotal += amount;
            emit OwedCredited(to, amount);
        }
    }

    function _setState(State newState) internal {
        emit StateChanged(state, newState);
        state = newState;
    }

    function _payDeal(address to, uint256 amount) internal {
        if (amount == 0) return;
        deposited -= amount;
        _payOrOwe(to, amount);
    }

    function _hashTypedDataV4(bytes32 structHash) internal view returns (bytes32) {
        bytes32 domainSeparator =
            keccak256(abi.encode(EIP712_DOMAIN_TYPEHASH, NAME_HASH, VERSION_HASH, block.chainid, address(this)));
        return keccak256(abi.encodePacked("\x19\x01", domainSeparator, structHash));
    }

    function _consumeMutual(bytes32 structHash, uint256 deadline, bytes calldata buyerSig, bytes calldata sellerSig)
        internal
    {
        require(block.timestamp <= deadline, "sigs expired");
        bytes32 digest = _hashTypedDataV4(structHash);
        require(digest.recover(buyerSig) == buyer, "bad buyer sig");
        require(digest.recover(sellerSig) == seller, "bad seller sig");
        unchecked {
            ++nonce;
        }
    }

    // ─── Views ───────────────────────────────────────────────────────────────

    function timeUntilDepositDeadline() external view returns (uint256) {
        return block.timestamp >= depositDeadline ? 0 : depositDeadline - block.timestamp;
    }

    function timeUntilAutoRelease() external view returns (uint256) {
        if (state != State.Active || block.timestamp >= autoReleaseDeadline) return 0;
        return autoReleaseDeadline - block.timestamp;
    }
}
