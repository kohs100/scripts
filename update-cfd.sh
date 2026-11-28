#!/usr/bin/env bash
#
# update-cloudflared.sh
#   /usr/local/bin/cfd 또는 /usr/local/bin/cloudflared-* 바이너리를
#   GitHub 최신 릴리스로 업데이트합니다.
#
# 사용법:
#   sudo ./update-cloudflared.sh [옵션]
#
# 옵션:
#   -n, --dry-run    실제 교체 없이 확인만 수행
#   -f, --force      버전이 같아도 강제로 다시 설치
#   -r, --restart    교체 후 해당 바이너리를 쓰는 systemd 서비스 재시작
#   -h, --help       도움말
#
set -euo pipefail

BIN_DIR="/usr/local/bin"
REPO="cloudflare/cloudflared"
BACKUP_DIR="/var/backups/cloudflared"

DRY_RUN=0
FORCE=0
RESTART=0

log()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n|--dry-run) DRY_RUN=1 ;;
    -f|--force)   FORCE=1 ;;
    -r|--restart) RESTART=1 ;;
    -h|--help)    usage ;;
    *) die "알 수 없는 옵션: $1 (--help 참고)" ;;
  esac
  shift
done

# ---------------------------------------------------------------------------
# 0. 대상 바이너리 확인
# ---------------------------------------------------------------------------
log "0. 대상 바이너리 확인 (${BIN_DIR}/cfd, ${BIN_DIR}/cloudflared-*)"

shopt -s nullglob
candidates=("${BIN_DIR}/cfd" "${BIN_DIR}"/cloudflared-*)
shopt -u nullglob

declare -a TARGETS=()
declare -A SEEN=()
for f in "${candidates[@]}"; do
  [[ -e "$f" ]] || continue
  case "$f" in *.bak|*.old|*.orig|*.tmp|*.new) continue ;; esac
  real="$(readlink -f "$f")"              # 심볼릭 링크면 실제 파일 기준
  [[ -f "$real" ]] || continue
  [[ -n "${SEEN[$real]:-}" ]] && continue  # 같은 실체 중복 제거
  SEEN[$real]=1
  TARGETS+=("$real")
  if [[ "$f" != "$real" ]]; then
    log "  발견: $f -> $real"
  else
    log "  발견: $f"
  fi
done

[[ ${#TARGETS[@]} -gt 0 ]] || die "업데이트할 cloudflared 바이너리가 없습니다."

if [[ $DRY_RUN -eq 0 && $EUID -ne 0 ]]; then
  for t in "${TARGETS[@]}"; do
    [[ -w "$(dirname "$t")" ]] || die "쓰기 권한이 없습니다: $(dirname "$t") (sudo로 실행하세요)"
  done
fi

# ---------------------------------------------------------------------------
# 1. curl / wget 확인
# ---------------------------------------------------------------------------
log "1. 다운로드 도구 확인"
if command -v curl >/dev/null 2>&1; then
  DL_TOOL="curl"
  fetch()    { curl -fsSL --retry 3 --connect-timeout 15 -H 'User-Agent: cloudflared-updater' "$1"; }
  download() { curl -fL --retry 3 --connect-timeout 15 -o "$2" "$1"; }
  final_url(){ curl -fsSLI -o /dev/null -w '%{url_effective}' "$1"; }
elif command -v wget >/dev/null 2>&1; then
  DL_TOOL="wget"
  fetch()    { wget -q --tries=3 --timeout=15 -U 'cloudflared-updater' -O - "$1"; }
  download() { wget -q --show-progress --tries=3 --timeout=15 -O "$2" "$1"; }
  final_url(){ wget -S --spider --max-redirect=5 "$1" 2>&1 | awk '/^  Location: /{u=$2} END{print u}' | tr -d '\r'; }
else
  die "curl 과 wget 이 모두 없습니다. 둘 중 하나를 설치하세요."
fi
ok "사용 도구: ${DL_TOOL}"

# ---------------------------------------------------------------------------
# 2. 아키텍처 확인
# ---------------------------------------------------------------------------
log "2. 서버 아키텍처 확인"
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
[[ "$OS" == "linux" ]] || die "지원하지 않는 OS: $OS"

MACHINE="$(uname -m)"
case "$MACHINE" in
  x86_64|amd64)          ARCH="amd64" ;;
  aarch64|arm64)         ARCH="arm64" ;;
  armv7*|armv6*|armhf)   ARCH="arm"   ;;
  i386|i486|i586|i686)   ARCH="386"   ;;
  *) die "지원하지 않는 아키텍처: $MACHINE" ;;
esac
ASSET="cloudflared-${OS}-${ARCH}"
ok "uname -m = ${MACHINE} -> ${ASSET}"

# ---------------------------------------------------------------------------
# 3. GitHub 최신 릴리스 확인
# ---------------------------------------------------------------------------
log "3. GitHub 최신 릴리스 확인"
RELEASE_JSON="$(fetch "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null || true)"
LATEST="$(printf '%s' "$RELEASE_JSON" | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/' || true)"

if [[ -z "$LATEST" ]]; then
  # API 제한(rate limit) 등으로 실패 시 리다이렉트 URL에서 태그 추출
  warn "GitHub API 조회 실패, 리다이렉트 방식으로 재시도"
  LATEST="$(final_url "https://github.com/${REPO}/releases/latest" | sed -E 's#.*/tag/##')"
