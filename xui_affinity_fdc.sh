#!/bin/bash
# =============================================================================
# xui-setup.sh  -  Tuning completo para servidores XUI.one (LB/main), um script so
#
# Portavel: detecta CPU, RAM, placas, driver e o que ja esta configurado.
# Padrao = SIMULACAO (mostra o que faria, nao altera nada).
#
# Itens:
#   1  rede     Placas no PADRAO DO ANSIBLE (role nic_tuning do provedor):
#                 /usr/local/sbin/nic-irq-affinity.sh + nic-irq-affinity.service
#                 (identicos ao Ansible) e nic-ring-buffers.service (gerado como o
#                 Ansible gera: ring buffers no maximo por placa); remove versoes XUI
#                 antigas; para e bloqueia o irqbalance; aplica ring e pinagem.
#                 (mudar ring buffer corta trafego por segundos; pinagem nao)
#   2  gov      Governor performance (inclusive cpufrequtils)
#   3  cstate   Desliga C-states mais profundos que C1 (runtime + servico)
#   4  orphans  net.ipv4.tcp_max_orphans = 262144
#   5  tmpfs    Teto do tmpfs dos streams em % da RAM (padrao 70%)
#   6  grub     Linha GRUB base (+ opcionais)                   (VALE SO APOS REBOOT)
#
# Uso:
#   ./xui-setup.sh --tudo                        ANALISA o que ja foi feito e APLICA TUDO (1-6 +
#                                                opcionais do GRUB) de uma vez, sem perguntar.
#                                                Rede (item 1) roda por ultimo; GRUB vale apos reboot.
#   ./xui-setup.sh --tudo --analisar             so a analise do --tudo, sem aplicar
#   ./xui-setup.sh                               simula itens 2-5
#   ./xui-setup.sh --aplicar                     aplica itens 2-5 (pede confirmacao)
#   ./xui-setup.sh --itens 2,4,5 --aplicar       so alguns itens
#   ./xui-setup.sh --itens 1 --aplicar           rede
#   ./xui-setup.sh --itens 6 --grub-opc madvise,cstate,mitigations --aplicar
#   ./xui-setup.sh --desfazer                    desfaz a ultima execucao aplicada
#
# Opcoes:
#   --tmpfs-pct N        % da RAM para o teto do tmpfs (padrao 70)
#   --grub-opc LISTA     opcionais do item 6: madvise,cstate,mitigations
#   --sim                responde "sim" na confirmacao (para automacao)
#
# Nao reinicia o servidor nem o XUI. Backup, log e reversao de cada execucao
# em /root/.xui-tuning/run-*. Se o Ansible do provedor rodar de novo, ele grava
# os mesmos arquivos de rede: nada conflita.
# =============================================================================
set -uo pipefail

ITENS="2,3,4,5"; APLICAR=0; DESFAZER=0; AUTO=0; TUDO=0; SO_ANALISE=0
N_OK=0; N_DO=0; N_SK=0; REDE=0
declare -a FEITOS=() PENDENTES=() PULADOS=()
TMPFS_PCT=70; GRUB_OPC=""
STREAMS=/home/xui/content/streams
ENGINE=/usr/local/sbin/nic-irq-affinity.sh
UNIT_RING=/etc/systemd/system/nic-ring-buffers.service
UNIT_PIN=/etc/systemd/system/nic-irq-affinity.service
SERVICOS="nic-ring-buffers.service nic-irq-affinity.service"
MANAGED_DRIVERS="ixgbe i40e bnx2x be2net mlx4_en mlx5_en mlx5_core ice bnxt_en qede"
ANTIGOS="xui-nic-tuning.service xui-nic-channels.service xui-nic-xps.service"
ANTIGOS_ARQ="/usr/local/sbin/xui-nic-tuning.sh /usr/local/sbin/xui-xps.sh /etc/default/xui-nic-tuning /etc/default/nic-irq-affinity"
STATE=/root/.xui-tuning
TS=$(date +%Y%m%d_%H%M%S)

