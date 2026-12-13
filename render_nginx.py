#!/usr/bin/env python3
"""Gera a configuração do nginx do Exaura a partir de variáveis de ambiente.

Uso:
    python3 render_nginx.py > /etc/nginx/conf.d/exaura.conf

O arquivo gerado contém a chave do gateway; grave-o com permissão 600.
"""
from __future__ import annotations

import os
import re
import sys

KEY_RE = re.compile(r"^[A-Za-z0-9._~-]{16,}$")

TEMPLATE = r"""# Gerado por render_nginx.py -- não edite manualmente.
limit_req_zone $binary_remote_addr zone=exaura_api:10m rate=15r/s;
limit_req_status 429;

map $http_authorization $exaura_bearer_ok {
    default 0;
    "~^[Bb]earer @@KEY_RE@@$" 1;
}
map $http_x_api_key $exaura_xkey_ok {
    default 0;
    "~^@@KEY_RE@@$" 1;
}
map "$exaura_bearer_ok$exaura_xkey_ok" $exaura_authorized {
    default 0;
    "10" 1;
    "01" 1;
    "11" 1;
}
map $http_upgrade $exaura_connection {
    default upgrade;
    ""      close;
}

server {
    listen @@PORT@@;
    server_name _;
    server_tokens off;
    client_max_body_size 10m;
    access_log /dev/stdout;
    error_log /dev/stderr warn;

    # Subrequisição interna: valida Authorization: Bearer <chave> ou x-api-key.
    # O auth_request roda na fase de acesso, depois do limit_req.
    location = /__auth {
        internal;
        if ($exaura_authorized = 0) {
            return 401;
        }
        return 204;
    }

    # O kllm 0.3.x não tem /health; /__relay/health responde 200 quando o
    # relay está de pé. A requisição chega de 127.0.0.1 sem cabeçalhos de proxy,
    # então o kllm a trata como local.
    location = /health {
        access_log off;
        proxy_pass http://127.0.0.1:@@KLLM_PORT@@/__relay/health;
        proxy_http_version 1.1;
        proxy_set_header Host 127.0.0.1:@@KLLM_PORT@@;
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Real-IP "";
        proxy_set_header X-Forwarded-Host "";
        proxy_set_header X-Forwarded-Proto "";
        proxy_set_header CF-Connecting-IP "";
        proxy_set_header True-Client-IP "";
        proxy_set_header Forwarded "";
        proxy_connect_timeout 2s;
        proxy_read_timeout 5s;
    }

    location = / {
        return 302 /admin;
    }

    location /v1/ {
        limit_req zone=exaura_api burst=30 nodelay;
        auth_request /__auth;
        proxy_pass http://127.0.0.1:@@ROUTER_PORT@@;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1800s;
        proxy_send_timeout 1800s;
    }

    # O MCP não passa pelo roteador Colab (workers Colab não expõem /mcp).
    # O Host público é preservado e liberado via admin_allowed_hosts; os
    # cabeçalhos de proxy são removidos para o kllm aceitar a conexão como
    # local, depois de o nginx já ter validado a chave.
    location /mcp {
        limit_req zone=exaura_api burst=20 nodelay;
        auth_request /__auth;
        proxy_pass http://127.0.0.1:@@KLLM_PORT@@;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header Authorization "";
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Real-IP "";
        proxy_set_header X-Forwarded-Host "";
        proxy_set_header X-Forwarded-Proto "";
        proxy_set_header X-Forwarded-Port "";
        proxy_set_header Forwarded "";
        proxy_set_header CF-Connecting-IP "";
        proxy_set_header CF-Ray "";
        proxy_set_header True-Client-IP "";
        proxy_set_header X-Client-IP "";
        proxy_set_header X-Envoy-External-Address "";
        proxy_set_header Via "";
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }

    location = /colab/register {
        limit_req zone=exaura_api burst=10 nodelay;
        auth_request /__auth;
        proxy_pass http://127.0.0.1:@@ROUTER_PORT@@;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }

    location /colab {
        auth_basic "Exaura Admin";
        auth_basic_user_file /etc/nginx/.htpasswd;
        limit_req zone=exaura_api burst=40 nodelay;
        proxy_pass http://127.0.0.1:@@ROUTER_PORT@@;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    }

    # Painel do kllm e assets. O Host público precisa estar em
    # admin_allowed_hosts no config.yaml do kllm (o start.sh faz isso).
    location / {
        auth_basic "Exaura Admin";
        auth_basic_user_file /etc/nginx/.htpasswd;
        limit_req zone=exaura_api burst=60 nodelay;
        proxy_pass http://127.0.0.1:@@KLLM_PORT@@;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header Authorization "";
        # Mantém o kllm "local" para o painel, mas preserva Origin/Host para
        # que o guard de CSRF/DNS-rebinding dele continue valendo.
        proxy_set_header X-Real-IP "";
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Forwarded-Host "";
        proxy_set_header X-Forwarded-Proto "";
        proxy_set_header X-Forwarded-Port "";
        proxy_set_header Forwarded "";
        proxy_set_header CF-Connecting-IP "";
        proxy_set_header CF-Ray "";
        proxy_set_header True-Client-IP "";
        proxy_set_header X-Client-IP "";
        proxy_set_header X-Envoy-External-Address "";
        proxy_set_header X-Railway-Edge "";
        proxy_set_header X-Railway-Request-Id "";
        proxy_set_header Via "";
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $exaura_connection;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
    }
}
"""


def _port(env, name: str, default: str) -> int:
    raw = str(env.get(name, default)).strip()
    if not raw.isdigit():
        raise SystemExit(f"{name} inválida: {raw!r}")
    value = int(raw)
    if not 1 <= value <= 65535:
        raise SystemExit(f"{name} fora do intervalo: {value}")
    return value


def render(env=None) -> str:
    env = os.environ if env is None else env
    port = _port(env, "PORT", "3000")
    kllm_port = _port(env, "KLLM_INTERNAL_PORT", "18080")
    router_port = _port(env, "ROUTER_PORT", "18081")
    key = str(env.get("KLLM_GATEWAY_KEY", "")).strip()

    if not KEY_RE.match(key):
        raise SystemExit(
            "KLLM_GATEWAY_KEY ausente ou inválida (use 16+ caracteres de [A-Za-z0-9._~-])"
        )
    if len({port, kllm_port, router_port}) != 3:
        raise SystemExit("PORT, KLLM_INTERNAL_PORT e ROUTER_PORT devem ser distintos")

    key_re = re.escape(key)
    return (
        TEMPLATE.replace("@@PORT@@", str(port))
        .replace("@@KLLM_PORT@@", str(kllm_port))
        .replace("@@ROUTER_PORT@@", str(router_port))
        .replace("@@KEY_RE@@", key_re)
    )


def main() -> None:
    sys.stdout.write(render())


if __name__ == "__main__":
    main()
