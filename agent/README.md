# rlog-pi

Lives in `agent/` of the rlog monorepo; run the commands below from this directory.

Chat with your rlog feed, built on durable pi conversations. A server copies rlog from the hub into a local SQLite DB (it never writes back) and runs the agent. A small terminal client talks to it from any machine.

```
Mac mini                                  laptop / anywhere
┌──────────────────────────────┐          ┌───────────────┐
│ src/server.ts (launchd)      │◀─HTTP───▶│ src/cli.ts    │
│  pi harness · data/*.sqlite  │  + SSE   └───────────────┘
│  sync every 5 min ───────────┼──▶ rlog hub, localhost:8788 (read-only)
└──────────────────────────────┘
```

pi-durable needs one process to own its storage, so the agent only runs in the server. Clients just stream events, and several can watch one conversation at once.

## Run locally

```
cp .env.example .env    # OPENROUTER_API_KEY, RLOG_TOKEN
npm install
npm run check && npm test  # temporary databases, mock hub and model
npm run server          # terminal 1
npm run chat            # terminal 2
```

## Deploy to the Mac mini

On the mini (Node 24+, e.g. `brew install node`):

```
git clone <rlog repo> ~/code/rlog && cd ~/code/rlog/agent
cp .env.example .env    # fill in the server section, including PI_SERVER_TOKEN
./deploy/install.sh     # installs and starts the LaunchDaemon dev.rlog-pi.server (asks for sudo)
```

- It starts at boot, with no login needed, runs as your user, and restarts if it crashes. Reinstalling also removes the per-login agent that earlier versions set up.
- Logs: `tail -f ~/code/rlog/agent/logs/server.log`.
- Update: `./deploy/update.sh` (git pull, npm ci, restart). Restarts are safe: unfinished work resumes from its last checkpoint.
- Stop: `sudo launchctl bootout system/dev.rlog-pi.server`.

**Move your existing conversations and playground** (stop both servers first, so the SQLite files are consistent):

```
rsync -a data workspace mini:~/code/rlog/agent/
```

**Connect from your laptop.** Tailscale is the easy way to reach the mini. The client needs only Node 24 and `src/cli.ts`:

```
PI_SERVER_URL=http://<mini>.<tailnet>.ts.net:8787 PI_SERVER_TOKEN=... npm run chat
```

The client remembers your current conversation per server in `~/.config/rlog-pi/client.json`.

**The iPhone and Mac apps** use the same URL and token. To build them with these as defaults, put `PI_SERVER_TOKEN` (and `PI_SERVER_URL` if the agent isn't on the hub's host at port 8787) in `agent/.env` on the machine that builds the apps, then run `ios/scripts/gen-local-config.sh`. Otherwise type them into the app's Settings. A value saved in Settings wins over the built-in one; clear the field and save to go back to it.

**HTTP 401 `{"error":"unauthorized"}`** means the token the client sent isn't the server's `PI_SERVER_TOKEN`. Check from the laptop with `curl -H "Authorization: Bearer $TOKEN" http://<mini>:8787/api/convos`. A token copied from a wrapped terminal line can pick up a line break; the apps strip whitespace from pasted tokens, but other clients don't.

## Using it

Three modes, per conversation:

- **search** (default) answers from notes, captures, tracks, transcripts and photo captions. It can use read-only `sql`, `rlog_search` and `rlog_read`, and `rlog_visits` for browsing history, which it reads live from the hub. Set `PI_THINKING` to control reasoning (default `low`).
- **workshop** (opt-in): search, plus `sql` on a playground DB the agent owns (`workspace/play.sqlite`, with the mirror attached read-only as `rlog.*`), `rlog_sweep` and `rlog_day`. It had file and shell tools until 2026-12-19; no mode has them now, since every conversation reads text that came from outside.

