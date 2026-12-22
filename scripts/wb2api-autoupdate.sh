#!/usr/bin/env bash
# wb2api Unikraft 自动更新脚本（在 GitHub Actions ubuntu-latest 里跑）
# 前置：unikraft CLI 已登录；仓库已 checkout；工作目录含 scripts/wb2api_gen_oci.py
set -euo pipefail

PROFILE="${PROFILE:-junleb}"
INSTANCE="${INSTANCE:-wb2api}"
REPO="${REPO:-junleb/wb2api}"
REG="${REG:-https://index.unikraft.io}"
UPSTREAM_REPO="${UPSTREAM_REPO:-jin66god/workbuddy2api-panel}"
SVC_URL="${SVC_URL:-https://cnzz.de5.net}"
FORCE="${FORCE:-false}"

log() { echo "[wb2api] $*"; }

# ---------- 1. upstream latest ----------
if [ -n "${GH_TOKEN:-}" ]; then
  TAG=$(curl -fsS -H "Authorization: Bearer ${GH_TOKEN}" \
        "https://api.github.com/repos/${UPSTREAM_REPO}/releases/latest" \
        | python3 -c "import sys,json;print(json.load(sys.stdin)['tag_name'].lstrip('v'))")
else
  TAG=$(curl -fsSL -o /dev/null -w '%{url_effective}' \
        "https://github.com/${UPSTREAM_REPO}/releases/latest" | sed -E 's#.*/tag/v?##')
fi
log "upstream latest: v${TAG}"
[ -n "$TAG" ] || { echo "no upstream tag"; exit 1; }

# ---------- 2. registry auth ----------
REG_AUTH=$(python3 - <<'PY'
import os, yaml
cfg = os.path.expanduser('~/.config/unikraft/config.yaml')
d = yaml.safe_load(open(cfg))
p = d.get('profile')
if isinstance(p, str) and p in d.get('profiles', {}):
    tok = d['profiles'][p]['token']
else:
    tok = list(d['profiles'].values())[0]['token']
print(tok)
PY
)
reg_head() {
  local path="$1"
  curl -sS -m 30 -H "Authorization: Basic ${REG_AUTH}" \
    -H "Accept: application/vnd.oci.image.index.v1+json" \
    -D - -o /dev/null "${REG}${path}" | tr -d '\r' \
    | grep -iE '^HTTP/|^docker-content-digest:' | tail -2
}

# ---------- 3. registry tag exists? ----------
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -m 30 \
       -H "Authorization: Basic ${REG_AUTH}" \
       -H "Accept: application/vnd.oci.image.index.v1+json" \
       "${REG}/v2/${REPO}/manifests/${TAG}")
log "registry tag ${TAG}: HTTP ${CODE}"
NEED_BUILD=true
if [ "$CODE" = "200" ] && [ "$FORCE" != "true" ]; then NEED_BUILD=false; fi

# ---------- 4. 当前实例 digest ----------
CUR_DIGEST=""
if unikraft instances get "$INSTANCE" -o json > /tmp/inst.json 2>/dev/null; then
  CUR_DIGEST=$(python3 - <<'PY'
import json
d = json.load(open('/tmp/inst.json'))
if isinstance(d, list) and d: d = d[0]
img = d.get('image') or ''
print(img.split('@', 1)[1] if '@' in img else '')
PY
)
fi
log "instance digest: ${CUR_DIGEST:-unknown}"

NEW_DIGEST=""
if [ "$CODE" = "200" ]; then
  NEW_DIGEST=$(curl -sS -m 30 -I -H "Authorization: Basic ${REG_AUTH}" \
    -H "Accept: application/vnd.oci.image.index.v1+json" \
    "${REG}/v2/${REPO}/manifests/${TAG}" | tr -d '\r' \
    | grep -i '^docker-content-digest:' | awk '{print $2}' || true)
fi

# ---------- 5. build + push（如需） ----------
if [ "$NEED_BUILD" = "true" ]; then
  WORK=/tmp/wbwork
  rm -rf "$WORK" && mkdir -p "$WORK"
  cd "$WORK"
  curl -fsSL --retry 3 -o src.tgz \
    "https://github.com/${UPSTREAM_REPO}/archive/refs/tags/v${TAG}.tar.gz"
  mkdir -p src && tar xzf src.tgz -C src --strip-components=1
  cd "$WORK/src"

  # 自己写一个 static-pie Dockerfile（不依赖上游）
  cat > Dockerfile.unikraft <<'DOCKEREOF'