while [ $# -gt 0 ]; do
  case "$1" in
    --aplicar) APLICAR=1 ;;
    --desfazer) DESFAZER=1 ;;
    --itens) ITENS="$2"; shift ;;
    --tmpfs-pct) TMPFS_PCT="$2"; shift ;;
    --grub-opc) GRUB_OPC="$2"; shift ;;
    --sim) AUTO=1 ;;
    --tudo) TUDO=1; ITENS="1,2,3,4,5,6"; GRUB_OPC="madvise,cstate,mitigations"; APLICAR=1; AUTO=1 ;;
    --analisar) SO_ANALISE=1 ;;
    -h|--help) sed -n 2,42p "$0"; exit 0 ;;
    *) echo "Opcao desconhecida: $1"; exit 1 ;;
  esac; shift
done

[ "$(id -u)" = 0 ] || { echo "Rode como root."; exit 1; }

ITEM="?"
c_ok(){ printf '  \033[32m[OK]\033[0m    %s\n' "$*"; N_OK=$((N_OK+1)); FEITOS+=("$ITEM: $*"); }
c_do(){ printf '  \033[33m[MUDAR]\033[0m %s\n' "$*"; N_DO=$((N_DO+1)); PENDENTES+=("$ITEM: $*"); }
c_sk(){ printf '  \033[90m[PULAR]\033[0m %s\n' "$*"; N_SK=$((N_SK+1)); PULADOS+=("$ITEM: $*"); }
c_wr(){ printf '  \033[31m[AVISO]\033[0m %s\n' "$*"; }
tem(){ case ",$ITENS," in *",$1,"*) return 0;; esac; return 1; }

# ------------------------------------------------------------------ desfazer --
if [ "$DESFAZER" = 1 ]; then
  ULT=$(ls -1d "$STATE"/run-* 2>/dev/null | tail -1)
  [ -n "$ULT" ] && [ -f "$ULT/undo.sh" ] || { echo "Nada para desfazer em $STATE"; exit 1; }
  echo "Desfazendo $ULT (comandos em ordem inversa):"
  tac "$ULT/undo.sh" | sed 's/^/  /'
  [ "$AUTO" = 1 ] || { read -r -p "Confirmar? [s/N] " R; [[ "$R" =~ ^[sS]$ ]] || exit 0; }
  tac "$ULT/undo.sh" | bash -x
  mv "$ULT" "$ULT.desfeito"
  echo "Pronto. Itens de GRUB so voltam ao normal apos novo reboot."
  exit 0
fi

