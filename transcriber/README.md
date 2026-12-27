# Transcriber

Speech to text over HTTP, for anything on the tailnet that has audio and wants words: whisper.cpp behind a small Deno server, on the Mac mini. The rlog hub uses it for recordings that arrive without a transcript (`TRANSCRIBE_URL` in `server/README.md`); nothing in it is specific to rlog.

## Using it

```
curl -H "Authorization: Bearer $TRANSCRIBE_TOKEN" --data-binary @note.m4a http://<mini>:8791/transcribe
{"text":"Remind me to pick up the parcel.","model":"large-v3-turbo","seconds":3.0}
```

- `POST /transcribe`: the body is the audio file itself, in any format ffmpeg reads, up to 300 MB. `text` is `""` when nobody spoke.
- `GET /health`: `{"ok":true,"model":"…"}`, no token needed.
- 401 without the token. 422 when the file can't be read as audio, so don't send it again. 500 for anything else, which is worth another try.
- One recording at a time; a second request waits its turn. Nothing is kept: the audio sits in a temporary directory for the length of the request.
- A short recording takes about 3 seconds on the M2. The first after a restart takes longer while the model loads.

## Running it

`./install.sh` installs it as a LaunchDaemon (`dev.rlog.transcriber`); the top of that file lists what it needs (whisper.cpp, ffmpeg, two model files) and the settings in `~/rlog-hub/transcriber.env`. By hand: `deno task serve` with the same variables set.

- `WHISPER_VAD_MODEL` is worth having. It is a speech detector that keeps silence and noise away from Whisper, which otherwise answers a quiet room with "Thank you."
- `WHISPER_LANGUAGE` defaults to `auto`.
- `HOST` is the addresses to listen on, comma-separated; keep it to localhost and the Tailscale address.
