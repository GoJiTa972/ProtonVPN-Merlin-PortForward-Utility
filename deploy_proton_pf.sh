#!/bin/sh
# =================================================================
# ProtonVPN + BiglyBT Port Forward Deployment (v3.1.0)
# Multi-Tenant Architecture (Security Hardened)
# Author: GoJiTa972
# =================================================================

CONFIG_FILE="/jffs/scripts/.biglybt_config"

echo "Starting deployment..."

if [ ! -f "$CONFIG_FILE" ]; then
    echo "Error: Config file missing at $CONFIG_FILE. Deployment aborted."
    echo "Please copy .biglybt_config_example to $CONFIG_FILE and fill in your details."
    exit 1
fi

# Restrict permissions on credential-bearing config
chmod 600 "$CONFIG_FILE"

# --- MIGRATION: v2.3.0 to v3.0.0 ---
if ! grep -q "INSTANCES=" "$CONFIG_FILE"; then
    echo "Legacy configuration detected. Migrating to multi-tenant format..."
    TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
    umask 077
    cp "$CONFIG_FILE" "$CONFIG_FILE.bak_$TIMESTAMP"
    chmod 600 "$CONFIG_FILE.bak_$TIMESTAMP"

    # Read old config
    . "$CONFIG_FILE"

    case "$(printf '%s\n' "$RPC_URL" | tr 'A-Z' 'a-z')" in
        http://*) OLD_SCHEME="http" ;;
        *) OLD_SCHEME="https" ;;
    esac

    sh_sq_escape() {
        printf '%s\n' "$1" | sed "s/'/'\\\\''/g"
    }

    # Write new config (single-quote sensitive fields so $, ", `, \ are preserved literally)
    {
        printf '# Migrated Configuration (v3.1.0)\n'
        printf 'INSTANCES="1"\n\n'
        printf 'PF_1_WG_CLIENT_ID="%s"\n' "$WG_CLIENT_ID"
        printf 'PF_1_VPN_GW="%s"\n' "$VPN_GW"
        printf "PF_1_RPC_USER='%s'\n" "$(sh_sq_escape "$RPC_USER")"
        printf "PF_1_RPC_PASS='%s'\n" "$(sh_sq_escape "$RPC_PASS")"
        printf 'PF_1_PC_IP="%s"\n' "$PC_IP"
        printf 'PF_1_RPC_PORT="%s"\n' "${RPC_PORT:-9091}"
        printf 'PF_1_RPC_SCHEME="%s"\n' "$OLD_SCHEME"
        printf 'PF_1_RPC_CACERT=""\n'
        printf 'PF_1_LIMIT_GLOBAL="%s"\n' "$LIMIT_GLOBAL"
        printf 'PF_1_LIMIT_PER_TORRENT="%s"\n' "$LIMIT_PER_TORRENT"
        printf 'PF_1_LIMIT_UP_KBPS="%s"\n' "$LIMIT_UP_KBPS"
        printf 'PF_1_LIMIT_UP_ENABLED="%s"\n' "$LIMIT_UP_ENABLED"
    } > "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"
    echo "Migration complete. Old config backed up to $CONFIG_FILE.bak_$TIMESTAMP"
fi

. "$CONFIG_FILE"

# --- VALIDATION ---
echo "Validating configuration..."
seen_wgc=""
for i in $INSTANCES; do
    case "$i" in
        ''|*[!0-9A-Za-z_]*)
            echo "Error: Invalid instance ID '$i' in INSTANCES (alphanumeric/underscore only). Deployment aborted."
            exit 1
            ;;
    esac
    eval current_wgc="\$PF_${i}_WG_CLIENT_ID"
    current_wgc=$(printf '%s' "$current_wgc" | tr -d '\r')
    case "$current_wgc" in
        ''|*[!0-9]*)
            echo "Error: Invalid WG_CLIENT_ID '$current_wgc' for instance $i (digits only). Deployment aborted."
            exit 1
            ;;
    esac
    # Append spaces to safely match whole words
    if printf ' %s ' "$seen_wgc" | grep -q " $current_wgc "; then
        echo "Error: Duplicate WG_CLIENT_ID '$current_wgc' detected in config for instance $i."
        echo "ProtonVPN NAT-PMP only supports one port per interface. Mapping multiple PCs to the same interface leads to unpredictable routing."
        echo "Deployment aborted."
        exit 1
    fi
    seen_wgc="$seen_wgc $current_wgc"
