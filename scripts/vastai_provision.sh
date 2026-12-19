#!/bin/bash
set -euo pipefail

# Vast.ai provisioning / startup script for MiniMax H3 (INT8 pruned Ref2VA + 8-step PDD + FP16 Video VAE)

LOCK_FILE="/tmp/vastai_h3_provision.lock"
exec 9>"${LOCK_FILE}"
flock -x 9

COMFYUI_DIR="${COMFYUI_DIR:-${WORKSPACE:-/workspace}/ComfyUI}"

is_mounted_dir() {
    local d="$1"
    [ -d "${d}" ] || return 1
    local mnt
    mnt="$(df -P "${d}" 2>/dev/null | awk 'NR==2 {print $6}')"
    [ "${mnt}" = "${d}" ]
}

detect_volume_root() {
    if [ -n "${VOLUME_DIR:-}" ]; then
        echo "${VOLUME_DIR}"
        return
    fi

    # Standard Vast.ai mount points (/workspace when configured in template, /data when added via Search UI)
    for candidate in /workspace /data /mnt /volume /models /root/volume; do
        if is_mounted_dir "${candidate}"; then
            echo "${candidate}"
            return
        fi
    done

    # Auto-detect any other mounted volume (pick largest writable non-system mountpoint)
    local best_mnt
    best_mnt="$(df -PkP 2>/dev/null | awk '
        NR>1 && $6 ~ /^\// &&
        $6 != "/" &&
        $6 !~ /^\/(dev|proc|sys|run|etc|usr|var|tmp|opt|boot|snap)(\/|$)/ {
            if ($4 > max) { max = $4; mnt = $6 }
        }
        END { if (mnt != "") print mnt }
    ')"
    if [ -n "${best_mnt}" ]; then
        echo "${best_mnt}"
        return
    fi

    echo "${WORKSPACE:-/workspace}"
}

VOLUME_ROOT="$(detect_volume_root)"

if [ -n "${MODELS_DIR:-}" ]; then
    TARGET_MODELS_DIR="${MODELS_DIR}"
elif [ "${VOLUME_ROOT}" = "${WORKSPACE:-/workspace}" ]; then
    TARGET_MODELS_DIR="${COMFYUI_DIR}/models"
else
    TARGET_MODELS_DIR="${VOLUME_ROOT}/comfyui_models"
fi

echo "[h3-provision] COMFYUI_DIR=${COMFYUI_DIR}"
echo "[h3-provision] VOLUME_ROOT=${VOLUME_ROOT}"
echo "[h3-provision] TARGET_MODELS_DIR=${TARGET_MODELS_DIR}"

mkdir -p \
    "${COMFYUI_DIR}/models/diffusion_models" \
    "${COMFYUI_DIR}/models/text_encoders" \
    "${COMFYUI_DIR}/models/vae" \
    "${COMFYUI_DIR}/models/loras" \
    "${COMFYUI_DIR}/models/h3_adaln" \
    "${COMFYUI_DIR}/input" \
    "${TARGET_MODELS_DIR}/diffusion_models" \
    "${TARGET_MODELS_DIR}/text_encoders" \
    "${TARGET_MODELS_DIR}/vae" \
    "${TARGET_MODELS_DIR}/loras" \
    "${TARGET_MODELS_DIR}/h3_adaln"

# Put ComfyUI output on the volume too if volume != /workspace and output dir is empty
if [ "${VOLUME_ROOT}" != "${WORKSPACE:-/workspace}" ]; then
    mkdir -p "${VOLUME_ROOT}/comfyui_output"
    if [ ! -e "${COMFYUI_DIR}/output" ]; then
        ln -sfn "${VOLUME_ROOT}/comfyui_output" "${COMFYUI_DIR}/output"
    elif [ -d "${COMFYUI_DIR}/output" ] && [ ! -L "${COMFYUI_DIR}/output" ] && [ -z "$(ls -A "${COMFYUI_DIR}/output")" ]; then
        rmdir "${COMFYUI_DIR}/output"
        ln -sfn "${VOLUME_ROOT}/comfyui_output" "${COMFYUI_DIR}/output"
    fi
fi

