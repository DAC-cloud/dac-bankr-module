import { decodeErrorResult, parseAbi, type Hex } from "viem";

/**
 * The custom errors of this module's contracts and of the DAC.cloud kernel
 * under them. A revert reaches a client as four bytes; with this list it can
 * be given its name. (Collected from the build output of both: `forge build`,
 * then every `error` in the ABIs of the contracts below src/ and of the
 * kernel's cells, proposals and tokens.)
 */
export const knownErrorsAbi = parseAbi([
  "error AccessControlBadConfirmation()",
  "error AccessControlUnauthorizedAccount(address account, bytes32 neededRole)",
  "error AgentsLimitReached()",
  "error AllowanceTooLarge()",
  "error AlreadyAttached()",
  "error AlreadyExecuted()",
  "error AlreadyFulfilled()",
  "error AlreadyInitialized()",
  "error AlreadyVoted()",
  "error CannotStartNow()",
  "error CapitalCallExpired()",
  "error CapitalWithdrawNotSupported()",
  "error CheckpointUnorderedInsertion()",
  "error ClaimsNotOpen(uint64 claimableAt)",
  "error ComponentsMismatch()",
  "error ConfigMismatchParams()",
  "error ControlledAddressHasVotingPower()",
  "error ControlledAddressLimitReached()",
  "error ControlledAddressNotContract()",
  "error DeadlineNotPassed()",
  "error DealAlreadyApproved()",
  "error DealInLiquidation()",
  "error DealIsClosed()",
  "error DealIsNotApproved()",
  "error DealIsNotClosed()",
  "error DealKindNotSupported(bytes4 dealKind)",
  "error DealNotRecoverable()",
  "error DividendAlreadyClaimed(uint256 id, address claimer)",
  "error DividendClaimWindowClosed()",
  "error DividendClaimWindowOpen()",
  "error DividendPayoutExceeded()",
  "error DividendsNotEnabled()",
  "error DryRunOk()",
  "error ECDSAInvalidSignature()",
  "error ECDSAInvalidSignatureLength(uint256 length)",
  "error ECDSAInvalidSignatureS(bytes32 s)",
  "error ERC20ExceededSafeSupply(uint256 increasedSupply, uint256 cap)",
  "error ERC20InsufficientAllowance(address spender, uint256 allowance, uint256 needed)",
  "error ERC20InsufficientBalance(address sender, uint256 balance, uint256 needed)",
  "error ERC20InvalidApprover(address approver)",
  "error ERC20InvalidReceiver(address receiver)",
  "error ERC20InvalidSender(address sender)",
  "error ERC20InvalidSpender(address spender)",
  "error ERC2612ExpiredSignature(uint256 deadline)",
  "error ERC2612InvalidSigner(address signer, address owner)",
  "error ERC5805FutureLookup(uint256 timepoint, uint48 clock)",
  "error EarlyReturnsNotAllowed()",
  "error EpochIsCancelled()",
  "error EpochIsFinal()",
  "error EpochNotFound()",
  "error EpochTotalExceeded()",
  "error EvaluatorKindNotSupported(bytes4 evaluatorKind)",
  "error EvaluatorNotCompatible()",
  "error ExecutionDelayNotPassed(uint256 executableAt)",
  "error ExecutionWindowTooShort()",
  "error FeeRecipientMissing()",
  "error FeeShareMissing()",
  "error GovernanceFactoryNotAccepted()",
  "error HoldersLimitReached()",
  "error IndexTermsMismatch()",
  "error InsufficientBalance()",
  "error InsufficientBudget(address token)",
  "error InsufficientGas()",
  "error InsufficientIdleBalance()",
  "error InsufficientRewards()",
  "error InsufficientStake()",
  "error InsufficientTreasury()",
  "error InvalidAccountNonce(address account, uint256 currentNonce)",
  "error InvalidBlockRange()",
  "error InvalidCapitalCall()",
  "error InvalidConfig()",
  "error InvalidDeal(address deal)",
  "error InvalidDealAddress()",
  "error InvalidDealId(uint256 deal)",
  "error InvalidDealState(address deal)",
  "error InvalidEpoch()",
  "error InvalidExecutionDelay()",
  "error InvalidInitialization()",
  "error InvalidMerkleProof()",
  "error InvalidOwner()",
  "error InvalidProof()",
  "error InvalidProposal()",
  "error InvalidToken()",
  "error InvalidTranche()",
  "error InvalidVotingConfig()",
  "error LegalWrapperExecutionExpected()",
  "error LegalWrapperNotSet()",
  "error MaxSupplyExceeded()",
  "error MessageNotAccepted()",
  "error MintBlockedByEvaluator()",
  "error ModuleDisabled()",
  "error ModuleNotApproved()",
  "error NoClaimableRewards()",
  "error NoFunding()",
  "error NoStake()",
  "error NoVotingPower()",
  "error NotADealOfTheAllowedDac()",
  "error NotAFeeProxy()",
  "error NotAllowed()",
  "error NotAnIndex()",
  "error NotAuthorized()",
  "error NotDeal()",
  "error NotDealManager()",
  "error NotEnoughBalance()",
  "error NotFound()",
  "error NotInitialized()",
  "error NotInitializing()",
  "error NotOwner()",
  "error NotResolved()",
  "error NotStakedAgent()",
  "error NotTheRebalancer()",
  "error NotTransferable()",
  "error NotWhitelistDeal()",
  "error NotWhitelistedAgent()",
  "error NothingToDo()",
  "error PairMismatch()",
  "error PaymentFailed()",
  "error PermitExpirationTooShort()",
  "error PreviousEpochNotFinal()",
  "error ProposalAlreadyChallenged()",
  "error ProposalAlreadyExecuted()",
  "error ProposalNotExecutable()",
  "error ProposalNotSupported()",
  "error ProxyNotAttached()",
  "error ProxyNotOwned()",
  "error RebalancerRoleMissing()",
  "error ReentrancyGuardReentrantCall()",
  "error SafeCastOverflowedUintDowncast(uint8 bits, uint256 value)",
  "error SafeERC20FailedOperation(address token)",
  "error SponsorshipNotAuthorized()",
  "error TrancheAlreadySettled()",
  "error TrancheNotExists()",
  "error TransferFailed()",
  "error UnknownToken()",
  "error UnsupportedProposal()",
  "error VestingMissing()",
  "error VestingNotCovered()",
  "error VetoNotEnabled()",
  "error VetoRequired()",
  "error VoteNotPassed()",
  "error VotesExpiredSignature(uint256 expiry)",
  "error VotesLocked()",
  "error VotingEnded()",
  "error VotingNotStarted()",
  "error ZeroAddress()",
  "error ZeroStake()",
]);