done

# --- 0. BACKUP EXISTING SCRIPTS ---
echo "Running pre-flight backups..."
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")

[ -f /jffs/scripts/port_forward.sh ] && cp /jffs/scripts/port_forward.sh "/jffs/scripts/port_forward.sh.bak_$TIMESTAMP"
[ -f /jffs/scripts/wgclient-start ] && cp /jffs/scripts/wgclient-start "/jffs/scripts/wgclient-start.bak_$TIMESTAMP"
[ -f /jffs/scripts/wgclient-stop ] && cp /jffs/scripts/wgclient-stop "/jffs/scripts/wgclient-stop.bak_$TIMESTAMP"
echo "Backups secured with timestamp: $TIMESTAMP"

# --- 1. BUILD THE MAIN SCRIPT ---
echo "Writing /jffs/scripts/port_forward.sh..."

cat << 'EOF' > /jffs/scripts/port_forward.sh
#!/bin/sh

INSTANCE_ID="$1"
case "$INSTANCE_ID" in
    ''|*[!0-9A-Za-z_]*)
        logger -t "PortForward" "Error: Missing or invalid INSTANCE_ID argument."
        exit 1
        ;;
esac

CONFIG_FILE="/jffs/scripts/.biglybt_config"
if [ -f "$CONFIG_FILE" ]; then
    . "$CONFIG_FILE"
else
    logger -t "PortForward" "Error: Config file missing. Aborting."
    exit 1
fi

# Load instance variables (INSTANCE_ID strictly validated above)
eval WG_CLIENT_ID="\$PF_${INSTANCE_ID}_WG_CLIENT_ID"
eval VPN_GW="\$PF_${INSTANCE_ID}_VPN_GW"
eval PC_IP="\$PF_${INSTANCE_ID}_PC_IP"
eval RPC_PORT="\$PF_${INSTANCE_ID}_RPC_PORT"
eval RPC_SCHEME="\$PF_${INSTANCE_ID}_RPC_SCHEME"
eval RPC_USER="\$PF_${INSTANCE_ID}_RPC_USER"
eval RPC_PASS="\$PF_${INSTANCE_ID}_RPC_PASS"
eval RPC_CACERT="\$PF_${INSTANCE_ID}_RPC_CACERT"
eval LIMIT_GLOBAL="\$PF_${INSTANCE_ID}_LIMIT_GLOBAL"
eval LIMIT_PER_TORRENT="\$PF_${INSTANCE_ID}_LIMIT_PER_TORRENT"
eval LIMIT_UP_KBPS="\$PF_${INSTANCE_ID}_LIMIT_UP_KBPS"
eval LIMIT_UP_ENABLED="\$PF_${INSTANCE_ID}_LIMIT_UP_ENABLED"

# Strip potential Windows CRLF carriage returns to prevent malformed URLs and JSON payloads
WG_CLIENT_ID=$(printf '%s' "$WG_CLIENT_ID" | tr -d '\r')
VPN_GW=$(printf '%s' "$VPN_GW" | tr -d '\r')
PC_IP=$(printf '%s' "$PC_IP" | tr -d '\r')
RPC_PORT=$(printf '%s' "$RPC_PORT" | tr -d '\r')
RPC_SCHEME=$(printf '%s' "${RPC_SCHEME:-https}" | tr -d '\r' | tr 'A-Z' 'a-z')
RPC_USER=$(printf '%s' "$RPC_USER" | tr -d '\r\n')
RPC_PASS=$(printf '%s' "$RPC_PASS" | tr -d '\r\n')
RPC_CACERT=$(printf '%s' "$RPC_CACERT" | tr -d '\r\n')
LIMIT_GLOBAL=$(printf '%s' "$LIMIT_GLOBAL" | tr -d '\r')
LIMIT_PER_TORRENT=$(printf '%s' "$LIMIT_PER_TORRENT" | tr -d '\r')
LIMIT_UP_KBPS=$(printf '%s' "$LIMIT_UP_KBPS" | tr -d '\r')
LIMIT_UP_ENABLED=$(printf '%s' "$LIMIT_UP_ENABLED" | tr -d '\r')

is_valid_port() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) [ "$1" -ge 1024 ] && [ "$1" -le 65535 ] ;;
    esac
}

is_valid_ipv4() {
    printf '%s\n' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'
}

