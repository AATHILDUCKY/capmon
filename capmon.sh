#!/usr/bin/env bash
# capmon.sh — Lightweight capacity monitoring & reporting
#   - Collects CPU used %, Memory used %, and Network bandwidth (B/s) every run
#   - Keeps only last 7 days of samples (auto-prunes)
#   - Reports averages over last hour / N hours / last day / N days (N<7)
#   - Shows current disk used %
#   - Exports text or CSV
#
# Usage examples:
#   ./capmon.sh install                     # add cron (every 5 min) for current user
#   ./capmon.sh collect                     # one-off collect (cron uses this)
#   ./capmon.sh report --last-hours 6       # report for last 6 hours (text)
#   ./capmon.sh report --last-day           # report for last 24h
#   ./capmon.sh report --last-days 3        # report for last 3 days (N<7)
#   ./capmon.sh report --last-hours 12 --format csv --out ./capmon_12h.csv
#   ./capmon.sh --help
#
# Recommend: symlink to /usr/local/bin/capmon for convenience
#   sudo cp capmon.sh /usr/local/bin/capmon && sudo chmod +x /usr/local/bin/capmon
#   Then: capmon --help

set -euo pipefail

VERSION="1.0.0"

# ------------- Configuration (can be overridden via env) -----------------
: "${CAPMON_SAMPLE_SECONDS:=1}"            # seconds for point-in-time deltas
: "${CAPMON_RETENTION_DAYS:=7}"            # keep only last 7 days
: "${CAPMON_DATA_DIR:=}"                   # auto-chosen if empty
: "${CAPMON_LOG_BASENAME:=capmon.log}"     # CSV log filename
# ------------------------------------------------------------------------

# --- utilities ---
die() { echo "Error: $*" >&2; exit 1; }
info() { echo "[capmon] $*" >&2; }

