import pg from "pg";
import { getAddress, type Address, type Hex } from "viem";
import { allocationsOf, type EpochFile } from "@dac-cloud/bankr-index-core";

/** A file without its allocations: what a listing needs. `suppliedBy` is who gave the service the file: its operator, or an agent's address. */
export type EpochSummary = Omit<EpochFile, "allocations"> & { suppliedBy?: string };

/** What one account is allocated in one file. */
export interface AccountHolding {
  summary: EpochSummary;
  allocations: { token: Address; amount: bigint }[];
}

/**
 * Where published allocation files live, keyed by their root. A root always
 * stands for the same allocations; what else a file says about them is the
 * word of whoever supplied it, and can be corrected by the service's operator.
 */
export interface EpochStore {
  /**
   * Stores a file that has passed `checkEpochFile`, with its tree (see
   * `packTree`) and who supplied it. An existing file for the same root is
   * kept unless `replace` is set. Returns whether it was written.
   */
  save(file: EpochFile, tree: Uint8Array, suppliedBy: string, replace?: boolean): Promise<boolean>;
  get(chainId: number, rewards: Address, root: Hex): Promise<EpochFile | null>;
  /** The file's tree, as stored beside it; null for a file stored before trees were. */
  tree(chainId: number, rewards: Address, root: Hex): Promise<Uint8Array | null>;
  /** True when a file is stored for this root. */
  has(chainId: number, rewards: Address, root: Hex): Promise<boolean>;
  /** True when there is at least one file for this rewards contract. */
  knows(chainId: number, rewards: Address): Promise<boolean>;
  /** Every file's summary for a rewards contract, oldest block range first. */
  list(chainId: number, rewards: Address): Promise<EpochSummary[]>;
  /** What `account` is allocated, file by file, without the files themselves. */
  holdingsOf(chainId: number, rewards: Address, account: Address): Promise<AccountHolding[]>;
  /** Lets a file go: one that was proposed and can no longer be published. */
  remove(chainId: number, rewards: Address, root: Hex): Promise<void>;
}

const byRange = (a: EpochSummary, b: EpochSummary) => (BigInt(a.fromBlock) < BigInt(b.fromBlock) ? -1 : 1);
const summaryOf = (file: EpochFile, suppliedBy: string): EpochSummary => {
  const { allocations: _, ...rest } = file;
  return { ...rest, suppliedBy };
};

/** Keeps everything in memory. For tests and for trying the API without a database. */
export class MemoryStore implements EpochStore {
  private files = new Map<string, { file: EpochFile; tree: Uint8Array; suppliedBy: string }>();

  private key(chainId: number, rewards: Address, root: Hex) {
    return `${chainId}:${getAddress(rewards)}:${root.toLowerCase()}`;
  }

  private filesOf(chainId: number, rewards: Address) {
    const prefix = `${chainId}:${getAddress(rewards)}:`;
    return [...this.files.entries()]
      .filter(([k]) => k.startsWith(prefix))
      .map(([, f]) => f)
      .sort((a, b) => byRange(a.file, b.file));
  }

  async save(file: EpochFile, tree: Uint8Array, suppliedBy: string, replace = false) {
    const key = this.key(file.chainId, file.rewards, file.root);
    if (this.files.has(key) && !replace) return false;
    this.files.set(key, { file, tree, suppliedBy });
    return true;
  }

  async get(chainId: number, rewards: Address, root: Hex) {
    return this.files.get(this.key(chainId, rewards, root))?.file ?? null;
  }

  async tree(chainId: number, rewards: Address, root: Hex) {
    return this.files.get(this.key(chainId, rewards, root))?.tree ?? null;
  }

  async has(chainId: number, rewards: Address, root: Hex) {
    return this.files.has(this.key(chainId, rewards, root));
  }

  async knows(chainId: number, rewards: Address) {
    return this.filesOf(chainId, rewards).length > 0;
  }

  async remove(chainId: number, rewards: Address, root: Hex) {
    this.files.delete(this.key(chainId, rewards, root));
  }

  async list(chainId: number, rewards: Address) {
    return this.filesOf(chainId, rewards).map((f) => summaryOf(f.file, f.suppliedBy));
  }

