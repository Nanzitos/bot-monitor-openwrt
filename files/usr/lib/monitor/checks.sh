#!/bin/sh
# Funções de monitorização partilhadas (ash / OpenWrt).
# Requer: configs.sh, utils.sh, telegram.sh, mac_acl.sh antes de source.

# Limiares (sobrescrever em config.env se existir)
DDOS_MAX_PER_IP="${DDOS_MAX_PER_IP:-200}"
PORT_SPIKE_MIN="${PORT_SPIKE_MIN:-15}"
# Prazo (segundos) para responder /bloqueio_sim|nao antes do bloqueio automático
BLOCK_PROMPT_SECS="${BLOCK_PROMPT_SECS:-600}"
# Ciclos seguidos (tick) no novo estado antes de alertar mudança de WAN/failover
WAN_STABLE_TICKS="${WAN_STABLE_TICKS:-2}"
# Velocidade: amostra em segundos (interface); download HTTP opcional
SPEED_SAMPLE_SEC="${SPEED_SAMPLE_SEC:-10}"
SPEED_SAMPLE_NOTIFY_SEC="${SPEED_SAMPLE_NOTIFY_SEC:-15}"
SPEED_TEST_URL="${SPEED_TEST_URL:-https://proof.ovh.net/files/10Mb.dat}"
CHECK_SPEED_HTTP="${CHECK_SPEED_HTTP:-0}"

############################
# Janela do logread
############################

# Linhas do logread com $1 <= data < $2 (AAAAMMDDHHMMSS), prefixadas com AAAAMMDDHHMM.
checks_log_window() {
    logread 2>/dev/null | awk -v from="$1" -v to="$2" '
        BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", n, " "); for (i in n) mon[n[i]] = i }
        $2 in mon {
            split($4, h, ":")
            ts = sprintf("%04d%02d%02d%02d%02d%02d", $5, mon[$2], $3, h[1], h[2], h[3])
            if (ts "" >= from "" && ts "" < to "") print substr(ts, 1, 12), $0
        }'
}

# Data de há $1 segundos no formato de checks_log_window.
checks_ts_ago() {
    date -d "@$(($(date +%s) - $1))" +%Y%m%d%H%M%S
}

# MONITOR_DROP desde a última execução de $1 (padrão: últimos $2 segundos) → $3.
# O marcador só avança com checks_drop_window_done, para um envio falhado ser repetido.
checks_drop_window() {
    _dw_mark="$STATE_DIR/since_$1"
    _dw_to=$(date +%Y%m%d%H%M%S)
    _dw_from=$(cat "$_dw_mark" 2>/dev/null)
    [ -n "$_dw_from" ] || _dw_from=$(checks_ts_ago "$2")
    checks_log_window "$_dw_from" "$_dw_to" | grep MONITOR_DROP > "$3"
    [ -s "$3" ] || checks_warn_missing_drop_rule
}

checks_drop_window_done() {
    echo "$_dw_to" > "$_dw_mark"
}

checks_warn_missing_drop_rule() {
    [ -f "$STATE_DIR/drop_rule_warned" ] && return 0
    logread 2>/dev/null | grep -q MONITOR_DROP && return 0
    monitor_log "scan/portscan: nenhum MONITOR_DROP no logread — a regra de log do firewall parece ausente (ver docs/servicos-e-logs.md)"
    touch "$STATE_DIR/drop_rule_warned"
}

############################
# Caminhos de estado
############################

checks_ensure_state() {
    mkdir -p "$STATE_DIR" "$LOG_DIR" 2>/dev/null || true
    IP_STATE_WAN="$STATE_DIR/public_ip_wan"
    IP_STATE_WAN2="$STATE_DIR/public_ip_wan2"
    SSH_STATE="$STATE_DIR/ssh_alert"
    DAILY_STATE="$STATE_DIR/daily_sent"
    SCAN_STATE="$STATE_DIR/scan_alert"
    WIFI_CACHE="$STATE_DIR/wifi_stations.cache"
    DDOS_STATE="$STATE_DIR/ddos_alert"
    PORTSPIKE_STATE="$STATE_DIR/port_spike_alert"
    mkdir -p "$STATE_DIR/block_prompt" "$STATE_DIR/block_prompt_ignore" 2>/dev/null || true
}

############################
# Telegram (HTML)
############################

