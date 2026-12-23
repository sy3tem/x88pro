#!/usr/bin/env bash
# Inspect the X88pro edge image produced by the GitHub Actions build.
# Reads the .img.xz/.sha256 pair from the artifact directory and prints a report.
set -euo pipefail

ART_DIR="${1:?usage: verify-x88-edge.sh ARTIFACT_DIR}"
IMG="$(find "$ART_DIR" -maxdepth 1 -type f -name '*.img.xz' | head -n 1)"
SHA="$(find "$ART_DIR" -maxdepth 1 -type f -name '*.img.xz.sha256' | head -n 1)"
[ -n "$IMG" ] && [ -n "$SHA" ] || { echo "artifact .img.xz / .sha256 missing" >&2; exit 1; }

echo "== artifact =="
ls -l "$IMG" "$SHA"
( cd "$(dirname "$IMG")" && sha256sum -c "$(basename "$SHA")" )
xz --test "$IMG"
echo "xz stream: OK"

RAW="$(mktemp /tmp/x88-edge-XXXXXX.img)"
LOOP=""
MNT=()
cleanup() {
  for m in "${MNT[@]}"; do sudo umount "$m" 2>/dev/null || true; done
  [ -n "$LOOP" ] && sudo losetup -d "$LOOP" 2>/dev/null || true
  rm -f "$RAW"
}
trap cleanup EXIT

xz -T0 -dc "$IMG" > "$RAW"
LOOP="$(sudo losetup --find --show --partscan "$RAW")"
echo "loop: $LOOP"
sudo partprobe "$LOOP" 2>/dev/null || true
sleep 1
sudo lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINT "$LOOP" || true

ROOT=""
BOOT=""
for part in $(lsblk -ln -o NAME "$LOOP" | grep -E 'p[0-9]+$'); do
  dev="/dev/$part"
  mnt="/mnt/$part"
  sudo mkdir -p "$mnt"
  if sudo mount -o ro "$dev" "$mnt" 2>/dev/null; then
    MNT+=("$mnt")
    if sudo test -f "$mnt/etc/os-release"; then ROOT="$mnt"; fi
    if sudo test -f "$mnt/armbianEnv.txt" || sudo test -d "$mnt/dtb/rockchip"; then BOOT="$mnt"; fi
  fi
done
if [ -z "$ROOT" ]; then echo "FAIL: rootfs partition with /etc/os-release not found" >&2; exit 1; fi
if [ -z "$BOOT" ] && sudo test -d "$ROOT/boot/dtb/rockchip"; then BOOT="$ROOT/boot"; fi
if [ -z "$BOOT" ]; then echo "FAIL: boot partition not found" >&2; exit 1; fi
echo "root mount: $ROOT; boot mount: $BOOT"

FAIL=0
ok()  { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

echo "== os-release =="
sudo grep -E '^(PRETTY_NAME|VERSION_ID|VERSION_CODENAME|UBUNTU_CODENAME)=' "$ROOT/etc/os-release" || true
if sudo grep -Eq '^(VERSION_CODENAME|UBUNTU_CODENAME)="?resolute"?$' "$ROOT/etc/os-release"; then
  ok "Ubuntu resolute"
else
  bad "expected Ubuntu resolute"
fi

echo "== kernel / modules =="
KVER="$(ls -d "$ROOT"/usr/lib/modules/* | head -n 1 | xargs -r basename)"
echo "kernel module tree: $KVER"
case "$KVER" in
  7.*) ok "7.x kernel" ;;
  *) bad "expected a 7.x kernel, got '$KVER'" ;;
esac
for mod in skw_sdio_lite swt6621s_wifi skwbt; do
  hit="$(sudo find "$ROOT/usr/lib/modules/$KVER" -type f -name "${mod}.ko*" | head -n 1 || true)"
  if [ -n "$hit" ]; then ok "module $mod: ${hit#$ROOT}"; else bad "missing module $mod"; fi
done

echo "== SWT6621S firmware =="
FW="$ROOT/usr/lib/firmware/seekwave"
sudo ls -l "$FW" 2>/dev/null || true
for fw in SWT6621S_IRAM_SDIO.bin SWT6621S_DRAM_SDIO.bin SWT6621S_NV_SDIO.bin SWT6621S_SEEKWAVE_R00001.bin sv6160lite.nvbin; do
  if sudo test -s "$FW/$fw"; then ok "firmware file $fw"; else bad "missing firmware file $fw"; fi
done

