#!/bin/bash -x

# SOURCES.LIST.D
rm -rf /etc/apt/sources.list.d/*
rm -rf /etc/apt/sources.list

tee /etc/apt/sources.list.d/debian.sources <<'EOF'
Types: deb deb-src
URIs: https://mirror.twds.com.tw/debian
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb deb-src
URIs: https://mirror.twds.com.tw/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

tee /etc/apt/sources.list.d/proxmox.sources <<'EOF'
Types: deb
URIs: https://mirror.twds.com.tw/proxmox/debian/pve
Suites: trixie
Components: pve-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
EOF

# UPDATE
apt update
apt full-upgrade -y

# FIX E1000E NIC
NIC=$(basename $(ls -l /sys/class/net/*/device/driver 2>/dev/null | grep e1000e | awk '{print $9}' | cut -d/ -f5) 2>/dev/null | head -n 1)

if [ -n "$NIC" ]; then
    apt update && apt install ethtool -y
    tee /etc/systemd/system/e1000e-fix.service <<EOF
[Unit]
Description=Disable NIC offloading for Intel E1000E interface $NIC
After=network.target

[Service]
Type=oneshot
ExecStart=/sbin/ethtool -K $NIC gso off gro off tso off tx off rx off rxvlan off txvlan off sg off
RemainAfterExit=true

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now e1000e-fix.service
    ethtool -k "$NIC"
else
    echo "E1000E not found"
fi

# ZRAM
apt update
apt install systemd-zram-generator -y

echo "[zram0]
zram-size = min(ram, 8192)" | tee /etc/systemd/zram-generator.conf

echo "vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0" | tee /etc/sysctl.d/99-zram.conf

# UPDATE.SH
tee /root/update.sh <<'EOF'
#!/bin/bash

# UPDATE LXC
CONTAINER_IDS=$(/usr/sbin/pct list | tail -n +2 | awk '{print $1}')

for VMID in $CONTAINER_IDS; do
    STATUS=$(/usr/sbin/pct status $VMID)
    if [[ "$STATUS" != "status: running" ]]; then
        echo "$VMID: NOT RUNNING."
        continue
    fi

    OSTYPE=$(/usr/sbin/pct config $VMID | grep "ostype" | awk '{print $2}')
    if [[ "$OSTYPE" != "debian" ]]; then
        echo "$VMID: '$OSTYPE', SKIPPED."
        continue
    fi

    echo "--- LXC $VMID ---"
    /usr/sbin/pct exec $VMID -- bash -c "apt update && apt upgrade -y && apt clean && apt autoremove -y && history -c && history -w"

    LXC_GLIBC_UPGRADE=$(/usr/sbin/pct exec $VMID -- bash -c "lsof -n -p 1 2>/dev/null | grep 'libc-.*\.so' | grep 'DEL'")
    if [ -n "$LXC_GLIBC_UPGRADE" ]; then
        echo "[!] LXC $VMID CORE LIBRARY UPDATED. REBOOT REQUIRED."
        /usr/sbin/pct reboot $VMID
    fi
done

# UPDATE
apt update
apt full-upgrade -y

REBOOT_NEEDED=0

# 1. CHECK KERNEL
RUNNING_KERNEL=$(uname -r)
LATEST_KERNEL=$(ls -v /boot/vmlinuz-* | grep -v 'debug' | tail -1 | sed 's|/boot/vmlinuz-||')

if [ "$RUNNING_KERNEL" != "$LATEST_KERNEL" ]; then
    echo "[!] KERNEL UPDATED. Running: $RUNNING_KERNEL, Latest: $LATEST_KERNEL."
    REBOOT_NEEDED=1
fi

# 2. CHECK CORE LIBRARY (GLIBC)
GLIBC_UPGRADE=$(lsof -n -p 1 | grep 'libc-.*\.so' | grep 'DEL')
if [ -n "$GLIBC_UPGRADE" ]; then
    echo "[!] CORE LIBRARY UPDATED."
    REBOOT_NEEDED=1
fi

# 3. CHECK CPU MICROCODE
BOOT_MICROCODE=$(journalctl -b -k | grep -i "microcode updated early" | awk -F'revision=' '{print $2}' | awk '{print $1}' | head -1)
CURRENT_MICROCODE=$(grep -m1 "microcode" /proc/cpuinfo | awk '{print $3}')

