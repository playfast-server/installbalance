#!/bin/bash
# xui-fix-libs.sh — Torna o PHP 7.4 embutido do XUI.one compatível com Ubuntu novos (24.10+/26.04).
#
# Problema: o PHP do XUI (/home/xui/bin/php) foi compilado contra libxml2.so.2 (2.9.x) e
# libssl.so.1.1, que não existem mais nos Ubuntu recentes (só libxml2.so.16 / libssl3).
#
# Solução: no Ubuntu 24.10+/26.04, extrai libxml2 2.9.14 + libicu74 para /opt/xui-libs
# (sonames exclusivos) e instala libssl1.1 se faltar. No 20.04/22.04/24.04, se o
# ldd já resolve libxml2.so.2 e libssl.so.1.1, essas libs não são instaladas.
# Instala o resto via apt, remove Apache2/PHP do sistema (puxados pelo instalador
# via php-ssh2; o Apache toma a porta 80), aplica o patch de Redis em
# includes/streaming.php (pipeline + multi), instala o llod.php corrigido
# (mata LLOD órfãos), pergunta se o nginx novo é o 1.30.8 com Lua ou o
# 1.30.8 normal (um ou o outro) e só troca se o binário executar neste
# sistema, confere o ffmpeg 4.0 com a cópia de referência e, no glibc ≥ 2.43
# (Ubuntu 26.04), troca as pastas 4.3 e 4.4 pelo ffmpeg/ffprobe 4.4.9,
# baixa heartbeat.php para www/, configura o
# logrotate do php-fpm.log (copytruncate, sem reiniciar o PHP), ativa o fail2ban no
# SSH sem banir o IP do MySQL, corrige o service, reinicia o XUI e emite o
# certificado Let's Encrypt dos IPs públicos (válido ~6 dias; o timer renova sozinho
# a cada 6 horas). No máximo 25 IPs no certificado. Se houver IPv6, os 3 primeiros
# entram nessa conta e o restante é IPv4; os outros IPv6 ficam sem SSL. A lista
# de escolha só aparece se IPv4 + esses 3 IPv6 passarem de 25, e só dá para
# marcar IPv4. No final, lista os IPv6 que ficaram com SSL.
# enable_https fica 0 neste servidor (HTTPS desativado no painel).
# O nginx escuta em IPv6 por padrão (ports/ipv6.conf, listen [::]).
# Se houver IPv6 (no ar ou escrito no netplan/interfaces), saem as travas que
# o deixam mudo: disable_ipv6=1 (all, default e cada interface — 1 desliga),
# ipv6.disable=1 no GRUB e o blacklist do módulo. Fica 0 em
# /etc/sysctl.d/zzz-xui-enable-ipv6.conf e, se a trava estava ativa, o
# netplan apply sobe os endereços. Sem IPv6 configurado, nada disso muda.
#
# Uso:  sudo ./xui-fix-libs.sh            (Enter vale y; no nginx com Lua, Enter vale n)
#       sudo ./xui-fix-libs.sh 1.2.3.4    (certificado só para os IPs informados)
#       sudo ./xui-fix-libs.sh renew      (só o certificado: é o que o timer chama)
#       sudo ./xui-fix-libs.sh status
#   Na instalação pergunta (y/Y sim, n/N não; Enter usa o padrão):
#     1) continuar — padrão y.
#     2) nginx com Lua — padrão n, o 1.30.8 normal (pula se --no-nginx).
#     3) certificado Let's Encrypt — padrão y (pula se --no-ssl).
#   (padrão)          corrige os "[ ... ]]" de /home/xui/service, comenta a linha que
#                     inicia o nginx_rtmp, remove a chave inválida ExecRestart da unit
#                     systemd e tira a permissão de execução da unit. O xuione só é
#                     reiniciado no fim, depois do certificado, e só se algo mudou.
#                     Se estiver parado, é iniciado antes do SSL para a porta 80.
#   --keep-rtmp       não comenta a linha do nginx_rtmp
#   --no-cpu-affinity não adiciona "worker_cpu_affinity auto;" no nginx.conf do XUI
#                     (por padrão adiciona, testa com nginx -t e restaura se falhar)
#   --no-nginx        não troca /home/xui/bin/nginx/sbin/nginx pelo 1.30.8
#   --no-ffmpeg       não confere o ffmpeg 4.0 nem troca o 4.4.9 nas pastas 4.3 e 4.4
#   --no-fix-service  não mexe em /home/xui/service nem na unit systemd
#   --no-restart      não reinicia o serviço xuione no final
#   --no-redis-patch  não altera /home/xui/includes/streaming.php
#   --no-llod         não baixa/instala o llod.php corrigido de LLOD_URL
#   --force-llod      instala o llod.php mesmo se o SHA do original for outro
#   --llod-rollback   só restaura o llod.php original do backup
#   --no-ssl          não emite nem renova o certificado dos IPs, nem liga o HTTP/2
#   --force           refaz o certificado mesmo se já estiver em dia
#   renew             só renova o certificado (não mexe em lib, nginx, fail2ban)
#   status            mostra o certificado atual e testa cada IP
#   1.2.3.4 ...       certificado só para esses IPs (v4/v6), gravados em
#                     /etc/letsencrypt/xui-ip.list (sem IPs, usa todos os públicos)
#                     Por padrão cria ports/ipv6.conf (listen [::]:porta): o nginx
#                     escuta em IPv6. O certificado tem no máximo 25 IPs:
#                     até 3 IPv6 (os primeiros) e o resto IPv4. Mais de 25 IPs:
#                     a instalação pergunta quais entram. No final, mostra os
#                     IPv6 que estão com SSL.
#
# O certificado exige porta 80 aberta em cada IP, nginx do XUI no ar e Python 3.10+
# (venv em /opt/certbot-ip) ou, em Ubuntu mais antigo, certbot via snap. Também liga
# "http2 on;" no custom.conf se houver "listen ... ssl" e o binário for 1.25.1+ com
# http_v2, e remove QUIC/HTTP/3 (listen ... quic, Alt-Svc) dos .conf do nginx. Não troca o nginx
# por conta do SSL — a troca pelo 1.30.8 continua sendo o passo do --no-nginx.
# LE_EMAIL, se estiver no ambiente, é o e-mail da conta Let's Encrypt.
#
# Idempotente: a segunda execução só faz o que ainda falta.

set -euo pipefail

LIBDIR=/opt/xui-libs
XUI=/home/xui
PHP_BIN=$XUI/bin/php/bin/php
FPM_BIN=$XUI/bin/php/sbin/php-fpm
MIRROR=http://security.ubuntu.com/ubuntu/pool/main
ARCHIVE=http://archive.ubuntu.com/ubuntu/pool/main

# Versões conhecidas que funcionam (fallback se não conseguir ler o índice do repositório)
FALLBACK_LIBXML2=libxml2_2.9.14+dfsg-1.3ubuntu3.10_amd64.deb
FALLBACK_ICU=libicu74_74.2-1ubuntu3.3_amd64.deb
FALLBACK_SSL=libssl1.1_1.1.1f-1ubuntu2.24_amd64.deb
NGINX_URL=http://138.199.9.175:80/nginx_1.30.8
NGINX_LUA_URL=http://138.199.9.175:80/nginx_lua_1.30.8-Ubuntu20
NGINX_LUALIB_URL=http://138.199.9.175:80/lualib.tar.gz
NGINX_VER=1.30.8
# Cópias em /home/xui/www/ffmpeg_bin/{4.0,4.4} no servidor de arquivos.
FFMPEG_SRC=http://138.199.9.175:80/ffmpeg_bin
FFMPEG40_URL=$FFMPEG_SRC/4.0/ffmpeg
FFPROBE40_URL=$FFMPEG_SRC/4.0/ffprobe
FFMPEG_URL=$FFMPEG_SRC/4.4/ffmpeg
FFPROBE_URL=$FFMPEG_SRC/4.4/ffprobe
FFMPEG_VER=4.4.9
FFMPEG_BIN=$XUI/bin/ffmpeg_bin
FFMPEG_GLIBC_MIN=2.43

# llod.php corrigido (órfãos LLOD). Backup em /root/xui-llod-fix/backup/
LLOD_TARGET=$XUI/includes/cli/llod.php
LLOD_BK=/root/xui-llod-fix/backup
LLOD_MARK='LLOD (on-demand loopback) - versao corrigida'
LLOD_STAMP=$LLOD_BK/.installed_at
LLOD_URL=http://138.199.9.175:80/llod.php
LLOD_ORIG_SHA=b31c058201ef51709e3340af4843dc39dcbc1c97b51945fda0eaad488827dba5
LLOD_FIXED_SHA=332d0a4d223849ad3afbe78e43a67486f481c744907a59654d4095afaf8c98d5

# Certificado de IP. NGX (binário) é definido mais abaixo; aqui fica o diretório.
NGX_DIR=$XUI/bin/nginx
CONF=$NGX_DIR/conf
WEBROOT=$XUI/www
VENV=/opt/certbot-ip
CERTBOT=
LOCK=/run/xui-ssl-ip.lock
CERT_NAME=xui-ip/home/xui/www/ffmpeg_bin/4.0
LIVE=/etc/letsencrypt/live/$CERT_NAME
HOOK=/etc/letsencrypt/renewal-hooks/deploy/xui-nginx.sh
SELF=/usr/local/sbin/xui-ssl-ip
SERVICE=xui-ssl-ip
UNIT_DIR=/etc/systemd/system
OLD_CRON=/etc/cron.d/certbot-xui-ip   # versão antiga do certificado usava cron
IPLIST=/etc/letsencrypt/xui-ip.list   # criado só quando os IPs são informados à mão
# 25 IPs no certificado. Havendo IPv6, até 3 (os primeiros) entram nessa conta.
SSL_MAX_IPS=25
SSL_MAX_IPV6=3
export PYTHONWARNINGS=ignore
# LANG=en_US (latin-1) faz o "certbot --help all" quebrar com UnicodeEncodeError e
# o has_ip_support não acha --ip-address. Força UTF-8 na saída do Python.
export PYTHONIOENCODING=utf-8

