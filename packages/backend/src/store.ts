import pg from "pg";
import { getAddress, type Address, type Hex } from "viem";
import { allocationsOf, type EpochFile } from "@dac-cloud/bankr-index-core";

/** Where published allocation files live. Files are immutable and keyed by their root. */
export interface EpochStore {
  save(file: EpochFile): Promise<void>;
  get(chainId: number, rewards: Address, root: Hex): Promise<EpochFile | null>;
  /** Every file for a rewards contract, oldest block range first. */
  list(chainId: number, rewards: Address): Promise<EpochFile[]>;
  /** Only the files in which `account` has an allocation. */
  listFor(chainId: number, rewards: Address, account: Address): Promise<EpochFile[]>;
}

const byRange = (a: EpochFile, b: EpochFile) => (BigInt(a.fromBlock) < BigInt(b.fromBlock) ? -1 : 1);

/** Keeps everything in memory. For tests and for trying the API without a database. */
export class MemoryStore implements EpochStore {
  private files = new Map<string, EpochFile>();

  private key(chainId: number, rewards: Address, root: Hex) {
    return `${chainId}:${getAddress(rewards)}:${root.toLowerCase()}`;
  }

  async save(file: EpochFile) {
    this.files.set(this.key(file.chainId, file.rewards, file.root), file);
  }

  async get(chainId: number, rewards: Address, root: Hex) {
    return this.files.get(this.key(chainId, rewards, root)) ?? null;
  }

  async list(chainId: number, rewards: Address) {
    const prefix = `${chainId}:${getAddress(rewards)}:`;
    return [...this.files.entries()].filter(([k]) => k.startsWith(prefix)).map(([, f]) => f).sort(byRange);
  }

  async listFor(chainId: number, rewards: Address, account: Address) {
    const who = getAddress(account);
    return (await this.list(chainId, rewards)).filter((f) => f.allocations.some((a) => getAddress(a.account) === who));
  }
}

const SCHEMA = `
CREATE TABLE IF NOT EXISTS epochs (
  chain_id   integer     NOT NULL,
  rewards    text        NOT NULL,
  root       text        NOT NULL,
  from_block numeric     NOT NULL,
  file       jsonb       NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (chain_id, rewards, root)
);
CREATE TABLE IF NOT EXISTS allocations (
  chain_id integer NOT NULL,
  rewards  text    NOT NULL,
  root     text    NOT NULL,
  account  text    NOT NULL,
  token    text    NOT NULL,
  amount   numeric NOT NULL,
  PRIMARY KEY (chain_id, rewards, root, account, token),
  FOREIGN KEY (chain_id, rewards, root) REFERENCES epochs (chain_id, rewards, root) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS allocations_by_account ON allocations (chain_id, rewards, account);
`;

/** PostgreSQL. Addresses and roots are stored lower-case. */
export class PostgresStore implements EpochStore {
  private constructor(private pool: pg.Pool) {}

  static async connect(connectionString: string): Promise<PostgresStore> {
    const pool = new pg.Pool({ connectionString });
    await pool.query(SCHEMA);
    return new PostgresStore(pool);
  }

  async close() {
    await this.pool.end();
  }

  async save(file: EpochFile) {
    const key = [file.chainId, file.rewards.toLowerCase(), file.root.toLowerCase()];
    const client = await this.pool.connect();
    try {
      await client.query("BEGIN");
      const inserted = await client.query(
        "INSERT INTO epochs (chain_id, rewards, root, from_block, file) VALUES ($1, $2, $3, $4, $5) ON CONFLICT DO NOTHING",
        [...key, file.fromBlock, JSON.stringify(file)],
      );
      // The same root always carries the same allocations, so a repeat upload changes nothing.
      if (inserted.rowCount) {
        const allocations = allocationsOf(file);
        await client.query(
          `INSERT INTO allocations (chain_id, rewards, root, account, token, amount)
           SELECT $1, $2, $3, * FROM unnest($4::text[], $5::text[], $6::numeric[])`,
          [
            ...key,
            allocations.map((a) => a.account.toLowerCase()),
            allocations.map((a) => a.token.toLowerCase()),
            allocations.map((a) => a.amount.toString()),
          ],
        );
      }
      await client.query("COMMIT");
    } catch (error) {
      await client.query("ROLLBACK");
      throw error;
    } finally {
      client.release();
    }
  }

  async get(chainId: number, rewards: Address, root: Hex) {
    const { rows } = await this.pool.query("SELECT file FROM epochs WHERE chain_id = $1 AND rewards = $2 AND root = $3", [
      chainId,
      rewards.toLowerCase(),
      root.toLowerCase(),
    ]);
    return rows.length ? (rows[0].file as EpochFile) : null;
  }

  async list(chainId: number, rewards: Address) {
    const { rows } = await this.pool.query(
      "SELECT file FROM epochs WHERE chain_id = $1 AND rewards = $2 ORDER BY from_block, created_at",
      [chainId, rewards.toLowerCase()],
    );
    return rows.map((r) => r.file as EpochFile);
  }

  async listFor(chainId: number, rewards: Address, account: Address) {
    const { rows } = await this.pool.query(
      `SELECT e.file FROM epochs e
       WHERE e.chain_id = $1 AND e.rewards = $2
         AND EXISTS (SELECT 1 FROM allocations a
                     WHERE a.chain_id = e.chain_id AND a.rewards = e.rewards AND a.root = e.root AND a.account = $3)
       ORDER BY e.from_block, e.created_at`,
      [chainId, rewards.toLowerCase(), account.toLowerCase()],
    );
    return rows.map((r) => r.file as EpochFile);
  }
}
