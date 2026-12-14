#!/bin/bash
# Immich ML health check for Uptime Kuma (Push monitor). Runs in CT 115 as user immich
# via immich-ml-check.timer (every 2 h). /ping is NOT enough: during the 2026-12-07..14 outage
# /ping was fine while every /predict returned 500 (GPU /dev/kfd EPERM).
# Config: /etc/immich-ml-check.env  ->  KUMA_PUSH_URL=http://192.168.178.245:3001/api/push/<token>
set -u
ML=${ML_URL:-http://localhost:3003}
MODEL=${CLIP_MODEL:-ViT-B-16-SigLIP-384__webli}

push() {  # status msg ping_ms
  echo "$1: $2"
  [ -n "${KUMA_PUSH_URL:-}" ] || { echo "KUMA_PUSH_URL not set, not pushing"; return 0; }
  curl -fsS -m 10 -o /dev/null -G "$KUMA_PUSH_URL" \
    --data-urlencode "status=$1" --data-urlencode "msg=$2" --data-urlencode "ping=${3:-}" </dev/null \
    || echo "push to Kuma failed"
}

# 1) GPU compute device usable? (stale kfd major in the CT config => EPERM)
if ! python3 -c "open('/dev/kfd','rb')" 2>/tmp/immich-ml-check.err; then
  push down "GPU /dev/kfd not openable: $(tail -1 /tmp/immich-ml-check.err | cut -c1-150)"; exit 1
fi

# 2) Real inference through the ML server (loads the model on the GPU if idle-unloaded)
out=$(curl -sS -m 300 -w '\n%{http_code} %{time_total}' \
  -F "entries={\"clip\":{\"textual\":{\"modelName\":\"$MODEL\"}}}" -F "text=a photo of a dog" \
  "$ML/predict" </dev/null 2>&1)
read -r code secs <<<"$(tail -1 <<<"$out")"
body=$(sed '$d' <<<"$out")
ms=$(awk -v s="${secs:-0}" 'BEGIN{printf "%d", s*1000}')
if [ "$code" != "200" ]; then
  push down "ML /predict HTTP ${code:-none}: $(tr -d '\n' <<<"$body" | cut -c1-150)" "$ms"; exit 1
fi
n=$(python3 -c 'import json,sys; v=json.loads(sys.stdin.read())["clip"]; v=json.loads(v) if isinstance(v,str) else v; print(len(v))' <<<"$body" 2>/dev/null)
if [ "$n" != "768" ]; then
  push down "ML /predict returned unexpected embedding (len=${n:-?})" "$ms"; exit 1
fi
push up "OK: kfd + CLIP text embedding ($n dims) in ${ms} ms" "$ms"
