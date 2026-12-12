// The module's own address in the tooling (BASE_MAINNET.module) is the one the deployment
// recorded (deployments/base.json, written by script/Deploy.s.sol when it broadcast). Commands
// mean that address when no other is named, and tell a deal or a fee proxy of this module by it.
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import { getAddress, isAddress } from "viem";
import { BASE_MAINNET, isThisModule } from "../src/index.ts";

const RECORD = fileURLToPath(new URL("../../../deployments/base.json", import.meta.url));

describe("the module as deployed on Base", () => {
  it("is in the tooling under the address the deployment recorded", () => {
    expect(existsSync(RECORD), "deployments/base.json is the record of the deployment and is kept in the repository").toBe(true);
    const record = JSON.parse(readFileSync(RECORD, "utf8")) as Record<string, string>;
    expect(isAddress(record.module ?? "")).toBe(true);
    expect(BASE_MAINNET.module).toBe(getAddress(record.module!));
    // The flash filler is no part of the module, and was deployed after it (script/DeployFiller.s.sol); its address is kept in the same record.
    expect(BASE_MAINNET.filler).toBe(getAddress(record.flashFiller!));
    // Every address of the record is one, in its checksummed spelling.
    for (const [name, address] of Object.entries(record)) expect(address, name).toBe(getAddress(address));
  });

  it("is told from any other factory, however the address is spelled", () => {
    expect(isThisModule(BASE_MAINNET.module)).toBe(true);
    expect(isThisModule(BASE_MAINNET.module.toLowerCase() as `0x${string}`)).toBe(true);
    expect(isThisModule("0x00000000000000000000000000000000000a0d01")).toBe(false);
    expect(isThisModule(undefined)).toBe(false);
  });
});
