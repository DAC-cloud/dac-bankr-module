// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IndexHolderRewards} from "../src/rewards/IndexHolderRewards.sol";
import {BnkrProposalType, BnkrDealMessage} from "../src/BnkrIndexTypes.sol";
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
            assertGe(IERC20(leafTokens[i]).balanceOf(accounts[i]), amounts[i]);
        }
        // Every allocation paid: what is left set aside is only what the totals exceeded them by.
        assertEq(rewards.reserved(tokens[0]), totals[0] - rewards.epochClaimed(1, tokens[0]));
        assertEq(rewards.epochClaimed(1, tokens[1]), totals[1]);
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

        bytes4[7] memory messages = [
            BnkrDealMessage.CANCEL_PLAN,
            BnkrDealMessage.SET_MODE,
            BnkrDealMessage.TRANSFER_REBALANCER,
            BnkrDealMessage.SET_FEE_RECIPIENT,
            BnkrDealMessage.CANCEL_EPOCH,
            BnkrDealMessage.TRANSFER_PROXY,
            BnkrDealMessage.PUBLISH_EPOCH
        ];
        bytes[] memory offChainMessages = vm.parseJsonBytesArray(json, ".dacMessages");
        assertEq(offChainMessages.length, messages.length);
        for (uint256 i = 0; i < messages.length; i++) {
            assertEq(bytes4(offChainMessages[i]), messages[i]);
        }
    }
}