if [ -n "$BOOT_MICROCODE" ] && [ "$BOOT_MICROCODE" != "$CURRENT_MICROCODE" ]; then
    echo "[!] MICROCODE MISMATCHED DETECTED."
    REBOOT_NEEDED=1
fi

if [ "$REBOOT_NEEDED" -eq 1 ]; then
    echo "[!] REBOOT REQUIRED"
    /usr/bin/sleep 3
    /usr/sbin/reboot
else
    echo "No reboot required."
    exit 0
fi
EOF

chmod 755 -v /root/update.sh
(crontab -l 2>/dev/null; echo '0 4 * * 1 /root/update.sh > /root/update.log 2>&1') | crontab -

# SMARTCTL
tee /root/smartctl.sh <<'EOF'
#!/usr/bin/env bash
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

set -uo pipefail

LOG_FILE="/mnt/pve/pve_backup/smartctl.log"
STATE_DIR="/dev/shm/smartctl"

declare -A WATCH_ATTRS=(
  [5]=0
  [10]=0
  [184]=0
  [187]=0
  [188]=0
  [196]=0
  [197]=0
  [198]=0
  [199]=25
)

mkdir -p "$STATE_DIR"

TIMESTAMP="$(date '+%Y-%m-%d, %H:%M')"
RUN_OUTPUT=""

log() { RUN_OUTPUT+="$1"$'\n'; }

mapfile -t ALL_DISKS < <(lsblk -dno NAME,TYPE | awk '$2=="disk"{print $1}')

BOOT_DISKS=()
DISKS=()

for d in "${ALL_DISKS[@]}"; do
    [[ "$d" == zram* ]] && continue
    
    if lsblk -rno MOUNTPOINT "/dev/$d" 2>/dev/null | grep -qFx "/"; then
        BOOT_DISKS+=("$d")
        continue
    fi

    DISKS+=("$d")
done

