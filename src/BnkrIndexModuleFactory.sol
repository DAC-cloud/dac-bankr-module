// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DealParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {IModuleFactory} from "dac-cloud/interfaces/IModuleFactory.sol";
import {IDACCell} from "dac-cloud/interfaces/IDACCell.sol";
import {UUPSProxy} from "dac-cloud/kernel/proxies/UUPSProxy.sol";
import {CoreEvaluatorType} from "dac-cloud/modules/core/CoreModuleDeals.sol";
import {BnkrDealType, BnkrEvaluatorType, CreateConfig, TimeUnlockConfig} from "./BnkrIndexTypes.sol";
import {BnkrIndexDealBase} from "./deals/BnkrIndexDealBase.sol";
import {TimeUnlockEvaluator} from "./evaluators/TimeUnlockEvaluator.sol";

/// @title BnkrIndexModuleFactory
/// @notice DAC module for governing Bankr indexes. Two deal kinds, one proposal
///         factory, and one evaluator of its own that unlocks rewards with time.
///         Deals can also use the core module's revenue evaluator, which scores
///         the index fees they return to the DAC.
///
///         This factory implements IModuleFactory directly instead of extending
///         the kernel's ModuleFactory base, because it has to know who is asking
///         for a deal: an index-creation deal is paid for by a sponsor, and the
///         sponsor's money may only move for the DAC and the agent the sponsor
///         named (see `authorizeSponsorship`).
contract BnkrIndexModuleFactory is IModuleFactory {
    using SafeERC20 for IERC20;

    bytes32 internal constant MODULE_ID = bytes32("dac.bankr-index");

    address public immutable indexDealImpl;
    address public immutable managerDealImpl;
    /// The only deal-proposal factory deals of this module may use.
    address public immutable dealGovernanceFactory;
    /// The only module whose evaluators these deals accept.
    address public immutable coreModule;
    IERC20 public immutable usdc;

    /// sponsor => DAC => proposing agent => USDC the sponsor agreed to pay
    mapping(address => mapping(address => mapping(address => uint256))) public sponsorship;

    event SponsorshipAuthorized(address indexed sponsor, address indexed dac, address indexed proposer, uint256 amount);
    event SponsorshipUsed(address indexed sponsor, address indexed dac, address indexed deal, uint256 amount);

    error DealKindNotSupported(bytes4 dealKind);
    error EvaluatorKindNotSupported(bytes4 evaluatorKind);
    error SponsorshipNotAuthorized();

    constructor(
        address indexDealImpl_,
        address managerDealImpl_,
        address dealGovernanceFactory_,
        address coreModule_,
        address usdc_
    ) {
        indexDealImpl = indexDealImpl_;
        managerDealImpl = managerDealImpl_;
        dealGovernanceFactory = dealGovernanceFactory_;
        coreModule = coreModule_;
        usdc = IERC20(usdc_);
    }

    /*//////////////////////////////////////////////////////////////
                                 IDENTITY
    //////////////////////////////////////////////////////////////*/

    function moduleId() external pure returns (bytes32) {
        return MODULE_ID;
    }

    function moduleVersion() external pure returns (uint32 major, uint32 minor, uint32 patch) {
        return (1, 0, 0);
    }

    function moduleManifestURI() external pure returns (string memory) {
        return "";
    }

    function supportedDealKinds() external pure returns (bytes4[] memory kinds) {
        kinds = new bytes4[](2);
        kinds[0] = BnkrDealType.BNKR_INDEX;
        kinds[1] = BnkrDealType.BNKR_INDEX_MANAGER;
    }

    function supportedEvaluatorKinds() external pure returns (bytes4[] memory kinds) {
        kinds = new bytes4[](1);
        kinds[0] = BnkrEvaluatorType.TIME_UNLOCK;
    }

    function supportsDealKind(bytes4 dealKind) public pure returns (bool) {
        return dealKind == BnkrDealType.BNKR_INDEX || dealKind == BnkrDealType.BNKR_INDEX_MANAGER;
    }

    // Both kinds stream the deal's share of unlocked rewards to index holders.
    function supportsDealRewardPool(bytes4 dealKind) external pure returns (bool) {
        return supportsDealKind(dealKind);
    }

    // Only what has been tested with these deals: this module's time-unlock
    // evaluator, and the core revenue evaluator, which scores the fees a deal
    // returns through its DealCell.
    function dealAcceptsEvaluator(bytes4 dealKind, bytes4 evaluatorKind, address evaluatorModule)
        external
        view
        returns (bool)
    {
        if (!supportsDealKind(dealKind)) return false;
        return (evaluatorKind == BnkrEvaluatorType.TIME_UNLOCK && evaluatorModule == address(this))
            || (evaluatorKind == CoreEvaluatorType.REVENUE_EVALUATOR && evaluatorModule == coreModule);
    }

    // The time-unlock evaluator is offered to this module's own deals only.
    function evaluatorAcceptsDeal(bytes4 evaluatorKind, bytes4 dealKind, address dealModule)
        external
        view
        returns (bool)
    {
        return
            evaluatorKind == BnkrEvaluatorType.TIME_UNLOCK && dealModule == address(this) && supportsDealKind(dealKind);
    }

    function dealAcceptsGovernanceFactory(bytes4 dealKind, address governanceFactory) external view returns (bool) {
        return supportsDealKind(dealKind) && governanceFactory == dealGovernanceFactory;
    }

    function isActive() external pure returns (bool) {
        return true;
    }

    function safetyCheck(address) external pure returns (bool) {
        return true;
    }

    /*//////////////////////////////////////////////////////////////
                               SPONSORSHIP
    //////////////////////////////////////////////////////////////*/

    /// @notice Agrees to pay up to `amount` USDC for an index created by a deal
    ///         that `proposer` opens in `dac`. Also approve this factory for the
    ///         USDC. Call again with zero to withdraw.
    /// @dev A plain token allowance would not be enough: `deployDeal` is public,
    ///      and anybody can run their own DAC that approves this module. Naming
    ///      the DAC and the agent is what keeps a third party from spending it.
    function authorizeSponsorship(address dac, address proposer, uint256 amount) external {
        sponsorship[msg.sender][dac][proposer] = amount;
        emit SponsorshipAuthorized(msg.sender, dac, proposer, amount);
    }

    /*//////////////////////////////////////////////////////////////
                                DEPLOYMENT
    //////////////////////////////////////////////////////////////*/

    /// @dev Called by a DAC's DealManager during `createDealProposal`. Anybody
    ///      else may call it too; a deal made that way is not listed in any DAC
    ///      and, for the creation kind, gets no sponsor money.
    function deployDeal(uint256 id, DealParams calldata params, address dac, address dealCell, VotingConfig calldata)
        external
        returns (address dealAddr)
    {
        address impl;
        if (params.dealKind == BnkrDealType.BNKR_INDEX) impl = indexDealImpl;
        else if (params.dealKind == BnkrDealType.BNKR_INDEX_MANAGER) impl = managerDealImpl;
        else revert DealKindNotSupported(params.dealKind);

        dealAddr = address(
            new UUPSProxy(
                impl,
                abi.encodeCall(
                    BnkrIndexDealBase.initialize,
                    (
                        id,
                        dac,
                        params.governanceFactory,
                        IDACCell(dac).getAgentToken(),
                        IDACCell(dac).getMainToken(),
                        params.proposer,
                        address(this)
                    )
                )
            )
        );
        BnkrIndexDealBase(dealAddr).joinDac(dealCell);

        if (params.dealKind == BnkrDealType.BNKR_INDEX) {
            _fundCreation(params, dac, dealAddr);
        }
    }

    /// @dev Moves the sponsor's USDC to the new deal, which creates the index with
    ///      it a few calls later, in the same transaction.
    function _fundCreation(DealParams calldata params, address dac, address dealAddr) internal {
        CreateConfig memory c = abi.decode(params.dealConfig, (CreateConfig));
        uint256 cost = c.deadMintAmount + c.creatorBuyAmount;

        // The DealManager only calls this from `createDealProposal`, which the
        // kernel restricts to `params.proposer` being the caller.
        uint256 authorized = sponsorship[c.sponsor][dac][params.proposer];
        require(msg.sender == IDACCell(dac).getDealManager() && authorized >= cost, SponsorshipNotAuthorized());
        sponsorship[c.sponsor][dac][params.proposer] = authorized - cost;

        usdc.safeTransferFrom(c.sponsor, dealAddr, cost);
        emit SponsorshipUsed(c.sponsor, dac, dealAddr, cost);
    }

    /// @dev Called by the kernel at deal creation, or later through ADD_EVALUATOR.
    function deployEvaluator(
        address dac,
        uint256 id,
        address dealCell,
        DealParams calldata,
        bytes4 evaluatorSelector,
        bytes calldata evaluatorConfig
    ) external returns (address) {
        require(evaluatorSelector == BnkrEvaluatorType.TIME_UNLOCK, EvaluatorKindNotSupported(evaluatorSelector));
        return address(new TimeUnlockEvaluator(dac, id, dealCell, abi.decode(evaluatorConfig, (TimeUnlockConfig))));
    }
}
