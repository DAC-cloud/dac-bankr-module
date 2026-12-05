// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {DealParams, VotingConfig} from "dac-cloud/interfaces/Structs.sol";
import {IModuleFactory} from "dac-cloud/interfaces/IModuleFactory.sol";
import {IDACCell} from "dac-cloud/interfaces/IDACCell.sol";
import {UUPSProxy} from "dac-cloud/kernel/proxies/UUPSProxy.sol";
import {CoreEvaluatorType} from "dac-cloud/modules/core/CoreModuleDeals.sol";
import {BnkrDealType, BnkrEvaluatorType, CreateConfig} from "./BnkrIndexTypes.sol";
import {BnkrRewardsDealBase} from "./deals/BnkrRewardsDealBase.sol";
import {IDopplerFees} from "./bankr/IDoppler.sol";
import {IBankrLaunchFactory} from "./bankr/IBankrLaunch.sol";
import {BnkrFeeProxy} from "./token/BnkrFeeProxy.sol";
import {BnkrIndexEvaluatorFactory} from "./evaluators/BnkrIndexEvaluatorFactory.sol";

/// @title BnkrIndexModuleFactory
/// @notice DAC module for governing Bankr indexes and the tokens paired with
///         them. Four deal kinds, one proposal factory, and three evaluators
///         of its own: one that unlocks rewards with time, and two for index
///         deals that unlock them with the index's price, or with how much the
///         index beats the basket it started from. Deals can also use the core
///         module's revenue evaluator, which scores the income they return to
///         the DAC.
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
    address public immutable tokenDealImpl;
    address public immutable tokenV4DealImpl;
    /// The only deal-proposal factory deals of this module may use.
    address public immutable dealGovernanceFactory;
    /// Makes the module's evaluators: their code does not fit in here.
    BnkrIndexEvaluatorFactory public immutable evaluatorFactory;
    /// The only module whose evaluators these deals accept.
    address public immutable coreModule;
    IERC20 public immutable usdc;
    /// Where a fee proxy claims from: Doppler's pool initializer, for Bankr's
    /// tokens until November 2026, and Bankr's own launch factory since.
    IDopplerFees public immutable dopplerFees;
    IBankrLaunchFactory public immutable bankrLaunchFactory;

    /// True for the fee proxies this factory created. A token deal takes over
    /// nothing else: only this code is known to leave the previous owner no way back.
    mapping(address => bool) public isFeeProxy;
    /// How many fee proxies an account has created: part of the next one's address.
    mapping(address => uint256) public feeProxyCount;
    /// sponsor => DAC => proposing agent => USDC the sponsor agreed to pay
    mapping(address => mapping(address => mapping(address => uint256))) public sponsorship;

    event SponsorshipAuthorized(address indexed sponsor, address indexed dac, address indexed proposer, uint256 amount);
    event SponsorshipUsed(address indexed sponsor, address indexed dac, address indexed deal, uint256 amount);
    event FeeProxyCreated(address indexed proxy, address indexed creator);

    error DealKindNotSupported(bytes4 dealKind);
    error SponsorshipNotAuthorized();
    error NotDealManager();

    constructor(
        address indexDealImpl_,
        address managerDealImpl_,
        address tokenDealImpl_,
        address tokenV4DealImpl_,
        address dealGovernanceFactory_,
        address evaluatorFactory_,
        address coreModule_,
        address usdc_,
        address dopplerFees_,
        address bankrLaunchFactory_
    ) {
        indexDealImpl = indexDealImpl_;
        managerDealImpl = managerDealImpl_;
        tokenDealImpl = tokenDealImpl_;
        tokenV4DealImpl = tokenV4DealImpl_;
        dopplerFees = IDopplerFees(dopplerFees_);
        bankrLaunchFactory = IBankrLaunchFactory(bankrLaunchFactory_);
        dealGovernanceFactory = dealGovernanceFactory_;
        evaluatorFactory = BnkrIndexEvaluatorFactory(evaluatorFactory_);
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
        kinds = new bytes4[](4);
        kinds[0] = BnkrDealType.BNKR_INDEX;
        kinds[1] = BnkrDealType.BNKR_INDEX_MANAGER;
        kinds[2] = BnkrDealType.BNKR_TOKEN;
        kinds[3] = BnkrDealType.BNKR_TOKEN_V4;
    }

    function supportedEvaluatorKinds() external pure returns (bytes4[] memory kinds) {
        kinds = new bytes4[](3);
        kinds[0] = BnkrEvaluatorType.TIME_UNLOCK;
        kinds[1] = BnkrEvaluatorType.INDEX_PRICE;
        kinds[2] = BnkrEvaluatorType.INDEX_BASKET;
    }

    function supportsDealKind(bytes4 dealKind) public pure returns (bool) {
        return dealKind == BnkrDealType.BNKR_INDEX || dealKind == BnkrDealType.BNKR_INDEX_MANAGER
            || dealKind == BnkrDealType.BNKR_TOKEN || dealKind == BnkrDealType.BNKR_TOKEN_V4;
    }

    // Every kind streams the deal's share of unlocked rewards to the holders
    // of the index or token it is about.
    function supportsDealRewardPool(bytes4 dealKind) external pure returns (bool) {
        return supportsDealKind(dealKind);
    }

    // Only what has been tested with these deals: this module's own evaluators,
    // and the core revenue evaluator, which scores the income a deal returns
    // through its DealCell.
    function dealAcceptsEvaluator(bytes4 dealKind, bytes4 evaluatorKind, address evaluatorModule)
        external
        view
        returns (bool)
    {
        if (evaluatorModule == address(this)) return _ownEvaluatorFits(evaluatorKind, dealKind);
        return supportsDealKind(dealKind) && evaluatorKind == CoreEvaluatorType.REVENUE_EVALUATOR
            && evaluatorModule == coreModule;
    }

    // The module's evaluators are offered to its own deals only.
    function evaluatorAcceptsDeal(bytes4 evaluatorKind, bytes4 dealKind, address dealModule)
        external
        view
        returns (bool)
    {
        return dealModule == address(this) && _ownEvaluatorFits(evaluatorKind, dealKind);
    }

    // The time unlock fits any of the module's deals. The two that read an
    // index's price fit the deals that manage an index, and nothing else: they
    // ask the deal which index that is.
    function _ownEvaluatorFits(bytes4 evaluatorKind, bytes4 dealKind) internal pure returns (bool) {
        if (evaluatorKind == BnkrEvaluatorType.TIME_UNLOCK) return supportsDealKind(dealKind);
        return (evaluatorKind == BnkrEvaluatorType.INDEX_PRICE || evaluatorKind == BnkrEvaluatorType.INDEX_BASKET)
            && (dealKind == BnkrDealType.BNKR_INDEX || dealKind == BnkrDealType.BNKR_INDEX_MANAGER);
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
    /// @dev A plain token allowance would not be enough: anybody can run their
    ///      own DAC that approves this module. Naming the DAC and the agent is
    ///      what keeps a third party from spending it.
    function authorizeSponsorship(address dac, address proposer, uint256 amount) external {
        sponsorship[msg.sender][dac][proposer] = amount;
        emit SponsorshipAuthorized(msg.sender, dac, proposer, amount);
    }

    /*//////////////////////////////////////////////////////////////
                               FEE PROXIES
    //////////////////////////////////////////////////////////////*/

    /// @notice Creates a fee proxy owned by the caller. Name its address as the
    ///         fee recipient (and vesting recipient) when launching a token on
    ///         Bankr; later, allow a DAC on it and a token deal of that DAC can
    ///         take it over.
    /// @dev A launch names its recipient for good. The proxy's address depends
    ///      on its creator alone (and on how many it has made), never on what
    ///      else was created around it: a reordered block cannot put somebody
    ///      else's proxy at the address a creator was given.
    function createFeeProxy() external returns (address proxy) {
        bytes32 salt = keccak256(abi.encode(msg.sender, feeProxyCount[msg.sender]++));
        proxy = address(new BnkrFeeProxy{salt: salt}(dopplerFees, bankrLaunchFactory, msg.sender));
        isFeeProxy[proxy] = true;
        emit FeeProxyCreated(proxy, msg.sender);
    }

    /*//////////////////////////////////////////////////////////////
                                DEPLOYMENT
    //////////////////////////////////////////////////////////////*/

    /// @dev Called by a DAC's DealManager during `createDealProposal`. The
    ///      caller has to be the DealManager of the DAC it names, so nobody can
    ///      have a deal made in somebody else's DAC. That is all this can check:
    ///      the kernel keeps no list of DACs, and anybody can stand up a
    ///      contract that calls itself one and have deals made for it. A deal of
    ///      this module is therefore only as good as its DAC. Before handing an
    ///      index or a proxy to a deal, look up which DAC it belongs to and that
    ///      this DAC's DealManager lists it (`dac()`, `dealId()`; the fee proxy
    ///      does this itself in `attach`).
    function deployDeal(uint256 id, DealParams calldata params, address dac, address dealCell, VotingConfig calldata)
        external
        returns (address dealAddr)
    {
        require(msg.sender == IDACCell(dac).getDealManager(), NotDealManager());

        address impl;
        if (params.dealKind == BnkrDealType.BNKR_INDEX) impl = indexDealImpl;
        else if (params.dealKind == BnkrDealType.BNKR_INDEX_MANAGER) impl = managerDealImpl;
        else if (params.dealKind == BnkrDealType.BNKR_TOKEN) impl = tokenDealImpl;
        else if (params.dealKind == BnkrDealType.BNKR_TOKEN_V4) impl = tokenV4DealImpl;
        else revert DealKindNotSupported(params.dealKind);

        dealAddr = address(
            new UUPSProxy(
                impl,
                abi.encodeCall(
                    BnkrRewardsDealBase.initialize,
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
        BnkrRewardsDealBase(dealAddr).joinDac(dealCell);

        if (params.dealKind == BnkrDealType.BNKR_INDEX) {
            _fundCreation(params, dac, dealAddr);
        }
    }

    /// @dev Moves the sponsor's USDC to the new deal, which creates the index with
    ///      it a few calls later, in the same transaction.
    function _fundCreation(DealParams calldata params, address dac, address dealAddr) internal {
        CreateConfig memory c = abi.decode(params.dealConfig, (CreateConfig));
        uint256 cost = c.deadMintAmount + c.creatorBuyAmount;

        // The DealManager only calls `deployDeal` from `createDealProposal`, which
        // the kernel restricts to `params.proposer` being the caller.
        uint256 authorized = sponsorship[c.sponsor][dac][params.proposer];
        require(authorized >= cost, SponsorshipNotAuthorized());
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
        return evaluatorFactory.deploy(evaluatorSelector, dac, id, dealCell, evaluatorConfig);
    }
}
