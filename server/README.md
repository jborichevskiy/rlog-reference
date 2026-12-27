# rlog server (the hub)

The rlog API and web inbox: a Hono app on Deno with SQLite for records and plain files for media. It runs on the Mac mini as the hub, which keeps the master copy. Devices push their edits and pull everyone else's from its change feed; the agent reads from it.

## Run locally

```
CAPTURE_TOKEN=dev deno task dev                      # http://localhost:8787, data in server/.data
BASE=http://localhost:8787 TOKEN=dev ./smoke.sh      # acceptance test; cleans up after itself
deno task test                                       # sync v2: merge, tombstones, change feed, media by hash
deno task check
./test-notes.sh                                      # Swift + disposable loopback hub on macOS
```

## Notes as blog posts

`deno task post "<note title or id>"` writes a note into a checkout of the Hugo blog (`BLOG_REPO`, default `~/Code/blog`) as `content/posts/<slug>.md` with its photos in `static/<slug>/`. `--dry` prints it instead; `--repo <path>` picks another checkout. The code is in `blog.ts`; schema 10 adds the `posts` table and `/api/health` reports `"posts":1`.

- **Front matter.** `title` is the note's title and `date` is the day of the export. A `---` block at the top of the note passes through as written (`subtitle`, `tags`, …) and can set `title`, `date` and `slug`.
- **Address.** The slug comes from the title on the first export and then stays, whatever the note is renamed to. `slug:` in the note moves it. Two notes can't share one.
- **Body.** `![caption](attachment:<id>)` becomes a `figure` shortcode on its own line (no caption for the default "Photo"). A width after the caption, `![caption|400](attachment:<id>)`, shows it that many pixels wide (the figure's `style`, or a video's `width` and `height`) and in the middle of the page (`position="center"`), unless `|400|left`; the apps write `|400` themselves for a picture or video taller than it is wide, such as a phone screenshot. `[[links]]` become plain words. Everything else, including shortcodes typed into the note, is left alone.
- **Photos** go as they are, metadata included. `![caption](attachment:<id> "no location")` removes where that one was taken (EXIF GPS, XMP, and the extra images an iPhone appends) and keeps the rest. HEIC uses its JPEG preview, which has no metadata.
- **GIFs** go as they are too, as `<slug>/<id>.gif`, and stay animated: the blog's `figure` shortcode serves a GIF as its own file, without Cloudflare's image transform. "no location" takes out a GIF's comments and XMP. A photo, GIF or video over 25 MB is a problem and isn't published, since Cloudflare Pages takes no larger file.
- **Videos.** An MP4 or WebM put in a note (on the Mac: dropped, pasted as a file, or picked) is a note photo with a video type, kept as the file it is. It becomes a `video` shortcode, which plays it like a GIF: at once, muted, looping. For an MP4 the app sends its first frame as the attachment's preview; that goes along as `<slug>/<id>.jpg`, the `poster`, and its size gives the shortcode's `width` and `height`. A WebM has neither, since the system can't read one. "no location" on an MP4 renames the `udta` and `meta` boxes in its `moov` to `free`, which drops its tags (place, title, encoder) and moves nothing; a WebM marked that way isn't published. A QuickTime `.mov` isn't taken: convert it first.
- **Hand edits.** Each exported file carries an `rlog: <note id> <hash>` line. An export refuses to replace a post that has no such line or whose hash no longer matches, unless `--force`, and never replaces another note's post.

### Preview on the hub