FROM golang:1.27.3-alpine AS build
WORKDIR /src
RUN apk add --no-cache gcc musl-dev ca-certificates tzdata
ENV GOWORK=off
COPY go.mod ./
RUN go env -w GOPROXY=https://goproxy.cn,direct && go mod download
COPY . .
RUN CGO_ENABLED=1 go build -trimpath -buildmode=pie \
      -ldflags="-s -w -linkmode external -extldflags '-static-pie'" \
      -o /out/wb2api ./cmd/server

FROM scratch
COPY --from=build /out/wb2api /wb2api
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /usr/share/zoneinfo /usr/share/zoneinfo
WORKDIR /data
ENTRYPOINT ["/wb2api"]
CMD ["-config", "/data/config.json"]
DOCKEREOF

  docker build -f Dockerfile.unikraft -t "wb2api-staticpie:${TAG}" .
  CID=$(docker create --entrypoint /wb2api "wb2api-staticpie:${TAG}")
  docker cp "$CID:/wb2api" "$WORK/wb2api"
  docker rm "$CID" >/dev/null 2>&1

  # EROFS initrd
  mkdir -p "$WORK/x/data" "$WORK/x/etc/ssl/certs" "$WORK/x/usr/share/zoneinfo/Asia"
  cp "$WORK/wb2api" "$WORK/x/wb2api" && chmod 0755 "$WORK/x/wb2api"
  cp /etc/ssl/certs/ca-certificates.crt "$WORK/x/etc/ssl/certs/ca-certificates.crt"
  cp /usr/share/zoneinfo/Asia/Shanghai "$WORK/x/usr/share/zoneinfo/Asia/Shanghai"
  chmod 0755 "$WORK/x/data"
  mkfs.erofs -b 4096 "$WORK/initrd" "$WORK/x"

  # 找其中一个已有 tag 作模板（取版本号最大的）
  PREV_TAG=$(curl -sS -m 30 -H "Authorization: Basic ${REG_AUTH}" \
    "${REG}/v2/${REPO}/tags/list" | python3 -c "
import sys, json, re
tags = json.load(sys.stdin).get('tags') or []
tags = [t for t in tags if re.match(r'^[0-9]+(\.[0-9]+)*$', t)]
tags.sort(key=lambda t: [int(x) for x in t.split('.')])
print(tags[-1] if tags else '')
")
  [ -n "$PREV_TAG" ] || { echo "no prev tag"; exit 1; }
  log "prev tag: $PREV_TAG"

  curl -fsS -H "Authorization: Basic ${REG_AUTH}" \
    -H "Accept: application/vnd.oci.image.index.v1+json" \
    "${REG}/v2/${REPO}/manifests/${PREV_TAG}" -o "$WORK/idx_prev.json"
  SUB=$(python3 -c "import json;print(json.load(open('$WORK/idx_prev.json'))['manifests'][0]['digest'])")
  curl -fsS -H "Authorization: Basic ${REG_AUTH}" \
    -H "Accept: application/vnd.oci.image.manifest.v1+json" \
    "${REG}/v2/${REPO}/manifests/${SUB}" -o "$WORK/sub_prev.json"
  CFG_DIG=$(python3 -c "import json;print(json.load(open('$WORK/sub_prev.json'))['config']['digest'])")
  curl -fsSL -H "Authorization: Basic ${REG_AUTH}" \
    "${REG}/v2/${REPO}/blobs/${CFG_DIG}" -o "$WORK/cfg_prev.json"

  python3 "$GITHUB_WORKSPACE/scripts/wb2api_gen_oci.py" \
    "$WORK/initrd" "$WORK/cfg_prev.json" "$TAG" "$WORK/art" >/dev/null

  CD=$(python3 -c "import json;print(json.load(open('$WORK/art/info.json'))['config_digest'])")
  RD=$(python3 -c "import json;print(json.load(open('$WORK/art/info.json'))['rootfs_digest'])")
  MD=$(python3 -c "import json;print(json.load(open('$WORK/art/info.json'))['manifest_digest'])")

  push_blob() {
    local f="$1" digest="$2"
    local size; size=$(stat -c%s "$f")
    local loc
    loc=$(curl -sS -X POST -H "Authorization: Basic ${REG_AUTH}" -D - -o /dev/null \
          "${REG}/v2/${REPO}/blobs/uploads/" | tr -d '\r' \
          | grep -i '^location:' | sed -E 's/^[Ll]ocation: //')
    case "$loc" in /*) loc="${REG}${loc}";; esac
    local off=0
    while [ "$off" -lt "$size" ]; do
      local end=$((off + 2097152 - 1))
      [ "$end" -ge "$size" ] && end=$((size - 1))
      local n=$((end - off + 1))
      dd if="$f" bs=1 skip="$off" count="$n" of="$WORK/chunk" 2>/dev/null
      local resp
      resp=$(curl -sS -X PATCH -H "Authorization: Basic ${REG_AUTH}" \
        -H "Content-Type: application/octet-stream" \
        -H "Content-Range: $off-$end" -H "Content-Length: $n" \
        --data-binary @"$WORK/chunk" -D - -o /dev/null "$loc" | tr -d '\r')
      local nl
      nl=$(echo "$resp" | grep -i '^location:' | sed -E 's/^[Ll]ocation: //')
      [ -n "$nl" ] && { case "$nl" in /*) loc="${REG}${nl}";; *) loc="$nl";; esac; }
      off=$((off + n))
    done
    local sep='?'; case "$loc" in *\?*) sep='&';; esac
    local code
    code=$(curl -sS -X PUT -H "Authorization: Basic ${REG_AUTH}" \
      -o /dev/null -w '%{http_code}' --data-binary '' "${loc}${sep}digest=${digest}")
    log "blob -> $code"
    [ "$code" = "201" ] || [ "$code" = "204" ]
  }

  push_blob "$WORK/art/cfg.json" "$CD"
  push_blob "$WORK/art/rootfs.tar" "$RD"

  code=$(curl -sS -X PUT -H "Authorization: Basic ${REG_AUTH}" \
    -H "Content-Type: application/vnd.oci.image.manifest.v1+json" \
    --data-binary @"$WORK/art/man.json" -o /dev/null -w '%{http_code}' \
    "${REG}/v2/${REPO}/manifests/${MD}")
  [ "$code" = "201" ] || [ "$code" = "200" ]

  code=$(curl -sS -X PUT -H "Authorization: Basic ${REG_AUTH}" \
    -H "Content-Type: application/vnd.oci.image.index.v1+json" \
    --data-binary @"$WORK/art/idx.json" -o /dev/null -w '%{http_code}' \
    "${REG}/v2/${REPO}/manifests/${TAG}")
  [ "$code" = "201" ] || [ "$code" = "200" ]
  log "pushed tag ${TAG}"

  # 重新读新 digest
  NEW_DIGEST=$(curl -sS -m 30 -I -H "Authorization: Basic ${REG_AUTH}" \
    -H "Accept: application/vnd.oci.image.index.v1+json" \
    "${REG}/v2/${REPO}/manifests/${TAG}" | tr -d '\r' \
    | grep -i '^docker-content-digest:' | awk '{print $2}' || true)
fi

# ---------- 6. deploy ----------
if [ -n "$NEW_DIGEST" ] && [ "$CUR_DIGEST" = "$NEW_DIGEST" ]; then
  log "instance already on ${NEW_DIGEST}; nothing to do"
  exit 0
fi

log "deploying tag ${TAG} (digest ${NEW_DIGEST:-new})"
# 必须用 digest pin：同 tag 覆盖后 Unikraft Cloud 仍会解析到旧 digest
if [ -n "$NEW_DIGEST" ]; then
  IMAGE_REF="index.unikraft.io/${REPO}@${NEW_DIGEST}"
else
  IMAGE_REF="index.unikraft.io/${REPO}:${TAG}"
fi
log "image ref: ${IMAGE_REF}"
unikraft instances stop "$INSTANCE" || true
unikraft instances edit "$INSTANCE" --set "image=${IMAGE_REF}"
unikraft instances start "$INSTANCE"

# 校验：实例 digest == 新 digest 且 state running
for i in $(seq 1 18); do
  sleep 10
  if unikraft instances get "$INSTANCE" -o json > /tmp/inst2.json 2>/dev/null; then
    read -r ST DIG <<<"$(python3 - <<'PY'
import json
d = json.load(open('/tmp/inst2.json'))
if isinstance(d, list) and d: d = d[0]
img = d.get('image') or ''
print(d.get('state', ''), img.split('@', 1)[1] if '@' in img else '')
PY
)"
    log "poll $i: state=${ST} digest=${DIG:0:16}"
    if [ "$ST" = "running" ] && [ -n "$NEW_DIGEST" ] && [ "$DIG" = "$NEW_DIGEST" ]; then
      log "verified running with ${NEW_DIGEST:0:16}"; exit 0
    fi
    if [ "$ST" = "running" ] && [ -z "$NEW_DIGEST" ]; then
      log "verified running"; exit 0
    fi
  else
    log "poll $i: cli error"
  fi
done
echo "instance verify failed" >&2
exit 1