curl_escape() {
    printf '%s\n' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

case "$WG_CLIENT_ID" in
    ''|*[!0-9]*)
        logger -t "PortForward" "[Instance $INSTANCE_ID] Invalid WG_CLIENT_ID. Aborting."
        exit 1
        ;;
esac
if ! is_valid_ipv4 "$PC_IP" || ! is_valid_ipv4 "$VPN_GW"; then
    logger -t "PortForward" "[Instance $INSTANCE_ID] Invalid PC_IP or VPN_GW. Aborting."
    exit 1
fi
case "$RPC_PORT" in
    ''|*[!0-9]*)
        logger -t "PortForward" "[Instance $INSTANCE_ID] Invalid RPC_PORT. Aborting."
        exit 1
        ;;
    *)
        if [ "$RPC_PORT" -lt 1 ] || [ "$RPC_PORT" -gt 65535 ]; then
            logger -t "PortForward" "[Instance $INSTANCE_ID] RPC_PORT out of range. Aborting."
            exit 1
        fi
        ;;
esac
case "$RPC_SCHEME" in
    http|https) ;;
    *)
        logger -t "PortForward" "[Instance $INSTANCE_ID] Invalid RPC_SCHEME '$RPC_SCHEME'. Aborting."
        exit 1
        ;;
esac

RPC_URL="${RPC_SCHEME}://${PC_IP}:${RPC_PORT}/transmission/rpc"
STATE_FILE="/var/run/proton_pf_wgc${WG_CLIENT_ID}_instance${INSTANCE_ID}.port"
RESP_FILE="/var/run/proton_pf_resp_${INSTANCE_ID}_$$.json"
PF_LOG_LEVEL=$(printf '%s' "${PF_LOG_LEVEL:-INFO}" | tr -d '\r')

CURL_TLS_LINE=""
if [ "$RPC_SCHEME" = "https" ]; then
    if [ -n "$RPC_CACERT" ]; then
        if [ ! -f "$RPC_CACERT" ]; then
            logger -t "PortForward" "[Instance $INSTANCE_ID] Configured RPC_CACERT '$RPC_CACERT' not found. Refusing insecure fallback."
            exit 1
        fi
        CURL_TLS_LINE="cacert = \"$(curl_escape "$RPC_CACERT")\""
    else
        CURL_TLS_LINE="insecure"
    fi
fi
CURL_AUTH_LINE="user = \"$(curl_escape "$RPC_USER"):$(curl_escape "$RPC_PASS")\""

# Allow tunnel to stabilize on startup
sleep 10

# --- FIRMWARE 3.0.0.6 ROUTING FIX ---
# Ensure the router's main routing table can reach the VPN gateway
ip route add "$VPN_GW" dev "wgc$WG_CLIENT_ID" 2>/dev/null

# Entware / natpmpc validation
if ! which natpmpc >/dev/null 2>&1; then
    logger -t "PortForward" "Error: natpmpc not found. Ensure Entware is mounted and natpmpc is installed."
    exit 1
fi

umask 077
trap 'rm -f "$RESP_FILE"' EXIT INT TERM