  async holdingsOf(chainId: number, rewards: Address, account: Address) {
    const who = account.toLowerCase();
    return this.filesOf(chainId, rewards)
      .map((f) => ({
        summary: summaryOf(f.file, f.suppliedBy),
        allocations: f.file.allocations
          .filter((a) => a.account.toLowerCase() === who)
          .map((a) => ({ token: getAddress(a.token), amount: BigInt(a.amount) })),
      }))
      .filter((h) => h.allocations.length > 0);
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
-- What a listing reads, so that it never opens a whole file; the file's tree,
-- so that a proof is read and not worked out; and who supplied the file.
ALTER TABLE epochs ADD COLUMN IF NOT EXISTS summary jsonb;
ALTER TABLE epochs ADD COLUMN IF NOT EXISTS tree bytea;
ALTER TABLE epochs ADD COLUMN IF NOT EXISTS supplied_by text;
UPDATE epochs SET summary = file - 'allocations'::text WHERE summary IS NULL;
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

  async save(file: EpochFile, tree: Uint8Array, suppliedBy: string, replace = false) {
    const key = [file.chainId, file.rewards.toLowerCase(), file.root.toLowerCase()];
    const { allocations: _, ...summary } = file;
    const rest = [file.fromBlock, JSON.stringify(file), JSON.stringify(summary), Buffer.from(tree), suppliedBy];
    const client = await this.pool.connect();
    try {
      await client.query("BEGIN");
      const inserted = await client.query(
        `INSERT INTO epochs (chain_id, rewards, root, from_block, file, summary, tree, supplied_by)
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8) ON CONFLICT DO NOTHING`,
        [...key, ...rest],
      );
      let written = Boolean(inserted.rowCount);
      if (!written && replace) {
        // The same root always carries the same allocations: only the rest of the file can differ.
        await client.query(
          `UPDATE epochs SET from_block = $4, file = $5, summary = $6, tree = $7, supplied_by = $8
           WHERE chain_id = $1 AND rewards = $2 AND root = $3`,
          [...key, ...rest],
        );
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

  private where = "chain_id = $1 AND rewards = $2 AND root = $3";
  private key(chainId: number, rewards: Address, root: Hex) {
    return [chainId, rewards.toLowerCase(), root.toLowerCase()];
  }

  async get(chainId: number, rewards: Address, root: Hex) {
    const { rows } = await this.pool.query(`SELECT file FROM epochs WHERE ${this.where}`, this.key(chainId, rewards, root));
    return rows.length ? (rows[0].file as EpochFile) : null;
  }

  async tree(chainId: number, rewards: Address, root: Hex) {
    const { rows } = await this.pool.query(`SELECT tree FROM epochs WHERE ${this.where}`, this.key(chainId, rewards, root));
    const tree = rows[0]?.tree as Buffer | null | undefined;
    return tree ? new Uint8Array(tree.buffer, tree.byteOffset, tree.byteLength) : null;
  }

  /** Gives a file stored before trees were its tree, once it has been worked out. */
  async keepTree(chainId: number, rewards: Address, root: Hex, tree: Uint8Array) {
    await this.pool.query(`UPDATE epochs SET tree = $4 WHERE ${this.where} AND tree IS NULL`, [
      ...this.key(chainId, rewards, root),
      Buffer.from(tree),
    ]);
  }

  async has(chainId: number, rewards: Address, root: Hex) {
    const { rows } = await this.pool.query(`SELECT 1 FROM epochs WHERE ${this.where}`, this.key(chainId, rewards, root));
    return rows.length > 0;
  }

  async knows(chainId: number, rewards: Address) {
    const { rows } = await this.pool.query("SELECT 1 FROM epochs WHERE chain_id = $1 AND rewards = $2 LIMIT 1", [
      chainId,
      rewards.toLowerCase(),
    ]);
    return rows.length > 0;
  }

  async remove(chainId: number, rewards: Address, root: Hex) {
    // The file's allocations go with it (ON DELETE CASCADE).
    await this.pool.query(`DELETE FROM epochs WHERE ${this.where}`, this.key(chainId, rewards, root));
  }

  async list(chainId: number, rewards: Address) {
    // The summary alone: a listing must not cost as much as every file it lists.
    const { rows } = await this.pool.query(
      "SELECT summary, supplied_by FROM epochs WHERE chain_id = $1 AND rewards = $2 ORDER BY from_block, created_at",
      [chainId, rewards.toLowerCase()],
    );
    return rows.map((r) => ({ ...(r.summary as EpochSummary), ...(r.supplied_by ? { suppliedBy: r.supplied_by as string } : {}) }));
  }

  async holdingsOf(chainId: number, rewards: Address, account: Address) {
    // The account's own rows and each file's summary: never a whole file.
    const { rows } = await this.pool.query(
      `SELECT e.summary, e.supplied_by, a.token, a.amount::text AS amount
       FROM allocations a JOIN epochs e ON e.chain_id = a.chain_id AND e.rewards = a.rewards AND e.root = a.root
       WHERE a.chain_id = $1 AND a.rewards = $2 AND a.account = $3
       ORDER BY e.from_block, e.created_at, a.token`,
      [chainId, rewards.toLowerCase(), account.toLowerCase()],
    );
    const holdings = new Map<string, AccountHolding>();
    for (const r of rows) {
      const summary = { ...(r.summary as EpochSummary), ...(r.supplied_by ? { suppliedBy: r.supplied_by as string } : {}) };
      const holding = holdings.get(summary.root) ?? { summary, allocations: [] };
      holding.allocations.push({ token: getAddress(r.token as string), amount: BigInt(r.amount as string) });
      holdings.set(summary.root, holding);
    }
    return [...holdings.values()];
  }
}
