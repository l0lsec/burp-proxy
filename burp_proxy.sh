#!/usr/bin/env bash
set -euo pipefail

BURP_PORT="${BURP_PORT:-8080}"
PROXY_ADDR="127.0.0.1:${BURP_PORT}"
BURP_CERT_HASH="9a5ba575"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

usage() {
    cat <<EOF
${BOLD}Android Burp Proxy Manager${RESET}

Usage: $(basename "$0") <command>

Commands:
  on       Enable Burp proxy (adb reverse tunnel + global proxy)
  off      Disable Burp proxy and restore direct connection
  status   Show current proxy configuration and connectivity
  cert     Install Burp CA as a system certificate (requires root)

Environment:
  BURP_PORT   Burp listener port (default: 8080)
EOF
}

check_adb() {
    if ! command -v adb &>/dev/null; then
        echo -e "${RED}Error: adb not found in PATH${RESET}" >&2
        exit 1
    fi
    local count
    count=$(adb devices | grep -c 'device$' || true)
    if [[ "$count" -eq 0 ]]; then
        echo -e "${RED}Error: no Android device connected${RESET}" >&2
        exit 1
    fi
}

check_burp() {
    if ! lsof -i :"$BURP_PORT" -P -n 2>/dev/null | grep -q LISTEN; then
        echo -e "${YELLOW}Warning: nothing listening on port ${BURP_PORT} — is Burp running?${RESET}"
        return 1
    fi
    return 0
}

proxy_on() {
    echo -e "${CYAN}[1/3] Checking Burp on port ${BURP_PORT}...${RESET}"
    check_burp || true

    echo -e "${CYAN}[2/3] Setting up adb reverse tunnel (device:${BURP_PORT} -> host:${BURP_PORT})...${RESET}"
    adb reverse tcp:"$BURP_PORT" tcp:"$BURP_PORT"

    echo -e "${CYAN}[3/3] Setting Android global HTTP proxy to ${PROXY_ADDR}...${RESET}"
    adb shell settings put global http_proxy "$PROXY_ADDR"

    local current
    current=$(adb shell settings get global http_proxy)
    if [[ "$current" == "$PROXY_ADDR" ]]; then
        echo -e "${GREEN}Proxy enabled: ${PROXY_ADDR}${RESET}"
    else
        echo -e "${RED}Failed to set proxy (current: ${current})${RESET}" >&2
        exit 1
    fi
}

proxy_off() {
    echo -e "${CYAN}[1/3] Removing adb reverse tunnel...${RESET}"
    adb reverse --remove tcp:"$BURP_PORT" 2>/dev/null || true

    echo -e "${CYAN}[2/3] Clearing Android global HTTP proxy...${RESET}"
    adb shell settings put global http_proxy :0

    echo -e "${CYAN}[3/3] Verifying...${RESET}"
    local current
    current=$(adb shell settings get global http_proxy)
    if [[ "$current" == ":0" || "$current" == "null" || -z "$current" ]]; then
        echo -e "${GREEN}Proxy disabled — direct connection restored${RESET}"
    else
        echo -e "${YELLOW}Proxy may still be set: ${current}${RESET}"
        echo -e "${YELLOW}Try toggling airplane mode or rebooting the device to fully clear.${RESET}"
    fi
}

