#!/bin/sh
set -eu

SYS="${HOST_SYS_PATH:-/host-sys}"
# Empty or "auto" (case-insensitive) enables automatic identification: the
# target BAR size is derived from the GPU's known PCIe device ID and/or its
# xe sysfs VRAM after discovery. Explicit sizes keep the historical mapping.
GPU_MEMORY_SIZE="${GPU_MEMORY_SIZE:-auto}"
TARGET_PCI_BDF="${TARGET_PCI_BDF:-}"
DRY_RUN="${DRY_RUN:-false}"
SLEEP_AFTER="${SLEEP_AFTER:-true}"
MARKER_FILE="${MARKER_FILE:-/host-run/arc-rebar-ready}"

# Strict whole-string check for a PCI BDF like 0000:03:00.0, matching
# ^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$ (the spec regex;
# case globs cannot express {N} repetitions, so use grep -E). The value is
# passed as data to printf, never interpolated into the pattern, and
# line-oriented grep is defeated first so a multi-line value cannot match.
NL='
'
bdf_is_valid() {
  case "$1" in
    *"$NL"*) return 1 ;;
  esac
  printf '%s\n' "$1" | grep -qE '^[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-9a-fA-F]$'
}

# Accept a sysfs mem_info_vram_total value only when it is all digits and
# short enough for POSIX shell arithmetic (<= 12 digits, i.e. < 10^12 bytes).
# Anything else must never reach a numeric `test`: an out-of-range value would
# otherwise be misread as "non-positive" (or abort dash's test), masking a
# parse/range failure as a legitimate reading.
vram_value_ok() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 12 ]
}

# Map human-readable VRAM size to PCIe ReBAR register exponent (2^(exp+20) bytes)
AUTO_MODE=false
TARGET_EXP=""
TARGET_TEXT=""
SIZE_SOURCE=""
case "$(printf '%s' "$GPU_MEMORY_SIZE" | tr '[:lower:]' '[:upper:]')" in
  ""|AUTO) AUTO_MODE=true ;;
  2G|2GB)   TARGET_EXP=11; TARGET_TEXT="2G";  SIZE_SOURCE=override ;;
  4G|4GB)   TARGET_EXP=12; TARGET_TEXT="4G";  SIZE_SOURCE=override ;;
  8G|8GB)   TARGET_EXP=13; TARGET_TEXT="8G";  SIZE_SOURCE=override ;;
  16G|16GB) TARGET_EXP=14; TARGET_TEXT="16G"; SIZE_SOURCE=override ;;
  32G|32GB) TARGET_EXP=15; TARGET_TEXT="32G"; SIZE_SOURCE=override ;;
  *)
    printf '%s\n' "[ERROR] Unsupported GPU_MEMORY_SIZE: $GPU_MEMORY_SIZE (use 2GB, 4GB, 8GB, 16GB, or 32GB)"
    exit 1
    ;;
esac

finish() {
  # A dry run must never signal readiness: the marker is only written on a
  # real (non-dry-run) pass.
  if [ "$DRY_RUN" != "true" ] && [ -n "$MARKER_FILE" ] && [ -d "$(dirname "$MARKER_FILE")" ]; then
    date -u +"%Y-%m-%dT%H:%M:%SZ" > "$MARKER_FILE"
  fi
  if [ "$SLEEP_AFTER" = "true" ]; then
    echo "[arc-rebar] Complete. Sleeping infinity to keep DaemonSet pod alive..."
    exec sleep infinity
  fi
  exit 0
}

# 1. Discover discrete Intel Arc GPU (Vendor 8086, Display class 0300/0380, non-bus-00)
# A failing lspci is a tool error, not "no GPU": capture its status before awk,
# because `GPU=$(lspci | awk ...)` reports awk's exit status, which would make a
# missing/failing pciutils silently look like a genuine no-match (exit 0).
if [ -n "$TARGET_PCI_BDF" ]; then
  GPU="$TARGET_PCI_BDF"