while true; do
    # Safety check: exit if interface is gone
    if ! ip link show "wgc$WG_CLIENT_ID" >/dev/null 2>&1; then
        logger -t "PortForward" "[Instance $INSTANCE_ID] Interface wgc$WG_CLIENT_ID not found. Exiting daemon."
        exit 0
    fi

    # Request a 60-second port lease from ProtonVPN via NAT-PMP.
    CURRENT_PORT=$(natpmpc -a 1 0 udp 60 -g "$VPN_GW" | grep -i "Mapped public port" | awk '{print $4}' | tr -d '\r')

    if [ -z "$CURRENT_PORT" ]; then
        logger -t "PortForward" "[Instance $INSTANCE_ID] Failed to retrieve port from natpmpc. Retaining current state and retrying in 45s."
    elif ! is_valid_port "$CURRENT_PORT"; then
        logger -t "PortForward" "[Instance $INSTANCE_ID] Rejected invalid NAT-PMP port '$CURRENT_PORT' (must be 1024-65535)."
    else
        OLD_PORT=""
        if [ -f "$STATE_FILE" ]; then
            RAW_OLD=$(cat "$STATE_FILE" | tr -d '\r\n')
            if is_valid_port "$RAW_OLD"; then
                OLD_PORT="$RAW_OLD"
            fi
        fi

        if [ "$CURRENT_PORT" = "$OLD_PORT" ]; then
            if [ "$PF_LOG_LEVEL" = "DEBUG" ]; then
                logger -t "PortForward" "[Instance $INSTANCE_ID] Keep-alive successful. Port $CURRENT_PORT is unchanged."
            fi
        else
            logger -t "PortForward" "[Instance $INSTANCE_ID] Port changed from ${OLD_PORT:-None} to $CURRENT_PORT. Waiting for Transmission RPC client... (URL: $RPC_URL, User: $RPC_USER)"

            ATTEMPT=0
            MAX_ATTEMPTS=6 # 1 minute total for fail-fast
            SUCCESS=0

            while [ "$ATTEMPT" -lt "$MAX_ATTEMPTS" ]; do
                CURL_OUTPUT=$(printf '%s\n%s\n' "$CURL_TLS_LINE" "$CURL_AUTH_LINE" | curl -K - -s -S -i --connect-timeout 3 "$RPC_URL" 2>&1)
                TR_SESSION=$(printf '%s\n' "$CURL_OUTPUT" | grep -i "X-Transmission-Session-Id:" | head -n 1 | awk '{print $2}' | tr -d '\r\n')

                case "$TR_SESSION" in
                    ''|*[!A-Za-z0-9+/=_-]*) TR_SESSION="" ;;
                esac

                if [ -n "$TR_SESSION" ]; then
                    # --- BUILD DYNAMIC JSON PAYLOAD ---
                    ARGUMENTS="\"peer-port\": $CURRENT_PORT"

                    case "$LIMIT_GLOBAL" in ''|*[!0-9]*) ;; *) ARGUMENTS="${ARGUMENTS}, \"peer-limit-global\": $LIMIT_GLOBAL" ;; esac
                    case "$LIMIT_PER_TORRENT" in ''|*[!0-9]*) ;; *) ARGUMENTS="${ARGUMENTS}, \"peer-limit-per-torrent\": $LIMIT_PER_TORRENT" ;; esac
                    case "$LIMIT_UP_KBPS" in ''|*[!0-9]*) ;; *) ARGUMENTS="${ARGUMENTS}, \"speed-limit-up\": $LIMIT_UP_KBPS" ;; esac
                    case "$LIMIT_UP_ENABLED" in true|false) ARGUMENTS="${ARGUMENTS}, \"speed-limit-up-enabled\": $LIMIT_UP_ENABLED" ;; esac

                    PAYLOAD="{\"method\":\"session-set\",\"arguments\":{${ARGUMENTS}}}"

                    # Push the port and limits to Transmission RPC (credentials via stdin, never argv)
                    rm -f "$RESP_FILE"
                    HTTP_CODE=$(printf '%s\n%s\n' "$CURL_TLS_LINE" "$CURL_AUTH_LINE" | curl -K - -s -o "$RESP_FILE" -w "%{http_code}" --connect-timeout 3 -H "X-Transmission-Session-Id: $TR_SESSION" -H "Content-Type: application/json" -H "Accept: application/json" -d "$PAYLOAD" "$RPC_URL")
                    RPC_RESULT=$(grep -o '"result"[[:space:]]*:[[:space:]]*"[^"]*"' "$RESP_FILE" 2>/dev/null | head -n 1 | sed 's/.*"result"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/' | tr -d '\r\n')
                    if [ -n "$RPC_RESULT" ]; then
                        RESPONSE_LOG="Result: $RPC_RESULT"
                    else
                        BODY=$(cat "$RESP_FILE" 2>/dev/null | tr -d '\r\n' | cut -c 1-100)
                        RESPONSE_LOG="Response: $BODY"
                    fi
                    rm -f "$RESP_FILE"

                    if [ "$HTTP_CODE" = "200" ] && [ "$RPC_RESULT" = "success" ]; then
                        # --- FIREWALL HOLE PUNCH ---
                        if [ -n "$OLD_PORT" ]; then
                            iptables -t nat -D PREROUTING -i "wgc$WG_CLIENT_ID" -p tcp --dport "$OLD_PORT" -j DNAT --to-destination "$PC_IP" 2>/dev/null
                            iptables -t nat -D PREROUTING -i "wgc$WG_CLIENT_ID" -p udp --dport "$OLD_PORT" -j DNAT --to-destination "$PC_IP" 2>/dev/null
                            iptables -D FORWARD -i "wgc$WG_CLIENT_ID" -p tcp -d "$PC_IP" --dport "$OLD_PORT" -j ACCEPT 2>/dev/null
                            iptables -D FORWARD -i "wgc$WG_CLIENT_ID" -p udp -d "$PC_IP" --dport "$OLD_PORT" -j ACCEPT 2>/dev/null
                        fi

                        iptables -t nat -I PREROUTING -i "wgc$WG_CLIENT_ID" -p tcp --dport "$CURRENT_PORT" -j DNAT --to-destination "$PC_IP"
                        iptables -t nat -I PREROUTING -i "wgc$WG_CLIENT_ID" -p udp --dport "$CURRENT_PORT" -j DNAT --to-destination "$PC_IP"
                        iptables -I FORWARD -i "wgc$WG_CLIENT_ID" -p tcp -d "$PC_IP" --dport "$CURRENT_PORT" -j ACCEPT
                        iptables -I FORWARD -i "wgc$WG_CLIENT_ID" -p udp -d "$PC_IP" --dport "$CURRENT_PORT" -j ACCEPT

                        # --- SAVE STATE ---
                        printf '%s\n' "$CURRENT_PORT" > "$STATE_FILE"

                        logger -t "PortForward" "[Instance $INSTANCE_ID] Transmission RPC API (HTTP: $HTTP_CODE) limits applied | Firewall routed port $CURRENT_PORT to $PC_IP. $RESPONSE_LOG"
                        SUCCESS=1
                        break
                    else
                        logger -t "PortForward" "[Instance $INSTANCE_ID] RPC update rejected (HTTP: $HTTP_CODE, $RESPONSE_LOG). Firewall NOT modified; retrying..."
                    fi
                else
                    if [ "$PF_LOG_LEVEL" = "DEBUG" ]; then
                        DEBUG_SNIPPET=$(printf '%s\n' "$CURL_OUTPUT" | head -n 3 | tr '\n' ' ' | cut -c 1-150)
                        logger -t "PortForward" "[Instance $INSTANCE_ID] (Attempt $ATTEMPT) Failed to get session ID. Curl output: $DEBUG_SNIPPET"
                    fi
                fi

                sleep 10
                ATTEMPT=$((ATTEMPT+1))
            done

            if [ "$SUCCESS" -eq 0 ]; then
                logger -t "PortForward" "[Instance $INSTANCE_ID] Gave up waiting for Transmission RPC client after $MAX_ATTEMPTS attempts. Will try again on next daemon cycle."
            fi
        fi
    fi

    sleep 45
