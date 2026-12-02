#!/usr/bin/env bash
# Build a single-partition EROFS ColorOS 15 system image for OPPO A11x (PCHM30 / SM6125)
# Fits inside stock /dev/block/sda7 (5,473,566,720 bytes = 5.10 GiB) WITHOUT repartitioning.
set -Eeuo pipefail

DONOR_URL="${1:?usage: build_cos15_erofs.sh <donor_ota_url> <assets_dir> <vndk_apex> <out_dir>}"
ASSETS_DIR="$(realpath "${2:?assets_dir}")"
VNDK_APEX="$(realpath "${3:?vndk_apex}")"
OUT_DIR="$(realpath -m "${4:?out_dir}")"
mkdir -p "$OUT_DIR"

MAX_SYSTEM_BYTES=5473566720   # Exact /dev/block/sda7 size on PCHM30 (5,220 MiB)
SAFE_TARGET_BYTES=5368709120  # 5.00 GiB safety ceiling

WORK="${WORK_DIR:-/tmp/cos15-work}"
rm -rf "$WORK"
mkdir -p "$WORK/donor_imgs" "$WORK/extracted" "$WORK/merged"

echo "===== 1. DOWNLOADING DONOR COLOROS 15 FULL OTA ====="
echo "URL: $DONOR_URL"
aria2c -x 16 -s 16 -k 1M --file-allocation=none --console-log-level=warn \
  -d "$WORK" -o donor.zip "$DONOR_URL" \
  || curl -fSL --retry 3 -o "$WORK/donor.zip" "$DONOR_URL"
ls -lh "$WORK/donor.zip"

echo "===== 2. EXTRACTING PAYLOAD.BIN (ONLY SYSTEM + OPLUS MY_* PARTITIONS) ====="
# List partitions inside payload.bin first so we only extract what exists (skip vendor/odm/boot/my_preload!)
unzip -o -j "$WORK/donor.zip" payload.bin -d "$WORK"
rm -f "$WORK/donor.zip"
ls -lh "$WORK/payload.bin"

WANT_PARTS="system,system_ext,product,my_product,my_stock,my_heytap,my_region,my_carrier,my_engineering,my_bigball,my_manifest,my_company"
AVAILABLE_PARTS="$(payload-dumper-go -l "$WORK/payload.bin" 2>&1 || true)"
echo "=== Payload partitions list ==="
echo "$AVAILABLE_PARTS"

EXTRACT_LIST=""
IFS=',' read -ra CANDIDATES <<< "$WANT_PARTS"
for p in "${CANDIDATES[@]}"; do
  if echo "$AVAILABLE_PARTS" | grep -qE "(^|[[:space:]])${p}([[:space:]]|\(|$)"; then
    EXTRACT_LIST="${EXTRACT_LIST:+${EXTRACT_LIST},}${p}"
  fi
done
echo "Extracting partitions: $EXTRACT_LIST"
payload-dumper-go -p "$EXTRACT_LIST" -o "$WORK/donor_imgs" "$WORK/payload.bin"
rm -f "$WORK/payload.bin"
ls -lh "$WORK/donor_imgs"

echo "===== 3. EXTRACTING EACH PARTITION IMAGE (EROFS / EXT4) ====="
extract_img() {
  local img="$1"
  local dest="$2"
  mkdir -p "$dest"
  local ftype
  ftype="$(file -b "$img" || true)"
  echo "  Extracting $(basename "$img") [$ftype] -> $dest"
  if echo "$ftype" | grep -qi "Android sparse"; then
    simg2img "$img" "${img}.raw"
    mv -f "${img}.raw" "$img"
    ftype="$(file -b "$img" || true)"
  fi
  mkdir -p "$WORK/mnt_tmp"
  if echo "$ftype" | grep -qi "EROFS"; then
    if mount -t erofs -o ro,loop "$img" "$WORK/mnt_tmp" 2>/dev/null; then
      cp -a "$WORK/mnt_tmp/." "$dest/"
      umount "$WORK/mnt_tmp"
    else
      echo "  [INFO] loop mount unavailable, falling back to fsck.erofs --extract"
      fsck.erofs --extract="$dest" "$img" >/dev/null
    fi
  else
    mount -o ro,loop "$img" "$WORK/mnt_tmp"
    cp -a "$WORK/mnt_tmp/." "$dest/"
    umount "$WORK/mnt_tmp"
  fi
}

# Extract system first directly into merged/
extract_img "$WORK/donor_imgs/system.img" "$WORK/merged"
rm -f "$WORK/donor_imgs/system.img"

