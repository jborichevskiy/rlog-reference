#!/usr/bin/env bash
# Give Ollama the vision model the Mac app captions library photos with, from a GGUF
# already on disk (LM Studio's download). Ollama copies it into ~/.ollama, so the model
# takes its size again there.
#   ./scripts/ollama-import.sh                         Inkling 2 Mini from LM Studio, as "inkling-2-mini"
#   ./scripts/ollama-import.sh NAME MODEL.gguf MMPROJ.gguf
set -euo pipefail
dir="$HOME/.lmstudio/models/lmstudio-community/Inkling-2-Mini-GGUF"
name="${1:-inkling-2-mini}"
model="${2:-$dir/Inkling-2-Mini-Q4_K_M.gguf}"
mmproj="${3:-$dir/mmproj-Inkling-2-Mini-BF16.gguf}"

ollama="$(command -v ollama || true)"
[ -n "$ollama" ] || ollama=/Applications/Ollama.app/Contents/Resources/ollama
[ -x "$ollama" ] || { echo "Ollama isn't installed (https://ollama.com/download)" >&2; exit 1; }
for f in "$model" "$mmproj"; do [ -f "$f" ] || { echo "No file at $f" >&2; exit 1; }; done

if ! curl -sf -m 3 http://localhost:11434/api/version >/dev/null; then
  open -g -a Ollama
  for _ in $(seq 30); do curl -sf -m 2 http://localhost:11434/api/version >/dev/null && break; sleep 1; done
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# The second FROM is the vision projector; without it the model can't see images.
printf 'FROM %s\nFROM %s\n' "$model" "$mmproj" > "$tmp/Modelfile"
"$ollama" create "$name" -f "$tmp/Modelfile"
"$ollama" show "$name"