checks_log_event() {
    LEVEL="$1"
    MESSAGE="$2"
    case "$LEVEL" in
        CRITICAL) _icon="🚨" ;;
        WARNING) _icon="⚠️" ;;
        *) _icon="ℹ️" ;;
    esac
    send_message_html "$_icon <b>MONITOR</b> | <b>$LEVEL</b>

$MESSAGE" || { monitor_log "telegram: log_event falhou ($LEVEL)"; return 1; }
}

. /usr/lib/monitor/speed_netperf.sh

############################
# WiFi: cache por ciclo
############################

checks_build_wifi_cache() {
    _tmp="${WIFI_CACHE}.$$"
    : > "$_tmp"
    for iface in $(iw dev 2>/dev/null | awk '$1=="Interface"{print $2}'); do
        SSID_JSON=$(ubus call "hostapd.$iface" get_status 2>/dev/null)
        WIFI_SSID=$(echo "$SSID_JSON" | jsonfilter -e '@.ssid' 2>/dev/null)
        [ -z "$WIFI_SSID" ] && WIFI_SSID="unknown"
        iw dev "$iface" station dump 2>/dev/null | awk -v ifc="$iface" -v ssid="$WIFI_SSID" \
            '$1=="Station"{print tolower($2)"|"ifc"|"ssid}' >> "$_tmp"
    done
    mv "$_tmp" "$WIFI_CACHE" 2>/dev/null || rm -f "$_tmp"
}

############################
# ubus: device L3 da interface
############################

checks_iface_dev() {
    ubus call "network.interface.$1" status 2>/dev/null | \
        jsonfilter -e '@.l3_device' -e '@.device' 2>/dev/null | head -n1
}

############################
# Transições estáveis (anti-oscilação)
############################

# $1=nome $2=estado atual $3=estado inicial. Sucesso quando o novo estado se mantém
# WAN_STABLE_TICKS ciclos; chamar checks_transition_commit só depois de alertar.
checks_transition() {
    _tr_file="$STATE_DIR/stable_$1"
    _tr_cur="$2"
    [ -f "$_tr_file" ] || echo "$3 - 0" > "$_tr_file"
    read -r _tr_old _tr_cand _tr_n < "$_tr_file"

    if [ "$_tr_cur" = "$_tr_old" ]; then
        [ "$_tr_cand" = "-" ] || echo "$_tr_old - 0" > "$_tr_file"
        return 1
    fi
    [ "$_tr_cur" = "$_tr_cand" ] || _tr_n=0
    _tr_n=$((_tr_n + 1))
    echo "$_tr_old $_tr_cur $_tr_n" > "$_tr_file"
    [ "$_tr_n" -ge "$WAN_STABLE_TICKS" ]
}

checks_transition_commit() {
    echo "$_tr_cur - 0" > "$_tr_file"
}

############################
# WAN STATUS
############################

check_wan_one() {
    _w_up=$(ubus call "network.interface.$1" status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null)
    case "$_w_up" in
        true) _w_st=online; _w_lvl=INFO ;;
        false) _w_st=offline; _w_lvl=WARNING ;;
        *) return 0 ;;
    esac
    checks_transition "$1" "$_w_st" "$_w_st" || return 0
    checks_log_event "$_w_lvl" "$2 $_w_st" && checks_transition_commit
}

check_wan() {
    check_wan_one wan WAN1
    check_wan_one wan2 WAN2
}

############################
# FAILOVER
############################

check_failover() {
    ROUTE=$(ip route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -n1)
    [ -z "$ROUTE" ] && return 0

    WAN2_DEV=$(checks_iface_dev wan2)

    _fo=primaria
    [ -n "$WAN2_DEV" ] && [ "$ROUTE" = "$WAN2_DEV" ] && _fo=wan2
    checks_transition failover "$_fo" primaria || return 0

    if [ "$_fo" = "wan2" ]; then
        checks_log_event "WARNING" "Failover ativo (WAN2 em uso)." && checks_transition_commit
    else
        checks_log_event "INFO" "WAN primária restaurada." && checks_transition_commit
    fi
}

############################
# IP público por WAN (ipify via interface)
############################

