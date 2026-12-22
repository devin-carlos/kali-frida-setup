#!/usr/bin/env bash
set -euo pipefail

VENV_DIR="${HOME}/.venvs/frida"
TMP_DIR="$(mktemp -d)"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=========================================="
echo "  Kali Android Frida + Objection Setup"
echo "=========================================="
echo ""

# 1 & 2. Interactive prompts for IP address and port
read -r -p "[?] Enter Android device IP address (or press Enter for USB/auto-detect): " DEVICE_IP
DEVICE_IP="$(echo "${DEVICE_IP}" | tr -d '[:space:]')"

ADB_TARGET=""
if [[ -n "${DEVICE_IP}" ]]; then
    if [[ "${DEVICE_IP}" == *:* ]]; then
        ADB_TARGET="${DEVICE_IP}"
    else
        read -r -p "[?] Enter ADB port [5555]: " DEVICE_PORT
        DEVICE_PORT="$(echo "${DEVICE_PORT}" | tr -d '[:space:]')"
        DEVICE_PORT="${DEVICE_PORT:-5555}"
        if ! [[ "${DEVICE_PORT}" =~ ^[0-9]+$ ]] || (( DEVICE_PORT < 1 || DEVICE_PORT > 65535 )); then
            echo "[!] Invalid port: '${DEVICE_PORT}'"
            exit 1
        fi
        ADB_TARGET="${DEVICE_IP}:${DEVICE_PORT}"
    fi
fi

# Ensure base CLI tools exist on Kali
echo ""
echo "[*] Checking required Kali base tools..."
MISSING_BASE=()
command -v adb >/dev/null 2>&1 || MISSING_BASE+=(adb)
command -v curl >/dev/null 2>&1 || MISSING_BASE+=(curl)
command -v xz >/dev/null 2>&1 || MISSING_BASE+=(xz-utils)
command -v python3 >/dev/null 2>&1 || MISSING_BASE+=(python3)
python3 -m venv --help >/dev/null 2>&1 || MISSING_BASE+=(python3-venv)

