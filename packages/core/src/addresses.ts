import type { Address } from "viem";

/**
 * This module's own factory, Bankr's index contracts, the Uniswap contracts
 * they trade through, and Doppler, on Base mainnet.
 */
export const BASE_MAINNET = {
  chainId: 8453,
  // The module itself, as deployed on Base on 2026-12-07 (deployments/base.json;
  // a test holds this line to that file). It is the module factory: the
  // address a DAC approves with ADD_MODULE, which makes the deals and the fee
  // proxies. A deal or a proxy that another factory made is not this module's,
  // whatever it says of itself.
  module: "0xeac9B53B63B6fdaCDAbd76bD378f958F5c405DE3",
  // The flash filler for Bankr's rebalance auctions (src/periphery/BnkrFlashFiller.sol), deployed 2026-12-12.
  // No part of the module: anybody's to call, and anybody can deploy another.
  filler: "0x76D2027014b9649384D9A81D8c3c646A0759cDa4",
  factory: "0x49a3A6D33110425099A9f070d22f576f592b46eB",
  hook: "0x2Fd0ba044Faa96A9d1B0f010C0Dac3F696aA2888",
  rebalancer: "0x6Eb0384bFA45dC637ec27f96Ba8898620a3Dcb66",
  // Bankr's component registry: which tokens an index may hold, and the venues its auctions are priced on.
  registry: "0xDE72f09Bf147d241854A3D554D763C35774c92B6",
  feeSplitter: "0x9a926c8435074B18D14EC8c11C3912681a112d99",
  lens: "0x0E19BDeB4EF2443413926b9Daa72E484f63BB72b",
  poolManager: "0x498581fF718922c3f8e6A244956aF099B2652b2b",
  usdc: "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913",
  weth: "0x4200000000000000000000000000000000000006",
  // Doppler, which Bankr launches its tokens through.
  dopplerFees: "0xBDF938149ac6a781F94FAa0ed45E6A0e984c6544",
  dopplerAirlock: "0x660eAaEdEBc968f8f3694354FA8EC0b4c5Ba8D12",
  dopplerRehypeHook: "0x9982538F41f2ae29ddb9d3D9307010052984FDbB",
  // Bankr's own launch contracts (Launch v4), every Bankr launch's since the end of November 2026.
  bankrLaunchFactory: "0x8cdE4Edb9A51909eef93F102f5Ce1b950769792E",
  bankrLedger: "0x7C836e937831Cd5931A1ACbB9117dF9714D7d1F7",
  bankrLaunchHook: "0xf8Df392d399aF9c1235B02e5df8c56fEdb7978Cc",
  bankrLocker: "0x9525077330d2f7954CC85820227921acD7BD45ff",
} as const satisfies Record<string, Address | number>;

export const ZERO_ADDRESS: Address = "0x0000000000000000000000000000000000000000";
export const DEAD_ADDRESS: Address = "0x000000000000000000000000000000000000dEaD";