else
  if ! LSPCI_OUT=$(lspci -D -d 8086::0300 2>/dev/null); then
    printf '%s\n' "[ERROR] lspci failed"
    exit 1
  fi
  GPU=$(printf '%s\n' "$LSPCI_OUT" | awk '$1 !~ /^0000:00:/ {print $1; exit}')
  if [ -z "$GPU" ]; then
    if ! LSPCI_OUT=$(lspci -D -d 8086::0380 2>/dev/null); then
      printf '%s\n' "[ERROR] lspci failed"
      exit 1
    fi
    GPU=$(printf '%s\n' "$LSPCI_OUT" | awk '$1 !~ /^0000:00:/ {print $1; exit}')
  fi
fi

if [ -z "$GPU" ]; then
  echo "[arc-rebar] No discrete Intel Arc GPU found outside bus 0000:00."
  finish
fi

# Reject malformed BDFs before $GPU is used anywhere else (it is interpolated
# into sysfs paths and tool arguments in a privileged container).
if ! bdf_is_valid "$GPU"; then
  printf '%s\n' "[ERROR] Invalid PCI BDF: $GPU"
  exit 1
fi

# 2. Resolve the target BAR size. Override mode already has TARGET_EXP from the
# case above; auto mode identifies the GPU and sizes the window from VRAM.
if [ "$AUTO_MODE" = "true" ]; then
  # a. Device ID: third field of `lspci -D -n -s` is vvvv:dddd (e.g.
  #    8086:e20b). Field-based awk only, lowercased, whole-string validated
  #    with a case glob; never eval'd or used as a pattern.
  DEV_ID=$(lspci -D -n -s "$GPU" 2>/dev/null | awk 'NR == 1 {print tolower($3)}' || true)
  case "$DEV_ID" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f]:[0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) DEV_ID="" ;;
  esac

  # b. Known-Arc ID table: device ID -> model + VRAM in MiB.
  #    Sources (verified 2026-12): Intel dgpu-docs supported-hardware table
  #    (https://dgpu-docs.intel.com/devices/hardware-table.html), pci.ids
  #    (https://github.com/pciutils/pciids, "DG2 [Arc ...]" / "Battlemage G21
  #    [Arc ...]" entries), Intel ARK Arc Pro A-series memory sizes
  #    (https://www.intel.com/content/www/us/en/ark/products/series/241358/),
  #    Intel dgpu-docs Arc Pro B-series architecture table
  #    (https://dgpu-docs.intel.com/overview/architecture/gpu-architecture.html).
  #    When one device ID spans multiple VRAM SKUs the table stores the
  #    LARGEST known VRAM: never undersize a BAR window (oversizing wastes
  #    aperture but is safe). Readable sysfs VRAM below disambiguates.
  MODEL=""
  VRAM_MIB=""
  case "$DEV_ID" in
    # --- Alchemist desktop ---
    # 8086:56a0 (A770) is reported in both 8 GB and 16 GB SKUs (subsystem
    # ID differs); store 16384 MiB as the safe fallback. 8086:56a1 (A750)
    # exists only as 8 GB (Intel ARK sku/227954: 0x56A1, 8 GB); store 8192
    # MiB. Uncertainty documented, not guessed: a wrong guess can only
    # oversize the window.
    8086:56a0) MODEL="Intel Arc A770"; VRAM_MIB=16384 ;;
    8086:56a1) MODEL="Intel Arc A750"; VRAM_MIB=8192 ;;
    8086:56a2) MODEL="Intel Arc A580"; VRAM_MIB=8192 ;;
    8086:56a5) MODEL="Intel Arc A380"; VRAM_MIB=6144 ;;
    8086:56a6) MODEL="Intel Arc A310"; VRAM_MIB=4096 ;;
    # --- Battlemage desktop ---
    8086:e20b) MODEL="Intel Arc B580"; VRAM_MIB=12288 ;;
    8086:e20c) MODEL="Intel Arc B570"; VRAM_MIB=10240 ;;
    # --- Arc Pro A-series (VRAM per Intel ARK) ---
    8086:56b0) MODEL="Intel Arc Pro A30M"; VRAM_MIB=4096 ;;
    8086:56b1) MODEL="Intel Arc Pro A40/A50"; VRAM_MIB=6144 ;;
    8086:56b2) MODEL="Intel Arc Pro A60M"; VRAM_MIB=8192 ;;
    8086:56b3) MODEL="Intel Arc Pro A60"; VRAM_MIB=12288 ;;
    # --- Arc Pro B-series (VRAM per Intel dgpu-docs / Intel newsroom) ---
    8086:e212) MODEL="Intel Arc Pro B50"; VRAM_MIB=16384 ;;
    8086:e211) MODEL="Intel Arc Pro B60"; VRAM_MIB=24576 ;;
    8086:e222) MODEL="Intel Arc Pro B65"; VRAM_MIB=32768 ;;
    8086:e223) MODEL="Intel Arc Pro B70"; VRAM_MIB=32768 ;;
    # Unknown IDs (mobile Alchemist, embedded *E, Flex, engineering samples)
    # are intentionally not guessed: sysfs VRAM below decides, else 16G
    # fallback keeps deployment automatic on unknown hardware.
    *) ;;
  esac

  if [ -n "$MODEL" ]; then
    printf '%s\n' "[arc-rebar] Identified GPU $DEV_ID as $MODEL ($VRAM_MIB MiB VRAM)"
  else
    printf '%s\n' "[arc-rebar] WARNING: Unknown Intel GPU device ID ${DEV_ID:-<unavailable>} for $GPU; relying on sysfs VRAM or the 16G fallback"
  fi

  # c. Memory configuration: xe sysfs mem_info_vram_total (bytes) is
  #    authoritative when readable and correctly disambiguates shared-ID SKUs.
  VRAM_BYTES=""
  VRAM_FILE="$SYS/bus/pci/devices/$GPU/mem_info_vram_total"
  if [ -r "$VRAM_FILE" ]; then
    VRAM_RAW=$(cat "$VRAM_FILE" 2>/dev/null || true)
    if vram_value_ok "$VRAM_RAW"; then
      if [ "$VRAM_RAW" -gt 0 ] 2>/dev/null; then
        VRAM_BYTES="$VRAM_RAW"
        SIZE_SOURCE=sysfs-vram
      else
        printf '%s\n' "[arc-rebar] WARNING: ignoring non-positive $VRAM_FILE"
      fi
    else
      printf '%s\n' "[arc-rebar] Ignoring unparseable/out-of-range VRAM value ($VRAM_FILE); falling back"
    fi
  fi

  # d. Fallback: known-ID table, else today's 16GB default.
  if [ -z "$VRAM_BYTES" ]; then
    if [ -n "$VRAM_MIB" ]; then
      VRAM_BYTES=$((VRAM_MIB * 1048576))
      SIZE_SOURCE=known-id
    else
      VRAM_BYTES=$((16 * 1073741824)) # 16 GiB in bytes (today's default)
      SIZE_SOURCE=fallback
      # Deliberately conservative: on constrained-MMIO boards a forced 32G
      # window can fail placement entirely, leaving a dead GPU — a small BAR
      # beats no GPU. Say so, and point at the explicit override.
      printf '%s\n' "[arc-rebar] WARNING: no VRAM information available for $GPU; defaulting to 16G (fallback). The card may have more than 16 GiB VRAM; set GPU_MEMORY_SIZE=32GB (or 2GB/4GB/8GB/16GB) explicitly to override."
    fi
  fi

  # Sizing math (pure POSIX sh arithmetic, no bc): smallest exponent with
  # 2^(exp+20) >= VRAM. Anything beyond 32 GiB has no supported window.
  if [ "$VRAM_BYTES" -gt 34359738368 ]; then
    printf '%s\n' "[ERROR] GPU VRAM ($VRAM_BYTES bytes) exceeds largest supported ReBAR window (32 GiB)"
    exit 1
  fi
  TARGET_EXP=0
  WINDOW=1
  while [ "$WINDOW" -lt "$VRAM_BYTES" ]; do
    WINDOW=$((WINDOW * 2))
    TARGET_EXP=$((TARGET_EXP + 1))
  done
  TARGET_EXP=$((TARGET_EXP - 20))
  if [ "$TARGET_EXP" -lt 11 ]; then
    printf '%s\n' "[arc-rebar] WARNING: VRAM $VRAM_BYTES bytes needs exponent $TARGET_EXP; clamping to 11 (2G)"
    TARGET_EXP=11
  fi
  TARGET_TEXT="$((1 << (TARGET_EXP - 10)))G"
