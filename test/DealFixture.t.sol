// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {
    AttachConfig,
    CreateConfig,
    TokenDealConfig,
    TokenV4DealConfig,
    TimeUnlockConfig,
    IndexPerformanceConfig,
    BnkrDealType,
    BnkrEvaluatorType
} from "../src/BnkrIndexTypes.sol";
import {BnkrIndexEvaluatorFactory} from "../src/evaluators/BnkrIndexEvaluatorFactory.sol";
import {IndexPriceEvaluator} from "../src/evaluators/IndexPriceEvaluator.sol";
import {TimeUnlockEvaluator} from "../src/evaluators/TimeUnlockEvaluator.sol";

/// @dev The little an index evaluator reads when it is made for a deal not yet approved.
contract KernelAndBankrStub {
    uint256 public approvedAt;

    function priceModule() external view returns (address) {
        return address(this);
    }
}

/// @notice A deal of this module is created through the DAC.cloud tooling from
///         terms the module's own tooling encodes (packages/core, `deals.ts`).
///         This test reads what the TypeScript tests encoded (`pnpm test`) and
///         decodes it the way the deals do, into the contracts' own structs: a
///         field added, moved or retyped on one side only fails here.
contract DealFixtureTest is Test {
    string json;

    function setUp() public {
        json = vm.readFile("test/fixtures/deals.json");
    }

    function _uint(string memory key) internal view returns (uint256) {
        return vm.parseJsonUint(json, key);
    }

    function test_theKindsAreCalledTheSame() public view {
        assertEq(bytes4(vm.parseJsonBytes(json, ".kinds.index")), BnkrDealType.BNKR_INDEX);
        assertEq(bytes4(vm.parseJsonBytes(json, ".kinds.manager")), BnkrDealType.BNKR_INDEX_MANAGER);
        assertEq(bytes4(vm.parseJsonBytes(json, ".kinds.token")), BnkrDealType.BNKR_TOKEN);
        assertEq(bytes4(vm.parseJsonBytes(json, ".kinds.tokenV4")), BnkrDealType.BNKR_TOKEN_V4);
        assertEq(bytes4(vm.parseJsonBytes(json, ".evaluators.timeUnlock")), BnkrEvaluatorType.TIME_UNLOCK);
        assertEq(bytes4(vm.parseJsonBytes(json, ".evaluators.indexPrice")), BnkrEvaluatorType.INDEX_PRICE);
        assertEq(bytes4(vm.parseJsonBytes(json, ".evaluators.indexBasket")), BnkrEvaluatorType.INDEX_BASKET);
    }

    function test_theIndexEvaluatorsTermsDecode_andTheContractTakesThem() public {
        bytes memory encoded = vm.parseJsonBytes(json, ".performance.encoded");
        IndexPerformanceConfig memory c = abi.decode(encoded, (IndexPerformanceConfig));

        assertEq(c.hurdle, _uint(".performance.config.hurdle"));
        assertEq(c.target, _uint(".performance.config.target"));
        int256[] memory curve = vm.parseJsonIntArray(json, ".performance.config.curve");
        assertEq(c.curve.length, curve.length);
        for (uint256 i = 0; i < curve.length; i++) {
            assertEq(c.curve[i], curve[i]);
        }
        assertEq(c.rewardShare, _uint(".performance.config.rewardShare"));
        assertEq(c.closeAfter, _uint(".performance.config.closeAfter"));
        assertEq(abi.encode(c), encoded);

        // The same bytes through the module's evaluator factory, as the kernel passes them on.
        KernelAndBankrStub stub = new KernelAndBankrStub();
        BnkrIndexEvaluatorFactory factory = new BnkrIndexEvaluatorFactory(address(stub));
        IndexPriceEvaluator e = IndexPriceEvaluator(
            factory.deploy(BnkrEvaluatorType.INDEX_PRICE, address(stub), 1, address(stub), encoded)
        );
        assertEq(e.hurdle(), c.hurdle);
        assertEq(e.target(), c.target);
        assertEq(e.rewardShare(), c.rewardShare);
        assertEq(e.closeAfter(), c.closeAfter);
        // 5% of its share on reaching the hurdle, all of it at the target, as the tooling's curve says.
        assertEq(e.unlockedAt(c.hurdle), c.rewardShare * 5 / 100);
        assertEq(e.unlockedAt(c.target), c.rewardShare);
    }

    function test_aTokenDealsTermsDecode() public view {
        TokenDealConfig memory c = abi.decode(vm.parseJsonBytes(json, ".token.encoded"), (TokenDealConfig));

        assertEq(c.token, vm.parseJsonAddress(json, ".token.config.token"));
        assertEq(c.proxy, vm.parseJsonAddress(json, ".token.config.proxy"));
        assertEq(c.index, vm.parseJsonAddress(json, ".token.config.index"));
        assertEq(c.feeShare, _uint(".token.config.feeShare"));
        assertEq(c.vestingRecipient, vm.parseJsonAddress(json, ".token.config.vestingRecipient"));
        assertEq(c.vestingLocked, _uint(".token.config.vestingLocked"));
        assertEq(c.holderFeeShareBps, _uint(".token.config.holderFeeShareBps"));
        assertEq(c.claimDelay, _uint(".token.config.claimDelay"));
        assertEq(c.governance.executionDelay, _uint(".token.config.governance.executionDelay"));
        assertEq(c.governance.lockRoles, vm.parseJsonBool(json, ".token.config.governance.lockRoles"));

        // And nothing is left over: the encoding is exactly the struct's.
        assertEq(abi.encode(c), vm.parseJsonBytes(json, ".token.encoded"));
    }

    function test_aLaunchV4TokenDealsTermsDecode() public view {
        TokenV4DealConfig memory c = abi.decode(vm.parseJsonBytes(json, ".tokenV4.encoded"), (TokenV4DealConfig));

        assertEq(c.token, vm.parseJsonAddress(json, ".tokenV4.config.token"));
        assertEq(c.proxy, vm.parseJsonAddress(json, ".tokenV4.config.proxy"));
        assertEq(c.quote, vm.parseJsonAddress(json, ".tokenV4.config.quote"));
        assertEq(c.feeShare, _uint(".tokenV4.config.feeShare"));
        assertEq(c.vestingRecipient, vm.parseJsonAddress(json, ".tokenV4.config.vestingRecipient"));
        assertEq(c.vestingLocked, _uint(".tokenV4.config.vestingLocked"));
        assertEq(c.holderFeeShareBps, _uint(".tokenV4.config.holderFeeShareBps"));
        assertEq(c.claimDelay, _uint(".tokenV4.config.claimDelay"));
        assertEq(c.governance.executionDelay, _uint(".tokenV4.config.governance.executionDelay"));
        assertEq(c.governance.lockRoles, vm.parseJsonBool(json, ".tokenV4.config.governance.lockRoles"));

        assertEq(abi.encode(c), vm.parseJsonBytes(json, ".tokenV4.encoded"));
    }

    function test_aManagerDealsTermsDecode() public view {
        AttachConfig memory c = abi.decode(vm.parseJsonBytes(json, ".attach.encoded"), (AttachConfig));

        assertEq(c.vault, vm.parseJsonAddress(json, ".attach.config.vault"));
        assertEq(c.currentRebalancer, vm.parseJsonAddress(json, ".attach.config.currentRebalancer"));
        assertEq(c.requireFeeRecipient, vm.parseJsonBool(json, ".attach.config.requireFeeRecipient"));
        assertEq(c.expectedFeeBps, _uint(".attach.config.expectedFeeBps"));
        assertEq(c.expectedCreatorShareBps, _uint(".attach.config.expectedCreatorShareBps"));
        assertEq(c.expectedComponents, vm.parseJsonAddressArray(json, ".attach.config.expectedComponents"));
        assertEq(c.rewards.holderFeeShareBps, _uint(".attach.config.rewards.holderFeeShareBps"));
        assertEq(c.rewards.investToleranceBps, _uint(".attach.config.rewards.investToleranceBps"));
        assertEq(c.rewards.claimDelay, _uint(".attach.config.rewards.claimDelay"));
        assertEq(c.governance.executionDelay, _uint(".attach.config.governance.executionDelay"));
        assertEq(c.governance.lockRoles, vm.parseJsonBool(json, ".attach.config.governance.lockRoles"));

        assertEq(abi.encode(c), vm.parseJsonBytes(json, ".attach.encoded"));
    }

    function test_anIndexDealsTermsDecode() public view {
        CreateConfig memory c = abi.decode(vm.parseJsonBytes(json, ".create.encoded"), (CreateConfig));

        assertEq(c.name, vm.parseJsonString(json, ".create.config.name"));
        assertEq(c.symbol, vm.parseJsonString(json, ".create.config.symbol"));
        assertEq(c.components, vm.parseJsonAddressArray(json, ".create.config.components"));
        uint256[] memory weights = vm.parseJsonUintArray(json, ".create.config.weightsBps");
        assertEq(c.weightsBps.length, weights.length);
        for (uint256 i = 0; i < weights.length; i++) {
            assertEq(c.weightsBps[i], weights[i]);
        }
        assertEq(c.feeBps, _uint(".create.config.feeBps"));
        assertEq(c.holderShareBps, _uint(".create.config.holderShareBps"));
        assertEq(c.deadMintAmount, _uint(".create.config.deadMintAmount"));
        assertEq(c.creatorBuyAmount, _uint(".create.config.creatorBuyAmount"));
        assertEq(c.creatorBuyMinShares, _uint(".create.config.creatorBuyMinShares"));
        assertEq(c.salt, vm.parseJsonBytes32(json, ".create.config.salt"));
        assertEq(c.sponsor, vm.parseJsonAddress(json, ".create.config.sponsor"));
        assertEq(c.rewards.holderFeeShareBps, _uint(".create.config.rewards.holderFeeShareBps"));
        assertEq(c.rewards.investToleranceBps, _uint(".create.config.rewards.investToleranceBps"));
        assertEq(c.rewards.claimDelay, _uint(".create.config.rewards.claimDelay"));
        assertEq(c.governance.executionDelay, _uint(".create.config.governance.executionDelay"));
        assertEq(c.governance.lockRoles, vm.parseJsonBool(json, ".create.config.governance.lockRoles"));

        assertEq(abi.encode(c), vm.parseJsonBytes(json, ".create.encoded"));
    }

    function test_theEvaluatorsTermsDecode() public {
        TimeUnlockConfig memory c = abi.decode(vm.parseJsonBytes(json, ".unlock.encoded"), (TimeUnlockConfig));

        assertEq(c.start, _uint(".unlock.config.start"));
        assertEq(c.cliff, _uint(".unlock.config.cliff"));
        assertEq(c.schedule.length, 3);
        for (uint256 i = 0; i < c.schedule.length; i++) {
            string memory point = string.concat(".unlock.config.schedule[", vm.toString(i), "]");
            assertEq(c.schedule[i].elapsed, _uint(string.concat(point, ".elapsed")));
            assertEq(c.schedule[i].share, _uint(string.concat(point, ".share")));
        }
        assertEq(c.linear, vm.parseJsonBool(json, ".unlock.config.linear"));
        assertEq(c.closeAfter, _uint(".unlock.config.closeAfter"));

        // And the evaluator takes them.
        TimeUnlockEvaluator e = new TimeUnlockEvaluator(address(1), 1, address(2), c);
        assertEq(e.duration(), c.schedule[2].elapsed);
        assertEq(e.rewardShare(), c.schedule[2].share);

        assertEq(abi.encode(c), vm.parseJsonBytes(json, ".unlock.encoded"));
    }
}
