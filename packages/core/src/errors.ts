import {
  BaseError,
  ContractFunctionRevertedError,
  ContractFunctionZeroDataError,
  decodeErrorResult,
  parseAbi,
  toFunctionSelector,
  type Hex,
} from "viem";
import { AUCTION_HINTS, bankrAuctionErrorsAbi } from "./auction.ts";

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
  "error BrokenRoute(bytes32 venueId)",
  "error Busy()",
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
  "error IndexUnsettled()",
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
  "error InvalidShare()",
  "error InvalidToken()",
  "error InvalidTranche()",
  "error InvalidVotingConfig()",
  "error KeptShort(uint256 kept, uint256 minKept)",
  "error LegalWrapperExecutionExpected()",
  "error LegalWrapperNotSet()",
  "error MaxSupplyExceeded()",
  "error MessageNotAccepted()",
  "error MintBlockedByEvaluator()",
  "error ModuleDisabled()",
  "error ModuleNotApproved()",
  "error NoClaimableRewards()",
  "error NavUnavailable()",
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
  "error NothingToFill(bytes4 refusal)",
  "error PairMismatch()",
  "error PartialSwap(bytes32 venueId)",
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
  "error RouteShort(uint256 routed, uint256 asked)",
  "error SafeCastOverflowedUintDowncast(uint8 bits, uint256 value)",
  "error SafeCastOverflowedUintToInt(uint256 value)",
  "error SafeERC20FailedOperation(address token)",
  "error SponsorshipNotAuthorized()",
  "error TakeoverAllowed()",
  "error TrancheAlreadySettled()",
  "error TrancheNotExists()",
  "error TransferFailed()",
  "error UnknownToken()",
  "error UnexpectedCallback()",
  "error UnsupportedProposal()",
  "error VestingMissing()",
  "error VestingNotCovered()",
  "error VenueNotSupported(bytes32 venueId)",
  "error Vetoed()",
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
    "the transaction carried too little gas: the kernel wants five million in hand for a deal's close hook, and an index evaluator will not take a read that ran out of gas for a missing price. Let the wallet estimate the gas limit (eth_estimateGas) instead of setting one from the gas used",
  NoVotingPower: "nobody had stake in the deal the second before: stake first, then propose",
  VotesLocked: "part of these votes is locked by a vote or an open proposal, and cannot be moved or unwrapped yet",
  VetoRequired: "a deal that can hand its roles on has to be created with vetoEnabled, or with locked roles",
  InvalidExecutionDelay: "the wait before a handover must not be zero, and at most half of the deal's execution window; or lock the roles",
  ExecutionDelayNotPassed: "a proposal that hands a role or the proxy on waits after it passed: the DAC's time to veto it",
  ProposalNotExecutable: "the proposal has not passed, has expired, or is held by the DAC's veto",
  Vetoed:
    "the DAC voted a challenge to this proposal through. That stops the proposal for good in a deal of this module, whether or not anybody executed the challenge",
  IndexUnsettled:
    "the index is in the middle of a trade of this very transaction (sold or redeemed inside an open Uniswap unlock), and Bankr reports no value for it there. Send the call in a transaction of its own",
  CannotStartNow:
    "the evaluator's start is already taken, the DAC has not approved the deal yet, or the index has no complete price at this moment",
  NavUnavailable: "the index has no complete price at this moment (a stock outside its session, a price Bankr has not pushed): try again later",
  DealIsClosed:
    "the deal is closed. A deal of this module takes no new proposal after that, until the DAC appoints a liquidator for it; the DAC runs it by message meanwhile",
  InvalidToken: "the token cannot be used here. A deal that manages an index never takes a tranche in the index's own token",
  TakeoverAllowed:
    "the token's launch allows a community takeover: Bankr can move its creators' fees to somebody else, so no token deal takes it. The DAC can still hold the token itself, as its wrapped main token",
  PairMismatch:
    "the token's pool is not what the deal's terms say: a token deal wants a Doppler launch paired with the named index, a Launch v4 deal a token Bankr's factory launched, quoted in the named token (or any, with zero) and never in plain ETH",
  NotAnIndex: "the address is not a Bankr index: a manager deal is for an index that exists already",
  RouteShort:
    "the route gives less than the auction asks: its price has not fallen far enough yet to cover the venues' fees. It falls with every second of the tranche; try again a little later",
  KeptShort: "the fill would leave the caller less than --min-kept",
  VenueNotSupported: "the route between the two tokens crosses a Uniswap v4 venue, which this filler does not trade on",
  PartialSwap: "a venue on the route could not take the whole amount: fill a smaller part (--amount)",
};

/**
 * True when a read failed because the contract has no such function (or is no
 * contract), not because the RPC did. Where the answer decides who is paid,
 * the two must never be confused: "this account is no pool" and "the node did
 * not answer" lead to different epochs.
 *
 * viem takes a node's "internal error" (-32603) for a revert too, because some
 * nodes report reverts that way. Here only what says it is a revert is one.
 */
