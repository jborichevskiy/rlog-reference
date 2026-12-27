// Storage interface. The app only talks to these two small surfaces, so the backing
// store can change: today it's a SQLite file + disk (storage.local.ts).

export type SqlValue = string | number | null;
export type Row = Record<string, unknown>;

export interface Stmt {
  sql: string;
  args?: SqlValue[];
}

export interface Db {
  query(sql: string, args?: SqlValue[]): Promise<Row[]>;
  /** Runs statements in order, atomically where the backend supports it. */
  batch(stmts: Stmt[]): Promise<void>;
}

export interface Blobs {
  put(key: string, body: Uint8Array<ArrayBuffer>): Promise<void>;
  /** null if the key doesn't exist. */
  get(key: string): Promise<Uint8Array<ArrayBuffer> | null>;
  delete(key: string): Promise<void>;
}

export interface Storage {
  db: Db;
  blobs: Blobs;
}