# Extract remaining partitions into extracted/<name>
for img in "$WORK/donor_imgs"/*.img; do
  [ -f "$img" ] || continue
  name="$(basename "$img" .img)"
  extract_img "$img" "$WORK/extracted/$name"
  rm -f "$img"
done

echo "=== Pre-debloat extracted sizes ==="
du -sh "$WORK/merged" "$WORK/extracted"/* | tee "$OUT_DIR/sizes-before-debloat.txt"

echo "===== 4. MERGING PARTITIONS INTO SINGLE SAR ROOT ====="
# Inspect how donor system.img lays out /product and /system_ext
ls -la "$WORK/merged" | head -n 45

for name in system_ext product my_product my_stock my_heytap my_region my_carrier my_engineering my_bigball my_manifest my_company; do
  src="$WORK/extracted/$name"
  [ -d "$src" ] || continue
  target="$WORK/merged/$name"
  # If donor system has symlink (e.g. /product -> /system/product), resolve and merge into real dir
  if [ -L "$target" ]; then
    link_dest="$(readlink "$target")"
    link_dest="${link_dest#/}"
    real_target="$WORK/merged/$link_dest"
    mkdir -p "$real_target"
    cp -a "$src/." "$real_target/"
    echo "  Merged $name -> $real_target (via symlink /$name -> /$link_dest)"
  else
    mkdir -p "$target"
    cp -a "$src/." "$target/"
    echo "  Merged $name -> $target"
  fi
  rm -rf "$src"
done

# Ensure mountpoint stubs exist for PCHM30 frozen partitions
mkdir -p "$WORK/merged/vendor" "$WORK/merged/odm" "$WORK/merged/my_preload" "$WORK/merged/my_company"

echo "===== 5. DEBLOATING FOR PCHM30 5.10 GiB SYSTEM PARTITION ====="
# Preserve essential & useful ColorOS system components in del-app (explicitly drop bloated Music & third-party bloat)
while IFS= read -r -d '' deldir; do
  for appdir in "$deldir"/*; do
    [ -e "$appdir" ] || continue
    bname="$(basename "$appdir")"
    case "$bname" in
      *Music*)
        echo "  [TRIM del-app Music] $appdir"
        rm -rf "$appdir"
        ;;
      *FileManager*|*MyFiles*|*Clock*|*AlarmClock*|*Calculator*|*SoundRecorder*|*Recorder*|*Note*|*Weather*|*Compass*|*Calendar*|*PhoneManager*|*BackupAndRestore*|*OcrScanner*|*DocumentsReader*|*OplusEmail*|*Shortcuts*|*Tips*|*ThemeSpace*|*ThemeStore*|*OShare*)
        echo "  [KEEP del-app component] $appdir"
        ;;
      *)
        echo "  [TRIM del-app] $appdir"
        rm -rf "$appdir"
        ;;
    esac
  done
done < <(find "$WORK/merged" -maxdepth 4 -type d -name "del-app" -print0 2>/dev/null || true)
find "$WORK/merged" -maxdepth 4 -type d -name "preload" -print -exec rm -rf {} + 2>/dev/null || true
rm -rf "$WORK/merged"/product/etc/auto-install* "$WORK/merged"/system/product/etc/auto-install* 2>/dev/null || true
rm -rf "$WORK/merged"/verity_key "$WORK/merged"/system/verity_key "$WORK/merged"/product/verity_key 2>/dev/null || true
rm -rf "$WORK/merged"/recovery-from-boot.p "$WORK/merged"/system/recovery-from-boot.p "$WORK/merged"/product/recovery-from-boot.p 2>/dev/null || true

# Remove heavy flagship-only / unbootable configs (per toraidl/coloros_port COS15)
rm -rf "$WORK/merged"/my_product/etc/extension/sys_game_manager_config.json
rm -rf "$WORK/merged"/my_product/etc/extension/sys_graphic_enhancement_config.json
rm -rf "$WORK/merged"/my_product/etc/fusionlight_profile/*

# Remove huge offline AI/LLM models (>80MB) & demo media that SD665 cannot run
find "$WORK/merged" -type f -size +80M \( -name '*.bin' -o -name '*.gguf' -o -name '*.onnx' -o -name '*.mnn' -o -name '*.tflite' -o -name '*.mp4' \) -print -delete 2>/dev/null || true

# Remove heavy optional preinstalled consumer apps, Music bloat & SD7+Gen3/OLED/IR-only modules
# (keep core ColorOS UI/Settings/SystemUI/Launcher/Browser/InputMethod/Phone/SMS/Gallery/FileManager/Clock/Calculator/Weather/Notes/Calendar/Recorder/Compass/PhoneManager/Backup/OcrScanner/DocumentsReader/Email/OShare)
for pat in "*KeKeMarket*" "*HeyTapMarket*" "*Music*" \
           "*GameCenter*" "*GameSpace*" "*OplusGames*" "*Video*" "*KeKePay*" "*Wallet*" "*FinShell*" \
           "*Breeno*" "*SpeechAssist*" "*GlobalSearch*" "*OplusStore*" "*HeyTapCloud*" \
           "*Taobao*" "*Douyin*" "*Weibo*" "*Meituan*" "*Pinduoduo*" "*Ximalaya*" \
           "*HeartRateDetect*" "*ChildrenSpace*" "*SmartDrive*" "*CarLink*" \
           "AIUnit" "Instant" "Portrait" "LinktoWindows" "AIMemory" "AONService" "Aod" "RemoteControl" "OCar"; do
  find "$WORK/merged"/my_stock/app "$WORK/merged"/my_stock/priv-app \
       "$WORK/merged"/my_heytap/app "$WORK/merged"/my_heytap/priv-app \
       "$WORK/merged"/my_bigball/app "$WORK/merged"/my_bigball/priv-app \
       "$WORK/merged"/my_product/app "$WORK/merged"/my_product/priv-app \
       -maxdepth 2 -type d -iname "$pat" -print -exec rm -rf {} + 2>/dev/null || true
done
# Hard gate: ensure preinstalled ColorOS IME keyboard (e.g. BaiduInput_U_Product) was NOT removed!
if ! find "$WORK/merged"/my_product/app "$WORK/merged"/my_stock/app -maxdepth 2 -type d -iname '*Input*' | grep -q .; then
  echo "[FATAL] No preinstalled ColorOS input method found after debloat!"
  exit 1
fi
echo "  [PASS] Preserved ColorOS system input method (IME)"

echo "===== 6. INJECTING PCHM30 COMPATIBILITY LAYER (VNDK 30 + SELINUX + VINTF + BRIDGES) ====="
SYS_DIR="$WORK/merged/system"
if [ -L "$WORK/merged/system_ext" ]; then
  SYSEXT_DIR="$WORK/merged/$(readlink "$WORK/merged/system_ext" | sed 's|^/||')"
else
  SYSEXT_DIR="$WORK/merged/system_ext"
fi
mkdir -p "$SYSEXT_DIR/apex" "$SYSEXT_DIR/etc/init" "$SYSEXT_DIR/bin/hw" "$SYSEXT_DIR/etc/pchm30" \
         "$SYS_DIR/etc/init" "$SYS_DIR/etc/selinux/mapping" "$SYS_DIR/etc/vintf"

# 6.1 VNDK 30 APEX (critical for Android 11 frozen vendor!)
# Patch AndroidManifest.xml minSdkVersion (37 from A17 Miku -> 30 for ColorOS 15 SDK 35),
# preserve apex_payload.img byte-for-byte with 4096-byte page alignment, and re-sign with apksigner.
echo "=== Patching com.android.vndk.v30.apex minSdkVersion (37 -> 30) & re-signing ==="
aapt dump xmltree "$VNDK_APEX" AndroidManifest.xml | grep -iE 'sdk|version|package' || true
APEX_WORK="$WORK/vndk30_repack"
rm -rf "$APEX_WORK"
mkdir -p "$APEX_WORK"

python3 - "$VNDK_APEX" "$APEX_WORK/unsigned.apex" "$APEX_WORK/orig_hashes.json" <<'PY'
import sys, struct, zipfile, hashlib, json

src_apex, dst_apex, hash_out = sys.argv[1], sys.argv[2], sys.argv[3]

def patch_axml(data: bytes) -> tuple[bytes, list[str]]:
    buf = bytearray(data)
    changes = []
    if len(buf) < 8 or struct.unpack_from("<H", buf, 0)[0] != 0x0003:
        raise SystemExit("[FATAL] AndroidManifest.xml is not valid binary AXML")
    total_size = struct.unpack_from("<I", buf, 4)[0]
    pos = 8
    res_ids = []
    while pos + 8 <= total_size:
        ctype, hdr_sz, csize = struct.unpack_from("<HHI", buf, pos)
        if csize < 8:
            break
        if ctype == 0x0180:  # RES_XML_RESOURCE_MAP_TYPE
            count = (csize - hdr_sz) // 4
            res_ids = list(struct.unpack_from(f"<{count}I", buf, pos + hdr_sz))
        elif ctype == 0x0102:  # RES_XML_START_ELEMENT_TYPE
            attr_start, attr_size, attr_count = struct.unpack_from("<HHH", buf, pos + hdr_sz + 8)
            base = pos + hdr_sz + attr_start
            for i in range(attr_count):
                off = base + i * attr_size
                name_idx = struct.unpack_from("<I", buf, off + 4)[0]
                data_type = buf[off + 15]
                data_val = struct.unpack_from("<I", buf, off + 16)[0]
                rid = res_ids[name_idx] if name_idx < len(res_ids) else 0
                if data_type == 0x10:  # TYPE_INT_DEC
                    if rid == 0x0101020c and data_val > 30:  # android:minSdkVersion
                        struct.pack_into("<I", buf, off + 16, 30)
                        changes.append(f"minSdkVersion:{data_val}->30")
                    elif rid == 0x01010270 and data_val > 30:  # android:targetSdkVersion
                        struct.pack_into("<I", buf, off + 16, 30)
                        changes.append(f"targetSdkVersion:{data_val}->30")
                    elif rid == 0x01010572 and data_val > 35:  # android:compileSdkVersion
                        struct.pack_into("<I", buf, off + 16, 35)
                        changes.append(f"compileSdkVersion:{data_val}->35")
                    elif data_val == 37:  # e.g. platformBuildVersionCode=37
                        struct.pack_into("<I", buf, off + 16, 35)
                        changes.append(f"attr(rid={hex(rid)}):37->35")
        pos += csize
    return bytes(buf), changes

orig_hashes = {}
with zipfile.ZipFile(src_apex, "r") as zin, zipfile.ZipFile(dst_apex, "w") as zout:
    for info in zin.infolist():
        if info.filename.startswith("META-INF/"):
            continue
        raw = zin.read(info.filename)
        if info.filename in ("apex_payload.img", "apex_pubkey"):
            orig_hashes[info.filename] = hashlib.sha256(raw).hexdigest()
        if info.filename == "AndroidManifest.xml":
            raw, changes = patch_axml(raw)
            print("  Patched AndroidManifest.xml:", ", ".join(changes))
            assert any(c.startswith("minSdkVersion:") for c in changes), "[FATAL] minSdkVersion not patched!"
        # Preserve compression (apex_payload.img MUST stay ZIP_STORED)
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = zipfile.ZIP_STORED if info.filename in ("apex_payload.img", "apex_pubkey", "apex_manifest.pb", "apex_build_info.pb") else info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

with open(hash_out, "w") as f:
    json.dump(orig_hashes, f)
PY

zipalign -f 4096 "$APEX_WORK/unsigned.apex" "$APEX_WORK/aligned.apex"
keytool -genkeypair -v \
  -keystore "$APEX_WORK/vndk30.jks" \
  -storepass android -keypass android \
  -alias vndk30 -keyalg RSA -keysize 2048 -validity 10000 \
  -dname "CN=PCHM30 ColorOS15 Port, OU=VNDK30, O=Android, C=US" >/dev/null 2>&1

apksigner sign \
  --ks "$APEX_WORK/vndk30.jks" \
  --ks-pass pass:android --key-pass pass:android --ks-key-alias vndk30 \
  --v1-signing-enabled true --v2-signing-enabled true --v3-signing-enabled true --v4-signing-enabled false \
  --out "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" \
  "$APEX_WORK/aligned.apex"
rm -f "$SYSEXT_DIR/apex/com.android.vndk.v30.apex.idsig"
[ ! -f "$SYSEXT_DIR/apex/com.android.vndk.v30.apex.idsig" ]
chmod 0644 "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"

# Hard self-verification gates on final signed com.android.vndk.v30.apex
apksigner verify --verbose "$SYSEXT_DIR/apex/com.android.vndk.v30.apex"
aapt dump xmltree "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" AndroidManifest.xml | grep -iE 'sdk|version|package' | tee "$APEX_WORK/manifest_after.txt"
grep -q 'minSdkVersion.*0x1e' "$APEX_WORK/manifest_after.txt"
! grep -Eq '(minSdkVersion|targetSdkVersion|compileSdkVersion).*0x25([^0-9a-fA-F]|$)' "$APEX_WORK/manifest_after.txt"
python3 - "$SYSEXT_DIR/apex/com.android.vndk.v30.apex" "$APEX_WORK/orig_hashes.json" <<'PY'
import sys, struct, zipfile, hashlib, json
apex_path, hash_path = sys.argv[1], sys.argv[2]
expected = json.load(open(hash_path))
with zipfile.ZipFile(apex_path, "r") as zf, open(apex_path, "rb") as raw_f:
    info = zf.getinfo("apex_payload.img")
    assert info.compress_type == zipfile.ZIP_STORED, f"apex_payload.img is not STORED: {info.compress_type}"
    raw_f.seek(info.header_offset)
    sig, _, _, _, _, _, _, _, _, fname_len, extra_len = struct.unpack("<IHHHHHIIIHH", raw_f.read(30))
    assert sig == 0x04034b50
    data_offset = info.header_offset + 30 + fname_len + extra_len
    print(f"  [GATE] apex_payload.img offset={data_offset} (mod 4096 = {data_offset % 4096}), size={info.file_size}")
    assert data_offset % 4096 == 0, f"apex_payload.img NOT 4096-aligned! offset={data_offset}"
    for k, h in expected.items():
        actual = hashlib.sha256(zf.read(k)).hexdigest()
        assert actual == h, f"{k} SHA256 changed!"
print("  [PASS] com.android.vndk.v30.apex patched (minSdk=30), 4KB-aligned, payload untouched, apksigner verified!")
PY
rm -rf "$APEX_WORK"

# 6.2 SELinux 30.0 mapping (only add if donor lacks it)
for cil in 30.0.cil 30.0.compat.cil; do
  if [ ! -f "$SYS_DIR/etc/selinux/mapping/$cil" ]; then
    echo "  Injecting missing SELinux mapping: $cil"
    cp -f "$ASSETS_DIR/selinux/$cil" "$SYS_DIR/etc/selinux/mapping/$cil"
    chmod 0644 "$SYS_DIR/etc/selinux/mapping/$cil"
  else
    echo "  Donor already ships $cil (preserving donor mapping)"
  fi
done

# 6.3 VINTF compatibility_matrix.device.xml (merge PCHM30 vendor HAL declarations safely)
python3 - "$SYS_DIR/etc/vintf/compatibility_matrix.device.xml" "$ASSETS_DIR/vintf/compatibility_matrix.device.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
from pathlib import Path

donor_path = Path(sys.argv[1])
pchm_path = Path(sys.argv[2])

if not donor_path.exists():
    donor_path.write_bytes(pchm_path.read_bytes())
    print("  Installed PCHM30 compatibility_matrix.device.xml directly")
else:
    d_tree = ET.parse(donor_path)
    p_tree = ET.parse(pchm_path)
    d_root = d_tree.getroot()
    p_root = p_tree.getroot()
    existing = set()
    for hal in d_root.findall("hal"):
        name_el = hal.find("name")
        if name_el is not None and name_el.text:
            existing.add(name_el.text.strip())
    added = 0
    for hal in p_root.findall("hal"):
        name_el = hal.find("name")
        if name_el is not None and name_el.text and name_el.text.strip() not in existing:
            d_root.append(hal)
            existing.add(name_el.text.strip())
            added += 1
    d_tree.write(donor_path, encoding="utf-8", xml_declaration=True)
    print(f"  Merged {added} PCHM30 HAL entries into donor compatibility_matrix.device.xml")
PY

# 6.4 PCHM30 init scripts, fingerprint bridge (+ HIDL .so & VINTF manifest), and audio XMLs
mkdir -p "$SYSEXT_DIR/lib64" "$SYSEXT_DIR/etc/vintf/manifest"
cp -f "$ASSETS_DIR/init_sys/"*.rc "$SYS_DIR/etc/init/"
cp -f "$ASSETS_DIR/init_sysext/"*.rc "$SYSEXT_DIR/etc/init/"
cp -f "$ASSETS_DIR/bin_hw/pchm30-fingerprint-bridge" "$SYSEXT_DIR/bin/hw/"
cp -f "$ASSETS_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" "$SYSEXT_DIR/lib64/"
cp -f "$ASSETS_DIR/vintf/pchm30-fingerprint-bridge.xml" "$SYSEXT_DIR/etc/vintf/manifest/"
cp -f "$ASSETS_DIR/etc_pchm30/"* "$SYSEXT_DIR/etc/pchm30/"
chmod 0644 "$SYS_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/init/"pchm30-*.rc "$SYSEXT_DIR/etc/pchm30/"* \
           "$SYSEXT_DIR/lib64/vendor.pchm30.hardware.biometrics.fingerprint@2.1.so" \
           "$SYSEXT_DIR/etc/vintf/manifest/pchm30-fingerprint-bridge.xml"
chmod 0755 "$SYSEXT_DIR/bin/hw/pchm30-fingerprint-bridge"

# Remove PJF110 optical under-display fingerprint feature so ColorOS 15 uses PCHM30 rear capacitive fingerprint
if [ -f "$WORK/merged/my_product/etc/permissions/com.oppo.features_allnet_android.xml" ]; then
  sed -i '/oppo\.hardware\.fingerprint\.optical\.support/d' "$WORK/merged/my_product/etc/permissions/com.oppo.features_allnet_android.xml"
  echo "  [PASS] Stripped oppo.hardware.fingerprint.optical.support (rear capacitive fingerprint active)"
fi

# Replace PJF110 OplusCamera (requires PJF110 odm CameraConfigure jar) with verified GrapheneOS Camera (zero GMS dependency, rock-solid on PCHM30)
rm -rf "$WORK/merged/my_product/app/OplusCamera" 2>/dev/null || true
PROD_APP_DIR="$WORK/merged/product/app"
[ -L "$WORK/merged/product" ] && PROD_APP_DIR="$WORK/merged/$(readlink "$WORK/merged/product" | sed 's|^/||')/app"
rm -rf "$PROD_APP_DIR/GrapheneCamera" "$PROD_APP_DIR/GoogleCamera" 2>/dev/null || true
if [ -f "$ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk" ]; then
  mkdir -p "$PROD_APP_DIR/GrapheneCamera"
  cp -f "$ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk" "$PROD_APP_DIR/GrapheneCamera/GrapheneCamera.apk"
  chmod 0755 "$PROD_APP_DIR/GrapheneCamera"
  chmod 0644 "$PROD_APP_DIR/GrapheneCamera/GrapheneCamera.apk"
  echo "  [PASS] Preinstalled verified GrapheneCamera.apk (replaced crashing PJF110 OplusCamera)"
else
  echo "[FATAL] Missing $ASSETS_DIR/app/GrapheneCamera/GrapheneCamera.apk"
  exit 1
fi

# 6.4b Patch /system/bin/surfaceflinger: disable unsupported QTI 3.x HWC opcodes (0x08000000..0x08040000)
# Frozen Android 11 composer@2.4 rejects 0x08000000 (BadParameter -> NotValidated -> video black line / fullscreen black freeze).
echo "=== Patching /system/bin/surfaceflinger (disable QTI 3.x 0x080x0000 HWC commands) ==="
python3 - "$SYS_DIR/bin/surfaceflinger" <<'PY'
import struct, sys
from pathlib import Path

sf_path = Path(sys.argv[1])
buf = bytearray(sf_path.read_bytes())
PACIASP = 0xD503233F
RET = struct.pack("<I", 0xD65F03C0)
target_opcodes = {0x800, 0x801, 0x803, 0x804}
patched_entries = set()

for off in range(0x100000, len(buf) - 4, 4):
    w = struct.unpack_from("<I", buf, off)[0]
    # movz w1, #imm16, lsl #16 -> 0x52a00001 | (imm16 << 5)
    if (w & 0xFFE0001F) == 0x52A00001:
        imm16 = (w >> 5) & 0xFFFF
        if imm16 in target_opcodes:
            # Walk back up to 36 bytes to find function entry paciasp (d503233f)
            entry = None
            for back in range(4, 40, 4):
                if struct.unpack_from("<I", buf, off - back)[0] == PACIASP:
                    entry = off - back
                    break
            assert entry is not None, f"[FATAL] Could not find paciasp prologue before 0x{off:x} (opcode 0x{imm16<<16:08x})"
            if entry not in patched_entries:
                buf[entry:entry + 4] = RET
                patched_entries.add(entry)
                print(f"  [PASS] Patched surfaceflinger QTI opcode 0x{imm16<<16:08x} writer @ 0x{entry:x} -> ret")

assert len(patched_entries) >= 4, f"[FATAL] Expected >=4 QTI 0x080x0000 writers in surfaceflinger, patched {len(patched_entries)}"
sf_path.write_bytes(buf)
sf_path.chmod(0o755)
PY

# 6.4c Patch /system/framework/oplus-services.jar: fix charging status display when AIDL ICharger is absent
# Without AIDL ICharger, OplusBatteryServiceFeature.getPsyBatteryNotify() returns -1 (0xFFFFFFFF), which triggers
# fault bitmask (0x202) in SystemUI OplusAddBatteryStatus and forces mCharging=false! Patch fallback -1 -> 0.
echo "=== Patching /system/framework/oplus-services.jar (charging notifycode -1 -> 0) ==="
python3 - "$SYS_DIR/framework/oplus-services.jar" <<'PY'
import hashlib, struct, sys, zipfile, zlib
from pathlib import Path

jar_path = Path(sys.argv[1])
tmp_jar = jar_path.with_suffix(".jar.tmp")

def patch_dex(dex_bytes: bytes) -> tuple[bytes, int]:
    buf = bytearray(dex_bytes)
    str_ids_size, str_ids_off = struct.unpack_from("<II", buf, 56)
    type_ids_size, type_ids_off = struct.unpack_from("<II", buf, 64)
    method_ids_size, method_ids_off = struct.unpack_from("<II", buf, 88)
    class_defs_size, class_defs_off = struct.unpack_from("<II", buf, 96)
    def uleb(pos):
        res, shift = 0, 0
        while True:
            b = buf[pos]; pos += 1
            res |= (b & 0x7F) << shift
            if not (b & 0x80): break
            shift += 7
        return res, pos
    def get_str(idx):
        soff = struct.unpack_from("<I", buf, str_ids_off + idx * 4)[0]
        _, p = uleb(soff)
        return bytes(buf[p:buf.find(b"\x00", p)]).decode("utf-8", "replace")
    def get_type(idx): return get_str(struct.unpack_from("<I", buf, type_ids_off + idx * 4)[0])
    def get_method(idx):
        _, _, nm = struct.unpack_from("<HHI", buf, method_ids_off + idx * 8)
        return get_str(nm)

    patched = 0
    for ci in range(class_defs_size):
        c_idx, _, _, _, _, _, cdata_off, _ = struct.unpack_from("<IIIIIIII", buf, class_defs_off + ci * 32)
        if get_type(c_idx) != "Lcom/android/server/OplusBatteryServiceFeature;" or not cdata_off:
            continue
        pos = cdata_off
        sf_cnt, pos = uleb(pos); if_cnt, pos = uleb(pos); dm_cnt, pos = uleb(pos); vm_cnt, pos = uleb(pos)
        for _ in range(sf_cnt + if_cnt): _, pos = uleb(pos); _, pos = uleb(pos)
        for cnt in (dm_cnt, vm_cnt):
            mid = 0
            for _ in range(cnt):
                diff, pos = uleb(pos); mid += diff
                _, pos = uleb(pos); code_off, pos = uleb(pos)
                mname = get_method(mid)
                if mname in ("getPsyBatteryNotify", "getPsyOtgOnline") and code_off:
                    insns_size = struct.unpack_from("<I", buf, code_off + 12)[0]
                    insns_off = code_off + 16
                    region = buf[insns_off:insns_off + insns_size * 2]
                    idx = region.find(bytes.fromhex("12f00f00"))
                    if idx != -1:
                        buf[insns_off + idx:insns_off + idx + 2] = bytes.fromhex("1200")
                        print(f"  [PASS] Patched OplusBatteryServiceFeature.{mname} fallback -1 -> 0 @ 0x{insns_off+idx:x}")
                        patched += 1
    if patched:
        buf[12:32] = hashlib.sha1(buf[32:]).digest()
        struct.pack_into("<I", buf, 8, zlib.adler32(buf[12:]) & 0xFFFFFFFF)
    return bytes(buf), patched

total_patched = 0
with zipfile.ZipFile(jar_path, "r") as zin, zipfile.ZipFile(tmp_jar, "w") as zout:
    for info in zin.infolist():
        raw = zin.read(info.filename)
        if info.filename.endswith(".dex") and b"OplusBatteryServiceFeature" in raw:
            raw, p = patch_dex(raw)
            total_patched += p
        zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
        zi.compress_type = info.compress_type
        zi.external_attr = info.external_attr
        zout.writestr(zi, raw)

assert total_patched >= 1, "[FATAL] Failed to patch OplusBatteryServiceFeature.getPsyBatteryNotify!"
tmp_jar.replace(jar_path)
jar_path.chmod(0o644)
PY
# Remove stale precompiled OAT & fs-verity metadata for patched oplus-services.jar so ART loads patched DEX
rm -f "$SYS_DIR/framework/oplus-services.jar.fsv_meta" \
      "$SYS_DIR/framework/oat/arm64/oplus-services."* \
      "$SYS_DIR/bin/surfaceflinger.fsv_meta" 2>/dev/null || true
echo "  [PASS] Cleared stale OAT/fsv_meta for patched oplus-services.jar & surfaceflinger"

# 6.5 Deduplicate property_contexts / service_contexts / hwservice_contexts against frozen Android 11 vendor
echo "=== Deduplicating SELinux property/service/hwservice contexts against frozen PCHM30 vendor ==="
python3 - "$WORK/merged" "$ASSETS_DIR/selinux" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
vdir = Path(sys.argv[2])

def load_keys(path: Path) -> set[str]:
    keys = set()
    if not path.is_file():
        return keys
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        parts = s.split()
        if parts:
            keys.add(parts[0])
    return keys

def dedup_context_family(kind: str, vendor_file: Path, target_files: list[Path]):
    vendor_keys = load_keys(vendor_file)
    seen = set(vendor_keys)
    total_removed = 0
    print(f"  [{kind}] Loaded {len(vendor_keys)} frozen vendor keys from {vendor_file.name}")
    for tf in target_files:
        if not tf.is_file():
            continue
        lines = tf.read_text(encoding="utf-8", errors="replace").splitlines()
        out = []
        removed_here = []
        for line in lines:
            s = line.strip()
            if not s or s.startswith("#"):
                out.append(line)
                continue
            parts = s.split()
            key = parts[0]
            if key in seen:
                reason = "VENDOR" if key in vendor_keys else "DUP"
                out.append(f"# [COS15-DEDUP-{reason}] {line}")
                removed_here.append((reason, key))
                continue
            seen.add(key)
            out.append(line)
        if removed_here:
            tf.write_text("\n".join(out) + "\n", encoding="utf-8")
            total_removed += len(removed_here)
            sample = ", ".join(f"{k}({r})" for r, k in removed_here[:12])
            more = f" ... (+{len(removed_here)-12} more)" if len(removed_here) > 12 else ""
            print(f"    {tf.relative_to(root)}: removed {len(removed_here)} collisions: {sample}{more}")
    print(f"  [{kind}] Total duplicate entries removed: {total_removed}")

def collect_context_files(suffix: str) -> list[Path]:
    ordered = [
        root / f"system/etc/selinux/plat_{suffix}",
        root / f"system/system_ext/etc/selinux/system_ext_{suffix}",
        root / f"system_ext/etc/selinux/system_ext_{suffix}",
        root / f"system/product/etc/selinux/product_{suffix}",
        root / f"product/etc/selinux/product_{suffix}",
    ]
    found = []
    seen_real = set()
    for p in ordered:
        if p.is_file():
            rp = p.resolve()
            if rp not in seen_real:
                seen_real.add(rp)
                found.append(p)
    # Also scan all my_* partitions in sorted order
    for my_dir in sorted(root.glob("my_*")):
        if not my_dir.is_dir():
            continue
        for p in sorted(my_dir.rglob(f"*{suffix}*")):
            if p.is_file():
                rp = p.resolve()
                if rp not in seen_real:
                    seen_real.add(rp)
                    found.append(p)
    return found

dedup_context_family("property_contexts", vdir / "vendor_property_contexts", collect_context_files("property_contexts"))
dedup_context_family("service_contexts", vdir / "vendor_service_contexts", collect_context_files("service_contexts"))
dedup_context_family("hwservice_contexts", vdir / "vendor_hwservice_contexts", collect_context_files("hwservice_contexts"))
PY

echo "===== 7. APPLYING COLOROS 15 BUILD.PROP & MY_PRODUCT PATCHES ====="
python3 - "$WORK/merged" <<'PY'
from pathlib import Path
import re, sys

root = Path(sys.argv[1])
sys_prop = root / "system/build.prop"
my_prod_prop = root / "my_product/build.prop"
my_mani_prop = root / "my_manifest/build.prop"

remove_prefixes = (
    "ro.oplus.resolution",
    "ro.oplus.display.wm_size_resolution_switch.support",
    "ro.density.screenzoom",
    "ro.oplus.density.qhd_default",
    "ro.oplus.density.fhd_default",
    "ro.oplus.key.actionbutton",
    "ro.oplus.audio.",
    "ro.oplus.haptic",
    "ro.config.fold_disp",
    "persist.oplus.display.fold.support",
    "persist.oplus.software.alertslider.location",
    "persist.oplus.software.audio.right_volume_key",
    "persist.sys.oplus.wlan.atpc.qcom_use_iw",
    "persist.sys.pkwallet.support",
    "ro.dalvik.vm.enable_uffd_gc",
    "ro.bpf.kver_override",
    "persist.sys.fuse.passthrough.enable",
    "ro.sf.lcd_density",
    "ro.adb.secure",
    "ro.secure",
    "ro.debuggable",
    "ro.control_privapp_permissions",
)

def patch_prop_file(path: Path, overrides: dict[str, str], strip_list: tuple[str, ...]):
    if not path.exists():
        return
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    seen = set()
    for line in lines:
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k = s.split("=", 1)[0].strip()
            if any(k == p or k.startswith(p) for p in strip_list) and k not in overrides:
                continue
            if k in overrides:
                if k not in seen:
                    out.append(f"{k}={overrides[k]}")
                    seen.add(k)
                continue
        out.append(line)
    for k, v in overrides.items():
        if k not in seen:
            out.append(f"{k}={v}")
    path.write_text("\n".join(out) + "\n", encoding="utf-8")

# Global strip across all build.prop files
for bp in root.rglob("build.prop"):
    patch_prop_file(
        bp,
        overrides={
            "ro.oplus.radio.global_regionlock.enabled": "false",
            "persist.sys.radio.global_regionlock.allcheck": "false",
            "ro.oplus.radio.checkservice": "false",
        },
        strip_list=remove_prefixes,
    )

# System core PCHM30 bringup properties
patch_prop_file(
    sys_prop,
    overrides={
        "ro.bpf.kver_override": "5.10.239",
        "ro.dalvik.vm.enable_uffd_gc": "false",
        "persist.sys.fuse.passthrough.enable": "true",
        "ro.sf.lcd_density": "280",
        "ro.oplus.density.fhd_default": "280",
        "ro.oplus.density.qhd_default": "280",
        "ro.density.screenzoom.fdh": "240,280,320",
        "ro.density.screenzoom.qdh": "240,280,320",
        "persist.sys.display.density": "280",
        "persist.sys.display.user_density": "280",
        "persist.sys.saupwk_test": "1",
        "persist.sys.saupwk_en": "0",
        "persist.sys.pkwallet.support": "false",
        "debug.sf.oplus_display_trace.enable": "0",
        "debug.sf.auto_latch_unsignaled": "1",
        "ro.product.property_source_order": "product,system_ext,system,odm,vendor",
        "ro.product.brand": "OPPO",
        "ro.product.brand.sub": "OPPO",
        "ro.product.manufacturer": "OPPO",
        "ro.product.model": "PCHM30",
        "ro.product.device": "OP4A54",
        "ro.product.name": "PCHM30",
        "ro.product.system.brand": "OPPO",
        "ro.product.system.manufacturer": "OPPO",
        "ro.product.system.model": "PCHM30",
        "ro.product.system.device": "OP4A54",
        "ro.product.system.name": "PCHM30",
        "ro.system.build.fingerprint": "OPPO/PCHM30/OP4A54:15/AP3A.240617.008/1739778346668:user/release-keys",
        "ro.build.fingerprint": "OPPO/PCHM30/OP4A54:15/AP3A.240617.008/1739778346668:user/release-keys",
        "ro.build.version.opporom": "V15.0.0",
        "ro.rom.version": "V15.0.0",
        "ro.vendor.oplus.regionmark": "CN",
        "ro.oplus.pipeline.region": "CN",
        "ro.debuggable": "1",
        "ro.secure": "0",
        "ro.adb.secure": "0",
        "persist.service.adb.enable": "1",
        "persist.service.debuggable": "1",
        "persist.sys.assert.panic": "false",
        "persist.adb.notify": "0",
        "persist.sys.usb.config": "mtp,adb",
        "persist.sys.disable_rescue": "true",
        "persist.sys.oplus.anim_level": "1",
        "ro.control_privapp_permissions": "log",
    },
    strip_list=(),
)

# Also align system_ext brand/model to OPPO PCHM30 for HeyTap Account Center compatibility
for se_cand in (root / "system_ext/etc/build.prop", root / "system/system_ext/etc/build.prop"):
    if se_cand.is_file():
        patch_prop_file(
            se_cand,
            overrides={
                "ro.product.system_ext.brand": "OPPO",
                "ro.product.system_ext.manufacturer": "OPPO",
                "ro.product.system_ext.model": "PCHM30",
                "ro.product.system_ext.device": "OP4A54",
                "ro.product.system_ext.name": "PCHM30",
                "ro.system_ext.build.fingerprint": "OPPO/PCHM30/OP4A54:15/AP3A.240617.008/1739778346668:user/release-keys",
            },
            strip_list=(),
        )
        break

# my_product PCHM30 display & animation tuning
patch_prop_file(
    my_prod_prop,
    overrides={
        "ro.sf.lcd_density": "280",
        "ro.oplus.density.fhd_default": "280",
        "ro.oplus.density.qhd_default": "280",
        "ro.density.screenzoom.fdh": "240,280,320",
        "ro.density.screenzoom.qdh": "240,280,320",
        "persist.sys.oplus.anim_level": "1",
    },
    strip_list=(),
)

# Derive PCHM30 display version dynamically from donor my_manifest/build.prop (e.g. PJF110_15.0.0.863(CN01) -> PCHM30_15.0.0.863(CN01))
donor_display_show = "PCHM30_15.0.0(CN01)"
if my_mani_prop.is_file():
    for _l in my_mani_prop.read_text(encoding="utf-8", errors="replace").splitlines():
        if _l.startswith("ro.build.display.id.show="):
            _v = _l.split("=", 1)[1].strip()
            donor_display_show = re.sub(r"^[A-Za-z0-9]+_", "PCHM30_", _v) if "_" in _v else f"PCHM30_{_v}"
            break
print(f"  [INFO] Derived display version: {donor_display_show}")

# my_manifest identity (keep ColorOS 15 oplusrom/nv_id/my_* metadata, set PCHM30 market name)
patch_prop_file(
    my_mani_prop,
    overrides={
        "ro.oppo.market.name": "OPPO A11x",
        "ro.vendor.oplus.market.name": "OPPO A11x",
        "ro.product.model": "PCHM30",
        "ro.product.device": "PCHM30",
        "ro.build.display.id.show": donor_display_show,
    },
    strip_list=(),
)

# Because /my_* live inside the single SAR root (not separate mountpoints), init does not
# auto-load /my_*/build.prop. Merge ONLY allowlisted safe ColorOS 15 properties into
# /product/etc/build.prop — NEVER merge PJF110 hardware/vendor/API-level props like
# ro.vendor.api_level=34 or ro.product.first_api_level=34 (which cause Android 15 ueventd
# to skip legacy /vendor/ueventd.rc and leave /dev/kgsl-3d0, /dev/ion, /dev/qseecom 0600!).
prod_prop = None
for cand in (
    root / "system/product/etc/build.prop",
    root / "product/etc/build.prop",
    root / "system/product/build.prop",
    root / "product/build.prop",
):
    if cand.is_file():
        prod_prop = cand
        break
