#!/usr/bin/env bash
set -e

mkdir -p "${HOME}/.kaggle"

if [ -n "${KAGGLE_API_TOKEN}" ]; then
  printf '%s' "${KAGGLE_API_TOKEN}" > "${HOME}/.kaggle/access_token"
  chmod 600 "${HOME}/.kaggle/access_token"
else
  echo "[ERRO] Defina KAGGLE_API_TOKEN nas Variables do Railway."
  exit 1
fi

if [ -z "${TERMINAL_PASS}" ]; then
  echo "[ERRO] Defina TERMINAL_PASS nas Variables do Railway para proteger o acesso web."
  exit 1
fi

TERMINAL_USER="${TERMINAL_USER:-admin}"
EXTERNAL_PORT="${PORT:-3000}"
if [ "${EXTERNAL_PORT}" = "8080" ]; then
  EXTERNAL_PORT="3000"
fi

echo "[kllm-railway] Iniciando kllm-gateway em 127.0.0.1:8080..."
kllm &
KLLM_PID=$!

GATEWAY_KEY=""
for _ in $(seq 1 15); do
  GATEWAY_KEY=$(python3 - << 'PY'
import glob, os, re
for pat in (os.path.expanduser("~/.kllm/*"), os.path.expanduser("~/.config/kllm/*")):
    for path in glob.glob(pat):
        if os.path.isfile(path):
            txt = open(path, errors="ignore").read()
            m = re.search(r'gateway_api_key["\']?\s*[:=]\s*["\']?([A-Za-z0-9_\-\.]+)', txt)
            if m:
                print(m.group(1))
                raise SystemExit(0)
PY
)
  [ -n "${GATEWAY_KEY}" ] && break
  sleep 1
done

if [ -z "${GATEWAY_KEY}" ]; then
  echo "[ERRO] Não foi possível obter a gateway_api_key do kllm."
  exit 1
fi

export ANTHROPIC_BASE_URL="http://127.0.0.1:8080"
export ANTHROPIC_API_KEY="${GATEWAY_KEY}"
export ANTHROPIC_AUTH_TOKEN="${GATEWAY_KEY}"

cat << ENVEOF > /etc/profile.d/kllm.sh
export ANTHROPIC_BASE_URL="http://127.0.0.1:8080"
export ANTHROPIC_API_KEY="${GATEWAY_KEY}"
export ANTHROPIC_AUTH_TOKEN="${GATEWAY_KEY}"
ENVEOF

printf '{"hasCompletedOnboarding": true, "theme": "dark", "projects": {"/workspace": {"hasTrustDialogAccepted": true}}}\n' > "${HOME}/.claude.json"

cat << 'RUNEOF' > /usr/local/bin/run-claude
#!/usr/bin/env bash
source /etc/profile.d/kllm.sh
cd /workspace
claude --model qwen3.8-27b-abliterated-iq3 || true
exec bash
RUNEOF
chmod +x /usr/local/bin/run-claude

tmux new-session -d -s claude /usr/local/bin/run-claude

echo "[kllm-railway] Terminal web pronto na porta ${EXTERNAL_PORT} (usuário: ${TERMINAL_USER})."
exec ttyd -W -p "${EXTERNAL_PORT}" -c "${TERMINAL_USER}:${TERMINAL_PASS}" tmux new-session -A -s claude