if [[ ${#MISSING_BASE[@]} -gt 0 ]]; then
    echo "[*] Installing missing Kali packages: ${MISSING_BASE[*]}"
    sudo apt-get update -qq
    sudo apt-get install -y -qq "${MISSING_BASE[@]}"
fi

# 3. Connect via ADB
echo ""
echo "[*] Starting ADB server..."
adb start-server >/dev/null

ADB_ARGS=()
if [[ -n "${ADB_TARGET}" ]]; then
    echo "[*] Connecting to ${ADB_TARGET} via ADB..."
    adb connect "${ADB_TARGET}"
    ADB_ARGS=(-s "${ADB_TARGET}")
    adb "${ADB_ARGS[@]}" wait-for-device
else
    EXISTING_SERIAL="$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
    if [[ -n "${EXISTING_SERIAL}" ]]; then
        echo "[+] Using already-connected ADB device: ${EXISTING_SERIAL}"
        ADB_ARGS=(-s "${EXISTING_SERIAL}")
    else
        echo "[*] Scanning local interfaces for TCP ADB (port 5555)..."
        FOUND_IPS="$(python3 - <<'PYEOF'
import concurrent.futures
import ipaddress
import socket
import subprocess

out = subprocess.check_output(["ip", "-4", "-o", "addr", "show"], text=True)
candidates = []
seen = set()
for line in out.splitlines():
    parts = line.split()
    if len(parts) < 4:
        continue
    iface, cidr = parts[1], parts[3]
    if iface == "lo" or iface.startswith(("docker", "br-", "veth", "tun", "tap")):
        continue
    net = ipaddress.ip_network(cidr, strict=False)
    if net.prefixlen < 24:
        continue
    local_ip = cidr.split("/")[0]
    for host in net.hosts():
        s = str(host)
        if s != local_ip and s not in seen:
            seen.add(s)
            candidates.append(s)

def probe(ip):
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(0.35)
    try:
        return ip if sock.connect_ex((ip, 5555)) == 0 else None
    except OSError:
        return None
    finally:
        sock.close()

if candidates:
    with concurrent.futures.ThreadPoolExecutor(max_workers=64) as ex:
        for res in ex.map(probe, candidates):
            if res:
                print(res)
PYEOF
)"
        if [[ -n "${FOUND_IPS}" ]]; then
            while IFS= read -r ip; do
                [[ -z "${ip}" ]] && continue
                echo "[*] Found ADB port 5555 on ${ip}, connecting..."
                adb connect "${ip}:5555" || true
            done <<< "${FOUND_IPS}"
        else
            echo "[*] No TCP ADB hosts found; waiting for USB Android device..."
            adb wait-for-device
        fi

        SELECTED_SERIAL="$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
        if [[ -n "${SELECTED_SERIAL}" ]]; then
            ADB_ARGS=(-s "${SELECTED_SERIAL}")
        fi
    fi
fi

DEVICE_STATE="$(adb "${ADB_ARGS[@]}" get-state 2>/dev/null || true)"
if [[ "${DEVICE_STATE}" != "device" ]]; then
    echo "[!] Device is not ready (state: '${DEVICE_STATE:-unknown}'). Check USB/wireless debugging authorization."
    adb devices -l
    exit 1
fi
DEVICE_SERIAL="$(adb "${ADB_ARGS[@]}" get-serialno 2>/dev/null || echo "${ADB_ARGS[1]:-default}")"
echo "[+] Connected to ADB device: ${DEVICE_SERIAL}"

# 4. Install frida-tools in Kali
echo ""
echo "[*] Installing/updating frida-tools in Kali (${VENV_DIR})..."
if [[ ! -d "${VENV_DIR}" ]]; then
    python3 -m venv "${VENV_DIR}"
fi
"${VENV_DIR}/bin/pip" install --upgrade -q pip frida-tools

FRIDA_VERSION="$("${VENV_DIR}/bin/frida" --version | tr -d '\r\n')"
echo "[+] Frida installed on Kali: ${FRIDA_VERSION}"

mkdir -p "${HOME}/.local/bin"
for bin_name in frida frida-ps frida-trace frida-ls-devices frida-kill; do
    if [[ -x "${VENV_DIR}/bin/${bin_name}" ]]; then
        ln -sf "${VENV_DIR}/bin/${bin_name}" "${HOME}/.local/bin/${bin_name}"
    fi
done

# 5. Download and install matching frida-server on the Android device
echo ""
echo "[*] Detecting Android CPU architecture..."
ABI="$(adb "${ADB_ARGS[@]}" shell getprop ro.product.cpu.abi | tr -d '\r\n')"
case "${ABI}" in
    arm64-v8a)           FRIDA_ARCH="arm64" ;;
    armeabi-v7a|armeabi) FRIDA_ARCH="arm" ;;
    x86_64)              FRIDA_ARCH="x86_64" ;;
    x86)                 FRIDA_ARCH="x86" ;;
    *)
        echo "[!] Unsupported Android ABI: '${ABI}'"
        exit 1
        ;;
esac
echo "[+] Device ABI: ${ABI} -> Frida arch: ${FRIDA_ARCH}"

REMOTE_VER="$(adb "${ADB_ARGS[@]}" shell "/data/local/tmp/frida-server --version 2>/dev/null || true" | tr -d '\r\n')"
if [[ "${REMOTE_VER}" == "${FRIDA_VERSION}" ]]; then
    echo "[+] Matching frida-server (${FRIDA_VERSION}) already installed on device."
else
    ARCHIVE_NAME="frida-server-${FRIDA_VERSION}-android-${FRIDA_ARCH}.xz"
    DOWNLOAD_URL="https://github.com/frida/frida/releases/download/${FRIDA_VERSION}/${ARCHIVE_NAME}"
    LOCAL_ARCHIVE="${TMP_DIR}/${ARCHIVE_NAME}"
    LOCAL_BIN="${TMP_DIR}/frida-server"

    echo "[*] Downloading ${ARCHIVE_NAME}..."
    curl -fSL "${DOWNLOAD_URL}" -o "${LOCAL_ARCHIVE}"

    echo "[*] Extracting frida-server..."
    xz -dc "${LOCAL_ARCHIVE}" > "${LOCAL_BIN}"

    echo "[*] Pushing frida-server to /data/local/tmp/frida-server..."
    adb "${ADB_ARGS[@]}" push "${LOCAL_BIN}" /data/local/tmp/frida-server
    adb "${ADB_ARGS[@]}" shell "chmod 755 /data/local/tmp/frida-server"
