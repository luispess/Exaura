#!/usr/bin/env bash
set -e

GATEWAY_KEY="sk-kllm-ZjTJSK8VeV1Eh0fuWI_ZnQzU2q9fgUNG"
KAGGLE_TOKEN="KGAT_7e9ec0e1b1bb689387b85d3ed40845f1"
TARGET_MODEL="qwen3.8-27b-abliterated-iq3"
SLUG_SUFFIX="$(date -u +%H%M%S)"
KERNEL_SLUG="kllm-ex-${SLUG_SUFFIX}"
KERNEL_TITLE="kllm ex ${SLUG_SUFFIX}"

export KAGGLE_API_TOKEN="${KAGGLE_TOKEN}"
export PYTHONWARNINGS="ignore::UserWarning"
mkdir -p "${HOME}/.kaggle"
printf '%s' "${KAGGLE_TOKEN}" > "${HOME}/.kaggle/access_token"
chmod 600 "${HOME}/.kaggle/access_token"

if [ -z "${TERMINAL_PASS}" ]; then
  echo "[ERRO] Defina TERMINAL_PASS nas Variables do Railway."
  exit 1
fi

TERMINAL_USER="${TERMINAL_USER:-admin}"
EXTERNAL_PORT="${PORT:-3000}"
if [ "${EXTERNAL_PORT}" = "8080" ] || [ "${EXTERNAL_PORT}" = "8081" ]; then
  EXTERNAL_PORT="3000"
fi

# 1. Instalar e configurar OpenCode no container do Railway
if ! command -v opencode >/dev/null 2>&1; then
  curl -fsSL https://opencode.ai/install | bash || npm install -g opencode-ai || true
fi
export PATH="${HOME}/.opencode/bin:${PATH}"

mkdir -p "${HOME}/.config/opencode"
cat << OCEOF > "${HOME}/.config/opencode/opencode.jsonc"
{
  "\$schema": "https://opencode.ai/config.json",
  "provider": {
    "kllm": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "kllm",
      "options": {
        "baseURL": "http://127.0.0.1:8081/v1",
        "apiKey": "${GATEWAY_KEY}"
      },
      "models": {
        "kllm": { "name": "kllm" },
        "${TARGET_MODEL}": { "name": "${TARGET_MODEL}" }
      }
    }
  },
  "mcp": {
    "kllm": {
      "type": "remote",
      "url": "http://127.0.0.1:8080/mcp",
      "headers": {
        "Authorization": "Bearer ${GATEWAY_KEY}"
      },
      "enabled": true
    }
  }
}
OCEOF

# 2. Subir o kllm
kllm &
KLLM_PID=$!

for _ in $(seq 1 15); do
  curl -sf http://127.0.0.1:8080/openapi.json >/dev/null 2>&1 && break
  sleep 1
done

