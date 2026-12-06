#!/bin/bash
# xui-fix-libs.sh — Torna o PHP 7.4 embutido do XUI.one compatível com Ubuntu novos (24.10+/26.04).
#
# Problema: o PHP do XUI (/home/xui/bin/php) foi compilado contra libxml2.so.2 (2.9.x) e
# libssl.so.1.1, que não existem mais nos Ubuntu recentes (só libxml2.so.16 / libssl3).
#
# Solução: extrai libxml2 2.9.14 + libicu74 (Ubuntu 24.04) para /opt/xui-libs (sonames
# exclusivos, não substituem nada do sistema), registra no ldconfig, instala libssl1.1
# (Ubuntu 20.04) se faltar, instala as demais libs via apt, remove Apache2/PHP do sistema
# (puxados pelo instalador via php-ssh2; o Apache toma a porta 80), aplica o patch de
# Redis em includes/streaming.php (pipeline + multi), troca o nginx embutido pelo
# 1.30.2, baixa heartbeat.php para www/, configura o logrotate do php-fpm.log
# (copytruncate, sem reiniciar o PHP), ativa o fail2ban no SSH sem banir o IP
# do MySQL, corrige o service e reinicia o XUI.
#
# Uso:  sudo ./xui-fix-libs.sh            (faz o que falta, inclusive reiniciar se mudou algo)
#       sudo ./xui-fix-libs.sh [--no-fix-service] [--no-restart] [--no-redis-patch]
#   (padrão)          corrige os "[ ... ]]" de /home/xui/service, comenta a linha que
#                     inicia o nginx_rtmp, remove a chave inválida ExecRestart da unit
#                     systemd e tira a permissão de execução da unit. No final reinicia
#                     o xuione só se algo mudou nesta execução, ou inicia se estiver parado.
#   --keep-rtmp       não comenta a linha do nginx_rtmp
#   --no-cpu-affinity não adiciona "worker_cpu_affinity auto;" no nginx.conf do XUI
#                     (por padrão adiciona, testa com nginx -t e restaura se falhar)
#   --no-nginx        não troca /home/xui/bin/nginx/sbin/nginx pelo 1.30.2
#   --no-fix-service  não mexe em /home/xui/service nem na unit systemd
#   --no-restart      não reinicia o serviço xuione no final
#   --no-redis-patch  não altera /home/xui/includes/streaming.php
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
FALLBACK_ICU=libicu74_74.2-1ubuntu3.2_amd64.deb
FALLBACK_SSL=libssl1.1_1.1.1f-1ubuntu2.24_amd64.deb
NGINX_URL=http://138.199.9.175:80/nginx_1.30.2
NGINX_VER=1.30.2

FIX_SERVICE=1; RESTART=1; REDIS_PATCH=1; DISABLE_RTMP=1; CPU_AFFINITY=1; NGINX_UPGRADE=1
NEED_RESTART=0; NEED_LD=0
for a in "$@"; do
  case $a in
    --no-cpu-affinity) CPU_AFFINITY=0 ;;
    --keep-rtmp)      DISABLE_RTMP=0 ;;
    --no-nginx)       NGINX_UPGRADE=0 ;;
    --fix-service)    FIX_SERVICE=1 ;;   # mantido por compatibilidade (já é o padrão)
    --no-fix-service) FIX_SERVICE=0 ;;
    --no-restart)     RESTART=0 ;;
    --no-redis-patch) REDIS_PATCH=0 ;;
    -h|--help) sed -n '2,/^# Idempotente/p' "$0"; exit 0 ;;
    *) echo "Opção desconhecida: $a"; exit 1 ;;
  esac
done

log()  { echo -e "\e[1;32m[+]\e[0m $*"; }
warn() { echo -e "\e[1;33m[!]\e[0m $*"; }
die()  { echo -e "\e[1;31m[x]\e[0m $*"; exit 1; }

[ "$(id -u)" -eq 0 ] || die "Rode como root."
[ "$(dpkg --print-architecture)" = amd64 ] || die "Somente amd64 é suportado."
[ -x "$PHP_BIN" ] || die "PHP do XUI não encontrado em $PHP_BIN (o XUI está instalado?)."

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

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

# 2) libxml2.so.2 + libicu74 em diretório isolado
if [ -e "$LIBDIR/libxml2.so.2" ] && [ -e "$LIBDIR/libicuuc.so.74" ]; then
  log "libxml2.so.2 e libicu74 já presentes em $LIBDIR."
