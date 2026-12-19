# syntax=docker/dockerfile:1
FROM vastai/pytorch:2.10.0-cuda-13.0.3-24.04-2026-11-20

LABEL org.opencontainers.image.source="https://github.com/vastai/"
LABEL org.opencontainers.image.description="ComfyUI v0.46.0 with MiniMax H3 Hybrid FL2VA+Ref2VA (b20-49 NVFP4) + FL2VA 8-step PDD + FP16 Video VAE and comfy-kitchen for RTX 5090 on Vast.ai"
LABEL maintainer="comfyui-minimax-h3"

SHELL ["/bin/bash", "-eo", "pipefail", "-c"]

ARG COMFYUI_VERSION="v0.46.0"
ARG H3_GRID_URL="https://raw.githubusercontent.com/Larryvrh/ComfyUI-MiniMax-H3-Turbo/a7624b4c00626a8ae7e78860769389d706565190/h3_silu_temb_grid.safetensors"
ARG H3_GRID_FALLBACK_URL="https://huggingface.co/deAPI-ai/minimax-h3-33b-int8/resolve/main/loras/h3_silu_temb_grid.safetensors"
ARG H3_GRID_SHA256="30eb3c2cc7fb6b470d9717ff840d359313ac27cd64b705e32da1baa10f72d6a8"

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PIP_ROOT_USER_ACTION=ignore \
    COMFYUI_DIR="/workspace/ComfyUI" \
    OPEN_BUTTON_PORT="1111" \
    OPEN_BUTTON_TOKEN="1" \
    JUPYTER_DIR="/" \
    DATA_DIRECTORY="/workspace/" \
    CADDY_HEADER_UP_LOCALHOST="18188" \
    PORTAL_CONFIG="localhost:1111:11111:/:Instance Portal|localhost:8188:18188:/:ComfyUI|localhost:8080:18080:/:Jupyter|localhost:8384:18384:/:Syncthing"

# Install system dependencies (ffmpeg for SaveVideo/CreateVideo muxing, aria2 for fast zero-cache downloads)
RUN apt-get update && \
    apt-get install -y --no-install-recommends \
        aria2 \
        ca-certificates \
        curl \
        ffmpeg \
        git \
        libgl1 \
        libglib2.0-0 \
        libsm6 \
        libxext6 \
        libxrender1 && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Install ComfyUI v0.46.0 (includes comfy-kitchen) + custom nodes into /venv/main
