// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {BaseFork, Trader} from "./BaseFork.sol";
import {CreateParams, ModeConfig, ModeView, PlanView, Target, PoolKey, IIndexVault} from "../../src/bankr/IBankr.sol";

/// @notice Stand-in for a deal: a plain contract that creates an index with
///         USDC pulled from a sponsor, then holds its roles.
contract StandInDeal is Trader {
    function createFromSponsor(address factory, IERC20 usdc, address sponsor, CreateParams calldata p)
        external
        returns (address vault)
    {
        uint256 amount = p.deadMintAmount + p.creatorBuyAmount;
        usdc.transferFrom(sponsor, address(this), amount);
        usdc.approve(factory, amount);
        (bool ok, bytes memory ret) = factory.call(
            abi.encodeWithSignature(
                "createIndex((string,string,address[],uint16[],(uint8,uint8,uint16),address,address,address,uint256,uint256,uint256,bytes32,uint16,uint16))",
                p
            )
        );
        if (!ok) {
            assembly {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        vault = abi.decode(ret, (address));
    }
}

/// @notice Checks, against live Bankr contracts, the behaviours the deal design relies on.
contract BankrPrimitivesTest is BaseFork {
    StandInDeal deal_;
    address sponsor = makeAddr("sponsor");

    function setUp() public {
        forkBase();
        deal_ = new StandInDeal();
        fundUsdc(sponsor, 10_000e6);
        vm.prank(sponsor);
        USDC.approve(address(deal_), type(uint256).max);
        deal_.approveRouter(address(USDC), PERMIT2, address(ROUTER));
    }

    function _params(string memory symbol, uint256 deadMint, uint256 creatorBuy, bytes32 salt)
        internal
        pure
        returns (CreateParams memory p)
    {
        address[] memory components = new address[](4);
        components[0] = WETH;
        components[1] = AERO;
        components[2] = BNKR;
        components[3] = VVV;
        uint16[] memory weights = new uint16[](4);
        weights[0] = 3000;
        weights[1] = 2500;
        weights[2] = 2500;
        weights[3] = 2000;

        p = CreateParams({
            name: "Fork Test Index",
            symbol: symbol,
            components: components,
            weightsBps: weights,
            rebalance: ModeConfig(1, 0, 0),
            rebalancer: address(0),
            feeRecipient: address(0),
            payToken: address(USDC),
            deadMintAmount: deadMint,
            creatorBuyAmount: creatorBuy,
            creatorBuyMinShares: 1,
            salt: salt,
            feeBps: 50,
            holderShareBps: 0
        });
    }

    function _create() internal returns (address vault) {
        vault = deal_.createFromSponsor(address(FACTORY), USDC, sponsor, _params("FRKX", 3_601_208, 150e6, "fork-1"));
    }

    function test_createFromContract_withSponsorFunds() public {
        address predicted = FACTORY.predictVault(address(deal_), "fork-1");
        uint256 sponsorBefore = USDC.balanceOf(sponsor);

        uint256 gasBefore = gasleft();
        address vault = _create();
        emit log_named_uint("createIndex gas (4 components, incl. sponsor pull)", gasBefore - gasleft());

        assertEq(vault, predicted, "vault at predicted address");
        assertEq(sponsorBefore - USDC.balanceOf(sponsor), 153_601_208, "sponsor paid dead mint + creator buy");
        assertEq(USDC.balanceOf(address(deal_)), 0, "nothing left on the deal");
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_), "deal is rebalancer");
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), address(deal_), "deal is fee recipient");
        assertEq(FEE_SPLITTER.creatorShareBpsOf(vault), 6000);
        assertEq(HOOK.feeBpsOf(vault), 50);
        assertEq(REBALANCER.modeOf(vault).current.mode, 1, "Manual");
        assertEq(IIndexVault(vault).seedHolder(), address(deal_), "deal is the seed holder");
        assertEq(FACTORY.symbolOwner("FRKX"), vault, "ticker taken");

        emit log_named_decimal_uint("creator shares", IERC20(vault).balanceOf(address(deal_)), 18);
        emit log_named_decimal_uint(
            "creator fee claimable (USDC)", FEE_SPLITTER.claimable(address(deal_), address(USDC)), 6
        );
    }

    function test_tickerIsUnique() public {
        _create();
        CreateParams memory p = _params("FRKX", 3_601_208, 150e6, "fork-2");
        vm.expectRevert();
        deal_.createFromSponsor(address(FACTORY), USDC, sponsor, p);
    }

    function test_deadMintFloor() public {
        uint256[5] memory candidates = [uint256(1_000_000), 1_200_000, 1_500_324, 2_000_000, 3_601_208];
        for (uint256 i = 0; i < candidates.length; i++) {
            uint256 snap = vm.snapshotState();
            try deal_.createFromSponsor(
                address(FACTORY), USDC, sponsor, _params("FRKX", candidates[i], 150e6, bytes32(i))
            ) returns (
                address vault
            ) {
                emit log_named_uint("dead mint OK    ", candidates[i]);
                emit log_named_decimal_uint("  creator shares", IERC20(vault).balanceOf(address(deal_)), 18);
            } catch (bytes memory err) {
                emit log_named_uint("dead mint FAILED", candidates[i]);
                emit log_named_bytes("  error", err);
            }
            vm.revertToState(snap);
        }
    }

    function test_creatorLock_scope() public {
        address vault = _create();
        IERC20 shares = IERC20(vault);
        uint256 seed = shares.balanceOf(address(deal_));

        // The deal buys more with its own USDC after creation.
        fundUsdc(address(deal_), 100e6);
        uint256 bought = buy(deal_, vault, 100e6);
        assertGt(bought, 0, "a contract can buy through the router");
        emit log_named_decimal_uint("seed shares  ", seed, 18);
        emit log_named_decimal_uint("bought shares", bought, 18);
        emit log_named_string("isLocked()", IIndexVault(vault).isLocked() ? "true" : "false");

        // Inside the 24h lock: can the deal send the shares it bought later?
        try deal_.exec(vault, abi.encodeCall(IERC20.transfer, (sponsor, bought))) {
            emit log("inside lock: transfer of later-bought shares OK");
        } catch (bytes memory err) {
            emit log_named_bytes("inside lock: transfer of later-bought shares REVERTS", err);
        }
        try deal_.exec(vault, abi.encodeCall(IERC20.transfer, (sponsor, 1))) {
            emit log("inside lock: transfer of 1 wei OK");
        } catch (bytes memory err) {
            emit log_named_bytes("inside lock: transfer of 1 wei REVERTS", err);
        }

        // Another holder is not locked.
        Trader other = newTrader(100e6);
        uint256 otherShares = buy(other, vault, 100e6);
        other.exec(vault, abi.encodeCall(IERC20.transfer, (sponsor, otherShares)));
        assertEq(shares.balanceOf(sponsor), otherShares, "non-creator holders transfer freely");

        // After the lock, a plain transfer needs no prices.
        vm.warp(block.timestamp + 24 hours + 1);
        deal_.exec(vault, abi.encodeCall(IERC20.transfer, (sponsor, seed + bought)));
        assertEq(shares.balanceOf(address(deal_)), 0, "after the lock everything moves");
    }

    function test_feesAccrueAndClaimTo() public {
        address vault = _create();
        Trader buyer = newTrader(1_000e6);
        buy(buyer, vault, 1_000e6);

        uint256 claimable = FEE_SPLITTER.claimable(address(deal_), address(USDC));
        // 0.5% of (150 + 1000) USDC, 60% to the creator recipient.
        assertEq(claimable, (150e6 + 1_000e6) * 50 / 10_000 * 60 / 100, "creator share of the index fee");

        address treasury = makeAddr("treasury");
        deal_.exec(address(FEE_SPLITTER), abi.encodeWithSignature("claimTo(address,address)", address(USDC), treasury));
        assertEq(USDC.balanceOf(treasury), claimable, "claimTo pays a third address");
        assertEq(FEE_SPLITTER.claimable(address(deal_), address(USDC)), 0);
    }

    function test_rolesGoBackToSponsor() public {
        address vault = _create();

        // Rebalancer: two-step.
        deal_.exec(address(REBALANCER), abi.encodeWithSignature("transferRebalancer(address,address)", vault, sponsor));
        assertEq(REBALANCER.rebalancerOf(vault), address(deal_), "still the deal until accepted");
        assertEq(REBALANCER.pendingRebalancerOf(vault), sponsor);
        vm.prank(sponsor);
        REBALANCER.acceptRebalancer(vault);
        assertEq(REBALANCER.rebalancerOf(vault), sponsor);

        // Fee recipient: one-step.
        deal_.exec(
            address(FEE_SPLITTER), abi.encodeWithSignature("setCreatorRecipient(address,address)", vault, sponsor)
        );
        assertEq(FEE_SPLITTER.creatorRecipientOf(vault), sponsor);
    }

    function test_existingIndex_handoverAcceptProposeCancel() public {
        // Owner starts the handover; nothing changes until the contract accepts.
        vm.prank(BBULL_OWNER);
        REBALANCER.transferRebalancer(BBULL, address(deal_));
        assertEq(REBALANCER.rebalancerOf(BBULL), BBULL_OWNER);
        assertEq(REBALANCER.pendingRebalancerOf(BBULL), address(deal_));

        deal_.exec(address(REBALANCER), abi.encodeWithSignature("acceptRebalancer(address)", BBULL));
        assertEq(REBALANCER.rebalancerOf(BBULL), address(deal_));

        // At the fork block BBULL has a plan of its owner's in progress, which
        // the new rebalancer inherits. A new plan waits until it is cancelled.
        deal_.exec(address(REBALANCER), abi.encodeWithSignature("cancelPlan(address)", BBULL));

        // Shift 2% of weight between the first two components.
        address[] memory comps = IIndexVault(BBULL).components();
        Target[] memory targets = new Target[](comps.length);
        for (uint256 i = 0; i < comps.length; i++) {
            targets[i] = Target(comps[i], IIndexVault(BBULL).targetWeightBps(comps[i]));
        }
        targets[0].weightBps += 200;
        targets[1].weightBps -= 200;

        bytes memory ret = deal_.exec(address(REBALANCER), abi.encodeCall(REBALANCER.proposePlan, (BBULL, targets)));
        uint64 planId = abi.decode(ret, (uint64));
        PlanView memory plan = REBALANCER.planOf(BBULL);
        assertEq(plan.id, planId);
        emit log_named_uint("plan status after propose", plan.status);
        assertEq(plan.startAt, block.timestamp + 48 hours, "48h notice");
        assertEq(plan.expiresAt, plan.startAt + 14 days);

        deal_.exec(address(REBALANCER), abi.encodeWithSignature("cancelPlan(address)", BBULL));
        emit log_named_uint("plan status after cancel", REBALANCER.planOf(BBULL).status);
    }

    function test_existingIndex_pendingHandoverIsRevocable() public {
        vm.prank(BBULL_OWNER);
        REBALANCER.transferRebalancer(BBULL, address(deal_));
        vm.prank(BBULL_OWNER);
        REBALANCER.transferRebalancer(BBULL, address(0));
        assertEq(REBALANCER.pendingRebalancerOf(BBULL), address(0));

        vm.expectRevert();
        deal_.exec(address(REBALANCER), abi.encodeWithSignature("acceptRebalancer(address)", BBULL));
    }

    function test_autoIndex_modeChangeToManual() public {
        vm.prank(BSTACK_OWNER);
        REBALANCER.transferRebalancer(BSTACK, address(deal_));
        deal_.exec(address(REBALANCER), abi.encodeWithSignature("acceptRebalancer(address)", BSTACK));

        ModeView memory m = REBALANCER.modeOf(BSTACK);
        assertEq(m.current.mode, 2, "starts in Auto");

        // Off is instant.
        deal_.exec(address(REBALANCER), abi.encodeCall(REBALANCER.setMode, (BSTACK, ModeConfig(0, 0, 0))));
        m = REBALANCER.modeOf(BSTACK);
        assertEq(m.current.mode, 0, "Off is instant");

        // Manual is pending for 48h, then anyone applies it. No prices needed.
        deal_.exec(address(REBALANCER), abi.encodeCall(REBALANCER.setMode, (BSTACK, ModeConfig(1, 0, 0))));
        m = REBALANCER.modeOf(BSTACK);
        assertEq(m.current.mode, 0);
        assertEq(m.pending.mode, 1);
        assertEq(m.pendingEffectiveAt, block.timestamp + 48 hours);

        vm.warp(m.pendingEffectiveAt);
        REBALANCER.applyMode(BSTACK);
        assertEq(REBALANCER.modeOf(BSTACK).current.mode, 1, "Manual after applyMode");
    }
}
