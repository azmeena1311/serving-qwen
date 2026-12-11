# Streamlit chat UI that talks to the vLLM server.
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY app.py .
# Run as a non-root user; Streamlit only needs a writable HOME (an emptyDir in Kubernetes).
RUN useradd --create-home --uid 10001 --user-group app
ENV HOME=/home/app
USER 10001
ENV VLLM_BASE_URL=http://vllm:8000/v1
EXPOSE 8501
CMD ["streamlit", "run", "app.py", "--server.address=0.0.0.0", "--server.port=8501", "--server.headless=true"]