# ============================================== arquivos do padrao Ansible ===
gera_motor(){ cat <<'ANSIBLE_SH'
#!/usr/bin/env bash
# /usr/local/sbin/nic-irq-affinity.sh
# Managed by Ansible — nic_tuning role. Do not edit manually.
#
# Pin every MSI-X IRQ of each managed physical NIC to the CPUs of the NUMA
# node the NIC is attached to, round-robin. Without this (and with irqbalance
# deliberately absent so nothing fights the static kubelet CPU manager) the
# driver's load-time default is queue N -> CPU N across every core in the box,
# so on a two-socket host half of a NIC's receive queues are serviced from the
# remote socket. Found on the FDC k8s fleet 2026-09-16: 128 of 252 ice queues
# per storage port on the wrong NUMA node, and rx_dropped.nic climbing into
# the millions during Ceph bursts.
#
# IRQs are discovered from /sys/class/net/<iface>/device/msi_irqs — driver-
# agnostic, unlike parsing /proc/interrupts names (mlx5 doesn't put the
# interface name in there at all). The few non-queue vectors (mailbox,
# misc) get pinned too; harmless.
#
# Idempotent: re-running with nothing to change prints nothing and exits 0.
# Safe on a NIC without NUMA (numa_node -1): falls back to all online CPUs,
# which is still better than the kernel's default of "CPU 0 for everything".
# Runs read-only if /proc/irq isn't writable (containers); exits 0.

set -euo pipefail

MANAGED_DRIVERS="ixgbe i40e bnx2x be2net mlx4_en mlx5_en mlx5_core ice bnxt_en qede"
EXCLUDE_CPUS=""


expand_cpulist() {
  # "0-3,8,10-11" -> "0 1 2 3 8 10 11"
  local out=() part a b
  IFS=',' read -ra parts <<< "$1"
  for part in "${parts[@]}"; do
    [ -z "$part" ] && continue
    if [[ "$part" == *-* ]]; then
      a=${part%-*}; b=${part#*-}
      for ((i=a; i<=b; i++)); do out+=("$i"); done
    else
      out+=("$part")
    fi
  done
  printf '%s\n' "${out[@]}"
}

# Build the exclusion set once.
declare -A excluded=()
if [ -n "$EXCLUDE_CPUS" ]; then
  while read -r c; do excluded[$c]=1; done < <(expand_cpulist "$EXCLUDE_CPUS")
fi

changed=0
for path in /sys/class/net/*; do
  iface=${path##*/}
  [ -e "$path/device" ] || continue
  driver=$(basename "$(readlink "$path/device/driver" 2>/dev/null || true)" 2>/dev/null || true)
  [ -n "$driver" ] || continue
  case " $MANAGED_DRIVERS " in *" $driver "*) ;; *) continue ;; esac
  [ -d "$path/device/msi_irqs" ] || continue

  numa=$(cat "$path/device/numa_node" 2>/dev/null || echo -1)
  if [ "$numa" -ge 0 ] && [ -r "/sys/devices/system/node/node$numa/cpulist" ]; then
    cpulist=$(cat "/sys/devices/system/node/node$numa/cpulist")
  else
    cpulist=$(cat /sys/devices/system/cpu/online)
  fi

  cpus=()
  while read -r c; do
    [ -n "${excluded[$c]:-}" ] && continue
    cpus+=("$c")
  done < <(expand_cpulist "$cpulist")
  if [ "${#cpus[@]}" -eq 0 ]; then
    echo "nic-irq-affinity: $iface: no eligible CPUs on node $numa after exclusions, skipping" >&2
    continue
  fi

  n=0
  for irq in $(ls "$path/device/msi_irqs" | sort -n); do
    [ -w "/proc/irq/$irq/smp_affinity_list" ] || continue
    want=${cpus[$((n % ${#cpus[@]}))]}
    n=$((n + 1))
    have=$(cat "/proc/irq/$irq/smp_affinity_list" 2>/dev/null || echo "")
    [ "$have" = "$want" ] && continue
    if echo "$want" > "/proc/irq/$irq/smp_affinity_list" 2>/dev/null; then
      changed=$((changed + 1))
    else
      echo "nic-irq-affinity: $iface: irq $irq -> cpu $want rejected" >&2
    fi
  done
  [ "$n" -gt 0 ] && echo "nic-irq-affinity: $iface ($driver) numa=$numa: $n irqs over ${#cpus[@]} cpus"
done

[ "$changed" -gt 0 ] && echo "nic-irq-affinity: changed $changed irq affinities"
exit 0
ANSIBLE_SH
}

gera_unit_pin(){ cat <<'ANSIBLE_UNIT'
# /etc/systemd/system/nic-irq-affinity.service
# Managed by Ansible — nic_tuning role. Do not edit manually.
#
# Ordered after nic-ring-buffers.service on purpose: `ethtool -L` (channels,
# applied by udev at interface add) and `ethtool -G` (rings, applied by that
# service) both re-create the driver's queues and their IRQ vectors. Pinning
# has to happen after both, or it pins vectors that are about to be torn down.
[Unit]
Description=Pin NIC IRQs to the NIC's local NUMA node
After=network.target nic-ring-buffers.service
Wants=nic-ring-buffers.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/nic-irq-affinity.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
ANSIBLE_UNIT
}

# placas que o Ansible gerencia (mesma regra do nic-irq-affinity.sh)
placas(){ local p i drv
  for p in /sys/class/net/*; do i=${p##*/}
    [ -e "$p/device" ] || continue
    drv=$(basename "$(readlink "$p/device/driver" 2>/dev/null || true)" 2>/dev/null || true)
    [ -n "$drv" ] || continue
    case " $MANAGED_DRIVERS " in *" $drv "*) echo "$i";; esac
  done; }
ring_max(){ ethtool -g "$1" 2>/dev/null | awk '/^Pre-set/{s=1} /^Current/{s=2} /^RX:/{r[s]=$2} /^TX:/{t[s]=$2} END{print r[1]+0,t[1]+0,r[2]+0,t[2]+0}'; }

gera_unit_ring(){
  cat <<'ANSIBLE_HEAD'
# /etc/systemd/system/nic-ring-buffers.service
# Managed by Ansible — nic_tuning role. Do not edit manually.
ANSIBLE_HEAD
  echo "[Unit]"
  echo "Description=Set NIC ring buffers to hardware maximum"
  echo "After=network.target"
  echo
  echo "[Service]"
  echo "Type=oneshot"
  for i in $(placas | sort); do read -r RMX TMX _ _ <<< "$(ring_max "$i")"
    [ "$RMX" -gt 0 ] && echo "ExecStart=-/usr/sbin/ethtool -G $i rx $RMX tx $TMX"; done
  echo "RemainAfterExit=yes"
  echo
  echo "[Install]"
  echo "WantedBy=multi-user.target"
}

# pinagem esperada pelo padrao Ansible: IRQ n (msi_irqs em ordem) -> CPU n do no
expand(){ local p a b k; local IFS=,; for p in $1; do [ -z "$p" ] && continue
  if [[ $p == *-* ]]; then a=${p%-*}; b=${p#*-}; for ((k=a;k<=b;k++)); do echo $k; done; else echo $p; fi; done; }
pin_fora(){ local i=$1 numa cl cpus n=0 fora=0 irq
  numa=$(cat /sys/class/net/$i/device/numa_node 2>/dev/null || echo -1)
  if [ "$numa" -ge 0 ] && [ -r /sys/devices/system/node/node$numa/cpulist ]; then cl=$(cat /sys/devices/system/node/node$numa/cpulist)
  else cl=$(cat /sys/devices/system/cpu/online); fi
  read -ra cpus <<< "$(expand "$cl" | tr '\n' ' ')"
  for irq in $(ls /sys/class/net/$i/device/msi_irqs 2>/dev/null | sort -n); do
    [ -r /proc/irq/$irq/smp_affinity_list ] || continue
    [ "$(cat /proc/irq/$irq/smp_affinity_list)" = "${cpus[$((n % ${#cpus[@]}))]}" ] || fora=$((fora+1)); n=$((n+1))
  done; echo "$fora $n"; }

TMPD=$(mktemp -d); trap 'rm -rf "$TMPD"' EXIT

# ------------------------------------------------------------ deteccao geral --
IFACE=$(ip route show default 2>/dev/null | awk '/default/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
DRV=$(basename "$(readlink -f /sys/class/net/$IFACE/device/driver 2>/dev/null)" 2>/dev/null || true)
NCPU=$(nproc)
TPC=$(lscpu | awk -F: '/Thread\(s\) per core/{gsub(/ /,"",$2);print $2}'); TPC=${TPC:-1}
NCORES=$(( NCPU / TPC ))
MEMKB=$(awk '/MemTotal/{print $2}' /proc/meminfo)
IDLEDRV=$(cat /sys/devices/system/cpu/cpuidle/current_driver 2>/dev/null || echo none)
echo "== $(hostname) | CPU ${NCPU} threads/${NCORES} cores | RAM $((MEMKB/1024/1024)) GB | NIC ${IFACE:-?} (${DRV:-?}) | cpuidle ${IDLEDRV}"
echo "== Itens: $ITENS | modo: $([ $APLICAR = 1 ] && [ $SO_ANALISE = 0 ] && echo APLICAR || echo SIMULACAO)"
echo

# ------------------------------------------------ execucoes anteriores -------
ANT=$(ls -1d "$STATE"/run-* 2>/dev/null | grep -v '\.desfeito$' || true)
if [ -n "$ANT" ]; then
  echo "== Execucoes anteriores deste script neste servidor:"
  for d in $ANT; do
    echo "   $(basename "$d")  ($(grep -c . "$d/undo.sh" 2>/dev/null || echo 0) reversoes registradas)$( [ -f "$d/log.txt" ] && grep -q FALHOU "$d/log.txt" && echo '  ** teve falhas **')"
  done
  echo
fi
echo "== Analise do que ja esta feito:"

declare -a ACOES=()      # comandos de aplicacao
declare -a ACOES_REDE=() # item 1: roda por ultimo (corta trafego)
declare -a UNDO=()       # comandos de reversao
add(){ if [ "$REDE" = 1 ]; then ACOES_REDE+=("$1"); else ACOES+=("$1"); fi; }
und(){ UNDO+=("$1"); }
bkp(){ [ -f "$1" ] && { add "mkdir -p \$RUN/bkp && cp -a '$1' \$RUN/bkp/\$(echo '$1' | tr / _)"; und "cp -a \$RUN/bkp/\$(echo '$1' | tr / _) '$1'"; }; }

# ------------------------------------------------------------- 1. rede ------
if tem 1; then
  ITEM="1"; echo "[1] Rede no padrao Ansible (nic-ring-buffers / nic-irq-affinity)"
  if ! command -v ethtool >/dev/null; then c_sk "sem ethtool (apt install ethtool)"
  else
    gera_motor > "$TMPD/motor.sh"; gera_unit_pin > "$TMPD/pin"; gera_unit_ring > "$TMPD/ring"
    MUDOU_RING=0; MUDOU_PIN=0
    # arquivos
    for par in "$ENGINE:$TMPD/motor.sh:755:pin" "$UNIT_PIN:$TMPD/pin:644:pin" "$UNIT_RING:$TMPD/ring:644:ring"; do
      IFS=: read -r dst src modo qual <<< "$par"
      if cmp -s "$dst" "$src"; then c_ok "$dst no padrao Ansible"
      else
        if [ -f "$dst" ]; then c_do "atualizar $dst para o padrao Ansible (backup)"; bkp "$dst"
        else c_do "criar $dst"; und "rm -f '$dst'"; fi
        add "install -m $modo '$src' '$dst'"
        [ $qual = ring ] && MUDOU_RING=1 || MUDOU_PIN=1
      fi
    done
    [ $((MUDOU_RING+MUDOU_PIN)) -gt 0 ] && { add "systemctl daemon-reload"; und "systemctl daemon-reload"; }
    for sv in $SERVICOS; do
      if systemctl is-enabled "$sv" >/dev/null 2>&1; then c_ok "$sv ativado no boot"
      else c_do "ativar $sv no boot"; add "systemctl enable '$sv'"; und "systemctl disable '$sv' 2>/dev/null"; fi
    done
    # versoes XUI antigas
    achou=0
    for sv in $ANTIGOS; do
      f=/etc/systemd/system/$sv; [ -f "$f" ] || continue; achou=1
      c_do "remover versao XUI antiga $sv"
      systemctl is-enabled "$sv" >/dev/null 2>&1 && { add "systemctl disable '$sv'"; und "systemctl enable '$sv'"; }
      bkp "$f"; add "rm -f '$f'"
    done
    for f in $ANTIGOS_ARQ; do [ -f "$f" ] || continue; achou=1
      c_do "remover versao XUI antiga $f"; bkp "$f"; add "rm -f '$f'"; done
    [ $achou = 1 ] && { add "systemctl daemon-reload"; und "systemctl daemon-reload"; }
    # irqbalance
    if ! systemctl cat irqbalance.service >/dev/null 2>&1; then c_ok "irqbalance nao instalado"
    else
      EST=$(systemctl is-enabled irqbalance.service 2>/dev/null); ATV=$(systemctl is-active irqbalance.service 2>/dev/null)
      if [ "$EST" = masked ] && [ "$ATV" != active ]; then c_ok "irqbalance parado e bloqueado (masked)"
      else
        c_do "parar, desativar e bloquear irqbalance (hoje: $EST, $ATV)"
        add "systemctl stop irqbalance.service; systemctl disable irqbalance.service 2>/dev/null; systemctl mask irqbalance.service"
        und "systemctl unmask irqbalance.service$( [ "$EST" = enabled ] && echo '; systemctl enable irqbalance.service')$( [ "$ATV" = active ] && echo '; systemctl start irqbalance.service')"
      fi
    fi
    # placas: aplica ja (por ultimo)
    REDE=1; RING_DO=0; PIN_DO=0
    for i in $(placas); do
      read -r RMX TMX RCU TCU <<< "$(ring_max "$i")"
      if [ "$RMX" -gt 0 ] && { [ "$RCU" -lt "$RMX" ] || [ "$TCU" -lt "$TMX" ]; }; then
        c_do "$i: ring rx $RCU/tx $TCU -> rx $RMX/tx $TMX  ** corta trafego por alguns segundos **"; RING_DO=1
        und "ethtool -G '$i' rx $RCU tx $TCU 2>/dev/null || true"
      else c_ok "$i: ring buffers no maximo ($RCU/$TCU)"; fi
      read -r FORA TOT <<< "$(pin_fora "$i")"
      if [ "$FORA" -gt 0 ]; then c_do "$i: pinagem padrao Ansible ($FORA de $TOT IRQs fora do lugar; nao corta trafego)"; PIN_DO=1
      else c_ok "$i: pinagem no padrao Ansible ($TOT IRQs)"; fi
    done
    [ -z "$(placas)" ] && c_sk "nenhuma placa de driver gerenciado pelo padrao Ansible"
    [ $RING_DO = 1 ] && add "systemctl restart nic-ring-buffers.service"
    [ $((RING_DO+PIN_DO+MUDOU_PIN)) -gt 0 ] && add "systemctl restart nic-irq-affinity.service"
    REDE=0
  fi
fi

REDE=0
# ----------------------------------------------------------- 2. governor ----
if tem 2; then
  ITEM="2"; echo "[2] Governor"
  if ! ls /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor >/dev/null 2>&1; then c_sk "sem cpufreq (VM?)"
  else
    CUR=$(cat /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor | sort | uniq -c | sort -rn | awk '{print $2}' | head -1)
    CFU=0; dpkg -l cpufrequtils 2>/dev/null | grep -q '^ii' && CFU=1
    CFGOK=1; [ "$CFU" = 1 ] && ! grep -qs '^GOVERNOR="performance"' /etc/default/cpufrequtils && CFGOK=0
    if [ "$CUR" = performance ] && [ "$CFGOK" = 1 ]; then c_ok "ja em performance"
    else
      c_do "governor $CUR -> performance$([ $CFU = 1 ] && echo ' (+ /etc/default/cpufrequtils)')"
      if [ "$CFU" = 1 ]; then
        bkp /etc/default/cpufrequtils
        [ -f /etc/default/cpufrequtils ] || und "rm -f /etc/default/cpufrequtils"
        add "echo 'GOVERNOR=\"performance\"' > /etc/default/cpufrequtils"
      fi
      add "for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > \$f; done"
      und "for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo $CUR > \$f; done"
    fi
  fi
fi

# ------------------------------------------------------------ 3. c-states ---
if tem 3; then
  ITEM="3"; echo "[3] C-states"
  DEEP=$(ls -d /sys/devices/system/cpu/cpu0/cpuidle/state* 2>/dev/null | awk -F'state' '$NF>=2' | wc -l)
  if [ "$DEEP" = 0 ]; then c_sk "nenhum C-state alem de C1 (driver $IDLEDRV)"
  elif [ "$(cat /sys/devices/system/cpu/cpu0/cpuidle/state2/disable)" = 1 ] && systemctl is-enabled xui-cpuidle.service >/dev/null 2>&1; then c_ok "C2+ ja desligados"
  else
    NAMES=$(for s in /sys/devices/system/cpu/cpu0/cpuidle/state*; do n=${s##*state}; [ "$n" -ge 2 ] && echo "$(cat $s/name)($(cat $s/latency)us)"; done | paste -sd' ')
    c_do "desligar $NAMES em $NCPU CPUs (runtime + xui-cpuidle.service)"
    add "cat > /usr/local/sbin/xui-cpuidle.sh <<'EOF'
#!/bin/bash
# Gerado por xui-setup.sh: desliga C-states de indice >= 2 (mantem POLL e C1)
for f in /sys/devices/system/cpu/cpu*/cpuidle/state*/disable; do
  n=\${f%/disable}; n=\${n##*state}
  [ \"\$n\" -ge 2 ] && echo 1 > \"\$f\"
done
exit 0
EOF
chmod 755 /usr/local/sbin/xui-cpuidle.sh"
    und "rm -f /usr/local/sbin/xui-cpuidle.sh"
    add "cat > /etc/systemd/system/xui-cpuidle.service <<'EOF'
[Unit]
Description=XUI: desliga C-states alem de C1 (xui-setup.sh)
After=sysinit.target
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/xui-cpuidle.sh
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
EOF"
    add "systemctl daemon-reload && systemctl enable --now xui-cpuidle.service"
    und "systemctl disable xui-cpuidle.service; rm -f /etc/systemd/system/xui-cpuidle.service; systemctl daemon-reload"
    und "for f in /sys/devices/system/cpu/cpu*/cpuidle/state*/disable; do echo 0 > \$f; done"
  fi
fi

# ------------------------------------------------------------ 4. orphans ----
if tem 4; then
  ITEM="4"; echo "[4] tcp_max_orphans"
  CUR=$(sysctl -n net.ipv4.tcp_max_orphans)
  if [ "$CUR" -ge 262144 ]; then c_ok "ja $CUR"
  else
    c_do "tcp_max_orphans $CUR -> 262144 (/etc/sysctl.d/90-xui-tuning.conf)"
    add "echo 'net.ipv4.tcp_max_orphans = 262144' > /etc/sysctl.d/90-xui-tuning.conf && sysctl -q -p /etc/sysctl.d/90-xui-tuning.conf"
    und "rm -f /etc/sysctl.d/90-xui-tuning.conf; sysctl -q -w net.ipv4.tcp_max_orphans=$CUR"
  fi
fi

# -------------------------------------------------------------- 5. tmpfs ----
if tem 5; then
  ITEM="5"; echo "[5] Teto do tmpfs dos streams (${TMPFS_PCT}% da RAM)"
  if [ "$(findmnt -no FSTYPE "$STREAMS" 2>/dev/null)" != tmpfs ]; then c_sk "$STREAMS nao e tmpfs"
  else
    USEDKB=$(df -k --output=used "$STREAMS" | tail -1 | tr -d ' ')
    CURKB=$(df -k --output=size "$STREAMS" | tail -1 | tr -d ' ')
    NEWKB=$(( MEMKB * TMPFS_PCT / 100 ))
    FSTAB_LINE=$(grep -nE "^[^#]*[[:space:]]${STREAMS}/?[[:space:]]+tmpfs" /etc/fstab | head -1)
    CURPCT=$(echo "$FSTAB_LINE" | grep -oE 'size=[^,[:space:]]+' | cut -d= -f2)
    if [ "$NEWKB" -lt $(( USEDKB * 4 )) ]; then
      c_wr "${TMPFS_PCT}% = $((NEWKB/1024/1024)) GB e menor que 4x o uso atual ($((USEDKB/1024)) MB). Use --tmpfs-pct maior. Pulando."
    elif [ "$CURPCT" = "${TMPFS_PCT}%" ]; then c_ok "ja ${TMPFS_PCT}% ($((CURKB/1024/1024)) GB)"
    else
      c_do "teto $((CURKB/1024/1024)) GB (${CURPCT:-?}) -> ${TMPFS_PCT}% = $((NEWKB/1024/1024)) GB | uso atual $((USEDKB/1024)) MB"
      add "mount -o remount,size=${TMPFS_PCT}% '$STREAMS'"
      und "mount -o remount,size=${CURPCT:-90%} '$STREAMS'"
      if [ -n "$FSTAB_LINE" ]; then
        LN=${FSTAB_LINE%%:*}
        bkp /etc/fstab
        if echo "$FSTAB_LINE" | grep -q 'size='; then
          add "sed -i '${LN}s/size=[^,[:space:]]*/size=${TMPFS_PCT}%/' /etc/fstab"
        else
          add "sed -i '${LN}s/\\(tmpfs[[:space:]]\\+\\)\\([^[:space:]]\\+\\)/\\1\\2,size=${TMPFS_PCT}%/2' /etc/fstab"
        fi
      else
        c_wr "linha do tmpfs nao encontrada no /etc/fstab: so o remount sera feito (perde no reboot)"
      fi
    fi
  fi
fi

# ------------------------------------------------------------------ 6. GRUB --
if tem 6; then
  ITEM="6"; echo "[6] Linha GRUB (vale so apos reboot)"
  G=/etc/default/grub
  if [ ! -f "$G" ] || ! command -v update-grub >/dev/null; then c_sk "sem /etc/default/grub ou update-grub"
  else
    P="tsc=reliable skew_tick=1 workqueue.power_efficient=0 iommu=pt"
    case ",$GRUB_OPC," in *,madvise,*) P="$P transparent_hugepage=madvise";; esac
    case ",$GRUB_OPC," in *,cstate,*) P="$P processor.max_cstate=1"; [ "$IDLEDRV" = intel_idle ] && P="$P intel_idle.max_cstate=1";; esac
    case ",$GRUB_OPC," in *,mitigations,*) P="$P mitigations=off"; c_wr "mitigations=off reduz a protecao do kernel contra quem rodar codigo na maquina";; esac
    ATUAL=$(sed -n 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/\1/p' "$G")
    NOVA="$ATUAL"
    for p in $P; do k=${p%%=*}; NOVA=$(echo " $NOVA " | sed -E "s/ ${k}(=[^ ]*)? / /g"); NOVA="$NOVA $p"; done
    NOVA=$(echo "$NOVA" | tr -s ' ' | sed 's/^ //;s/ $//')
    FALTA_BOOT=""
    for p in $P; do grep -qw -- "$p" /proc/cmdline || FALTA_BOOT="$FALTA_BOOT $p"; done
    if [ "$NOVA" = "$ATUAL" ] && [ -z "$FALTA_BOOT" ]; then c_ok "linha GRUB configurada e ja ativa no kernel em execucao"
    elif [ "$NOVA" = "$ATUAL" ]; then c_ok "linha GRUB configurada; aguardando REBOOT para ativar:$FALTA_BOOT"
    else
      c_do "GRUB_CMDLINE_LINUX_DEFAULT: \"$ATUAL\" -> \"$NOVA\" (mescla, nao apaga o que existe)"
      und "update-grub"   # registrado antes do backup: na reversao roda DEPOIS de restaurar o arquivo
      bkp "$G"
      add "sed -i 's|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"$NOVA\"|' $G && update-grub"
    fi
  fi
fi

# ------------------------------------------------------------------ resumo ---
echo
echo "================================ RESUMO ================================"
echo "  Ja feito:        $N_OK"; for x in "${FEITOS[@]+"${FEITOS[@]}"}"; do echo "     - $x"; done
echo "  A aplicar:       $N_DO"; for x in "${PENDENTES[@]+"${PENDENTES[@]}"}"; do echo "     - $x"; done
echo "  Nao se aplica:   $N_SK"; for x in "${PULADOS[@]+"${PULADOS[@]}"}"; do echo "     - $x"; done
echo "========================================================================"
echo

# ----------------------------------------------------------------- executar --
if [ "$(( ${#ACOES[@]} + ${#ACOES_REDE[@]} ))" = 0 ]; then echo "Nada a fazer: tudo ja esta aplicado."; exit 0; fi
if [ "$APLICAR" = 0 ] || [ "$SO_ANALISE" = 1 ]; then echo "ANALISE/SIMULACAO: nada foi alterado. Para aplicar: $0 --tudo"; exit 0; fi
[ "$AUTO" = 1 ] || { read -r -p "Aplicar as mudancas [MUDAR] acima? [s/N] " R; [[ "$R" =~ ^[sS]$ ]] || { echo "Cancelado."; exit 0; }; }

RUN="$STATE/run-$TS"; mkdir -p "$RUN"; export RUN
exec > >(tee -a "$RUN/log.txt") 2>&1
echo "== Aplicando em $(date '+%F %T')"
: > "$RUN/undo.sh"
for u in "${UNDO[@]+"${UNDO[@]}"}"; do echo "RUN=$RUN; $u" >> "$RUN/undo.sh"; done
ERR=0
roda(){ echo "+ ${1%%$'\n'*}"; if ! bash -c "RUN=$RUN; $1"; then echo "  ^ FALHOU"; ERR=1; fi; }
for a in "${ACOES[@]+"${ACOES[@]}"}"; do roda "$a"; done
if [ "${#ACOES_REDE[@]}" -gt 0 ]; then
  echo
  echo "== Item 1 (rede) por ultimo: ring buffer recria as filas (trafego cai por segundos); pinagem nao"
  for a in "${ACOES_REDE[@]}"; do roda "$a"; done
  journalctl -u nic-irq-affinity.service -n 2 --no-pager -o cat 2>/dev/null | sed 's/^/   /'
fi
echo
[ "$ERR" = 0 ] && echo "Concluido." || echo "Concluido com falhas (veja acima)."
tem 6 && grep -q "GRUB_CMDLINE" <<<"${PENDENTES[*]-}" && echo "GRUB atualizado: os parametros do item 6 so valem apos REBOOT (este script nao reinicia)."
echo "Log, backups e reversao em $RUN  |  desfazer: $0 --desfazer"
