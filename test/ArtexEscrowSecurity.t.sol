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

/// @dev Adversarial regressions for Artex #850 / Finding #68 and related Mainnet-critical
///      arbitrator-selection & JIT-staking exploits:
///      1. AppealCourt missing R5 anti-JIT check (JIT Sybil panel hijack on >= $25k deals & appeals).
///      2. Contiguous index-walk + post-drawBlock `arbCount()` grinding (replaced by Rendezvous Hashing).
///      3. $50 pre-park + JIT top-up & rolling-unbond bypass (closed by historical free-stake checkpoints).
contract ArtexEscrowSecurityTest is GhostTestBaseD {
    uint256 internal constant HV_DEAL = 26_000e6; // exact Artex #850 deal size (> 25k threshold)
    uint256 internal constant HV_STAKE = 3_000e6; // covers $30k (> $26k)
    uint256 internal constant MIN_STAKE = 50e6;

    function setUp() public override {
        super.setUp();
        // Re-deploy triad with Mainnet MIN_STAKE = 50e6 so dust/pre-park attacks match live config.
        registry = new ArbitratorRegistry(
            IERC20(address(token)), STAKE_MULTIPLE, UNBONDING, SLA_DURATION, SLA_SLASH_BPS, OVERTURN_SLASH_BPS, MIN_STAKE, address(this)
        );
        factory = new EscrowCloneFactory(registry, feeRecipient, FEE_BPS, 0, address(this), new address[](0));
        court = new AppealCourt(registry);
        registry.setFactory(address(factory));
        registry.setCourt(address(court));
        stdImpl = new GhostEscrowV2CImpl(address(factory), registry, 25_000e6, 100, 5e6, 1, 1e5, address(0));
        openImpl = new GhostEscrowV2OpenCImpl(address(factory), registry, 25_000e6, 100, 5e6, 1, 1e5, address(0));
        factory.addTemplate(address(stdImpl));
        factory.addTemplate(address(openImpl));
    }

    // ─── helpers ─────────────────────────────────────────────────────────────

    function _stakeNoRoll(address who, uint256 amt, string memory pubkey) internal {
        token.mint(who, amt);
        vm.startPrank(who);
        token.approve(address(registry), amt);
        registry.stake(amt, pubkey);
        vm.stopPrank();
    }

    function _createDeal(uint256 dealAmt, uint256 salt) internal returns (GhostEscrowV2CImpl e) {
        bytes memory data =
            abi.encode(address(token), buyer, seller, address(0), dealAmt, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE);
        e = GhostEscrowV2CImpl(factory.createDeal(address(stdImpl), data, bytes32(salt)));
    }

    function _fundAndDispute(GhostEscrowV2CImpl e) internal {
        uint256 amt = e.dealAmount();
        uint256 fee = e.arbitratorFee();
        token.mint(buyer, amt + fee);
        vm.startPrank(buyer);
        token.approve(address(e), amt + fee);
        e.deposit(amt);
        e.openDispute();
        vm.stopPrank();
    }

    function _isIn(address target, address[] memory list) internal pure returns (bool) {
        for (uint256 i = 0; i < list.length; i++) {
            if (list[i] == target) return true;
        }
        return false;
    }

    // ─── 1. Artex #850: 30 JIT Sybils cannot enter high-value panels ─────────

    function test_Artex850_JitSybilPanelAttack_Blocked() public {
        // 5 honest pre-existing arbitrators staked before the deals.
        address[] memory honest = new address[](5);
        for (uint256 i = 0; i < 5; i++) {
            honest[i] = address(uint160(0x1000 + i));
            _stakeNoRoll(honest[i], HV_STAKE, "honest");
        }
        vm.roll(vm.getBlockNumber() + 5);

        // Victim creates 5 x $26,000 deals (exact Artex #850 scenario).
        GhostEscrowV2CImpl[5] memory deals;
        for (uint256 d = 0; d < 5; d++) {
            deals[d] = _createDeal(HV_DEAL, 100 + d);
        }

        // Attacker stakes 15 Sybils in the SAME block as deal creation, and 15 in the NEXT block.
        address[] memory sybils = new address[](30);
        for (uint256 i = 0; i < 15; i++) {
            sybils[i] = address(uint160(0x5EB100 + i));
            _stakeNoRoll(sybils[i], HV_STAKE, "sybil-same-block");
        }
        vm.roll(vm.getBlockNumber() + 1);
        for (uint256 i = 15; i < 30; i++) {
            sybils[i] = address(uint160(0x5EB100 + i));
            _stakeNoRoll(sybils[i], HV_STAKE, "sybil-next-block");
        }
        assertEq(registry.arbCount(), 35, "arbCount inflated from 5 to 35");

        // Open disputes and draw panels on all 5 deals: ZERO Sybils may ever be seated.
        for (uint256 d = 0; d < 5; d++) {
            _fundAndDispute(deals[d]);
            (,,,,,, uint256 drawBlock,) = court.caseOf(address(deals[d]));
            vm.roll(drawBlock + 1);
            court.drawPanel(address(deals[d]));
            (address[3] memory panel, uint8 len) = court.panelOf(address(deals[d]));
            assertEq(uint256(len), 3, "honest pool seats 3 members");
            for (uint256 j = 0; j < 3; j++) {
                assertFalse(_isIn(panel[j], sybils), "JIT sybil hijacked panel seat");
                assertTrue(_isIn(panel[j], honest), "panel seat must be pre-existing honest arb");
            }
            assertTrue(panel[0] != panel[1] && panel[1] != panel[2] && panel[0] != panel[2], "distinct panel");
        }
    }

    // ─── 2. JIT Sybils cannot enter <$25k appeal panels either ───────────────

    function test_Artex850_JitSybilAppealPanel_Blocked() public {
        address[] memory honest = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            honest[i] = address(uint160(0x2000 + i));
            _stakeNoRoll(honest[i], 1_000e6, "honest");
        }
        vm.roll(vm.getBlockNumber() + 3);

        GhostEscrowV2CImpl e = _createDeal(AMOUNT, 200);

        // Attacker floods 30 Sybils AFTER deal creation.
        vm.roll(vm.getBlockNumber() + 1);
        address[] memory sybils = new address[](30);
        for (uint256 i = 0; i < 30; i++) {
            sybils[i] = address(uint160(0x6EB100 + i));
            _stakeNoRoll(sybils[i], 5_000e6, "sybil-appeal");
        }

        _fundAndDispute(e);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();
        address firstArb = e.arbitrator();
        assertTrue(_isIn(firstArb, honest), "single arb must be pre-existing honest");

        vm.prank(firstArb);
        e.rule(0, AMOUNT, keccak256("r"));
        uint256 bond = (AMOUNT * e.APPEAL_BOND_BPS()) / 10_000;
        token.mint(buyer, bond);
        vm.startPrank(buyer);
        token.approve(address(e), bond);
        e.appeal();
        vm.stopPrank();

        (,,,,,, uint256 drawBlock,) = court.caseOf(address(e));
        vm.roll(drawBlock + 1);
        court.drawPanel(address(e));
        (address[3] memory panel, uint8 len) = court.panelOf(address(e));
        assertEq(uint256(len), 3);
        for (uint256 j = 0; j < 3; j++) {
            assertTrue(panel[j] != firstArb, "original arb excluded");
            assertFalse(_isIn(panel[j], sybils), "JIT sybil hijacked appeal panel");
            assertTrue(_isIn(panel[j], honest), "appeal panel must be pre-existing honest");
        }
    }

    // ─── 3. $50 Pre-Park + JIT Top-Up Blocked (Single & Panel) ───────────────

    function test_PreParkMinStake_JitTopUp_BlockedForSingleAndPanel() public {
        // 4 honest arbitrators with $3,000 before deal creation.
        address[] memory honest = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            honest[i] = address(uint160(0x3000 + i));
            _stakeNoRoll(honest[i], HV_STAKE, "honest");
        }
        // 10 attacker Sybils pre-parked with $50 MIN_STAKE strictly BEFORE deal creation.
        address[] memory preParked = new address[](10);
        for (uint256 i = 0; i < 10; i++) {
            preParked[i] = address(uint160(0x7EB100 + i));
            _stakeNoRoll(preParked[i], MIN_STAKE, "prepark");
        }
        vm.roll(vm.getBlockNumber() + 10);

        // Deals created at block B: $26k HV panel deal and $10k single-arb deal.
        GhostEscrowV2CImpl hvDeal = _createDeal(HV_DEAL, 301);
        GhostEscrowV2CImpl lvDeal = _createDeal(10_000e6, 302);
        uint256 dealBlock = hvDeal.createdAtBlock();
        assertEq(lvDeal.createdAtBlock(), dealBlock);

        // Attacker tops up first 5 Sybils in the SAME block B, and next 5 in block B+1.
        for (uint256 i = 0; i < 5; i++) {
            _stakeNoRoll(preParked[i], HV_STAKE - MIN_STAKE, "");
        }
        vm.roll(vm.getBlockNumber() + 1);
        for (uint256 i = 5; i < 10; i++) {
            _stakeNoRoll(preParked[i], HV_STAKE - MIN_STAKE, "");
        }

        // Honest arb[0] ALSO tops up after deal creation — must REMAIN eligible using pre-deal stake!
        _stakeNoRoll(honest[0], 1_000e6, "");
        assertEq(registry.freeStakeBeforeBlock(honest[0], dealBlock), HV_STAKE);
        assertEq(registry.effectiveStakeBefore(honest[0], dealBlock), HV_STAKE);

        // Every pre-parked Sybil has current stake $3,000, old stakedSinceBlock < dealBlock,
        // BUT historical free stake before dealBlock == $50 -> NOT eligible for $10k or $26k!
        for (uint256 i = 0; i < 10; i++) {
            assertEq(registry.stakeOf(preParked[i]), HV_STAKE);
            assertLt(registry.stakedSinceBlockOf(preParked[i]), dealBlock);
            assertEq(registry.freeStakeBeforeBlock(preParked[i], dealBlock), MIN_STAKE);
            assertEq(registry.effectiveStakeBefore(preParked[i], dealBlock), MIN_STAKE);
        }

        // Verify across 30 seeds: neither drawEligible ($10k) nor drawPanel ($26k) EVER picks a pre-parked Sybil.
        uint256 drawBlk = vm.getBlockNumber();
        for (uint256 s = 0; s < 30; s++) {
            bytes32 seed = keccak256(abi.encode("prepark-seed", s));
            address single = registry.drawEligible(seed, 10_000e6, buyer, seller, dealBlock, drawBlk);
            assertTrue(_isIn(single, honest), "pre-parked top-up Sybil won drawEligible");
            assertFalse(_isIn(single, preParked));

            (address[3] memory panel, uint8 len) =
                registry.drawPanel(seed, HV_DEAL, buyer, seller, address(0), dealBlock, drawBlk);
            assertEq(uint256(len), 3);
            for (uint256 j = 0; j < 3; j++) {
                assertTrue(_isIn(panel[j], honest), "pre-parked top-up Sybil won drawPanel");
                assertFalse(_isIn(panel[j], preParked));
            }
        }
    }

    // ─── 4. Post-drawBlock arbCount() Grinding Immunity (Rendezvous) ─────────

    function test_PostDrawBlock_ArbCountGrinding_RendezvousInvariant() public {
        for (uint256 i = 0; i < 8; i++) {
            _stakeNoRoll(address(uint160(0x4000 + i)), HV_STAKE, "h");
        }
        // Also stake an ineligible dust arb (50 USDC) that we will remove via swap-and-pop to shuffle _arbList.
        address dustToRemove = address(uint160(0x4999));
        _stakeNoRoll(dustToRemove, MIN_STAKE, "dust");
        vm.prank(dustToRemove);
        registry.requestUnbond(MIN_STAKE);
        vm.roll(vm.getBlockNumber() + 5);

        GhostEscrowV2CImpl lv = _createDeal(10_000e6, 401);
        GhostEscrowV2CImpl hv = _createDeal(HV_DEAL, 402);
        _fundAndDispute(lv);
        _fundAndDispute(hv);

        // Roll past drawBlock so blockhash(drawBlock) is FIXED and known to any attacker.
        (,,,,,, uint256 panelDrawBlock,) = court.caseOf(address(hv));
        uint256 lvDrawBlock = lv.drawBlock();
        uint256 targetRoll = panelDrawBlock > lvDrawBlock ? panelDrawBlock + 1 : lvDrawBlock + 1;
        vm.roll(targetRoll);

        bytes32 lvSeed = keccak256(abi.encode(address(lv), blockhash(lvDrawBlock)));
        bytes32 hvSeed = keccak256(abi.encode(address(hv), blockhash(panelDrawBlock)));

        address baseSingle = registry.drawEligible(lvSeed, 10_000e6, buyer, seller, lv.createdAtBlock(), lvDrawBlock);
        (address[3] memory basePanel, uint8 baseLen) =
            registry.drawPanel(hvSeed, HV_DEAL, buyer, seller, address(0), hv.createdAtBlock(), panelDrawBlock);
        assertTrue(baseSingle != address(0));
        assertEq(uint256(baseLen), 3);

        // Now attacker mutates arbCount (+1, +5, +30) AND removes dustToRemove via swap-and-pop (shuffling _arbList).
        uint256[3] memory bursts = [uint256(1), uint256(5), uint256(24)];
        uint256 sybilId;
        for (uint256 b = 0; b < bursts.length; b++) {
            for (uint256 k = 0; k < bursts[b]; k++) {
                _stakeNoRoll(address(uint160(0x8EB100 + sybilId++)), HV_STAKE, "grind");
            }
            if (b == 1) {
                // Swap-and-pop shuffle of _arbList while seed is fixed.
                vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
                vm.prank(dustToRemove);
                registry.withdraw();
            }

            address afterSingle = registry.drawEligible(lvSeed, 10_000e6, buyer, seller, lv.createdAtBlock(), lvDrawBlock);
            (address[3] memory afterPanel, uint8 afterLen) =
                registry.drawPanel(hvSeed, HV_DEAL, buyer, seller, address(0), hv.createdAtBlock(), panelDrawBlock);

            assertEq(afterSingle, baseSingle, "drawEligible changed when arbCount/list mutated");
            assertEq(uint256(afterLen), uint256(baseLen));
            assertEq(afterPanel[0], basePanel[0], "panel[0] changed when arbCount/list mutated");
            assertEq(afterPanel[1], basePanel[1], "panel[1] changed when arbCount/list mutated");
            assertEq(afterPanel[2], basePanel[2], "panel[2] changed when arbCount/list mutated");
        }
    }

    // ─── 5. Contiguous Sybil Cluster Immunity (No Run-Bias) ──────────────────

    function test_ContiguousSybilCluster_NoContiguousRunBias() public {
        address[] memory honest = new address[](10);
        address[] memory sybils = new address[](10);
        for (uint256 i = 0; i < 10; i++) {
            honest[i] = address(uint160(0x5000 + i));
            _stakeNoRoll(honest[i], HV_STAKE, "h");
        }
        // 10 Sybils staked contiguously at the tail of _arbList (all legitimately pre-staked).
        for (uint256 i = 0; i < 10; i++) {
            sybils[i] = address(uint160(0x5100 + i));
            _stakeNoRoll(sybils[i], HV_STAKE, "s");
        }
        vm.roll(vm.getBlockNumber() + 2);
        uint256 dealBlock = vm.getBlockNumber();

        uint256 mixedPanels;
        uint256 pureSybilPanels;
        uint256 pureHonestPanels;
        for (uint256 s = 0; s < 60; s++) {
            (address[3] memory panel, uint8 len) = registry.drawPanel(
                keccak256(abi.encode("cluster-test", s)), HV_DEAL, buyer, seller, address(0), dealBlock, dealBlock
            );
            assertEq(uint256(len), 3);
            assertTrue(panel[0] != panel[1] && panel[1] != panel[2] && panel[0] != panel[2]);
            uint256 sybCount;
            for (uint256 j = 0; j < 3; j++) {
                if (_isIn(panel[j], sybils)) sybCount++;
            }
            if (sybCount == 3) pureSybilPanels++;
            else if (sybCount == 0) pureHonestPanels++;
            else mixedPanels++;
        }
        // Under uniform sampling (10/20), E[mixed] = 47.4 / 60 (78.9%), E[pureSybil] = 6.3 / 60 (10.5%).
        // Under the old contiguous walk, E[mixed] was only ~6 / 60 (10%) and E[pureSybil] was ~24 / 60 (40%).
        assertGt(mixedPanels, 35, "panels must mix across list positions (no contiguous clustering)");
        assertLt(pureSybilPanels, 18, "pure-sybil panels must not be inflated by tail clustering");
        assertGt(pureHonestPanels + mixedPanels, 42);
    }

    // ─── 6. Withdraw-to-Zero + Re-Stake Checkpoint Isolation ─────────────────

    function test_WithdrawToZeroAndRestake_CheckpointIsolation() public {
        address flipper = address(uint160(0x6001));
        _stakeNoRoll(flipper, HV_STAKE, "f");
        vm.roll(vm.getBlockNumber() + 5);

        vm.prank(flipper);
        registry.requestUnbond(HV_STAKE);
        vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
        vm.roll(vm.getBlockNumber() + 5);
        vm.prank(flipper);
        registry.withdraw();
        assertEq(registry.stakeOf(flipper), 0);
        assertEq(registry.stakedSinceBlockOf(flipper), 0);

        vm.roll(vm.getBlockNumber() + 5);
        uint256 dealBlock = vm.getBlockNumber();
        assertEq(registry.freeStakeBeforeBlock(flipper, dealBlock), 0);

        // Re-stake after deal creation: must remain ineligible for dealBlock.
        vm.roll(vm.getBlockNumber() + 1);
        _stakeNoRoll(flipper, HV_STAKE, "f2");
        assertEq(registry.freeStakeBeforeBlock(flipper, dealBlock), 0);
        assertEq(registry.effectiveStakeBefore(flipper, dealBlock), 0);
        assertEq(registry.drawEligible(keccak256("s"), HV_DEAL, buyer, seller, dealBlock, vm.getBlockNumber()), address(0));
    }

    // ─── 7. Rolling-Unbond Withdraw + Re-Stake Trick Blocked ─────────────────

    function test_RollingUnbondTrick_BlockedByFreeStakeCheckpoint() public {
        address trickster = address(uint160(0x7001));
        _stakeNoRoll(trickster, HV_STAKE, "t");
        vm.roll(vm.getBlockNumber() + 5);

        // Queue unbond of $2,950 (leaving $50 MIN_STAKE so stakedSinceBlock is preserved!).
        vm.prank(trickster);
        registry.requestUnbond(HV_STAKE - MIN_STAKE);
        vm.roll(vm.getBlockNumber() + 5);

        // Deal created while trickster only has $50 free stake.
        uint256 dealBlock = vm.getBlockNumber();
        assertEq(registry.freeStakeBeforeBlock(trickster, dealBlock), MIN_STAKE);

        // 21 days later: withdraw $2,950 (never hit 0 -> old stakedSinceBlock preserved!) and re-stake $2,950.
        vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(trickster);
        registry.withdraw();
        _stakeNoRoll(trickster, HV_STAKE - MIN_STAKE, "");

        assertEq(registry.stakeOf(trickster), HV_STAKE);
        assertEq(registry.freeStakeOf(trickster), HV_STAKE);
        assertLt(registry.stakedSinceBlockOf(trickster), dealBlock);
        // Historical free-stake checkpoint catches the rolling-unbond trick!
        assertEq(registry.freeStakeBeforeBlock(trickster, dealBlock), MIN_STAKE);
        assertEq(registry.effectiveStakeBefore(trickster, dealBlock), MIN_STAKE);
        assertEq(registry.drawEligible(keccak256("s"), HV_DEAL, buyer, seller, dealBlock, vm.getBlockNumber()), address(0));
    }

    // ─── 8. Post-Creation Slash or Unbond Immediately Caps Effective Stake ───

    function test_PostCreationSlashOrUnbond_CapsEffectiveStake() public {
        address a1 = address(uint160(0x8001));
        address a2 = address(uint160(0x8002));
        _stakeNoRoll(a1, HV_STAKE, "a1");
        _stakeNoRoll(a2, HV_STAKE, "a2");
        vm.roll(vm.getBlockNumber() + 5);

        uint256 dealBlock = vm.getBlockNumber();
        assertEq(registry.effectiveStakeBefore(a1, dealBlock), HV_STAKE);
        assertEq(registry.effectiveStakeBefore(a2, dealBlock), HV_STAKE);

        // a1 queues $1,000 unbond after deal creation -> freeStake drops to $2,000 (< $2,600 required).
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(a1);
        registry.requestUnbond(1_000e6);
        assertEq(registry.effectiveStakeBefore(a1, dealBlock), 2_000e6);

        // a2 gets overturn-slashed 50% on a $30k deal by court -> stake drops to $1,500 (< $2,600 required).
        vm.prank(address(court));
        registry.slashOnOverturn(a2, 30_000e6);
        assertEq(registry.effectiveStakeBefore(a2, dealBlock), 1_500e6);

        // Neither can be drawn for the $26k deal anymore.
        uint256 nowBlk = vm.getBlockNumber();
        assertEq(registry.drawEligible(keccak256("s"), HV_DEAL, buyer, seller, dealBlock, nowBlk), address(0));
        // Both CAN still cover a $15k deal ($1,500 * 10 == $15,000).
        address drawn = registry.drawEligible(keccak256("s"), 15_000e6, buyer, seller, dealBlock, nowBlk);
        assertTrue(drawn == a1 || drawn == a2);
    }

    // ─── 9. Fuzz: Binary Search Matches Exact Historical Ground Truth ────────

    function testFuzz_FreeStakeBeforeBlock_BinarySearchExact(uint8[12] memory ops, uint16[12] memory deltas) public {
        address actor = address(uint160(0x9001));
        uint256 startBlock = vm.getBlockNumber();
        uint256[] memory expectedAtEndOfBlock = new uint256[](60);
        uint256 curOffset = 0;

        for (uint256 i = 0; i < 12; i++) {
            uint256 step = uint256(ops[i] % 4); // 0 = same block, 1..3 = advance blocks
            if (step > 0) {
                uint256 prevVal = expectedAtEndOfBlock[curOffset];
                for (uint256 s = 0; s < step; s++) {
                    curOffset++;
                    expectedAtEndOfBlock[curOffset] = prevVal;
                }
                vm.roll(startBlock + curOffset);
            }

            uint256 action = (ops[i] >> 2) % 4;
            uint256 amt = (uint256(deltas[i]) % 500 + 50) * 1e6;
            if (action == 0 || registry.stakeOf(actor) == 0) {
                token.mint(actor, amt);
                vm.startPrank(actor);
                token.approve(address(registry), amt);
                try registry.stake(amt, "pk") {} catch {}
                vm.stopPrank();
            } else if (action == 1) {
                uint256 free = registry.freeStakeOf(actor);
                if (free >= MIN_STAKE * 2) {
                    uint256 unb = (amt % (free - MIN_STAKE)) + 1;
                    vm.prank(actor);
                    try registry.requestUnbond(unb) {} catch {}
                }
            } else if (action == 2) {
                vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
                vm.prank(actor);
                try registry.withdraw() {} catch {}
            } else {
                vm.prank(address(court));
                try registry.slashOnOverturn(actor, 100_000e6) {} catch {}
            }
            expectedAtEndOfBlock[curOffset] = registry.freeStakeOf(actor);
        }

        // Query EVERY block from 0 to startBlock + curOffset + 2 and verify exact match!
        assertEq(registry.freeStakeBeforeBlock(actor, 0), 0, "block 0");
        assertEq(registry.freeStakeBeforeBlock(actor, startBlock), 0, "before first stake");
        for (uint256 offset = 1; offset <= curOffset + 2; offset++) {
            uint256 queryBlock = startBlock + offset;
            uint256 refIdx = offset - 1 <= curOffset ? offset - 1 : curOffset;
            assertEq(
                registry.freeStakeBeforeBlock(actor, queryBlock),
                expectedAtEndOfBlock[refIdx],
                "checkpoint binary search mismatch"
            );
        }
    }

    // ─── 10. Escalated Sub-Threshold Panel Ruling Is Final (Gemini Pro HIGH-1) ─

    function test_EscalatedPanelRuling_IsFinal_CannotAppealWithZeroArb() public {
        for (uint256 i = 0; i < 4; i++) {
            _stakeNoRoll(address(uint160(0xA000 + i)), 1_000e6, "arb");
        }
        vm.roll(vm.getBlockNumber() + 3);

        // Standard clone: single arb misses SLA -> slashForTimeout -> escalateAfterTimeout -> 3-panel rules.
        GhostEscrowV2CImpl e = _createDeal(AMOUNT, 1001);
        _fundAndDispute(e);
        vm.roll(e.drawBlock() + 1);
        e.drawArbitrator();
        vm.warp(vm.getBlockTimestamp() + SLA_DURATION + 1);
        e.slashForTimeout();
        vm.prank(buyer);
        e.escalateAfterTimeout();
        (,,,,,, uint256 drawBlock,) = court.caseOf(address(e));
        vm.roll(drawBlock + 1);
        court.drawPanel(address(e));
        (address[3] memory panel,) = court.panelOf(address(e));
        vm.prank(panel[0]);
        court.vote(address(e), AMOUNT, 0, keccak256("esc"));
        vm.prank(panel[1]);
        court.vote(address(e), AMOUNT, 0, keccak256("esc"));
        // v5.2 L-01: escalated 3-panel rulings settle immediately to Completed (no dead 48h appeal hold).
        assertEq(uint256(e.state()), uint256(GhostEscrowBase.State.Completed));

        // Attempting to appeal the settled escalated 3-panel ruling MUST revert.
        uint256 bond = e.appealBondRequired();
        token.mint(seller, bond);
        vm.startPrank(seller);
        token.approve(address(e), bond);
        vm.expectRevert(bytes("not ruled-pending"));
        e.appeal();
        vm.stopPrank();
    }

    // ─── 11. Post-drawBlock Selective Top-Up Re-Entry Blocked (Gemini Pro MED-1)

    function test_PostDrawBlock_SelectiveTopUpReentry_Blocked() public {
        address honest = address(uint160(0xB001));
        address opportunistic = address(uint160(0xB002));
        _stakeNoRoll(honest, HV_STAKE, "h");
        _stakeNoRoll(opportunistic, HV_STAKE, "opp");
        vm.roll(vm.getBlockNumber() + 5);

        // Deal created at block B while BOTH have $3,000.
        GhostEscrowV2CImpl e = _createDeal(10_000e6, 1101);
        uint256 dealBlock = e.createdAtBlock();

        // Opportunistic arb unbonds $2,500 after deal creation (dropping freeStake to $500 < $1,000 needed for $10k).
        vm.roll(vm.getBlockNumber() + 2);
        vm.prank(opportunistic);
        registry.requestUnbond(2_500e6);
        assertEq(registry.freeStakeOf(opportunistic), 500e6);

        // Dispute opens -> drawBlock is mined while opportunistic arb only has $500 free stake.
        _fundAndDispute(e);
        uint256 drawBlk = e.drawBlock();
        vm.roll(drawBlk + 1);

        // Now blockhash(drawBlk) is public! Opportunistic arb tops up $2,500 AFTER drawBlock to try re-entering.
        _stakeNoRoll(opportunistic, 2_500e6, "");
        assertEq(registry.freeStakeOf(opportunistic), 3_000e6);
        assertEq(registry.freeStakeBeforeBlock(opportunistic, dealBlock), 3_000e6);
        // Historical free stake strictly before drawBlk was only $500 -> BLOCKED from re-entering!
        assertEq(registry.freeStakeBeforeBlock(opportunistic, drawBlk), 500e6);

        for (uint256 s = 0; s < 20; s++) {
            address picked = registry.drawEligible(
                keccak256(abi.encode("reentry", s)), 10_000e6, buyer, seller, dealBlock, drawBlk
            );
            assertEq(picked, honest, "post-drawBlock selective top-up must never win");
        }
    }

    // ─── 12. 1-Wei Sub-Floor Stub Bloat Attack Blocked (Claude MEDIUM-1) ─────

    function test_SubFloorOneWeiStubBloat_Blocked() public {
        address bloater = address(uint160(0xC001));
        _stakeNoRoll(bloater, MIN_STAKE, "b");
        vm.prank(bloater);
        registry.requestUnbond(MIN_STAKE);

        // Trying to stake 1 wei while full MIN_STAKE is unbonding MUST revert ("below min stake").
        token.mint(bloater, MIN_STAKE);
        vm.startPrank(bloater);
        token.approve(address(registry), MIN_STAKE);
        vm.expectRevert(bytes("below min stake"));
        registry.stake(1, "");
        vm.expectRevert(bytes("below min stake"));
        registry.stake(MIN_STAKE - 1, "");
        // Staking a full MIN_STAKE (leaving >= MIN_STAKE free after unbond matures) is allowed.
        registry.stake(MIN_STAKE, "");
        vm.stopPrank();

        vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
        vm.prank(bloater);
        registry.withdraw();
        assertEq(registry.stakeOf(bloater), MIN_STAKE, "residual stake remains >= MIN_STAKE");
    }

    // ─── 13. Slash-to-Zero Clears Pending Tranches Cleanly (Gemini Pro LOW-1)

    function test_SlashToZero_ClearsPendingTranchesOnRestake() public {
        // Deploy registry with 100% overturn slash to test slash-to-zero with pending tranches.
        ArbitratorRegistry reg100 = new ArbitratorRegistry(
            IERC20(address(token)), STAKE_MULTIPLE, UNBONDING, SLA_DURATION, SLA_SLASH_BPS, 10_000, MIN_STAKE, address(this)
        );
        reg100.setCourt(address(court));

        address victimArb = address(uint160(0xD001));
        token.mint(victimArb, 500e6);
        vm.startPrank(victimArb);
        token.approve(address(reg100), 500e6);
        reg100.stake(200e6, "v1");
        reg100.requestUnbond(100e6);
        vm.stopPrank();

        // 100% overturn slash on a $2k deal ($200 tier stake) drains stake to 0 -> _exit must wipe stale pendingTotal and tranches!
        vm.prank(address(court));
        reg100.slashOnOverturn(victimArb, 2_000e6);
        assertEq(reg100.stakeOf(victimArb), 0);
        (uint256 pend,) = reg100.pendingUnbondOf(victimArb);
        assertEq(pend, 0, "stale pendingTotal cleared on _exit");
        (uint256[] memory amts,) = reg100.pendingTranches(victimArb);
        assertEq(amts.length, 0, "stale tranches cleared on _exit");

        // Re-staking starts completely clean (full freeStake, cannot withdraw old tranche early).
        vm.prank(victimArb);
        reg100.stake(100e6, "v2");
        assertEq(reg100.freeStakeOf(victimArb), 100e6, "re-stake has full free stake");
        vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
        vm.prank(victimArb);
        vm.expectRevert(bytes("nothing matured"));
        reg100.withdraw();
    }

    // ─── 14. Eligible-Set Permutation Matches Exact Reference HRW Sort (Codex LOW-2)

    function test_EligibleSetPermutation_MatchesReferenceHRWSort() public {
        // Stake buyer, seller, and excluded arb as FULLY ELIGIBLE (must still be excluded!).
        address excludedArb = address(uint160(0xE099));
        _stakeNoRoll(buyer, HV_STAKE, "b");
        _stakeNoRoll(seller, HV_STAKE, "s");
        _stakeNoRoll(excludedArb, HV_STAKE, "ex");

        // Place `toRemove` in the MIDDLE of `pool[0..5]` so swap-and-pop moves `pool[5]` ahead of `pool[2..4]`,
        // genuinely permuting the relative array order of the eligible candidates!
        address[6] memory pool;
        pool[0] = address(uint160(0xE001));
        pool[1] = address(uint160(0xE002));
        _stakeNoRoll(pool[0], HV_STAKE, "p");
        _stakeNoRoll(pool[1], HV_STAKE, "p");

        address toRemove = address(uint160(0xE077));
        _stakeNoRoll(toRemove, HV_STAKE, "rm");
        vm.prank(toRemove);
        registry.requestUnbond(HV_STAKE);

        for (uint256 i = 2; i < 6; i++) {
            pool[i] = address(uint160(0xE001 + i));
            _stakeNoRoll(pool[i], HV_STAKE, "p");
        }
        vm.roll(vm.getBlockNumber() + 5);
        uint256 dealBlock = vm.getBlockNumber();
        bytes32 seed = keccak256("ref-hrw-sort-seed");

        // Exact reference HRW sort over `pool[0..5]` (copy elements — memory arrays alias by reference).
        address lastStaked = pool[5];
        address[6] memory sorted;
        for (uint256 i = 0; i < 6; i++) sorted[i] = pool[i];
        for (uint256 i = 0; i < 6; i++) {
            for (uint256 j = i + 1; j < 6; j++) {
                uint256 si = uint256(keccak256(abi.encode(seed, sorted[i])));
                uint256 sj = uint256(keccak256(abi.encode(seed, sorted[j])));
                if (sj < si || (sj == si && sorted[j] < sorted[i])) {
                    (sorted[i], sorted[j]) = (sorted[j], sorted[i]);
                }
            }
        }
        // Reference single winner over `{excludedArb} U pool[0..5]` (eligible set for drawEligible).
        address expectedSingle = sorted[0];
        uint256 exScore = uint256(keccak256(abi.encode(seed, excludedArb)));
        uint256 s0Score = uint256(keccak256(abi.encode(seed, sorted[0])));
        if (exScore < s0Score || (exScore == s0Score && excludedArb < sorted[0])) {
            expectedSingle = excludedArb;
        }

        // Before permutation: exact match to reference sort.
        assertEq(registry.drawEligible(seed, HV_DEAL, buyer, seller, dealBlock, dealBlock), expectedSingle);
        (address[3] memory pBefore, uint8 lenBefore) =
            registry.drawPanel(seed, HV_DEAL, buyer, seller, excludedArb, dealBlock, dealBlock);
        assertEq(uint256(lenBefore), 3);
        assertEq(pBefore[0], sorted[0]);
        assertEq(pBefore[1], sorted[1]);
        assertEq(pBefore[2], sorted[2]);

        // Withdraw `toRemove`: swap-and-pop moves `pool[5]` into slot 5 (ahead of `pool[2..4]`), permuting eligible order!
        vm.warp(vm.getBlockTimestamp() + UNBONDING + 1);
        vm.prank(toRemove);
        registry.withdraw();
        assertEq(registry.arbAt(5), lastStaked, "lastStaked must have swapped ahead of pool[2..4]");

        // After permuting eligible entries in _arbList: EXACT SAME winner and EXACT SAME ordered top-3!
        assertEq(registry.drawEligible(seed, HV_DEAL, buyer, seller, dealBlock, dealBlock), expectedSingle);
        (address[3] memory pAfter, uint8 lenAfter) =
            registry.drawPanel(seed, HV_DEAL, buyer, seller, excludedArb, dealBlock, dealBlock);
        assertEq(uint256(lenAfter), 3);
        assertEq(pAfter[0], sorted[0]);
        assertEq(pAfter[1], sorted[1]);
        assertEq(pAfter[2], sorted[2]);
    }

    // ─── 15. Open Deal (GhostEscrowV2OpenCImpl) JIT Sybil Panel Blocked ──────

    function test_OpenDeal_JitSybilPanelAttack_Blocked() public {
        address[] memory honest = new address[](4);
        for (uint256 i = 0; i < 4; i++) {
            honest[i] = address(uint160(0xF000 + i));
            _stakeNoRoll(honest[i], HV_STAKE, "h");
        }
        vm.roll(vm.getBlockNumber() + 3);

        // Seller creates an open $26k deal (buyer slot is open).
        bytes memory initData = abi.encode(
            address(token), address(0), seller, address(0), HV_DEAL, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE
        );
        GhostEscrowV2OpenCImpl openDeal =
            GhostEscrowV2OpenCImpl(factory.createDeal(address(openImpl), initData, bytes32(uint256(1501))));

        // Opportunistic buyer stakes 10 Sybils AFTER offer creation and BEFORE calling joinAndDeposit!
        vm.roll(vm.getBlockNumber() + 1);
        address[] memory sybils = new address[](10);
        for (uint256 i = 0; i < 10; i++) {
            sybils[i] = address(uint160(0xF500 + i));
            _stakeNoRoll(sybils[i], HV_STAKE, "open-sybil");
        }

        // Buyer joins with ephemeral bearer invite key (v5.2 H-06), funds, and disputes.
        uint256 dl = vm.getBlockTimestamp() + 1 hours;
        uint256 ikPk = 0x1B17E;
        address ikAddr = vm.addr(ikPk);
        bytes32 joinDigest = SigUtils.digest(
            address(openDeal),
            chainId,
            keccak256(abi.encode(keccak256("Join(address deal,uint256 deadline,address joiner)"), address(openDeal), dl, ikAddr))
        );
        bytes memory sig = _sig(sellerPk, joinDigest);
        bytes32 claimDigest = SigUtils.digest(
            address(openDeal),
            chainId,
            keccak256(abi.encode(keccak256("ClaimJoin(address deal,address claimant,uint256 deadline)"), address(openDeal), buyer, dl))
        );
        bytes memory claimSig = _sig(ikPk, claimDigest);
        uint256 fee = openDeal.arbitratorFee();
        token.mint(buyer, HV_DEAL + fee);
        vm.startPrank(buyer);
        token.approve(address(openDeal), HV_DEAL + fee);
        openDeal.joinAndDeposit(dl, ikAddr, sig, claimSig, HV_DEAL);
        openDeal.openDispute();
        vm.stopPrank();

        (,,,,,, uint256 drawBlock,) = court.caseOf(address(openDeal));
        vm.roll(drawBlock + 1);
        court.drawPanel(address(openDeal));
        (address[3] memory panel, uint8 len) = court.panelOf(address(openDeal));
        assertEq(uint256(len), 3);
        for (uint256 j = 0; j < 3; j++) {
            assertFalse(_isIn(panel[j], sybils), "open-deal JIT sybil hijacked panel");
            assertTrue(_isIn(panel[j], honest), "panel must be pre-offer honest arb");
        }
    }

    // ─── 16. Gas Benchmark: 100 Arbitrators Scan Fits Comfortably Under Gas Cap

    function test_GasBenchmark_100Arbitrators_DrawEligibleAndPanel() public {
        for (uint256 i = 0; i < 50; i++) {
            _stakeNoRoll(address(uint160(0x11000 + i)), HV_STAKE, "pre");
        }
        vm.roll(vm.getBlockNumber() + 3);
        uint256 dealBlock = vm.getBlockNumber();
        // 50 additional post-deal Sybils (total 100 entries in _arbList).
        vm.roll(vm.getBlockNumber() + 1);
        for (uint256 i = 0; i < 50; i++) {
            _stakeNoRoll(address(uint160(0x12000 + i)), MIN_STAKE, "post");
        }
        uint256 drawBlk = vm.getBlockNumber();
        assertEq(registry.arbCount(), 100);

        uint256 g0 = gasleft();
        address w = registry.drawEligible(keccak256("bench"), HV_DEAL, buyer, seller, dealBlock, drawBlk);
        uint256 singleGas = g0 - gasleft();
        assertTrue(w != address(0));

        uint256 g1 = gasleft();
        (, uint8 len) = registry.drawPanel(keccak256("bench"), HV_DEAL, buyer, seller, address(0), dealBlock, drawBlk);
        uint256 panelGas = g1 - gasleft();
        assertEq(uint256(len), 3);

        // 100-arbitrator scan must remain far below 2M gas (Ethereum block limit = 30M).
        assertLt(singleGas, 1_500_000, "drawEligible gas too high for 100 arbs");
        assertLt(panelGas, 1_500_000, "drawPanel gas too high for 100 arbs");
    }
}
