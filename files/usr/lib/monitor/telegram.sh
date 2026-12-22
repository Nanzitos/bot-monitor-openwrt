#!/bin/sh

# Requer: configs.sh antes (TELEGRAM_TOKEN, TELEGRAM_CHAT_ID, STATE_DIR, LOG_DIR)

STATE_DIR="${STATE_DIR:-/tmp/monitor}"
LAST_UPDATE_FILE="${STATE_DIR}/telegram_last_update"

TG_CURL_OPTS="-sS --connect-timeout 10 --max-time 35"
# Limite do Telegram: 4096 caracteres. Contado em bytes ou caracteres, 3800 fica sempre abaixo.
TG_MAX_LEN=3800

# Corta por linha: nunca parte um caractere UTF-8 nem uma entidade HTML.
tg_truncate() {
    [ "${#1}" -le "$TG_MAX_LEN" ] && printf '%s' "$1" && return 0
    printf '%s\n' "$1" | awk -v max="$TG_MAX_LEN" '
        { n += length($0) + 1; if (n > max) { print "… (mensagem truncada)"; exit } print }'
}

# $1=texto $2=parse_mode (opcional). Falha também em erros HTTP (400, 429…).
tg_send() {
    [ -z "$TELEGRAM_TOKEN" ] && return 1
    _tg_text=$(tg_truncate "$1")
    if curl $TG_CURL_OPTS -f -X POST "https://api.telegram.org/bot${TELEGRAM_TOKEN}/sendMessage" \
        --data-urlencode "chat_id=${TELEGRAM_CHAT_ID}" \
        --data-urlencode "text=${_tg_text}" \
        ${2:+--data-urlencode "parse_mode=$2"} >/dev/null 2>&1
    then
        return 0
    fi
    mkdir -p "${LOG_DIR:-/var/log/monitor}" 2>/dev/null || true
    echo "$(date '+%Y-%m-%d %H:%M:%S') envio falhou (${2:-texto})" >> "${LOG_DIR:-/var/log/monitor}/telegram_send_errors.log" 2>/dev/null || true
    return 1
}

send_message() {
    tg_send "$1"
}

send_message_html() {
    tg_send "$1" HTML
}

# Texto simples de um ficheiro, repartido em várias mensagens por linha.
send_file_in_chunks() {
    _ch_prefix="$STATE_DIR/msg_chunk.$$"
    awk -v max="$TG_MAX_LEN" -v p="$_ch_prefix" '
        BEGIN { i = 100 }
        { l = length($0) + 1; if (n && n + l > max) { close(p "." i); i++; n = 0 } n += l; print > (p "." i) }' "$1"
    for _ch in "$_ch_prefix".*; do
        [ -f "$_ch" ] || continue
        send_message "$(cat "$_ch")"
        rm -f "$_ch"
    done
}

get_updates() {
    [ -z "$TELEGRAM_TOKEN" ] && printf '%s\n' '{"ok":false,"result":[]}' && return
    LAST_ID=$(cat "$LAST_UPDATE_FILE" 2>/dev/null)
    if [ -z "$LAST_ID" ]; then
        curl $TG_CURL_OPTS "https://api.telegram.org/bot${TELEGRAM_TOKEN}/getUpdates?timeout=25"
    else
        curl $TG_CURL_OPTS "https://api.telegram.org/bot${TELEGRAM_TOKEN}/getUpdates?offset=$((LAST_ID + 1))&timeout=25"
    fi
}
