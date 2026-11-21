import { Attribution } from "ox/erc8021";
import { concat, type Hex } from "viem";

/**
 * DAC.cloud's Base Builder Code.
 *
 * Builder Codes attribute activity on Base to the app that produced it
 * (https://docs.base.org/specifications/builder-codes/overview). The code
 * travels as an ERC-8021 data suffix at the very end of a transaction's
 * calldata. Contracts do not read the extra bytes, so it changes nothing about
 * what a call does; it costs a few hundred gas.
 *
 * Every transaction this tooling sends, and every one it prepares for somebody
 * else to send, carries it by default: the same code, the same way, as the
 * DAC.cloud SDK. See `BuilderCodesOption` to add a code of your own or to send none.
 */
export const DAC_CLOUD_BUILDER_CODE = "bc_5gl5e8w2";

/**
 * The builder codes a transaction is attributed to: a list, in the order they
 * are encoded, or `false` for no attribution at all. An app built on this
 * library names itself beside DAC.cloud with `[yourCode, DAC_CLOUD_BUILDER_CODE]`.
 */
export type BuilderCodesOption = readonly string[] | false;

// The codes are joined with commas into one ASCII string whose length is kept
// in a single byte: a code is printable ASCII without a comma or a space.
const BUILDER_CODE = /^[\x21-\x2b\x2d-\x7e]+$/;

/**
 * The ERC-8021 data suffix (schema 0) of a set of builder codes:
 * `codes (ASCII, comma-separated) ∥ their length (1 byte) ∥ schema id 0x00 ∥ 16-byte marker`.
 * DAC.cloud's code by default. Undefined when there is nothing to append.
 */
export function builderCodeDataSuffix(codes: BuilderCodesOption = [DAC_CLOUD_BUILDER_CODE]): Hex | undefined {
  if (codes === false || codes.length === 0) return undefined;
  for (const code of codes) {
    if (!BUILDER_CODE.test(code)) throw new Error(`'${code}' is not a builder code: printable ASCII without commas or spaces`);
  }
  if (codes.join(",").length > 255) throw new Error("builder codes too long: the comma-separated list has to fit in 255 bytes");
  return Attribution.toDataSuffix({ codes });
}

/** The builder codes at the end of a transaction's calldata. Empty when it carries none. */
export function readBuilderCodes(data: Hex): string[] {
  return [...(Attribution.fromData(data)?.codes ?? [])];
}

/**
 * Calldata with the attribution at its end. Calldata that already ends in
 * these very codes is returned as it is, so a transaction prepared here and
 * then sent from here is not tagged twice.
 */
export function withBuilderCodes(data: Hex, codes: BuilderCodesOption = [DAC_CLOUD_BUILDER_CODE]): Hex {
  const suffix = builderCodeDataSuffix(codes);
  if (!suffix || data.toLowerCase().endsWith(suffix.slice(2).toLowerCase())) return data;
  return concat([data, suffix]);
}
