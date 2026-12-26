// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ArbitratorRegistry} from "../src/ArbitratorRegistry.sol";
import {EscrowCloneFactory} from "../src/EscrowCloneFactory.sol";
import {AppealCourt} from "../src/AppealCourt.sol";
import {GhostEscrowBase} from "../src/GhostEscrowBase.sol";
import {GhostEscrowV2CImpl} from "../src/GhostEscrowV2CImpl.sol";
import {GhostEscrowV2OpenCImpl} from "../src/GhostEscrowV2OpenCImpl.sol";
import {GhostTestBaseD} from "./utils/GhostTestBaseD.sol";

/// @dev Faithful Mainnet Tether (USDT) mock:
///      - 6 decimals
///      - non-standard `void` return on `transfer`, `transferFrom`, `approve` (0 returndata bytes!)
///      - `approve` reverts when changing non-zero allowance directly to another non-zero value
///      - `isBlackListed[user]` blocks transfers to/from blacklisted addresses
contract MockMainnetUSDT {
    string public constant name = "Tether USD";
    string public constant symbol = "USDT";
    uint8 public constant decimals = 6;

    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    mapping(address => bool) public isBlackListed;
    uint256 public totalSupply;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function setBlackListed(address who, bool flag) external {
        isBlackListed[who] = flag;
    }

    function approve(address spender, uint256 value) external {
        require(!(value != 0 && allowance[msg.sender][spender] != 0), "USDT: reset allowance to 0 first");
        allowance[msg.sender][spender] = value;
    }

    function transfer(address to, uint256 value) external {
        require(!isBlackListed[msg.sender] && !isBlackListed[to], "USDT: blacklisted");
        require(balanceOf[msg.sender] >= value, "USDT: insufficient");
        balanceOf[msg.sender] -= value;
        balanceOf[to] += value;
    }

    function transferFrom(address from, address to, uint256 value) external {
        require(!isBlackListed[from] && !isBlackListed[to], "USDT: blacklisted");
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= value, "USDT: allowance");
        require(balanceOf[from] >= value, "USDT: insufficient");
        allowance[from][msg.sender] = allowed - value;
        balanceOf[from] -= value;
        balanceOf[to] += value;
    }
}

