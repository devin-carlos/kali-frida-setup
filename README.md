# kali-frida-setup

Interactive setup script for Kali Linux to connect to an Android device over ADB, install `frida-tools`, push and start the matching `frida-server` binary on the Android device, and install `objection` along with its APK tooling dependencies.

## Features

1. **Interactive ADB connection**: Prompts for the Android device IP address and port (default `5555`), or falls back to USB / local subnet TCP ADB auto-detection when left blank.
2. **Frida on Kali**: Installs/upgrades `frida-tools` in `~/.venvs/frida` (PEP 668 safe) and symlinks CLI tools (`frida`, `frida-ps`, `frida-trace`, `frida-ls-devices`, `frida-kill`) into `~/.local/bin`.
3. **Matching `frida-server` on Android**: Detects `ro.product.cpu.abi` (`arm64`, `arm`, `x86_64`, `x86`), downloads the matching `frida-server` release from GitHub, pushes it to `/data/local/tmp/frida-server`, starts it as root, and verifies with `frida-ps`.
4. **Objection & helpers**: Installs/upgrades `objection` in `~/.venvs/frida`, symlinks `~/.local/bin/objection`, and ensures `apktool`, `zipalign`, `apksigner`, `aapt`, `sqlite3`, and `keytool` (`default-jdk-headless`) are installed.

## Usage

```bash
git clone https://github.com/devin-carlos/kali-frida-setup.git
cd kali-frida-setup
chmod +x setup_frida.sh
./setup_frida.sh
```

> **Note:** Running `frida-server` on the Android device requires root access (`su` or `adb root`), and `~/.local/bin` should be in your `$PATH` (or invoke `~/.venvs/frida/bin/frida-ps` / `~/.venvs/frida/bin/objection` directly).
