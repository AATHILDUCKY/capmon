#!/usr/bin/env bash
# cpmon.sh — Weekly capacity monitoring & reporting (fixed 7-day window)
#   - Collects CPU used %, Memory used %, and Network bandwidth (B/s) every run
#   - Keeps only the most recent 10080 samples (1-min cadence for 7 days)
#   - Reports weekly averages (over all retained samples)
#   - Shows current disk used %
#   - Exports text or CSV
#
# Usage examples:
#   ./cpmon.sh install               # add cron (every 1 min) for current user
#   ./cpmon.sh collect               # one-off collect (cron uses this)
#   ./cpmon.sh report                # weekly average over retained samples
#   ./cpmon.sh report --format csv --out ./cpmon_week.csv
#   ./cpmon.sh --help
#
# Recommend: symlink to /usr/local/bin/cpmon for convenience
#   sudo cp cpmon.sh /usr/local/bin/cpmon && sudo chmod +x /usr/local/bin/cpmon
#   Then: cpmon --help

set -euo pipefail

VERSION="1.2.0"

# ------------- Configuration (can be overridden via env) -----------------
: "${CPMON_SAMPLE_SECONDS:=1}"               # seconds for point-in-time deltas
: "${CPMON_RETENTION_COUNT:=10080}"          # keep exactly last 10080 samples (7 days @ 1 min)
: "${CPMON_DATA_DIR:=}"                      # auto-chosen if empty
: "${CPMON_LOG_BASENAME:=cpmon.log}"         # CSV log filename
# ------------------------------------------------------------------------

# --- utilities ---
die() { echo "Error: $*" >&2; exit 1; }
info() { echo "[cpmon] $*" >&2; }