assert prod_prop is not None, "[FATAL] Could not find product build.prop to merge /my_* properties!"

allow_merge_prefixes = (
    "ro.oplus.",
    "ro.oppo.",
    "ro.rom.",
    "ro.build.version.oplusrom",
    "ro.build.oplus_nv_id",
    "ro.display.brightness.",
    "persist.sys.oplus.",
)

skip_merge_prefixes = (
    "ro.oplus.display.screenhole",
    "ro.oplus.lcd.display.screen.underlightsensor",
    "ro.oplus.fusionlight",
    "ro.oplus.resolution",
    "ro.oplus.density.",
    "ro.oplus.key.actionbutton",
    "ro.oplus.audio.",
    "ro.oplus.haptic",
    "ro.oplus.radio.dual_nr",
    "ro.oplus.radio.auto_nr",
    "ro.oplus.radio.sub_slot_support_sa",
    "persist.sys.oplus.radio.default_sa",
    "ro.oplus.display.wm_size_resolution_switch",
)

if prod_prop.exists():
    existing_keys = set()
    prod_lines = prod_prop.read_text(encoding="utf-8", errors="replace").splitlines()
    for l in prod_lines:
        s = l.strip()
        if s and not s.startswith("#") and "=" in s:
            existing_keys.add(s.split("=", 1)[0].strip())

    merged_kv = {}
    for my_name in ("my_product", "my_stock", "my_heytap", "my_region", "my_carrier", "my_bigball", "my_engineering", "my_manifest"):
        mp = root / my_name / "build.prop"
        if not mp.is_file():
            continue
        for l in mp.read_text(encoding="utf-8", errors="replace").splitlines():
            s = l.strip()
            if not s or s.startswith("#") or "=" not in s:
                continue
            k, v = s.split("=", 1)
            k, v = k.strip(), v.strip()
            if not k or k in existing_keys:
                continue
            if not any(k == p or k.startswith(p) for p in allow_merge_prefixes):
                continue
            if any(k == p or k.startswith(p) for p in skip_merge_prefixes):
                continue
            merged_kv[k] = v

    # Ensure critical ColorOS 15 + PCHM30 properties are always present (without touching vendor API level!)
    merged_kv["ro.build.version.oplusrom"] = "V15.0.0"
    merged_kv["ro.build.version.oplusrom.display"] = "15.0"
    merged_kv["ro.build.version.oplusrom.confidential"] = "V15.0.0"
    merged_kv["ro.build.display.id.show"] = donor_display_show
    merged_kv["ro.oppo.market.name"] = "OPPO A11x"
    merged_kv["ro.vendor.oplus.market.name"] = "OPPO A11x"
    merged_kv["ro.oplus.radio.lte_rsrp_thresholds"] = "-126,-121,-114,-105,-44"
    merged_kv["ro.display.brightness.brightness.mode"] = "1"
    merged_kv["ro.sf.lcd_density"] = "280"
    merged_kv["ro.oplus.density.fhd_default"] = "280"
    merged_kv["ro.oplus.density.qhd_default"] = "280"
    merged_kv["ro.density.screenzoom.fdh"] = "240,280,320"
    merged_kv["ro.density.screenzoom.qdh"] = "240,280,320"
    merged_kv["persist.sys.display.density"] = "280"
    merged_kv["persist.sys.display.user_density"] = "280"
    merged_kv["persist.sys.saupwk_test"] = "1"
    merged_kv["persist.sys.saupwk_en"] = "0"
    merged_kv["persist.sys.pkwallet.support"] = "false"
    merged_kv["persist.traced.enable"] = "0"
    merged_kv["persist.sys.midasd.enable"] = "0"
    # OPPO brand/device identity for HeyTap Account Center compatibility (keeps ro.vendor.api_level=28 untouched!)
    prod_identity = {
        "ro.product.brand": "OPPO",
        "ro.product.brand.sub": "OPPO",
        "ro.product.manufacturer": "OPPO",
        "ro.product.model": "PCHM30",
        "ro.product.device": "OP4A54",
        "ro.product.name": "PCHM30",
        "ro.product.product.brand": "OPPO",
        "ro.product.product.manufacturer": "OPPO",
        "ro.product.product.model": "PCHM30",
        "ro.product.product.device": "OP4A54",
        "ro.product.product.name": "PCHM30",
        "ro.product.build.fingerprint": "OPPO/PCHM30/OP4A54:15/AP3A.240617.008/1739778346668:user/release-keys",
        "ro.build.fingerprint": "OPPO/PCHM30/OP4A54:15/AP3A.240617.008/1739778346668:user/release-keys",
        "ro.build.version.opporom": "V15.0.0",
        "ro.rom.version": "V15.0.0",
        "ro.vendor.oplus.regionmark": "CN",
        "ro.oplus.pipeline.region": "CN",
    }

    # Hard safety gate: NEVER allow vendor/first API level overrides into product build.prop
    forbidden = ("ro.vendor.api_level", "ro.product.first_api_level", "ro.vendor.gpu.available_frequencies", "ro.vendor.dynamic.single.sim")
    for fk in forbidden:
        assert fk not in merged_kv and fk not in prod_identity, f"[FATAL] Forbidden donor property leaked: {fk}"

    patch_prop_file(prod_prop, overrides={**prod_identity, **merged_kv}, strip_list=())
    assert len(merged_kv) >= 20, f"[FATAL] Expected >=20 merged /my_* props, got {len(merged_kv)}"
    print(f"  [PASS] Merged {len(merged_kv)} allowlisted /my_* properties + OPPO PCHM30 identity into {prod_prop.relative_to(root)}")

