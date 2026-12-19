#!/bin/bash
# Sourced by Vast.ai boot_default.sh — run inside a subshell so set -euo pipefail never leaks.
(
set -euo pipefail

SRC_COMFY="/opt/workspace-internal/ComfyUI"
DST_COMFY="${COMFYUI_DIR:-${WORKSPACE:-/workspace}/ComfyUI}"

mkdir -p "${DST_COMFY}"

if [ ! -f "${DST_COMFY}/main.py" ]; then
    echo "[h3-boot] Initializing ComfyUI into ${DST_COMFY}..."
    cp -a "${SRC_COMFY}/." "${DST_COMFY}/"
fi

# Ensure required custom nodes exist even on a pre-existing volume
mkdir -p "${DST_COMFY}/custom_nodes"
for node in ComfyUI-H3-PowerLoraStack ComfyUI-KJNodes ComfyUi-MiniMax-H3-Image-And-Reference-To-Video; do
    if [ ! -d "${DST_COMFY}/custom_nodes/${node}" ] && [ -d "${SRC_COMFY}/custom_nodes/${node}" ]; then
        echo "[h3-boot] Installing missing custom node: ${node}"
        cp -a "${SRC_COMFY}/custom_nodes/${node}" "${DST_COMFY}/custom_nodes/${node}"
    fi
done

# Ensure Light Mode is set if comfy.settings.json is missing or lacks Comfy.ColorPalette
mkdir -p "${DST_COMFY}/user/default/workflows"
SETTINGS_FILE="${DST_COMFY}/user/default/comfy.settings.json"
if [ ! -f "${SETTINGS_FILE}" ]; then
    cp "${SRC_COMFY}/user/default/comfy.settings.json" "${SETTINGS_FILE}"
else
    /venv/main/bin/python - "${SETTINGS_FILE}" <<'PY'
import json, sys
p = sys.argv[1]
try:
    with open(p, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    data = {}
if "Comfy.ColorPalette" not in data:
    data["Comfy.ColorPalette"] = "light"
    with open(p, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
PY
fi

# Ensure workflow JSON(s), AdaLN grid, and workflow sample inputs exist
for wf in "${SRC_COMFY}/user/default/workflows/"*.json; do
    [ -e "${wf}" ] || continue
    wf_base="$(basename "${wf}")"
    if [ ! -f "${DST_COMFY}/user/default/workflows/${wf_base}" ]; then
        cp "${wf}" "${DST_COMFY}/user/default/workflows/${wf_base}"
    fi
done

mkdir -p "${DST_COMFY}/models/h3_adaln" "${DST_COMFY}/input"
if [ ! -s "${DST_COMFY}/models/h3_adaln/h3_silu_temb_grid.safetensors" ]; then
    cp "${SRC_COMFY}/models/h3_adaln/h3_silu_temb_grid.safetensors" \
       "${DST_COMFY}/models/h3_adaln/h3_silu_temb_grid.safetensors"
fi

for img in red_superboy_on_city_roof.png mecha_dragon_lightning.png; do
    if [ ! -s "${DST_COMFY}/input/${img}" ] && [ -f "${SRC_COMFY}/input/${img}" ]; then
        cp "${SRC_COMFY}/input/${img}" "${DST_COMFY}/input/${img}"
    fi
done
)
