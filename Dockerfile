FROM python:3.12-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    curl \
    ca-certificates \
    gnupg \
    tmux \
    nginx \
    openssl \
    supervisor \
    && mkdir -p /etc/apt/keyrings \
    && curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg \
    && echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main" > /etc/apt/sources.list.d/nodesource.list \
    && apt-get update && apt-get install -y --no-install-recommends nodejs \
    && rm -rf /var/lib/apt/lists/*

RUN ARCH=$(uname -m) && \
    curl -fsSL "https://github.com/tsl0922/ttyd/releases/latest/download/ttyd.${ARCH}" -o /usr/local/bin/ttyd && \
    chmod +x /usr/local/bin/ttyd

# Fixa a versão do kllm: a configuração gerada usa chaves que existem nesta versão.
RUN pip install --no-cache-dir kllm-gateway==0.3.6 && \
    npm install -g @anthropic-ai/claude-code

ENV PYTHONUNBUFFERED=1
WORKDIR /workspace

COPY start.sh /app/start.sh
COPY colab_router.py /app/colab_router.py
COPY render_nginx.py /app/render_nginx.py
RUN chmod +x /app/start.sh /app/colab_router.py /app/render_nginx.py

CMD ["/app/start.sh"]