script_abs_path() {
  local s="${BASH_SOURCE[0]}"
  while [ -h "$s" ]; do
    local d="$(cd -P "$(dirname "$s")" && pwd)"
    s="$(readlink "$s")"
    [[ "$s" != /* ]] && s="$d/$s"
  done
  (cd -P "$(dirname "$s")" && pwd)/"$(basename "$s")"
}

pick_data_dir() {
  if [[ -n "${CAPMON_DATA_DIR}" ]]; then
    echo "$CAPMON_DATA_DIR"
    return
  fi
  # Prefer system dir if writable, else per-user dir
  if [[ -w /var/lib ]]; then
    echo "/var/lib/capmon"
  else
    echo "${XDG_DATA_HOME:-$HOME/.local/share}/capmon"
  fi
}

DATA_DIR="$(pick_data_dir)"
LOG_FILE="$DATA_DIR/$CAPMON_LOG_BASENAME"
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

# CPU used % over CAPMON_SAMPLE_SECONDS window
cpu_used_pct() {
  # Read /proc/stat twice and compute delta
  local a b c d e f g h i j
  read -r _ a b c d e f g h i j < /proc/stat
  local idle1=$((d + e))
  local non1=$((a + b + c + f + g + h))
  local tot1=$((idle1 + non1))
  sleep "$CAPMON_SAMPLE_SECONDS"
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

# Network bandwidth (Bytes/sec) over CAPMON_SAMPLE_SECONDS
net_bandwidth_bps() {
  local b1 b2 dt
  b1=$(net_total_bytes)
  sleep "$CAPMON_SAMPLE_SECONDS"
  b2=$(net_total_bytes)
  dt=$CAPMON_SAMPLE_SECONDS
  if (( dt <= 0 )); then echo "0"; return; fi
  awk 'BEGIN{printf "%.2f", ('"$b2"'-'"$b1"')/'"$dt"' }'
}

# Disk used % (current; root fs)
disk_used_pct_now() {
  # Use root mount usage
  df -P / | awk 'NR==2{gsub(/%/,"",$5); print $5+0}'
}

write_header_if_needed() {
  if [[ ! -s "$LOG_FILE" ]]; then
    echo "# capmon log (epoch,iso8601,cpu_used_pct,mem_used_pct,net_bytes_per_sec)" >> "$LOG_FILE"
  fi
}

prune_old() {
  local cutoff=$(( $(now_epoch) - CAPMON_RETENTION_DAYS*24*3600 ))
  # Keep header lines and any sample >= cutoff
  awk -F, -v C="$cutoff" 'BEGIN{hdr=1}
    /^#/ {print; next}
    $1>=C {print}' "$LOG_FILE" > "$LOG_FILE.tmp" 2>/dev/null || true
  mv -f "$LOG_FILE.tmp" "$LOG_FILE"
}

collect_once() {
  require_cmds
  ensure_data_dir
  write_header_if_needed

  local ts epoch iso cpu mem net
  epoch="$(now_epoch)"
  iso="$(iso_from_epoch "$epoch")"

  # To compute CPU and NET over the same window, we sample both with the same sleeps.
  # Start network and CPU measurements back-to-back (two sleeps total).
  # First half: cpu sample #1 + net #1 are taken immediately, second half after sleep inside functions.
  cpu="$(cpu_used_pct)"   # includes a sleep
  mem="$(mem_used_pct)"
  net="$(net_bandwidth_bps)"  # includes another sleep

  printf "%s,%s,%s,%s,%s\n" "$epoch" "$iso" "$cpu" "$mem" "$net" >> "$LOG_FILE"
  prune_old
}

# --- range parsing ---

# Defaults: last 24 hours
RANGE_SECONDS=$((24*3600))
RANGE_DESC="last 1 day"

parse_range_flags() {
  local last_hours="" last_days="" flag
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --last-hour) RANGE_SECONDS=$((1*3600)); RANGE_DESC="last 1 hour"; shift ;;
      --last-day)  RANGE_SECONDS=$((24*3600)); RANGE_DESC="last 1 day"; shift ;;
      --last-hours)
        last_hours="${2:-}"; [[ -z "$last_hours" ]] && die "--last-hours requires a value"
        [[ "$last_hours" =~ ^[0-9]+$ ]] || die "--last-hours expects an integer"
        (( last_hours >= 1 && last_hours <= 168 )) || die "--last-hours 1..168"
        RANGE_SECONDS=$(( last_hours*3600 ))
        RANGE_DESC="last ${last_hours} hours"
        shift 2 ;;
      --last-days)
        last_days="${2:-}"; [[ -z "$last_days" ]] && die "--last-days requires a value"
        [[ "$last_days" =~ ^[0-9]+$ ]] || die "--last-days expects an integer"
        (( last_days >= 1 && last_days < 7 )) || die "--last-days must be 1..6 (N < 7)"
        RANGE_SECONDS=$(( last_days*24*3600 ))
        RANGE_DESC="last ${last_days} days"
        shift 2 ;;
      *) break ;;
    esac
  done
  echo "$@"  # return remaining args
}

# --- stats / reporting ---

calc_averages() {
  local start_epoch end_epoch
  end_epoch="$(now_epoch)"
  start_epoch=$(( end_epoch - RANGE_SECONDS ))

  if [[ ! -f "$LOG_FILE" ]]; then
    echo "NO_DATA"
    return
  fi

  # Filter samples within window, compute averages
  # CSV: epoch,iso,cpu,mem,netBps
  local out
  out="$(awk -F, -v S="$start_epoch" '
    BEGIN{count=0; sc=0; sm=0; sn=0}
    /^#/ {next}
    $1>=S { count++; sc+=$3; sm+=$4; sn+=$5 }
    END{
      if (count==0) {print "NONE"; exit}
      printf "OK,%d,%.6f,%.6f,%.6f\n", count, sc/count, sm/count, sn/count
    }
  ' "$LOG_FILE")"

  echo "$out;$start_epoch;$end_epoch"
}

report() {
  local fmt="text" out_path=""
  # parse range flags first
  local rest; rest=$(parse_range_flags "$@"); eval "set -- $rest"
  # parse output flags
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --format) fmt="${2:-}"; [[ "$fmt" =~ ^(text|csv)$ ]] || die "--format must be text|csv"; shift 2 ;;
      --out) out_path="${2:-}"; [[ -n "$out_path" ]] || die "--out requires a path"; shift 2 ;;
      *) die "Unknown option: $1" ;;
    esac
  done

  local res; res="$(calc_averages)"
  if [[ "$res" == "NO_DATA" ]]; then
    die "No data yet. Run 'capmon collect' (or wait for cron) to gather samples."
  fi
  local status data start_epoch end_epoch
  status="${res%%;*}"
  data="${res#*;}"
  start_epoch="${data#*;}"   # tricky; we will split cleanly
  # Better re-split:
  IFS=';' read -r rec_line start_epoch end_epoch <<< "$res"
  # rec_line: "OK,<count>,<avg_cpu>,<avg_mem>,<avg_netBps>"
  IFS=',' read -r ok count avg_cpu avg_mem avg_netBps <<< "$rec_line"
  if [[ "$ok" != "OK" ]]; then
    die "No samples in the requested window ($RANGE_DESC)."
  fi

  local disk_pct; disk_pct="$(disk_used_pct_now)"
  local start_iso end_iso
  start_iso="$(iso_from_epoch "$start_epoch")"
  end_iso="$(iso_from_epoch "$end_epoch")"

  # Convert avg_net from B/s to Mb/s for display (SI: 1e6 bytes ~ 8e6 bits ≈ Mb/s)
  # We’ll show Mbps (decimal megabits/sec).
  local avg_net_mbps
  avg_net_mbps="$(awk 'BEGIN{printf "%.2f", (('"$avg_netBps"'*8)/1000000)}')"

  if [[ "$fmt" == "text" ]]; then
    {
      echo "=== capmon report ($RANGE_DESC) ==="
      echo "Window:           $start_iso  →  $end_iso"
      echo "Samples:          $count"
      printf "Average CPU used:          %s%%\n" "$(fmt2 "$avg_cpu")"
      printf "Average Memory used:       %s%%\n" "$(fmt2 "$avg_mem")"
      printf "Average Network bandwidth: %s Mbps\n" "$avg_net_mbps"
      printf "Current Disk used:         %s%% (root /)\n" "$disk_pct"
    } | ( [[ -n "$out_path" ]] && tee "$out_path" || cat )
  else
    # CSV header + one line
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
  local cron_line="*/5 * * * * PATH=/usr/sbin:/usr/bin:/sbin:/bin CAPMON_DATA_DIR=\"$DATA_DIR\" CAPMON_SAMPLE_SECONDS=\"$CAPMON_SAMPLE_SECONDS\" \"$SCRIPT_PATH\" collect >> \"$DATA_DIR/cron.log\" 2>&1"
  # Install in current user's crontab if not already present
  local tmp
  tmp="$(mktemp)"
  crontab -l 2>/dev/null | sed '/capmon\.sh collect/d' > "$tmp" || true
  echo "$cron_line" >> "$tmp"
  crontab "$tmp"
  rm -f "$tmp"
  info "Cron installed: every 5 min -> collect (log: $DATA_DIR/cron.log)"
  info "Data dir: $DATA_DIR"
}

uninstall_cron() {
  local tmp
  tmp="$(mktemp)"
  crontab -l 2>/dev/null | sed '/capmon\.sh collect/d' > "$tmp" || true
  crontab "$tmp"
  rm -f "$tmp"
  info "Cron entries for capmon.sh removed (if any)."
}

print_help() {
  cat <<EOF
capmon v$VERSION — Capacity monitoring

USAGE:
  capmon install
      Set up a cron job (every 5 minutes) for the current user.
      Samples CPU used %, Memory used %, and Network bandwidth; keeps only last 7 days.

  capmon uninstall
      Remove any existing cron entries created by 'capmon install'.

  capmon collect
      Take one sample now and append to the datastore (also prunes >7 days automatically).

  capmon report [RANGE] [--format text|csv] [--out PATH]
      Show averages for CPU used %, Memory used %, Network bandwidth, and current Disk used %.

RANGE (choose one; defaults to --last-day):
      --last-hour                 Averages over the last 1 hour
      --last-hours N              Averages over the last N hours (1..168)
      --last-day                  Averages over the last 24 hours
      --last-days N               Averages over the last N days (1..6)  # N < 7

EXAMPLES:
  capmon report --last-hours 6
  capmon report --last-days 3 --format csv --out ./capmon_3d.csv

ENV OVERRIDES:
  CAPMON_SAMPLE_SECONDS   (default: 1)    # sampling window for CPU/Net deltas
  CAPMON_RETENTION_DAYS   (default: 7)    # days to retain (auto-pruned)
  CAPMON_DATA_DIR         (default: /var/lib/capmon or ~/.local/share/capmon)

FILES:
  Data dir:    $DATA_DIR
  Log file:    $LOG_FILE
  Cron log:    \$DATA_DIR/cron.log

NOTES:
  * Network bandwidth is reported as Mbps (decimal). Raw samples are stored as bytes/sec.
  * Disk used % is the current usage of the root filesystem (/).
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
