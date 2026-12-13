#!/usr/bin/env bash
set -Eeuo pipefail

log() { printf '[exaura] %s\n' "$*"; }
die() { printf '[exaura] ERRO: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Segredos obrigatórios (nunca coloque valores reais neste arquivo)
# ---------------------------------------------------------------------------
KAGGLE_API_TOKEN="${KAGGLE_API_TOKEN:-${KAGGLE_TOKEN:-}}"
KLLM_GATEWAY_KEY="${KLLM_GATEWAY_KEY:-${KLLM_API_KEY:-${GATEWAY_API_KEY:-${GATEWAY_KEY:-}}}}"
TERMINAL_PASS="${TERMINAL_PASS:-}"

# Normaliza apenas espaços/quebras de linha acidentais vindos do painel.
KAGGLE_API_TOKEN="$(printf '%s' "$KAGGLE_API_TOKEN" | tr -d '\r\n')"
KLLM_GATEWAY_KEY="$(printf '%s' "$KLLM_GATEWAY_KEY" | tr -d '[:space:]')"

[ -n "$KAGGLE_API_TOKEN" ] || die "defina KAGGLE_API_TOKEN nas Variables do Railway"
[ -n "$KLLM_GATEWAY_KEY" ] || die "defina KLLM_GATEWAY_KEY nas Variables do Railway"
[ -n "$TERMINAL_PASS" ] || die "defina TERMINAL_PASS nas Variables do Railway"

[[ "$KAGGLE_API_TOKEN" == KGAT_* ]] || die "KAGGLE_API_TOKEN inválido (esperado KGAT_...)"
[[ "$KAGGLE_API_TOKEN" != *[[:space:]]* ]] || die "KAGGLE_API_TOKEN contém espaços"
[[ "$KLLM_GATEWAY_KEY" =~ ^[A-Za-z0-9._~-]{16,}$ ]] || die \
  "KLLM_GATEWAY_KEY deve ter 16+ caracteres de [A-Za-z0-9._~-] (ex.: openssl rand -hex 32)"
[[ "$TERMINAL_PASS" != *$'\n'* ]] || die "TERMINAL_PASS não pode conter quebra de linha"

# ---------------------------------------------------------------------------
# Portas e parâmetros
# ---------------------------------------------------------------------------
export HOME="${HOME:-/root}"
export PYTHONUNBUFFERED=1
export KLLM_ROOT="${KLLM_ROOT:-$HOME/.config/kllm}"

EXTERNAL_PORT="${PORT:-3000}"
KLLM_INTERNAL_PORT="${KLLM_INTERNAL_PORT:-18080}"
ROUTER_PORT="${ROUTER_PORT:-18081}"

validate_port() {
  [[ "$1" =~ ^[0-9]+$ ]] || die "porta inválida: $1"
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || die "porta fora do intervalo: $1"
}
validate_port "$EXTERNAL_PORT"
validate_port "$KLLM_INTERNAL_PORT"
validate_port "$ROUTER_PORT"
[ "$EXTERNAL_PORT" != "$KLLM_INTERNAL_PORT" ] || die "PORT e KLLM_INTERNAL_PORT devem ser distintas"
[ "$EXTERNAL_PORT" != "$ROUTER_PORT" ] || die "PORT e ROUTER_PORT devem ser distintas"
[ "$KLLM_INTERNAL_PORT" != "$ROUTER_PORT" ] || die "KLLM_INTERNAL_PORT e ROUTER_PORT devem ser distintas"

EXAURA_MODEL="${EXAURA_MODEL:-qwen3.8-27b-abliterated-iq3}"
EXAURA_KERNEL_SLUG="${EXAURA_KERNEL_SLUG:-exaura}"
COLAB_ALLOWED_HOSTS="${COLAB_ALLOWED_HOSTS:-}"
COLAB_UPSTREAM_KEY="${COLAB_UPSTREAM_KEY:-}"
PUBLIC_HOST="${EXAURA_PUBLIC_HOST:-${RAILWAY_PUBLIC_DOMAIN:-}}"
PUBLIC_HOST="${PUBLIC_HOST#http://}"
PUBLIC_HOST="${PUBLIC_HOST#https://}"
PUBLIC_HOST="${PUBLIC_HOST%%/*}"
if [[ "$PUBLIC_HOST" =~ ^([^:]+):[0-9]+$ ]]; then
  PUBLIC_HOST="${BASH_REMATCH[1]}"
fi

[[ "$EXAURA_MODEL" =~ ^[A-Za-z0-9._-]+$ ]] || die "EXAURA_MODEL inválido"
[[ "$EXAURA_KERNEL_SLUG" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die \
  "EXAURA_KERNEL_SLUG inválido (use letras minúsculas, números e hífen)"
[[ "$PUBLIC_HOST" =~ ^[A-Za-z0-9.:-]*$ ]] || die "EXAURA_PUBLIC_HOST inválido"
[[ "$COLAB_ALLOWED_HOSTS" =~ ^[A-Za-z0-9.*,_-]*$ ]] || die "COLAB_ALLOWED_HOSTS inválido"
[[ "$COLAB_UPSTREAM_KEY" =~ ^[A-Za-z0-9._~-]*$ ]] || die "COLAB_UPSTREAM_KEY inválido"

KLLM_BIN="$(command -v kllm || true)"
SUPERVISORD_BIN="$(command -v supervisord || true)"
PYTHON_BIN="$(command -v python3 || true)"
NGINX_BIN="$(command -v nginx || true)"
[ -n "$KLLM_BIN" ] || die "kllm não encontrado no PATH"
[ -n "$SUPERVISORD_BIN" ] || die "supervisord não encontrado (instale o pacote supervisor)"
[ -n "$PYTHON_BIN" ] || die "python3 não encontrado"
[ -n "$NGINX_BIN" ] || die "nginx não encontrado"

KLLM_CONFIG="$KLLM_ROOT/config.yaml"

log "modelo=$EXAURA_MODEL kernel=$EXAURA_KERNEL_SLUG porta=$EXTERNAL_PORT"
[ -n "$PUBLIC_HOST" ] || log \
  "aviso: EXAURA_PUBLIC_HOST/RAILWAY_PUBLIC_DOMAIN vazio; o /admin pode recusar o Host público"
[ -n "$COLAB_ALLOWED_HOSTS" ] || log \
  "aviso: COLAB_ALLOWED_HOSTS vazio; o registro de workers Colab está desativado"

# ---------------------------------------------------------------------------
# Token do Kaggle
# ---------------------------------------------------------------------------
install -d -m 700 "$HOME/.kaggle"
umask 077
printf '%s' "$KAGGLE_API_TOKEN" > "$HOME/.kaggle/access_token"
chmod 600 "$HOME/.kaggle/access_token"
umask 022

# ---------------------------------------------------------------------------
# OpenCode (opcional; o gateway não depende dele)
# ---------------------------------------------------------------------------
if ! command -v opencode >/dev/null 2>&1; then
  log "instalando OpenCode..."
  curl -fsSL https://opencode.ai/install | bash || npm install -g opencode-ai || true
fi
export PATH="$HOME/.opencode/bin:$PATH"
if command -v opencode >/dev/null 2>&1; then
  install -d -m 700 "$HOME/.config/opencode"
  "$PYTHON_BIN" - "$KLLM_GATEWAY_KEY" "$ROUTER_PORT" "$KLLM_INTERNAL_PORT" \
    "$EXAURA_MODEL" "$HOME/.config/opencode/opencode.jsonc" <<'PY'
import json
import sys

key, router_port, kllm_port, model, path = sys.argv[1:6]
cfg = {
    "$schema": "https://opencode.ai/config.json",
    "provider": {
        "kllm": {
            "npm": "@ai-sdk/openai-compatible",
            "name": "kllm",
            "options": {
                "baseURL": f"http://127.0.0.1:{router_port}/v1",
                "apiKey": key,
            },
            "models": {
                "kllm": {"name": "kllm"},
                model: {"name": model},
            },
        }
    },
    "mcp": {
        "kllm": {
            "type": "remote",
            "url": f"http://127.0.0.1:{kllm_port}/mcp",
            "headers": {"Authorization": f"Bearer {key}"},
            "enabled": True,
        }
    },
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
PY
  chmod 600 "$HOME/.config/opencode/opencode.jsonc"
else
  log "aviso: OpenCode não instalado; seguindo sem ele"
fi

# ---------------------------------------------------------------------------
# kllm
# ---------------------------------------------------------------------------
if [ ! -f "$KLLM_CONFIG" ]; then
  log "criando configuração do kllm..."
  if ! "$KLLM_BIN" init --non-interactive \
      --account "kg1=$HOME/.kaggle/access_token" \
      --api-key "$KLLM_GATEWAY_KEY" \
      --no-gist --no-network; then
    log "kllm init falhou; tentando bootstrap via 'kllm serve'..."
    "$KLLM_BIN" serve --no-browser >/tmp/kllm-bootstrap.log 2>&1 &
    boot_pid=$!
    for _ in $(seq 1 45); do
      [ -f "$KLLM_CONFIG" ] && break
      sleep 1
    done
    kill "$boot_pid" 2>/dev/null || true
    wait "$boot_pid" 2>/dev/null || true
    pkill -f "kllm serve --no-browser" 2>/dev/null || true
  fi
fi
[ -f "$KLLM_CONFIG" ] || die \
  "não foi possível criar $KLLM_CONFIG; veja /tmp/kllm-bootstrap.log"

# Usa as chaves suportadas pelo kllm em vez de reescrever site-packages.
"$PYTHON_BIN" - "$KLLM_GATEWAY_KEY" "$KLLM_INTERNAL_PORT" "$EXAURA_MODEL" \
  "$EXAURA_KERNEL_SLUG" "$PUBLIC_HOST" <<'PY'
import sys

import yaml
from gateway import common

key, port, model, slug, public_host = sys.argv[1:6]
path = common.CONFIG_FILE
with open(path, encoding="utf-8") as fh:
    cfg = yaml.safe_load(fh) or {}

cfg["gateway_api_key"] = key
cfg["relay_host"] = "127.0.0.1"
cfg["relay_port"] = int(port)
cfg["webui_port"] = int(port) + 2
cfg["default_model"] = model
cfg["kernel_slug"] = slug
cfg.pop("models", None)
if public_host:
    cfg["admin_allowed_hosts"] = [public_host]
else:
    cfg.pop("admin_allowed_hosts", None)

with open(path, "w", encoding="utf-8") as fh:
    yaml.safe_dump(cfg, fh, sort_keys=False, allow_unicode=True)
path.chmod(0o600)
print(f"[exaura] config do kllm atualizada: {path}")
PY

# ---------------------------------------------------------------------------
# nginx
# ---------------------------------------------------------------------------
HASHED_PASS="$(openssl passwd -6 "$TERMINAL_PASS" 2>/dev/null || openssl passwd -apr1 "$TERMINAL_PASS")"
umask 077
printf '%s:%s\n' "${TERMINAL_USER:-admin}" "$HASHED_PASS" > /etc/nginx/.htpasswd
# O master do nginx roda como root, mas os workers rodam como www-data.
chown root:www-data /etc/nginx/.htpasswd 2>/dev/null || true
chmod 640 /etc/nginx/.htpasswd

rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf
PORT="$EXTERNAL_PORT" \
KLLM_INTERNAL_PORT="$KLLM_INTERNAL_PORT" \
ROUTER_PORT="$ROUTER_PORT" \
KLLM_GATEWAY_KEY="$KLLM_GATEWAY_KEY" \
  "$PYTHON_BIN" /app/render_nginx.py > /etc/nginx/conf.d/exaura.conf
chmod 600 /etc/nginx/conf.d/exaura.conf
umask 022

# ---------------------------------------------------------------------------
# Supervisor: mantém kllm, roteador e nginx vivos e propaga SIGTERM
# ---------------------------------------------------------------------------
cat > /etc/supervisor/exaura.conf <<SUPEOF
[supervisord]
nodaemon=true
logfile=/dev/stdout
logfile_maxbytes=0
pidfile=/tmp/supervisord.pid
childlogdir=/tmp
user=root

[program:kllm]
command=$KLLM_BIN serve --no-browser
directory=/workspace
autostart=true
autorestart=true
startsecs=5
startretries=10
stopasgroup=true
killasgroup=true
stopsignal=TERM
stopwaitsecs=30
environment=HOME="$HOME",PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",KLLM_ROOT="$KLLM_ROOT",KLLM_RELAY="http://127.0.0.1:${KLLM_INTERNAL_PORT}",PYTHONUNBUFFERED="1"
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=10

[program:router]
command=$PYTHON_BIN /app/colab_router.py
directory=/app
autostart=true
autorestart=true
startsecs=2
startretries=10
stopasgroup=true
killasgroup=true
stopsignal=TERM
stopwaitsecs=10
environment=HOME="$HOME",PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",KLLM_GATEWAY_KEY="$KLLM_GATEWAY_KEY",KLLM_INTERNAL_URL="http://127.0.0.1:${KLLM_INTERNAL_PORT}",ROUTER_PORT="$ROUTER_PORT",COLAB_ALLOWED_HOSTS="$COLAB_ALLOWED_HOSTS",COLAB_UPSTREAM_KEY="$COLAB_UPSTREAM_KEY",PYTHONUNBUFFERED="1"
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=20

[program:nginx]
command=$NGINX_BIN -g "daemon off;"
directory=/app
autostart=true
autorestart=true
startsecs=2
startretries=10
stopasgroup=true
killasgroup=true
stopsignal=TERM
stopwaitsecs=10
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
priority=30
SUPEOF
chmod 600 /etc/supervisor/exaura.conf

log "iniciando supervisor..."
exec "$SUPERVISORD_BIN" -n -c /etc/supervisor/exaura.conf
