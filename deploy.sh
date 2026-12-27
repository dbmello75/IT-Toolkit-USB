#!/usr/bin/env bash
set -euo pipefail

# Xibo installer release, shown in the Ventoy menu title.
# The date is when this deploy was last changed, not when the USB was written:
# update both lines by hand whenever the deploy changes.
XIBO_DEFAULT_VERSION=1.03
XIBO_RELEASE_DATE=2026-12-23

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# VicPro keeps this submodule in Tools/. The second path covers checkouts from
# before 2026-12-26, when it was at the VicPro root.
DISPLAY_DIR="${DISPLAY_AUTOINSTALL_DIR:-}"
if [[ -z "$DISPLAY_DIR" ]]; then
    DISPLAY_DIR="$ROOT_DIR/../../Displays/Players/AutoInstall"
    [[ -d "$DISPLAY_DIR" ]] || DISPLAY_DIR="$ROOT_DIR/../Displays/Players/AutoInstall"
fi
USB_MOUNT=${USB_MOUNT:-}
PROFILE=${PROFILE:-full}
REMOTE_SSH=${REMOTE_SSH:-remote}
REMOTE_PATH=${REMOTE_PATH:-/var/www/display}
TOOLKIT_REMOTE_PATH=${TOOLKIT_REMOTE_PATH:-${REMOTE_PATH%/}/toolkit}
TOOLKIT_REMOTE_PATH=${TOOLKIT_REMOTE_PATH%/}
SSH_USER=${SUDO_USER:-${USER:-root}}

case "${1:-}" in
    -h|--help)
        echo "Usage: USB_MOUNT=/path/to/Ventoy PROFILE=full $0 [--check]"
        echo "--check validates local inputs without publishing or updating the USB."
        exit 0
        ;;
    --check|"") ;;
    *) echo "[FAIL] Unknown option: $1" >&2; exit 2 ;;