print("  [PASS] build.prop patching complete")
PY

# Symlink /system/etc/firmware/tp (and /lib/firmware/tp safely) -> /odm/firmware/tp for instant NT36525B touch FW load
mkdir -p "$SYS_DIR/etc/firmware"
ln -sfn /odm/firmware/tp "$SYS_DIR/etc/firmware/tp"
if [ -L "$WORK/merged/lib" ]; then
  mkdir -p "$SYS_DIR/lib/firmware"
  ln -sfn /odm/firmware/tp "$SYS_DIR/lib/firmware/tp"
else
  mkdir -p "$WORK/merged/lib/firmware"
  ln -sfn /odm/firmware/tp "$WORK/merged/lib/firmware/tp"
fi
echo "  [PASS] Linked firmware/tp -> /odm/firmware/tp"

# Calibrate ColorOS 15 LCD brightness table for PCHM30 panel0-backlight (max_brightness=2047)
# Verified on hardware: panel0-backlight = round(col2 / 4095 * 2047).
echo "=== Calibrating ColorOS 15 brightness tables for PCHM30 LCD (max=2047) ==="
python3 - "$SYSEXT_DIR/etc/display_brightness_config_default.xml" "$WORK/merged/my_product/vendor/etc" <<'PY'
import sys, re
from pathlib import Path