echo "== wifi module config =="
for f in "$ROOT"/etc/modules-load.d/*swt* "$ROOT"/etc/modules-load.d/*ea6621s* "$ROOT"/etc/modprobe.d/*swt*; do
  sudo test -f "$f" || continue
  echo "--- ${f#$ROOT}"
  sudo cat "$f"
done
if sudo grep -Rqs 'swt6621s' "$ROOT/usr/lib/modules/$KVER/modules.alias" 2>/dev/null; then
  ok "swt6621s module aliases present (udev autoload)"
else
  echo "INFO: no swt6621s module alias found in modules.alias (in-tree driver may use platform alias)"
fi
sudo find "$ROOT/usr/lib/firmware/seekwave" -maxdepth 1 -type f -name 'SWT6621S_IRAM_SDIO*' -printf '%f\n' 2>/dev/null || true

echo "== dtb / boot config =="
echo "--- armbianEnv.txt"
sudo cat "$BOOT/armbianEnv.txt" || true
DTB="$BOOT/dtb/rockchip/rk3528-x88pro.dtb"
if sudo test -s "$DTB"; then
  ok "dtb exists: rk3528-x88pro.dtb"
  echo "model: $(fdtget -t s "$DTB" / model 2>&1 || true)"
  echo "compatible: $(fdtget -t s "$DTB" / compatible 2>&1 || true)"
  rgres="$(fdtget -t x "$DTB" /sdio-pwrseq reset-gpios 2>&1 || true)"
  echo "sdio-pwrseq reset-gpios: $rgres"
  case "$rgres" in
    *FDT_ERR*|"") bad "sdio-pwrseq reset-gpios missing in dtb" ;;
    *) ok "sdio-pwrseq has reset-gpios" ;;
  esac
else
  bad "rk3528-x88pro.dtb missing"
fi
sudo find "$BOOT/dtb/rockchip/overlay" -maxdepth 1 -name '*wifi-sv6160lite*' -o -name '*wifi-aic8800*' 2>/dev/null | sed "s#^$BOOT#/boot#" || true

echo "== first-boot provisioning =="
for f in "$ROOT/root/provisioning.sh" "$ROOT/root/init-wifi.sh" "$ROOT/root/init-display.sh"; do
  if sudo test -s "$f"; then ok "present: ${f#$ROOT}"; else bad "missing: ${f#$ROOT}"; fi
done
if sudo test -L "$ROOT/etc/systemd/system/multi-user.target.wants/x88pro-provision.service"; then
  ok "x88pro-provision.service enabled"
else
  bad "x88pro-provision.service not enabled"
fi

echo "== login policy =="
ROOT_HASH="$(sudo awk -F: '$1=="root"{print $2}' "$ROOT/etc/shadow")"
if python3 - "$ROOT_HASH" <<'PY'
import sys, crypt
h = sys.argv[1]
print("root hash prefix:", h[:3])
raise SystemExit(0 if crypt.crypt("hao123.com@@@", h) == h else 1)
PY
then
  ok "root password matches prior password"
else
  bad "root password does not match prior password"
fi
if sudo test -e "$ROOT/root/.not_logged_in_yet"; then
  bad "first-login sentinel still present"
else
  ok "first-login sentinel removed"
fi
if sudo test -e "$ROOT/etc/profile.d/armbian-check-first-login.sh"; then
  bad "first-login profile hook still present"
else
  ok "first-login profile hook removed"
fi
if sudo test -e "$ROOT/tmp/customize-image.sh"; then
  bad "customize-image.sh left in /tmp"
else
  ok "customize-image.sh removed from image /tmp"
fi

echo "== docker =="
if sudo test -x "$ROOT/usr/bin/docker"; then ok "docker binary present"; else bad "docker binary missing"; fi
DOCKER_PKG="$(sudo awk 'BEGIN{RS="";FS="\n"} $1=="Package: docker.io" {print $0; exit}' "$ROOT/var/lib/dpkg/status" || true)"
if [ -n "$DOCKER_PKG" ]; then
  echo "$DOCKER_PKG" | grep -E '^(Version|Status):' || true
  ok "docker.io package registered"
else
  bad "docker.io package not registered"
fi
if sudo test -s "$ROOT/etc/docker/daemon.json"; then
  sudo cat "$ROOT/etc/docker/daemon.json"
  ok "docker daemon.json present"
else
  bad "docker daemon.json missing"
fi
for unit in docker containerd; do
  if sudo test -L "$ROOT/etc/systemd/system/multi-user.target.wants/${unit}.service"; then
    ok "${unit}.service enabled"
  else
    bad "${unit}.service not enabled"
  fi
done
if sudo grep -q '^docker:.*\broot\b' "$ROOT/etc/group"; then ok "root in docker group"; else bad "root not in docker group"; fi

echo "== nezha agent =="
if sudo test -x "$ROOT/opt/nezha/agent/nezha-agent"; then ok "nezha-agent binary present"; else bad "nezha-agent missing"; fi
if sudo test -s "$ROOT/opt/nezha/agent/config.yml"; then
  ok "nezha config present"
  echo "config server: $(sudo grep '^server:' "$ROOT/opt/nezha/agent/config.yml" || true)"
  if sudo grep -q '^client_secret: rubFos1woDjK3nMsyNQ9qy1yG6GcGZHv$' "$ROOT/opt/nezha/agent/config.yml"; then
    ok "nezha client_secret matches prior config"
  else
    bad "nezha client_secret differs"
  fi
else
  bad "nezha config missing"
fi
if sudo test -L "$ROOT/etc/systemd/system/multi-user.target.wants/nezha-agent.service"; then
  ok "nezha-agent.service enabled"
else
  bad "nezha-agent.service not enabled"
fi

echo "== build traces =="
for f in root/.bash_history root/.viminfo usr/local/sbin/x88pro13-customize.sh root/x88pro13-customize.log; do
  if sudo test -e "$ROOT/$f"; then bad "trace present: /$f"; else ok "trace absent: /$f"; fi
done

echo "== summary: FAIL=$FAIL =="
[ "$FAIL" -eq 0 ]