done
EOF

chmod 755 /jffs/scripts/port_forward.sh

# --- 2. HOOK WGCLIENT-START ---
echo "Checking wgclient-start..."
if [ ! -f /jffs/scripts/wgclient-start ]; then
    echo "#!/bin/sh" > /jffs/scripts/wgclient-start
fi

# Purge legacy unmarked hooks (v2.1.2 and older)
sed -i '/# --- ProtonVPN Port Forwarding Hook ---/,/^fi/d' /jffs/scripts/wgclient-start
# Purge any existing marked hooks (Idempotent cleanup)
sed -i '/# --- BEGIN PROTONVPN PF HOOK ---/,/# --- END PROTONVPN PF HOOK ---/d' /jffs/scripts/wgclient-start

cat << 'EOF' >> /jffs/scripts/wgclient-start

# --- BEGIN PROTONVPN PF HOOK ---
# Injected by deploy_proton_pf.sh - Do not modify these marker lines
. /jffs/scripts/.biglybt_config
for i in $INSTANCES; do
    case "$i" in ''|*[!0-9A-Za-z_]*) continue ;; esac
    eval WG_CLIENT_ID="\$PF_${i}_WG_CLIENT_ID"
    WG_CLIENT_ID=$(printf '%s' "$WG_CLIENT_ID" | tr -d '\r')
    case "$WG_CLIENT_ID" in ''|*[!0-9]*) continue ;; esac
    if [ "$1" = "$WG_CLIENT_ID" ] || [ "$1" = "wgc$WG_CLIENT_ID" ]; then
        logger -t "PortForward" "WireGuard wgc$WG_CLIENT_ID starting. Launching background script for Instance $i..."

        PID_FILE="/var/run/proton_pf_wgc${WG_CLIENT_ID}_instance${i}.pid"
        if [ -f "$PID_FILE" ]; then
            OLD_PID=$(cat "$PID_FILE" | tr -d '\r\n')
            case "$OLD_PID" in ''|*[!0-9]*) ;; *) kill "$OLD_PID" 2>/dev/null ;; esac
            rm -f "$PID_FILE"
        fi

        nohup /jffs/scripts/port_forward.sh "$i" > /dev/null 2>&1 &
        printf '%s\n' "$!" > "$PID_FILE"
    fi