avail_kb="$(df -Pk "${TARGET_MODELS_DIR}" | awk 'NR==2 {print $4}')"
echo "[h3-provision] Free space on ${TARGET_MODELS_DIR}: $((avail_kb / 1024 / 1024)) GiB"

download_file() {
    local url="$1"
    local rel_path="$2"
    local min_bytes="$3"
    local expected_sha256="${4:-}"
    local fallback_url="${5:-}"

    local vol_dest="${TARGET_MODELS_DIR}/${rel_path}"
    local comfy_dest="${COMFYUI_DIR}/models/${rel_path}"
    local part_file="${vol_dest}.part"

    mkdir -p "$(dirname "${vol_dest}")" "$(dirname "${comfy_dest}")"

    # If file already exists in ComfyUI container dir but not yet on volume, move it instead of re-downloading
    if [ "${vol_dest}" != "${comfy_dest}" ] && [ ! -f "${vol_dest}" ] && [ -f "${comfy_dest}" ] && [ ! -L "${comfy_dest}" ]; then
        local existing_size
        existing_size="$(stat -c%s "${comfy_dest}" 2>/dev/null || echo 0)"
        if [ "${existing_size}" -ge "${min_bytes}" ]; then
            echo "[h3-provision] Moving pre-existing file to volume: ${vol_dest}"
            mv -f "${comfy_dest}" "${vol_dest}"
        fi
    fi

    if [ -f "${vol_dest}" ]; then
        local cur_size
        cur_size="$(stat -c%s "${vol_dest}" 2>/dev/null || echo 0)"
        if [ "${cur_size}" -ge "${min_bytes}" ]; then
            echo "[h3-provision] Already exists (${cur_size} bytes): ${vol_dest}"
            rm -f "${part_file}"
            if [ "${vol_dest}" != "${comfy_dest}" ]; then
                ln -sfn "${vol_dest}" "${comfy_dest}"
            fi
            return 0
        else
            echo "[h3-provision] Removing incomplete file (${cur_size} < ${min_bytes} bytes): ${vol_dest}"
            rm -f "${vol_dest}"
        fi
    fi

    local free_bytes
    free_bytes="$(df -PB1 "$(dirname "${vol_dest}")" | awk 'NR==2 {print $4}')"
    if [ "${free_bytes}" -lt "${min_bytes}" ]; then
        echo "[h3-provision] ERROR: Not enough free space on $(dirname "${vol_dest}") (free=${free_bytes}B, need>=${min_bytes}B)" >&2
        return 1
    fi

    local auth_header=()
    if [ -n "${HF_TOKEN:-}" ] && [[ "${url}" == *"huggingface.co"* ]]; then
        auth_header=(--header="Authorization: Bearer ${HF_TOKEN}")
    fi

    echo "[h3-provision] Downloading -> ${vol_dest}"
    local ok=0
    if command -v aria2c >/dev/null 2>&1; then
        if aria2c \
            --console-log-level=warn \
            --summary-interval=30 \
            --continue=true \
            --allow-overwrite=true \
            --auto-file-renaming=false \
            --file-allocation=none \
            --max-connection-per-server=8 \
            --split=8 \
            --min-split-size=4M \
            --max-tries=5 \
            --retry-wait=5 \
            "${auth_header[@]}" \
            --dir="$(dirname "${part_file}")" \
            --out="$(basename "${part_file}")" \
            "${url}"; then
            ok=1
        fi
    fi

    if [ "${ok}" -eq 0 ]; then
        local curl_auth=()
        if [ -n "${HF_TOKEN:-}" ] && [[ "${url}" == *"huggingface.co"* ]]; then
            curl_auth=(-H "Authorization: Bearer ${HF_TOKEN}")
        fi
        if curl -fL -C - --retry 5 --retry-delay 5 "${curl_auth[@]}" -o "${part_file}" "${url}"; then
            ok=1
        elif [ -n "${fallback_url}" ]; then
            echo "[h3-provision] Primary URL failed, trying fallback..."
            rm -f "${part_file}"
            if curl -fL --retry 5 --retry-delay 5 -o "${part_file}" "${fallback_url}"; then
                ok=1
            fi
        fi
    fi

    if [ "${ok}" -ne 1 ] || [ ! -f "${part_file}" ]; then
        echo "[h3-provision] ERROR: Failed downloading ${url}" >&2
        return 1
    fi

    local dl_size
    dl_size="$(stat -c%s "${part_file}" 2>/dev/null || echo 0)"
    if [ "${dl_size}" -lt "${min_bytes}" ]; then
        echo "[h3-provision] ERROR: Downloaded file too small (${dl_size} < ${min_bytes}): ${part_file}" >&2
        return 1
    fi

    if [ -n "${expected_sha256}" ]; then
        echo "[h3-provision] Verifying SHA256 for $(basename "${vol_dest}")..."
        echo "${expected_sha256}  ${part_file}" | sha256sum -c -
    fi

    mv -f "${part_file}" "${vol_dest}"

    if [ "${vol_dest}" != "${comfy_dest}" ]; then
        [ -f "${comfy_dest}" ] && [ ! -L "${comfy_dest}" ] && rm -f "${comfy_dest}"
        ln -sfn "${vol_dest}" "${comfy_dest}"
    fi
}

