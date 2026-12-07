// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IndexHolderRewards} from "../src/rewards/IndexHolderRewards.sol";
import {BnkrProposalType, BnkrDealMessage} from "../src/BnkrIndexTypes.sol";
import {ModeConfig} from "../src/bankr/IBankr.sol";
import {TestToken} from "./IndexHolderRewards.t.sol";

/// @notice The off-chain tooling (packages/core) and the contracts must agree on
///         how a leaf is hashed, how a proposal is encoded and what each type is
///         called. This test reads a fixture the TypeScript tests write
///         (`pnpm test`) and runs it through the real contract.
contract EpochFixtureTest is Test {
    string json;
    IndexHolderRewards rewards;

    function setUp() public {
        json = vm.readFile("test/fixtures/epoch.json");

        // The fixture's epoch ends at block 199.
        vm.roll(100);
        rewards = new IndexHolderRewards(makeAddr("index"), address(this), 0);
        vm.roll(300);

        // Real tokens at the addresses the fixture uses, with the epoch's totals as budget.
        address[] memory tokens = vm.parseJsonAddressArray(json, ".totalTokens");
        uint256[] memory totals = vm.parseJsonUintArray(json, ".totalAmounts");
        bytes memory code = address(new TestToken("T", 18)).code;
        for (uint256 i = 0; i < tokens.length; i++) {
            vm.etch(tokens[i], code);
            TestToken(tokens[i]).mint(address(rewards), totals[i]);
        }
    }

    function test_proposalEncodingMatches_andEveryLeafClaims() public {
        // The proposal the tooling encodes decodes to the fixture's own fields.
        assertEq(bytes4(vm.parseJsonBytes(json, ".proposalTyp")), BnkrProposalType.PUBLISH_EPOCH);
        (
            bytes32 root,
            uint64 fromBlock,
            uint64 toBlock,
            address[] memory tokens,
            uint256[] memory totals,
            string memory uri
        ) = abi.decode(
            vm.parseJsonBytes(json, ".proposalData"), (bytes32, uint64, uint64, address[], uint256[], string)
        );
        assertEq(root, vm.parseJsonBytes32(json, ".root"));
        assertEq(fromBlock, vm.parseJsonUint(json, ".fromBlock"));
        assertEq(toBlock, vm.parseJsonUint(json, ".toBlock"));
        assertEq(uri, vm.parseJsonString(json, ".uri"));
        assertEq(tokens, vm.parseJsonAddressArray(json, ".totalTokens"));
        assertEq(totals, vm.parseJsonUintArray(json, ".totalAmounts"));

        rewards.publishEpoch(root, fromBlock, toBlock, tokens, totals, uri);

        // One transaction built off-chain pays every holder in the tree.
        (bool ok,) = address(rewards).call(vm.parseJsonBytes(json, ".claimCalldata"));
        assertTrue(ok, "the off-chain claim calldata is accepted");

        address[] memory accounts = vm.parseJsonAddressArray(json, ".accounts");
        address[] memory leafTokens = vm.parseJsonAddressArray(json, ".tokens");
        uint256[] memory amounts = vm.parseJsonUintArray(json, ".amounts");
        for (uint256 i = 0; i < accounts.length; i++) {
            assertTrue(rewards.claimed(1, accounts[i], leafTokens[i]));
            assertEq(IERC20(leafTokens[i]).balanceOf(accounts[i]), amounts[i], "paid exactly its leaf");
        }
        // Every allocation paid: what is left set aside is only what the totals exceeded them by.
        assertEq(rewards.reserved(tokens[0]), totals[0] - rewards.epochClaimed(1, tokens[0]));
        assertEq(rewards.epochClaimed(1, tokens[1]), totals[1]);
    }

    function test_aClaimThatCarriesTheBuilderCodePaysTheSame() public {
        (
            bytes32 root,
            uint64 fromBlock,
            uint64 toBlock,
            address[] memory tokens,
            uint256[] memory totals,
            string memory uri
        ) = abi.decode(
            vm.parseJsonBytes(json, ".proposalData"), (bytes32, uint64, uint64, address[], uint256[], string)
        );
        rewards.publishEpoch(root, fromBlock, toBlock, tokens, totals, uri);

        // The tooling ends every transaction it prepares with a Base Builder
        // Code (ERC-8021): bytes after the arguments, which the contract never reads.
        bytes memory plain = vm.parseJsonBytes(json, ".claimCalldata");
        bytes memory attributed = vm.parseJsonBytes(json, ".claimCalldataAttributed");
        assertGt(attributed.length, plain.length);
        bytes16 marker;
        uint256 end = attributed.length;
        assembly {
            marker := mload(add(add(attributed, 0x20), sub(end, 16)))
        }
        assertEq(marker, bytes16(0x80218021802180218021802180218021), "ends in the ERC-8021 marker");

        (bool ok,) = address(rewards).call(attributed);
        assertTrue(ok, "the attributed claim is accepted");

        address[] memory accounts = vm.parseJsonAddressArray(json, ".accounts");
        address[] memory leafTokens = vm.parseJsonAddressArray(json, ".tokens");
        uint256[] memory amounts = vm.parseJsonUintArray(json, ".amounts");
        for (uint256 i = 0; i < accounts.length; i++) {
            assertEq(IERC20(leafTokens[i]).balanceOf(accounts[i]), amounts[i], "paid exactly its leaf");
        }
    }

    function test_eachProofAlsoWorksOnItsOwn() public {
        rewards.publishEpoch(
            vm.parseJsonBytes32(json, ".root"),
            uint64(vm.parseJsonUint(json, ".fromBlock")),
            uint64(vm.parseJsonUint(json, ".toBlock")),
            vm.parseJsonAddressArray(json, ".totalTokens"),
            vm.parseJsonUintArray(json, ".totalAmounts"),
            ""
        );

        address[] memory accounts = vm.parseJsonAddressArray(json, ".accounts");
        address[] memory tokens = vm.parseJsonAddressArray(json, ".tokens");
        uint256[] memory amounts = vm.parseJsonUintArray(json, ".amounts");
        for (uint256 i = 0; i < accounts.length; i++) {
            IndexHolderRewards.Claim[] memory claims = new IndexHolderRewards.Claim[](1);
            claims[0] = IndexHolderRewards.Claim(
                1,
                accounts[i],
                tokens[i],
                amounts[i],
                vm.parseJsonBytes32Array(json, string.concat(".proofs[", vm.toString(i), "]"))
            );
            rewards.claim(claims);
        }
    }

    /// Every proof the tooling produces, for trees of one leaf, of powers of two
    /// and of their neighbours, is accepted by the contract: each tree is claimed
    /// whole with the single transaction the tooling built for it.
    function test_everyTreeShapeTheToolingBuildsClaimsInFull() public {
        string memory trees = vm.readFile("test/fixtures/trees.json");
        address token = vm.parseJsonAddress(trees, ".token");
        uint256 count = vm.parseJsonUint(trees, ".count");
        assertGe(count, 10);

        address[] memory tokens = new address[](1);
        tokens[0] = token;
        uint256[] memory totals = new uint256[](1);
        for (uint256 n = 0; n < count; n++) {
            string memory at = string.concat(".trees[", vm.toString(n), "]");
            uint256 size = vm.parseJsonUint(trees, string.concat(at, ".size"));
            totals[0] = vm.parseJsonUint(trees, string.concat(at, ".total"));

            // A contract of its own, so that the epoch is number 1, as the calldata says.
            IndexHolderRewards r = new IndexHolderRewards(makeAddr("index"), address(this), 0);
            vm.roll(block.number + 10);
            TestToken(token).mint(address(r), totals[0]);
            r.publishEpoch(
                vm.parseJsonBytes32(trees, string.concat(at, ".root")),
                r.nextFromBlock(),
                uint64(block.number - 1),
                tokens,
                totals,
                ""
            );

            (bool ok,) = address(r).call(vm.parseJsonBytes(trees, string.concat(at, ".claimCalldata")));
            assertTrue(ok, string.concat("the claim for a tree of ", vm.toString(size), " leaves is accepted"));

            // The holders and amounts are the ones packages/core/test/merkle.test.ts generates.
            for (uint256 i = 0; i < size; i++) {
                address holder = address(uint160(0x10000 + size * 1000 + i));
                assertEq(IERC20(token).balanceOf(holder), size * 1_000_000 + i + 1);
                assertTrue(r.claimed(1, holder, token));
            }
            assertEq(r.reserved(token), 0);
            assertEq(IERC20(token).balanceOf(address(r)), 0);
        }
    }

    function test_typeNamesMatch() public view {
        bytes4[11] memory types = [
            BnkrProposalType.PROPOSE_REBALANCE,
            BnkrProposalType.CANCEL_PLAN,
            BnkrProposalType.SET_MODE,
            BnkrProposalType.SET_FEE_RECIPIENT,
            BnkrProposalType.TRANSFER_REBALANCER,
            BnkrProposalType.SET_HOLDER_FEE_SHARE,
            BnkrProposalType.PUBLISH_EPOCH,
            BnkrProposalType.CANCEL_EPOCH,
            BnkrProposalType.FUND_REWARDS,
            BnkrProposalType.INVEST,
            BnkrProposalType.TRANSFER_PROXY
        ];
        bytes[] memory offChainTypes = vm.parseJsonBytesArray(json, ".proposalTypes");
        assertEq(offChainTypes.length, types.length);
        for (uint256 i = 0; i < types.length; i++) {
            assertEq(bytes4(offChainTypes[i]), types[i]);
        }

        bytes4[8] memory messages = [
            BnkrDealMessage.CANCEL_PLAN,
            BnkrDealMessage.SET_MODE,
            BnkrDealMessage.TRANSFER_REBALANCER,
            BnkrDealMessage.SET_FEE_RECIPIENT,
            BnkrDealMessage.CANCEL_EPOCH,
            BnkrDealMessage.TRANSFER_PROXY,
            BnkrDealMessage.PUBLISH_EPOCH,
            BnkrDealMessage.RELEASE_PROXY
        ];
        bytes[] memory offChainMessages = vm.parseJsonBytesArray(json, ".dacMessages");
        assertEq(offChainMessages.length, messages.length);
        for (uint256 i = 0; i < messages.length; i++) {
            assertEq(bytes4(offChainMessages[i]), messages[i]);
        }
    }

    /// What the tooling writes for each of the DAC's messages
    /// (`bnkr-index dac-message`, `dacMessages` in packages/core), read the
    /// way a deal's `_onMessageDeal` reads it.
    function test_messageDataReadsAsADealReadsIt() public view {
        address target = 0x00000000000000000000000000000000000b0B0b;
        assertEq(abi.decode(vm.parseJsonBytes(json, ".messageData.transferRebalancer"), (address)), target);
        assertEq(abi.decode(vm.parseJsonBytes(json, ".messageData.setFeeRecipient"), (address)), target);
        assertEq(abi.decode(vm.parseJsonBytes(json, ".messageData.transferProxy"), (address)), target);
        assertEq(abi.decode(vm.parseJsonBytes(json, ".messageData.cancelEpoch"), (uint256)), 7);

        ModeConfig memory mode = abi.decode(vm.parseJsonBytes(json, ".messageData.setMode"), (ModeConfig));
        assertEq(mode.mode, 2);
        assertEq(mode.rule, 2);
        assertEq(mode.driftBps, 500);
        // An agents' SET_MODE proposal carries the same bytes.
        assertEq(vm.parseJsonBytes(json, ".messageData.proposedMode"), vm.parseJsonBytes(json, ".messageData.setMode"));

        // A published epoch is the same data whoever publishes it.
        assertEq(vm.parseJsonBytes(json, ".messageData.publishEpoch"), vm.parseJsonBytes(json, ".proposalData"));
        // The two that carry nothing.
        assertEq(vm.parseJsonBytes(json, ".messageData.cancelPlan").length, 0);
        assertEq(vm.parseJsonBytes(json, ".messageData.releaseProxy").length, 0);
    }
}
