#!/usr/bin/env bash
# install_xanmod.sh — prepara Debian ou Ubuntu amd64 e instala o kernel XanMod x64v3.
# Ubuntu 26.04 (resolute) e 26.10 (stonking) usam linux-xanmod-x64v3.
# Uso: sudo ./install_xanmod.sh [--yes]
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

XANMOD_PKG="linux-xanmod-x64v3"
KEYRING="/etc/apt/keyrings/xanmod-archive-keyring.gpg"
LIST="/etc/apt/sources.list.d/xanmod-release.list"
PING_UNIT="/etc/systemd/system/bloquear-ping.service"

# Codinomes com asterisco na documentação do XanMod: só a branch LTS.
LTS_ONLY="bookworm faye"
SUPPORTED="bookworm trixie forky sid noble plucky questing resolute stonking faye gigi wilma xia zara zena"
# Ubuntu 26: o codinome vai na linha do repositório; o pacote é o mainline x64v3.
UBUNTU_26_CODENAMES="resolute stonking"

PURGE=(
  alsa-topology-conf alsa-ucm-conf alsa-utils sound-theme-freedesktop
  crda iw wireless-regdb modemmanager usb-modeswitch usb-modeswitch-data
  snapd popularity-contest
  ubuntu-advantage-tools ubuntu-pro-client ubuntu-pro-client-l10n
  motd-news-config landscape-common sosreport language-selector-common
  packagekit packagekit-tools
  fwupd fwupd-signed libfwupd2 libfwupdplugin1 libfwupdplugin5
  libgcab-1.0-0 libjcat1 secureboot-db sbsigntool
  byobu pastebinit ssh-import-id xauth xdg-user-dirs zerofree multipath-tools
)

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'Erro: %s\n' "$*" >&2; exit 1; }

need_root() {
  [[ ${EUID} -eq 0 ]] || die "execute como root: sudo $0 --yes"
}

confirm() {
  [[ ${1:-} == --yes || ${1:-} == -y ]] && return 0
  cat <<'EOF'

Este script vai:
  - fixar o fuso em America/Sao_Paulo e o DNS em 8.8.8.8
  - desligar swap e a espera de rede no boot
  - remover UFW, iptables e iptables-persistent
  - instalar o kernel XanMod e apagar os outros kernels
  - remover os pacotes de som, wi-fi, snap, fwupd e afins
  - bloquear resposta a ping (ICMP echo)
  - liberar algoritmos SSH antigos para o XUI
  - instalar o Claude Code (claude.ai/install.sh)

O bloqueio de ping fica no sysctl e não depende desses pacotes.

Digite SIM para continuar.
EOF
  local ans
  read -r -p "> " ans
  [[ $ans == SIM ]] || die "cancelado"
}

os_field() {
  local key=$1
  [[ -r /etc/os-release ]] || return 0
  # shellcheck disable=SC1091
  . /etc/os-release
  printf '%s\n' "${!key:-}"
}

check_secure_boot() {
  local f val
  [[ -d /sys/firmware/efi ]] || return 0
  shopt -s nullglob
  for f in /sys/firmware/efi/efivars/SecureBoot-*; do
    val=$(od -An -t u1 "$f" 2>/dev/null | awk '{print $NF}' || true)
    if [[ ${val:-0} == 1 ]]; then
      die "Secure Boot está ligado. O XanMod não é assinado e o Ubuntu 26 não inicia esse kernel. Desligue Secure Boot na BIOS e rode de novo."
    fi
  done
  shopt -u nullglob
}

check_cpu() {
  local arch ld
  arch=$(dpkg --print-architecture)
  [[ $arch == amd64 ]] || die "XanMod x64v3 é só amd64 (esta máquina é ${arch})"

  for ld in /lib64/ld-linux-x86-64.so.2 /usr/lib64/ld-linux-x86-64.so.2; do
    [[ -x $ld ]] || continue
    if "$ld" --help | grep -q 'x86-64-v3 (supported'; then
      return 0
    fi
    die "esta CPU não tem x86-64-v3 (AVX2). Use linux-xanmod-x64v2"
  done
  die "não achei o loader amd64 para testar x86-64-v3"
}

set_timezone() {
  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone America/Sao_Paulo
  fi
}