# 1. Diffusion model: MiniMax H3 Hybrid FL2VA x Ref2VA b20-49 NVFP4 (12,528,636,800 bytes / ~11.67 GiB)
download_file \
    "https://huggingface.co/jfar-z/MiniMax-H3-FL2VA-Ref2VA-Hybrid-NVFP4/resolve/main/minimax_h3_hybrid_fl2va_ref2va_b20-49_nvfp4.safetensors" \
    "diffusion_models/minimax_h3_hybrid_fl2va_ref2va_b20-49_nvfp4.safetensors" \
    12500000000 \
    "a577c76180bb7ffe10e1c96b486f13ea68695b259c92f6ae50b5a1be6e2ce8d9"

# 2. Text encoder: Qwen3-VL 32B NVFP4 AWQ (~15.69 GB)
download_file \
    "https://huggingface.co/Comfy-Org/MiniMax-H3/resolve/main/text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" \
    "text_encoders/qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" \
    14000000000

# 3. Video VAE FP16 (~5.21 GB)
download_file \
    "https://huggingface.co/Comfy-Org/MiniMax-H3/resolve/main/vae/minimax_h3_video_vae_fp16.safetensors" \
    "vae/minimax_h3_video_vae_fp16.safetensors" \
    4800000000

# 4. Audio VAE FP32 (~605 MB)
download_file \
    "https://huggingface.co/Comfy-Org/MiniMax-H3/resolve/main/vae/minimax_h3_audio_vae_fp32.safetensors" \
    "vae/minimax_h3_audio_vae_fp32.safetensors" \
    500000000

# 5. PDD 8-step FL2VA LoRA (1,658,719,592 bytes / ~1.66 GB)
download_file \
    "https://huggingface.co/aptech0081/MiniMax-H3-PDD-ComfyUI/resolve/main/minimax_h3_fl2va_pdd_acc_8step_comfyui.safetensors" \
    "loras/minimax_h3_fl2va_pdd_acc_8step_comfyui.safetensors" \
    1600000000 \
    "1dce71b90e5d993d3309474d47e414766e65dbd760f18978c399c82db5cda0ea"

# 6. Small AdaLN basis grid required by H3PowerLoraStack (~5.26 MB)
download_file \
    "https://raw.githubusercontent.com/Larryvrh/ComfyUI-MiniMax-H3-Turbo/a7624b4c00626a8ae7e78860769389d706565190/h3_silu_temb_grid.safetensors" \
    "h3_adaln/h3_silu_temb_grid.safetensors" \
    4000000 \
    "30eb3c2cc7fb6b470d9717ff840d359313ac27cd64b705e32da1baa10f72d6a8" \
    "https://huggingface.co/deAPI-ai/minimax-h3-33b-int8/resolve/main/loras/h3_silu_temb_grid.safetensors"

# 7. Sample workflow input images if missing
for img in red_superboy_on_city_roof.png mecha_dragon_lightning.png; do
    if [ ! -s "${COMFYUI_DIR}/input/${img}" ]; then
        curl -fL --retry 3 \
            "https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/${img}" \
            -o "${COMFYUI_DIR}/input/${img}"
    fi
done

echo "[h3-provision] All MiniMax H3 models, PDD LoRA, AdaLN grid, and inputs are ready."