export function isMissingFunction(error: unknown): boolean {
  if (!(error instanceof BaseError)) return false;
  if (error.walk((e) => e instanceof ContractFunctionZeroDataError)) return true;
  if (!error.walk((e) => e instanceof ContractFunctionRevertedError)) return false;
  const rpc = error.walk((e) => typeof (e as { code?: unknown }).code === "number") as
    | { code?: number; message?: string; details?: string }
    | null;
  if (!rpc || rpc.code === 3) return true;
  return /revert/i.test(`${rpc.message ?? ""} ${rpc.details ?? ""}`);
}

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
 * a line on what it means where that helps; or one by which Bankr's rebalancer
 * or vault refuses a step of a plan. Undefined for anything else.
 */
export function explainRevert(error: unknown): string | undefined {
  const data = revertData(error);
  if (!data) return undefined;
  try {
    const { errorName, args } = decodeErrorResult({ abi: knownErrorsAbi, data });
    // What a contract chose to say is shown as plain text, whatever it holds.
    const call = `${errorName}(${(args ?? []).map((arg) => plainText(String(arg))).join(", ")})`;
    const hint = HINTS[errorName];
    // A filler that had nothing to fill passes on why the auction refuses: name that too.
    const inner = errorName === "NothingToFill" ? nameBankr(String(args?.[0])) : undefined;
    return hint ? `${call}: ${hint}` : inner ? `${call}: ${inner}` : call;
  } catch {}
  return nameBankr(data);
}

/** A refusal of Bankr's rebalancer or vault during a plan's run, by name; undefined for anything else. */
function nameBankr(data: string): string | undefined {
  try {
    // A refusal that takes arguments, handed on as its four bytes alone, has none to decode.
    const bare = data.length === 10 ? bankrAuctionErrorsAbi.filter((e) => e.inputs.length > 0).find((e) => toFunctionSelector(`${e.name}(${e.inputs.map((i) => i.type).join(",")})`) === data) : undefined;
    if (bare) return AUCTION_HINTS[bare.name] ? `${bare.name}: ${AUCTION_HINTS[bare.name]}` : bare.name;
    const { errorName, args } = decodeErrorResult({ abi: bankrAuctionErrorsAbi, data: data as Hex });
    const call = `${errorName}(${(args ?? []).map((arg) => plainText(String(arg))).join(", ")})`;
    const hint = AUCTION_HINTS[errorName];
    return hint ? `${call}: ${hint}` : call;
  } catch {
    return undefined;
  }
}

/** The name of a refusal the rebalancer's views report as an error's selector. */
export function auctionRefusal(selector: string): string {
  if (/^0x0{8}$/.test(selector)) return "none";
  return nameBankr(selector) ?? selector;
}

/**
 * Text from somewhere else (a contract's revert reason, a server's answer, a
 * link in a file) as it can be shown in a terminal: without the control
 * characters that move the cursor or recolour what follows, and without the
 * marks that make text read in another order than it is written.
 */
export function plainText(text: string): string {
  return text.replace(/[\u0000-\u0008\u000b-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, "\ufffd");
}

/**
 * `text` with every way a URL can be written taken out: an RPC URL carries its
 * key, and client libraries quote the URL in their errors in the form the URL
 * parser gives it (no default port, lower-case host, escapes), not as it was
 * typed. The URL's path and query, where a key sits, are taken out wherever
 * they appear, as are a user name and password.
 */
export function hideUrl(text: string, url: string | undefined, instead = "<rpc>"): string {
  if (!url) return text;
  const spellings = new Set<string>([url, url.trim()]);
  const secrets = new Set<string>();
  try {
    const parsed = new URL(url.trim());
    spellings.add(parsed.toString());
    spellings.add(parsed.href.replace(/\/$/, ""));
    const bare = new URL(parsed.toString());
    bare.username = "";
    bare.password = "";
    spellings.add(bare.toString());
    for (const part of [parsed.pathname + parsed.search, parsed.pathname, parsed.search, parsed.password, parsed.username]) {
      // Short pieces ("/", "/v2") are not secrets, and replacing them would shred the text.
      if (part.length >= 8) secrets.add(part);
    }
    for (const segment of parsed.pathname.split("/")) if (segment.length >= 8) secrets.add(segment);
    for (const value of parsed.searchParams.values()) if (value.length >= 8) secrets.add(value);
  } catch {
    // Not a URL the parser takes: only its literal spelling can be looked for.
  }
  let out = text;
  for (const spelling of [...spellings].sort((a, b) => b.length - a.length)) if (spelling) out = out.replaceAll(spelling, instead);
  for (const secret of [...secrets].sort((a, b) => b.length - a.length)) out = out.replaceAll(secret, "<hidden>");
  return out;
}