check_public_ip_one() {
    _uiface="$1"
    _statefile="$2"
    _label="$3"

    _up=$(ubus call "network.interface.${_uiface}" status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null)
    [ "$_up" != "true" ] && return 0

    _dev=$(checks_iface_dev "$_uiface")
    [ -z "$_dev" ] && return 0

    CURRENT_IP=$(curl -sS --connect-timeout 8 --max-time 15 --interface "$_dev" "https://api.ipify.org" 2>/dev/null) || return 0
    [ -z "$CURRENT_IP" ] && return 0
    echo "$CURRENT_IP" | grep -qE '^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$' || return 0

    if [ ! -f "$_statefile" ]; then
        echo "$CURRENT_IP" > "$_statefile"
    else
        OLD_IP=$(cat "$_statefile")
        if [ "$CURRENT_IP" != "$OLD_IP" ]; then
            checks_log_event "WARNING" "IP público ($_label) alterado

Antigo: $OLD_IP
Novo: $CURRENT_IP" && echo "$CURRENT_IP" > "$_statefile"
        fi
    fi
}

check_public_ip_all_wans() {
    check_public_ip_one wan "$IP_STATE_WAN" "WAN"
    check_public_ip_one wan2 "$IP_STATE_WAN2" "WAN2"
}

############################
# SSH: força bruta (dropbear e OpenSSH), últimos 10 min
############################

check_ssh() {
    COUNT=$(checks_log_window "$(checks_ts_ago 600)" 99999999999999 | \
        grep -cE 'Bad password attempt|Failed password')

    if [ "$COUNT" -gt 10 ]; then
        [ ! -f "$SSH_STATE" ] && \
        checks_log_event "CRITICAL" "$COUNT tentativas SSH falhadas nos últimos 10 min." && \
        touch "$SSH_STATE"
    else
        rm -f "$SSH_STATE"
    fi
}

############################
# NAC / allowlist — coleta partilhada
############################

# Desconhecidos em $1: MAC IP HOST VLAN LIGAÇÃO SSID ESTADO (separados por tab).
# Exclui allowlist, blocklist, infraestrutura e vizinhos do lado WAN.
checks_scan_unknown() {
    ip neigh show 2>/dev/null | awk -v wans=" $_wan_devs " '
        BEGIN {
            OFS = "\t"
            vlan["br-lan.1"] = "LAN"; vlan["br-lan.20"] = "LAB"; vlan["br-lan.30"] = "USERS"
            vlan["br-lan.40"] = "IOT"; vlan["br-lan.50"] = "GUEST"
        }
        src == "known" { known[$1] = 1; next }
        src == "lease" { host[tolower($2)] = $4; next }
        src == "wifi" { split($0, w, "|"); ssid[w[1]] = substr($0, length(w[1] w[2]) + 3); wifi[w[1]] = 1; next }
        $1 !~ /^[0-9]+\./ { next }
        {
            dev = ""; mac = ""; state = $NF
            for (i = 2; i < NF; i++) { if ($i == "dev") dev = $(i + 1); if ($i == "lladdr") mac = tolower($(i + 1)) }
            if (mac == "" || state == "FAILED" || (mac in known) || index(wans, " " dev " ")) next
            if ((mac in wifi) && state == "STALE") state = "WIFI"
            if ((mac in line) && st[mac] != "STALE") next
            if (!(mac in line)) order[++n] = mac
            h = host[mac]; if (h == "" || h == "*") h = "desconhecido"
            s = ssid[mac]; if (s == "") s = "unknown"
            st[mac] = state
            line[mac] = mac OFS $1 OFS h OFS (dev in vlan ? vlan[dev] : "UNKNOWN") OFS \
                ((mac in wifi) ? "WiFi" : "Cabo") OFS ((mac in wifi) ? s : "N/A") OFS state
        }
        END { for (i = 1; i <= n; i++) print line[order[i]] }
    ' src=known "$_out.known" src=lease "$_leases" src=wifi "$WIFI_CACHE" src=neigh - > "$_out"
}