UPDATED_CFG=$(python3 - << PY
import glob, importlib.util, os, re

target_key = "${GATEWAY_KEY}"
target_token = "${KAGGLE_TOKEN}"
target_model = "${TARGET_MODEL}"
k_slug = "${KERNEL_SLUG}"
k_title = "${KERNEL_TITLE}"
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
                    new_src = src.replace('"kllm-server"', f'"{k_slug}"').replace("'kllm-server'", f"'{k_slug}'")
                    new_src = new_src.replace('"kllm server"', f'"{k_title}"').replace("'kllm server'", f"'{k_title}'")
                    new_src = new_src.replace('"KLLM Server"', f'"{k_title}"').replace("'KLLM Server'", f"'{k_title}'")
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

            if "KGAT_" in new_txt and target_token not in new_txt:
                new_txt = re.sub(r'KGAT_[A-Za-z0-9_\-\.]+', target_token, new_txt)

            new_txt = new_txt.replace("kllm-server", k_slug)
            new_txt = re.sub(r'kllm server', k_title, new_txt, flags=re.IGNORECASE)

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

# 3. Subir roteador Colab + Kaggle
cat << PYEOF > /usr/local/bin/colab_router.py
#!/usr/bin/env python3
import json, os, time, urllib.error, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GATEWAY_KEY = "${GATEWAY_KEY}"
KLLM_LOCAL = "http://127.0.0.1:8080"
STATE_FILE = "/tmp/colab_state.json"

def load_state():
    if not os.path.exists(STATE_FILE):
        return {"url": "", "model": "", "updated_at": 0, "manual": False}
    try:
        with open(STATE_FILE) as f:
            return json.load(f)
    except Exception:
        return {"url": "", "model": "", "updated_at": 0, "manual": False}

def save_state(url, model="", manual=False):
    with open(STATE_FILE, "w") as f:
        json.dump({
            "url": url.strip().rstrip("/"),
            "model": model.strip(),
            "updated_at": time.time(),
            "manual": manual,
        }, f)

def active_colab_url():
    st = load_state()
    url = st.get("url", "")
    if not url:
        return None
    ttl = 14400 if st.get("manual") else 180
    if time.time() - st.get("updated_at", 0) > ttl:
        save_state("")
        return None
    return url

class RouterHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def _send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _check_key(self):
        auth = self.headers.get("Authorization", "")
        xkey = self.headers.get("x-api-key", "")
        return auth == f"Bearer {GATEWAY_KEY}" or xkey == GATEWAY_KEY

    def _forward(self, base_url):
        target = base_url + self.path
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length) if length > 0 else None
        headers = {}
        for k, v in self.headers.items():
            lk = k.lower()
            if lk not in ("host", "content-length", "transfer-encoding", "connection", "accept-encoding"):
                headers[k] = v
        headers["Accept-Encoding"] = "identity"
        req = urllib.request.Request(target, data=body, headers=headers, method=self.command)
        try:
            with urllib.request.urlopen(req, timeout=1800) as resp:
                self.send_response(resp.status)
                for k, v in resp.headers.items():
                    lk = k.lower()
                    if lk not in ("transfer-encoding", "connection", "content-length"):
                        self.send_header(k, v)
                self.send_header("Connection", "close")
                self.end_headers()
                while True:
                    chunk = resp.read(4096)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
                return True
        except urllib.error.HTTPError as e:
            err_body = e.read()
            self.send_response(e.code)
            self.send_header("Content-Type", e.headers.get("Content-Type", "application/json"))
            self.send_header("Content-Length", str(len(err_body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(err_body)
            return True
        except Exception:
            return False

    def _handle_all(self):
        if self.path == "/colab/register" and self.command == "POST":
            if not self._check_key():
                return self._send_json(401, {"error": "unauthorized"})
            length = int(self.headers.get("Content-Length", "0"))
            payload = json.loads(self.rfile.read(length) or b"{}")
            url = payload.get("url", "").strip()
            if not url.startswith("http"):
                return self._send_json(400, {"error": "invalid url"})
            save_state(url, payload.get("model", "colab-gpu"), bool(payload.get("manual", False)))
            return self._send_json(200, {"ok": True, "colab_url": url})

        if self.path == "/colab/clear" and self.command == "POST":
            save_state("")
            if "application/json" in self.headers.get("Accept", ""):
                return self._send_json(200, {"ok": True})
            self.send_response(302)
            self.send_header("Location", "/colab")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if self.path == "/colab/set" and self.command == "POST":
            length = int(self.headers.get("Content-Length", "0"))
            form = urllib.parse.parse_qs(self.rfile.read(length).decode())
            url = form.get("url", [""])[0].strip()
            if url.startswith("http"):
                save_state(url, "colab-manual", manual=True)
            self.send_response(302)
            self.send_header("Location", "/colab")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        if self.path in ("/colab", "/colab/") and self.command == "GET":
            c_url = active_colab_url()
            st = load_state()
            status_txt = f"ATIVO ({c_url})" if c_url else "INATIVO (usando Kaggle fallback)"
            color = "#22c55e" if c_url else "#eab308"
            html = f"""<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>Exaura Colab Bridge</title></head>
            <body style="background:#0f172a;color:#f8fafc;font-family:sans-serif;padding:20px;max-width:520px;margin:auto">
            <h2>Exaura — Ponte Google Colab</h2>
            <p>Backend atual: <strong style="color:{color}">{status_txt}</strong></p>
            <p style="font-size:13px;color:#94a3b8">Modelo Colab: {st.get("model") or "-"}</p>
            <form method="POST" action="/colab/set" style="margin-top:16px">
              <input name="url" placeholder="https://xxxx.trycloudflare.com" style="width:100%;padding:12px;border-radius:8px;border:1px solid #334155;background:#1e293b;color:#fff;box-sizing:border-box">
              <button type="submit" style="margin-top:10px;width:100%;padding:12px;border:none;border-radius:8px;background:#2563eb;color:#fff;font-weight:bold">Ativar URL do Colab</button>
            </form>
            <form method="POST" action="/colab/clear" style="margin-top:10px">
              <button type="submit" style="width:100%;padding:12px;border:1px solid #475569;border-radius:8px;background:transparent;color:#cbd5e1">Desativar Colab (Voltar para Kaggle)</button>
            </form>
            <p style="margin-top:20px"><a href="/admin" style="color:#38bdf8">← Voltar para /admin (Kaggle)</a></p>
            </body></html>""".encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(html)))
            self.end_headers()
            self.wfile.write(html)
            return

        c_url = active_colab_url()
        if c_url:
            if self._forward(c_url):
                return
            save_state("")

        if not self._forward(KLLM_LOCAL):
            self._send_json(502, {"error": "Nenhum worker Colab ou Kaggle disponivel"})

    do_GET = _handle_all
    do_POST = _handle_all
    do_PUT = _handle_all
    do_DELETE = _handle_all
    do_OPTIONS = _handle_all
    do_HEAD = _handle_all

if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 8081), RouterHandler).serve_forever()
PYEOF

chmod +x /usr/local/bin/colab_router.py
python3 /usr/local/bin/colab_router.py &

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
        proxy_pass http://127.0.0.1:8081;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_buffering off;
        proxy_read_timeout 1800;
    }

    location /mcp {
        proxy_pass http://127.0.0.1:8080;
        proxy_http_version 1.1;
        proxy_set_header Host 127.0.0.1:8080;
        proxy_buffering off;
    }

    location = /colab/register {
        proxy_pass http://127.0.0.1:8081;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
    }

    location /colab {
        auth_basic "KLLM Admin";
        auth_basic_user_file /etc/nginx/.htpasswd;
        proxy_pass http://127.0.0.1:8081;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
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

echo "[kllm-railway] Gateway (/v1), MCP (/mcp), OpenCode e Ponte Colab (/colab) prontos na porta ${EXTERNAL_PORT}."
exec nginx -g "daemon off;"
