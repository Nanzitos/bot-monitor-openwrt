#!/bin/sh

# Uso de RAM aproximado (0–100) via /proc/meminfo (BusyBox/OpenWrt).

mem_usage_percent() {
    awk '
    /^MemTotal:/ { t = $2 }
    /^MemFree:/ { f = $2 }
    /^MemAvailable:/ { a = $2 }
    END {
        if (!a) a = f
        if (!t) print "?"
        else printf "%d\n", (t - a) * 100 / t
    }' /proc/meminfo
}

# Log local (falhas Telegram, eventos); não falha se disco cheio.

monitor_log() {
    _msg="$1"
    _d="${LOG_DIR:-/var/log/monitor}"
    mkdir -p "$_d" 2>/dev/null || return 0
    _ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date)
    echo "$_ts $_msg" >> "$_d/monitor.log" 2>/dev/null || true
}

# Lock por mkdir (atómico). $1=nome $2=segundos de espera (padrão 0).
# Um lock cujo dono já morreu é descartado.
monitor_lock() {
    _lk="$STATE_DIR/lock_$1"
    _lk_wait="${2:-0}"
    mkdir -p "$STATE_DIR" 2>/dev/null || true
    while ! mkdir "$_lk" 2>/dev/null; do
        _lk_pid=$(cat "$_lk/pid" 2>/dev/null)
        if [ -n "$_lk_pid" ] && ! kill -0 "$_lk_pid" 2>/dev/null; then
            rm -rf "$_lk"
            continue
        fi
        [ "$_lk_wait" -le 0 ] && return 1
        _lk_wait=$((_lk_wait - 1))
        sleep 1
    done
    echo "$$" > "$_lk/pid"
}

monitor_unlock() {
    rm -rf "$STATE_DIR/lock_$1"
}