# STALE tanto pode ser um dispositivo ausente como um ligado mas sem tráfego recente.
# Um ping obriga o kernel a revalidar por ARP; só ficam os que respondem.
checks_collect_unknown_neighbors() {
    _out="$1"
    checks_ensure_state
    checks_build_wifi_cache
    [ -f "$WIFI_CACHE" ] || : > "$WIFI_CACHE"
    _leases=/tmp/dhcp.leases
    [ -f "$_leases" ] || _leases=/dev/null
    _wan_devs="$(checks_iface_dev wan) $(checks_iface_dev wan2)"
    {
        cat "$ALLOWLIST" "$BLOCKLIST" 2>/dev/null
        echo
        monitor_protected_macs
    } | monitor_mac_list_valid > "$_out.known"

    checks_scan_unknown
    _stale=$(awk -F'\t' '$7 ~ /^(STALE|DELAY|PROBE)$/ { print $2 }' "$_out")
    if [ -n "$_stale" ]; then
        for _ip in $_stale; do
            ping -c 1 -W 1 "$_ip" >/dev/null 2>&1 &
        done
        sleep 9
        checks_scan_unknown
        awk -F'\t' '$7 !~ /^(STALE|DELAY|PROBE|INCOMPLETE)$/' "$_out" > "$_out.live"
        mv "$_out.live" "$_out"
    fi
    rm -f "$_out.known"
}

checks_format_unknown_plain() {
    _file="$1"
    while IFS='	' read -r MAC IP HOST VLAN CONN WIFI STATE; do
        [ -z "$MAC" ] && continue
        echo "• $MAC | $IP | $HOST | VLAN:$VLAN | $CONN | $WIFI | ARP:$STATE"
    done < "$_file"
}

