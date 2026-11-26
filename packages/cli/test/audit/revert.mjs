/** Thrown by a scenario's handler to make an eth_call revert with this data. */
export class Revert extends Error {
  constructor(data = "0x") {
    super("execution reverted");
    this.data = data;
  }
}