FIX_SERVICE=1; RESTART=1; REDIS_PATCH=1; LLOD_PATCH=1; DISABLE_RTMP=1; CPU_AFFINITY=1; NGINX_UPGRADE=1; FFMPEG_UPGRADE=1
NGINX_LUA=0; NGINX_GET=$NGINX_URL
SSL=1; FORCE=0; LLOD_FORCE=0; MODE=install
NEED_RESTART=0; NEED_LD=0
SSL_IPS=()
SSL_WANT=()
SSL_WANT_READY=0
SSL_ABORT=0
SSL_FAILED=0
SSL_OK=0
SSL_SKIP4=()
SSL_SKIP6=()
SSL_PICK4=0
SSL_PICK6=0
for a in "$@"; do
  case $a in
    --no-cpu-affinity) CPU_AFFINITY=0 ;;
    --keep-rtmp)      DISABLE_RTMP=0 ;;
    --no-nginx)       NGINX_UPGRADE=0 ;;
    --no-ffmpeg)      FFMPEG_UPGRADE=0 ;;
    --no-llod)        LLOD_PATCH=0 ;;
    --force-llod)     LLOD_FORCE=1 ;;
    --llod-rollback)  MODE=llod-rollback ;;
    --fix-service)    FIX_SERVICE=1 ;;   # mantido por compatibilidade (já é o padrão)
    --no-fix-service) FIX_SERVICE=0 ;;
    --no-restart)     RESTART=0 ;;
    --no-redis-patch) REDIS_PATCH=0 ;;
    --no-ssl)         SSL=0 ;;
    --force)          FORCE=1 ;;
    install)          MODE=install ;;
    renew)            MODE=renew ;;
    status)           MODE=status ;;
    -h|--help) sed -n '2,/^# Idempotente/p' "$0"; exit 0 ;;
    *)
      if [[ "$a" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        SSL_IPS+=("$a")
      elif [[ "$a" == *:*:* ]] || [[ "$a" =~ ^[0-9a-fA-F:]+$ && "$a" == *:* ]]; then
        SSL_IPS+=("$a")
      else
        echo "Opção desconhecida: $a"; exit 1
      fi
      ;;
  esac
done

log()  { echo -e "\e[1;32m[+]\e[0m $*"; }
warn() { echo -e "\e[1;33m[!]\e[0m $*"; }
die()  { echo -e "\e[1;31m[x]\e[0m $*" >&2; exit 1; }

xui_wait() {
  local i
  for i in $(seq 1 20); do pgrep -u xui -f 'php-fpm: master' >/dev/null && break; sleep 1; done
  if pgrep -u xui -f 'php-fpm: master' >/dev/null; then
    log "XUI ativo: $(systemctl is-active xuione), php-fpm rodando."
  else
    warn "php-fpm não subiu. Veja: journalctl -u xuione -n 50 --no-pager"
    exit 1
  fi
}

# die() sai na hora e pularia o restart do final. O trap aplica o que já mudou
# (nginx, libs, service). Não mexe em enable_https: isso continua só no final,
# e fica 0 (HTTPS desativado).
restart_xui_pending() {
  [ "${_RESTART_DONE:-0}" = 1 ] && return 0
  [ "${MODE:-}" = install ] || return 0
  [ "${RESTART:-0}" = 1 ] || return 0
  [ "${NEED_RESTART:-0}" = 1 ] || return 0
  systemctl list-unit-files xuione.service >/dev/null 2>&1 || return 0
  _RESTART_DONE=1
  log "Reiniciando xuione (daemon-reload + stop + start)..."
  systemctl daemon-reload || true
  systemctl stop xuione || true
  sleep 2
  if ! systemctl start xuione; then
    warn "não consegui iniciar o xuione."
    return 0
  fi
  xui_wait
}
trap restart_xui_pending EXIT

[ "$(id -u)" -eq 0 ] || die "Rode como root."
[ "$(dpkg --print-architecture)" = amd64 ] || die "Somente amd64 é suportado."
[ -x "$PHP_BIN" ] || die "PHP do XUI não encontrado em $PHP_BIN (o XUI está instalado?)."

# --- IPv4/IPv6 helpers (nginx listen + certificado; também em renew/status) ---
normalize_ips() {
    # compacta IPv6 e ordena, para comparar lista do servidor x lista do certificado
    sort -u | python3 -c 'import sys, ipaddress
for line in sys.stdin:
    s=line.strip()
    if not s: continue
    try: print(ipaddress.ip_address(s).compressed)
    except Exception: print(s)
' 2>/dev/null | sort -u
}

server_ips4() {
    ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 |
        { grep -vE '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|169\.254\.|127\.)' || true; }
}

server_ips6() {
    # scope global exclui fe80::; tira ULA (fc/fd) e deixa só público
    ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 |
        { grep -vE '^(fc|fd)' || true; }
}

# Compacta e tira repetido, sem ordenar: "os 3 primeiros" seguem esta ordem
# (ip addr, ou a ordem digitada na linha de comando).
compress_ips_keep_order() {
    python3 -c 'import sys, ipaddress
seen=set()
for line in sys.stdin:
    s=line.strip()
    if not s: continue
    try: c=ipaddress.ip_address(s).compressed
    except Exception: continue
    if c in seen: continue
    seen.add(c)
    print(c)
'
}

# stdin: IPs já compactados, na ordem. Preenche SSL_WANT (v4 depois v6),
# SSL_SKIP4/SSL_SKIP6 e SSL_PICK4/SSL_PICK6.
# Total <= 25. Se houver IPv6, até 3 primeiros ocupam vaga dentro dos 25
# e o que sobra é IPv4. Mais de 25 IPv4 sem lista escolhida: avisa e retorna 1.
select_cert_ips() {
    local -a raw=() v4=() v6=()
    local ip take6 room4
    SSL_WANT=()
    SSL_SKIP4=()
    SSL_SKIP6=()
    SSL_PICK4=0
    SSL_PICK6=0
    mapfile -t raw
    for ip in "${raw[@]+"${raw[@]}"}"; do
        [ -n "$ip" ] || continue
        if [[ "$ip" == *:* ]]; then v6+=("$ip"); else v4+=("$ip"); fi
    done
    if [ ${#v4[@]} -gt "$SSL_MAX_IPS" ]; then
        warn "há ${#v4[@]} IPv4; o certificado aceita no máximo $SSL_MAX_IPS."
        warn "Rode a instalação de novo para escolher quais IPs entram no SSL."
        return 1
    fi
    take6=${#v6[@]}
    [ "$take6" -gt "$SSL_MAX_IPV6" ] && take6=$SSL_MAX_IPV6
    room4=$((SSL_MAX_IPS - take6))
    if [ "$room4" -gt 0 ] && [ ${#v4[@]} -gt 0 ]; then
        SSL_WANT=("${v4[@]:0:$room4}")
    fi
    SSL_PICK4=${#SSL_WANT[@]}
    if [ ${#v4[@]} -gt "$SSL_PICK4" ]; then
        SSL_SKIP4=("${v4[@]:$SSL_PICK4}")
    fi
    if [ "$take6" -gt 0 ]; then
        SSL_WANT+=("${v6[@]:0:$take6}")
        SSL_PICK6=$take6
    fi
    if [ ${#v6[@]} -gt "$take6" ]; then
        SSL_SKIP6=("${v6[@]:$take6}")
    fi
}

# "listen [::]:porta" escrito à mão no server principal do nginx.conf colide com o
# ports/ipv6.conf ([emerg] a duplicate listen [::]:80): o nginx -t falha, o ipv6.conf
# é removido e isso se repete a cada renovação (timer de 6 h). Aqui:
#   - sai do server principal (o que tem "include ports/*.conf") todo listen [::] das
#     portas que o ipv6.conf vai declarar;
#   - nos outros server com "listen PORTA ... backlog=N" (o backlog-holder do IPv4),
#     entra o "listen [::]:PORTA" com as mesmas opções, se ainda não existir.
# Imprime o nginx.conf corrigido; quem chama compara, grava e valida com nginx -t.
dedupe_handwritten_ipv6() {
    awk -v ports=" $* " '
    function count(s, ch,   n, i) { n = 0; for (i = 1; i <= length(s); i++) if (substr(s, i, 1) == ch) n++; return n }
    function v4port(s,   t) {
        if (s !~ /^[ \t]*listen[ \t]+[0-9]+[ \t;]/) return ""
        t = s; sub(/^[ \t]*listen[ \t]+/, "", t); sub(/[ \t;].*/, "", t); return t }
    function v6port(s,   t) {
        if (s !~ /^[ \t]*listen[ \t]+\[::\]:[0-9]+[ \t;]/) return ""
        t = s; sub(/^[ \t]*listen[ \t]+\[::\]:/, "", t); sub(/[ \t;].*/, "", t); return t }
    function wanted(p) { return p != "" && index(ports, " " p " ") > 0 }
    # Define insrv = número do bloco server{} a que a linha pertence (0 = nenhum).
    function track(s) {
        if (cur == 0 && s ~ /^[ \t]*server[ \t]*(\{|$)/) { nsrv++; cur = nsrv; sdepth = depth; opened = 0 }
        depth += count(s, "{") - count(s, "}")
        insrv = cur
        if (cur) { if (depth > sdepth) opened = 1; if (opened && depth <= sdepth) cur = 0 }
    }
    FNR == 1 { depth = 0; cur = 0; nsrv = 0; pass++ }
    {
        s = $0; sub(/#.*/, "", s); track(s)
        p4 = v4port(s); p6 = v6port(s)
        if (pass == 1) {
            if (insrv && s ~ /include[ \t]+ports\/\*\.conf/) main = insrv
            if (insrv && p6 != "") has6[insrv, p6] = 1
            next
        }
        if (!main) { print; next }
        if (insrv == main && wanted(p6)) next
        print
        if (insrv && insrv != main && wanted(p4) && s ~ /backlog=/ && !((insrv, p4) in has6)) {
            l = $0; sub(/listen[ \t]+[0-9]+/, "listen [::]:" p4, l); print l
        }
    }' "$CONF/nginx.conf" "$CONF/nginx.conf"
}

# IPv6 de verdade: endereço global/ULA no ar, ou escrito no netplan,
# /etc/network ou systemd-networkd. fe80:: e ::1 não contam — com a pilha
# desligada o endereço estático nem aparece no "ip addr".
ipv6_configured() {
    if server_ips6 | grep -q .; then
        return 0
    fi
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - <<'PY'
import ipaddress, os, re, sys
roots = ["/etc/netplan", "/etc/network", "/etc/systemd/network"]
rx = re.compile(r"(?<![0-9A-Za-z])[0-9A-Fa-f:]{2,}(?![0-9A-Za-z])")
for root in roots:
    if not os.path.isdir(root):
        continue
    for dirpath, dirnames, files in os.walk(root):
        dirnames[:] = [d for d in dirnames if not d.startswith(".")]
        for name in files:
            path = os.path.join(dirpath, name)
            try:
                if os.path.getsize(path) > 1_000_000:
                    continue
                text = open(path, encoding="utf-8", errors="replace").read()
            except OSError:
                continue
            for m in rx.finditer(text):
                raw = m.group(0).split("/")[0]
                if raw.count(":") < 2:
                    continue
                try:
                    ip = ipaddress.ip_address(raw)
                except ValueError:
                    continue
                if ip.version == 6 and not (ip.is_link_local or ip.is_loopback or ip.is_unspecified):
                    sys.exit(0)
sys.exit(1)
PY
}

# disable_ipv6=1 desliga o IPv6 (o nome é invertido). Tira essa trava de
# sysctl, ufw, GRUB (ipv6.disable=1) e modprobe, grava 0 num arquivo que
# o systemd-sysctl lê por último e, se o kernel estava com IPv6 mudo,
# roda netplan apply para o endereço subir. Sem IPv6 configurado, não mexe.
unlock_ipv6_if_present() {
    local cand f kind dest rc flipped=0 grub_changed=0 unit_changed=0 any_change=0
    local -a roots=() hits=() names=()
    [ "${IPV6_UNLOCK_DONE:-0}" = 1 ] && return 0
    IPV6_UNLOCK_DONE=1
    ipv6_configured || return 0

    log "IPv6 configurado. Tirando travas que deixam o IPv6 desligado."
    for cand in \
        /etc/sysctl.conf /etc/sysctl.d /run/sysctl.d /usr/lib/sysctl.d /usr/local/lib/sysctl.d /lib/sysctl.d \
        /etc/ufw/sysctl.conf \
        /etc/modprobe.conf /etc/modprobe.d /usr/lib/modprobe.d /lib/modprobe.d \
        /etc/default/grub /etc/default/grub.d \
        /etc/systemd/system /lib/systemd/system /usr/lib/systemd/system \
        /etc/udev/rules.d /usr/lib/udev/rules.d \
        /etc/network/if-up.d /etc/network/if-pre-up.d /etc/rc.local \
        /etc/cron.d /etc/cron.daily /etc/cron.hourly /etc/cloud /etc/init.d
    do
        [ -e "$cand" ] || continue
        roots+=("$cand")
    done
    if [ ${#roots[@]} -gt 0 ]; then
        mapfile -d '' -t hits < <(grep -rIlZ --binary-files=without-match \
            --exclude='*.bak.pre-ipv6-unlock' --exclude='zzz-xui-enable-ipv6.conf' \
            -E 'disable_ipv6[[:space:]]*=[[:space:]]*1|ipv6\.disable=1|blacklist[[:space:]]+ipv6|alias[[:space:]]+net-pf-10[[:space:]]+off|alias[[:space:]]+ipv6[[:space:]]+off|install[[:space:]]+ipv6[[:space:]]|options[[:space:]]+ipv6[[:space:]].*disable=1' \
            "${roots[@]}" 2>/dev/null || true)
    fi
    for f in "${hits[@]+"${hits[@]}"}"; do
        [ -n "$f" ] && [ -f "$f" ] && [ ! -L "$f" ] || continue
        case "$f" in
            *.bak.pre-ipv6-unlock|*/zzz-xui-enable-ipv6.conf) continue ;;
        esac
        case "$f" in
            */modprobe.conf|*/modprobe.d/*) kind=modprobe ;;
            */default/grub|*/grub.d/*) kind=grub ;;
            */sysctl.conf|*/sysctl.d/*) kind=sysctl ;;
            *) kind=setter ;;
        esac
        dest=$f
        if [ "$kind" = sysctl ] && [[ "$f" != /etc/* ]]; then
            # Mesmo nome em /etc substitui o arquivo do pacote. Não edita /usr.
            dest=/etc/sysctl.d/$(basename "$f")
            [ -e "$dest" ] && continue
        fi
        rc=0
        python3 - "$kind" "$f" "$dest" <<'PY' || rc=$?
import os, re, shutil, sys, pathlib
kind, src, dest = sys.argv[1:4]
src_p, dest_p = pathlib.Path(src), pathlib.Path(dest)
if not src_p.is_file() or src_p.stat().st_size > 1_000_000:
    sys.exit(0)
text = src_p.read_text(encoding="utf-8", errors="replace")
SYSCTL_RE = re.compile(r"^(\s*net[./]ipv6[./]conf[./]\S*?disable_ipv6\s*=\s*)1(\s*(?:#.*)?)?$")
SETTER_RE = re.compile(r"(disable_ipv6\s*=\s*)1\b")

def rewrite_sysctl(text):
    out = []
    for line in text.splitlines(keepends=True):
        end = "\n" if line.endswith("\n") else ""
        body = line[:-1] if end else line
        m = SYSCTL_RE.match(body)
        if m:
            line = m.group(1) + "0" + (m.group(2) or "") + end
        out.append(line)
    return "".join(out)

def rewrite_grub(text):
    out = []
    for line in text.splitlines(keepends=True):
        end = "\n" if line.endswith("\n") else ""
        body = line[:-1] if end else line
        if not body.lstrip().startswith("#") and "ipv6.disable=1" in body:
            body = body.replace("ipv6.disable=1", "")
            body = re.sub(r"[ \t]{2,}", " ", body)
            body = re.sub(r'="\s+', '="', body)
            body = re.sub(r'\s+"', '"', body)
            line = body + end
        out.append(line)
    return "".join(out)

def rewrite_modprobe(text):
    out = []
    for line in text.splitlines(keepends=True):
        end = "\n" if line.endswith("\n") else ""
        body = line[:-1] if end else line
        stripped = body.lstrip()
        if stripped.startswith("#"):
            out.append(line)
            continue
        if (re.match(r"blacklist\s+ipv6\b", stripped)
            or re.match(r"alias\s+(ipv6|net-pf-10)\s+off\b", stripped)
            or re.match(r"alias\s+ipv6\s+disable\b", stripped)
            or re.match(r"install\s+ipv6\b", stripped)):
            out.append("# " + body + end)
            continue
        if re.match(r"options\s+ipv6\b", stripped) and re.search(r"\bdisable=1\b", body):
            out.append(re.sub(r"\bdisable=1\b", "disable=0", body) + end)
            continue
        out.append(line)
    return "".join(out)

def rewrite_setter(text):
    out = []
    for line in text.splitlines(keepends=True):
        end = "\n" if line.endswith("\n") else ""
        body = line[:-1] if end else line
        if body.lstrip().startswith("#") or body.lstrip().startswith(";"):
            out.append(line)
            continue
        if re.search(r"\bif\b|\bgrep\b|==|!=", body):
            out.append(line)
            continue
        body2, n = SETTER_RE.subn(r"\g<1>0", body)
        if n:
            line = body2 + end
        out.append(line)
    return "".join(out)

new = {"sysctl": rewrite_sysctl, "grub": rewrite_grub, "modprobe": rewrite_modprobe, "setter": rewrite_setter}[kind](text)
if new == text:
    sys.exit(0)
dest_p.parent.mkdir(parents=True, exist_ok=True)
if dest_p.exists():
    bak = dest_p.with_name(dest_p.name + ".bak.pre-ipv6-unlock")
    if not bak.exists():
        shutil.copy2(dest_p, bak)
dest_p.write_text(new, encoding="utf-8")
mode = 0o644 if src_p.resolve() != dest_p.resolve() else (src_p.stat().st_mode & 0o777)
os.chmod(dest_p, mode)
sys.exit(10)
PY
        if [ "$rc" -eq 10 ]; then
            any_change=1
            log "Trava de IPv6 removida em $dest (origem: $f)."
            [ "$kind" = grub ] && grub_changed=1
            [[ "$dest" == *.service || "$dest" == *.socket ]] && unit_changed=1
        elif [ "$rc" -ne 0 ]; then
            warn "não consegui reescrever a trava de IPv6 em $f."
        fi
    done

    if [ "$grub_changed" = 1 ]; then
        if command -v update-grub >/dev/null 2>&1; then
            update-grub >/dev/null 2>&1 || warn "update-grub falhou. Rode update-grub e reinicie para o IPv6 valer no kernel."
        elif command -v grub-mkconfig >/dev/null 2>&1; then
            grub-mkconfig -o /boot/grub/grub.cfg >/dev/null 2>&1 || warn "grub-mkconfig falhou. O ipv6.disable=1 pode continuar no menu do GRUB."
        fi
        log "ipv6.disable=1 saiu do GRUB."
    fi
    if [ "$unit_changed" = 1 ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    mkdir -p /etc/sysctl.d
    dest=/etc/sysctl.d/zzz-xui-enable-ipv6.conf
    cat > "$dest.new" <<'EOF'
# xui-fix-libs: este servidor tem IPv6. Valor 1 em disable_ipv6 desliga; aqui fica 0.
# O glob vale para cada interface quando ela aparece.
net.ipv6.conf.all.disable_ipv6 = 0
net.ipv6.conf.default.disable_ipv6 = 0
net.ipv6.conf.*.disable_ipv6 = 0
EOF
    if [ -f "$dest" ] && cmp -s "$dest.new" "$dest"; then
        rm -f "$dest.new"
    else
        [ -f "$dest" ] && [ ! -f "$dest.bak.pre-ipv6-unlock" ] && cp -a "$dest" "$dest.bak.pre-ipv6-unlock"
        mv -f "$dest.new" "$dest"
        chmod 644 "$dest"
        any_change=1
        log "IPv6 permanente em $dest (disable_ipv6=0)."
    fi

    if [ ! -d /proc/sys/net/ipv6 ] && ! grep -qw 'ipv6.disable=1' /proc/cmdline 2>/dev/null; then
        modprobe ipv6 >/dev/null 2>&1 && log "Módulo ipv6 carregado." || true
    fi
    if [ ! -d /proc/sys/net/ipv6 ]; then
        warn "o kernel subiu sem IPv6. A configuração já ficou em 0; os endereços só sobem depois de um reboot."
        return 0
    fi

    for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
        [ -f "$f" ] || continue
        [ "$(cat "$f" 2>/dev/null || true)" = 1 ] || continue
        cand=$(basename "$(dirname "$f")")
        if [[ "$cand" == *.* ]]; then
            kind="net.ipv6.conf.${cand//./\/}.disable_ipv6"
        else
            kind="net.ipv6.conf.${cand}.disable_ipv6"
        fi
        if sysctl -w "${kind}=0" >/dev/null 2>&1; then
            names+=("$cand")
            flipped=1
        else
            warn "não consegui pôr disable_ipv6=0 em $cand."
        fi
    done
    if [ "$flipped" = 1 ]; then
        log "disable_ipv6=0 (IPv6 ligado) em: ${names[*]}."
    fi
    if command -v systemd-sysctl >/dev/null 2>&1; then
        systemd-sysctl "$dest" >/dev/null 2>&1 || true
    fi

    if [ "$flipped" = 1 ]; then
        if command -v netplan >/dev/null 2>&1 && find /etc/netplan -maxdepth 1 -type f \( -name '*.yaml' -o -name '*.yml' \) 2>/dev/null | grep -q .; then
            log "Aplicando o netplan para os endereços IPv6 subirem."
            netplan apply || warn "netplan apply falhou. O IPv6 está liberado no kernel, mas o endereço pode continuar fora."
        else
            warn "IPv6 liberado no kernel, mas não há netplan para reaplicar. Se o endereço for estático, suba a interface de novo."
        fi
        names=()
        for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do
            [ -f "$f" ] || continue
            [ "$(cat "$f" 2>/dev/null || true)" = 1 ] || continue
            cand=$(basename "$(dirname "$f")")
            if [[ "$cand" == *.* ]]; then
                kind="net.ipv6.conf.${cand//./\/}.disable_ipv6"
            else
                kind="net.ipv6.conf.${cand}.disable_ipv6"
            fi
            sysctl -w "${kind}=0" >/dev/null 2>&1 || true
            names+=("$cand")
        done
        if [ ${#names[@]} -gt 0 ]; then
            warn "algum serviço religou disable_ipv6=1 depois do netplan em: ${names[*]}."
        fi
    elif [ "$any_change" = 0 ]; then
        log "IPv6 configurado e sem trava: disable_ipv6 já é 0."
    fi
    if server_ips6 | grep -q .; then
        log "IPv6 no ar: $(server_ips6 | tr '\n' ' ')"
    elif [ "$flipped" = 1 ]; then
        warn "disable_ipv6 está 0, mas nenhum IPv6 global subiu. Confira o endereço no netplan."
    fi
    return 0
}

# ports/ipv6.conf: o root_signals do XUI só reescreve http.conf/https.conf;
# este arquivo entra no include ports/*.conf e sobrevive.
# Padrão: listen [::] nas mesmas portas do IPv4. Sem pergunta. Se o nginx
# recusar (IPv6 desligado no kernel), o arquivo é removido.
enable_nginx_ipv6() {
    local f=$CONF/ports/ipv6.conf body="" p n http_ports=() https_ports=() main=$CONF/nginx.conf fixed="" undo=""
    unlock_ipv6_if_present || true
    if ipv6_configured && [ ! -d /proc/sys/net/ipv6 ]; then
        warn "IPv6 configurado, mas o kernel ainda está sem a pilha. O nginx em [::] fica para a próxima execução, depois do reboot."
        return 0
    fi
    [ -d "$CONF/ports" ] || return 1
    while read -r p; do [ -n "$p" ] && http_ports+=("$p"); done < <(
        grep -E '^[[:space:]]*listen[[:space:]]+[0-9]+' "$CONF/ports/http.conf" 2>/dev/null |
            grep -v '\[::\]' | grep -oE 'listen[[:space:]]+[0-9]+' | grep -oE '[0-9]+' || true
    )
    while read -r p; do [ -n "$p" ] && https_ports+=("$p"); done < <(
        grep -E '^[[:space:]]*listen[[:space:]]+[0-9]+.*ssl' "$CONF/ports/https.conf" 2>/dev/null |
            grep -v '\[::\]' | grep -oE 'listen[[:space:]]+[0-9]+' | grep -oE '[0-9]+' || true
    )
    if [ ${#http_ports[@]} -eq 0 ] && [ ${#https_ports[@]} -eq 0 ]; then
        warn "não achei portas em ports/http.conf|https.conf — IPv6 no nginx NÃO configurado."
        return 1
    fi
    for p in "${http_ports[@]}"; do body+="listen [::]:$p;"$'\n'; done
    for p in "${https_ports[@]}"; do body+="listen [::]:$p ssl;"$'\n'; done
    # listen [::] escrito à mão no nginx.conf: sai do server principal antes do nginx -t.
    if [ -f "$main" ]; then
        fixed=$(dedupe_handwritten_ipv6 "${http_ports[@]}" "${https_ports[@]}" 2>/dev/null || true)
        if [ -n "$fixed" ] && [ "$fixed" != "$(cat "$main")" ]; then
            undo=$main.bak.$(date +%s)
            cp -a "$main" "$undo"
            printf '%s\n' "$fixed" > "$main"
            log "nginx.conf: listen [::] escrito à mão saiu do server principal (fica no ports/ipv6.conf e, com backlog, no server do backlog); backup em ${undo##*/}."
        fi
    fi
    if [ -z "$undo" ] && [ -f "$f" ] && [ "$(cat "$f")" = "${body%$'\n'}" ]; then
        log "nginx IPv6 já é o padrão em $f."
        return 0
    fi
    [ -f "$f" ] && [ ! -f "$f.bak.pre-ipv6" ] && cp -a "$f" "$f.bak.pre-ipv6" || true
    printf '%s' "$body" > "$f"
    chown xui:xui "$f"; chmod 550 "$f"
    if [ -x "$NGX_DIR/sbin/nginx" ] && ! runuser -u xui -- "$NGX_DIR/sbin/nginx" -t -q >/dev/null 2>&1; then
        rm -f "$f"
        if [ -n "$undo" ]; then
            cat "$undo" > "$main"; rm -f "$undo"
            warn "nginx -t falhou com listen [::] — $f removido e nginx.conf restaurado."
        else
            warn "nginx -t falhou com listen [::] — $f removido."
        fi
        return 1
    fi
    n=$(server_ips6 | wc -l)
    log "nginx IPv6 ligado por padrão em $f ($n endereço(s) público(s))."
    if pgrep -u xui -f 'nginx: master' >/dev/null 2>&1; then
        runuser -u xui -- "$NGX_DIR/sbin/nginx" -s reload >/dev/null 2>&1 || true
    fi
    NEED_RESTART=1
    return 0
}

# renew e status não entram aqui. O certificado fica no final do arquivo.
if [ "$MODE" = install ]; then

# Perguntas no começo. y/Y sim, n/N não. Enter usa o padrão: y, menos o Lua (n).
# renew/status/timer não passam por aqui.
# QUIC/HTTP/3 não é usado. O custom.conf chega pronto do servidor principal (junto com
# realip_*.conf e limit*.conf, na instalação do balanceador) e pode trazer
# "listen 443 quic" + Alt-Svc. Com o ssl.conf do XUI (sem TLSv1.3) o nginx 1.30.8
# recusa a configuração inteira:
#   [emerg] "ssl_protocols" must enable TLSv1.3 for the "listen ... quic" directive
# e aí todo "nginx -t" do script falha (cpu_affinity, IPv6, http2) e o nginx não sobe.
# Remove as linhas de QUIC/HTTP/3. Retorna 0 só quando alterou algum arquivo.
QUIC_RE='^[[:space:]]*(listen[[:space:]][^;#]*[[:space:]]quic[[:space:];]|add_header[[:space:]]+Alt-Svc[[:space:]]|http3(_[a-z_]+)?[[:space:]]|quic_[a-z_]+[[:space:]]|#.*(QUIC|HTTP/3)|# Fica aqui e nao em ports/https\.conf)'
remove_quic() {
    local f new changed=0
    for f in "$CONF"/*.conf "$CONF"/ports/*.conf; do
        [ -f "$f" ] || continue
        grep -E "$QUIC_RE" "$f" >/dev/null 2>&1 || continue
        [ -f "$f.bak.pre-quic" ] || cp -a "$f" "$f.bak.pre-quic"
        new=$(grep -vE "$QUIC_RE" "$f" || true)
        printf '%s\n' "$new" > "$f"
        log "QUIC/HTTP/3 removido de $f (backup em ${f##*/}.bak.pre-quic)."
        changed=1
    done
    [ "$changed" = 1 ] || return 1
    NEED_RESTART=1
    if pgrep -u xui -f 'nginx: master' >/dev/null 2>&1 &&
       runuser -u xui -- "$NGX_DIR/sbin/nginx" -t -q >/dev/null 2>&1; then
        runuser -u xui -- "$NGX_DIR/sbin/nginx" -s reload >/dev/null 2>&1 || true
    fi
    return 0
}

ngx_xui() { runuser -u xui -- "$NGX_DIR/sbin/nginx" "$@" 2> >(grep -v '"user" directive' >&2); }

# Liga "http2 on;" no custom.conf. Retorna 0 só quando alterou o arquivo.
enable_http2() {
    local f=$CONF/custom.conf v ver
    [ -f "$f" ] || { warn "custom.conf não encontrado — HTTP/2 não foi ligado."; return 1; }
    grep -qE '^[[:space:]]*http2[[:space:]]+on;' "$f" 2>/dev/null && return 1
    # Só com SSL: precisa de um "listen ... ssl" (ports/https.conf do XUI).
    grep -qsE '^[[:space:]]*listen[[:space:]][^;#]*[[:space:]]ssl[[:space:];]' "$CONF"/ports/*.conf "$CONF"/*.conf || return 1
    v=$(runuser -u xui -- "$NGX_DIR/sbin/nginx" -V 2>&1 || true)
    ver=$(echo "$v" | grep -oE 'nginx/[0-9.]+' | head -1 | cut -d/ -f2)
    if ! echo "$v" | grep -q -- '--with-http_v2_module' ||
       [ "$(printf '%s\n' 1.25.1 "$ver" | sort -V | head -1)" != 1.25.1 ]; then
        warn "o nginx deste servidor (versão ${ver:-desconhecida}) não suporta 'http2 on'; HTTP/2 não foi ligado. Troque o binário e rode de novo."
        return 1
    fi
    [ -f "$f.bak.pre-http2" ] || cp -a "$f" "$f.bak.pre-http2" 2>/dev/null || true
    printf '\n# HTTP/2 (adicionado por xui-fix-libs)\nhttp2 on;\n' >> "$f"
    if ! ngx_xui -t -q >/dev/null 2>&1; then
        cat "$f.bak.pre-http2" > "$f"
        warn "o nginx recusou a configuração com 'http2 on'; alteração desfeita, HTTP/2 não foi ligado."
        return 1
    fi
    log "HTTP/2 ligado em custom.conf (backup em custom.conf.bak.pre-http2)."
    return 0
}

said_yes() { [ "${1:-}" = "y" ] || [ "${1:-}" = "Y" ]; }
said_no()  { [ "${1:-}" = "n" ] || [ "${1:-}" = "N" ]; }
[ -r /dev/tty ] || die "Instalação precisa de terminal (perguntas y/n). Use: $0 renew|status"
echo
echo "Vai aplicar as correções do XUI (libs, nginx, fail2ban, etc.)."
while true; do
  echo -n "Continuar? [Y/n]: "
  read -r _ans </dev/tty || true
  if [ -z "${_ans:-}" ] || said_yes "$_ans"; then break; fi
  said_no "$_ans" && die "Cancelado."
  echo "Responda y ou n."
done
if [ "$NGINX_UPGRADE" = 1 ]; then
  echo
  echo "Nginx com Lua (lualib) ou o $NGINX_VER normal. É um ou o outro."
  while true; do
    echo -n "Instalar o nginx com Lua? [y/N]: "
    read -r _ans </dev/tty || true
    if [ -z "${_ans:-}" ] || said_no "$_ans"; then
      log "Nginx normal $NGINX_VER será instalado."
      break
    fi
    if said_yes "$_ans"; then
      NGINX_LUA=1
      NGINX_GET=$NGINX_LUA_URL
      log "Nginx com Lua será instalado."
      break
    fi
    echo "Responda y ou n."
  done
else
  log "Troca de nginx desligada (--no-nginx)."
fi
if [ "$SSL" = 1 ]; then
  echo
  echo "Depois disso, instalar o certificado Let's Encrypt nos IPs públicos (e HTTP/2)?"
  while true; do
    echo -n "Instalar o SSL? [Y/n]: "
    read -r _ans </dev/tty || true
    if [ -z "${_ans:-}" ] || said_yes "$_ans"; then
      log "SSL será instalado ao final."
      break
    fi
    if said_no "$_ans"; then
      SSL=0
      log "SSL pulado."
      break
    fi
    echo "Responda y ou n."
  done
else
  log "SSL desligado (--no-ssl)."
fi
unset _ans

TMP=$(mktemp -d); trap 'rm -rf "$TMP" || true; restart_xui_pending' EXIT

# Retorna o .deb mais recente que casa com o regex no diretório do pool (ou o fallback)
latest_deb() { # $1=subdir do pool  $2=regex  $3=fallback
  local f best="" bestv="" v
  for f in $(curl -fsS --max-time 20 "$MIRROR/$1/" 2>/dev/null | grep -oE "href=\"$2\"" \
             | sed 's/href="//;s/"$//' | sort -u); do
    v=${f#*_}; v=${v%_*}; v=${v//%2B/+}   # nome_VERSAO_arch.deb -> VERSAO
    if [ -z "$best" ] || dpkg --compare-versions "$v" gt "$bestv"; then best=$f; bestv=$v; fi
  done
  echo "${best:-$3}"
}

fetch_deb() { # $1=subdir  $2=arquivo
  curl -fsS --max-time 120 -o "$TMP/$2" "$MIRROR/$1/$2" \
    || curl -fsS --max-time 120 -o "$TMP/$2" "$ARCHIVE/$1/$2" \
    || die "Falha ao baixar $2"
}

pkg_installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'; }

glibc_ver() { ldd --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+$' || true; }
glibc_at_least() { # $1 = mínimo, ex. 2.43
  local g
  g=$(glibc_ver)
  [ -n "$g" ] && [ "$(printf '%s\n%s\n' "$1" "$g" | sort -V | head -1)" = "$1" ]
}
soname_missing_in() { # $1 binário  $2 trecho do soname (libxml2.so.2)
  [ -f "$1" ] || return 1
  ldd "$1" 2>/dev/null | grep -F "$2" | grep -q 'not found'
}
any_soname_missing() { # $1 soname — php, fpm, nginx e extensões
  local b
  for b in "$PHP_BIN" "$FPM_BIN" "$XUI"/bin/nginx/sbin/nginx "$XUI"/bin/nginx_rtmp/sbin/nginx_rtmp \
           "$XUI"/bin/php/lib/php/extensions/*/*.so; do
    soname_missing_in "$b" "$1" && return 0
  done
  return 1
}
# Ubuntu 26 (glibc ≥ 2.43): o caminho de antes (libs isoladas, nginx 1.30.8, ffmpeg 4.4.9).
# Ubuntu 20: essas peças já existem ou não rodam; o script segue sem elas.
NEW_STACK=0
glibc_at_least "$FFMPEG_GLIBC_MIN" && NEW_STACK=1
UBUNTU_VER=$(sed -n 's/^VERSION_ID="\([0-9.]*\)".*/\1/p' /etc/os-release 2>/dev/null | head -1 || true)
log "Ubuntu ${UBUNTU_VER:-?}, glibc $(glibc_ver)."

# 1) Dependências comuns disponíveis no apt — só as que faltam
export DEBIAN_FRONTEND=noninteractive
todo=()
for p in curl libcurl4t64:libcurl4 libpng16-16t64:libpng16-16 libjpeg-turbo8 libfreetype6 libxslt1.1 zlib1g liblzma5; do
  found=0
  for alt in ${p//:/ }; do
    pkg_installed "$alt" && { found=1; break; }
  done
  [ $found = 1 ] || todo+=("$p")
done
if [ ${#todo[@]} -eq 0 ]; then
  log "Dependências do apt já instaladas."
else
  log "Instalando dependências que faltam: ${todo[*]}"
  apt-get update -qq || warn "apt-get update falhou, continuando."
  for p in "${todo[@]}"; do
    ok=0
    for alt in ${p//:/ }; do
      apt-get install -y -qq "$alt" >/dev/null 2>&1 && { ok=1; break; }
    done
    [ $ok = 1 ] || warn "Não consegui instalar $p (pode já existir com outro nome)."
  done
fi

# 2) libxml2.so.2 + libicu74.
#    Ubuntu 26: instala os dois em /opt/xui-libs, como antes.
#    Ubuntu 20: só se o ldd não resolver. Lá o sistema já tem libxml2.so.2.
NEED_XML=0; NEED_ICU=0
if [ "$NEW_STACK" = 1 ]; then
  NEED_XML=1; NEED_ICU=1
else
  any_soname_missing 'libxml2.so.2' && NEED_XML=1
  any_soname_missing 'libicuuc.so.74' && NEED_ICU=1
  [ "$NEED_XML" = 1 ] && NEED_ICU=1
fi
if [ "$NEED_XML" = 0 ] && [ "$NEED_ICU" = 0 ]; then
  log "libxml2.so.2 e ICU já resolvem no sistema. libxml2/libicu74 não serão instalados."
else
  mkdir -p "$LIBDIR"
  if [ "$NEED_XML" = 1 ] && [ ! -e "$LIBDIR/libxml2.so.2" ]; then
    XML_DEB=$(latest_deb libx/libxml2 'libxml2_2\.9\.14\+dfsg-1\.3ubuntu3[^"]*_amd64\.deb' "$FALLBACK_LIBXML2")
    log "Baixando $XML_DEB (libxml2.so.2 não resolve no sistema)..."
    fetch_deb libx/libxml2 "$XML_DEB"
    mkdir -p "$TMP/x"
    dpkg-deb -x "$TMP/$XML_DEB" "$TMP/x"
    cp -a "$TMP"/x/usr/lib/x86_64-linux-gnu/libxml2.so.2* "$LIBDIR/"
    NEED_LD=1; NEED_RESTART=1
  elif [ "$NEED_XML" = 1 ]; then
    log "libxml2.so.2 já presente em $LIBDIR."
  fi
  if [ "$NEED_ICU" = 1 ] && [ ! -e "$LIBDIR/libicuuc.so.74" ]; then
    ICU_DEB=$(latest_deb i/icu 'libicu74_74\.2-1ubuntu3[^"]*_amd64\.deb' "$FALLBACK_ICU")
    log "Baixando $ICU_DEB..."
    fetch_deb i/icu "$ICU_DEB"
    mkdir -p "$TMP/x"
    dpkg-deb -x "$TMP/$ICU_DEB" "$TMP/x"
    cp -a "$TMP"/x/usr/lib/x86_64-linux-gnu/libicu*.so.74* "$LIBDIR/"
    NEED_LD=1; NEED_RESTART=1
  elif [ "$NEED_ICU" = 1 ]; then
    log "libicu74 já presente em $LIBDIR."
  fi
  if [ ! -f /etc/ld.so.conf.d/xui-libs.conf ] || [ "$(cat /etc/ld.so.conf.d/xui-libs.conf)" != "$LIBDIR" ]; then
    echo "$LIBDIR" > /etc/ld.so.conf.d/xui-libs.conf
    NEED_LD=1; NEED_RESTART=1
  fi
fi

# 3) libssl1.1 (OpenSSL 1.1, do Ubuntu 20.04)
[ $NEED_LD = 1 ] && ldconfig
# sem grep -q: com pipefail o -q mata o ldconfig por SIGPIPE e a lib "some"
if ldconfig -p | grep 'libssl.so.1.1 ' >/dev/null; then
  log "libssl.so.1.1 já presente."
else
  SSL_DEB=$(latest_deb o/openssl 'libssl1\.1_1\.1\.1f-1ubuntu2[^"]*_amd64\.deb' "$FALLBACK_SSL")
  log "Instalando $SSL_DEB..."
  fetch_deb o/openssl "$SSL_DEB"
  dpkg -i "$TMP/$SSL_DEB" >/dev/null || die "Falha ao instalar libssl1.1"
  NEED_LD=1; NEED_RESTART=1
fi

[ $NEED_LD = 1 ] && ldconfig

# 4) Verificação
missing=0
for b in "$PHP_BIN" "$FPM_BIN" "$XUI"/bin/nginx/sbin/nginx "$XUI"/bin/nginx_rtmp/sbin/nginx_rtmp \
         "$XUI"/bin/php/lib/php/extensions/*/*.so; do
  [ -f "$b" ] || continue
  nf=$(ldd "$b" 2>/dev/null | grep 'not found' || true)
  [ -n "$nf" ] && { warn "Faltando em $b:"; echo "$nf"; missing=1; }
done
[ $missing = 0 ] || die "Ainda há bibliotecas faltando (veja acima)."

"$PHP_BIN" -v | head -1 || die "PHP do XUI ainda não executa."
( cd "$TMP" && "$PHP_BIN" -r '$d=new DOMDocument; $d->loadXML("<a>ok</a>"); exit($d->documentElement->nodeValue==="ok"?0:1);' ) \
  || die "Teste de XML no PHP falhou."
log "PHP do XUI OK."

# 5) Remove Apache2 e PHP do sistema que o instalador do XUI puxa via "php-ssh2".
#    O Apache ocupa a porta 80 e impede o nginx do XUI de subir (painel/lives param).
#    O XUI usa só o próprio PHP (/home/xui/bin/php), não o do sistema.
pkgs=$(dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
       | awk '$NF=="installed" && $1 ~ /^(apache2|libapache2-mod-php|php)/ {print $1}' | tr '\n' ' ')
if [ -n "$pkgs" ]; then
  log "Removendo Apache/PHP do sistema: $pkgs"
  systemctl stop apache2 2>/dev/null || true
  apt-get purge -y -qq $pkgs >/dev/null 2>&1 || warn "Falha ao remover alguns pacotes: $pkgs"
  apt-get autoremove -y -qq >/dev/null 2>&1 || true
  NEED_RESTART=1
else
  log "Apache/PHP do sistema já ausentes."
fi

# 6) Patch de Redis no streaming.php: cada bloco MULTI/EXEC passa a ir num pipeline,
#    ou seja, um único envio ao Redis do servidor principal em vez de um por comando.
#    multi()  -> multi(Redis::PIPELINE)->multi()     exec() -> exec()->exec()
#    O PHP-FPM recarrega o arquivo sozinho em até ~20s (não precisa reiniciar).
SP=$XUI/includes/streaming.php
if [ $REDIS_PATCH = 1 ] && [ -f "$SP" ]; then
  if grep -q 'multi(Redis::PIPELINE)->multi()' "$SP"; then
    log "Patch de Redis já aplicado em $SP."
  else
    n_multi=$(grep -o 'self::\$redis->multi()' "$SP" | wc -l)
    n_exec=$(grep -o -- '->exec()' "$SP" | wc -l)
    if [ "$n_multi" -eq 0 ] || [ "$n_multi" -ne "$n_exec" ]; then
      warn "streaming.php diferente do esperado (multi=$n_multi, exec=$n_exec). Patch de Redis NÃO aplicado."
    else
      BK=/root/streaming.php.antes-do-bloco
      [ -e "$BK" ] && BK=$BK.$(date +%s)
      cp -p "$SP" "$BK"
      chmod u+w "$SP"
      sed -i 's/self::\$redis->multi()/self::$redis->multi(Redis::PIPELINE)->multi()/g; s/->exec()/->exec()->exec()/g' "$SP"
      chown xui:xui "$SP"; chmod 550 "$SP"
      if "$PHP_BIN" -n -l "$SP" >/dev/null 2>&1; then
        log "Patch de Redis aplicado em $SP ($n_multi blocos). Backup: $BK"
      else
        cp -p "$BK" "$SP"
        warn "Erro de sintaxe após o patch — streaming.php restaurado do backup."
      fi
    fi
  fi
fi


# 7) Correções opcionais do serviço
if [ $FIX_SERVICE = 1 ]; then
  SVC_BK=""
  svc_backup() { [ -n "$SVC_BK" ] || { SVC_BK="$XUI/service.bak.$(date +%s)"; cp -a "$XUI/service" "$SVC_BK"; }; }
  # "[ ... ]]" -> "[ ... ]" (aparece na linha 6 e em reload())
  if grep -qE '^\s*if \[ [^]]*\]\]' "$XUI/service" 2>/dev/null; then
    svc_backup
    sed -i -E 's/^(\s*if \[ [^]]*)\]\]/\1]/' "$XUI/service"
    log "Corrigido '[ ... ]]' em $XUI/service (backup: $SVC_BK)."
    NEED_RESTART=1
  fi
  # Desativa o nginx_rtmp: comenta a linha que o inicia em start()
  if [ $DISABLE_RTMP = 1 ] && grep -qE '^\s*sudo -u xui \$SCRIPT/bin/nginx_rtmp/sbin/nginx_rtmp >/dev/null' "$XUI/service" 2>/dev/null; then
    svc_backup
    sed -i -E 's|^(\s*)(sudo -u xui \$SCRIPT/bin/nginx_rtmp/sbin/nginx_rtmp >/dev/null.*)$|\1#\2|' "$XUI/service"
    log "nginx_rtmp desativado em $XUI/service (linha comentada, backup: $SVC_BK)."
    NEED_RESTART=1
  fi
  sh -n "$XUI/service" || { [ -n "$SVC_BK" ] && cp -a "$SVC_BK" "$XUI/service"; die "$XUI/service ficou com erro de sintaxe — restaurado do backup."; }
  UNIT=/etc/systemd/system/xuione.service
  if [ -f "$UNIT" ] && grep -q '^ExecRestart=' "$UNIT"; then
    if [ -L "$UNIT" ]; then UNIT=$(readlink -f "$UNIT"); fi
    cp -a "$UNIT" "$UNIT.bak.$(date +%s)"
    sed -i '/^ExecRestart=/d' "$UNIT"
    systemctl daemon-reload
    log "Removida a chave ExecRestart de $UNIT (backup criado)."
    NEED_RESTART=1
  fi
  if [ -f "$UNIT" ] && [ -x "$(readlink -f "$UNIT")" ]; then
    chmod 644 "$(readlink -f "$UNIT")"
    systemctl daemon-reload
    log "Removida a permissão de execução de $UNIT (agora 644)."
    NEED_RESTART=1
  fi
fi

# 7b) Troca o nginx embutido. A escolha (Lua ou o normal) foi feita no começo.
#     Um ou o outro. O binário antigo vira nginx_bk. O processo no ar só passa a
#     usar o novo no restart do final (ou no próximo start, com --no-restart).
#     Obs.: o nginx do XUI dá segfault se rodado como root — sempre usar "sudo -u xui".
NGX=$XUI/bin/nginx/sbin/nginx
NGX_SBIN=$(dirname "$NGX")
NGX_CONF=$XUI/bin/nginx/conf/nginx.conf
nginx_ver() { sudo -u xui "$NGX" -v 2>&1 || true; }
nginx_has_lua() { sudo -u xui "$NGX" -V 2>&1 | grep -i 'lua' >/dev/null; }
if [ $NGINX_UPGRADE = 1 ] && [ -e "$NGX" ]; then
  log "nginx antes: $(nginx_ver)"
  _same=0
  if nginx_ver | grep -Eq "nginx/${NGINX_VER//./\\.}([^0-9]|$)"; then
    if [ "$NGINX_LUA" = 1 ] && nginx_has_lua && [ -d "$NGX_SBIN/lualib" ]; then _same=1
    elif [ "$NGINX_LUA" = 0 ] && ! nginx_has_lua; then _same=1
    fi
  fi
  if [ "$_same" = 1 ]; then
    if [ "$NGINX_LUA" = 1 ]; then log "nginx com Lua já é $NGINX_VER."
    else log "nginx já é $NGINX_VER."
    fi
  else
    # mktemp -d cria o diretório com 700 (root); o usuário xui precisa atravessá-lo
    # para executar o teste "sudo -u xui ... -v" abaixo.
    chmod 711 "$TMP"
    curl -fsS --max-time 120 -o "$TMP/nginx_$NGINX_VER" "$NGINX_GET" \
      || die "Falha ao baixar nginx de $NGINX_GET"
    cmp -s <(printf '\177ELF') <(head -c 4 "$TMP/nginx_$NGINX_VER") \
      || die "O download não é um binário ELF."
    if [ "$NGINX_LUA" = 1 ]; then
      curl -fsS --max-time 120 -o "$TMP/lualib.tar.gz" "$NGINX_LUALIB_URL" \
        || die "Falha ao baixar lualib de $NGINX_LUALIB_URL"
      tar -tzf "$TMP/lualib.tar.gz" | grep '^lualib/' >/dev/null \
        || die "lualib.tar.gz não contém o diretório lualib/."
    fi
    chmod 550 "$TMP/nginx_$NGINX_VER"
    chmod +x "$TMP/nginx_$NGINX_VER"
    chown xui:xui "$TMP/nginx_$NGINX_VER"
    if ! sudo -u xui "$TMP/nginx_$NGINX_VER" -v >/dev/null 2>&1; then
      warn "Saída do teste do nginx baixado:"
      sudo -u xui "$TMP/nginx_$NGINX_VER" -v 2>&1 | tail -5 || true
      if [ "$NEW_STACK" = 1 ]; then
        die "O nginx baixado não executa. O binário atual foi mantido."
      fi
      warn "nginx $NGINX_VER não executa neste sistema. O binário atual foi mantido."
    else
      mv -f "$NGX" "$NGX_SBIN/nginx_bk"
      mv "$TMP/nginx_$NGINX_VER" "$NGX"
      if [ "$NGINX_LUA" = 1 ]; then
        if ! tar -C "$NGX_SBIN" -xzf "$TMP/lualib.tar.gz"; then
          mv -f "$NGX_SBIN/nginx_bk" "$NGX"
          die "lualib não extraiu. O nginx anterior foi restaurado."
        fi
        chown -R xui:xui "$NGX" "$NGX_SBIN/lualib"
        log "nginx com Lua trocado. Agora: $(nginx_ver) (backup: $NGX_SBIN/nginx_bk, libs: $NGX_SBIN/lualib)"
      else
        chown xui:xui "$NGX"
        log "nginx trocado. Agora: $(nginx_ver) (backup: $NGX_SBIN/nginx_bk)"
      fi
      NEED_RESTART=1
      if [ $RESTART = 0 ]; then
        warn "xuione não será reiniciado (--no-restart): o nginx em execução continua o antigo até o próximo start."
      fi
    fi
  fi
  unset _same
fi

# 7b2) Tira o QUIC/HTTP/3 antes de qualquer "nginx -t" abaixo e, havendo SSL
#      (listen ... ssl), liga o HTTP/2 se ainda não estiver ligado.
remove_quic || true
if [ $SSL = 1 ] && enable_http2; then NEED_RESTART=1; fi

# 7c) nginx: worker_cpu_affinity auto (fixa cada worker num núcleo da CPU)
if [ $CPU_AFFINITY = 1 ] && [ -f "$NGX_CONF" ]; then
  if grep -qE '^\s*worker_cpu_affinity\s' "$NGX_CONF"; then
    log "worker_cpu_affinity já presente em $NGX_CONF."
  elif ! grep -qE '^\s*worker_processes\s' "$NGX_CONF"; then
    warn "worker_processes não encontrado em $NGX_CONF — worker_cpu_affinity NÃO adicionado."
  else
    NGX_BK="$NGX_CONF.bak.$(date +%s)"
    cp -a "$NGX_CONF" "$NGX_BK"
    mode=$(stat -c %a "$NGX_CONF")
    chmod u+w "$NGX_CONF"
    sed -i -E '0,/^\s*worker_processes\s.*$/s//&\nworker_cpu_affinity auto;/' "$NGX_CONF"
    chmod "$mode" "$NGX_CONF"; chown xui:xui "$NGX_CONF"
    if sudo -u xui "$NGX" -t -c "$NGX_CONF" >/dev/null 2>&1; then
      log "worker_cpu_affinity auto adicionado em $NGX_CONF (nginx -t OK, backup: $NGX_BK)."
      NEED_RESTART=1
      # Se não for reiniciar o XUI, recarrega o nginx agora
      if [ $RESTART = 0 ] && pgrep -u xui -f 'nginx: master' >/dev/null; then
        sudo -u xui "$NGX" -s reload && log "nginx recarregado."
      fi
    else
      cp -a "$NGX_BK" "$NGX_CONF"
      warn "nginx -t falhou com worker_cpu_affinity — $NGX_CONF restaurado do backup:"
      sudo -u xui "$NGX" -t -c "$NGX_CONF" 2>&1 | tail -3 || true
    fi
  fi
fi

# 7d) ffmpeg/ffprobe.
#     4.0: baixa de /home/xui/www/ffmpeg_bin/4.0 e lê a versão. Se a pasta 4.0
#     local não tiver essa versão (arquivo diferente ou ausente), recoloca
#     a cópia certa. Vale em qualquer Ubuntu.
#     4.3 e 4.4: no Ubuntu 26 (glibc ≥ 2.43) recebem o 4.4.9 de
#     /home/xui/www/ffmpeg_bin/4.4. A pasta 4.0 não recebe o 4.4.9.
#     No Ubuntu 20 o 4.4.9 não roda; essas duas pastas ficam como estão.
if [ $FFMPEG_UPGRADE = 1 ]; then
  if [ ! -d "$FFMPEG_BIN" ]; then
    warn "ffmpeg_bin não encontrado em $FFMPEG_BIN — ffmpeg NÃO instalado."
  else
    _ok40=1
    log "Conferindo ffmpeg/ffprobe 4.0 com $FFMPEG_SRC/4.0."
    if ! curl -fsS --max-time 180 -o "$TMP/ffmpeg.40" "$FFMPEG40_URL"; then
      warn "Falha ao baixar $FFMPEG40_URL — 4.0 NÃO alterado."
      _ok40=0
    elif ! curl -fsS --max-time 180 -o "$TMP/ffprobe.40" "$FFPROBE40_URL"; then
      warn "Falha ao baixar $FFPROBE40_URL — 4.0 NÃO alterado."
      _ok40=0
    else
      for _f in ffmpeg ffprobe; do
        if ! cmp -s <(printf '\177ELF') <(head -c 4 "$TMP/$_f.40"); then
          warn "O download de $_f 4.0 não é um binário ELF — 4.0 NÃO alterado."
          _ok40=0; break
        fi
        chmod 755 "$TMP/$_f.40"
      done
    fi
    if [ "$_ok40" = 1 ]; then
      _chg40=0
      _ref_ver=$("$TMP/ffmpeg.40" -hide_banner -version 2>/dev/null | awk 'NR==1{print $3}' || true)
      _loc_ver=$(sudo -u xui "$FFMPEG_BIN/4.0/ffmpeg" -hide_banner -version 2>/dev/null | awk 'NR==1{print $3}' || true)
      mkdir -p "$FFMPEG_BIN/4.0"
      chown xui:xui "$FFMPEG_BIN/4.0"
      for _f in ffmpeg ffprobe; do
        if [ -f "$FFMPEG_BIN/4.0/$_f" ] && cmp -s "$TMP/$_f.40" "$FFMPEG_BIN/4.0/$_f"; then
          continue
        fi
        _chg40=1
      done
      if [ -n "$_ref_ver" ] && [ "$_loc_ver" != "$_ref_ver" ]; then
        log "4.0 local é ${_loc_ver:-inexistente}; a versão certa é $_ref_ver."
        _chg40=1
      fi
      if [ "$_chg40" = 0 ]; then
        log "ffmpeg/ffprobe 4.0 já são a versão certa ($_ref_ver)."
      else
        if [ -e "$FFMPEG_BIN/4.0/ffmpeg" ] || [ -e "$FFMPEG_BIN/4.0/ffprobe" ]; then
          _bk=/root/xui_ffmpeg_4.0_backup_$(date +%Y%m%d_%H%M%S)
          cp -a "$FFMPEG_BIN/4.0" "$_bk"
          log "Backup do ffmpeg 4.0 em $_bk."
        fi
        for _f in ffmpeg ffprobe; do
          install -o xui -g xui -m 0551 "$TMP/$_f.40" "$FFMPEG_BIN/4.0/$_f.new"
          mv -f "$FFMPEG_BIN/4.0/$_f.new" "$FFMPEG_BIN/4.0/$_f"
        done
        log "ffmpeg 4.0 recolocado: $(sudo -u xui "$FFMPEG_BIN/4.0/ffmpeg" -hide_banner -version 2>/dev/null | head -1 | cut -d' ' -f1-3) / $(sudo -u xui "$FFMPEG_BIN/4.0/ffprobe" -hide_banner -version 2>/dev/null | head -1 | cut -d' ' -f1-3)"
        NEED_RESTART=1
      fi
    fi

    if [ "$NEW_STACK" != 1 ]; then
      log "glibc $(glibc_ver) < $FFMPEG_GLIBC_MIN — ffmpeg $FFMPEG_VER fica de fora das pastas 4.3/4.4. O atual permanece."
    else
      _already=1; _any=0
      for _v in 4.3 4.4; do
        [ -d "$FFMPEG_BIN/$_v" ] || continue
        _any=1
        for _f in ffmpeg ffprobe; do
          _ver=$(sudo -u xui "$FFMPEG_BIN/$_v/$_f" -hide_banner -version 2>/dev/null | head -1 || true)
          echo "$_ver" | grep -qE "(^| )n?${FFMPEG_VER//./\\.}([^0-9]|$)" || { _already=0; break 2; }
        done
      done
      if [ $_any = 0 ]; then
        warn "nenhuma pasta 4.3/4.4 em $FFMPEG_BIN — ffmpeg $FFMPEG_VER NÃO instalado."
      elif [ $_already = 1 ]; then
        log "ffmpeg/ffprobe 4.3 e 4.4 já são $FFMPEG_VER."
      else
        log "Baixando ffmpeg/ffprobe $FFMPEG_VER de $FFMPEG_SRC/4.4..."
        if ! curl -fsS --max-time 180 -o "$TMP/ffmpeg" "$FFMPEG_URL"; then
          warn "Falha ao baixar $FFMPEG_URL — pastas 4.3/4.4 NÃO alteradas."
        elif ! curl -fsS --max-time 180 -o "$TMP/ffprobe" "$FFPROBE_URL"; then
          warn "Falha ao baixar $FFPROBE_URL — pastas 4.3/4.4 NÃO alteradas."
        else
          _ok=1
          for _f in ffmpeg ffprobe; do
            if ! cmp -s <(printf '\177ELF') <(head -c 4 "$TMP/$_f"); then
              warn "O download de $_f não é um binário ELF — pastas 4.3/4.4 NÃO alteradas."
              _ok=0; break
            fi
            chmod 755 "$TMP/$_f"
          done
          if [ $_ok = 1 ]; then
            log "Instalando dependências do ffmpeg..."
            apt-get update -qq || warn "apt-get update falhou, continuando."
            apt-get install -y -qq --no-install-recommends libass9 libfdk-aac2 libmp3lame0 libopencore-amrnb0 \
              libopencore-amrwb0 libopenjp2-7 libopus0 librtmp1 libspeex1 libsrt1.5-openssl libsvtav1enc2 \
              libtheoradec2 libtheoraenc2 libvidstab1.1 libvorbisenc2 libwebpmux3 libx264-165 libxvidcore4 \
              libxml2-16 libnuma1 libfontconfig1 libfribidi0 libgomp1 >/dev/null \
              || warn "algumas libs do ffmpeg podem ter faltado; seguindo com a verificação."
            for _f in ffmpeg ffprobe; do
              _miss=$(ldd "$TMP/$_f" 2>/dev/null | grep 'not found' || true)
              if [ -n "$_miss" ]; then
                warn "Bibliotecas faltando para $_f — pastas 4.3/4.4 NÃO alteradas:"
                echo "$_miss"
                _ok=0; break
              fi
              if ! "$TMP/$_f" -hide_banner -version >/dev/null 2>&1; then
                warn "$_f baixado não executa (glibc/libs) — pastas 4.3/4.4 NÃO alteradas."
                _ok=0; break
              fi
            done
          fi
          if [ $_ok = 1 ]; then
            _bk=/root/xui_ffmpeg_4.3_4.4_backup_$(date +%Y%m%d_%H%M%S)
            mkdir -p "$_bk"
            for _v in 4.3 4.4; do
              [ -d "$FFMPEG_BIN/$_v" ] || continue
              cp -a "$FFMPEG_BIN/$_v" "$_bk/"
            done
            log "Backup do ffmpeg 4.3/4.4 em $_bk."
            chmod 711 "$TMP"
            for _v in 4.3 4.4; do
              [ -d "$FFMPEG_BIN/$_v" ] || continue
              for _f in ffmpeg ffprobe; do
                install -o xui -g xui -m 0551 "$TMP/$_f" "$FFMPEG_BIN/$_v/$_f.new"
                mv -f "$FFMPEG_BIN/$_v/$_f.new" "$FFMPEG_BIN/$_v/$_f"
              done
              log "  $_v: $(sudo -u xui "$FFMPEG_BIN/$_v/ffmpeg" -hide_banner -version 2>/dev/null | head -1 | cut -d' ' -f1-3) / $(sudo -u xui "$FFMPEG_BIN/$_v/ffprobe" -hide_banner -version 2>/dev/null | head -1 | cut -d' ' -f1-3)"
            done
            NEED_RESTART=1
            if [ $RESTART = 0 ]; then
              warn "xuione não será reiniciado (--no-restart): os canais só usam o novo ffmpeg depois do próximo start."
            fi
          fi
        fi
      fi
    fi
    unset _ok40 _chg40 _ref_ver _loc_ver _already _any _v _f _ver _miss _bk _ok
  fi
fi

# 7e) llod.php corrigido: mata LLOD órfãos e sai quando o monitor some.
#     Sem pergunta. Baixa de $LLOD_URL. Roda imediatamente antes do reinício do xuione.
#     Backup em $LLOD_BK (llod.php.orig nunca sobrescrito).
if [ $LLOD_PATCH = 1 ]; then
  if [ ! -f "$LLOD_TARGET" ]; then
    warn "llod.php não encontrado em $LLOD_TARGET — patch NÃO aplicado."
  elif grep -aq "$LLOD_MARK" "$LLOD_TARGET" 2>/dev/null; then
    log "Patch do llod.php já aplicado."
  else
    _llod_php=$PHP_BIN
    [ -x "$XUI/bin/php/bin/php_7.4" ] && _llod_php=$XUI/bin/php/bin/php_7.4
    _sha=$(sha256sum < "$LLOD_TARGET" | cut -d' ' -f1)
    if [ "$_sha" != "$LLOD_ORIG_SHA" ] && [ "$LLOD_FORCE" != 1 ]; then
      warn "llod.php diferente do original testado (outra versão do XUI?). Patch NÃO aplicado."
      warn "Para forçar: $0 --force-llod"
    else
      mkdir -p "$LLOD_BK"; chmod 700 "$LLOD_BK"
      if [ ! -f "$LLOD_BK/llod.php.orig" ]; then
        cp -p "$LLOD_TARGET" "$LLOD_BK/llod.php.orig"
      fi
      if [ ! -s "$LLOD_BK/llod.php.orig" ]; then
        warn "Backup do llod.php original falhou — nada foi alterado."
      elif ! curl -fsS --max-time 120 -o "$TMP/llod.php.new" "$LLOD_URL"; then
        warn "Falha ao baixar $LLOD_URL — llod.php NÃO instalado."
      else
        _new_sha=$(sha256sum < "$TMP/llod.php.new" | cut -d' ' -f1)
        if [ "$_new_sha" != "$LLOD_FIXED_SHA" ]; then
          warn "SHA do llod.php baixado não confere ($_new_sha) — nada foi alterado."
        elif ! grep -aq "$LLOD_MARK" "$TMP/llod.php.new" 2>/dev/null; then
          warn "Download de llod.php sem a marca da versão corrigida — nada foi alterado."
        elif ! "$_llod_php" -l "$TMP/llod.php.new" >/dev/null 2>&1; then
          warn "llod.php baixado não passou no lint do PHP — nada foi alterado."
        else
          cp -p "$LLOD_TARGET" "$LLOD_BK/llod.php.$(date +%F-%H%M%S)"
          _tmp="$LLOD_TARGET.tmp.$$"
          cp "$TMP/llod.php.new" "$_tmp"
          chown xui:xui "$_tmp"; chmod 550 "$_tmp"
          mv -f "$_tmp" "$LLOD_TARGET"
          date +%s > "$LLOD_STAMP"
          log "llod.php corrigido instalado de $LLOD_URL (backup: $LLOD_BK/llod.php.orig). Rollback: $0 --llod-rollback"
          NEED_RESTART=1
        fi
      fi
    fi
    unset _llod_php _sha _new_sha _tmp
  fi
fi

# 7f) IPv6 no nginx, por padrão: ports/ipv6.conf com listen [::]:porta.
#     Antes, se o servidor tem IPv6, saem as travas (disable_ipv6=1, GRUB,
#     modprobe) e o netplan apply sobe os endereços.
#     Arquivo separado para o XUI não apagar ao reescrever http.conf/https.conf.
enable_nginx_ipv6 || true

# 8) Não reinicia aqui. O certificado entra depois; se o xuione reiniciar antes,
#    o SSL não fica ativo. Só inicia se estiver parado, para a porta 80 responder.
if [ $RESTART = 1 ] && systemctl list-unit-files xuione.service >/dev/null 2>&1; then
  if ! systemctl is-active --quiet xuione; then
    log "xuione parado — iniciando para o certificado. O restart fica para o final."
    systemctl start xuione
    xui_wait
  else
    log "xuione segue no ar. O restart fica para o final, depois do certificado."
  fi
fi

# 9) heartbeat.php do balanceador em /home/xui/www/
#    Só grava de novo se o arquivo não existir ou se HEARTBEAT_PROTOCOL_VERSION
#    for diferente da do GitHub. O download serve para ler a versão remota.
HB_URL=https://raw.githubusercontent.com/playfast-server/installbalance/refs/heads/main/heartbeat.php
HB=$XUI/www/heartbeat.php
hb_ver() { sed -n "s/^const HEARTBEAT_PROTOCOL_VERSION = '\\([^']*\\)';/\\1/p" "$1"; }
mkdir -p "$XUI/www"
local_ver=""
[ -f "$HB" ] && local_ver=$(hb_ver "$HB")
curl -fsS --max-time 60 -o "$TMP/heartbeat.php" "$HB_URL" \
  || die "Falha ao baixar heartbeat.php de $HB_URL"
grep -q '^<?' "$TMP/heartbeat.php" \
  || die "O download de heartbeat.php não parece PHP. Arquivo atual mantido."
remote_ver=$(hb_ver "$TMP/heartbeat.php")
if [ -f "$HB" ] && [ -n "$local_ver" ] && [ "$local_ver" = "$remote_ver" ]; then
  log "heartbeat.php já está na versão $local_ver (igual ao GitHub)."
elif [ -f "$HB" ] && cmp -s "$HB" "$TMP/heartbeat.php"; then
  log "heartbeat.php já é igual ao do GitHub."
else
  mv -f "$TMP/heartbeat.php" "$HB"
  chown xui:xui "$HB"
  chmod 644 "$HB"
  log "heartbeat.php atualizado para ${remote_ver:-desconhecida} em $HB (xui:xui, 644)."
fi

# 10) logrotate do php-fpm.log. copytruncate não precisa de sinal no PHP-FPM,
#     então não entra no NEED_RESTART. Só grava se o arquivo ainda não for este.
LR=/etc/logrotate.d/xui-php-fpm
LR_BODY="$XUI/bin/php/var/log/php-fpm.log {
  daily
  rotate 3
  compress
  missingok
  notifempty
  copytruncate
}
"
if [ -f "$LR" ] && [ "$(cat "$LR")" = "$LR_BODY" ]; then
  log "logrotate do php-fpm já configurado em $LR."
else
  printf '%s' "$LR_BODY" > "$LR"
  chmod 644 "$LR"
  log "logrotate do php-fpm gravado em $LR."
fi

# 11) fail2ban só no SSH. Não altera o sshd nem o login de root.
#     O host do MySQL é o "hostname" do config.ini DESTA máquina. Esse IP
#     entra no ignoreip para nunca ser banido. Não reinicia o xuione.
XUI_CFG=$XUI/config/config.ini
[ -f "$XUI_CFG" ] || die "config.ini do XUI não encontrado em $XUI_CFG"
MYSQL_HOST=$(sed -n 's/^[[:space:]]*hostname[[:space:]]*=[[:space:]]*//p' "$XUI_CFG" | head -n 1 | tr -d "[:space:]\"'")
[ -n "$MYSQL_HOST" ] || die "hostname vazio em $XUI_CFG — fail2ban não foi ativado."
MYSQL_IP=""
case "$MYSQL_HOST" in
  localhost|127.0.0.1|::1) ;;
  *.*.*.*)
    if [[ "$MYSQL_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      MYSQL_IP=$MYSQL_HOST
    fi
    ;;
esac
if [ -z "$MYSQL_IP" ] && [ "$MYSQL_HOST" != "localhost" ] && [ "$MYSQL_HOST" != "127.0.0.1" ] && [ "$MYSQL_HOST" != "::1" ]; then
  MYSQL_IP=$(getent ahostsv4 "$MYSQL_HOST" | awk '{print $1; exit}' || true)
  [ -n "$MYSQL_IP" ] || die "Não resolvi o MySQL '$MYSQL_HOST' desta máquina. Fail2ban não foi ativado."
fi
if [ -n "$MYSQL_IP" ] && [ "$MYSQL_IP" != "127.0.0.1" ]; then
  F2B_IGNORE="127.0.0.1/8 $MYSQL_IP"
  log "MySQL desta máquina: $MYSQL_HOST -> $MYSQL_IP (não será banido)."
else
  F2B_IGNORE="127.0.0.1/8"
  log "MySQL desta máquina é local ($MYSQL_HOST). ignoreip fica em 127.0.0.1/8."
fi
F2B_JAIL=/etc/fail2ban/jail.d/sshd.local
F2B_BODY="[sshd]
enabled = true
maxretry = 5
bantime = 1h
ignoreip = $F2B_IGNORE
"
if pkg_installed fail2ban; then
  log "fail2ban já instalado."
else
  log "Instalando fail2ban..."
  apt-get update -qq || warn "apt-get update falhou, continuando."
  apt-get install -y -qq fail2ban >/dev/null || die "Falha ao instalar fail2ban"
fi
f2b_changed=0
if [ -f "$F2B_JAIL" ] && [ "$(cat "$F2B_JAIL")" = "$F2B_BODY" ]; then
  log "Jail sshd já configurada. ignoreip = $F2B_IGNORE"
else
  mkdir -p /etc/fail2ban/jail.d
  printf '%s' "$F2B_BODY" > "$F2B_JAIL"
  chmod 644 "$F2B_JAIL"
  f2b_changed=1
  log "Jail sshd gravada em $F2B_JAIL. ignoreip = $F2B_IGNORE"
fi
if [ $f2b_changed = 1 ] || ! systemctl is-active --quiet fail2ban; then
  systemctl enable --now fail2ban
  fail2ban-client reload >/dev/null 2>&1 || true
fi
if fail2ban-client status sshd >/dev/null 2>&1; then
  log "fail2ban sshd ativo. $(fail2ban-client get sshd ignoreip | tr '\n' ' ')"
else
  warn "A jail sshd não respondeu. Veja: fail2ban-client status sshd"
fi

# 12) PATH do root: ~/.local/bin (idempotente — não duplica a linha)
LINE='export PATH="$HOME/.local/bin:$PATH"'
[ -f ~/.bashrc ] || touch ~/.bashrc
# Não fazer "source ~/.bashrc" aqui: com "set -u" o .bashrc aborta (PS1 indefinida) e,
# de qualquer forma, não altera o shell que chamou o script. Vale no próximo login.
if grep -qxF "$LINE" ~/.bashrc; then
  log "PATH já presente em ~/.bashrc."
else
  echo "$LINE" >> ~/.bashrc
  log "PATH adicionado em ~/.bashrc."
fi

fi   # fim da instalação; renew/status não passam daqui

# 13) Certificado por último, para uma falha aqui não impedir o que já rodou acima.
#     select_cert_ips / enable_nginx_ipv6 já definidos no início da instalação.

# A lista só aparece se IPv4 + até 3 IPv6 passarem de 25. IPv6 a mais não
# conta. A pessoa marca só IPv4; os 3 IPv6 entram sozinhos e são gravados
# junto, para o renew não perguntar. Linha vazia cancela o SSL.
prompt_ssl_ips_if_needed() {
    local -a all=() v4=() v6=() chosen=()
    local ans tok ip x n found dup take6 room4
    if [ -s "$IPLIST" ]; then
        mapfile -t all < <(compress_ips_keep_order < "$IPLIST")
    else
        mapfile -t all < <({ server_ips4; server_ips6; } | compress_ips_keep_order)
    fi
    for ip in "${all[@]+"${all[@]}"}"; do
        if [[ "$ip" == *:* ]]; then v6+=("$ip"); else v4+=("$ip"); fi
    done
    take6=${#v6[@]}
    [ "$take6" -gt "$SSL_MAX_IPV6" ] && take6=$SSL_MAX_IPV6
    room4=$((SSL_MAX_IPS - take6))
    [ $((${#v4[@]} + take6)) -gt "$SSL_MAX_IPS" ] || return 0
    if [ ! -r /dev/tty ]; then
        warn "há ${#v4[@]} IPv4 + $take6 IPv6; o certificado aceita no máximo $SSL_MAX_IPS. Sem terminal para escolher. SSL abortado."
        return 1
    fi
    echo
    if [ "$take6" -gt 0 ]; then
        echo "Há ${#v4[@]} IPv4. Os $take6 primeiros IPv6 entram sozinhos e ocupam vaga."
        echo "Escolha até $room4 IPv4. O certificado aceita no máximo $SSL_MAX_IPS no total."
    else
        echo "Há ${#v4[@]} IPv4. O certificado aceita no máximo $SSL_MAX_IPS."
        echo "Escolha até $room4."
    fi
    echo "Digite os números, separados por espaço ou vírgula. Linha vazia cancela o SSL."
    n=1
    for ip in "${v4[@]}"; do
        printf '  %3d) %s\n' "$n" "$ip"
        n=$((n + 1))
    done
    while true; do
        echo -n "Escolha: "
        if ! read -r ans </dev/tty; then
            warn "SSL abortado."
            return 1
        fi
        if [ -z "${ans//[[:space:]]/}" ]; then
            warn "Nenhum IP escolhido. SSL abortado."
            return 1
        fi
        chosen=()
        set -f
        for tok in ${ans//,/ }; do
            [ -n "$tok" ] || continue
            if [[ "$tok" =~ ^[0-9]+$ ]]; then
                if [ "$((10#$tok))" -lt 1 ] || [ "$((10#$tok))" -gt ${#v4[@]} ]; then
                    echo "Número $tok fora da lista. Tente de novo."
                    chosen=()
                    break
                fi
                ip="${v4[$((10#$tok - 1))]}"
            else
                ip=$(printf '%s\n' "$tok" | compress_ips_keep_order)
                if [ -z "$ip" ] || [[ "$ip" == *:* ]]; then
                    echo "Só dá para escolher IPv4. Tente de novo."
                    chosen=()
                    break
                fi
                found=0
                for x in "${v4[@]}"; do
                    [ "$x" = "$ip" ] && found=1 && break
                done
                if [ "$found" = 0 ]; then
                    echo "$ip não está na lista. Tente de novo."
                    chosen=()
                    break
                fi
            fi
            dup=0
            for x in "${chosen[@]+"${chosen[@]}"}"; do
                [ "$x" = "$ip" ] && dup=1 && break
            done
            [ "$dup" = 1 ] && continue
            chosen+=("$ip")
        done
        set +f
        [ ${#chosen[@]} -gt 0 ] || continue
        if [ ${#chosen[@]} -gt "$room4" ]; then
            if [ "$take6" -gt 0 ]; then
                echo "São ${#chosen[@]} IPv4; cabem $room4 porque $take6 IPv6 já entram. Tente de novo."
            else
                echo "São ${#chosen[@]} IPv4; o máximo é $room4. Tente de novo."
            fi
            continue
        fi
        mkdir -p "$(dirname "$IPLIST")"
        {
            printf '%s\n' "${chosen[@]}"
            if [ "$take6" -gt 0 ]; then printf '%s\n' "${v6[@]:0:$take6}"; fi
        } > "$IPLIST"
        SSL_WANT_READY=0
        log "SSL em ${#chosen[@]} IPv4 + $take6 IPv6, gravados em $IPLIST:"
        printf '    %s\n' "${chosen[@]}"
        if [ "$take6" -gt 0 ]; then printf '    %s\n' "${v6[@]:0:$take6}"; fi
        return 0
    done
}

# Preenche SSL_WANT com o que vai no certificado (ordenado, para comparar).
# Retorna 1 se houver mais de 25 IPv4 e ninguém tiver escolhido a lista.
collect_ssl_ips() {
    [ "$SSL_WANT_READY" = 1 ] && { [ "$SSL_ABORT" = 1 ] && return 1 || return 0; }
    SSL_ABORT=0
    if [ -s "$IPLIST" ]; then
        select_cert_ips < <(compress_ips_keep_order < "$IPLIST")
    else
        select_cert_ips < <({ server_ips4; server_ips6; } | compress_ips_keep_order)
    fi || {
        SSL_ABORT=1
        SSL_WANT=()
        SSL_WANT_READY=1
        return 1
    }
    if [ ${#SSL_WANT[@]} -gt 0 ]; then
        mapfile -t SSL_WANT < <(printf '%s\n' "${SSL_WANT[@]}" | normalize_ips)
    fi
    SSL_WANT_READY=1
    return 0
}

explain_ssl_limits() {
    local total=$((SSL_PICK4 + SSL_PICK6))
    log "Certificado: $SSL_PICK4 IPv4 + $SSL_PICK6 IPv6 = $total (máximo $SSL_MAX_IPS)."
    if [ ${#SSL_SKIP4[@]} -gt 0 ]; then
        warn "os $SSL_PICK6 IPv6 entram na conta dos $SSL_MAX_IPS; estes IPv4 ficam sem SSL:"
        printf '    %s\n' "${SSL_SKIP4[@]}"
    fi
    if [ ${#SSL_SKIP6[@]} -gt 0 ]; then
        warn "só os $SSL_MAX_IPV6 primeiros IPv6 entram no certificado; estes ficam sem SSL:"
        printf '    %s\n' "${SSL_SKIP6[@]}"
    fi
}

wanted_ips() {
    collect_ssl_ips || return 1
    [ ${#SSL_WANT[@]} -gt 0 ] && printf '%s\n' "${SSL_WANT[@]}"
}

cert_ips() {
    [ -f "$LIVE/cert.pem" ] || return 0
    openssl x509 -in "$LIVE/cert.pem" -noout -ext subjectAltName 2>/dev/null |
        { grep -oE 'IP Address:[^ ,]+' || true; } | sed 's/^IP Address://' | normalize_ips
}

# No final da execução: quais IPv6 estão de fato no certificado.
report_ssl_ipv6() {
    local -a on=()
    local ip
    if [ -f "$LIVE/cert.pem" ]; then
        while read -r ip; do
            [ -n "$ip" ] || continue
            [[ "$ip" == *:* ]] && on+=("$ip")
        done < <(cert_ips)
    fi
    if [ ${#on[@]} -eq 0 ]; then
        log "IPv6 com SSL: nenhum."
    else
        log "IPv6 com SSL (${#on[@]}):"
        printf '    %s\n' "${on[@]}"
    fi
}

has_ip_support() { [ -x "$1" ] && "$1" --help all 2>/dev/null | grep -- '--ip-address' >/dev/null; }

find_certbot() {
    local c
    for c in "$VENV/bin/certbot" /snap/bin/certbot; do
        if has_ip_support "$c"; then CERTBOT=$c; return 0; fi
    done
    return 1
}

install_certbot() {
    find_certbot && return 0
    if python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,10) else 1)' 2>/dev/null; then
        log "Instalando certbot com suporte a IP em $VENV ..."
        if ! python3 -m venv "$VENV" >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q python3-venv >/dev/null
            rm -rf "$VENV"; python3 -m venv "$VENV"
        fi
        "$VENV/bin/pip" -q install -U pip certbot
    else
        log "Python do sistema é antigo ($(python3 --version 2>&1)); instalando certbot via snap ..."
        if ! command -v snap >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null
            DEBIAN_FRONTEND=noninteractive apt-get install -y -q snapd >/dev/null
        fi
        snap install --classic certbot >/dev/null
    fi
    find_certbot || die "não foi possível instalar um certbot com suporte a certificado de IP."
}

# stdout = só os IPs que responderam. Avisos vão para stderr (o chamador captura o stdout).
check_ips() {
    local dir=$WEBROOT/.well-known/acme-challenge tok ok=() ip url got
    tok="xui-check-$$"
    mkdir -p "$dir"; echo "$tok" > "$dir/$tok"; chown -R xui:xui "$WEBROOT/.well-known"
    for ip in "$@"; do
        if [[ "$ip" == *:* ]]; then
            url="http://[$ip]/.well-known/acme-challenge/$tok"
            got=$(curl -g -6 -s -m 8 "$url" 2>/dev/null || true)
        else
            url="http://$ip/.well-known/acme-challenge/$tok"
            got=$(curl -s -m 8 "$url" 2>/dev/null || true)
        fi
        if [ "$got" = "$tok" ]; then
            ok+=("$ip")
        else
            warn "$ip não responde na porta 80 pelo nginx do XUI; ficará fora do certificado." >&2
        fi
    done
    rm -f "$dir/$tok"
    [ ${#ok[@]} -gt 0 ] || { warn "nenhum IP respondeu na porta 80 pelo nginx do XUI."; return 1; }
    [ ${#ok[@]} -le "$SSL_MAX_IPS" ] || { warn "mais de $SSL_MAX_IPS IPs; o limite por certificado é $SSL_MAX_IPS. SSL abortado."; return 1; }
    printf '%s\n' "${ok[@]}" | normalize_ips
}

write_hook() {
    mkdir -p "$(dirname "$HOOK")"
    cat > "$HOOK" <<'EOF'
#!/bin/bash
# Gerado por xui-fix-libs.sh: copia o certificado de IP para o nginx do XUI,
# recarrega o nginx e atualiza a Expiration Date no banco do XUI.
set -e
L=/etc/letsencrypt/live/xui-ip
C=/home/xui/bin/nginx/conf
[ -n "$RENEWED_LINEAGE" ] && [ "$RENEWED_LINEAGE" != "$L" ] && exit 0
install -o xui -g xui -m 550 "$L/fullchain.pem" "$C/server.crt.new"
install -o xui -g xui -m 550 "$L/privkey.pem"   "$C/server.key.new"
mv -f "$C/server.crt.new" "$C/server.crt"
mv -f "$C/server.key.new" "$C/server.key"
runuser -u xui -- /home/xui/bin/nginx/sbin/nginx -t -q 2>/dev/null
if pgrep -u xui -x nginx >/dev/null; then
    runuser -u xui -- /home/xui/bin/nginx/sbin/nginx -s reload 2>/dev/null
fi
(cd /home/xui && runuser -u xui -- /home/xui/bin/php/bin/php /home/xui/crons/certbot.php >/dev/null 2>&1) || true
EOF
    chmod 755 "$HOOK"
}

fix_ssl_conf() {
    local f=$CONF/ssl.conf proto
    grep -qE "^ssl_certificate[[:space:]]+$CONF/server.crt;" "$f" 2>/dev/null && return 0
    [ -f "$f.bak.orig" ] || cp -a "$f" "$f.bak.orig"
    proto=$(grep -oE 'ssl_protocols[^;]*;' "$f" 2>/dev/null | head -1 || true)
    [ -n "$proto" ] || proto='ssl_protocols TLSv1.2 TLSv1.3;'
    printf 'ssl_certificate %s/server.crt;\nssl_certificate_key %s/server.key;\n%s\n' "$CONF" "$CONF" "$proto" > "$f"
    chown xui:xui "$f"; chmod 550 "$f"
    log "ssl.conf reescrito no formato do XUI (backup em ssl.conf.bak.orig)."
}

backup_selfsigned() {
    local f
    for f in server.crt server.key; do
        [ -f "$CONF/$f.selfsigned.bak" ] || cp -a "$CONF/$f" "$CONF/$f.selfsigned.bak"
    done
}

issue_cert() {   # issue_cert IP...
    local args=() ip email=()
    for ip in "$@"; do args+=(--ip-address "$ip"); done
    if [ -n "${LE_EMAIL:-}" ]; then email=(-m "$LE_EMAIL"); else email=(--register-unsafely-without-email); fi
    log "Solicitando certificado para $# IP(s) ..."
    "$CERTBOT" certonly --webroot -w "$WEBROOT" --cert-name "$CERT_NAME" "${args[@]}" \
        --preferred-profile shortlived --agree-tos "${email[@]}" \
        --expand --renew-with-new-domains -n -q
}

setup_renewal() {
    install -m 755 "$(readlink -f "$0")" "$SELF" 2>/dev/null \
        || warn "não consegui copiar o script para $SELF; o timer pode ficar desatualizado."
    cat > "$UNIT_DIR/$SERVICE.service" <<EOF
[Unit]
Description=XUI - renovação do certificado SSL dos IPs do servidor
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF renew
EOF
    cat > "$UNIT_DIR/$SERVICE.timer" <<EOF
[Unit]
Description=XUI - verifica o certificado SSL dos IPs a cada 6 horas

[Timer]
OnBootSec=5min
OnCalendar=*-*-* 00/6:17:00
RandomizedDelaySec=10min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    rm -f "$OLD_CRON"
    systemctl daemon-reload
    # Persistent=true, ao ativar, dispara o que "perdeu". Esta execução ainda
    # segura /run/xui-ssl-ip.lock, então o renew imediato saía com erro.
    # O carimbo diz que acabou de rodar; o timer espera o próximo horário.
    systemctl enable "$SERVICE.timer" >/dev/null 2>&1
    if systemctl is-active --quiet "$SERVICE.timer"; then
        log "Timer $SERVICE.timer já ativo. Não foi disparado nesta instalação."
    else
        mkdir -p /var/lib/systemd/timers
        touch "/var/lib/systemd/timers/stamp-$SERVICE.timer"
        systemctl start "$SERVICE.timer"
        log "Timer $SERVICE.timer armado. A primeira verificação fica para o próximo horário."
    fi
    if systemctl is-enabled certbot.timer >/dev/null 2>&1; then
        if [ -z "$(ls /etc/letsencrypt/renewal/*.conf 2>/dev/null | grep -v "/$CERT_NAME.conf" || true)" ]; then
            systemctl disable --now certbot.timer >/dev/null 2>&1 || true
            log "certbot.timer do sistema desativado (não suporta certificado de IP)."
        else
            warn "há outros certificados no certbot do sistema; certbot.timer mantido ligado."
        fi
    fi
}

ssl_status() {
    local ip
    [ -f "$LIVE/cert.pem" ] || die "certificado $CERT_NAME ainda não existe."
    echo "Certificado: $LIVE"
    openssl x509 -in "$LIVE/cert.pem" -noout -issuer -enddate | sed 's/^/  /'
    echo "  IPs no certificado: $(cert_ips | wc -l)"
    while read -r ip; do
        [ -n "$ip" ] || continue
        printf '  %-40s ' "$ip"
        if [[ "$ip" == *:* ]]; then
            curl -g -6 -s -m 8 -o /dev/null -w 'HTTPS %{http_code} HTTP/%{http_version} verificacao=%{ssl_verify_result}\n' "https://[$ip]/" 2>/dev/null || echo "sem resposta"
        else
            curl -s -m 8 -o /dev/null -w 'HTTPS %{http_code} HTTP/%{http_version} verificacao=%{ssl_verify_result}\n' "https://$ip/" 2>/dev/null || echo "sem resposta"
        fi
    done < <(cert_ips)
    echo "  Próxima verificação: $(systemctl show "$SERVICE.timer" -p NextElapseUSecRealtime --value 2>/dev/null || true)"
    grep -qE 'listen[[:space:]]+(\[::\]:)?[0-9]+[[:space:]]+ssl' "$CONF"/ports/*.conf 2>/dev/null ||
        warn "o nginx do XUI não está escutando na 443 com SSL: ative a porta HTTPS do servidor no painel."
}

ssl_lock() {
    exec 9>"$LOCK"
    flock -n 9 || die "já existe outra execução do certificado de IP em andamento; nada foi feito."
}

ssl_already_installed() {
    [ -f "$LIVE/cert.pem" ] && [ -x "$HOOK" ] && [ -x "$SELF" ] || return 1
    find_certbot || return 1
    [ "$(wanted_ips)" = "$(cert_ips)" ] || return 1
    openssl x509 -in "$LIVE/cert.pem" -noout -checkend 86400 >/dev/null 2>&1 || return 1
    cmp -s "$LIVE/fullchain.pem" "$CONF/server.crt" || return 1
    grep -qE "^ssl_certificate[[:space:]]+$CONF/server.crt;" "$CONF/ssl.conf" || return 1
    systemctl is-active --quiet "$SERVICE.timer" || return 1
}

ssl_renew() {
    local want have ok_text
    local -a ok
    find_certbot || die "rode a instalação primeiro."
    remove_quic || true
    enable_nginx_ipv6 || true
    # set -e não vale aqui: o chamador é "ssl_renew || SSL_FAILED=1".
    if ! collect_ssl_ips; then
        [ -f "$LIVE/cert.pem" ] || return 1
        warn "não deu para montar a lista de IPs; renovando o certificado que já existe."
    else
        want=$(printf '%s\n' "${SSL_WANT[@]+"${SSL_WANT[@]}"}")
        have=$(cert_ips)
        if [ "$want" != "$have" ] && [ ${#SSL_WANT[@]} -gt 0 ]; then
            explain_ssl_limits
            if ok_text=$(check_ips "${SSL_WANT[@]}"); then
                mapfile -t ok <<< "$ok_text"
                if [ "$(printf '%s\n' "${ok[@]}")" != "$have" ]; then
                    if issue_cert "${ok[@]}" && "$HOOK"; then
                        return 0
                    fi
                    warn "reemissão falhou; renovando o certificado que já existe."
                fi
            else
                warn "os IPs novos não responderam na porta 80; renovando o certificado que já existe."
            fi
        fi
    fi
    "$CERTBOT" renew --cert-name "$CERT_NAME" -q --no-random-sleep-on-renew
}

ssl_install() {
    local ok_text iplist_bak=""
    local -a ok
    # set -e não vale aqui: o chamador é "ssl_install || SSL_FAILED=1".
    # Cada passo que pode falhar tem que ser conferido na mão.
    [ -x "$NGX_DIR/sbin/nginx" ] || die "nginx do XUI não encontrado em $NGX_DIR."
    ssl_lock
    if [ -s "$IPLIST" ]; then
        iplist_bak=$(mktemp) || iplist_bak=""
        [ -n "$iplist_bak" ] && cp -a "$IPLIST" "$iplist_bak"
    fi
    if [ ${#SSL_IPS[@]} -gt 0 ]; then
        mkdir -p /etc/letsencrypt
        printf '%s\n' "${SSL_IPS[@]}" | compress_ips_keep_order > "$IPLIST"
        log "Usando somente os IPs informados (lista salva em $IPLIST)."
    else
        rm -f "$IPLIST"
        SSL_WANT_READY=0
    fi
    enable_nginx_ipv6 || true
    if ! prompt_ssl_ips_if_needed; then
        if [ -n "$iplist_bak" ] && [ -s "$iplist_bak" ]; then
            mkdir -p "$(dirname "$IPLIST")"
            mv -f "$iplist_bak" "$IPLIST"
            log "Escolha cancelada. A lista anterior em $IPLIST foi mantida."
        fi
        [ -n "$iplist_bak" ] && rm -f "$iplist_bak"
        return 1
    fi
    [ -n "$iplist_bak" ] && rm -f "$iplist_bak"
    collect_ssl_ips || return 1
    if [ ${#SSL_WANT[@]} -eq 0 ]; then
        warn "nenhum IP público nas interfaces (servidor atrás de NAT?). Informe os IPs: $0 1.2.3.4 ..."
        return 1
    fi
    explain_ssl_limits
    if [ "$FORCE" = 0 ] && ssl_already_installed; then
        cmp -s "$(readlink -f "$0")" "$SELF" || install -m 755 "$(readlink -f "$0")" "$SELF"
        if enable_http2; then ngx_xui -s reload; fi
        log "Certificado de IP já instalado e em dia. Nada foi refeito. (use --force para refazer)"
        ssl_status
        SSL_OK=1
        return 0
    fi
    install_certbot
    ok_text=$(check_ips "${SSL_WANT[@]}") || return 1
    mapfile -t ok <<< "$ok_text"
    backup_selfsigned
    write_hook
    issue_cert "${ok[@]}" || return 1
    fix_ssl_conf
    enable_http2 || true
    "$HOOK" || return 1
    [ -f "$LIVE/fullchain.pem" ] || return 1
    setup_renewal
    NEED_RESTART=1
    SSL_OK=1
    log "Certificado de IP instalado (IPv4/IPv6 que responderam na porta 80)."
    ssl_status
}

# Deixa o HTTPS desligado no painel deste servidor (enable_https=0).
# O certificado pode existir; o XUI não sobe com HTTPS ativo.
# Vai pelo PHP do próprio XUI (www/init.php + XUI::$db), o mesmo caminho que o
# crons/certbot.php usa para mandar o certificado ao painel. Em balanceador não
# há cliente mysql e o config.ini fica com usuário/senha vazios (estão
# criptografados em config/credentials), então ler o config.ini na mão não serve.
disable_xui_https() {
    local out res
    [ -f "$XUI/www/init.php" ] || { warn "www/init.php ausente — enable_https não foi desligado."; return 0; }
    out=$(cd "$XUI" && timeout 60 runuser -u xui -- env XUI_HOME="$XUI" "$PHP_BIN" 2>/dev/null <<'EOF'
<?php
require getenv('XUI_HOME') . '/www/init.php';
$db = class_exists('XUI') ? XUI::$db : null;
if (!is_object($db) || !defined('SERVER_ID')) { echo "XUIFIX:NODB\n"; exit; }
$id = (int) SERVER_ID;
$db->query("SELECT `enable_https` FROM `servers` WHERE `id` = ?;", $id);
$row = $db->get_row();
if (!is_array($row) || !array_key_exists('enable_https', $row)) { echo "XUIFIX:NOROW:$id\n"; exit; }
if ((int) $row['enable_https'] === 0) { echo "XUIFIX:ALREADY:$id\n"; exit; }
$db->query("UPDATE `servers` SET `enable_https` = 0 WHERE `id` = ?;", $id);
$db->query("SELECT `enable_https` FROM `servers` WHERE `id` = ?;", $id);
$row = $db->get_row();
echo (is_array($row) && (int) $row['enable_https'] === 0) ? "XUIFIX:OFF:$id\n" : "XUIFIX:FAIL:$id\n";
EOF
    ) || true
    res=$(printf '%s\n' "$out" | grep -o 'XUIFIX:[A-Z]*:\?[0-9]*' | tail -n 1 || true)
    case "$res" in
        XUIFIX:OFF:*)     log "enable_https=0 no servidor ${res##*:} (HTTPS desativado no XUI)."; NEED_RESTART=1 ;;
        XUIFIX:ALREADY:*) log "enable_https já é 0 no servidor ${res##*:} (HTTPS desativado)." ;;
        XUIFIX:NOROW:*)   warn "servidor ${res##*:} não está na tabela servers — enable_https não foi desligado." ;;
        XUIFIX:FAIL:*)    warn "não consegui gravar enable_https=0 no servidor ${res##*:}." ;;
        *)                warn "o PHP do XUI não conectou no banco — enable_https não foi desligado." ;;
    esac
    return 0
}

if [ "$MODE" != install ] && [ ${#SSL_IPS[@]} -gt 0 ]; then
  die "IPs só podem ser informados na instalação, não em '$MODE'."
fi
if [ "$MODE" = llod-rollback ]; then
  if [ ! -s "$LLOD_BK/llod.php.orig" ]; then
    die "Backup do llod.php original não existe em $LLOD_BK/llod.php.orig"
  fi
  _tmp="$LLOD_TARGET.tmp.$$"
  cp "$LLOD_BK/llod.php.orig" "$_tmp"
  chown xui:xui "$_tmp"; chmod 550 "$_tmp"
  mv -f "$_tmp" "$LLOD_TARGET"
  rm -f "$LLOD_STAMP"
  log "llod.php original restaurado em $LLOD_TARGET"
  unset _tmp
elif [ "$MODE" = status ]; then
  if [ -f "$LLOD_TARGET" ]; then
    if grep -aq "$LLOD_MARK" "$LLOD_TARGET" 2>/dev/null; then
      log "llod.php: CORRIGIDO"
    else
      log "llod.php: ORIGINAL"
    fi
  fi
  ssl_status
elif [ "$MODE" = renew ]; then
  ssl_lock
  ssl_renew || SSL_FAILED=1
elif [ "$SSL" = 1 ]; then
  ssl_install || SSL_FAILED=1
elif [ ${#SSL_IPS[@]} -gt 0 ]; then
  warn "IPs informados foram ignorados por causa de --no-ssl."
fi

# Restart único, depois de libs, nginx, IPv6 e certificado. Antes disso o SSL
# era gravado com o xuione já reiniciado e não ficava ativo.
# enable_https fica 0 antes do restart, para o XUI subir com HTTPS desativado.
if [ "$MODE" = install ]; then
  disable_xui_https
fi
if [ "$MODE" = install ] && [ "$RESTART" = 1 ] && systemctl list-unit-files xuione.service >/dev/null 2>&1; then
  if [ "$NEED_RESTART" = 1 ]; then
    restart_xui_pending
  elif ! systemctl is-active --quiet xuione; then
    log "xuione parado — iniciando."
    systemctl start xuione
    xui_wait
  else
    log "Nada novo nesta execução. xuione já está ativo."
  fi
fi

report_ssl_ipv6
if [ "$SSL_FAILED" = 1 ]; then
  if [ -f "$LIVE/cert.pem" ]; then
    warn "SSL abortado. O certificado em uso não foi alterado."
  else
    warn "SSL abortado. Nenhum certificado foi emitido."
  fi
  exit 1
fi
log "Concluído."