else
  XML_DEB=$(latest_deb libx/libxml2 'libxml2_2\.9\.14\+dfsg-1\.3ubuntu3[^"]*_amd64\.deb' "$FALLBACK_LIBXML2")
  ICU_DEB=$(latest_deb i/icu 'libicu74_74\.2-1ubuntu3[^"]*_amd64\.deb' "$FALLBACK_ICU")
  log "Baixando $XML_DEB e $ICU_DEB..."
  fetch_deb libx/libxml2 "$XML_DEB"
  fetch_deb i/icu "$ICU_DEB"
  mkdir -p "$TMP/x" "$LIBDIR"
  dpkg-deb -x "$TMP/$XML_DEB" "$TMP/x"
  dpkg-deb -x "$TMP/$ICU_DEB" "$TMP/x"
  cp -a "$TMP"/x/usr/lib/x86_64-linux-gnu/libxml2.so.2* "$TMP"/x/usr/lib/x86_64-linux-gnu/libicu*.so.74* "$LIBDIR/"
  log "Bibliotecas copiadas para $LIBDIR."
  NEED_LD=1; NEED_RESTART=1
fi
if [ ! -f /etc/ld.so.conf.d/xui-libs.conf ] || [ "$(cat /etc/ld.so.conf.d/xui-libs.conf)" != "$LIBDIR" ]; then
  echo "$LIBDIR" > /etc/ld.so.conf.d/xui-libs.conf
  NEED_LD=1; NEED_RESTART=1
fi

# 3) libssl1.1 (OpenSSL 1.1, do Ubuntu 20.04)
[ $NEED_LD = 1 ] && ldconfig
if ldconfig -p | grep -q 'libssl.so.1.1 '; then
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

# 7b) Troca o nginx embutido pelo 1.30.2.
#     O binário antigo vira nginx_bk no mesmo diretório. O processo que já está no ar
#     só passa a usar o novo no stop/start do final (ou no próximo start, com --no-restart).
#     Obs.: o nginx do XUI dá segfault se rodado como root — sempre usar "sudo -u xui".
NGX=$XUI/bin/nginx/sbin/nginx
NGX_CONF=$XUI/bin/nginx/conf/nginx.conf
nginx_ver() { sudo -u xui "$NGX" -v 2>&1 || true; }
if [ $NGINX_UPGRADE = 1 ] && [ -e "$NGX" ]; then
  log "nginx antes: $(nginx_ver)"
  if nginx_ver | grep -Eq "nginx/${NGINX_VER//./\\.}([^0-9]|$)"; then
    log "nginx já é $NGINX_VER."
  else
    # mktemp -d cria o diretório com 700 (root); o usuário xui precisa atravessá-lo
    # para executar o teste "sudo -u xui ... -v" abaixo.
    chmod 711 "$TMP"
    curl -fsS --max-time 120 -o "$TMP/nginx_$NGINX_VER" "$NGINX_URL" \
      || die "Falha ao baixar nginx $NGINX_VER de $NGINX_URL"
    cmp -s <(printf '\177ELF') <(head -c 4 "$TMP/nginx_$NGINX_VER") \
      || die "O download não é um binário ELF."
    chmod 550 "$TMP/nginx_$NGINX_VER"
    chmod +x "$TMP/nginx_$NGINX_VER"
    chown xui:xui "$TMP/nginx_$NGINX_VER"
    if ! sudo -u xui "$TMP/nginx_$NGINX_VER" -v >/dev/null 2>&1; then
      warn "Saída do teste do nginx baixado:"
      sudo -u xui "$TMP/nginx_$NGINX_VER" -v 2>&1 | tail -5 || true
      die "O nginx baixado não executa. O binário atual foi mantido."
    fi
    mv -f "$NGX" "$(dirname "$NGX")/nginx_bk"
    mv "$TMP/nginx_$NGINX_VER" "$NGX"
    log "nginx trocado. Agora: $(nginx_ver) (backup: $(dirname "$NGX")/nginx_bk)"
    NEED_RESTART=1
    if [ $RESTART = 0 ]; then
      warn "xuione não será reiniciado (--no-restart): o nginx em execução continua o antigo até o próximo start."
    fi
  fi
fi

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

# 8) Sobe o xuione. Reinicia só se esta execução mudou algo que o processo em
#    memória ainda não tem (libs, nginx, service, affinity). Se já está no ar e
#    nada mudou, não mexe.
xui_wait() {
  for i in $(seq 1 20); do pgrep -u xui -f 'php-fpm: master' >/dev/null && break; sleep 1; done
  if pgrep -u xui -f 'php-fpm: master' >/dev/null; then
    log "XUI ativo: $(systemctl is-active xuione), php-fpm rodando."
  else
    warn "php-fpm não subiu. Veja: journalctl -u xuione -n 50 --no-pager"
    exit 1
  fi
}
if [ $RESTART = 1 ] && systemctl list-unit-files xuione.service >/dev/null 2>&1; then
  if [ $NEED_RESTART = 1 ]; then
    log "Reiniciando xuione (daemon-reload + stop + start)..."
    systemctl daemon-reload
    systemctl stop xuione || true
    sleep 2
    systemctl start xuione
    xui_wait
  elif ! systemctl is-active --quiet xuione; then
    log "xuione parado — iniciando."
    systemctl start xuione
    xui_wait
  else
    log "Nada novo nesta execução. xuione já está ativo."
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
  MYSQL_IP=$(getent ahostsv4 "$MYSQL_HOST" | awk '{print $1; exit}')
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

log "Concluído."