fi

printf '%s\n' "[arc-rebar] Target BAR size: $TARGET_TEXT (Exponent: $TARGET_EXP, source=$SIZE_SOURCE)"

# 3. Check if BAR is already at target size
if lspci -vv -s "$GPU" 2>/dev/null | grep -q "size=${TARGET_TEXT}"; then
  printf '%s\n' "[arc-rebar] GPU $GPU is already at size=${TARGET_TEXT}. Nothing to do."
  finish
fi

# 4. Walk up sysfs to find the top-level PCIe Root Port (parent is pci0000:XX)
if [ ! -e "$SYS/bus/pci/devices/$GPU" ]; then
  printf '%s\n' "[ERROR] Cannot find $SYS/bus/pci/devices/$GPU"
  exit 1
fi

dev=$(readlink -f "$SYS/bus/pci/devices/$GPU")
parent=$(dirname "$dev")
while :; do
  case "$(basename "$parent")" in
    pci0000:*) break ;;
  esac
  # Non-advancement guard: if dirname stops making progress (parent == "/"),
  # the chain never reaches a pci0000:* node and the loop would spin forever.
  next=$(dirname "$parent")
  if [ "$next" = "$parent" ]; then
    printf '%s\n' "[ERROR] no pci0000 root for $GPU"
    exit 1
  fi
  dev="$parent"
  parent="$next"
