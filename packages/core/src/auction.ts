import { parseAbi } from "viem";

/**
 * The running of a rebalance plan at Bankr, after its notice: the steps anyone
 * can take (record prices, activate, start a tranche, fill it, end the plan),
 * and this module's flash filler.
 *
 * Read from the verified sources of Bankr's rebalancer and index vault on
 * Base. A plan trades by Dutch auction, one tranche at a time: the rebalancer
 * picks a pair and a size, and asks a price for it that falls with time.
 */

/** Bankr's rebalancer: what a plan's keeper calls and reads. */
export const auctionAbi = parseAbi([
  "function pokeReferences(address[] assets)",
  "function activatePlan(address vault)",
  "function startTranche(address vault) returns (uint64 trancheId, address sellToken, address buyToken, bool frozenOrStopped)",
  "function closeTranche(address vault)",
  "function endPlan(address vault)",
  "function auctionsPaused() view returns (bool)",
  "function previewStart(address vault) view returns (address sellToken, address buyToken, uint256 valueUsdE18, uint8 tier, bytes4 refusal)",
  "function quoteFill(address vault, uint256 sellAmount, address filler) view returns (uint256 buyAmount, uint256 minSell, uint256 maxSell, uint256 priceE18, bytes4 refusal)",
  "function referenceOf(address asset) view returns (uint256 usdE18, uint8 mode, uint8 tier)",
  "function referenceSamples(address asset) view returns (uint128[6] refsE18, uint96[6] markLoE18, uint96[6] markHiE18, uint64[6] at)",
  "struct TrancheView { uint64 id; uint64 planId; address sellToken; address buyToken; uint8 tier; bool signedLeg; bool early; uint64 startAt; uint64 endAt; uint16 premiumBps; uint16 floorBps; uint16 kneeBps; uint16 feePartBps; uint128 refSellUsdE18; uint128 refBuyUsdE18; uint128 valueUsdE18; uint128 earlyValueUsdE18; uint256 initialPerShareE36; uint256 remainingPerShareE36; uint256 remainingSell; uint256 soldTotal; uint256 receivedTotal; uint8 ended; }",
  "function trancheOf(address vault) view returns (TrancheView)",
  "event PlanActivated(address indexed vault, uint64 indexed planId, uint256 navPerShareE18, uint16 soldCapBps)",
  "event PlanFrozen(address indexed vault, uint64 indexed planId, uint8 reason, address asset)",
  "event PlanEnded(address indexed vault, uint64 indexed planId, uint8 status)",
  "event StartSkipped(address indexed vault, address sellToken, address buyToken, bytes4 reason)",
  "event TrancheStarted(address indexed vault, uint64 indexed planId, uint64 indexed trancheId, address starter, address sellToken, address buyToken, uint8 tier, bool signedLeg, uint256 refSellUsdE18, uint256 refBuyUsdE18, uint256 valueUsdE18, uint256 sellAmount, uint16 premiumBps, uint16 floorBps, uint16 kneeBps, uint16 feePartBps, uint64 startAt, uint64 endAt)",
  "event TrancheFilled(address indexed vault, uint64 indexed trancheId, address indexed filler, address recipient, uint256 sellAmount, uint256 buyAmount, uint256 received, uint256 priceE18, uint256 lossUsdE18, bool early, bool backstop)",
  "event TrancheClosed(address indexed vault, uint64 indexed trancheId, uint8 reason, uint256 soldTotal, uint256 receivedTotal, uint256 unfilledValueUsdE18, uint16 filledBps, uint8 misses, uint64 nextStartAt)",
]);

/** The vault's own books, as the rebalancer reads them. */
export const vaultBookAbi = parseAbi(["function heldBalance(address token) view returns (uint256)"]);

