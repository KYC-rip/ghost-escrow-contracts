// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {ArbitratorRegistry} from "./ArbitratorRegistry.sol";
import {GhostEscrowBase} from "./GhostEscrowBase.sol";

/**
 * @title GhostEscrowV2OpenCImpl — Open (deploy-then-join) escrow template (v5.2 clone implementation)
 * @notice Exactly one of `buyer` or `seller` is `address(0)` at `initialize` and
 *         filled once via `join` / `joinAndDeposit`.
 *
 * @dev v5.2 security hardenings:
 *      - MEMPOOL-PROOF BEARER LINKS (H-06): raw `joiner == address(0)` invites
 *        are rejected. Bearer links use an ephemeral invite keypair `(ikPriv, ikAddr)`
 *        where `creator` signs `Join(deal, deadline, ikAddr)` and the claimant
 *        locally signs `ClaimJoin(deal, msg.sender, deadline)` with `ikPriv`
 *        (from the off-chain URL `#fragment`), preventing generalized MEV
 *        front-runners from substituting `msg.sender`. Targeted invites
 *        (`joiner == msg.sender`) pass an empty `claimSig`.
 *      - UNJOINED EXPIRY & STRAY RESCUE (H-02): `expire()` on an unjoined deal
 *        automatically sweeps any pre-join deal-token balance to `creator`,
 *        `cancelUnjoined()` works from both `Created` and `Expired`, and
 *        `rescueToken()` allows `creator` unilaterally when `!joined`.
 */
contract GhostEscrowV2OpenCImpl is GhostEscrowBase {
    using SafeERC20 for IERC20;
    using ECDSA for bytes32;

    address public creator;
    bool public creatorIsBuyer; // true => open slot is the seller
    bool public joined;

    bytes32 private constant JOIN_TYPEHASH = keccak256("Join(address deal,uint256 deadline,address joiner)");
    bytes32 private constant CLAIM_JOIN_TYPEHASH =
        keccak256("ClaimJoin(address deal,address claimant,uint256 deadline)");

    event Joined(address indexed joiner, bool joinerIsBuyer);
    event CancelledUnjoined(address indexed to, uint256 swept);

    constructor(
        address _factory,
        ArbitratorRegistry _registry,
        uint256 _highValueThreshold,
        uint256 _arbFeeBps,
        uint256 _minArbFee,
        uint256 _tipBps,
        uint256 _minTip,
        address _secondaryToken
    )
        GhostEscrowBase(
            _factory, _registry, _highValueThreshold, _arbFeeBps, _minArbFee, _tipBps, _minTip, _secondaryToken
        )
    {}

    function initialize(address _feeRecipient, uint256 _platformFeeBps, bytes calldata initData) external {
        require(msg.sender == FACTORY, "not factory");
        require(!_initialized, "initialized");
        _initialized = true;

        (
            address _token,
            address _buyer,
            address _seller,
            address _arbitrator,
            uint256 _dealAmount,
            uint256 _arbitratorFee,
            uint256 _depositTimeout,
            uint256 _autoReleaseDelay
        ) = abi.decode(initData, (address, address, address, address, uint256, uint256, uint256, uint256));

        require(_token != address(0) && _feeRecipient != address(0), "zero addr");
        require((_buyer == address(0)) != (_seller == address(0)), "one open slot");

        buyer = _buyer;
        seller = _seller;
        creator = _buyer == address(0) ? _seller : _buyer;
        creatorIsBuyer = _buyer != address(0);

        _initCommon(
            _token,
            _feeRecipient,
            _platformFeeBps,
            _arbitrator,
            _arbitratorFee,
            _dealAmount,
            _depositTimeout,
            _autoReleaseDelay
        );
    }

    // ─── Open claim (set-once counterparty, mempool-proof) ───────────────────

    function join(
        uint256 deadline,
        address joiner,
        bytes calldata inviteSig,
        bytes calldata claimSig
    ) external nonReentrant {
        require(creatorIsBuyer, "buyer-open: use joinAndDeposit");
        _join(deadline, joiner, inviteSig, claimSig);
    }

    function joinAndDeposit(
        uint256 deadline,
        address joiner,
        bytes calldata inviteSig,
        bytes calldata claimSig,
        uint256 amount
    ) external nonReentrant {
        require(!creatorIsBuyer, "open slot not buyer");
        _join(deadline, joiner, inviteSig, claimSig);
        require(amount > 0, "zero");
        uint256 credited = _pullToken(amount);
        require(credited > 0, "zero credited");
        _credit(msg.sender, credited);
        require(state == State.Active, "must fully fund");
    }

    function _join(
        uint256 deadline,
        address joiner,
        bytes calldata inviteSig,
        bytes calldata claimSig
    ) internal {
        require(!joined, "joined");
        require(state == State.Created, "bad state");
        require(block.timestamp <= deadline, "invite expired");
        require(deadline <= depositDeadline, "invite outlasts window");
        require(joiner != address(0), "zero joiner");
        require(msg.sender != creator && msg.sender != arbitrator, "bad joiner");

        bytes32 structHash = keccak256(abi.encode(JOIN_TYPEHASH, address(this), deadline, joiner));
        require(_hashTypedDataV4(structHash).recover(inviteSig) == creator, "bad invite");
        if (msg.sender != joiner) {
            bytes32 claimHash = keccak256(abi.encode(CLAIM_JOIN_TYPEHASH, address(this), msg.sender, deadline));
            require(_hashTypedDataV4(claimHash).recover(claimSig) == joiner, "not invited");
        }

        if (creatorIsBuyer) seller = msg.sender;
        else buyer = msg.sender;
        require(buyer != seller, "same party");
        joined = true;
        emit Joined(msg.sender, !creatorIsBuyer);
    }

    /// @notice Creator abandons an unjoined offer (from `Created` or `Expired`)
    ///         and sweeps any uncredited deal-token balance back to `creator` (H-02).
    function cancelUnjoined() external nonReentrant {
        require(!joined, "joined");
        require(msg.sender == creator, "not creator");
        require(state == State.Created || state == State.Expired, "bad state");
        if (state != State.Expired) _setState(State.Cancelled);
        uint256 bal = token.balanceOf(address(this)) - owedTotal;
        _payOrOwe(creator, bal);
        emit CancelledUnjoined(creator, bal);
    }

    // ─── Open-deal overrides ─────────────────────────────────────────────────

    function _requireFundable() internal view override {
        require(joined, "not joined");
        super._requireFundable();
    }

    function expire() public override nonReentrant {
        require(state == State.Created || state == State.PartiallyDeposited, "bad state");
        require(block.timestamp > depositDeadline, "too early");
        _setState(State.Expired);
        if (!joined) {
            uint256 bal = token.balanceOf(address(this)) - owedTotal;
            if (bal > 0) _payOrOwe(creator, bal);
        }
        emit Expired(deposited);
    }

    function _uncreditedExpiryRecipient() internal view override returns (address) {
        return joined ? buyer : creator;
    }

    function _authorizeRescue(
        address stray,
        address to,
        uint256 deadline,
        bytes calldata buyerSig,
        bytes calldata sellerSig
    ) internal override {
        if (!joined) {
            require(state == State.Cancelled || state == State.Expired, "not terminal");
            require(msg.sender == creator && to == creator, "not creator");
            return;
        }
        super._authorizeRescue(stray, to, deadline, buyerSig, sellerSig);
    }
}
