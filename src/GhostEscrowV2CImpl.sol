// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ArbitratorRegistry} from "./ArbitratorRegistry.sol";
import {GhostEscrowBase} from "./GhostEscrowBase.sol";

/**
 * @title GhostEscrowV2CImpl — Standard two-party escrow template (v5.2 clone implementation)
 * @notice Both `buyer` and `seller` are fixed at `initialize`. Inherits the full
 *         v5.2 escrow state machine from `GhostEscrowBase`.
 */
contract GhostEscrowV2CImpl is GhostEscrowBase {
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

        require(_token != address(0) && _buyer != address(0) && _seller != address(0), "zero addr");
        require(_feeRecipient != address(0), "zero addr");
        require(_buyer != _seller, "same party");

        buyer = _buyer;
        seller = _seller;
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
}
