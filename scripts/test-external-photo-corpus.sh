#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIRECTORY="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE_DIRECTORY="${1:-}"
OUTPUT_DIRECTORY="${2:-$PROJECT_DIRECTORY/output/external-camera-$(date +%Y%m%d-%H%M%S)}"
if [[ "$SOURCE_DIRECTORY" != /* || ! -d "$SOURCE_DIRECTORY" || "$OUTPUT_DIRECTORY" != /* ]]; then
  echo '사용법: bash scripts/test-external-photo-corpus.sh [연결된 원본 폴더 절대경로] [새 보고서 폴더 절대경로]' >&2
  exit 2
fi
if [[ -e "$OUTPUT_DIRECTORY" ]]; then
  echo '기존 결과를 보존하도록 새 보고서 폴더를 지정해 주세요.' >&2
  exit 2
fi
python3 - "$SOURCE_DIRECTORY" "$OUTPUT_DIRECTORY" <<'PY'
import pathlib, sys
source, output = (pathlib.Path(p).resolve() for p in sys.argv[1:])
if output == source or source in output.parents or output in source.parents:
    sys.exit('원본 폴더와 분리된 보고서 폴더를 지정해 주세요.')
PY
mkdir -p "$OUTPUT_DIRECTORY"
cd "$PROJECT_DIRECTORY"
export CLANG_MODULE_CACHE_PATH="$PROJECT_DIRECTORY/.build/clang/ModuleCache"
export IMAGEVIEWER_EXTERNAL_SOURCE="$SOURCE_DIRECTORY"
export IMAGEVIEWER_EXTERNAL_OUTPUT="$OUTPUT_DIRECTORY"
IMAGEVIEWER_EXTERNAL_CORPUS=1 swift test --disable-sandbox -c release \
  --filter ExternalLargePhotoCorpusTests > "$OUTPUT_DIRECTORY/corpus.log" 2>&1
python3 scripts/run-external-native-host.py --configuration release \
  --source "$SOURCE_DIRECTORY" --output "$OUTPUT_DIRECTORY"
echo "$OUTPUT_DIRECTORY/corpus-report.json"
echo "$OUTPUT_DIRECTORY/native/native-report.json"
