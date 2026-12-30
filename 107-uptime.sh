#!/bin/bash -x

# REMOVE SOURCES.LIST
rm -f /etc/apt/sources.list

# SOURCES.LIST
tee /etc/apt/sources.list.d/debian.sources <<'EOF'
Types: deb deb-src
URIs: http://10.0.0.40/debian
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb deb-src
URIs: http://10.0.0.40/debian-security
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

# PACKAGES
apt update
apt upgrade -y
apt clean
apt autoremove -y

# SSH
sed -i 's/#PermitRootLogin prohibit-password/PermitRootLogin yes/' /etc/ssh/sshd_config && systemctl restart ssh.service

# TIMEZONE
timedatectl set-timezone Asia/Kuala_Lumpur

# UPTIME
set -e

BASE_DIR="/root/uptime"
CONF_FILE="$BASE_DIR/uptime.conf"
LOG_FILE="$BASE_DIR/uptime.log"
DATA_DIR="$BASE_DIR/data"
WWW_DIR="/var/www/uptime"
NGINX_CONF="/etc/nginx/sites-available/uptime"
CHECK_SCRIPT="$BASE_DIR/check.sh"

echo "[1/7] INSTALL DEPENDENCIES"
apt update
apt install -y nginx iputils-ping curl

echo "[2/7] CREATE DIRECTORIES"
mkdir -p "$BASE_DIR"
mkdir -p "$DATA_DIR"
mkdir -p "$WWW_DIR"

echo "[3/7] WRITE DEFAULT CONFIG"
if [ ! -f "$CONF_FILE" ]; then
cat > "$CONF_FILE" << 'EOF'
# uptime.conf
#
# Format: name | target
#
# IP (ping): opnsense | 10.0.0.1
# HTTP/HTTPS (curl): Jellyfin | http://10.0.0.42:8096
#
# Changes take effect on the next hourly check, no restart needed.

opnsense | 10.0.0.1
switch | 10.0.0.10
wap | 10.0.0.11
wap2 | 10.0.0.12
server | 10.0.0.21
server2 | 10.0.0.22
server3 | 10.0.0.23
server4 | 10.0.0.24
vaultwarden | 10.0.0.45
qbittorrent | 10.0.0.44
jellyfin | http://10.0.0.43:8096
navidrome | http://10.0.0.43:4533
prowlarr | http://10.0.0.43:9696
radarr | http://10.0.0.43:7878
sonarr | http://10.0.0.43:8989
lidarr | http://10.0.0.43:8686
bazarr | http://10.0.0.43:6767
ntfy | 10.0.0.46
oglab | https://oglab.cc
website | https://oggyproduction.com
cloud | https://cloud.oggyproduction.com
dns | 1.1.1.1
dns | 1.0.0.1
dns | 9.9.9.9
dns | 149.112.112.112
dns | 8.8.8.8
dns | 8.8.4.4
EOF
echo "CONFIG: $CONF_FILE"
else
echo "CONFIG EXISTS, SKIP"
fi

echo "[4/7] WRITE CHECK SCRIPT"
cat > "$CHECK_SCRIPT" << 'CHECKEOF'
#!/bin/bash
# check.sh

BASE_DIR="/root/uptime"
CONF_FILE="$BASE_DIR/uptime.conf"
DATA_DIR="$BASE_DIR/data"
LOG_FILE="$BASE_DIR/uptime.log"
ERROR_LOG="$BASE_DIR/error.log"
WWW_DIR="/var/www/uptime"

NOW=$(date '+%Y-%m-%d %H:%M')
TS=$(date '+%s')
CUTOFF_24H=$((TS - 86400))

echo "[$NOW] Starting check..." >> "$LOG_FILE"

