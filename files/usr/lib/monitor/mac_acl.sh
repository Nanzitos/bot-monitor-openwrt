#!/bin/sh
# Regras nftables (família bridge) para blocklist e opcionalmente só permitir MAC da allowlist.
# OpenWrt com nft + bridge (fw4). Se nft falhar, regista em monitor.log.

. /usr/lib/monitor/configs.sh || exit 1
. /usr/lib/monitor/utils.sh

# MACs válidos (minúsculas, sem repetidos) dos ficheiros dados ou do stdin.
monitor_mac_list_valid() {
    awk '
        { gsub(/[ \t\r]/, ""); m = tolower($0) }
        length(m) == 17 && m ~ /^([0-9a-f][0-9a-f]:)+[0-9a-f][0-9a-f]$/ && !seen[m]++ { print m }
    ' "$@"
}

monitor_mac_in_file() {
    [ -f "$2" ] && monitor_mac_list_valid "$2" | grep -qxF "$1"
}

# Remove um MAC de um ficheiro, preservando comentários (mesmo que fique vazio).
monitor_mac_file_remove_line() {
    _file="$1"
    _mac="$2"
    [ -f "$_file" ] || return 0
    awk -v mac="$_mac" '
        { m = tolower($0); gsub(/[ \t\r]/, "", m) }
        m != tolower(mac) { print }
    ' "$_file" > "${_file}.new" && mv "${_file}.new" "$_file"
}

monitor_mac_file_add_line() {
    [ -f "$1" ] || touch "$1"
    monitor_mac_in_file "$2" "$1" && return 0
    [ -n "$(tail -c 1 "$1")" ] && echo >> "$1"
    echo "$2" >> "$1"
}

