import gzip
import json
import os
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KLLM_UPSTREAM = os.environ.get("KLLM_INTERNAL_URL", "http://127.0.0.1:8000").rstrip("/")
OPENCODE_BASE = "https://opencode.ai/zen/v1"
OPENCODE_KEY = os.environ.get("OPENCODE_API_KEY", "public")
BRIDGE_PORT = int(os.environ.get("BRIDGE_PORT", "8090"))

STATIC_FREE_MODELS = [
    "opencode/big-pickle",
    "opencode/deepseek-v4.1-flash-free",
    "opencode/flint-v1.1-free",
    "opencode/hy4-flash-free",
    "opencode/iceman-free",
    "opencode/mimo-v2.6-flash-free",
    "opencode/muse-ember-1.1-free",
    "opencode/nemotron-3.5-lightning-free",
    "opencode/nemotron-3.5-super-vl-free",
    "opencode/subq-savant-1.4-free",
    "opencode/tidepool-alpha-free",
]

_cache = {"ts": 0, "models": []}


def get_opencode_free_models():
    now = time.time()
    if _cache["models"] and (now - _cache["ts"] < 300):
        return _cache["models"]

    found = set(STATIC_FREE_MODELS)
    try:
        req = urllib.request.Request(
            f"{OPENCODE_BASE}/models",
            headers={"Authorization": f"Bearer {OPENCODE_KEY}", "User-Agent": "Exaura-Gateway/1.0"},
        )
        with urllib.request.urlopen(req, timeout=6) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
            for item in payload.get("data", []):
                mid = item.get("id", "")
                if mid.endswith("-free") or mid == "big-pickle":
                    found.add(mid if mid.startswith("opencode/") else f"opencode/{mid}")
    except Exception:
        pass

    result = [
        {
            "id": m,
            "object": "model",
            "created": 1735689600,
            "owned_by": "opencode-zen-free",
        }
        for m in sorted(found)
    ]
    _cache["ts"] = now
    _cache["models"] = result
    return result


def is_opencode_model(model_name: str) -> bool:
    if not model_name:
        return False
    clean = model_name.removeprefix("opencode/")
    return model_name.startswith("opencode/") or clean.endswith("-free") or clean == "big-pickle"


def inject_admin_panel(html: str) -> str:
    models = get_opencode_free_models()
    items_html = "".join(
        f"""
        <div style="display:flex;justify-content:space-between;align-items:center;padding:8px 12px;margin:6px 0;background:#161b22;border:1px solid #30363d;border-radius:6px;font-family:monospace;font-size:13px;">
          <span style="color:#58a6ff;">{m['id']}</span>
          <div>
            <span style="background:#238636;color:#fff;padding:2px 8px;border-radius:12px;font-size:11px;margin-right:8px;">FREE • $0.00</span>
            <button onclick="navigator.clipboard.writeText('{m['id']}');this.innerText='Copiado!';setTimeout(()=>this.innerText='Copiar ID',1200)" style="background:#21262d;color:#c9d1d9;border:1px solid #30363d;border-radius:4px;padding:3px 8px;cursor:pointer;font-size:11px;">Copiar ID</button>
          </div>
        </div>
        """
        for m in models
    )

    widget = f"""
    <div id="exaura-opencode-panel" style="max-width:960px;margin:24px auto;padding:18px;background:#0d1117;border:1px solid #30363d;border-radius:10px;color:#c9d1d9;font-family:sans-serif;">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px;border-bottom:1px solid #21262d;padding-bottom:10px;">
        <div>
          <h3 style="margin:0;color:#f0f6fc;font-size:16px;">OpenCode Zen — Modelos Gratuitos Integrados ({len(models)})</h3>
          <small style="color:#8b949e;">Roteamento automático via Exaura (/v1/chat/completions) • Sem consumo de GPU Kaggle</small>
        </div>
        <span style="background:#1f6feb;color:#fff;padding:4px 10px;border-radius:6px;font-size:12px;font-weight:bold;">ATIVO</span>
      </div>
      {items_html}
    </div>
    """
    if "</body>" in html:
        return html.replace("</body>", f"{widget}</body>")
    return html + widget


class ExauraBridgeHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format, *args):
        return

    def _read_body(self):
        length = int(self.headers.get("Content-Length", 0))
        return self.rfile.read(length) if length > 0 else b""

    def _forward_headers(self):
        skip = {"host", "content-length", "connection", "accept-encoding"}
        return {k: v for k, v in self.headers.items() if k.lower() not in skip}

    def do_GET(self):
        if self.path.rstrip("/") == "/v1/models":
            self._handle_models()
        else:
            self._proxy_to_kllm(b"")

    def do_POST(self):
        body = self._read_body()
        if self.path.rstrip("/") == "/v1/chat/completions":
            try:
                data = json.loads(body.decode("utf-8"))
                model_name = data.get("model", "")
                if is_opencode_model(model_name):
                    self._handle_opencode_chat(data)
                    return
            except Exception:
                pass
        self._proxy_to_kllm(body)

    def do_DELETE(self):
        self._proxy_to_kllm(self._read_body())

    def do_PUT(self):
        self._proxy_to_kllm(self._read_body())

    def _handle_models(self):
        combined = []
        try:
            req = urllib.request.Request(
                f"{KLLM_UPSTREAM}/v1/models",
                headers=self._forward_headers(),
            )
            with urllib.request.urlopen(req, timeout=8) as resp:
                kllm_data = json.loads(resp.read().decode("utf-8"))
                combined.extend(kllm_data.get("data", []))
        except Exception:
            pass

        combined.extend(get_opencode_free_models())
        out = json.dumps({"object": "list", "data": combined}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    def _handle_opencode_chat(self, data: dict):
        gateway_key = (
            os.environ.get("KLLM_API_KEY")
            or os.environ.get("GATEWAY_API_KEY")
            or os.environ.get("API_KEY")
        )
        if gateway_key:
            auth = self.headers.get("Authorization", "")
            if auth != f"Bearer {gateway_key}":
                err = json.dumps({
                    "error": {
                        "message": "kllm: missing or invalid API key (send Authorization: Bearer <gateway_api_key>)",
                        "type": "authentication_error",
                    }
                }).encode("utf-8")
                self.send_response(401)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(err)))
                self.end_headers()
                self.wfile.write(err)
                return

        data["model"] = data.get("model", "").removeprefix("opencode/")
        is_stream = bool(data.get("stream", False))
        payload = json.dumps(data).encode("utf-8")

        req = urllib.request.Request(
            f"{OPENCODE_BASE}/chat/completions",
            data=payload,
            method="POST",
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {OPENCODE_KEY}",
                "User-Agent": "Exaura-Gateway/1.0",
            },
        )
        try:
            resp = urllib.request.urlopen(req, timeout=120)
            self.send_response(resp.status)
            ctype = resp.headers.get("Content-Type", "application/json")
            self.send_header("Content-Type", ctype)
            if is_stream:
                self.send_header("Cache-Control", "no-cache")
                self.send_header("Connection", "close")
                self.end_headers()
                while True:
                    chunk = resp.read(512)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
            else:
                raw = resp.read()
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
        except urllib.error.HTTPError as e:
            err_body = e.read()
            self.send_response(e.code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(err_body)))
            self.end_headers()
            self.wfile.write(err_body)
        except Exception as e:
            err_body = json.dumps({"error": {"message": f"OpenCode upstream error: {e}"}}).encode("utf-8")
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(err_body)))
            self.end_headers()
            self.wfile.write(err_body)

    def _proxy_to_kllm(self, body: bytes):
        target = f"{KLLM_UPSTREAM}{self.path}"
        req = urllib.request.Request(
            target,
            data=body if self.command in ("POST", "PUT", "PATCH") else None,
            method=self.command,
            headers=self._forward_headers(),
        )
        try:
            resp = urllib.request.urlopen(req, timeout=120)
            raw = resp.read()
            ctype = resp.headers.get("Content-Type", "")

            if self.path.startswith("/admin") and "text/html" in ctype:
                if resp.headers.get("Content-Encoding") == "gzip":
                    raw = gzip.decompress(raw)
                html = inject_admin_panel(raw.decode("utf-8", errors="replace"))
                raw = html.encode("utf-8")

            self.send_response(resp.status)
            for k, v in resp.headers.items():
                if k.lower() not in ("transfer-encoding", "content-length", "content-encoding", "connection"):
                    self.send_header(k, v)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        except urllib.error.HTTPError as e:
            err_body = e.read()
            self.send_response(e.code)
            self.send_header("Content-Type", e.headers.get("Content-Type", "application/json"))
            self.send_header("Content-Length", str(len(err_body)))
            self.end_headers()
            self.wfile.write(err_body)
        except Exception as e:
            err_body = json.dumps({"error": {"message": f"kllm upstream error: {e}"}}).encode("utf-8")
            self.send_response(502)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(err_body)))
            self.end_headers()
            self.wfile.write(err_body)


if __name__ == "__main__":
    print(f"[Exaura Bridge] Listening on 0.0.0.0:{BRIDGE_PORT} -> kllm at {KLLM_UPSTREAM}")
    server = ThreadingHTTPServer(("0.0.0.0", BRIDGE_PORT), ExauraBridgeHandler)
    server.serve_forever()