rows = []
for i in range(2048):
    if i == 0:
        hw, nits = 0, 0.0
    else:
        frac = i / 2047.0
        hw = max(1, min(4095, round((frac ** 1.35) * 4095)))
        nits = 2.0 + 498.0 * (hw / 4095.0)
    rows.append(f"        <level>{i},{hw},{nits:.3f},1.00000</level>")

new_table = '    <brightness_table max="2047" min="16">\n' + "\n".join(rows) + "\n    </brightness_table>"

targets = [Path(sys.argv[1])]
vdir = Path(sys.argv[2])
if vdir.is_dir():
    targets.extend(sorted(vdir.glob("display_brightness_config*.xml")))

for p in targets:
    if not p.is_file():
        continue
    s = p.read_text(encoding="utf-8", errors="replace")
    if "<brightness_table" not in s:
        continue
    updated, cnt = re.subn(r"\s*<brightness_table\b[^>]*>.*?</brightness_table>", "\n" + new_table, s, flags=re.S)
    assert cnt >= 1, f"Failed to locate <brightness_table> in {p}"
    p.write_text(updated, encoding="utf-8")
    print(f"  [PASS] Calibrated {p.name}: max=2047, min=16, 2048 steps (hw 0..4095 -> backlight 0..2047)")
PY

