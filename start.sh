#!/usr/bin/env bash
set -e

GATEWAY_KEY="sk-kllm-ZjTJSK8VeV1Eh0fuWI_ZnQzU2q9fgUNG"
KAGGLE_TOKEN="KGAT_0bccccb7cce406c07b9f81dfde19763e"

export KAGGLE_API_TOKEN="${KAGGLE_TOKEN}"
mkdir -p "${HOME}/.kaggle"
printf '%s' "${KAGGLE_TOKEN}" > "${HOME}/.kaggle/access_token"
chmod 600 "${HOME}/.kaggle/access_token"

if [ -z "${TERMINAL_PASS}" ]; then
  echo "[ERRO] Defina TERMINAL_PASS nas Variables do Railway."
  exit 1
fi

TERMINAL_USER="${TERMINAL_USER:-admin}"
EXTERNAL_PORT="${PORT:-3000}"
if [ "${EXTERNAL_PORT}" = "8080" ]; then
  EXTERNAL_PORT="3000"
fi

echo "[kllm-railway] Inicializando kllm-gateway..."
kllm &
KLLM_PID=$!
sleep 3

# Mantém a gateway_api_key fixa entre redeploys
UPDATED_KEY=$(python3 - << PY
import glob, os, re
target = "${GATEWAY_KEY}"
changed = False
for pat in (os.path.expanduser("~/.kllm/*"), os.path.expanduser("~/.config/kllm/*")):
    for path in glob.glob(pat):
        if os.path.isfile(path):
            txt = open(path, errors="ignore").read()
            if "sk-kllm-" in txt and target not in txt:
                new_txt = re.sub(r'sk-kllm-[A-Za-z0-9_\-\.]+', target, txt)
                with open(path, "w") as f:
                    f.write(new_txt)
                changed = True
print("1" if changed else "0")
PY
)

if [ "${UPDATED_KEY}" = "1" ]; then
  kill "${KLLM_PID}" 2>/dev/null || true
  wait "${KLLM_PID}" 2>/dev/null || true
  kllm &
  KLLM_PID=$!
  sleep 2
fi

# Registra o token KGAT automaticamente na API local do painel /admin
python3 - << PY
import json, urllib.request
token = "${KAGGLE_TOKEN}"
base = "http://127.0.0.1:8080"
try:
    spec = json.loads(urllib.request.urlopen(base + "/openapi.json", timeout=3).read().decode())
    for path, methods in spec.get("paths", {}).items():
        if "post" in methods and any(k in path.lower() for k in ("account", "kaggle", "token", "auth")):
            for field in ("token", "api_token", "key", "access_token", "credential"):
                try:
                    req = urllib.request.Request(
                        base + path,
                        data=json.dumps({field: token}).encode(),
                        headers={"Content-Type": "application/json"},
                        method="POST",
                    )
                    urllib.request.urlopen(req, timeout=3)
                    break
                except Exception:
                    pass
except Exception:
    pass
PY

nohup cloudflared tunnel --url http://127.0.0.1:8080 > /tmp/cf.log 2>&1 &
ADMIN_URL=""
for _ in $(seq 1 15); do
  BASE_CF=$(grep -o 'https://[^ ]*trycloudflare.com' /tmp/cf.log | head -n1 || true)
  if [ -n "${BASE_CF}" ]; then
    ADMIN_URL="${BASE_CF}/admin"
    break
  fi
  sleep 1
done
echo "${ADMIN_URL:-Aguardando link do tunel...}" > /tmp/admin_url.txt
echo "[kllm-railway] PAINEL ADMIN: ${ADMIN_URL}"

cat << ENVEOF > /etc/profile.d/kllm.sh
export KAGGLE_API_TOKEN="${KAGGLE_TOKEN}"
export ANTHROPIC_BASE_URL="http://127.0.0.1:8080"
export ANTHROPIC_API_KEY="${GATEWAY_KEY}"
export ANTHROPIC_AUTH_TOKEN="${GATEWAY_KEY}"
ENVEOF

printf '{"hasCompletedOnboarding": true, "theme": "dark", "projects": {"/workspace": {"hasTrustDialogAccepted": true}}}\n' > "${HOME}/.claude.json"

cat << 'RUNEOF' > /usr/local/bin/run-claude
#!/usr/bin/env bash
source /etc/profile.d/kllm.sh
cd /workspace
echo "=========================================="
echo "PAINEL KLLM: $(cat /tmp/admin_url.txt)"
echo "=========================================="
claude-kllm --model qwen3.8-27b-abliterated || claude --model qwen3.8-27b-abliterated || true
exec bash
RUNEOF
chmod +x /usr/local/bin/run-claude

tmux new-session -d -s claude /usr/local/bin/run-claude
exec ttyd -W -p "${EXTERNAL_PORT}" -c "${TERMINAL_USER}:${TERMINAL_PASS}" tmux new-session -A -s claude
