import pg from "pg";
import { getAddress, type Address, type Hex } from "viem";
import { allocationsOf, type EpochFile } from "@dac-cloud/bankr-index-core";

/** A file without its allocations: what a listing needs. */
export type EpochSummary = Omit<EpochFile, "allocations">;

/**
 * Where published allocation files live, keyed by their root. A root always
 * stands for the same allocations; what else a file says about them can be
 * corrected by whoever holds the upload token.
 */
export interface EpochStore {
  /**
   * Stores a file that has passed `checkEpochFile`. An existing file for the
   * same root is kept unless `replace` is set. Returns whether it was written.
   */
  save(file: EpochFile, replace?: boolean): Promise<boolean>;
  get(chainId: number, rewards: Address, root: Hex): Promise<EpochFile | null>;
  /** True when a file is stored for this root. */
  has(chainId: number, rewards: Address, root: Hex): Promise<boolean>;
  /** True when there is at least one file for this rewards contract. */
  knows(chainId: number, rewards: Address): Promise<boolean>;
  /** Every file's summary for a rewards contract, oldest block range first. */
  list(chainId: number, rewards: Address): Promise<EpochSummary[]>;
  /** Only the files in which `account` has an allocation. */
  listFor(chainId: number, rewards: Address, account: Address): Promise<EpochFile[]>;
}

const byRange = (a: EpochSummary, b: EpochSummary) => (BigInt(a.fromBlock) < BigInt(b.fromBlock) ? -1 : 1);

/** Keeps everything in memory. For tests and for trying the API without a database. */
export class MemoryStore implements EpochStore {
  private files = new Map<string, EpochFile>();

  private key(chainId: number, rewards: Address, root: Hex) {
    return `${chainId}:${getAddress(rewards)}:${root.toLowerCase()}`;
  }

  private filesOf(chainId: number, rewards: Address): EpochFile[] {
    const prefix = `${chainId}:${getAddress(rewards)}:`;
    return [...this.files.entries()].filter(([k]) => k.startsWith(prefix)).map(([, f]) => f).sort(byRange);
  }

  async save(file: EpochFile, replace = false) {
    const key = this.key(file.chainId, file.rewards, file.root);
    if (this.files.has(key) && !replace) return false;
    this.files.set(key, file);
    return true;
  }

  async get(chainId: number, rewards: Address, root: Hex) {
    return this.files.get(this.key(chainId, rewards, root)) ?? null;
  }

  async has(chainId: number, rewards: Address, root: Hex) {
    return this.files.has(this.key(chainId, rewards, root));
  }

  async knows(chainId: number, rewards: Address) {
    return this.filesOf(chainId, rewards).length > 0;
  }

  async list(chainId: number, rewards: Address) {
    return this.filesOf(chainId, rewards).map(({ allocations: _, ...summary }) => summary);
  }

  async listFor(chainId: number, rewards: Address, account: Address) {
    const who = account.toLowerCase();
    return this.filesOf(chainId, rewards).filter((f) => f.allocations.some((a) => a.account.toLowerCase() === who));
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
    // An idle connection the database drops (a restart, a failover) reports here.
    // Unhandled, that would end the process; the pool replaces the connection by itself.
    pool.on("error", (error) => console.error(`database connection lost: ${error.message}`));
    await pool.query(SCHEMA);
    return new PostgresStore(pool);
  }

  async close() {
    await this.pool.end();
  }

  async save(file: EpochFile, replace = false) {
    const key = [file.chainId, file.rewards.toLowerCase(), file.root.toLowerCase()];
    const client = await this.pool.connect();
    try {
      await client.query("BEGIN");
      const inserted = await client.query(
        "INSERT INTO epochs (chain_id, rewards, root, from_block, file) VALUES ($1, $2, $3, $4, $5) ON CONFLICT DO NOTHING",
        [...key, file.fromBlock, JSON.stringify(file)],
      );
      let written = Boolean(inserted.rowCount);
      if (!written && replace) {
        // The same root always carries the same allocations: only the rest of the file can differ.
        await client.query("UPDATE epochs SET from_block = $4, file = $5 WHERE chain_id = $1 AND rewards = $2 AND root = $3", [
          ...key,
          file.fromBlock,
          JSON.stringify(file),
        ]);
        written = true;
      }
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
      return written;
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

  async has(chainId: number, rewards: Address, root: Hex) {
    const { rows } = await this.pool.query("SELECT 1 FROM epochs WHERE chain_id = $1 AND rewards = $2 AND root = $3", [
      chainId,
      rewards.toLowerCase(),
      root.toLowerCase(),
    ]);
    return rows.length > 0;
  }

  async knows(chainId: number, rewards: Address) {
    const { rows } = await this.pool.query("SELECT 1 FROM epochs WHERE chain_id = $1 AND rewards = $2 LIMIT 1", [
      chainId,
      rewards.toLowerCase(),
    ]);
    return rows.length > 0;
  }

  async list(chainId: number, rewards: Address) {
    // Without the allocations: a listing must not cost as much as every file it lists.
    const { rows } = await this.pool.query(
      "SELECT file - 'allocations'::text AS file FROM epochs WHERE chain_id = $1 AND rewards = $2 ORDER BY from_block, created_at",
      [chainId, rewards.toLowerCase()],
    );
    return rows.map((r) => r.file as EpochSummary);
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