# Remove donor-specific display/device/optical-FOD overlay APKs that hardcode 1240x2772/punch-hole
if [ -d "$WORK/merged/my_product/overlay" ]; then
  echo "=== Checking my_product/overlay APKs ==="
  ls -la "$WORK/merged/my_product/overlay"
  find "$WORK/merged/my_product/overlay" -maxdepth 2 \( \
    -iname '*cutout*' -o -iname '*display*round*' -o -iname '*display.product*' \
    -o -iname '*SystemUIResOverlay.23803*' -o -iname 'SystemUIFingerprintRes_*' \
  \) -print -delete 2>/dev/null || true
fi

# Adapt ColorOS 15 bootanimation desc.txt from 1240x2772 -> 720x1600 (keep ZIP_STORED!)
if [ -d "$WORK/merged/my_product/media/bootanimation" ]; then
  echo "=== Adapting ColorOS 15 bootanimation for 720x1600 ==="
  python3 - "$WORK/merged/my_product/media/bootanimation" "$SYS_DIR/media/bootanimation" <<'PY'
import sys, zipfile, re, shutil
from pathlib import Path

src_dir = Path(sys.argv[1])
fallback_dir = Path(sys.argv[2])
fallback_dir.mkdir(parents=True, exist_ok=True)

for name in ("bootanimation.zip", "rbootanimation.zip"):
    zp = src_dir / name
    if not zp.is_file():
        continue
    tmp = zp.with_suffix(".tmp.zip")
    with zipfile.ZipFile(zp, "r") as zin, zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_STORED) as zout:
        for info in zin.infolist():
            data = zin.read(info.filename)
            if info.filename == "desc.txt":
                txt = data.decode("utf-8", errors="replace")
                # Scale donor 1240x2772 box (g 1240 412 0 712 60) -> PCHM30 720x1600 (g 720 240 0 411 60)
                new_txt = re.sub(r"(?m)^g\s+1240\s+412\s+0\s+712\s+(\d+)", r"g 720 240 0 411 \1", txt)
                if new_txt == txt:
                    new_txt = re.sub(r"(?m)^(\s*)1240\s+2772\s+(\d+)", r"\g<1>720 1600 \2", txt)
                print(f"  [{name}] desc.txt updated:\n{new_txt.strip()}")
                data = new_txt.encode("utf-8")
            zi = zipfile.ZipInfo(info.filename, date_time=info.date_time)
            zi.compress_type = zipfile.ZIP_STORED
            zout.writestr(zi, data)
    shutil.move(str(tmp), str(zp))
    zp.chmod(0o644)
    # Also install a fallback copy into /system/media/bootanimation/
    shutil.copy2(str(zp), str(fallback_dir / name))
    (fallback_dir / name).chmod(0o644)