esac
(( $# <= 1 )) || exit 2

if [[ ! -f "$DISPLAY_DIR/deploy.sh" ]]; then
    echo "[FAIL] Displays AutoInstall not found. Use the VicPro checkout or set DISPLAY_AUTOINSTALL_DIR." >&2
    exit 1
fi
bash "$DISPLAY_DIR/deploy.sh" --check

xibo_version=${XIBO_VERSION:-}
if [[ "${1:-}" == "--check" ]]; then
    xibo_version=${xibo_version:-$XIBO_DEFAULT_VERSION}
elif [[ -z "$xibo_version" ]]; then
    read -rp "Xibo installer version [$XIBO_DEFAULT_VERSION]: " xibo_version || xibo_version=""
    xibo_version=${xibo_version:-$XIBO_DEFAULT_VERSION}
fi
xibo_version=${xibo_version#[Vv]}
if [[ ! "$xibo_version" =~ ^[0-9]+\.[0-9]{2}$ ]]; then
    echo "[FAIL] Invalid Xibo version: $xibo_version (expected format: 1.00)" >&2
    exit 1
fi
xibo_title="Xibo iClient Install V$xibo_version $XIBO_RELEASE_DATE"
echo "Ventoy menu title: $xibo_title"

work_dir="$(mktemp -d)"
trap 'rm -rf -- "$work_dir"' EXIT
stage="$work_dir/files"
mkdir -p "$stage"/{auto,config,tools,ventoy}
cp -a "$ROOT_DIR/ventoy/." "$stage/ventoy/"
python3 -I - "$stage/ventoy/ventoy.json" "$xibo_title" <<'PY'
import json
import sys
from pathlib import Path
path = Path(sys.argv[1])
config = json.loads(path.read_text())
entries = [e for e in config["menu_alias"] if e["alias"] == "Xibo iClient Install"]
if len(entries) != 1:
    sys.exit("[FAIL] ventoy.json must contain the alias 'Xibo iClient Install' exactly once.")
entries[0]["alias"] = sys.argv[2]
path.write_text(json.dumps(config, indent=2, ensure_ascii=False) + "\n")
PY
cp -p "$ROOT_DIR"/tools/{update-usb.sh,update-usb.ps1,Windows-Info.cmd,Windows-Info.ps1} "$stage/tools/"
cp "$ROOT_DIR"/auto/{en-us_bios-key.xml,en-us_safe-part.xml,pt-br_bios-key.xml,pt-br_safe-part.xml,zorin-grub.cfg,zorin-isolinux.cfg} "$stage/auto/"
cp "$ROOT_DIR/config/manifest.json" "$stage/config/"
cp "$DISPLAY_DIR"/auto/{xibo-auto.cfg,xibo-grub.cfg} "$stage/auto/"

# Zorin OS: auto/zorin-auto.seed is a template, because this repository is
# public. The temporary password hash is filled in here and the preseed only
# reaches the USB inside auto/zorin-inject.tar.gz (Ventoy injection puts it at
# /preseed.cfg in the initramfs). It is never part of the public package.
zorin_seed="$ROOT_DIR/auto/zorin-auto.seed"
if [[ "$(grep -c '@@ZORIN_PASSWORD_HASH@@' "$zorin_seed")" != 1 ]]; then
    echo "[FAIL] $zorin_seed must contain @@ZORIN_PASSWORD_HASH@@ exactly once." >&2
    exit 1
fi
if [[ "${1:-}" == "--check" ]]; then
    zorin_hash='!'
elif [[ -n "${ZORIN_PASSWORD_HASH:-}" ]]; then
    zorin_hash=$ZORIN_PASSWORD_HASH
else
    read -rsp "Zorin temporary password (user vicpro): " zorin_pw; echo
    read -rsp "Confirm Zorin temporary password: " zorin_pw2; echo
    if [[ -z "$zorin_pw" || "$zorin_pw" != "$zorin_pw2" ]]; then
        echo "[FAIL] Zorin password empty or the two entries differ." >&2
        exit 1
    fi
    zorin_hash="$(printf '%s\n' "$zorin_pw" | openssl passwd -6 -stdin)"
    unset zorin_pw zorin_pw2
fi
if [[ "$zorin_hash" != '!' && "$zorin_hash" != '$6$'* ]]; then
    echo "[FAIL] ZORIN_PASSWORD_HASH must be a SHA-512 crypt hash (\$6\$...)." >&2
    exit 1
fi
mkdir -p "$work_dir/zorin"
python3 -I - "$zorin_seed" "$work_dir/zorin/preseed.cfg" "$zorin_hash" <<'PY'
import sys
from pathlib import Path
seed = Path(sys.argv[1]).read_text()
Path(sys.argv[2]).write_text(seed.replace("@@ZORIN_PASSWORD_HASH@@", sys.argv[3]))
PY
tar --owner=0 --group=0 --numeric-owner -czf "$stage/auto/zorin-inject.tar.gz" \
    -C "$work_dir/zorin" preseed.cfg

python3 - "$stage" "$PROFILE" <<'PY'
import json
import sys
from pathlib import Path

root = Path(sys.argv[1])
config = json.loads((root / "ventoy/ventoy.json").read_text())
manifest = json.loads((root / "config/manifest.json").read_text())
if sys.argv[2] not in manifest["profiles"]:
    sys.exit(f"[FAIL] Unknown profile: {sys.argv[2]}")

def check_file(path):
    if not path.startswith("/") or not (root / path.lstrip("/")).is_file():
        sys.exit(f"[FAIL] Missing Ventoy file: {path}")

images = {
    f"/{component['destination']}/{component['filename']}"
    for component in manifest["components"]
}
for section, rules in config.items():
    plugin = section.removesuffix("_legacy").removesuffix("_uefi")
    if plugin not in {"menu_alias", "menu_tip", "auto_install", "conf_replace", "injection"}:
        continue
    seen = set()
    for rule in rules:
        image = rule["iso" if plugin == "conf_replace" else "image"]
        key = (image, rule.get("org"))
        if key in seen:
            sys.exit(f"[FAIL] Duplicate {section} rule for {key}")
        seen.add(key)
        if plugin in {"auto_install", "conf_replace", "injection"} and image not in images:
            sys.exit(f"[FAIL] {section} image missing from manifest: {image}")
        if plugin == "injection":
            check_file(rule["archive"])
        if plugin == "auto_install":
            templates = rule["template"]
            for template in [templates] if isinstance(templates, str) else templates:
                check_file(template)
        if plugin == "conf_replace":
            check_file(rule["new"])
PY

if [[ "${1:-}" == "--check" ]]; then
    echo "[OK] Toolkit files and Ventoy paths validated."
    exit 0
fi

if [[ -z "$USB_MOUNT" ]] || ! mountpoint -q -- "$USB_MOUNT"; then
    echo "[FAIL] Set USB_MOUNT to the mounted Ventoy data partition." >&2
    exit 1
fi

run_remote() {
    if [[ "$EUID" -eq 0 && "$SSH_USER" != "root" ]]; then
        sudo -u "$SSH_USER" -H "$@"
    else
        "$@"
    fi
}

package=it-toolkit-files.tar.gz
checksum=it-toolkit-files.sha256
# The active preseeds contain local account password hashes. Keep the boot files
# together on the administratively prepared USB and out of the public archive.
tar --exclude=./auto/xibo-auto.cfg --exclude=./auto/xibo-grub.cfg \
    --exclude=./auto/zorin-inject.tar.gz \
    --owner=0 --group=0 --numeric-owner -czf "$work_dir/$package" -C "$stage" .
(cd "$work_dir" && sha256sum "$package" > "$checksum")

# Prepare ISOs before publishing or activating the new configuration.
mkdir -p "$USB_MOUNT/config"
MANIFEST="$stage/config/manifest.json" bash "$stage/tools/update-usb.sh" \
    --target "$USB_MOUNT" --profile "$PROFILE" --skip-toolkit-refresh

bash "$DISPLAY_DIR/deploy.sh"

menu="$work_dir/ventoy.json"
mv "$stage/ventoy/ventoy.json" "$menu"
cp -a "$stage/." "$USB_MOUNT/"
cp "$menu" "$USB_MOUNT/ventoy/ventoy.json.tmp"
mv -f "$USB_MOUNT/ventoy/ventoy.json.tmp" "$USB_MOUNT/ventoy/ventoy.json"

run_remote ssh "$REMOTE_SSH" "mkdir -p '$TOOLKIT_REMOTE_PATH'"
for file in "$package" "$checksum"; do
    run_remote scp -q "$work_dir/$file" "$REMOTE_SSH:$TOOLKIT_REMOTE_PATH/$file.tmp"
done
run_remote ssh "$REMOTE_SSH" "chmod 644 '$TOOLKIT_REMOTE_PATH/$package.tmp' '$TOOLKIT_REMOTE_PATH/$checksum.tmp' && mv '$TOOLKIT_REMOTE_PATH/$package.tmp' '$TOOLKIT_REMOTE_PATH/$package' && mv '$TOOLKIT_REMOTE_PATH/$checksum.tmp' '$TOOLKIT_REMOTE_PATH/$checksum'"

cp "$work_dir/$checksum" "$USB_MOUNT/config/$checksum"
sync -f "$USB_MOUNT"
echo "[OK] Toolkit published and USB synchronized."