proxy_status() {
    echo -e "${BOLD}=== Android Burp Proxy Status ===${RESET}\n"

    # Device
    local device
    device=$(adb devices | grep 'device$' | awk '{print $1}')
    echo -e "${BOLD}Device:${RESET}       ${device:-none}"

    # Proxy setting
    local proxy
    proxy=$(adb shell settings get global http_proxy 2>/dev/null || echo "unknown")
    if [[ "$proxy" == "$PROXY_ADDR" ]]; then
        echo -e "${BOLD}Proxy:${RESET}        ${GREEN}${proxy} (active)${RESET}"
    elif [[ "$proxy" == ":0" || "$proxy" == "null" || -z "$proxy" ]]; then
        echo -e "${BOLD}Proxy:${RESET}        ${YELLOW}disabled${RESET}"
    else
        echo -e "${BOLD}Proxy:${RESET}        ${RED}${proxy} (unexpected)${RESET}"
    fi

    # Reverse tunnel
    local tunnels
    tunnels=$(adb reverse --list 2>/dev/null || echo "")
    if echo "$tunnels" | grep -q "tcp:${BURP_PORT}"; then
        echo -e "${BOLD}ADB Tunnel:${RESET}   ${GREEN}tcp:${BURP_PORT} -> tcp:${BURP_PORT}${RESET}"
    else
        echo -e "${BOLD}ADB Tunnel:${RESET}   ${YELLOW}not established${RESET}"
    fi

    # Burp on host
    if check_burp &>/dev/null; then
        echo -e "${BOLD}Burp (host):${RESET}  ${GREEN}listening on port ${BURP_PORT}${RESET}"
    else
        echo -e "${BOLD}Burp (host):${RESET}  ${RED}not detected on port ${BURP_PORT}${RESET}"
    fi

    # Burp CA cert
    local cert_check
    cert_check=$(adb shell "ls /system/etc/security/cacerts/${BURP_CERT_HASH}.0 2>/dev/null && echo found || echo missing")
    if [[ "$cert_check" == *"found"* ]]; then
        echo -e "${BOLD}Burp CA:${RESET}      ${GREEN}installed (system)${RESET}"
    else
        echo -e "${BOLD}Burp CA:${RESET}      ${RED}not installed — run '$(basename "$0") cert'${RESET}"
    fi

    # Connectivity test
    echo ""
    echo -e "${BOLD}Connectivity:${RESET}"
    local reach
    reach=$(adb shell "wget -q -O /dev/null http://127.0.0.1:${BURP_PORT} 2>&1; echo \$?" || echo "1")
    if [[ "$reach" == *"0"* ]]; then
        echo -e "  Tunnel -> Burp:  ${GREEN}OK${RESET}"
    else
        echo -e "  Tunnel -> Burp:  ${RED}FAILED${RESET}"
    fi
}

install_cert() {
    echo -e "${CYAN}[1/4] Downloading Burp CA from http://127.0.0.1:${BURP_PORT}/cert...${RESET}"
    local tmpdir
    tmpdir=$(mktemp -d)
    curl -sf -o "${tmpdir}/burp.der" "http://127.0.0.1:${BURP_PORT}/cert" || {
        echo -e "${RED}Failed to download cert — is Burp running on port ${BURP_PORT}?${RESET}" >&2
        rm -rf "$tmpdir"
        exit 1
    }

    echo -e "${CYAN}[2/4] Converting to Android system cert format...${RESET}"
    openssl x509 -inform DER -in "${tmpdir}/burp.der" -out "${tmpdir}/burp.pem"
    local hash
    hash=$(openssl x509 -inform PEM -subject_hash_old -in "${tmpdir}/burp.pem" | head -1)
    cp "${tmpdir}/burp.pem" "${tmpdir}/${hash}.0"

    echo -e "${CYAN}[3/4] Pushing to device...${RESET}"
    adb push "${tmpdir}/${hash}.0" "/sdcard/${hash}.0"

    echo -e "${CYAN}[4/4] Installing as system CA (requires root)...${RESET}"
    adb shell "su -c 'mount -o rw,remount /system 2>/dev/null; mount -o rw,remount / 2>/dev/null'" 2>/dev/null || true
    adb shell "cp /sdcard/${hash}.0 /system/etc/security/cacerts/${hash}.0 && chmod 644 /system/etc/security/cacerts/${hash}.0"

    local verify
    verify=$(adb shell "ls /system/etc/security/cacerts/${hash}.0 2>/dev/null && echo ok || echo fail")
    if [[ "$verify" == *"ok"* ]]; then
        echo -e "${GREEN}Burp CA installed as system cert: ${hash}.0${RESET}"
    else
        echo -e "${RED}Failed to install cert — device may not be rooted${RESET}" >&2
        exit 1
    fi

    rm -rf "$tmpdir"
}

# --- Main ---
if [[ $# -lt 1 ]]; then
    usage
    exit 1
fi

check_adb

case "$1" in
    on|enable)   proxy_on ;;
    off|disable) proxy_off ;;
    status|st)   proxy_status ;;
    cert)        install_cert ;;
    -h|--help)   usage ;;
    *)
        echo -e "${RED}Unknown command: $1${RESET}" >&2
        usage
        exit 1
        ;;
esac
