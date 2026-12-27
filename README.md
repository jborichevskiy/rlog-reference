This is rlog.

Building on [past work](https://github.com/relational-os/rlog) with [Relational](https://relational.org), CJ's [burrito.place](https://github.com/cjpais?tab=repositories&q=burrito), recent work on [Parachute](https://parachute.computer) with [Aaron Gabriel](https://unforced.dev) & co, Throughline by August Linn, and more. Most of this is not my own original designs and ideas, but rather the remixed amalgamation of them which work well for my brain.

95% vibe coded, explore and reference with care. This is a cleaned up snapshot of my private, still messier repo. I will periodically update it; just don't want to worry about rogue files hitting Github at 3am. 

---

# rlog

A personal, offline-first capture log. A phone records voice notes, photos, typed notes and a GPS trail; everything syncs to one self-hosted server (the "hub"), and a Mac app, a web inbox and a chat agent read from it.

This is a source snapshot. Hostnames, accounts, bundle ids (`com.example.*`) and the owner's name have been replaced with placeholders, and planning notes are left out. No tokens or data are included; each piece reads its own from an `.env` file that you write yourself.

## The pieces

```
 iPhone app ──┐                      ┌── web inbox (served by the hub)
 Mac app ─────┼── push / pull ──▶ hub ├── agent (read-only mirror, answers questions)
 collector ───┘     (HTTP)           └── transcriber (speech to text for the hub)
```

| folder | what it is | stack |
|---|---|---|
| `server/` | The hub: the API, the web inbox, and the master copy of all data. Records in SQLite, media as files named by hash. Also exports notes as blog posts. | Deno, Hono |
| `ios/` | The iPhone app, the Mac app, a share extension, widgets, and a small "playground" app. One XcodeGen project (`project.yml`). `Kit/` is the code both apps share: local database, sync, agent client, design. | Swift, SwiftUI, GRDB |
| `agent/` | A chat agent. It copies the hub's data into its own SQLite database with a read-only token and answers questions about it, citing entries. Also serves the playground site that its builder mode edits. | Node, TypeScript |
| `collector/` | Sends browsing history to the hub (`history.ts`), and a browser extension that sends the text of pages read, with a blocklist of what is never read. | Deno, browser extension |
| `transcriber/` | Speech to text over HTTP (whisper.cpp behind a small server). The hub calls it for recordings that arrive without a transcript. | Deno |

`server/README.md`, `agent/README.md` and `transcriber/README.md` cover running and deploying each one.

## How sync works

- Each device keeps a full local database and works offline. Edits are saved locally first and pushed when the hub is reachable.
- The hub keeps every write to a capture as a revision (its full state after the write). A push names the revision it started from, and the hub merges field by field: if only one side changed a field, that value wins; if both did, the pushing device's value wins and the field is recorded as a conflict.
- Devices pull from a change feed (`GET /api/changes?since=`), ordered by one counter. Deletes are tombstones that travel through the same feed.
- Media files are uploaded separately and stored once under their SHA-256.
- GPS points and browsing visits sit beside captures and do not go through revisions.

The code is in `server/app.ts` and `server/revisions.ts` on the hub, and `ios/Kit/Sync/` in the apps. `server/sync.test.ts` and `ios/rlogTests/SyncTests.swift` show the behaviour case by case.

## Access

Everything under `/api/*` and `/media/*` needs a bearer token or the inbox cookie. The hub has a read-write token (the apps) and a read-only one (the agent). The agent and the transcriber each have their own token. The services are meant to listen only on localhost and a private network address.

## Running it locally

```
cd server && CAPTURE_TOKEN=dev deno task dev     # the hub on http://localhost:8787, data in server/.data
cd server && deno task test                      # hub tests
cd agent && npm install && npm test              # agent tests, against a mock hub and model
cd ios && ./test.sh                              # app tests (needs Xcode and XcodeGen)
```