fi

echo "[*] Starting frida-server on Android device..."
run_as_root_on_device() {
    local cmd="$1"
    if [[ "$(adb "${ADB_ARGS[@]}" shell "id -u" 2>/dev/null | tr -d '\r\n')" == "0" ]]; then
        adb "${ADB_ARGS[@]}" shell "${cmd}"
        return 0
    fi
    if adb "${ADB_ARGS[@]}" root >/dev/null 2>&1; then
        sleep 1
        if [[ "$(adb "${ADB_ARGS[@]}" shell "id -u" 2>/dev/null | tr -d '\r\n')" == "0" ]]; then
            adb "${ADB_ARGS[@]}" shell "${cmd}"
            return 0
        fi
    fi
    if adb "${ADB_ARGS[@]}" shell "command -v su >/dev/null 2>&1"; then
        adb "${ADB_ARGS[@]}" shell "su -c '${cmd}'" 2>/dev/null || adb "${ADB_ARGS[@]}" shell "su 0 sh -c '${cmd}'"
        return 0
    fi
    return 1
}

START_CMD="pkill -f /data/local/tmp/frida-server >/dev/null 2>&1 || true; /data/local/tmp/frida-server -D >/dev/null 2>&1 </dev/null"
if run_as_root_on_device "${START_CMD}"; then
    sleep 1
    echo "[+] Verifying Frida connection with frida-ps..."
    if "${VENV_DIR}/bin/frida-ps" -D "${DEVICE_SERIAL}" >/dev/null 2>&1; then
        echo "[+] frida-server is running and responding on ${DEVICE_SERIAL}!"
        "${VENV_DIR}/bin/frida-ps" -D "${DEVICE_SERIAL}" | awk 'NR<=10'
    else
        echo "[!] frida-server started, but frida-ps could not list processes yet."
    fi
else
    echo "[!] Root access not detected on device. Start /data/local/tmp/frida-server manually as root."
fi

# 6. Install objection and its helper dependencies
echo ""
echo "[*] Installing/updating objection and its dependencies..."
"${VENV_DIR}/bin/pip" install --upgrade -q objection
if [[ -x "${VENV_DIR}/bin/objection" ]]; then
    ln -sf "${VENV_DIR}/bin/objection" "${HOME}/.local/bin/objection"
fi

MISSING_OBJ_TOOLS=()
command -v apktool >/dev/null 2>&1 || MISSING_OBJ_TOOLS+=(apktool)
command -v zipalign >/dev/null 2>&1 || MISSING_OBJ_TOOLS+=(zipalign)
command -v apksigner >/dev/null 2>&1 || MISSING_OBJ_TOOLS+=(apksigner)
command -v aapt >/dev/null 2>&1 || MISSING_OBJ_TOOLS+=(aapt)
command -v sqlite3 >/dev/null 2>&1 || MISSING_OBJ_TOOLS+=(sqlite3)
command -v keytool >/dev/null 2>&1 || MISSING_OBJ_TOOLS+=(default-jdk-headless)

if [[ ${#MISSING_OBJ_TOOLS[@]} -gt 0 ]]; then
    echo "[*] Installing missing objection helper packages: ${MISSING_OBJ_TOOLS[*]}"
    sudo apt-get update -qq
    sudo apt-get install -y -qq "${MISSING_OBJ_TOOLS[@]}"
fi

OBJECTION_VER="$("${VENV_DIR}/bin/objection" version 2>&1 | grep -Eo 'objection: [0-9.]+' || true)"
echo "[+] ${OBJECTION_VER:-objection installed}"
echo "[+] Helper tools ready:"
for tool in apktool zipalign apksigner aapt keytool sqlite3; do
    if command -v "${tool}" >/dev/null 2>&1; then
        echo "    - ${tool}: $(command -v "${tool}")"
    else
        echo "    - ${tool}: MISSING"
    fi
done

echo ""
echo "=========================================="
echo "  Setup Complete!"
echo "  Frida     : ${FRIDA_VERSION}"
echo "  Device    : ${DEVICE_SERIAL}"
echo "  Objection : ${OBJECTION_VER:-installed}"
echo ""
echo "  Quick commands:"
echo "    frida-ps -D ${DEVICE_SERIAL}"
echo "    objection -g <package_name> explore"
echo "=========================================="
