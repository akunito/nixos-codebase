# faster-whisper (CTranslate2, CUDA 12 + cuDNN 9) for subtitle generation on the NAS 3090 (system/app/whisper-subs.nix).
# Base pinned by digest, Python deps pinned to the versions measured working 2026-11-09..12 (av>=14 breaks faster-whisper 1.1.1:
# metadata_errors; 1.1.1 needs requests but does not declare it).
FROM nvidia/cuda:12.6.3-cudnn-runtime-ubuntu24.04@sha256:8aef630a54bc5c5146ae5ce68e6af5caa3df0fb690bb91544175c91f307e4356
RUN apt-get update && apt-get install -y --no-install-recommends python3 python3-venv ffmpeg && rm -rf /var/lib/apt/lists/* \
 && python3 -m venv /opt/v && /opt/v/bin/pip install --no-cache-dir faster-whisper==1.1.1 ctranslate2==4.8.5 av==13.1.0 requests==2.34.2 \
    tokenizers==0.23.3 onnxruntime==1.31.1 huggingface_hub==2.4.0 numpy==2.5.4
ENV PATH=/opt/v/bin:$PATH HF_HOME=/models HF_HUB_OFFLINE=1