set_dns() {
  if systemctl cat systemd-resolved.service >/dev/null 2>&1; then
    install -d /etc/systemd/resolved.conf.d
    cat > /etc/systemd/resolved.conf.d/dns-google.conf <<'EOF'
[Resolve]
DNS=8.8.8.8
FallbackDNS=1.1.1.1
EOF
    systemctl try-restart systemd-resolved || true
  fi
  # resolv.conf real (não o symlink do systemd-resolved)
  if [[ -f /etc/resolv.conf && ! -L /etc/resolv.conf ]]; then
    cp -a /etc/resolv.conf "/etc/resolv.conf.bak.$(date +%Y%m%d%H%M%S)"
    if grep -q '^nameserver[[:space:]]' /etc/resolv.conf; then
      sed -ri 's/^nameserver[[:space:]]+.*/nameserver 8.8.8.8/' /etc/resolv.conf
    else
      printf '\nnameserver 8.8.8.8\n' >> /etc/resolv.conf
    fi
  fi
}

disable_swap() {
  swapoff -a || true
  [[ -f /etc/fstab ]] || return 0
  cp -a /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
  # não comenta linha que já está comentada
  sed -ri '/^[[:space:]]*[^#].*\bswap\b/ s/^/#/' /etc/fstab
}

disable_wait_online() {
  local u
  for u in systemd-networkd-wait-online.service NetworkManager-wait-online.service; do
    systemctl disable --now "$u" 2>/dev/null || true
    systemctl mask "$u" 2>/dev/null || true
  done
}