- **build** (the playground): a conversation that edits a small website, `workspace/playground/`, which the playground iPhone app (`ios/playground/`) shows full screen. Its limits are the point:
  - The builder has only `site_list`, `site_read`, `site_write`, `site_edit`, `site_delete` (paths held inside the site folder) and `data_get`. No shell, no search tools, no network.
  - It has no tool that reads your text. `data_get` shows what a data route returns with every word replaced by its size (`<text 212 chars, 3 lines>`). Text reaches it only in what you show it: a picture of the page, or the element you point at.
  - The page reaches your data only through `/data/…` on its own origin (`src/core/data.ts`): a short list of hub reads, plus create, edit and archive. Everything else is refused, deletes and publishing included. Writes are marked device `playground` in the hub's revisions.
  - `src/play.ts` serves the site on localhost with its own token and a policy that keeps the page to its own origin: nothing loads from or is sent to another host, and inline scripts don't run.
  - **Three takes** (`POST /api/site/takes {text}`): three builders answer one request at once, each with a different angle and each in its own copy of the whole site (`workspace/playground.takes/a|b|c`). The app shows a copy by setting the cookie `take`; `…/takes/keep {take}` makes one the site in a single commit, `…/takes/drop` discards them. Messages to a playground conversation are refused while takes are open.
  - A message can begin with a `[Pointing at …]` note from the app: what was under the user's finger when he held it on the page and spoke. The element's text is in it, so this is the one place page text reaches the builder (his call, 2026-12-19).
  - **Seeing the page.** When `PI_BUILD_MODEL` reads images (`anthropic/claude-opus-5.5` on the mini, through `PI_BUILD_PROVIDERS=amazon-bedrock`), the app sends a picture of the page with each message unless that is switched off in the chat, along with any errors the page has thrown. So the builder is no longer blind to what is on screen; it still has no tool that reads the log.
  - **Its own storage.** `/store/<key>` on the site's origin holds named JSON values in `workspace/playground.sqlite`, for apps that shouldn't write to the hub.
  - **The phone.** Pages call `window.native.call(name, args)` for the verbs in `ios/playground/Native.swift` (haptics, speech, dictation, clipboard, share, notifications, steps, motion). The builder is told the list in `src/core/build.ts`; a new verb is a change to both.
  - **The chat is a page too.** The conversation in the app is `chat/` in the site, shown in a web view of its own, so the builder can change it. Only that web view has `window.chat.call` (send, stop, restore, takes; `ios/playground/ChatPage.swift`), and a send goes through only after a touch in the sheet. `POST /api/site/chat/reset` puts the page back as it shipped (`src/core/seed/`); the app offers that when the page stops answering, and in its own panel behind a shake. `PI_BUILD_DAILY` (150) caps builder turns a day.
  - A write is refused, with the reason, when a script or JSON file doesn't parse or a page has inline script.
  - Each finished turn is a commit in `workspace/playground.git` (never pushed; the nightly backup takes it). `GET /api/site/revisions` lists them and `POST /api/site/restore {rev}` brings one back as a new commit.

Both modes use the hub's note-aware `/api/changes?notes=1` feed. The first sync rebuilds the local index from live entries. Later syncs apply edits and deletions using a separate sequence cursor. The server refreshes before each question and every `SYNC_MINUTES` (default 5, zero disables the timer). If the hub is unavailable, Ask uses the last successful sync. Unsynced device edits stay local. Use `/sync` to force a refresh.

The mirror stores notes as `captures.kind='note'`, with Markdown in `text`, optional `title` and a local calendar day in `daily_date` for daily notes. Apps pass `time_zone` when asking. Other clients default to the conversation's last zone or the server zone. Entry IDs in citations open the linked note or capture.

**Privacy.** Both modes send recent entries to OpenRouter with questions. By default this includes seven days of newly created captures and recently edited notes, up to 200,000 characters. Set `PI_LOG_DAYS` and `PI_LOG_CHARS` to adjust this. Zero characters disables automatic inclusion. Tools can still retrieve older or omitted entries. Browsing history is never included automatically: the `rlog_visits` tool reads it from the hub when a question calls for it, and the titles and links it returns for that query are then sent like any other tool result. Requests specify zero retention and deny data collection. Local pi-durable history in `data/pi.sqlite` can retain previously used content after a source changes or is deleted. Keep this database together with the conversation metadata in `data/rlog.sqlite` when backing up.

Conversations are named after their first question unless given a title, and record when they were last asked something. `GET /api/convos/:id/turns` returns one folded into turns (question, steps, answer, state); the apps' past asks use it.

Commands: `/new [--workshop] [title]`, `/workshop` (toggle the current conversation), `/list`, `/switch <n>`, `/tables`, `/sync`, `/compact`, `/quit`. Ctrl-C mid-answer aborts.

The chat model is `z-ai/glm-5.3` via OpenRouter; sweeps use `deepseek/deepseek-v4.1-flash`. The agent captions nothing: photo captions come only from the Mac's local model, through the hub. No photo is sent to OpenRouter: the chat model reads text only, so the agent knows a photo by its caption. Override them with `PI_MODEL` / `PI_CHEAP_MODEL`. Both are held to OpenRouter endpoints with zero data retention that don't train on prompts. The chat model also prefers the endpoints in `PI_PROVIDERS` (default `fireworks/spot,nebius,parasail`, the fast ones when measured), falling back to any other that meets the privacy rules.

## Layout

- `src/server.ts`: the HTTP API, SSE events and background sync. `src/cli.ts`: the terminal client, with no dependencies.
- `src/core/agent.ts`: opens the harness and handles conversations and modes. It also turns pi-durable's conversation view into the events clients read (`eventRelay`), since pi-durable 1.5 dropped its own event stream. `src/core/extension.ts`: the Search and Workshop tools. `src/core/rlog.ts`: the read-only rlog client and mirror.
- `data/`: `rlog.sqlite` (the mirror, regenerable), `pi.sqlite` (conversations), `media/` (cached photos). `workspace/`: the workshop agent's cwd and `play.sqlite`. `logs/`: server logs. All of these are gitignored.
- `deploy/`: `install.sh` and `update.sh` for launchd.

