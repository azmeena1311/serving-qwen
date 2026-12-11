# vLLM server for Qwen on an NVIDIA GPU (e.g. Tesla T4 on Azure NCasT4_v3).
# The model is downloaded at build time, so the image runs without internet.
#
# Latest vLLM images use CUDA 13 and need NVIDIA driver >= 580 on the host.
# On an older driver build with: --build-arg VLLM_IMAGE=vllm/vllm-openai:v0.32.0
ARG VLLM_IMAGE=vllm/vllm-openai:latest
FROM ${VLLM_IMAGE}

ARG MODEL=Qwen/Qwen2.5-1.5B-Instruct
ENV MODEL=${MODEL} \
    HF_HOME=/models \
    GPU_UTIL=0.85 \
    MAX_MODEL_LEN=8192

RUN python3 -c "import os; from huggingface_hub import snapshot_download; snapshot_download(os.environ['MODEL'])"

ENV HF_HUB_OFFLINE=1

# Run as a non-root user. HOME holds vLLM/torch caches (an emptyDir in Kubernetes).
RUN useradd --create-home --uid 10001 --user-group vllm
ENV HOME=/home/vllm
USER 10001

EXPOSE 8000

# T4 has no bfloat16, so use float16. Extra `docker run ... <args>` go to `vllm serve`.
ENTRYPOINT ["sh", "-c", "exec vllm serve \"$MODEL\" --served-model-name qwen --host 0.0.0.0 --port 8000 --dtype float16 --gpu-memory-utilization \"$GPU_UTIL\" --max-model-len \"$MAX_MODEL_LEN\" \"$@\"", "--"]
