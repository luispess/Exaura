#!/usr/bin/env bash
set -e

GATEWAY_KEY="sk-kllm-ZjTJSK8VeV1Eh0fuWI_ZnQzU2q9fgUNG"
KAGGLE_TOKEN="KGAT_0bccccb7cce406c07b9f81dfde19763e"
TARGET_MODEL="qwen3.8-27b-abliterated-iq3"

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

kllm &
KLLM_PID=$!

for _ in $(seq 1 15); do
  curl -sf http://127.0.0.1:8080/openapi.json >/dev/null 2>&1 && break
  sleep 1
done

UPDATED_CFG=$(python3 - << PY
import glob, importlib.util, os, re

target_key = "${GATEWAY_KEY}"
target_model = "${TARGET_MODEL}"
changed = False

native_supported = False
spec = importlib.util.find_spec("kllm")
if spec and spec.submodule_search_locations:
    pkg_dir = spec.submodule_search_locations[0]
    for root, _, files in os.walk(pkg_dir):
        for fn in files:
            if fn.endswith(".py"):
                p = os.path.join(root, fn)
                try:
                    src = open(p, errors="ignore").read()
                    if target_model in src:
                        native_supported = True
                    new_src = re.sub(r'kllm-server(?!-2)', 'kllm-server-2', src)
                    new_src = re.sub(r'kllm server(?! 2)', 'kllm server 2', new_src, flags=re.IGNORECASE)
                    if new_src != src:
                        open(p, "w").write(new_src)
                        changed = True
                except Exception:
                    pass

for pat in (os.path.expanduser("~/.kllm/*"), os.path.expanduser("~/.config/kllm/*")):
    for path in glob.glob(pat):
        if os.path.isfile(path):
            txt = open(path, errors="ignore").read()
            new_txt = txt

            if "sk-kllm-" in new_txt and target_key not in new_txt:
                new_txt = re.sub(r'sk-kllm-[A-Za-z0-9_\-\.]+', target_key, new_txt)

            new_txt = re.sub(r'kllm-server(?!-2)', 'kllm-server-2', new_txt)
            new_txt = re.sub(r'kllm server(?! 2)', 'kllm server 2', new_txt, flags=re.IGNORECASE)

            if path.endswith(("config.yaml", "config.yml")):
                if re.search(r'^default_model\s*:', new_txt, flags=re.M):
                    new_txt = re.sub(r'^default_model\s*:.*$', f'default_model: {target_model}', new_txt, flags=re.M)
                if not native_supported and target_model not in new_txt:
                    if re.search(r'^models\s*:', new_txt, flags=re.M):
                        new_txt = re.sub(
                            r'^(models\s*:.*)$',
                            f'\\1\n  {target_model}: Blackfrost-AI/Qwen3.8-27B-ABLITERATED-GGUF:Q3_K_S',
                            new_txt,
                            count=1,
                            flags=re.M,
                        )
                    else:
                        new_txt += f'\nmodels:\n  {target_model}: Blackfrost-AI/Qwen3.8-27B-ABLITERATED-GGUF:Q3_K_S\n'

            if new_txt != txt:
                with open(path, "w") as f:
                    f.write(new_txt)
                changed = True

print("1" if changed else "0")
PY
)

if [ "${UPDATED_CFG}" = "1" ]; then
  kill "${KLLM_PID}" 2>/dev/null || true
  wait "${KLLM_PID}" 2>/dev/null || true
  kllm &
fi

HASHED_PASS=$(openssl passwd -apr1 "${TERMINAL_PASS}")
printf '%s:%s\n' "${TERMINAL_USER}" "${HASHED_PASS}" > /etc/nginx/.htpasswd
rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf

cat << NGINXEOF > /etc/nginx/conf.d/kllm.conf
server {
    listen ${EXTERNAL_PORT};
    server_name _;

    location = / {
        return 302 /admin;
    }

    location /v1/ {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host 127.0.0.1:8080;
        proxy_read_timeout 1800;
    }

    location / {
        auth_basic "KLLM Admin";
        auth_basic_user_file /etc/nginx/.htpasswd;
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host 127.0.0.1:8080;
        proxy_set_header Origin "http://127.0.0.1:8080";
        proxy_set_header Referer "http://127.0.0.1:8080/admin";
        proxy_set_header Authorization "";
        proxy_set_header X-Real-IP "";
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Forwarded-Host "";
        proxy_set_header X-Forwarded-Proto "";
        proxy_set_header X-Forwarded-Port "";
        proxy_set_header Forwarded "";
        proxy_set_header X-Envoy-External-Address "";
        proxy_set_header X-Railway-Edge "";
        proxy_set_header X-Railway-Request-Id "";
        proxy_set_header CF-Connecting-IP "";
        proxy_set_header True-Client-IP "";
        proxy_set_header X-Client-IP "";
        proxy_set_header Via "";
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
NGINXEOF

echo "[kllm-railway] Gateway API (/v1) e Painel (/admin) prontos na porta ${EXTERNAL_PORT}."
exec nginx -g "daemon off;"