/** Bankr's component registry: the route an auction pair is priced on. */
export const routeRegistryAbi = parseAbi([
  "function pairPath(address x, address y) view returns (address[] tokens, bytes32[] ids, uint16 feeBps)",
  "struct Venue { uint8 kind; address pool; address factory; address token0; address token1; uint24 fee; int24 tickSpacing; address hooks; uint24 keyFee; uint128 depth2PctUsdE18; uint128 maxRebalanceTradeUsdE18; uint32 revision; }",
  "function venue(bytes32 venueId) view returns (Venue)",
]);

/** BnkrFlashFiller (src/periphery/BnkrFlashFiller.sol). */
export const fillerAbi = parseAbi([
  "function REBALANCER() view returns (address)",
  "function REGISTRY() view returns (address)",
  "function fill(address vault, uint64 trancheId, uint256 sellAmount, uint16 vaultShareBps, uint256 minKept, address to) returns (uint256 sold, uint256 paid, uint256 kept)",
  "event Filled(address indexed vault, uint64 indexed trancheId, address indexed by, address sellToken, uint256 sold, address buyToken, uint256 asked, uint256 paid, uint256 kept, address to)",
]);

/**
 * The errors by which Bankr's rebalancer and vault refuse a step of a plan.
 * Kept apart from the module's own (errors.ts): they are another protocol's,
 * and some share a name with one of ours.
 */
export const bankrAuctionErrorsAbi = parseAbi([
  "error NotIndexRebalancer()",
  "error PlanInProgress()",
  "error TooSoon(uint64 earliest)",
  "error InvalidTargets()",
  "error StockTargetInCryptoIndex(address token)",
  "error TurnoverTooHigh(uint256 turnoverBps)",
  "error TurnoverTooLow(uint256 turnoverBps)",
  "error PlanSpanTooLong()",
  "error NoActivePlan()",
  "error NotStarted()",
  "error PlanExpired()",
  "error NotFrozen()",
  "error NoCleanSession()",
  "error StatusNotClean(address asset)",
  "error PoolManagerUnlocked()",
  "error PlanOnHold()",
  "error ModeOff()",
  "error NotManual()",
  "error NotAuto()",
  "error InvalidModeConfig()",
  "error NoChange()",
  "error RuleNotMet(uint256 maxDriftBps)",
  "error AuctionsArePaused()",
  "error TrancheLive(uint64 trancheId)",
  "error TrancheFinished(uint64 trancheId)",
  "error WrongTranche()",
  "error TooEarly()",
  "error TrancheOver()",
  "error NoEligiblePair()",
  "error TrancheTooSmall(uint256 valueUsdE18)",
  "error NoReference(address asset)",
  "error NoReferenceHistory(address asset)",
  "error NoMarketHistory(address asset)",
  "error ReferenceSpike(address asset, uint256 moveBps)",
  "error ReferenceDrifted(address asset, uint256 bps)",
  "error ReferenceDiverged(address sellToken, address buyToken, uint256 bps)",
  "error FillSize(uint256 minSell, uint256 maxSell)",
  "error BuyAboveMax(uint256 buyAmount, uint256 maxBuyAmount)",
  "error BelowLiveFloor(uint256 buyAmount, uint256 liveFloorAmount)",
  "error BelowPoolFloor(uint256 buyAmount, uint256 poolFloorAmount)",
  "error LossBudget()",
  "error InvalidRecipient()",
  // The vault, inside a fill.
  "error Locked()",
  "error PaymentShort(address token, uint256 received, uint256 owed)",
  "error InputMismatch(address token)",
  "error BudgetExceeded(address token)",
  "error ComponentInShortfall(address token)",
  "error SupplyChanged()",
  "error UnknownComponent(address token)",
]);