done
# --- END PROTONVPN PF HOOK ---
EOF
chmod 755 /jffs/scripts/wgclient-start

# --- 3. HOOK WGCLIENT-STOP (STATE PARSER) ---
echo "Checking wgclient-stop..."
if [ ! -f /jffs/scripts/wgclient-stop ]; then
    echo "#!/bin/sh" > /jffs/scripts/wgclient-stop
fi

# Purge legacy unmarked hooks (v2.1.2 and older)
sed -i '/# --- ProtonVPN Port Forwarding Hook ---/,/^fi/d' /jffs/scripts/wgclient-stop
# Purge any existing marked hooks (Idempotent cleanup)
sed -i '/# --- BEGIN PROTONVPN PF HOOK ---/,/# --- END PROTONVPN PF HOOK ---/d' /jffs/scripts/wgclient-stop

cat << 'EOF' >> /jffs/scripts/wgclient-stop

# --- BEGIN PROTONVPN PF HOOK ---
# Injected by deploy_proton_pf.sh - Do not modify these marker lines
. /jffs/scripts/.biglybt_config
for i in $INSTANCES; do
    case "$i" in ''|*[!0-9A-Za-z_]*) continue ;; esac
    eval WG_CLIENT_ID="\$PF_${i}_WG_CLIENT_ID"
    WG_CLIENT_ID=$(printf '%s' "$WG_CLIENT_ID" | tr -d '\r')
    case "$WG_CLIENT_ID" in ''|*[!0-9]*) continue ;; esac
    if [ "$1" = "$WG_CLIENT_ID" ] || [ "$1" = "wgc$WG_CLIENT_ID" ]; then
        logger -t "PortForward" "WireGuard wgc$WG_CLIENT_ID is down. Cleaning up processes and firewall for Instance $i..."

        PID_FILE="/var/run/proton_pf_wgc${WG_CLIENT_ID}_instance${i}.pid"
        if [ -f "$PID_FILE" ]; then
            OLD_PID=$(cat "$PID_FILE" | tr -d '\r\n')
            case "$OLD_PID" in ''|*[!0-9]*) ;; *) kill "$OLD_PID" 2>/dev/null ;; esac
            rm -f "$PID_FILE"
        fi

        STATE_FILE="/var/run/proton_pf_wgc${WG_CLIENT_ID}_instance${i}.port"
        if [ -f "$STATE_FILE" ]; then
            OLD_PORT=$(cat "$STATE_FILE" | tr -d '\r\n')
            eval PC_IP="\$PF_${i}_PC_IP"
            PC_IP=$(printf '%s' "$PC_IP" | tr -d '\r')
            case "$OLD_PORT" in
                ''|*[!0-9]*) ;;
                *)
                    if [ "$OLD_PORT" -ge 1024 ] && [ "$OLD_PORT" -le 65535 ]; then
                        logger -t "PortForward" "Flushing iptables rules for port $OLD_PORT to $PC_IP..."
                        iptables -t nat -D PREROUTING -i "wgc$WG_CLIENT_ID" -p tcp --dport "$OLD_PORT" -j DNAT --to-destination "$PC_IP" 2>/dev/null
                        iptables -t nat -D PREROUTING -i "wgc$WG_CLIENT_ID" -p udp --dport "$OLD_PORT" -j DNAT --to-destination "$PC_IP" 2>/dev/null
                        iptables -D FORWARD -i "wgc$WG_CLIENT_ID" -p tcp -d "$PC_IP" --dport "$OLD_PORT" -j ACCEPT 2>/dev/null
                        iptables -D FORWARD -i "wgc$WG_CLIENT_ID" -p udp -d "$PC_IP" --dport "$OLD_PORT" -j ACCEPT 2>/dev/null
                    fi
                    ;;
            esac
            rm -f "$STATE_FILE"
        fi
    fi
done
# --- END PROTONVPN PF HOOK ---
EOF
chmod 755 /jffs/scripts/wgclient-stop

echo "Deployment Complete! Scripts and hooks are live."
