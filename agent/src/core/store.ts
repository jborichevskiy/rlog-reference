// The playground's own storage: named JSON values, for apps that want to remember something
// without writing to the hub (a shopping list being tried out). One table in
// workspace/playground.sqlite, which the nightly backup already takes with the other databases there.
import { DatabaseSync } from "node:sqlite";
import { join } from "node:path";
import { WORKSPACE } from "./rlog.ts";

const db = new DatabaseSync(join(WORKSPACE, "playground.sqlite"));
db.exec("PRAGMA journal_mode = WAL; CREATE TABLE IF NOT EXISTS store (key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL)");

const KEY = /^[A-Za-z0-9._:-]{1,120}$/;
export const MAX_VALUE = 1_000_000;
export const validKey = (key: string) => KEY.test(key);

export function keys(prefix = ""): { key: string; bytes: number; updated_at: string }[] {
	return db.prepare("SELECT key, length(value) AS bytes, updated_at FROM store WHERE substr(key, 1, ?) = ? ORDER BY key").all(prefix.length, prefix) as any[];
}

/** The stored JSON text, or undefined. */
export function get(key: string): string | undefined {
	return (db.prepare("SELECT value FROM store WHERE key = ?").get(key) as { value: string } | undefined)?.value;
}

/** `json` must be valid JSON text; it is stored as given. */
export function set(key: string, json: string) {
	JSON.parse(json);
	db.prepare("INSERT INTO store(key, value, updated_at) VALUES(?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at")
		.run(key, json, new Date().toISOString());
}

export function remove(key: string) {
	db.prepare("DELETE FROM store WHERE key = ?").run(key);
}

export const close = () => db.close();