/** What to do about the ones a keeper runs into in the ordinary course. */
export const AUCTION_HINTS: Record<string, string> = {
  NoReferenceHistory:
    "a tranche starts only for tokens whose price was recorded 30 to 90 minutes before: run `bnkr-index plan poke`, wait half an hour, and start within the hour after",
  NoReference: "Bankr has no fresh price for this asset just now (a stock outside its session, a signed price that has aged): try again shortly, or in the US session",
  NoMarketHistory: "the asset's venue has no price history the rebalancer can read yet: poke its references and wait a quarter of an hour",
  NotStarted: "the plan's notice has not run out",
  NoActivePlan: "the plan is not active: activate it first (`bnkr-index plan activate`), or it has ended",
  TrancheLive: "a tranche is running: fill it, or wait until it is over and close it",
  TrancheFinished: "the last tranche is filled or over but still open: close it (`bnkr-index plan close`), or start, which closes it first",
  TooEarly: "a tranche cannot be filled in the second it was started: send the fill again",
  TrancheOver: "the tranche's time is up: start the next one",
  WrongTranche: "no tranche is running, or not the one named",
  NoEligiblePair: "nothing is left to trade at this moment: the plan is done (`bnkr-index plan end`), or the day's turnover is used up and refills with time",
  TrancheTooSmall:
    "what this pair could trade just now is under a dollar: little is left of it, or the day's turnover (5% of the index, refilling over 24 hours) is used up",
  PlanInProgress: "the plan is not done yet: a target is still outside its tolerance, or an exit is not sold",
  BelowLiveFloor: "prices moved against the tranche since it started: what it asks is under its floor at live prices. It can be filled again when they come back, or the next tranche starts from fresh ones",
  BelowPoolFloor: "the venues' prices moved against the tranche since it started: what it asks is under its floor at the pools' prices",
  AuctionsArePaused: "Bankr has paused its auctions",
  ReferenceSpike: "the asset's price moved too far within the last hour and a half for a tranche to start; it can once the move is older",
};

export const REF_TIERS = ["LIVE", "EXTENDED", "POOL_TWAP"] as const;
export const TRANCHE_ENDS = ["live", "FILLED", "EXPIRED", "CANCELLED", "FROZEN", "PLAN_ENDED"] as const;

/** A tranche's price curve, in the terms the rebalancer wrote down when it started. */
export interface Curve {
  startAt: bigint | number;
  endAt: bigint | number;
  premiumBps: number;
  kneeBps: number;
  floorBps: number;
}

/**
 * How far the tranche's ask stands from its start reference at `now`, in bps:
 * positive above it, negative under. The premium falls to nothing over the
 * first 15% of the tranche's time, the ask then falls to the knee at 75% and
 * to the floor at 90%, and stays there.
 */
export function curveBps(curve: Curve, now: number): number {
  const start = Number(curve.startAt);
  const length = Number(curve.endAt) - start;
  const u = now <= start ? 0 : now >= start + length ? 10_000 : Math.floor(((now - start) * 10_000) / length);
  if (u < 1_500) return (curve.premiumBps * (1_500 - u)) / 1_500;
  if (u < 7_500) return -(curve.kneeBps * (u - 1_500)) / 6_000;
  if (u < 9_000) return -curve.kneeBps - ((curve.floorBps - curve.kneeBps) * (u - 7_500)) / 1_500;
  return -curve.floorBps;
}

/** The moment the ask first stands `bps` under the start reference; undefined if it never falls that far. */
export function curveReaches(curve: Curve, bps: number): number | undefined {
  if (bps > curve.floorBps) return undefined;
  const start = Number(curve.startAt);
  const length = Number(curve.endAt) - start;
  const u =
    bps <= 0
      ? 1_500
      : bps <= curve.kneeBps
        ? 1_500 + (6_000 * bps) / curve.kneeBps
        : 7_500 + (1_500 * (bps - curve.kneeBps)) / (curve.floorBps - curve.kneeBps);
  return Math.ceil(start + (u * length) / 10_000);
}

/** Whether a holding counts as settled for a plan's end: within 25 bps or a tenth of its target; an exit under 4 bps. */
export function settled(weightBps: number, targetBps: number): boolean {
  if (targetBps === 0) return weightBps < 4;
  return Math.abs(weightBps - targetBps) <= Math.max(25, targetBps / 10);
}
