#!/bin/zsh
# Downloads a speech model into ~/Library/Application Support/Testarossa/models/.
#   ./get-model.sh            Parakeet TDT 0.6b v3 (416 MB): the fast one
#   ./get-model.sh whisper    Whisper large-v3-turbo (574 MB): slower, detects the language itself
#   ./get-model.sh both
set -e
DIR="$HOME/Library/Application Support/Testarossa/models"
mkdir -p "$DIR"

fetch() {
  local file="$1" url="$2"
  if [[ -f "$DIR/$file" ]]; then
    echo "already there: $file"
  else
    echo "downloading $file"
    curl -L --fail --progress-bar -o "$DIR/$file.part" "$url"
    mv "$DIR/$file.part" "$DIR/$file"
  fi
}

parakeet() { fetch ggml-parakeet-tdt-0.6b-v3-q4_k.bin https://huggingface.co/ggml-org/parakeet-GGUF/resolve/main/ggml-parakeet-tdt-0.6b-v3-q4_k.bin }
whisper()  { fetch ggml-large-v3-turbo-q5_0.bin https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin }

case "${1:-parakeet}" in
  parakeet) parakeet ;;
  whisper)  whisper ;;
  both)     parakeet; whisper ;;
  *) echo "usage: ./get-model.sh [parakeet|whisper|both]" >&2; exit 1 ;;
esac
echo "models are in $DIR"