RUN . /venv/main/bin/activate && \
    torch_version_pre="$(python -c 'import torch; print(torch.__version__)')" && \
    echo "Base PyTorch version: ${torch_version_pre}" && \
    python -c "import torch; assert torch.version.cuda is not None, 'Base PyTorch is not CUDA-enabled'" && \
    python -c 'import importlib.metadata as m; names = {"torch", "torchvision", "torchaudio", "triton", "pytorch-triton"}; print("\n".join(f"{d.name}=={d.version}" for d in m.distributions() if (d.name or "").lower() in names))' > /tmp/torch-constraints.txt && \
    if command -v uv >/dev/null 2>&1; then \
        PIP_CMD="uv pip install --no-cache --extra-index-url https://download.pytorch.org/whl/cu130 --index-strategy unsafe-best-match"; \
    else \
        PIP_CMD="python -m pip install --no-cache-dir --extra-index-url https://download.pytorch.org/whl/cu130"; \
    fi && \
    mkdir -p /opt/workspace-internal && \
    git clone --depth 1 --branch "${COMFYUI_VERSION}" https://github.com/Comfy-Org/ComfyUI.git /opt/workspace-internal/ComfyUI && \
    cd /opt/workspace-internal/ComfyUI && \
    ${PIP_CMD} -c /tmp/torch-constraints.txt -r requirements.txt && \
    if [ -f manager_requirements.txt ]; then \
        ${PIP_CMD} -c /tmp/torch-constraints.txt -r manager_requirements.txt; \
    fi && \
    cd /opt/workspace-internal/ComfyUI/custom_nodes && \
    git clone --depth 1 https://github.com/cicalooo/ComfyUI-H3-PowerLoraStack.git && \
    if [ -f ComfyUI-H3-PowerLoraStack/requirements.txt ]; then \
        ${PIP_CMD} -c /tmp/torch-constraints.txt -r ComfyUI-H3-PowerLoraStack/requirements.txt; \
    fi && \
    git clone --depth 1 https://github.com/kijai/ComfyUI-KJNodes.git && \
    ${PIP_CMD} -c /tmp/torch-constraints.txt -r ComfyUI-KJNodes/requirements.txt && \
    git clone --depth 1 https://github.com/BigStationW/ComfyUi-MiniMax-H3-Image-And-Reference-To-Video.git && \
    if [ -f ComfyUi-MiniMax-H3-Image-And-Reference-To-Video/requirements.txt ]; then \
        ${PIP_CMD} -c /tmp/torch-constraints.txt -r ComfyUi-MiniMax-H3-Image-And-Reference-To-Video/requirements.txt; \
    fi && \
    rm -f /tmp/torch-constraints.txt && \
    torch_version_post="$(python -c 'import torch; print(torch.__version__)')" && \
    [ "${torch_version_pre}" = "${torch_version_post}" ] || { \
        echo "ERROR: PyTorch changed from ${torch_version_pre} to ${torch_version_post}"; exit 1; \
    } && \
    python -c "import torch, comfy_kitchen, importlib.metadata as m; print('torch:', torch.__version__, 'cuda:', torch.version.cuda, 'comfy-kitchen:', m.version('comfy-kitchen'))"

# Bake small required assets (AdaLN grid for PDD LoRA on pruned H3 + workflow sample input PNGs)
RUN mkdir -p \
        /opt/workspace-internal/ComfyUI/models/diffusion_models \
        /opt/workspace-internal/ComfyUI/models/text_encoders \
        /opt/workspace-internal/ComfyUI/models/vae \
        /opt/workspace-internal/ComfyUI/models/loras \
        /opt/workspace-internal/ComfyUI/models/h3_adaln \
        /opt/workspace-internal/ComfyUI/input \
        /opt/workspace-internal/ComfyUI/user/default/workflows && \
    (curl -fSL "${H3_GRID_URL}" -o /opt/workspace-internal/ComfyUI/models/h3_adaln/h3_silu_temb_grid.safetensors || \
     curl -fSL "${H3_GRID_FALLBACK_URL}" -o /opt/workspace-internal/ComfyUI/models/h3_adaln/h3_silu_temb_grid.safetensors) && \
    echo "${H3_GRID_SHA256}  /opt/workspace-internal/ComfyUI/models/h3_adaln/h3_silu_temb_grid.safetensors" | sha256sum -c - && \
    curl -fSL "https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/red_superboy_on_city_roof.png" \
        -o /opt/workspace-internal/ComfyUI/input/red_superboy_on_city_roof.png && \
    curl -fSL "https://raw.githubusercontent.com/Comfy-Org/workflow_templates/refs/heads/main/input/mecha_dragon_lightning.png" \
        -o /opt/workspace-internal/ComfyUI/input/mecha_dragon_lightning.png

# Copy workflow(s), Vast.ai Supervisor/boot configs, Light Mode settings, and volume provisioning script
COPY workflows/*.json /opt/workspace-internal/ComfyUI/user/default/workflows/
COPY ROOT /
COPY scripts/vastai_provision.sh /usr/local/bin/vastai_provision.sh

RUN chmod +x \
        /opt/supervisor-scripts/comfyui.sh \
        /opt/supervisor-scripts/h3_provision.sh \
        /etc/vast_boot.d/05-comfyui-env.sh \
        /etc/vast_boot.d/50-sync-h3-assets.sh \
        /usr/local/bin/vastai_provision.sh && \
    if command -v env-hash >/dev/null 2>&1; then env-hash > /.env_hash; fi

EXPOSE 1111 8080 8188 8384 18188