# Infraestrutura que nunca pode ser bloqueada: interfaces do router, gateways e MAC_PROTECTED.
monitor_protected_macs() {
    {
        cat /sys/class/net/*/address 2>/dev/null
        for _pm in $MAC_PROTECTED; do
            echo "$_pm"
        done
        { ip route show default; echo "--"; ip neigh show; } 2>/dev/null | awk '
            $0 == "--" { neigh = 1; next }
            !neigh { for (i = 1; i < NF; i++) if ($i == "via") gw[$(i + 1)] = 1; next }
            $1 in gw { for (i = 1; i < NF; i++) if ($i == "lladdr") print $(i + 1) }'
    } | monitor_mac_list_valid | grep -vxF -e 00:00:00:00:00:00 -e ff:ff:ff:ff:ff:ff
}

monitor_mac_is_protected() {
    monitor_protected_macs | grep -qxF "$1"
}

# $1=MAC. 0=ok, 1=ocupado, 2=listas gravadas mas nft falhou.
monitor_mac_authorize() {
    monitor_lock acl 15 || return 1
    monitor_mac_file_remove_line "$BLOCKLIST" "$1"
    monitor_mac_file_add_line "$ALLOWLIST" "$1"
    _slug=$(echo "$1" | tr ':' '_')
    rm -f "$STATE_DIR/block_prompt/$_slug" "$STATE_DIR/block_prompt_ignore/$_slug"
    _rc=0
    monitor_apply_mac_acl || _rc=2
    monitor_unlock acl
    return "$_rc"
}

# Mesmos códigos; 3=MAC protegido.
monitor_mac_block() {
    monitor_mac_is_protected "$1" && return 3
    monitor_lock acl 15 || return 1
    monitor_mac_file_remove_line "$ALLOWLIST" "$1"
    monitor_mac_file_add_line "$BLOCKLIST" "$1"
    rm -f "$STATE_DIR/block_prompt/$(echo "$1" | tr ':' '_')"
    _rc=0
    monitor_apply_mac_acl || _rc=2
    monitor_unlock acl
    return "$_rc"
}

# $1=nome do set $2=ficheiro de MACs (pode estar vazio)
monitor_acl_render_set() {
    awk -v name="$1" '
        { m = m (NR > 1 ? ", " : "") $0 }
        END { print " set " name " { type ether_addr; " (m == "" ? "" : "elements = { " m " }") " }" }' "$2"
}

# $1=ficheiro de MACs bloqueados $2=ficheiro de permitidos ou "" $3=expressão nft que limita à bridge.
# prerouting apanha também o tráfego para o router/Internet, que não passa em forward.
monitor_acl_render() {
    echo "add table bridge monitor_acl"
    echo "delete table bridge monitor_acl"
    echo "table bridge monitor_acl {"
    monitor_acl_render_set block_m "$1"
    [ -n "$2" ] && monitor_acl_render_set allow_m "$2"
    echo " chain prerouting {"
    echo "  type filter hook prerouting priority -150; policy accept;"
    echo "  $3 ether saddr @block_m drop"
    if [ -n "$2" ]; then
        echo "  $3 ether saddr @allow_m accept"
        echo "  $3 drop"
    fi
    echo " }"
    echo "}"
}

# Carrega numa só transação (sem janela sem regras; se falhar, ficam as anteriores).
monitor_acl_load() {
    monitor_acl_render "$_acl_block" "$_acl_allow" "$1" > "$_acl_new"
    cmp -s "$_acl_new" "$STATE_DIR/mac_acl.nft" 2>/dev/null && \
        nft list table bridge monitor_acl >/dev/null 2>&1 && return 0
    nft -f "$_acl_new" 2>/dev/null || return 1
    cp "$_acl_new" "$STATE_DIR/mac_acl.nft"
    monitor_log "mac_acl: regras aplicadas (bridge $LAN_BRIDGE enforce=$MAC_ENFORCE)"
}

monitor_apply_mac_acl() {
    LAN_BRIDGE="${LAN_BRIDGE:-br-lan}"
    MAC_ENFORCE="${MAC_ENFORCE:-0}"

    mkdir -p "$STATE_DIR" 2>/dev/null || true
    [ -f "$BLOCKLIST" ] || touch "$BLOCKLIST"
    [ -f "$ALLOWLIST" ] || touch "$ALLOWLIST"

    command -v nft >/dev/null 2>&1 || {
        monitor_log "mac_acl: nft indisponivel — instale nftables"
        return 1
    }

    _acl_new="$STATE_DIR/mac_acl.$$.nft"
    _acl_block="$STATE_DIR/mac_acl.$$.block"
    _acl_prot="$STATE_DIR/mac_acl.$$.prot"
    _acl_allow=""

    monitor_protected_macs > "$_acl_prot"
    monitor_mac_list_valid "$BLOCKLIST" | awk -v p="$_acl_prot" '
        BEGIN { while ((getline l < p) > 0) prot[l] = 1 }
        !($0 in prot)' > "$_acl_block"

    if [ "$MAC_ENFORCE" = "1" ]; then
        if [ -n "$(monitor_mac_list_valid "$ALLOWLIST")" ]; then
            _acl_allow="$STATE_DIR/mac_acl.$$.allow"
            monitor_mac_list_valid "$ALLOWLIST" "$_acl_prot" > "$_acl_allow"
        else
            monitor_log "mac_acl: MAC_ENFORCE=1 mas allowlist vazia — enforce ignorado"
        fi
    fi

    _acl_rc=0
    rm -f "$STATE_DIR/mac_acl_by_port"
    if ! monitor_acl_load "meta ibrname \"$LAN_BRIDGE\""; then
        # Sem kmod-nft-bridge não há ibrname: usar as portas atuais da bridge (revisto a cada tick).
        _ports=$(ls "/sys/class/net/$LAN_BRIDGE/brif" 2>/dev/null | awk '{ printf "%s\"%s\"", (NR > 1 ? ", " : ""), $0 }')
        touch "$STATE_DIR/mac_acl_by_port"
        if [ -z "$_ports" ] || ! monitor_acl_load "iifname { $_ports }"; then
            monitor_log "mac_acl: regras NAO aplicadas em $LAN_BRIDGE (bridge sem portas ou kernel sem suporte; tente opkg install kmod-nft-bridge)"
            _acl_rc=1
        fi
    fi

    rm -f "$_acl_new" "$_acl_block" "$_acl_prot" ${_acl_allow:+"$_acl_allow"}
    return "$_acl_rc"
}