done
ROOT_PORT=$(basename "$dev")

printf '%s\n' "[arc-rebar] Found GPU: $GPU behind Root Port: $ROOT_PORT"

if [ "$DRY_RUN" = "true" ]; then
  printf '%s\n' "[DRY-RUN] Would unbind driver on $GPU, set ECAP_REBAR+0x08.l exponent=$TARGET_EXP (target $TARGET_TEXT, source=$SIZE_SOURCE), remove $ROOT_PORT, and rescan."
  finish
fi

# 5. Pre-flight: read the Resizable BAR control register and prove the value
#    sane BEFORE any hardware write of any kind. A garbage or failed read must
#    abort here — with the driver still bound and memory access untouched —
#    rather than after the unbind, which would leave the GPU wedged.
if ! old=$(setpci -s "$GPU" ECAP_REBAR+0x08.l); then
  printf '%s\n' "[ERROR] ECAP_REBAR read failed for $GPU"
  exit 1
fi
case "$old" in
  [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]) ;;
  *)
    printf '%s\n' "[ERROR] Unexpected ECAP_REBAR read: $old"
    exit 1
    ;;
esac

# 6. Unbind xe or i915 driver if bound
if [ -L "$SYS/bus/pci/devices/$GPU/driver" ]; then
  DRIVER_NAME=$(basename "$(readlink -f "$SYS/bus/pci/devices/$GPU/driver")")
  printf '%s\n' "[arc-rebar] Unbinding driver ($DRIVER_NAME) from $GPU..."
  echo "$GPU" > "$SYS/bus/pci/devices/$GPU/driver/unbind"
fi

# 7. Program the PCIe Resizable BAR control register (ECAP_REBAR+0x08.l),
#    splicing the exponent into the pre-flight-validated read value.
printf '%s\n' "[arc-rebar] Programming ECAP_REBAR+0x08.l on $GPU to exponent $TARGET_EXP ($TARGET_TEXT)..."
setpci -s "$GPU" COMMAND=0000
new=$(printf '%08x' $(( (0x$old & 0xFFFFE0FF) | (TARGET_EXP << 8) )))
setpci -s "$GPU" ECAP_REBAR+0x08.l="$new"

# 8. Remove Root Port and rescan PCI bus so Linux reallocates the bridge window
printf '%s\n' "[arc-rebar] Removing Root Port $ROOT_PORT..."
echo 1 > "$SYS/bus/pci/devices/$ROOT_PORT/remove"
sleep 1

echo "[arc-rebar] Triggering PCIe bus rescan..."
echo 1 > "$SYS/bus/pci/rescan"
sleep 2

printf '%s\n' "[arc-rebar] New BAR layout for $GPU:"
lspci -vv -s "$GPU" | grep -E "Region [02]:" || true

finish
