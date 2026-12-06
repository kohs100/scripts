#!/usr/bin/env bash
# Nebula (nbla) 원클릭 언인스톨 스크립트
# 사용법: sudo ./uninstall-nebula.sh
set -u

if [[ $EUID -ne 0 ]]; then
    echo "root 권한이 필요합니다. sudo로 다시 실행합니다..."
    exec sudo -- "$0" "$@"
fi

SERVICES=(nbla.service nebula.service nbla-stat.service)
CONFIG_DIRS=(/etc/nbla /etc/nebula)
BINARIES=(/usr/local/bin/nbla /usr/local/bin/nebula /usr/local/bin/nbla-stat /usr/local/bin/nbla-cert /usr/local/bin/nebula-cert)

log() { echo "[*] $*"; }
ok()  { echo "[+] $*"; }

# 1. systemd 서비스 중단/비활성화/유닛 파일 삭제
reload_needed=0
for svc in "${SERVICES[@]}"; do
    if systemctl list-unit-files --all "$svc" 2>/dev/null | grep -q "^$svc" \
        || systemctl list-units --all "$svc" 2>/dev/null | grep -q "$svc"; then
        log "서비스 $svc 중단 및 비활성화"
        systemctl stop "$svc" 2>/dev/null
        systemctl disable "$svc" 2>/dev/null

        # 유닛 파일 및 drop-in 디렉터리 삭제
        for dir in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system /usr/local/lib/systemd/system /run/systemd/system; do
            if [[ -e "$dir/$svc" || -L "$dir/$svc" ]]; then
                rm -f "$dir/$svc" && ok "삭제: $dir/$svc"
            fi
            if [[ -d "$dir/$svc.d" ]]; then
                rm -rf "$dir/$svc.d" && ok "삭제: $dir/$svc.d"
            fi
        done
        systemctl reset-failed "$svc" 2>/dev/null
        reload_needed=1
        ok "서비스 $svc 제거 완료"
    else
        log "서비스 $svc 없음 (건너뜀)"
    fi
done

if [[ $reload_needed -eq 1 ]]; then
    systemctl daemon-reload
    ok "systemd daemon-reload 완료"
fi

# 2. 설정 디렉터리 삭제
for d in "${CONFIG_DIRS[@]}"; do
    if [[ -e "$d" || -L "$d" ]]; then
        rm -rf -- "$d" && ok "삭제: $d"
    else
        log "$d 없음 (건너뜀)"
    fi
done

# 3. 바이너리 삭제
for b in "${BINARIES[@]}"; do
    if [[ -e "$b" || -L "$b" ]]; then
        rm -f -- "$b" && ok "삭제: $b"
    else
        log "$b 없음 (건너뜀)"
    fi
done

echo
ok "Nebula 언인스톨 완료"