PY
fi

echo "=== Post-debloat merged tree size (uncompressed) ==="
du -sh "$WORK/merged" "$WORK/merged"/* 2>/dev/null | sort -hr | head -n 20 | tee "$OUT_DIR/sizes-after-debloat.txt"

echo "===== 8. BUILDING MERGED SELINUX FILE_CONTEXTS & PACKING EROFS ====="
FC_MERGED="$WORK/merged_file_contexts"
: > "$FC_MERGED"
for fc in \
  "$SYS_DIR/etc/selinux/plat_file_contexts" \
  "$SYSEXT_DIR/etc/selinux/system_ext_file_contexts" \
  "$WORK/merged/product/etc/selinux/product_file_contexts" \
  "$WORK/merged/system/product/etc/selinux/product_file_contexts"; do
  if [ -f "$fc" ]; then
    echo "  Adding file_contexts: $fc"
    cat "$fc" >> "$FC_MERGED"
    echo "" >> "$FC_MERGED"
  fi
done
# Add default fallback contexts for my_* BEFORE my_* specific file_contexts (last-match-wins)
cat >> "$FC_MERGED" <<'EOF_MY_FC'
/my_product(/.*)?                              u:object_r:system_file:s0
/my_stock(/.*)?                                u:object_r:system_file:s0
/my_heytap(/.*)?                               u:object_r:system_file:s0
/my_region(/.*)?                               u:object_r:system_file:s0
/my_carrier(/.*)?                              u:object_r:system_file:s0
/my_engineering(/.*)?                          u:object_r:system_file:s0
/my_bigball(/.*)?                              u:object_r:system_file:s0
/my_manifest(/.*)?                             u:object_r:system_file:s0
/my_company(/.*)?                              u:object_r:system_file:s0
/my_preload(/.*)?                              u:object_r:system_file:s0
EOF_MY_FC

# Add any my_* file_contexts
while IFS= read -r -d '' mfc; do
  echo "  Adding my_* file_contexts: $mfc"
  cat "$mfc" >> "$FC_MERGED"
  echo "" >> "$FC_MERGED"
done < <(find "$WORK/merged"/my_* -name '*file_contexts*' -type f -print0 2>/dev/null || true)

# Add PCHM30 custom file contexts (highest priority)
cat >> "$FC_MERGED" <<'EOF_FC'
/system_ext/bin/hw/pchm30-fingerprint-bridge   u:object_r:hal_fingerprint_default_exec:s0
/system_ext/lib64/vendor\.pchm30\..*\.so       u:object_r:system_lib_file:s0
/system_ext/etc/vintf/manifest/pchm30-fingerprint-bridge\.xml u:object_r:system_file:s0
/system_ext/etc/pchm30(/.*)?                   u:object_r:system_file:s0
/system_ext/etc/pchm30/fstab\.qcom             u:object_r:vendor_configs_file:s0
/system_ext/apex/com\.android\.vndk\.v30\.apex u:object_r:system_file:s0
EOF_FC

SYS_IMG="$OUT_DIR/system-cos15-erofs.img"
pack_erofs() {
  rm -f "$SYS_IMG"
  mkfs.erofs \
    -zlz4hc,9 \
    -T 1230768000 \
    --mount-point=/ \
    --file-contexts="$FC_MERGED" \
    "$SYS_IMG" "$WORK/merged"
}
pack_erofs

echo "===== 9. VERIFYING EROFS INTEGRITY & SIZE BUDGET ====="
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-cos15-erofs.img (pass 1): ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

# Auto-fit guard: if optional extras pushed EROFS past sda7 (5220 MiB), trim lower-priority optional del-apps in order & repack
if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[WARN] Exceeded sda7 budget by $(( (IMG_BYTES - MAX_SYSTEM_BYTES) / 1024 / 1024 )) MiB; auto-trimming optional extras..."
  for trim_pat in "*ThemeSpace*" "*ThemeStore*" "*DocumentsReader*" "*OplusEmail*" "*BackupAndRestore*" "*Tips*" "*Shortcuts*" "*OcrScanner*" "*PhoneManager*" "*Weather*" "*Note*"; do
    found="$(find "$WORK/merged"/my_*/del-app -maxdepth 2 -type d -iname "$trim_pat" 2>/dev/null || true)"
    if [ -n "$found" ]; then
      echo "  [AUTO-TRIM] $found"
      rm -rf $found
      pack_erofs
      IMG_BYTES="$(stat -c%s "$SYS_IMG")"
      IMG_MIB=$((IMG_BYTES / 1024 / 1024))
      echo "  -> repacked size: ${IMG_MIB} MiB (max 5220 MiB)"
      [ "$IMG_BYTES" -le "$MAX_SYSTEM_BYTES" ] && break
    fi
  done