/** What to do about the ones a user runs into without having done anything wrong. */
const HINTS: Record<string, string> = {
  VotingNotStarted: "voting opens the second after a proposal is created: send the vote again",
  InsufficientGas:
    "the kernel wants a guaranteed amount of gas in hand for a module's hook. Let the wallet estimate the gas limit (eth_estimateGas) instead of setting one from the gas used",
  NoVotingPower: "nobody had stake in the deal the second before: stake first, then propose",
  VotesLocked: "part of these votes is locked by a vote or an open proposal, and cannot be moved or unwrapped yet",
  VetoRequired: "a deal that can hand its roles on has to be created with vetoEnabled, or with locked roles",
  InvalidExecutionDelay: "the wait before a handover must not be zero, and at most half of the deal's execution window; or lock the roles",
  ExecutionDelayNotPassed: "a proposal that hands a role or the proxy on waits after it passed: the DAC's time to veto it",
  ProposalNotExecutable: "the proposal has not passed, has expired, or is held by the DAC's veto",
  CannotStartNow:
    "the evaluator's start is already taken, the DAC has not approved the deal yet, or the index has no complete price at this moment",
  DealIsClosed:
    "the deal is closed. A deal of this module takes no new proposal after that, until the DAC appoints a liquidator for it; the DAC runs it by message meanwhile",
  InvalidToken: "the token cannot be used here. A deal that manages an index never takes a tranche in the index's own token",
};

/** The revert data somewhere inside an error a client library threw. */
function revertData(error: unknown): Hex | undefined {
  let current = error as { data?: unknown; cause?: unknown } | undefined;
  for (let depth = 0; current && depth < 12; depth++) {
    const data = typeof current.data === "string" ? current.data : (current.data as { data?: unknown } | undefined)?.data;
    if (typeof data === "string" && /^0x[0-9a-fA-F]{8}/.test(data)) return data as Hex;
    current = current.cause as typeof current;
  }
  return undefined;
}

/**
 * Names the contract error behind a failed call or transaction, if it is one
 * of the module's or the kernel's: `ExecutionDelayNotPassed(1794862233)`, with
 * a line on what it means where that helps. Undefined for anything else.
 */
export function explainRevert(error: unknown): string | undefined {
  const data = revertData(error);
  if (!data) return undefined;
  try {
    const { errorName, args } = decodeErrorResult({ abi: knownErrorsAbi, data });
    const call = `${errorName}(${(args ?? []).map(String).join(", ")})`;
    const hint = HINTS[errorName];
    return hint ? `${call}: ${hint}` : call;
  } catch {
    return undefined;
  }
}
