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

# Validate critical config fields before using in ip/iptables/curl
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

# Build curl TLS config (verified --cacert when configured; -k fallback ONLY when unset for self-signed local HTTPS)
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
    # Note: 60 seconds is the strict maximum lifetime ProtonVPN allows for NAT-PMP leases.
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

                    # Push the port and limits to Transmission RPC (credentials passed via stdin, never argv)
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
                        # Flush existing rules using OLD_PORT to prevent stale rules
                        if [ -n "$OLD_PORT" ]; then
                            iptables -t nat -D PREROUTING -i "wgc$WG_CLIENT_ID" -p tcp --dport "$OLD_PORT" -j DNAT --to-destination "$PC_IP" 2>/dev/null
                            iptables -t nat -D PREROUTING -i "wgc$WG_CLIENT_ID" -p udp --dport "$OLD_PORT" -j DNAT --to-destination "$PC_IP" 2>/dev/null
                            iptables -D FORWARD -i "wgc$WG_CLIENT_ID" -p tcp -d "$PC_IP" --dport "$OLD_PORT" -j ACCEPT 2>/dev/null
                            iptables -D FORWARD -i "wgc$WG_CLIENT_ID" -p udp -d "$PC_IP" --dport "$OLD_PORT" -j ACCEPT 2>/dev/null
                        fi

                        # Insert precise routing rules for VPN Director compatibility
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

    # --- The Heartbeat ---
    # ProtonVPN strictly closes the NAT-PMP forwarded port after exactly 60 seconds.
    # Sleeping for 45 seconds ensures a continuous port forward without spamming the gateway.
    sleep 45
done
