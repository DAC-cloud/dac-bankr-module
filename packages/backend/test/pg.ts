import pg from "pg";
import { PostgresStore } from "../src/store.ts";

/**
 * A PostgresStore in a schema of its own. Test files run side by side against
 * one database, and a run must not find what an earlier one left behind.
 */
export async function isolatedStore(url: string, schema: string) {
  const admin = new pg.Client({ connectionString: url });
  await admin.connect();
  await admin.query(`DROP SCHEMA IF EXISTS ${schema} CASCADE`);
  await admin.query(`CREATE SCHEMA ${schema}`);

  const scoped = new URL(url);
  scoped.searchParams.set("options", `-c search_path=${schema}`);
  const store = await PostgresStore.connect(scoped.toString());

  return {
    store,
    /** Empties the store between tests. */
    reset: async () => {
      await admin.query(`TRUNCATE ${schema}.epochs CASCADE`);
    },
    close: async () => {
      await store.close();
      await admin.query(`DROP SCHEMA ${schema} CASCADE`);
      await admin.end();
    },
  };
}
