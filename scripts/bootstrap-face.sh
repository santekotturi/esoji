#!/bin/bash
# Generate the local iOS model without writing over a developer's existing package.
set -euo pipefail
cd "$(dirname "$0")/.."
out=iPhone/Esoji/FaceModel/FaceNet.mlpackage
if [[ -e "$out" ]]; then
  [[ -s "$out/Manifest.json" && -s "$out/Data/com.apple.CoreML/model.mlmodel" && -s "$out/Data/com.apple.CoreML/weights/weight.bin" ]] ||
    { echo "Incomplete $out. Move it aside and retry." >&2; exit 1; }
  echo "Using existing $out"
  exit 0
fi
mkdir -p build/face
tmp=$(mktemp -d build/face/convert.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 uv run --no-project --python 3.12 \
  --with torch==2.5.1 --with coremltools==8.3.0 --with numpy==1.26.4 --with scikit-learn==1.5.2 \
  python -I scripts/convert-face-model.py build/face --bits 6 --out "$tmp/FaceNet.mlpackage"
mv "$tmp/FaceNet.mlpackage" "$out"
echo "Prepared $out"