fi
[[ -n "$LATEST" && "$LATEST" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || die "최신 버전을 확인할 수 없습니다. (결과: '${LATEST}')"
ok "최신 버전: ${LATEST}"

# 릴리스 노트에 포함된 SHA256 (있으면 검증에 사용)
EXPECTED_SHA="$(printf '%s' "$RELEASE_JSON" \
  | grep -oE "${ASSET}:[[:space:]]*[0-9a-f]{64}" | head -n1 | grep -oE '[0-9a-f]{64}' || true)"

get_version() {
  "$1" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true
}

declare -a NEED_UPDATE=()
for t in "${TARGETS[@]}"; do
  cur="$(get_version "$t")"
  if [[ "$cur" == "$LATEST" && $FORCE -eq 0 ]]; then
    ok "  $t : ${cur} (최신)"
  else
    log "  $t : ${cur:-알 수 없음} -> ${LATEST}"
    NEED_UPDATE+=("$t")
  fi
done

if [[ ${#NEED_UPDATE[@]} -eq 0 ]]; then
  ok "모든 바이너리가 이미 최신입니다."
  exit 0
fi

if [[ $DRY_RUN -eq 1 ]]; then
  log "[dry-run] 업데이트 대상 ${#NEED_UPDATE[@]}개. 실제 교체는 하지 않습니다."
  exit 0
fi

# ---------------------------------------------------------------------------
# 4. 다운로드 & 업데이트
# ---------------------------------------------------------------------------
log "4. 다운로드 및 업데이트"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

URL="https://github.com/${REPO}/releases/download/${LATEST}/${ASSET}"
NEW_BIN="${TMP_DIR}/${ASSET}"
log "  다운로드: ${URL}"
download "$URL" "$NEW_BIN" || die "다운로드 실패"
[[ -s "$NEW_BIN" ]] || die "다운로드된 파일이 비어 있습니다."

if [[ -n "$EXPECTED_SHA" ]] && command -v sha256sum >/dev/null 2>&1; then
  ACTUAL_SHA="$(sha256sum "$NEW_BIN" | awk '{print $1}')"
  [[ "$ACTUAL_SHA" == "$EXPECTED_SHA" ]] || die "SHA256 불일치! 기대값=${EXPECTED_SHA} 실제값=${ACTUAL_SHA}"
  ok "  SHA256 검증 통과"
else
  warn "  SHA256 값을 찾지 못해 체크섬 검증을 건너뜁니다."
fi

chmod 0755 "$NEW_BIN"
NEW_VER="$(get_version "$NEW_BIN")"
[[ "$NEW_VER" == "$LATEST" ]] || die "새 바이너리 실행 확인 실패 (보고된 버전: '${NEW_VER}')"
ok "  새 바이너리 동작 확인: ${NEW_VER}"

mkdir -p "$BACKUP_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
declare -a UPDATED=()

for t in "${NEED_UPDATE[@]}"; do
  old_ver="$(get_version "$t")"
  backup="${BACKUP_DIR}/$(basename "$t").${old_ver:-unknown}.${STAMP}"
  cp -p "$t" "$backup"

  # 같은 디렉터리에 임시 복사 후 mv → 실행 중이어도 "Text file busy" 없이 원자적 교체
  staging="$(dirname "$t")/.$(basename "$t").new.$$"
  cp "$NEW_BIN" "$staging"
  chown --reference="$t" "$staging" 2>/dev/null || true
  chmod --reference="$t" "$staging" 2>/dev/null || chmod 0755 "$staging"
  command -v restorecon >/dev/null 2>&1 && restorecon "$staging" 2>/dev/null || true
  mv -f "$staging" "$t"

  ok "  $t : ${old_ver:-?} -> $(get_version "$t")  (백업: ${backup})"
  UPDATED+=("$t")
done

# ---------------------------------------------------------------------------
# (선택) 서비스 재시작
# ---------------------------------------------------------------------------
if command -v systemctl >/dev/null 2>&1; then
  declare -a UNITS=()
  while read -r unit _; do
    [[ -n "$unit" ]] || continue
    exec_start="$(systemctl show -p ExecStart --value "$unit" 2>/dev/null || true)"
    for t in "${UPDATED[@]}"; do
      name="$(basename "$t")"
      if grep -qE "(${t}|${BIN_DIR}/cfd|/${name})([[:space:]]|;|$)" <<<"$exec_start"; then
        UNITS+=("$unit"); break
      fi
    done
  done < <(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null)

  if [[ ${#UNITS[@]} -gt 0 ]]; then
    if [[ $RESTART -eq 1 ]]; then
      for u in "${UNITS[@]}"; do
        log "  서비스 재시작: $u"
        systemctl restart "$u" && ok "  $u 재시작 완료" || warn "  $u 재시작 실패"
      done
    else
      warn "다음 서비스가 이전 바이너리로 실행 중입니다. 적용하려면 재시작하세요 (또는 -r 옵션):"
      printf '    systemctl restart %s\n' "${UNITS[@]}" >&2
    fi
  fi
fi

ok "업데이트 완료 (${#UPDATED[@]}개)"