script_abs_path() {
  local s="${BASH_SOURCE[0]}"
  while [ -h "$s" ]; do
    local d
    d="$(cd -P "$(dirname "$s")" && pwd)"
    s="$(readlink "$s")"
    [[ "$s" != /* ]] && s="$d/$s"
  done
  local dir
  dir="$(cd -P "$(dirname "$s")" && pwd)"
  echo "$dir/$(basename "$s")"
}

pick_data_dir() {
  if [[ -n "${CPMON_DATA_DIR}" ]]; then
    echo "$CPMON_DATA_DIR"
    return
  fi
  # Prefer system dir if writable, else per-user dir
  if [[ -w /var/lib ]]; then
    echo "/var/lib/cpmon"
  else
    echo "${XDG_DATA_HOME:-$HOME/.local/share}/cpmon"
  fi
}

DATA_DIR="$(pick_data_dir)"
LOG_FILE="$DATA_DIR/$CPMON_LOG_BASENAME"
SCRIPT_PATH="$(script_abs_path)"

require_cmds() {
  local missing=()
  for c in awk sed grep date df tr cut head tail wc; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if (( ${#missing[@]} )); then
    die "Missing required commands: ${missing[*]}"
  fi
}

ensure_data_dir() {
  mkdir -p "$DATA_DIR"
  # Attempt to secure perms for user directory
  if [[ "$DATA_DIR" == "$HOME"* ]]; then
    chmod 700 "$DATA_DIR" || true
  fi
}

now_epoch() { date +%s; }
iso_from_epoch() { date -d @"$1" '+%Y-%m-%dT%H:%M:%S%z'; }

fmt2() { awk 'BEGIN{printf "%.2f\n", '"$1"'}'; }

# --- collectors (Linux-only; tested on procfs layouts) ---

# CPU used % over CPMON_SAMPLE_SECONDS window
cpu_used_pct() {
  # Read /proc/stat twice and compute delta
  local a b c d e f g h i j
  read -r _ a b c d e f g h i j < /proc/stat
  local idle1=$((d + e))
  local non1=$((a + b + c + f + g + h))
  local tot1=$((idle1 + non1))
  sleep "$CPMON_SAMPLE_SECONDS"
  read -r _ a b c d e f g h i j < /proc/stat
  local idle2=$((d + e))
  local non2=$((a + b + c + f + g + h))
  local tot2=$((idle2 + non2))
  local dt=$((tot2 - tot1))
  local du=$((non2 - non1))
  if (( dt <= 0 )); then echo "0.00"; return; fi
  awk 'BEGIN{printf "%.2f", (100.0*'"$du"')/('"$dt"') }'
}

# Memory used % (instant)
mem_used_pct() {
  local total avail
  total=$(awk '/MemTotal:/ {print $2}' /proc/meminfo) || total=0
  avail=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo) || avail=0
  if [[ -z "$total" || -z "$avail" || "$total" -eq 0 ]]; then
    echo "0.00"; return
  fi
  awk 'BEGIN{printf "%.2f", (1-('"$avail"'/'"$total"'))*100 }'
}

# Sum of RX+TX bytes across all non-loopback interfaces
net_total_bytes() {
  # Columns: iface: rx_bytes ... tx_bytes ...
  awk 'NR>2{
    gsub(/:/,"",$1)
    iface=$1
    if (iface!="lo") sum+=($2 + $10)
  } END{printf "%.0f\n", sum+0}' /proc/net/dev
}

# Network bandwidth (Bytes/sec) over CPMON_SAMPLE_SECONDS
net_bandwidth_bps() {
  local b1 b2 dt
  b1=$(net_total_bytes)
  sleep "$CPMON_SAMPLE_SECONDS"
  b2=$(net_total_bytes)
  dt=$CPMON_SAMPLE_SECONDS
  if (( dt <= 0 )); then echo "0"; return; fi
  awk 'BEGIN{printf "%.2f", ('"$b2"'-'"$b1"')/'"$dt"' }'
}

# Disk used % (current; root fs)
disk_used_pct_now() {
  df -P / | awk 'NR==2{gsub(/%/,"",$5); print $5+0}'
}

write_header_if_needed() {
  if [[ ! -s "$LOG_FILE" ]]; then
    echo "# cpmon log (epoch,iso8601,cpu_used_pct,mem_used_pct,net_bytes_per_sec)" >> "$LOG_FILE"
  fi
}

# Keep only the most recent CPMON_RETENTION_COUNT data rows (plus header)
prune_old() {
  local max="${CPMON_RETENTION_COUNT}"
  # Count data lines (those starting with a digit)
  local data_count
  data_count=$(grep -c '^[0-9]' "$LOG_FILE" || true)
  if (( data_count > max )); then
    {
      grep '^#' "$LOG_FILE" || true
      grep '^[0-9]' "$LOG_FILE" | tail -n "$max"
    } > "$LOG_FILE.tmp"
    mv -f "$LOG_FILE.tmp" "$LOG_FILE"
  fi
}

collect_once() {
  require_cmds
  ensure_data_dir
  write_header_if_needed

  local epoch iso cpu mem net
  epoch="$(now_epoch)"
  iso="$(iso_from_epoch "$epoch")"

  # CPU includes a sleep; NET includes another sleep
  cpu="$(cpu_used_pct)"
  mem="$(mem_used_pct)"
  net="$(net_bandwidth_bps)"

  printf "%s,%s,%s,%s,%s\n" "$epoch" "$iso" "$cpu" "$mem" "$net" >> "$LOG_FILE"
  prune_old
}

# --- stats / reporting (weekly only) ---

calc_weekly_averages() {
  if [[ ! -f "$LOG_FILE" ]]; then
    echo "NO_DATA"
    return
  fi

  # Use all retained samples (<= 10080). Also capture first & last epochs for the window.
  awk -F, '
    /^[0-9]/ {
      if (first=="") first=$1;
      last=$1;
      count++; sc+=$3; sm+=$4; sn+=$5
    }
    END {
      if (count==0) { print "NONE"; exit }
      printf "OK,%d,%.6f,%.6f,%.6f,%s,%s\n", count, sc/count, sm/count, sn/count, first, last
    }
  ' "$LOG_FILE"
}

report() {
  local fmt="text" out_path=""
  # only output-related flags remain
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --format) fmt="${2:-}"; [[ "$fmt" =~ ^(text|csv)$ ]] || die "--format must be text|csv"; shift 2 ;;
      --out) out_path="${2:-}"; [[ -n "$out_path" ]] || die "--out requires a path"; shift 2 ;;
      *) die "Unknown option: $1" ;;
    esac
  done

  local out; out="$(calc_weekly_averages)"
  if [[ "$out" == "NO_DATA" ]]; then
    die "No data yet. Run 'cpmon collect' (or wait for cron) to gather samples."
  fi
  if [[ "$out" == "NONE" ]]; then
    die "No samples in the retained window."
  fi

  # Parse: OK,count,avg_cpu,avg_mem,avg_netBps,first_epoch,last_epoch
  IFS=',' read -r ok count avg_cpu avg_mem avg_netBps start_epoch end_epoch <<< "$out"
  [[ "$ok" == "OK" ]] || die "Unexpected aggregator output."

  local disk_pct start_iso end_iso
  disk_pct="$(disk_used_pct_now)"
  start_iso="$(iso_from_epoch "$start_epoch")"
  end_iso="$(iso_from_epoch "$end_epoch")"

  # Show Mbps (decimal)
  local avg_net_mbps
  avg_net_mbps="$(awk 'BEGIN{printf "%.2f", (('"$avg_netBps"'*8)/1000000)}')"

  if [[ "$fmt" == "text" ]]; then
    {
      echo "=== cpmon report (weekly window, up to ${CPMON_RETENTION_COUNT} samples) ==="
      echo "Window:           $start_iso  →  $end_iso"
      echo "Samples:          $count (of max ${CPMON_RETENTION_COUNT})"
      printf "Average CPU used:          %s%%\n" "$(fmt2 "$avg_cpu")"
      printf "Average Memory used:       %s%%\n" "$(fmt2 "$avg_mem")"
      printf "Average Network bandwidth: %s Mbps\n" "$avg_net_mbps"
      printf "Current Disk used:         %s%% (root /)\n" "$disk_pct"
    } | ( [[ -n "$out_path" ]] && tee "$out_path" || cat )
  else
    {
      echo "window_start_iso,window_end_iso,samples,avg_cpu_pct,avg_mem_pct,avg_net_mbps,disk_used_pct_now"
      printf "%s,%s,%s,%.2f,%.2f,%.2f,%s\n" \
        "$start_iso" "$end_iso" "$count" \
        "$(fmt2 "$avg_cpu")" "$(fmt2 "$avg_mem")" "$avg_net_mbps" "$disk_pct"
    } | ( [[ -n "$out_path" ]] && tee "$out_path" || cat )
  fi
}

# --- cron management ---

install_cron() {
  require_cmds
  ensure_data_dir
  write_header_if_needed
  # run every minute
  local cron_line="* * * * * PATH=/usr/sbin:/usr/bin:/sbin:/bin CPMON_DATA_DIR=\"$DATA_DIR\" CPMON_SAMPLE_SECONDS=\"$CPMON_SAMPLE_SECONDS\" CPMON_RETENTION_COUNT=\"$CPMON_RETENTION_COUNT\" \"$SCRIPT_PATH\" collect >> \"$DATA_DIR/cron.log\" 2>&1"
  # Remove any existing line for this script, then add fresh
  local tmp
  tmp="$(mktemp)"
  crontab -l 2>/dev/null | sed "\|$SCRIPT_PATH collect|d" > "$tmp" || true
  echo "$cron_line" >> "$tmp"
  crontab "$tmp"
  rm -f "$tmp"
  info "Cron installed: every 1 min -> collect (log: $DATA_DIR/cron.log)"
  info "Data dir: $DATA_DIR"
}

uninstall_cron() {
  local tmp
  tmp="$(mktemp)"
  crontab -l 2>/dev/null | sed "\|$SCRIPT_PATH collect|d" > "$tmp" || true
  crontab "$tmp"
  rm -f "$tmp"
  info "Cron entries for cpmon removed (if any)."
}

print_help() {
  cat <<EOF
cpmon v$VERSION — Capacity monitoring (weekly)

USAGE:
  cpmon install
      Set up a cron job (every 1 minute) for the current user.
      Samples CPU used %, Memory used %, and Network bandwidth; keeps only the last 10080 samples.

  cpmon uninstall
      Remove any existing cron entries created by 'cpmon install'.

  cpmon collect
      Take one sample now and append to the datastore (also trims to 10080 samples automatically).

  cpmon report [--format text|csv] [--out PATH]
      Show weekly (retained) averages for CPU used %, Memory used %, Network bandwidth, and current Disk used %.

EXAMPLES:
  cpmon report
  cpmon report --format csv --out ./cpmon_week.csv

ENV OVERRIDES:
  CPMON_SAMPLE_SECONDS   (default: 1)        # sampling window for CPU/Net deltas
  CPMON_RETENTION_COUNT  (default: 10080)    # number of samples to retain (weekly @ 1 min)
  CPMON_DATA_DIR         (default: /var/lib/cpmon or ~/.local/share/cpmon)

FILES:
  Data dir:    $DATA_DIR
  Log file:    $LOG_FILE
  Cron log:    \$DATA_DIR/cron.log

NOTES:
  * Network bandwidth is reported as Mbps (decimal). Raw samples are stored as bytes/sec.
  * Disk used % is the current usage of the root filesystem (/).
  * If you change the sampling cadence, update CPMON_RETENTION_COUNT accordingly.
EOF
}

# --- main ---

main() {
  local cmd="${1:-help}"; shift || true
  case "$cmd" in
    --help|-h|help) print_help ;;
    install) install_cron ;;
    uninstall) uninstall_cron ;;
    collect) collect_once ;;
    report) report "$@" ;;
    *) die "Unknown command: $cmd (try --help)" ;;
  esac
}

main "$@"
