#!/bin/sh

ENV_FILE="/etc/monitor/config.env"
[ -f "$ENV_FILE" ] || exit 1
. "$ENV_FILE"

STATE_DIR="${STATE_DIR:-/tmp/monitor}"
LOG_DIR="${LOG_DIR:-/var/log/monitor}"
ALLOWLIST="${ALLOWLIST:-/etc/monitor/mac_allowlist}"
BLOCKLIST="${BLOCKLIST:-/etc/monitor/mac_blocklist}"

# $1=nome $2=valor $3=placeholder; acumula só o NOME em MONITOR_CONFIG_ERRORS.
monitor_config_require() {
    case "$2" in
        "$3") ;;
        *[![:space:]]*) return 0 ;;
    esac
    MONITOR_CONFIG_ERRORS="${MONITOR_CONFIG_ERRORS:+$MONITOR_CONFIG_ERRORS, }$1"
}

# Não termina o processo: mac_acl.sh tem de aplicar a ACL mesmo sem Telegram configurado.
monitor_validate_config() {
    MONITOR_CONFIG_ERRORS=""
    monitor_config_require TELEGRAM_TOKEN "$TELEGRAM_TOKEN" YOUR_TOKEN
    monitor_config_require TELEGRAM_CHAT_ID "$TELEGRAM_CHAT_ID" YOUR_CHAT_ID
    monitor_config_require TELEGRAM_USER_ID "$TELEGRAM_USER_ID" YOUR_USER_ID
    monitor_config_require SECRET "$SECRET" CHANGE_ME

    _cfg_mark="$STATE_DIR/config_invalid"
    if [ -z "$MONITOR_CONFIG_ERRORS" ]; then
        MONITOR_CONFIG_OK=1
        rm -f "$_cfg_mark"
        return 0
    fi

    MONITOR_CONFIG_OK=0
    [ "$(cat "$_cfg_mark" 2>/dev/null)" = "$MONITOR_CONFIG_ERRORS" ] && return 0
    mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null || true
    echo "$(date '+%Y-%m-%d %H:%M:%S') config: invalido - $MONITOR_CONFIG_ERRORS" >> "$LOG_DIR/monitor.log" 2>/dev/null || true
    echo "$MONITOR_CONFIG_ERRORS" > "$_cfg_mark" 2>/dev/null || true
}

monitor_validate_config
