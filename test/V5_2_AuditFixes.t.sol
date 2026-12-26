// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {GhostTestBaseD, GhostEscrowBase} from "./utils/GhostTestBaseD.sol";
import {GhostEscrowV2CImpl} from "../src/GhostEscrowV2CImpl.sol";
import {GhostEscrowV2OpenCImpl} from "../src/GhostEscrowV2OpenCImpl.sol";
import {ArbitratorRegistry} from "../src/ArbitratorRegistry.sol";
import {AppealCourt} from "../src/AppealCourt.sol";
import {EscrowCloneFactory} from "../src/EscrowCloneFactory.sol";
import {MockERC20} from "./utils/MockERC20.sol";
import {SigUtils} from "./utils/SigUtils.sol";

/// @dev Comprehensive regression tests for every v5.2 pre-production audit finding
///      (C-01, H-01..H-06, M-01..M-03, L-01..L-03).
contract V5_2_AuditFixesTest is GhostTestBaseD {
    uint256 internal constant MAINNET_MIN_STAKE = 250e6;
    uint256 internal constant MAINNET_HV_THRESHOLD = 100_000e6;
    uint256 internal constant IK_PK = 0x7771B17E;

    bytes32 internal constant JOIN_TYPEHASH = keccak256("Join(address deal,uint256 deadline,address joiner)");
    bytes32 internal constant CLAIM_JOIN_TYPEHASH =
        keccak256("ClaimJoin(address deal,address claimant,uint256 deadline)");

    function _deployMainnetProfile() internal {
        registry = new ArbitratorRegistry(
            IERC20(address(token)),
            STAKE_MULTIPLE,
            UNBONDING,
            SLA_DURATION,
            SLA_SLASH_BPS,
            OVERTURN_SLASH_BPS,
            MAINNET_MIN_STAKE,
            address(this)
        );
        factory = new EscrowCloneFactory(registry, feeRecipient, 50, 0, address(this), new address[](0));
        court = new AppealCourt(registry);
        registry.setFactory(address(factory));
        registry.setCourt(address(court));
        stdImpl = new GhostEscrowV2CImpl(address(factory), registry, MAINNET_HV_THRESHOLD, 100, 5e6, 1, 1e5, address(0));
        openImpl = new GhostEscrowV2OpenCImpl(address(factory), registry, MAINNET_HV_THRESHOLD, 100, 5e6, 1, 1e5, address(0));
        factory.addTemplate(address(stdImpl));
        factory.addTemplate(address(openImpl));
    }

    function _createCustomStd(uint256 amt, uint256 salt) internal returns (GhostEscrowV2CImpl e) {
        bytes memory data =
            abi.encode(address(token), buyer, seller, address(0), amt, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE);
        e = GhostEscrowV2CImpl(factory.createDeal(address(stdImpl), data, bytes32(salt)));
    }

    function _fundAndOpenDisputeBy(GhostEscrowV2CImpl e, address opener) internal {
        uint256 amt = e.dealAmount();
        uint256 fee = e.arbitratorFee();
        _fund(buyer, amt);
        vm.startPrank(buyer);
        token.approve(address(e), amt);
        e.deposit(amt);
        vm.stopPrank();

        _fund(opener, fee);
        vm.startPrank(opener);
        token.approve(address(e), fee);
        e.openDispute();
        vm.stopPrank();
    }

    // ─── [C-01] Whale-Stake Hunting Blocked (Deal-Scoped Slashes & Floors) ───

    function test_C01_whaleSlashedOnlyOnDealTier_andSubMinDealRejected() public {
        _deployMainnetProfile();
        address whale = vm.addr(0xA11A1E);
        _stake(whale, 10_000e6, "whale"); // $10,000 staked to cover $100k deals

        // 1. Sub-$10 micro-deals are rejected at initialization.
        bytes memory micro =
            abi.encode(address(token), buyer, seller, address(0), uint256(5), uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE);
        vm.expectRevert(bytes("below min deal"));
        factory.createDeal(address(stdImpl), micro, bytes32(uint256(9001)));

        // 2. SLA timeout on a $10 deal slashes at most $10 (min(10% of $250 tier = $25, $10 dealAmount)), NOT $1,000!
        GhostEscrowV2CImpl d1 = _createCustomStd(10e6, 9002);
        _fundAndOpenDisputeBy(d1, buyer);
        vm.roll(d1.drawBlock() + 1);
        d1.drawArbitrator();
        assertEq(d1.arbitrator(), whale);
        vm.warp(block.timestamp + SLA_DURATION + 1);
        uint256 buyerBefore = token.balanceOf(buyer);
        d1.slashForTimeout();
        assertEq(registry.stakeOf(whale), 10_000e6 - 10e6, "whale SLA slash capped to $10 dealAmount");
        assertEq(token.balanceOf(buyer) - buyerBefore, 10e6, "opener cannot extract > dealAmount");

        // 3. Appeal overturn on a $20 deal slashes at most $20 (and requires $20 appeal bond), NOT $4,995!
        _stakePanelMainnet();
        GhostEscrowV2CImpl d2;
        for (uint256 s = 9100; s < 9200; s++) {
            uint256 snap = vm.snapshotState();
            d2 = _createCustomStd(20e6, s);
            _fundAndOpenDisputeBy(d2, buyer);
            vm.roll(d2.drawBlock() + 1);
            d2.drawArbitrator();
            if (d2.arbitrator() == whale) break;
            vm.revertToState(snap);
        }
        assertEq(d2.arbitrator(), whale);
        uint256 whaleBefore = registry.stakeOf(whale);
        vm.prank(whale);
        d2.rule(0, 20e6, keccak256("w"));

        uint256 bond = d2.appealBondRequired();
        assertEq(bond, 20e6, "appeal bond floored at min(dealAmount, 50% of MIN_STAKE)");
        _fund(buyer, bond);
        vm.startPrank(buyer);
        token.approve(address(d2), bond);
        d2.appeal();
        vm.stopPrank();

        (,,,,,, uint256 drawBlk,) = court.caseOf(address(d2));
        vm.roll(drawBlk + 1);
        court.drawPanel(address(d2));
        (address[3] memory panel,) = court.panelOf(address(d2));
        vm.prank(panel[0]);
        court.vote(address(d2), 20e6, 0, keccak256("ov"));
        vm.prank(panel[1]);
        court.vote(address(d2), 20e6, 0, keccak256("ov"));

        assertEq(whaleBefore - registry.stakeOf(whale), 20e6, "whale overturn slash capped to $20 dealAmount");
    }

    function _stakePanelMainnet() internal {
        _stake(p1, 500e6, "p1");
        _stake(p2, 500e6, "p2");
        _stake(p3, 500e6, "p3");
    }

    // ─── [H-02] Unjoined Open Deal Expiry Sweep & Unilateral Stray Rescue ────

    function test_H02_unjoinedExpire_sweepsPreFundedUsdc_andCreatorRescuesStrayTokens() public {
        MockERC20 strayTok = new MockERC20("USDT", "USDT", 6);
        bytes memory openData =
            abi.encode(address(token), buyer, address(0), address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE);
        GhostEscrowV2OpenCImpl e =
            GhostEscrowV2OpenCImpl(factory.createDeal(address(openImpl), openData, bytes32(uint256(9201))));

        // Pre-join direct transfers (e.g. XMR->USDC swap + accidental stray token).
        token.mint(address(e), 750e6);
        strayTok.mint(address(e), 333e6);

        // Stranger calls permissionless expire() before creator calls cancelUnjoined().
        vm.warp(block.timestamp + DEPOSIT_TIMEOUT + 1);
        uint256 creatorUsdcBefore = token.balanceOf(buyer);
        vm.prank(stranger);
        e.expire();

        assertEq(uint256(e.state()), uint256(GhostEscrowBase.State.Expired));
        assertEq(token.balanceOf(buyer) - creatorUsdcBefore, 750e6, "pre-join USDC automatically swept on expire");

        // Stranger cannot rescue stray tokens; creator can rescue unilaterally without sellerSig.
        vm.prank(stranger);
        vm.expectRevert(bytes("not creator"));
        e.rescueToken(address(strayTok), stranger, 0, "", "");

        vm.prank(buyer);
        e.rescueToken(address(strayTok), buyer, 0, "", "");
        assertEq(strayTok.balanceOf(buyer), 333e6, "creator rescued stray ERC20 from unjoined expired deal");
    }

    // ─── [H-03] Appeal Overturn Materiality, Direction & Prevailing Pot ──────

    function test_H03_oneWeiAppealShift_doesNotSlashArb_andForfeitsBond() public {
        _stakeArbEligible();
        _stakePanel();
        GhostEscrowV2CImpl e = _createStd(bytes32(uint256(9301)));
        _fundAndOpenDisputeBy(e, buyer);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();
        address seated = e.arbitrator();
        uint256 stakeBefore = registry.stakeOf(seated);

        // Arbitrator rules 50/50.
        vm.prank(seated);
        e.rule(AMOUNT / 2, AMOUNT / 2, keccak256("orig"));

        // Buyer appeals; panel shifts by +1 wei (< 10% threshold).
        uint256 bond = e.appealBondRequired();
        _fund(buyer, bond);
        vm.startPrank(buyer);
        token.approve(address(e), bond);
        e.appeal();
        vm.stopPrank();

        (,,,,,, uint256 drawBlk,) = court.caseOf(address(e));
        vm.roll(drawBlk + 1);
        court.drawPanel(address(e));
        (address[3] memory panel,) = court.panelOf(address(e));
        uint256 p0Before = token.balanceOf(panel[0]);
        vm.prank(panel[0]);
        court.vote(address(e), AMOUNT / 2 + 1, AMOUNT / 2 - 1, keccak256("tweak"));
        vm.prank(panel[1]);
        court.vote(address(e), AMOUNT / 2 + 1, AMOUNT / 2 - 1, keccak256("tweak"));

        assertEq(registry.stakeOf(seated), stakeBefore, "1-wei shift must NOT slash original arb");
        assertEq(token.balanceOf(seated), ARB_FEE, "unslashed arb keeps fee pot");
        assertEq(token.balanceOf(panel[0]) - p0Before, bond / 3 + (bond - (bond / 3) * 3), "bond forfeited to panel");
    }

    function test_H03_worseForAppellant_doesNotSlashArb_andForfeitsBond() public {
        _stakeArbEligible();
        _stakePanel();
        GhostEscrowV2CImpl e = _createStd(bytes32(uint256(9302)));
        _fundAndOpenDisputeBy(e, buyer);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();
        address seated = e.arbitrator();
        uint256 stakeBefore = registry.stakeOf(seated);

        // Arbitrator gave buyer 40%; buyer appeals hoping for 100%, but panel gives buyer 0%!
        uint256 origB = (AMOUNT * 40) / 100;
        vm.prank(seated);
        e.rule(origB, AMOUNT - origB, keccak256("orig40"));

        uint256 bond = e.appealBondRequired();
        _fund(buyer, bond);
        vm.startPrank(buyer);
        token.approve(address(e), bond);
        e.appeal();
        vm.stopPrank();

        (,,,,,, uint256 drawBlk,) = court.caseOf(address(e));
        vm.roll(drawBlk + 1);
        court.drawPanel(address(e));
        (address[3] memory panel,) = court.panelOf(address(e));
        vm.prank(panel[0]);
        court.vote(address(e), 0, AMOUNT, keccak256("zeroBuyer"));
        vm.prank(panel[1]);
        court.vote(address(e), 0, AMOUNT, keccak256("zeroBuyer"));

        assertEq(registry.stakeOf(seated), stakeBefore, "losing appeal must NOT slash original arb");
        assertEq(token.balanceOf(buyer), 0, "losing appellant gets 0 and forfeits bond");
        assertEq(token.balanceOf(seller), AMOUNT - (AMOUNT * FEE_BPS) / 10_000, "seller receives 100% net");
    }

    function test_H03_L02_nonOpenerOverturn_paysFeePotToWinner_andUpdatesRationale() public {
        _stakeArbEligible();
        _stakePanel();
        GhostEscrowV2CImpl e = _createStd(bytes32(uint256(9303)));
        // SELLER opens the dispute; arb corruptly awards 100% to seller; BUYER appeals and wins 100%.
        _fundAndOpenDisputeBy(e, seller);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();
        address seated = e.arbitrator();
        vm.prank(seated);
        e.rule(0, AMOUNT, keccak256("corrupt"));

        uint256 bond = e.appealBondRequired();
        _fund(buyer, bond);
        vm.startPrank(buyer);
        token.approve(address(e), bond);
        e.appeal();
        vm.stopPrank();

        (,,,,,, uint256 drawBlk,) = court.caseOf(address(e));
        vm.roll(drawBlk + 1);
        court.drawPanel(address(e));
        (address[3] memory panel,) = court.panelOf(address(e));
        bytes32 appealRationale = keccak256("appeal-panel-rationale");
        vm.prank(panel[0]);
        court.vote(address(e), AMOUNT, 0, appealRationale);
        vm.prank(panel[1]);
        court.vote(address(e), AMOUNT, 0, appealRationale);

        uint256 net = AMOUNT - (AMOUNT * FEE_BPS) / 10_000;
        assertEq(token.balanceOf(seller), 0, "losing disputeOpener does NOT get fee pot refunded");
        assertEq(token.balanceOf(buyer), net + bond + ARB_FEE, "prevailing appellant gets payout + bond + fee pot");
        assertEq(e.rulingRationale(), appealRationale, "L-02: rulingRationale updated to appeal panel rationale");
    }

    // ─── [H-04] Mutual Exit During Panel Unlocks Panelists & Pays Seated ─────

    function test_H04_mutualExitDuringSeatedPanel_unlocksImmediately_andPaysPanel() public {
        uint256 hv = 30_000e6;
        _stake(p1, 3_500e6, "p1");
        _stake(p2, 3_500e6, "p2");
        _stake(p3, 3_500e6, "p3");

        GhostEscrowV2CImpl e = _createCustomStd(hv, 9401);
        _fundAndOpenDisputeBy(e, buyer);
        uint256 pot = e.arbitratorFee();

        (,,,,,, uint256 drawBlk,) = court.caseOf(address(e));
        vm.roll(drawBlk + 1);
        court.drawPanel(address(e));
        (address[3] memory panel,) = court.panelOf(address(e));
        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.openCases(panel[i]), 1);
        }

        // Parties mutually release AFTER panel was seated (attempting to front-run panel vote).
        uint256 dl = _deadline();
        bytes32 digest = SigUtils.releaseDigest(address(e), chainId, e.nonce(), dl);
        e.release(dl, _sig(buyerPk, digest), _sig(sellerPk, digest));

        assertFalse(court.isCaseActive(address(e)), "court case immediately cancelled");
        uint256 totalPaid;
        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.openCases(panel[i]), 0, "panelist openCases immediately unlocked");
            totalPaid += token.balanceOf(panel[i]);
        }
        assertEq(totalPaid, pot, "seated panel receives fee pot on post-seating mutual settlement");
    }

    // ─── [H-05] Single Arbitrator Always Paid + Proportional Reimbursement ───

    function test_H05_singleArbAlwaysPaid_andWinningOpenerReimbursedProportionally() public {
        _stakeArbEligible();
        GhostEscrowV2CImpl e = _createStd(bytes32(uint256(9501)));
        _fundAndOpenDisputeBy(e, buyer);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();

        // Arbitrator rules 75% buyer / 25% seller (buyer = disputeOpener won!).
        uint256 bGross = (AMOUNT * 75) / 100;
        vm.prank(arb);
        e.rule(bGross, AMOUNT - bGross, keccak256("75-25"));
        vm.warp(block.timestamp + e.APPEAL_WINDOW() + 1);
        e.finalize();

        // Arbitrator STILL gets 100% of ARB_FEE (no $0 bias!), and seller reimburses 75% of ARB_FEE to buyer.
        assertEq(token.balanceOf(arb), ARB_FEE, "arbitrator paid full fee even when opener wins");
        uint256 fee = (AMOUNT * FEE_BPS) / 10_000;
        uint256 remaining = AMOUNT - fee;
        uint256 rawBuyer = (bGross * remaining) / AMOUNT;
        uint256 shift = (ARB_FEE * 75) / 100;
        assertEq(token.balanceOf(buyer), rawBuyer + shift, "opener reimbursed 75% of arb fee from loser");
        assertEq(token.balanceOf(seller), (remaining - rawBuyer) - shift, "loser bears 75% of arb fee");
    }

    // ─── [H-06] Ephemeral Invite Key Blocks Seller-Open Mempool Front-Run ────

    function test_H06_sellerOpenBearerJoin_mempoolFrontRunReverts() public {
        bytes memory openData =
            abi.encode(address(token), buyer, address(0), address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE);
        GhostEscrowV2OpenCImpl e =
            GhostEscrowV2OpenCImpl(factory.createDeal(address(openImpl), openData, bytes32(uint256(9601))));
        uint256 dl = block.timestamp + 12 hours;

        // 1. Raw joiner == address(0) is rejected outright.
        bytes memory zeroInvite =
            _sig(buyerPk, SigUtils.digest(address(e), chainId, keccak256(abi.encode(JOIN_TYPEHASH, address(e), dl, address(0)))));
        vm.prank(seller);
        vm.expectRevert(bytes("zero joiner"));
        e.join(dl, address(0), zeroInvite, "");

        // 2. Ephemeral bearer link: creator signed ikAddr; seller signs ClaimJoin(deal, seller, dl) with ikPriv.
        address ikAddr = vm.addr(IK_PK);
        bytes memory inviteSig =
            _sig(buyerPk, SigUtils.digest(address(e), chainId, keccak256(abi.encode(JOIN_TYPEHASH, address(e), dl, ikAddr))));
        bytes memory sellerClaimSig = _sig(
            IK_PK,
            SigUtils.digest(address(e), chainId, keccak256(abi.encode(CLAIM_JOIN_TYPEHASH, address(e), seller, dl)))
        );

        // MEV front-runner copies calldata from mempool and broadcasts from `stranger` -> REVERTS!
        vm.prank(stranger);
        vm.expectRevert(bytes("not invited"));
        e.join(dl, ikAddr, inviteSig, sellerClaimSig);

        // Real seller's transaction mines cleanly.
        vm.prank(seller);
        e.join(dl, ikAddr, inviteSig, sellerClaimSig);
        assertTrue(e.joined());
        assertEq(e.seller(), seller);
    }

    // ─── [M-01] Late Cross-Chain Swap After Expiry Recoverable by Buyer ──────

    function test_M01_lateSwapAfterExpiry_buyerRecoversWithoutSellerSig() public {
        GhostEscrowV2CImpl e = _createStd(bytes32(uint256(9701)));
        // Buyer partially deposited 100 USDC before deadline...
        _fund(buyer, 100e6);
        vm.startPrank(buyer);
        token.approve(address(e), 100e6);
        e.deposit(100e6);
        vm.stopPrank();

        // ...then deposit window closes, expire() runs, and a delayed XMR->USDC swap of 500 USDC lands!
        vm.warp(block.timestamp + DEPOSIT_TIMEOUT + 1);
        e.expire();
        token.mint(address(e), 500e6);

        // Seller cannot hijack uncredited funds.
        vm.prank(seller);
        vm.expectRevert(bytes("not buyer"));
        e.claimUncreditedAfterExpiry();

        // Buyer recovers the late 500 USDC swap unilaterally, AND still claims the 100 USDC partial deposit!
        vm.startPrank(buyer);
        e.claimUncreditedAfterExpiry();
        assertEq(token.balanceOf(buyer), 500e6, "late swap recovered");
        assertEq(e.deposited(), 100e6, "credited deposits untouched");
        e.claimExpired();
        vm.stopPrank();
        assertEq(token.balanceOf(buyer), 600e6, "both partial deposit and late swap recovered");
    }

    // ─── [M-02] AppealCourt drawPanel Capped Re-Arms & Immediate Dismiss ─────

    function test_M02_courtDrawPanel_capsRearms_andAllowsImmediateDismiss() public {
        _stakeArbEligible();
        _stakePanel();
        GhostEscrowV2CImpl e = _createStd(bytes32(uint256(9801)));
        _fundAndOpenDisputeBy(e, buyer);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();
        vm.prank(e.arbitrator());
        e.rule(0, AMOUNT, keccak256("r"));

        uint256 bond = e.appealBondRequired();
        _fund(buyer, bond);
        vm.startPrank(buyer);
        token.approve(address(e), bond);
        e.appeal();
        vm.stopPrank();

        // Miss horizon MAX_REARMS (2) times -> re-arms twice, then 3rd miss marks exhausted!
        for (uint256 i = 0; i < 3; i++) {
            (,,,,,, uint256 db,) = court.caseOf(address(e));
            vm.roll(db + 300);
            court.drawPanel(address(e));
        }
        (uint8 rearms, bool exhausted) = court.rearmsOf(address(e));
        assertEq(rearms, 2);
        assertTrue(exhausted, "court draw marked exhausted");

        // Immediate dismiss succeeds without waiting 7 days, refunding bond to appellant.
        uint256 buyerBefore = token.balanceOf(buyer);
        court.dismiss(address(e));
        assertEq(token.balanceOf(buyer) - buyerBefore, bond, "bond refunded immediately on exhaustion");
    }

    // ─── [M-03] Sub-Floor Slash Pruning & MAX_ARBITRATORS Floor ─────────────

    function test_M03_subFloorSlashPruned_andUnbondingDelayPreserved() public {
        _deployMainnetProfile();
        _stake(arb, MAINNET_MIN_STAKE, "arb250"); // exact $250 floor (covers $2,500 deal)

        GhostEscrowV2CImpl d1 = _createCustomStd(2_500e6, 9901);
        _fundAndOpenDisputeBy(d1, buyer);

        vm.roll(d1.drawBlock() + 1);
        d1.drawArbitrator();
        assertEq(d1.arbitrator(), arb);

        // M-03: SLA timeout slash on d1 drops `arb` from $250 to $225 (< MIN_STAKE) -> pruned from _arbList!
        vm.warp(block.timestamp + SLA_DURATION + 1);
        d1.slashForTimeout();
        assertEq(registry.stakeOf(arb), 225e6);
        assertEq(registry.arbCount(), 0, "sub-floor slashed arb pruned from draw list");
        assertFalse(registry.isEligible(arb, 10e6), "sub-floor arb ineligible until topped up");

        // Remaining $225 still respects the 21-day UNBONDING_DELAY (no instant exit bypass).
        vm.prank(arb);
        registry.requestUnbond(225e6);
        vm.prank(arb);
        vm.expectRevert(bytes("nothing matured"));
        registry.withdraw();
        vm.warp(block.timestamp + UNBONDING + 1);
        vm.prank(arb);
        registry.withdraw();
        assertEq(token.balanceOf(arb), 225e6);
    }

    // ─── [H-01] Genesis Templates Active at Deploy + 48h Post-Deploy Timelock ─

    function test_H01_genesisTemplatesActiveAtDeploy_andPostDeployEnforces48hTimelock() public {
        uint256 nextNonce = vm.getNonce(address(this));
        // Deploy sequence: stdImpl (nonce N), openImpl (nonce N+1), factory (nonce N+2).
        address predictedFactory = vm.computeCreateAddress(address(this), nextNonce + 2);
        GhostEscrowV2CImpl gStd =
            new GhostEscrowV2CImpl(predictedFactory, registry, MAINNET_HV_THRESHOLD, 100, 5e6, 1, 1e5, address(0));
        GhostEscrowV2OpenCImpl gOpen =
            new GhostEscrowV2OpenCImpl(predictedFactory, registry, MAINNET_HV_THRESHOLD, 100, 5e6, 1, 1e5, address(0));
        address[] memory genesis = new address[](2);
        genesis[0] = address(gStd);
        genesis[1] = address(gOpen);

        EscrowCloneFactory prodFactory =
            new EscrowCloneFactory(registry, feeRecipient, 50, 48 hours, address(this), genesis);
        assertEq(address(prodFactory), predictedFactory);
        assertEq(prodFactory.activationDelay(), 48 hours);

        // Genesis templates can create deals immediately at t = 0 without waiting 48h.
        address liveDeal = prodFactory.createDeal(address(gStd), _initData(buyer, seller), bytes32(uint256(7001)));
        assertTrue(prodFactory.isEscrow(liveDeal));

        // Any subsequent template added via addTemplate() MUST wait the full 48h timelock.
        GhostEscrowV2CImpl futureTpl =
            new GhostEscrowV2CImpl(predictedFactory, registry, MAINNET_HV_THRESHOLD, 100, 5e6, 1, 1e5, address(0));
        prodFactory.addTemplate(address(futureTpl));
        vm.expectRevert(bytes("template not active"));
        prodFactory.createDeal(address(futureTpl), _initData(buyer, seller), bytes32(uint256(7002)));

        vm.warp(block.timestamp + 48 hours);
        address futureDeal = prodFactory.createDeal(address(futureTpl), _initData(buyer, seller), bytes32(uint256(7002)));
        assertTrue(prodFactory.isEscrow(futureDeal));
    }

    // ─── Fuzz: Draw List Always Enforces MIN_STAKE Even Under Slashes ────────

    function testFuzz_M03_drawListAlwaysAboveMinStakeUnderSlashes(
        uint8[16] memory actorSeeds,
        uint8[16] memory actions,
        uint16[16] memory rawAmts
    ) public {
        _deployMainnetProfile();
        address[4] memory actors = [arb, p1, p2, p3];
        uint256 totalSlashedToCourt;

        for (uint256 i = 0; i < 16; i++) {
            address who = actors[actorSeeds[i] % 4];
            uint256 act = actions[i] % 4;
            uint256 amt = (uint256(rawAmts[i]) % 1000 + 1) * 1e6;

            if (act == 0) {
                token.mint(who, amt);
                vm.startPrank(who);
                token.approve(address(registry), amt);
                try registry.stake(amt, "pk") {} catch {}
                vm.stopPrank();
            } else if (act == 1) {
                vm.prank(who);
                try registry.requestUnbond(amt) {} catch {}
            } else if (act == 2) {
                vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
                vm.prank(who);
                try registry.withdraw() {} catch {}
            } else {
                vm.prank(address(court));
                try registry.slashOnOverturn(who, amt * 10) returns (uint256 s) {
                    totalSlashedToCourt += s;
                } catch {}
            }
            vm.roll(vm.getBlockNumber() + 1);

            // Invariant: EVERY address in `_arbList` has gross stake >= MAINNET_MIN_STAKE!
            uint256 n = registry.arbCount();
            for (uint256 j = 0; j < n; j++) {
                assertGe(registry.stakeOf(registry.arbAt(j)), MAINNET_MIN_STAKE, "sub-floor stub in _arbList");
            }
        }

        uint256 sumStakes;
        for (uint256 a = 0; a < 4; a++) sumStakes += registry.stakeOf(actors[a]);
        assertEq(token.balanceOf(address(registry)), sumStakes, "registry solvent after slashes");
        assertEq(token.balanceOf(address(court)), totalSlashedToCourt, "court holds exact overturn slashes");
    }
}
