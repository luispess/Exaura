FROM python:3.12-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    curl \
    socat \
    && rm -rf /var/lib/apt/lists/*

RUN pip install --no-cache-dir kllm-gateway

WORKDIR /app
COPY start.sh /app/start.sh
RUN chmod +x /app/start.sh

CMD ["/app/start.sh"]
