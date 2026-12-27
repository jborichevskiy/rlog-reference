// Local adapter: SQLite file + blobs on disk. Used for dev now, and the starting
// point for the Mac mini (swap the blob half for MinIO/Garage if wanted).
// Deno: needs --allow-read --allow-write on dataDir.
import { DatabaseSync } from "node:sqlite";
import { dirname, join } from "node:path";
import { mkdir, readFile, rm, writeFile } from "node:fs/promises";
import type { Storage } from "./storage.ts";

export async function localStorage(dataDir: string): Promise<Storage> {
  await mkdir(join(dataDir, "blobs"), { recursive: true });
  const sql = new DatabaseSync(join(dataDir, "capture.db"));
  sql.exec("PRAGMA journal_mode = WAL");

  // Keys are generated server-side, but never let one escape the blob dir.
  const blobPath = (key: string) => {
    if (key.includes("..")) throw new Error(`bad blob key: ${key}`);
    return join(dataDir, "blobs", key);
  };

  return {
    db: {
      query(q, args = []) {
        return Promise.resolve(sql.prepare(q).all(...args) as Record<string, unknown>[]);
      },
      batch(stmts) {
        sql.exec("BEGIN");
        try {
          for (const s of stmts) sql.prepare(s.sql).run(...(s.args ?? []));
          sql.exec("COMMIT");
        } catch (e) {
          sql.exec("ROLLBACK");
          throw e;
        }
        return Promise.resolve();
      },
    },
    blobs: {
      async put(key, body) {
        const p = blobPath(key);
        await mkdir(dirname(p), { recursive: true });
        await writeFile(p, body);
      },
      async get(key) {
        try {
          return new Uint8Array(await readFile(blobPath(key)));
        } catch (e) {
          if ((e as NodeJS.ErrnoException).code === "ENOENT") return null;
          throw e;
        }
      },
      async delete(key) {
        await rm(blobPath(key), { force: true });
      },
    },
  };
}