contract DualTokenUsdtTest is GhostTestBaseD {
    MockMainnetUSDT internal usdt;
    GhostEscrowV2CImpl internal dualStdImpl;
    GhostEscrowV2OpenCImpl internal dualOpenImpl;

    function setUp() public override {
        super.setUp();
        usdt = new MockMainnetUSDT();
        dualStdImpl =
            new GhostEscrowV2CImpl(address(factory), registry, 25_000e6, 100, 5e6, 1, 1e5, address(usdt));
        dualOpenImpl =
            new GhostEscrowV2OpenCImpl(address(factory), registry, 25_000e6, 100, 5e6, 1, 1e5, address(usdt));
        factory.addTemplate(address(dualStdImpl));
        factory.addTemplate(address(dualOpenImpl));
    }

    function test_supportedTokens_acceptsUsdcAndUsdt_rejectsRogueToken() public {
        assertTrue(dualStdImpl.isSupportedToken(address(token)));
        assertTrue(dualStdImpl.isSupportedToken(address(usdt)));
        assertFalse(dualStdImpl.isSupportedToken(address(0)));
        assertFalse(dualStdImpl.isSupportedToken(address(0xDEAD)));

        bytes memory badData = abi.encode(
            address(0xDEAD), buyer, seller, address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE
        );
        vm.expectRevert(bytes("token != staking token"));
        factory.createDeal(address(dualStdImpl), badData, bytes32(uint256(1)));
    }

    function test_usdtStandardDeal_happyPathAndExcessRefund() public {
        bytes memory data = abi.encode(
            address(usdt), buyer, seller, address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE
        );
        GhostEscrowV2CImpl deal = GhostEscrowV2CImpl(factory.createDeal(address(dualStdImpl), data, bytes32(uint256(2))));
        assertEq(address(deal.token()), address(usdt));

        // Simulate a CCE.Cash swap delivering AMOUNT + 0.85 USDT directly to the escrow contract
        uint256 excess = 850_000;
        usdt.mint(address(deal), AMOUNT + excess);
        vm.prank(buyer);
        deal.syncDeposit();

        assertEq(uint8(deal.state()), uint8(GhostEscrowBase.State.Active));
        assertEq(usdt.balanceOf(buyer), excess, "excess USDT refunded cleanly despite void return");
        assertEq(usdt.balanceOf(address(deal)), AMOUNT);

        // Mutual release pays seller & feeRecipient in USDT
        uint256 dl = block.timestamp + 1 hours;
        bytes32 dom = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("GhostEscrow"),
                keccak256("1"),
                block.chainid,
                address(deal)
            )
        );
        bytes32 relDigest = keccak256(
            abi.encodePacked("\x19\x01", dom, keccak256(abi.encode(keccak256("Release(uint256 nonce,uint256 deadline)"), uint256(0), dl)))
        );
        bytes memory bSig = _sig(buyerPk, relDigest);
        bytes memory sSig = _sig(sellerPk, relDigest);
        deal.release(dl, bSig, sSig);

        uint256 fee = (AMOUNT * FEE_BPS) / 10_000;
        assertEq(usdt.balanceOf(seller), AMOUNT - fee);
        assertEq(usdt.balanceOf(feeRecipient), fee);
    }

    function test_usdtBuyerOpenDeal_joinAndDeposit() public {
        bytes memory data = abi.encode(
            address(usdt), address(0), seller, address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE
        );
        GhostEscrowV2OpenCImpl deal =
            GhostEscrowV2OpenCImpl(factory.createDeal(address(dualOpenImpl), data, bytes32(uint256(3))));

        uint256 dl = block.timestamp + 1 hours;
        bytes32 dom = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("GhostEscrow"),
                keccak256("1"),
                block.chainid,
                address(deal)
            )
        );
        bytes32 joinStruct = keccak256(
            abi.encode(keccak256("Join(address deal,uint256 deadline,address joiner)"), address(deal), dl, buyer)
        );
        bytes memory inviteSig = _sig(sellerPk, keccak256(abi.encodePacked("\x19\x01", dom, joinStruct)));

        usdt.mint(buyer, AMOUNT);
        vm.startPrank(buyer);
        usdt.approve(address(deal), AMOUNT);
        deal.joinAndDeposit(dl, buyer, inviteSig, "", AMOUNT);
        vm.stopPrank();

        assertTrue(deal.joined());
        assertEq(deal.buyer(), buyer);
        assertEq(uint8(deal.state()), uint8(GhostEscrowBase.State.Active));
        assertEq(usdt.balanceOf(address(deal)), AMOUNT);
    }

    function test_usdtDisputeAndAppealOverturn_settlesUsdtBondAndUsdcSlashSeparately() public {
        // Stake arb + 3 panelists in USDC (STAKING_TOKEN)
        _stake(arb, 1_000e6, "arb-pk");
        _stake(p1, 1_000e6, "p1-pk");
        _stake(p2, 1_000e6, "p2-pk");
        _stake(p3, 1_000e6, "p3-pk");
        vm.roll(block.number + 2);

        bytes memory data = abi.encode(
            address(usdt), buyer, seller, address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE
        );
        GhostEscrowV2CImpl deal = GhostEscrowV2CImpl(factory.createDeal(address(dualStdImpl), data, bytes32(uint256(4))));

        // Buyer funds deal + opens dispute in USDT
        uint256 arbFee = deal.arbitratorFee();
        usdt.mint(buyer, AMOUNT + arbFee + AMOUNT);
        vm.startPrank(buyer);
        usdt.approve(address(deal), AMOUNT);
        deal.deposit(AMOUNT);
        // Allowance is 0 after deposit, so fresh USDT approve succeeds
        usdt.approve(address(deal), arbFee);
        deal.openDispute();
        vm.stopPrank();

        vm.roll(deal.drawBlock() + 1);
        deal.drawArbitrator();
        address drawnArb = deal.arbitrator();

        // Single arb rules 100% for seller; buyer appeals in USDT
        vm.prank(drawnArb);
        deal.rule(0, AMOUNT, keccak256("seller wins"));

        uint256 bond = deal.appealBondRequired();
        vm.startPrank(buyer);
        usdt.approve(address(deal), bond);
        deal.appeal();
        vm.stopPrank();

        assertEq(usdt.balanceOf(address(court)), bond);

        // Draw appeal panel and overturn 100% to buyer
        (,,,,,, uint256 panelDrawBlock,) = court.caseOf(address(deal));
        vm.roll(panelDrawBlock + 1);
        court.drawPanel(address(deal));
        (address[3] memory panel,) = court.panelOf(address(deal));

        uint256 buyerUsdtBefore = usdt.balanceOf(buyer);
        uint256 p0UsdcBefore = token.balanceOf(panel[0]);

        vm.prank(panel[0]);
        court.vote(address(deal), AMOUNT, 0, keccak256("overturn"));
        vm.prank(panel[1]);
        court.vote(address(deal), AMOUNT, 0, keccak256("overturn"));

        // Buyer receives deal payout + fee pot + full USDT appeal bond refund in USDT;
        // Panelists receive overturn slash proceeds in USDC (STAKING_TOKEN)!
        uint256 fee = (AMOUNT * FEE_BPS) / 10_000;
        assertEq(usdt.balanceOf(buyer) - buyerUsdtBefore, (AMOUNT - fee) + arbFee + bond);
        assertGt(token.balanceOf(panel[0]), p0UsdcBefore, "panelist received USDC slash reward");
    }

    function test_appealCourt_usdtBlacklistIsolatesOwedByTokenFromUsdc() public {
        _stake(arb, 1_000e6, "arb-pk");
        _stake(p1, 1_000e6, "p1-pk");
        _stake(p2, 1_000e6, "p2-pk");
        _stake(p3, 1_000e6, "p3-pk");
        vm.roll(block.number + 2);

        // Seed AppealCourt with 500 USDC (simulating an active USDC appeal bond on another deal)
        token.mint(address(court), 500e6);

        bytes memory data = abi.encode(
            address(usdt), buyer, seller, address(0), AMOUNT, uint256(0), DEPOSIT_TIMEOUT, AUTO_RELEASE
        );
        GhostEscrowV2CImpl deal = GhostEscrowV2CImpl(factory.createDeal(address(dualStdImpl), data, bytes32(uint256(5))));

        uint256 arbFee = deal.arbitratorFee();
        uint256 bond = deal.appealBondRequired();
        usdt.mint(buyer, AMOUNT + arbFee + bond);
        vm.startPrank(buyer);
        usdt.approve(address(deal), AMOUNT + arbFee + bond);
        deal.deposit(AMOUNT);
        deal.openDispute();
        vm.stopPrank();

        vm.roll(deal.drawBlock() + 1);
        deal.drawArbitrator();
        address drawnArb = deal.arbitrator();
        vm.prank(drawnArb);
        deal.rule(0, AMOUNT, keccak256("seller"));

        vm.prank(buyer);
        deal.appeal();

        // Buyer gets blacklisted on USDT before overturn refunds their USDT bond
        usdt.setBlackListed(buyer, true);

        (,,,,,, uint256 panelDrawBlock2,) = court.caseOf(address(deal));
        vm.roll(panelDrawBlock2 + 1);
        court.drawPanel(address(deal));
        (address[3] memory panel,) = court.panelOf(address(deal));
        vm.prank(panel[0]);
        court.vote(address(deal), AMOUNT, 0, keccak256("overturn"));
        vm.prank(panel[1]);
        court.vote(address(deal), AMOUNT, 0, keccak256("overturn"));

        // CRITICAL INVARIANT: buyer's failed USDT bond refund is recorded ONLY in owedByToken[USDT],
        // NEVER in STAKING_TOKEN (USDC), so the other deal's 500 USDC in AppealCourt cannot be drained!
        assertEq(court.owed(buyer), 0, "USDC owed must be zero");
        assertEq(court.owedByToken(IERC20(address(usdt)), buyer), bond, "USDT owed recorded accurately");

        vm.prank(buyer);
        vm.expectRevert(bytes("nothing owed"));
        court.withdrawOwed();

        // Once unblacklisted on USDT, buyer withdraws their USDT bond cleanly
        usdt.setBlackListed(buyer, false);
        vm.prank(buyer);
        court.withdrawOwedToken(IERC20(address(usdt)));
        assertEq(court.owedByToken(IERC20(address(usdt)), buyer), 0);
        assertEq(token.balanceOf(address(court)), 500e6, "other deal USDC untouched");
    }
}
