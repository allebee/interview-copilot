#!/bin/bash
# One-time setup: Python env + model download (~3.5 GB into ~/.cache/huggingface), then build the app.
#   ./setup.sh            Russian / English / other Whisper languages
#   ./setup.sh --kazakh   also download the Kazakh / mixed kk-ru wav2vec2 model
set -euo pipefail
cd "$(dirname "$0")"
command -v uv >/dev/null || { echo "uv not found: brew install uv"; exit 1; }
command -v swiftc >/dev/null || { echo "swiftc not found: xcode-select --install"; exit 1; }
[ "$(uname -m)" = arm64 ] || { echo "Apple Silicon (M1+) is required: the STT models run on MLX"; exit 1; }
KAZAKH=0; [ "${1:-}" = "--kazakh" ] && KAZAKH=1
uv venv -q --python 3.11 .venv
uv pip install -q --python .venv/bin/python torch numpy scipy onnxruntime huggingface_hub soundfile mlx-whisper parakeet-mlx
KAZAKH=$KAZAKH .venv/bin/python -c "
import os
from huggingface_hub import hf_hub_download as d, snapshot_download
for r in ['mlx-community/whisper-large-v3-turbo','mlx-community/parakeet-tdt-0.6b-v3']: snapshot_download(r)
if os.environ['KAZAKH'] == '1':
    R='alibiserikbay/kazakh-russian-mixed-stt'
    for f in ['asr/rukk/model.pt','asr/rukk/tokens.lst','vad/vad.onnx']: d(R,f)
print('models ready')"
mkdir -p models
[ -f models/silero_vad_v5.onnx ] || curl -sSfL -o models/silero_vad_v5.onnx \
  https://raw.githubusercontent.com/snakers4/silero-vad/v5.1.2/src/silero_vad/data/silero_vad.onnx
./build.sh