checks_escape_html_line() {
    echo "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

# Nome de ficheiro seguro a partir do MAC (aa:bb:... -> aa_bb_...)
checks_mac_to_slug() {
    echo "$1" | tr ':' '_'
}

# Uma única mensagem por MAC novo (não pendente nem ignorado), já com os comandos.
# O prazo só começa depois de a mensagem ser entregue; o que não couber fica para o próximo ciclo.
check_mac() {
    _f="$STATE_DIR/mac_unknown.$$"
    checks_collect_unknown_neighbors "$_f"
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' "$_f" > "$_f.html"

    _n=0
    _body=""
    _slugs=""
    while IFS='	' read -r MAC IP HOST VLAN CONN WIFI STATE; do
        [ -z "$MAC" ] && continue
        _slug=$(checks_mac_to_slug "$MAC")
        [ -f "$STATE_DIR/block_prompt/$_slug" ] && continue
        [ -f "$STATE_DIR/block_prompt_ignore/$_slug" ] && continue
        [ "$CONN" = "WiFi" ] && CONN="WiFi ($WIFI)"
        _cmd=$(echo "$MAC" | tr -d ':')
        _one="

<b>$HOST</b>
MAC: <code>$MAC</code>
IP: $IP
VLAN: $VLAN
Ligação: $CONN
✅ Autorizar: /adiciona_mac_$_cmd
⛔ Bloquear: /bloqueio_sim_$_cmd
🔕 Ignorar: /bloqueio_nao_$_cmd"
        [ $((${#_body} + ${#_one})) -gt 3300 ] && break
        _body="$_body$_one"
        _slugs="$_slugs $_slug"
        _n=$((_n + 1))
    done < "$_f.html"
    rm -f "$_f" "$_f.html"

    [ "$_n" -eq 0 ] && return 0

    checks_log_event "WARNING" "Dispositivo(s) fora da allowlist: $_n
Sem resposta em $(((BLOCK_PROMPT_SECS + 59) / 60)) min → bloqueio automático.$_body" || return 0

    for _slug in $_slugs; do
        printf 'ASKED_AT=%s\nSTATUS=pending\n' "$(date +%s)" > "$STATE_DIR/block_prompt/$_slug"
    done
}

# Prazos vencidos → blocklist. Chamado pelo bot e pelo cron (tick); o lock evita aplicação dupla.
checks_process_block_deadlines() {
    checks_ensure_state
    _due=""
    _now=$(date +%s)
    for _fp in "$STATE_DIR/block_prompt"/*; do
        [ -f "$_fp" ] || continue
        ASKED_AT=""
        . "$_fp"
        [ $((_now - ${ASKED_AT:-0})) -ge "$BLOCK_PROMPT_SECS" ] && _due="$_due ${_fp##*/}"
    done
    [ -z "$_due" ] && return 0

    _live="$STATE_DIR/mac_live.$$"
    checks_collect_unknown_neighbors "$_live"

    if ! monitor_lock acl; then
        rm -f "$_live"
        return 0
    fi
    _blocked=""
    for _due_slug in $_due; do
        _fp="$STATE_DIR/block_prompt/$_due_slug"
        [ -f "$_fp" ] || continue
        rm -f "$_fp"
        MAC=$(echo "$_due_slug" | tr '_' ':')
        if monitor_mac_in_file "$MAC" "$ALLOWLIST" || monitor_mac_in_file "$MAC" "$BLOCKLIST"; then
            continue
        fi
        if ! grep -q "^$MAC	" "$_live"; then
            monitor_log "prazo: $MAC ausente da rede ou protegido — pedido descartado"
            continue
        fi
        monitor_mac_file_add_line "$BLOCKLIST" "$MAC"
        _blocked="$_blocked
• <code>$MAC</code> — desfazer: /adiciona_mac_$(echo "$MAC" | tr -d ':')"
        echo "$(date '+%Y-%m-%d %H:%M:%S') - auto-block prazo $MAC" >> "$LOG_DIR/telegram_audit.log" 2>/dev/null || true
    done
    _warn=""
    if [ -n "$_blocked" ]; then
        monitor_apply_mac_acl || _warn="

⚠️ Gravado na blocklist, mas o nft falhou: os dispositivos continuam com acesso. Ver /logs."
    fi
    monitor_unlock acl
    rm -f "$_live"

    [ -z "$_blocked" ] && return 0
    checks_log_event "WARNING" "Bloqueio automático (sem resposta em $(((BLOCK_PROMPT_SECS + 59) / 60)) min):$_blocked$_warn"
}

############################
# Scan interno: pico por minuto desde a última execução
############################

check_internal_scan() {
    _sf="$STATE_DIR/scan.$$"
    checks_drop_window scan 7200 "$_sf"
    _peak=$(awk '{ c[$1]++ } END { for (m in c) if (c[m] > max) { max = c[m]; top = m } if (max) print max, top }' "$_sf")
    COUNT=${_peak%% *}

    if [ "${COUNT:-0}" -gt 20 ]; then
        if [ ! -f "$SCAN_STATE" ]; then
            ATTACKER=$(awk -v m="${_peak#* }" '
                $1 == m { for (i = 1; i <= NF; i++) if ($i ~ /^SRC=/) c[substr($i, 5)]++ }
                END { for (s in c) if (c[s] > max) { max = c[s]; top = s } if (max) print top " (" max ")" }' "$_sf")
            checks_log_event "CRITICAL" "Possível scan interno detectado.

Pico num minuto: $COUNT eventos
Principal origem: ${ATTACKER:-?}" || { rm -f "$_sf"; return 0; }
            touch "$SCAN_STATE"
        fi
    else
        rm -f "$SCAN_STATE"
    fi
    checks_drop_window_done
    rm -f "$_sf"
}

############################
# Heurística DDoS: conntrack (IPv4) ou netstat/ss (TCP ESTABLISHED)
############################

checks_ddos_top_ipv4_src_conntrack() {
    awk '
    BEGIN { max = 0 }
    {
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^src=/) {
                split($i, a, "=")
                ip = a[2]
                if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
                    c[ip]++
                    if (c[ip] > max) { max = c[ip]; top = ip }
                }
            }
        }
    }
    END { if (max > 0) print max " " top }
    ' /proc/net/nf_conntrack 2>/dev/null
}

checks_ddos_top_ipv4_src_netstat() {
    netstat -tn 2>/dev/null | awk '
    BEGIN { max = 0 }
    $1 == "tcp" && $NF == "ESTABLISHED" {
        fa = $5
        sub(/:[0-9]+$/, "", fa)
        if (fa ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
            c[fa]++
            if (c[fa] > max) { max = c[fa]; top = fa }
        }
    }
    END { if (max > 0) print max " " top }
    '
}

checks_ddos_top_ipv4_src_ss() {
    ss -H -tn state established 2>/dev/null | awk '
    BEGIN { max = 0 }
    {
        fa = $5
        if (fa ~ /:/) {
            sub(/:[0-9]+$/, "", fa)
            gsub(/\[|\]/, "", fa)
            if (fa ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {
                c[fa]++
                if (c[fa] > max) { max = c[fa]; top = fa }
            }
        }
    }
    END { if (max > 0) print max " " top }
    '
}

check_ddos_light() {
    TOP=""
    if [ -r /proc/net/nf_conntrack ]; then
        TOP=$(checks_ddos_top_ipv4_src_conntrack)
    fi
    if [ -z "$TOP" ]; then
        TOP=$(checks_ddos_top_ipv4_src_netstat)
    fi
    if [ -z "$TOP" ]; then
        TOP=$(checks_ddos_top_ipv4_src_ss)
    fi

    [ -z "$TOP" ] && return 0

    MAX_CNT=$(echo "$TOP" | awk '{print $1}')
    TOP_IP=$(echo "$TOP" | awk '{print $2}')

    if [ "$MAX_CNT" -gt "$DDOS_MAX_PER_IP" ] 2>/dev/null; then
        if [ ! -f "$DDOS_STATE" ]; then
            checks_log_event "WARNING" "Possível saturação de conexões.

IP com mais entradas (IPv4): $TOP_IP (~$MAX_CNT). Limiar: $DDOS_MAX_PER_IP.

Fonte: nf_conntrack ou netstat/ss. Ajuste DDOS_MAX_PER_IP em config.env se for falso positivo." && touch "$DDOS_STATE"
        fi
    else
        rm -f "$DDOS_STATE"
    fi
}

# Relatório completo para comando manual (Telegram)
check_ddos_report() {
    checks_ensure_state
    _lines=""
    if [ -r /proc/net/nf_conntrack ]; then
        _tot=$(wc -l < /proc/net/nf_conntrack | tr -d ' ')
        _top=$(checks_ddos_top_ipv4_src_conntrack)
        _lines="$_lines
• nf_conntrack: $_tot linhas; pico IPv4 src: ${_top:-n/d}"
    else
        _lines="$_lines
• nf_conntrack: indisponível (router sem /proc/net/nf_conntrack — instale kmod nf_conntrack se quiser esta métrica)"
    fi

    if [ -r /proc/sys/net/netfilter/nf_conntrack_count ]; then
        _c=$(cat /proc/sys/net/netfilter/nf_conntrack_count)
        _m=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo "?")
        _lines="$_lines
• sysctl conntrack: $_c / max $_m"
    fi

    _topn=$(checks_ddos_top_ipv4_src_netstat)
    _lines="$_lines
• netstat (TCP EST): pico IP remoto IPv4: ${_topn:-n/d}"

    _tops=$(checks_ddos_top_ipv4_src_ss)
    _lines="$_lines
• ss (se existir): pico IP: ${_tops:-n/d}"

    _nest=$(netstat -tn 2>/dev/null | awk '$1=="tcp" && $NF=="ESTABLISHED"' | wc -l | tr -d ' ')
    _lines="$_lines
• Ligações TCP ESTABLISHED (netstat): ~$_nest"

    _safe=$(checks_escape_html_line "$_lines")
    checks_log_event "INFO" "Diagnóstico DDoS / conexões:${_safe}"
}

############################
# Muitas quedas MONITOR_DROP no mesmo DPT num minuto, desde a última execução
############################

check_port_spike() {
    _pf="$STATE_DIR/portspike.$$"
    checks_drop_window portscan 900 "$_pf"
    SPIKE=$(awk '
        { for (i = 1; i <= NF; i++) if ($i ~ /^(DPT|dpt)=[0-9]+$/) c[$1 " " substr($i, 5)]++ }
        END { for (k in c) if (c[k] > max) { max = c[k]; top = k } if (max) { split(top, a, " "); print max, a[2] } }' "$_pf")
    rm -f "$_pf"
    N=${SPIKE%% *}
    P=${SPIKE#* }

    if [ "${N:-0}" -ge "$PORT_SPIKE_MIN" ]; then
        if [ ! -f "$PORTSPIKE_STATE" ]; then
            checks_log_event "WARNING" "Pico de eventos MONITOR_DROP na porta $P: $N num minuto. Verificar regras de firewall / scan." || return 0
            touch "$PORTSPIKE_STATE"
        fi
    else
        rm -f "$PORTSPIKE_STATE"
    fi
    checks_drop_window_done
}

############################
# Taxa aproximada RX/TX em Mbps (delta /proc/net/dev)
############################

checks_dev_counters() {
    awk -v d="$1" '{ sub(/:/, " ") } $1 == d { print $2, $10; exit }' /proc/net/dev 2>/dev/null
}

checks_http_download_mbps() {
    _dev="$1"
    _url="$2"
    _bps=$(curl -sS -o /dev/null --max-time 180 --connect-timeout 15 --interface "$_dev" -w '%{speed_download}' "$_url" 2>/dev/null)
    echo "$_bps" | awk '{ if ($1+0 > 0) printf "%.2f", ($1*8)/1000000; else print "?" }'
}

check_wan_speed() {
    if [ "${CHECK_SPEED_NETPERF:-0}" = "1" ]; then
        check_wan_speed_netperf
        return $?
    fi

    _sec="${SPEED_SAMPLE_SEC:-10}"
    _http="${CHECK_SPEED_HTTP:-0}"
    _url="${SPEED_TEST_URL:-https://proof.ovh.net/files/10Mb.dat}"
    _body=""
    for _u in wan wan2; do
        _up=$(ubus call "network.interface.${_u}" status 2>/dev/null | jsonfilter -e '@.up' 2>/dev/null)
        [ "$_up" != "true" ] && continue
        _dev=$(checks_iface_dev "$_u")
        [ -z "$_dev" ] && continue
        C1=$(checks_dev_counters "$_dev")
        [ -z "$C1" ] && continue
        RX1=$(echo "$C1" | awk '{print $1}')
        TX1=$(echo "$C1" | awk '{print $2}')
        sleep "$_sec"
        C2=$(checks_dev_counters "$_dev")
        RX2=$(echo "$C2" | awk '{print $1}')
        TX2=$(echo "$C2" | awk '{print $2}')
        [ -z "$RX2" ] && continue
        DRX=$((RX2 - RX1))
        DTX=$((TX2 - TX1))
        [ "$DRX" -lt 0 ] && DRX=0
        [ "$DTX" -lt 0 ] && DTX=0
        _mbps_rx=$(awk -v b="$DRX" -v s="$_sec" 'BEGIN{ if (s<1) s=1; printf "%.2f", (b*8)/(s*1000000) }')
        _mbps_tx=$(awk -v b="$DTX" -v s="$_sec" 'BEGIN{ if (s<1) s=1; printf "%.2f", (b*8)/(s*1000000) }')

        _line="$_u ($_dev): tráfego no link ↓${_mbps_rx} / ↑${_mbps_tx} Mbps (média ${_sec}s em /proc/net/dev — tráfego real no cabo/PPP)"

        if [ "$_http" = "1" ]; then
            _hm=$(checks_http_download_mbps "$_dev" "$_url")
            _line="$_line

  Teste HTTP (~10 MB, download): ↓ ~${_hm} Mbps (por interface; tráfego real na Internet nesse link)"
        fi
        _body="$_body

$_line"
    done
    [ -z "$_body" ] && return 0
    if [ "$CHECK_SPEED_QUIET" = "1" ]; then
        monitor_log "speed (amostra ${_sec}s):$_body"
    else
        checks_log_event "INFO" "Velocidade / largura de banda:${_body}"
    fi
}

############################
# Relatório diário (disparado pelo cron às 08:00)
############################

daily_report() {
    TODAY=$(date +%Y-%m-%d)
    if [ -f "$DAILY_STATE" ]; then
        _last=$(cat "$DAILY_STATE" 2>/dev/null)
        [ "$_last" = "$TODAY" ] && return 0
    fi

    LOAD=$(uptime | awk -F'load average:' '{ print $2 }')
    MEM=$(mem_usage_percent)

    checks_log_event "INFO" "Daily Report

CPU Load:$LOAD
RAM:${MEM}%" && echo "$TODAY" > "$DAILY_STATE"
}

############################
# Agregadores (monitor-network / Telegram)
############################

checks_tick() {
    checks_ensure_state
    monitor_lock tick || return 0
    checks_process_block_deadlines
    if [ -f "$STATE_DIR/mac_acl_by_port" ] && monitor_lock acl; then
        monitor_apply_mac_acl
        monitor_unlock acl
    fi
    check_wan
    check_failover
    check_public_ip_all_wans
    check_mac
    monitor_unlock tick
}

checks_ssh_only() {
    checks_ensure_state
    check_ssh
}

checks_scan_only() {
    checks_ensure_state
    check_internal_scan
}

checks_daily_only() {
    checks_ensure_state
    daily_report
}

checks_ddos_only() {
    checks_ensure_state
    check_ddos_light
}

checks_ddos_notify_only() {
    checks_ensure_state
    check_ddos_report
}

checks_portscan_only() {
    checks_ensure_state
    check_port_spike
}

checks_speed_only() {
    checks_ensure_state
    check_wan_speed
}

checks_all() {
    checks_tick
    checks_ssh_only
    checks_scan_only
    checks_ddos_only
    checks_portscan_only
    checks_speed_only
}