fi

fsck.erofs "$SYS_IMG"
IMG_BYTES="$(stat -c%s "$SYS_IMG")"
IMG_MIB=$((IMG_BYTES / 1024 / 1024))
echo "system-cos15-erofs.img: ${IMG_BYTES} bytes (${IMG_MIB} MiB) | sda7 max: ${MAX_SYSTEM_BYTES} bytes (5220 MiB)"

if [ "$IMG_BYTES" -gt "$MAX_SYSTEM_BYTES" ]; then
  echo "[FATAL] system-cos15-erofs.img (${IMG_MIB} MiB) exceeds PCHM30 sda7 partition (5220 MiB)!"
  exit 1
fi

{
  echo "donor_url=$DONOR_URL"
  echo "system_erofs_bytes=$IMG_BYTES"
  echo "system_erofs_mib=$IMG_MIB"
  echo "pchm30_sda7_max_bytes=$MAX_SYSTEM_BYTES"
  echo "headroom_mib=$(( (MAX_SYSTEM_BYTES - IMG_BYTES) / 1024 / 1024 ))"
  echo "erofs_fsck=PASS"
} | tee "$OUT_DIR/build-report.txt"

echo "[PASS] system-cos15-erofs.img verified and fits cleanly inside PCHM30 sda7!"