if [[ ${#BOOT_DISKS[@]} -eq 0 ]]; then
    log "WARNING: could not determine boot disk automatically -- it was NOT excluded from this run."
    log ""
fi

if [[ ${#DISKS[@]} -eq 0 ]]; then
    log "${TIMESTAMP}:"
    log ""
    log "No non-boot disks found to check (boot disk(s) detected: ${BOOT_DISKS[*]:-none})."
    log ""
    {
        flock -w 30 9 || exit 1
        printf '%s' "$RUN_OUTPUT" >> "$LOG_FILE"
    } 9>>"$LOG_FILE"
    exit 0
fi

get_field() {
    grep -m1 -E "$2" "$1" | sed -E 's/^[^:]*:[[:space:]]*//'
}

get_health() {
    local h
    h="$(get_field "$1" '^SMART overall-health self-assessment test result')"
    [[ -z "$h" ]] && h="$(get_field "$1" '^SMART Health Status')"
    echo "${h:-UNKNOWN}"
}

get_attr_line() {
    awk -v id="$2" '
        {
            n=$1+0
            if (n==id && $1 ~ /^[0-9]+$/) { print; exit }
        }
    ' "$1"
}

get_attr_raw() {
    echo "$1" | awk '{print $10}' | grep -oE '^[0-9]+' | head -n1
}

get_temp() {
    local t
    t="$(grep -m1 -i '^Temperature:' "$1" | awk '{print $2}')"
    [[ -z "$t" ]] && t="$(awk '$2 ~ /^(Temperature_Celsius|Airflow_Temperature_Cel)$/ {print $10; exit}' "$1")"
    [[ -z "$t" ]] && t="$(grep -m1 -i '^Current Drive Temperature:' "$1" | awk '{print $4}')"
    echo "$t"
}

declare -A disk_label=()
declare -A disk_status=()
declare -A disk_current_block=()
declare -A disk_previous_block=()
ERROR_DISKS=()

for disk in "${DISKS[@]}"; do
    dev="/dev/$disk"
    raw_dump="$(mktemp)"
    trap 'rm -f "$raw_dump"' RETURN

    smartctl -a "$dev" >"$raw_dump" 2>/dev/null
    if [[ ! -s "$raw_dump" ]]; then
        disk_label["$disk"]="UNREADABLE"
        disk_status["$disk"]="[TEMP: N/A] [ERROR]"
        disk_current_block["$disk"]="(smartctl produced no output for this disk)"
        disk_previous_block["$disk"]="(no previous data)"
        ERROR_DISKS+=("$disk")
        rm -f "$raw_dump"
        continue
    fi

    model="$(get_field "$raw_dump" '^Device Model')"
    [[ -z "$model" ]] && model="$(get_field "$raw_dump" '^Model Number')"
    [[ -z "$model" ]] && model="unknown-model"

    serial="$(get_field "$raw_dump" '^Serial Number')"
    [[ -z "$serial" ]] && serial="unknown-serial"

    health="$(get_health "$raw_dump")"
    temp="$(get_temp "$raw_dump")"
    disk_label["$disk"]="$model $serial"

    state_file="$STATE_DIR/${disk}.state"
    prev_health="UNKNOWN"
    declare -A prev_line=()
    declare -A prev_raw=()

    if [[ -f "$state_file" ]]; then
        while IFS= read -r line; do
            case "$line" in
                HEALTH=*) prev_health="${line#HEALTH=}" ;;
                ATTR=*)
                    rest="${line#ATTR=}"
                    id="${rest%%|*}"
                    rest="${rest#*|}"
                    raw="${rest%%|*}"
                    full="${rest#*|}"
                    prev_raw["$id"]="$raw"
                    prev_line["$id"]="$full"
                    ;;
            esac
        done < "$state_file"
    fi

    is_error=0
    [[ "$health" != "PASSED" && "$health" != "OK" ]] && is_error=1

    current_block=""
    previous_block=""
    new_state="HEALTH=${health}"$'\n'

    for id in "${!WATCH_ATTRS[@]}"; do
        threshold="${WATCH_ATTRS[$id]}"
        line="$(get_attr_line "$raw_dump" "$id")"
        [[ -z "$line" ]] && continue

        raw="$(get_attr_raw "$line")"
        [[ -z "$raw" ]] && raw=0

        p_raw="${prev_raw[$id]:-0}"
        p_line="${prev_line[$id]:-  (no previous data)}"

        attr_error=0
        if   (( raw > threshold ));        then attr_error=1
        elif (( raw > 0 && raw > p_raw )); then attr_error=1
        fi

        if (( attr_error )); then
            is_error=1
            current_block+="$line"$'\n'
            previous_block+="$p_line"$'\n'
        fi

        new_state+="ATTR=${id}|${raw}|${line}"$'\n'
    done

    echo -n "$new_state" > "$state_file"
    unset prev_line prev_raw

    t_fmt="[TEMP: ${temp:-N/A}]"

    if (( is_error )); then
        [[ "$health" != "PASSED" && "$health" != "OK" ]] && current_block+="Overall health: $health"$'\n'
        [[ "$health" != "$prev_health" ]] && previous_block+="Overall health (previous run): $prev_health"$'\n'
        
        disk_status["$disk"]="$t_fmt [ERROR]"
        
        disk_current_block["$disk"]="${current_block%$'\n'}"
        disk_previous_block["$disk"]="${previous_block%$'\n'}"
        ERROR_DISKS+=("$disk")
    else
        disk_status["$disk"]="$t_fmt [OK]"
    fi

    rm -f "$raw_dump"
done

log "${TIMESTAMP}:"
log ""

for disk in "${DISKS[@]}"; do
    log "/dev/$disk: ${disk_label[$disk]}: ${disk_status[$disk]}"
done

if [[ ${#ERROR_DISKS[@]} -gt 0 ]]; then
    log ""
    log "ERROR LOG:"
    for disk in "${ERROR_DISKS[@]}"; do
        log "/dev/$disk: ${disk_label[$disk]}: ${disk_status[$disk]}"
        log ""
        log "CURRENT:"
        log "----------------------------------------------------------------------------------------------------"
        log "${disk_current_block[$disk]}"
        log "----------------------------------------------------------------------------------------------------"
        log "PREVIOUS:"
        log "----------------------------------------------------------------------------------------------------"
        log "${disk_previous_block[$disk]}"
        log "----------------------------------------------------------------------------------------------------"
        log ""
    done
fi

log ""

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null

{
    flock -w 30 9 || { echo "smartctl-watch: could not lock $LOG_FILE" >&2; exit 1; }
    printf '%s' "$RUN_OUTPUT" >> "$LOG_FILE"
} 9>>"$LOG_FILE"
EOF

chmod 755 -v /root/smartctl.sh
(crontab -l 2>/dev/null; echo '0 0 * * * /root/smartctl.sh') | crontab -