# CHECK TARGETS
while IFS='|' read -r name target; do
    name=$(echo "$name" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    target=$(echo "$target" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [[ -z "$name" || "$name" == \#* ]] && continue

    # Include target in slug so duplicate names (e.g. dns) stay separate
    slug=$(echo "${name}_${target}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/_/g')
    datafile="$DATA_DIR/${slug}.log"

    status="DOWN"
    ping_ms="—"

    if [[ "$target" == http://* || "$target" == https://* ]]; then
        result=$(curl -o /dev/null -s -w "%{http_code} %{time_total}" \
            --max-time 10 --connect-timeout 5 "$target" 2>/dev/null || true)
        http_code=$(echo "$result" | awk '{print $1}')
        time_total=$(echo "$result" | awk '{print $2}')
        if [[ "$http_code" =~ ^[23] ]]; then
            status="UP"
            ping_ms=$(awk -v t="${time_total:-0}" 'BEGIN {printf "%.0f", t * 1000}')
        fi
    else
        result=$(ping -c 1 -W 5 "$target" 2>/dev/null | grep 'time=' || true)
        if [[ -n "$result" ]]; then
            status="UP"
            ping_ms=$(echo "$result" | grep -oP 'time=\K[0-9.]+' | awk '{printf "%.0f", $1}')
        fi
    fi

    # Record check and prune entries older than 24h
    echo "${TS}|${status}|${ping_ms}" >> "$datafile"
    awk -F'|' -v c="$CUTOFF_24H" '$1 >= c' "$datafile" > "${datafile}.tmp" && mv "${datafile}.tmp" "$datafile"

    # Log only DOWN events to error.log
    if [[ "$status" == "DOWN" ]]; then
        err_time=$(date '+%H:%M:%S')
        echo "${TS}|${err_time}|${name}|${target}" >> "$ERROR_LOG"
    fi

    echo "[$NOW]   $name ($target) -> $status ${ping_ms}ms" >> "$LOG_FILE"

done < "$CONF_FILE"

# Prune error.log to last 24h and cap uptime.log size
if [[ -f "$ERROR_LOG" ]]; then
    awk -F'|' -v c="$CUTOFF_24H" '$1 >= c' "$ERROR_LOG" > "${ERROR_LOG}.tmp" && mv "${ERROR_LOG}.tmp" "$ERROR_LOG"
fi
tail -n 500 "$LOG_FILE" > "${LOG_FILE}.tmp" && mv "${LOG_FILE}.tmp" "$LOG_FILE"

# BUILD STATUS ROWS
ROWS=""
TOTAL=0
UP_COUNT=0
DOWN_COUNT=0

color_pct() {
    local p="$1"
    if [[ "$p" == "—" ]]; then
        echo "white"
    else
        awk -v p="$p" 'BEGIN { if (p >= 99) print "green"; else if (p >= 90) print "yellow"; else print "red" }'
    fi
}

while IFS='|' read -r name target; do
    name=$(echo "$name" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    target=$(echo "$target" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    [[ -z "$name" || "$name" == \#* ]] && continue

    TOTAL=$((TOTAL + 1))
    slug=$(echo "${name}_${target}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9]/_/g')
    datafile="$DATA_DIR/${slug}.log"

    if [[ -f "$datafile" && -s "$datafile" ]]; then
        last=$(tail -n 1 "$datafile")
        cur_status=$(echo "$last" | cut -d'|' -f2)
        cur_ping=$(echo "$last" | cut -d'|' -f3)
    else
        cur_status="DOWN"
        cur_ping="—"
    fi

    total_24h=0
    up_24h=0
    if [[ -f "$datafile" ]]; then
        while IFS='|' read -r t s p; do
            [[ "$t" -ge "$CUTOFF_24H" ]] || continue
            total_24h=$((total_24h + 1))
            [[ "$s" == "UP" ]] && up_24h=$((up_24h + 1))
        done < "$datafile"
    fi

    if [[ $total_24h -gt 0 ]]; then
        pct_24h=$(awk -v u="$up_24h" -v t="$total_24h" 'BEGIN {printf "%.1f", (u * 100) / t}')
    else
        pct_24h="—"
    fi

    if [[ "$cur_status" == "UP" ]]; then
        UP_COUNT=$((UP_COUNT + 1))
        status_class="green"
        status_label="[ UP ]"
        ping_class="green"
        [[ "$cur_ping" != "—" && "$cur_ping" -ge 200 ]] && ping_class="yellow"
    else
        DOWN_COUNT=$((DOWN_COUNT + 1))
        status_class="red"
        status_label="[DOWN]"
        ping_class="white"
        cur_ping="—"
    fi

    c24=$(color_pct "$pct_24h")
    [[ "$pct_24h" != "—" ]] && pct_24h="${pct_24h}%"
    [[ "$cur_ping" != "—" ]] && cur_ping="${cur_ping} ms"

    ROWS="${ROWS}
      <div class=\"row\">
        <span class=\"col-status ${status_class}\">${status_label}</span>
        <span class=\"col-name\">${name}</span>
        <span class=\"col-target\">${target}</span>
        <span class=\"col-ping ${ping_class}\">${cur_ping}</span>
        <span class=\"col-u24 ${c24}\">${pct_24h}</span>
      </div>"

done < "$CONF_FILE"

# BUILD ERROR LOG ROWS (newest first)
LOG_ROWS=""
ERR_COUNT=0
if [[ -f "$ERROR_LOG" && -s "$ERROR_LOG" ]]; then
    while IFS='|' read -r e_ts e_time e_name e_target; do
        [[ -z "$e_time" ]] && continue
        ERR_COUNT=$((ERR_COUNT + 1))
        LOG_ROWS="${LOG_ROWS}
      <div class=\"log-row\">${e_time}: <span class=\"red\">[DOWN]</span> ${e_name} | ${e_target}</div>"
    done < <(tac "$ERROR_LOG")
fi

if [[ $ERR_COUNT -eq 0 ]]; then
    LOG_ROWS="<div class=\"log-empty\">no down events in the last 24h</div>"
    LOG_TAB_CLASS=""
else
    LOG_TAB_CLASS="red"
fi

# CALCULATE NEXT CRON RUN (:30)
CUR_MIN=$(date '+%-M')
if [[ $CUR_MIN -lt 30 ]]; then
    NEXT_TS=$(date -d "$(date '+%Y-%m-%d %H:30:00')" '+%s')
else
    NEXT_TS=$(date -d "$(date '+%Y-%m-%d %H:30:00') + 1 hour" '+%s')
fi

cat > "$WWW_DIR/index.html" << HTMLEOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<title>uptime</title>
<style>
  *, *::before, *::after { box-sizing: border-box; margin: 0; padding: 0; }
  body { background: #0d0d0d; font-family: 'Courier New', Courier, monospace; font-size: 14px; color: #e8e8e8; padding: 2rem; }
  .wrap { max-width: 900px; margin: 0 auto; }
  .topbar { display: flex; align-items: baseline; gap: 2rem; margin-bottom: 1.5rem; flex-wrap: wrap; }
  .tabs { display: flex; gap: 1rem; }
  .tab { background: none; border: none; font: inherit; color: #777; cursor: pointer; padding: 0; }
  .tab:hover { color: #e8e8e8; }
  .tab.active { color: #5fafd7; text-decoration: underline; text-underline-offset: 4px; }
  .tab.red { color: #d75f5f; }
  .hidden { display: none; }
  .cyan   { color: #5fafd7; }
  .green  { color: #5faf5f; }
  .red    { color: #d75f5f; }
  .yellow { color: #d7af5f; }
  .white  { color: #e8e8e8; }
  .header, .row { display: grid; grid-template-columns: 7ch 22ch 1fr 9ch 7ch; align-items: center; padding: 5px 0; column-gap: 1.5ch; }
  .header { padding-bottom: 8px; border-bottom: 1px solid #222; margin-bottom: 4px; }
  .col-name, .col-target { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .log-row { padding: 5px 0; border-bottom: 1px solid #181818; word-break: break-all; }
  .log-empty { color: #777; padding: 10px 0; }
  .footer { display: flex; gap: 2rem; flex-wrap: wrap; margin-top: 1.25rem; }
  @media (max-width: 768px) {
    body { padding: 1rem; font-size: 12px; }
    .header { display: none; }
    .row { display: grid; grid-template-columns: 7ch 1fr auto; grid-template-rows: auto auto; column-gap: 8px; row-gap: 2px; padding: 10px 0; border-top: 1px solid #1c1c1c; }
    .col-status { grid-column: 1; grid-row: 1; }
    .col-name   { grid-column: 2; grid-row: 1; }
    .col-u24    { grid-column: 3; grid-row: 1; text-align: right; }
    .col-ping   { grid-column: 1; grid-row: 2; font-size: 11px; }
    .col-target { grid-column: 2 / 4; grid-row: 2; font-size: 11px; }
  }
</style>
</head>
<body>
<div class="wrap">

  <div class="topbar">
    <span class="cyan">uptime</span>
    <div class="tabs">
      <button class="tab active" onclick="showTab('status', this)">[status]</button>
      <button class="tab ${LOG_TAB_CLASS}" onclick="showTab('log', this)">[log: ${ERR_COUNT}]</button>
    </div>
    <span class="white" id="next"></span>
  </div>

  <div id="tab-status">
    <div class="header">
      <span>status</span>
      <span>name</span>
      <span>target</span>
      <span>ping</span>
      <span>24h</span>
    </div>

    ${ROWS}

    <div class="footer">
      <span>total: ${TOTAL}</span>
      <span class="green">up: ${UP_COUNT}</span>
      <span class="red">down: ${DOWN_COUNT}</span>
    </div>
  </div>

  <div id="tab-log" class="hidden">
    ${LOG_ROWS}
  </div>

  <script>
    function showTab(name, btn) {
      document.getElementById('tab-status').classList.toggle('hidden', name !== 'status');
      document.getElementById('tab-log').classList.toggle('hidden', name !== 'log');
      document.querySelectorAll('.tab').forEach(function(b) { b.classList.remove('active'); });
      btn.classList.add('active');
    }

    var nextRun = ${NEXT_TS}000;
    function tick() {
      var diff = Math.floor((nextRun - Date.now()) / 1000);
      if (diff < 0) diff = 0;
      var m = Math.floor(diff / 60), s = diff % 60;
      document.getElementById('next').textContent =
        'refresh: ' + (m < 10 ? '0' : '') + m + 'm ' + (s < 10 ? '0' : '') + s + 's';
    }
    tick(); setInterval(tick, 1000);
  </script>

</div>
</body>
</html>
HTMLEOF

echo "[$NOW] Dashboard regenerated." >> "$LOG_FILE"
CHECKEOF

chmod +x "$CHECK_SCRIPT"

echo "[5/7] CONFIGURE NGINX"
cat > "$NGINX_CONF" << 'EOF'
server {
    listen 80;
    server_name _;

    root /var/www/uptime;
    index index.html;

    location / {
        try_files $uri $uri/ =404;
    }
}
EOF

ln -sf "$NGINX_CONF" /etc/nginx/sites-enabled/uptime
rm -f /etc/nginx/sites-enabled/default

nginx -t && systemctl reload nginx
echo "NGINX CONFIGURED AND RELOADED"

echo "[6/7] INSTALL CRON JOB"
CRON_LINE="30 * * * * $CHECK_SCRIPT >> $LOG_FILE 2>&1"
(crontab -l 2>/dev/null || true) | grep -v "$CHECK_SCRIPT" | { cat; echo "$CRON_LINE"; } | crontab -
echo "CRON JOB: EVERY HOUR AT :30"

echo "[7/7] RUN FIRST CHECK"
bash "$CHECK_SCRIPT"

echo "DONE!"
echo "DASHBOARD: http://$(hostname -I | awk '{print $1}')/"
echo "CONFIG:    $CONF_FILE"
echo "LOGS:      $LOG_FILE"
echo "DATA:      $DATA_DIR"