With `BLOG_REPO` (a checkout of the blog on the hub's machine) and `BLOG_PREVIEW_URL` in `hub.env`, `POST /api/notes/:id/preview` writes the note's post into that checkout, uncommitted, and returns `{ url, problems, written, removed, running }`. The hub itself runs `hugo serve` there (`preview.ts`) and restarts it if it stops, so the page rebuilds and reloads itself; its output is in `hub.log`. For that `deploy/install.sh` lets the hub run one program, the Hugo the blog's justfile pins, so run it again after setting `BLOG_REPO` or changing the pinned version. Once a note's post is in the checkout it follows the note: every synced edit and every photo that arrives writes it again. `?force=1` replaces a post file edited by hand in the checkout; `running` is false when nothing answers at the preview address.

### Publishing

With `BLOG_GITHUB_REPO` (`owner/name`) and `BLOG_TOKEN_FILE` (a file holding `GITHUB_TOKEN=…`, read on every use) in `hub.env`, `POST /api/notes/:id/publish` opens a pull request on the blog with the post and its photos, and `GET /api/notes/:id/post` reports `{ slug, pr, build, preview }`. The code is in `publish.ts` and goes through GitHub's API, so the hub runs no git.

- The token is a fine-grained one for the blog's repository alone: Contents and Pull requests read and write.
- A post lives on the branch `rlog/<slug>` (not `post/…`: the blog has a branch named `post`, and git can't hold both) as one commit on top of the main branch. Publishing again replaces that commit and keeps the pull request; once it's merged, the next publish opens a new one. Nothing merges or pushes to the main branch.
- The post's date is the day it was first published, unless the note sets `date:`.
- A note with a problem (a photo whose file hasn't arrived) isn't published. A post edited by hand on the main branch is refused unless `?force=1`.
- `build` and `preview` come from the comment Cloudflare Pages keeps on the pull request.

## Notebook sync

Deploy the hub first. Check for `"notes":1` on `GET /api/health`. Schema 8 adds nullable `title` and `daily_date`, a unique daily index and a receipt table. The ordinary capture feed and legacy change feed exclude notes. Updated clients request `GET /api/changes?notes=1&since=…` with a separate cursor so upgrades can pick up earlier notes.

Write `kind: "note"` through `POST /api/notes` using the capture payload. An old hub returns 404 and the device keeps its dirty row. The hub commits the revision, any recovery copy and the retry receipt together. Only adopt a reply with `note_received: true`. A conflicting body gets its own undated note. If the original was deleted, the device saves the returned recovery before removing its local original. A new edit while the request is in flight stays dirty.

Daily IDs use the first 16 bytes of SHA-256 of UTF-8 `rlog.daily.v1/YYYY-MM-DD`, with UUID version 8 and RFC variant bits. Use the local Gregorian calendar date at opening. Opening alone writes nothing.

## The hub on the Mac mini

Code runs from the repo checkout (`~/code/rlog`). Everything else lives outside it, in `~/rlog-hub/`:

- `hub.env`: `CAPTURE_TOKEN`, optional `CAPTURE_READ_TOKEN` (GET only), `PORT` (8788), `DATA_DIR`, `HOST`. Keep it `chmod 600`.
  - `HOST` is the addresses to listen on, comma-separated: `127.0.0.1,<the mini's Tailscale IP>`, so the hub answers on Tailscale and to the agent beside it, and not on the local network. Unset, it listens on every interface. An address that isn't up yet is retried every 30 s.
- `data/`: `capture.db` and `blobs/sha256/{ab}/{sha256}` (media named by hash).
- `logs/hub.log`.

Install it as a LaunchDaemon (`dev.rlog.hub`), which starts at boot with no login needed and runs as you:

```
./server/deploy/install.sh                           # asks for sudo once
```

- Deploy: `git pull`, then `sudo launchctl kickstart -k system/dev.rlog.hub`.
- Stop: `sudo launchctl bootout system/dev.rlog.hub`.
- Reach it from the phone over Tailscale: `http://<mini>.<tailnet>.ts.net:8788`.

## Backups

Every night at 03:30 the mini runs `server/deploy/backup.sh` (LaunchDaemon `dev.rlog.backup`). It uses [restic](https://restic.net) to encrypt on the mini and upload to a Cloudflare R2 bucket, sending only what changed. It keeps 7 daily, 4 weekly and 12 monthly snapshots.

What it backs up: consistent copies of `capture.db`, the agent's `pi.sqlite` and the workspace's `*.sqlite` (taken with `sqlite3 .backup`), `data/blobs/`, the agent workspace, `hub.env` and `agent/.env`.

- Last result: `~/rlog-hub/backup-status.json` (`ok`, `time`, and the snapshot id or the step that failed). Log: `~/rlog-hub/logs/backup.log`.
- Run it now: `./server/deploy/backup.sh`, or `sudo launchctl kickstart system/dev.rlog.backup` to go through the daemon.
- **The restic password and the R2 keys must also be in your password manager.** Without the password the backup can't be read.

Set up once on the mini:

```
# ~/rlog-hub/backup.env (chmod 600):
#   RESTIC_REPOSITORY=s3:https://<account-id>.r2.cloudflarestorage.com/<bucket>
#   RESTIC_PASSWORD=...
#   AWS_ACCESS_KEY_ID=...          R2 API token limited to the bucket, Object Read & Write
#   AWS_SECRET_ACCESS_KEY=...
brew install restic
set -a; source ~/rlog-hub/backup.env; set +a
restic init
./server/deploy/backup.sh                            # first backup
sudo install -m 644 -o root -g wheel server/deploy/dev.rlog.backup.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/dev.rlog.backup.plist
```

Restore, on any machine with restic and `backup.env`:

```
set -a; source backup.env; set +a
restic snapshots
restic restore latest:/Users/hubuser/rlog-hub --target restored
mv restored/backup-staging/capture.db restored/data/
DATA_DIR=$PWD/restored/data CAPTURE_TOKEN=dev deno task dev      # a hub on the restored data
restic restore latest:/Users/hubuser/code/rlog/agent --target restored/agent
```

The agent's `pi.sqlite` and workspace databases are in `restored/backup-staging/`; `hub.env` is in `restored/`, and `.env` and the other workspace files in `restored/agent/`.

## Files

- `app.ts`: routes, auth, schema migrations, the one-time backfill. `revisions.ts`: the field-by-field merge. `inbox.html.ts`: the server-rendered inbox.
- `storage.ts`: the `Db` + `Blobs` interface. `storage.local.ts`: SQLite file + disk.
- `dev.ts`: the entry point, for the hub and for local dev.
- `smoke.sh`, `sync.test.ts`, `deploy/install.sh`, `deploy/backup.sh` + `deploy/dev.rlog.backup.plist`.

The API itself is documented in `CONTEXT.md` at the repo root.
