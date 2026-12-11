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

# Non-root user (uid 10001) for running the server. The vllm/vllm-openai image already has a
# `vllm` user, so use our own name; HOME stays /home/vllm, where the chart mounts an emptyDir for
# vLLM/torch caches. Done before the model download so a failure here is quick.
RUN if ! getent passwd 10001 >/dev/null; then \
      useradd --uid 10001 --no-user-group --gid users --no-create-home --home-dir /home/vllm qwen; \
    fi \
    && mkdir -p /home/vllm \
    && chown 10001:10001 /home/vllm

RUN python3 -c "import os; from huggingface_hub import snapshot_download; snapshot_download(os.environ['MODEL'])"

ENV HF_HUB_OFFLINE=1 \
    HOME=/home/vllm
USER 10001

EXPOSE 8000

# T4 has no bfloat16, so use float16. Extra `docker run ... <args>` go to `vllm serve`.
ENTRYPOINT ["sh", "-c", "exec vllm serve \"$MODEL\" --served-model-name qwen --host 0.0.0.0 --port 8000 --dtype float16 --gpu-memory-utilization \"$GPU_UTIL\" --max-model-len \"$MAX_MODEL_LEN\" \"$@\"", "--"]