remove_firewall() {
  local p
  local -a present=()
  for p in ufw iptables iptables-persistent; do
    if dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null | grep -qx installed; then
      present+=("$p")
    fi
  done
  if [[ ${#present[@]} -gt 0 ]]; then
    apt-get remove --purge -y "${present[@]}"
  fi
}

apt_base() {
  apt-get update
  apt-get upgrade -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold
  apt-get install -y ca-certificates gnupg wget nload htop net-tools
}

codename() {
  local c
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    c=${VERSION_CODENAME:-}
  fi
  if [[ -z ${c:-} ]] && command -v lsb_release >/dev/null 2>&1; then
    c=$(lsb_release -sc)
  fi
  [[ -n ${c:-} ]] || die "não consegui o codinome da distro"
  printf '%s\n' "$c"
}

add_xanmod_repo() {
  local c
  c=$(codename)
  local ok=0 name
  for name in $SUPPORTED; do
    [[ $name == "$c" ]] && ok=1
  done
  [[ $ok -eq 1 ]] || die "codinome '${c}' não está no repositório do XanMod"
  local id ver
  id=$(os_field ID)
  ver=$(os_field VERSION_ID)
  if [[ $id == ubuntu && $ver == 26.* ]]; then
    local known=0
    for name in $UBUNTU_26_CODENAMES; do
      [[ $name == "$c" ]] && known=1
    done
    [[ $known -eq 1 ]] || die "Ubuntu ${ver} com codinome '${c}', fora de resolute (26.04) e stonking (26.10)"
    log "Ubuntu ${ver} (${c}): pacote ${XANMOD_PKG}"
  fi
  for name in $LTS_ONLY; do
    if [[ $name == "$c" ]]; then
      XANMOD_PKG="linux-xanmod-lts-x64v3"
      log "Codinome ${c}: o XanMod só publica a branch LTS. Pacote: ${XANMOD_PKG}"
    fi
  done

  install -d -m 0755 /etc/apt/keyrings
  rm -f "$KEYRING"
  wget -qO - https://dl.xanmod.org/archive.key | gpg --batch --yes --dearmor -o "$KEYRING"
  chmod 0644 "$KEYRING"
  printf 'deb [signed-by=%s] http://deb.xanmod.org %s main\n' "$KEYRING" "$c" > "$LIST"
  apt-get update
}

install_xanmod() {
  apt-get install -y "$XANMOD_PKG"
  apt-get install -f -y
  compgen -G '/boot/vmlinuz-*xanmod*' >/dev/null || die "o pacote instalou, mas não há vmlinuz XanMod em /boot. Kernels antigos foram mantidos."
}

remove_old_kernels() {
  local k
  local -a remove=()
  while IFS= read -r k; do
    [[ -n $k ]] || continue
    [[ $k == *xanmod* ]] && continue
    remove+=("$k")
  done < <(dpkg-query -W -f='${Package}\n' \
    'linux-image-*' 'linux-headers-*' \
    'linux-modules-*' 'linux-modules-extra-*' \
    'linux-generic' 'linux-generic-*' \
    'linux-lowlatency' 'linux-lowlatency-*' \
    2>/dev/null || true)

  if [[ ${#remove[@]} -eq 0 ]]; then
    log "Nenhum kernel antigo para remover."
    return 0
  fi
  log "Removendo kernels que não são XanMod: ${remove[*]}"
  apt-get remove --purge -y "${remove[@]}"
}

purge_extra() {
  local p
  local -a present=()
  for p in "${PURGE[@]}"; do
    if dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null | grep -qx installed; then
      present+=("$p")
    fi
  done
  if [[ ${#present[@]} -eq 0 ]]; then
    log "Nenhum pacote extra instalado para remover."
    return 0
  fi
  log "Removendo: ${present[*]}"
  apt-get remove --purge -y "${present[@]}"
}

install_microcode() {
  local repo="non-free-firmware"
  [[ $(os_field ID) == ubuntu ]] && repo="restricted"
  if grep -q AuthenticAMD /proc/cpuinfo; then
    apt-get install -y amd64-microcode || log "amd64-microcode não entrou (habilite o componente ${repo})"
  elif grep -q GenuineIntel /proc/cpuinfo; then
    apt-get install -y intel-microcode || log "intel-microcode não entrou (habilite o componente ${repo})"
  fi
}

update_grub() {
  if command -v update-grub >/dev/null 2>&1; then
    update-grub
  elif command -v grub-mkconfig >/dev/null 2>&1; then
    grub-mkconfig -o /boot/grub/grub.cfg
  else
    die "não achei update-grub nem grub-mkconfig"
  fi
}

block_ping() {
  # Mesmo efeito de bloquear-ping.sh (sysctl via systemd), sem baixar script da internet.
  cat > "$PING_UNIT" <<'EOF'
[Unit]
Description=Bloqueia respostas a ping (ICMP echo) em IPv4 e IPv6
After=network-pre.target
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/sysctl -w net.ipv4.icmp_echo_ignore_all=1
ExecStart=-/usr/sbin/sysctl -w net.ipv6.icmp.echo_ignore_all=1
ExecStop=/usr/sbin/sysctl -w net.ipv4.icmp_echo_ignore_all=0
ExecStop=-/usr/sbin/sysctl -w net.ipv6.icmp.echo_ignore_all=0

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$PING_UNIT"
  cat > /etc/sysctl.d/99-bloquear-ping.conf <<'EOF'
net.ipv4.icmp_echo_ignore_all = 1
net.ipv6.icmp.echo_ignore_all = 1
EOF
  sysctl --system >/dev/null
  systemctl daemon-reload
  systemctl enable --now bloquear-ping.service
}

configure_ssh() {
  local dropin="/etc/ssh/sshd_config.d/99-xui-install.conf"
  command -v sshd >/dev/null 2>&1 || die "sshd não está instalado"
  install -d -m 0755 /etc/ssh/sshd_config.d
  cat > "$dropin" <<'EOF'
KexAlgorithms +diffie-hellman-group-exchange-sha256
HostKeyAlgorithms +ssh-rsa
EOF
  chmod 644 "$dropin"
  if ! sshd -t; then
    rm -f "$dropin"
    die "sshd rejeitou ${dropin}; o arquivo foi removido"
  fi
  systemctl restart ssh || systemctl restart sshd
}

install_claude() {
  local line='export PATH="$HOME/.local/bin:$PATH"'
  apt-get install -y curl
  # O instalador recusa sudo. O script já é root; a flag instala em /root.
  curl -fsSL https://claude.ai/install.sh | CLAUDE_INSTALL_ALLOW_SUDO=1 bash
  touch "$HOME/.bashrc"
  grep -qxF "$line" "$HOME/.bashrc" || echo "$line" >> "$HOME/.bashrc"
  export PATH="$HOME/.local/bin:$PATH"
}

main() {
  need_root
  confirm "${1:-}"
  check_secure_boot
  check_cpu
  log "Fuso horário"
  set_timezone
  log "DNS"
  set_dns
  log "Swap"
  disable_swap
  log "Espera de rede no boot"
  disable_wait_online
  log "Pacotes e atualização"
  apt_base
  remove_firewall
  log "Repositório XanMod"
  add_xanmod_repo
  log "Instalando ${XANMOD_PKG}"
  install_xanmod
  update_grub
  log "Kernels antigos"
  remove_old_kernels
  log "Pacotes extras"
  purge_extra
  apt-get autoremove --purge -y
  apt-get autoclean -y
  install_microcode
  update_grub
  log "Bloqueio de ping"
  block_ping
  log "SSH para o XUI"
  configure_ssh
  log "Claude Code"
  install_claude

  local nic="/etc/network/interfaces"
  [[ -d /etc/netplan ]] && nic="/etc/netplan/"

  cat <<EOF

Instalação concluída. Reinicie para entrar no XanMod:
  sudo reboot

Depois do boot, confira:
  uname -r
  sysctl net.ipv4.icmp_echo_ignore_all

Se as placas de rede mudarem de nome, edite ${nic}
antes de depender da rede no novo kernel.
EOF
}

main "$@"
