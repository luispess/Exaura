#!/usr/bin/env python3
"""Ponte Colab do Exaura.

Roteador local que encaminha /v1/* para um worker Colab registrado e usa o
kllm local como fallback.

Medidas de segurança:
- só aceita URLs https cujo host esteja em COLAB_ALLOWED_HOSTS;
- resolve o DNS e recusa IPs não públicos (loopback, privados, link-local);
- não segue redirects;
- não encaminha Authorization/x-api-key/cookies do cliente para o Colab;
- usa COLAB_UPSTREAM_KEY (opcional) como credencial do worker;
- páginas administrativas com token CSRF e HTML escapado.
"""
from __future__ import annotations

import hmac
import html
import ipaddress
import json
import os
import secrets
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

GATEWAY_KEY = os.environ.get("KLLM_GATEWAY_KEY", "").strip()
KLLM_INTERNAL_URL = os.environ.get("KLLM_INTERNAL_URL", "http://127.0.0.1:18080").rstrip("/")
ROUTER_PORT = int(os.environ.get("ROUTER_PORT", "18081"))
STATE_FILE = os.environ.get("COLAB_STATE_FILE", "/tmp/colab_state.json")
COLAB_UPSTREAM_KEY = os.environ.get("COLAB_UPSTREAM_KEY", "").strip()
ALLOWED_HOSTS = tuple(
    h.strip().lower().lstrip("*.")
    for h in os.environ.get("COLAB_ALLOWED_HOSTS", "").split(",")
    if h.strip()
)

MAX_BODY = 10 * 1024 * 1024
CSRF_TOKEN = secrets.token_urlsafe(32)
STATE_LOCK = threading.Lock()
TTL_AUTO = 180
TTL_MANUAL = 4 * 3600

HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
    "accept-encoding",
}

COLAB_SENSITIVE = {
    "authorization",
    "x-api-key",
    "cookie",
    "set-cookie",
    "x-real-ip",
    "true-client-ip",
    "x-client-ip",
    "forwarded",
    "via",
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Impede que um redirect do worker leve a requisição para outro host."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise urllib.error.HTTPError(req.full_url, code, "redirect bloqueado", headers, fp)


OPENER = urllib.request.build_opener(NoRedirect)


def host_allowed(host: str, allowed=ALLOWED_HOSTS) -> bool:
    """Compara o host por rótulo, não por substring (evita evil-trycloudflare.com)."""
    host = (host or "").strip().lower().rstrip(".")
    if not host:
        return False
    for entry in allowed:
        entry = entry.strip().lower().lstrip(".")
        if not entry:
            continue
        if host == entry or host.endswith("." + entry):
            return True
    return False


def ensure_public_addresses(host: str, resolver=socket.getaddrinfo) -> None:
    """Recusa hosts que resolvem para IPs não globais (SSRF)."""
    try:
        infos = resolver(host, 443, type=socket.SOCK_STREAM)
    except OSError as exc:
        raise ValueError("DNS não resolveu") from exc
    if not infos:
        raise ValueError("DNS não retornou endereços")
    for info in infos:
        try:
            ip = ipaddress.ip_address(info[4][0])
        except ValueError as exc:
            raise ValueError("endereço DNS inválido") from exc
        if not ip.is_global:
            raise ValueError("o host resolve para um IP não público")


def validate_colab_url(raw: str, allowed=ALLOWED_HOSTS, resolver=socket.getaddrinfo) -> str:
    """Valida e normaliza a URL do worker Colab. Levanta ValueError se inválida."""
    raw = (raw or "").strip()
    if not raw or len(raw) > 2048:
        raise ValueError("URL vazia ou longa demais")
    try:
        parsed = urllib.parse.urlsplit(raw)
        port = parsed.port
    except ValueError as exc:
        raise ValueError("URL inválida") from exc
    if parsed.scheme != "https":
        raise ValueError("use https")
    if parsed.username or parsed.password:
        raise ValueError("userinfo não é permitido")
    if port not in (None, 443):
        raise ValueError("porta não permitida")
    host = (parsed.hostname or "").lower().rstrip(".")
    if not host:
        raise ValueError("host ausente")
    try:
        ipaddress.ip_address(host)
    except ValueError:
        pass
    else:
        raise ValueError("use um hostname, não um IP")
    if not host_allowed(host, allowed):
        raise ValueError("host não está em COLAB_ALLOWED_HOSTS")
    ensure_public_addresses(host, resolver)
    return urllib.parse.urlunsplit(("https", host, parsed.path.rstrip("/"), "", ""))


def _empty_state() -> dict:
    return {"url": "", "model": "", "updated_at": 0.0, "manual": False}


def load_state() -> dict:
    with STATE_LOCK:
        try:
            with open(STATE_FILE, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError):
            return _empty_state()
    if not isinstance(data, dict):
        return _empty_state()
    return {
        "url": str(data.get("url") or ""),
        "model": str(data.get("model") or ""),
        "updated_at": float(data.get("updated_at") or 0),
        "manual": bool(data.get("manual")),
    }


def save_state(url: str, model: str = "", manual: bool = False) -> None:
    state = {
        "url": (url or "").strip().rstrip("/"),
        "model": (model or "").strip()[:120],
        "updated_at": time.time(),
        "manual": bool(manual),
    }
    with STATE_LOCK:
        tmp = f"{STATE_FILE}.tmp.{os.getpid()}.{threading.get_ident()}"
        try:
            with open(tmp, "w", encoding="utf-8") as fh:
                json.dump(state, fh)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, STATE_FILE)
        finally:
            try:
                os.unlink(tmp)
            except OSError:
                pass


CHECK_LOCK = threading.Lock()
CHECK_CACHE = {"url": "", "at": 0.0}
CHECK_TTL = 60.0


def _revalidate(url: str):
    """Revalida DNS/host no máximo uma vez por minuto (proteção contra rebinding)."""
    now = time.time()
    with CHECK_LOCK:
        if CHECK_CACHE["url"] == url and now - CHECK_CACHE["at"] < CHECK_TTL:
            return url
    fresh = validate_colab_url(url)
    with CHECK_LOCK:
        CHECK_CACHE["url"] = url
        CHECK_CACHE["at"] = now
    return fresh


def active_colab_url():
    state = load_state()
    url = state["url"]
    if not url:
        return None
    ttl = TTL_MANUAL if state["manual"] else TTL_AUTO
    if time.time() - state["updated_at"] > ttl:
        save_state("")
        return None
    try:
        return _revalidate(url)
    except ValueError:
        save_state("")
        return None


class RouterHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        return

    # ---- respostas -------------------------------------------------------
    def _send_bytes(self, code: int, body: bytes, ctype: str, extra=None) -> None:
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        for key, value in (extra or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _send_json(self, code: int, obj) -> None:
        self._send_bytes(code, json.dumps(obj).encode("utf-8"), "application/json; charset=utf-8")

    def _send_html(self, code: int, text: str) -> None:
        self._send_bytes(
            code,
            text.encode("utf-8"),
            "text/html; charset=utf-8",
            {
                "Content-Security-Policy": (
                    "default-src 'none'; style-src 'unsafe-inline'; "
                    "form-action 'self'; base-uri 'none'; frame-ancestors 'none'"
                ),
                "X-Frame-Options": "DENY",
            },
        )

    def _redirect(self, location: str) -> None:
        self.send_response(302)
        self.send_header("Location", location)
        self.send_header("Content-Length", "0")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

    # ---- helpers ---------------------------------------------------------
    def _check_key(self) -> bool:
        if not GATEWAY_KEY:
            return False
        auth = self.headers.get("Authorization", "")
        xkey = self.headers.get("x-api-key", "")
        return hmac.compare_digest(auth, f"Bearer {GATEWAY_KEY}") or hmac.compare_digest(
            xkey, GATEWAY_KEY
        )

    def _read_body(self, limit: int = MAX_BODY):
        try:
            length = int(self.headers.get("Content-Length", "0") or 0)
        except ValueError:
            return None
        if length < 0 or length > limit:
            return None
        return self.rfile.read(length) if length else b""

    def _path(self):
        parsed = urllib.parse.urlsplit(self.path)
        return parsed.path, urllib.parse.parse_qs(parsed.query)

    def _form(self):
        body = self._read_body(limit=8192)
        if body is None:
            return None
        try:
            return urllib.parse.parse_qs(body.decode("utf-8", errors="replace"))
        except Exception:
            return None

    def _csrf_ok(self, form) -> bool:
        if not form:
            return False
        value = str(form.get("csrf", [""])[0])
        return hmac.compare_digest(value, CSRF_TOKEN)

    # ---- rotas -----------------------------------------------------------
    def _handle_all(self):
        path, query = self._path()
        if path == "/colab/register" and self.command == "POST":
            self._register()
            return
        if path == "/colab/clear" and self.command == "POST":
            self._clear()
            return
        if path == "/colab/set" and self.command == "POST":
            self._set()
            return
        if path in ("/colab", "/colab/") and self.command in ("GET", "HEAD"):
            self._page(query)
            return

        # Defesa em profundidade: o roteador só encaminha a API OpenAI. Sem
        # isso, um caminho normalizado de forma inesperada poderia alcançar
        # /admin ou /mcp do kllm sem passar pela autenticação do nginx.
        if not (path == "/v1" or path.startswith("/v1/")):
            self._send_json(404, {"error": "not found"})
            return

        colab_url = active_colab_url()
        if colab_url:
            if self._forward(colab_url, to_colab=True):
                return
            if not load_state().get("manual"):
                save_state("")
        if not self._forward(KLLM_INTERNAL_URL, to_colab=False):
            self._send_json(502, {"error": "Nenhum worker Colab ou kllm disponível"})

    def _register(self):
        if not self._check_key():
            return self._send_json(401, {"error": "unauthorized"})
        body = self._read_body(limit=8192)
        if body is None:
            return self._send_json(413, {"error": "payload too large"})
        try:
            payload = json.loads(body or b"{}")
        except ValueError:
            return self._send_json(400, {"error": "invalid json"})
        if not isinstance(payload, dict):
            return self._send_json(400, {"error": "invalid json"})
        try:
            url = validate_colab_url(str(payload.get("url") or ""))
        except ValueError as exc:
            return self._send_json(400, {"error": str(exc)})
        model = str(payload.get("model") or "colab-gpu")[:120]
        save_state(url, model, bool(payload.get("manual", False)))
        print(f"[colab] registrado {url} (model={model})", file=sys.stderr, flush=True)
        return self._send_json(200, {"ok": True, "colab_url": url})

    def _set(self):
        form = self._form()
        if not self._csrf_ok(form):
            return self._send_html(403, "<h1>CSRF inválido</h1>")
        raw = str((form or {}).get("url", [""])[0])
        try:
            url = validate_colab_url(raw)
        except ValueError as exc:
            return self._redirect("/colab?error=" + urllib.parse.quote(str(exc)))
        save_state(url, "colab-manual", manual=True)
        return self._redirect("/colab")

    def _clear(self):
        if "application/json" in self.headers.get("Accept", ""):
            if not self._check_key():
                return self._send_json(401, {"error": "unauthorized"})
            save_state("")
            return self._send_json(200, {"ok": True})
        form = self._form()
        if not self._csrf_ok(form):
            return self._send_html(403, "<h1>CSRF inválido</h1>")
        save_state("")
        return self._redirect("/colab")

    def _page(self, query):
        state = load_state()
        colab_url = active_colab_url()
        error = (query.get("error") or [""])[0]
        status_text = f"ATIVO ({colab_url})" if colab_url else "INATIVO (usando kllm local)"
        status_color = "#22c55e" if colab_url else "#eab308"
        allowed = ", ".join(ALLOWED_HOSTS) if ALLOWED_HOSTS else "desativado (COLAB_ALLOWED_HOSTS vazio)"
        error_html = (
            f'<p style="background:#7f1d1d;padding:10px;border-radius:8px">'
            f"{html.escape(error)}</p>"
            if error
            else ""
        )
        page = f"""<!doctype html>
<html lang="pt-BR"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Exaura — Ponte Colab</title></head>
<body style="background:#0f172a;color:#f8fafc;font-family:sans-serif;padding:20px;max-width:560px;margin:auto">
<h2>Exaura — Ponte Google Colab</h2>
<p>Backend atual: <strong style="color:{status_color}">{html.escape(status_text)}</strong></p>
<p style="font-size:13px;color:#94a3b8">Modelo: {html.escape(state.get("model") or "-")}</p>
<p style="font-size:13px;color:#94a3b8">Hosts permitidos: {html.escape(allowed)}</p>
{error_html}
<form method="POST" action="/colab/set" style="margin-top:16px" autocomplete="off">
  <input type="hidden" name="csrf" value="{CSRF_TOKEN}">
  <input name="url" placeholder="https://xxxx.trycloudflare.com" required
         style="width:100%;padding:12px;border-radius:8px;border:1px solid #334155;background:#1e293b;color:#fff;box-sizing:border-box">
  <button type="submit" style="margin-top:10px;width:100%;padding:12px;border:none;border-radius:8px;background:#2563eb;color:#fff;font-weight:bold">Ativar URL do Colab</button>
</form>
<form method="POST" action="/colab/clear" style="margin-top:10px">
  <input type="hidden" name="csrf" value="{CSRF_TOKEN}">
  <button type="submit" style="width:100%;padding:12px;border:1px solid #475569;border-radius:8px;background:transparent;color:#cbd5e1">Desativar Colab (voltar para o kllm)</button>
</form>
<p style="margin-top:20px"><a href="/admin" style="color:#38bdf8">← Voltar para /admin</a></p>
</body></html>"""
        self._send_html(200, page)

    # ---- proxy -----------------------------------------------------------
    def _forward(self, base_url: str, to_colab: bool) -> bool:
        parsed = urllib.parse.urlsplit(self.path)
        target_path = parsed.path + (("?" + parsed.query) if parsed.query else "")
        target = base_url.rstrip("/") + target_path

        body = self._read_body()
        if body is None:
            self._send_json(413, {"error": "payload too large"})
            return True

        headers = {}
        for key, value in self.headers.items():
            lower = key.lower()
            if lower in HOP_BY_HOP:
                continue
            # Em direção ao kllm local, remova credenciais e cabeçalhos de proxy:
            # o kllm trata requisições sem esses cabeçalhos como locais. Em direção
            # ao Colab, remova tudo o que possa vazar a chave do gateway.
            if lower in COLAB_SENSITIVE or lower.startswith("x-forwarded-") or lower.startswith("cf-"):
                continue
            headers[key] = value
        if to_colab and COLAB_UPSTREAM_KEY:
            headers["Authorization"] = f"Bearer {COLAB_UPSTREAM_KEY}"
        headers["Accept-Encoding"] = "identity"

        req = urllib.request.Request(
            target,
            data=body if self.command in ("POST", "PUT", "PATCH") else None,
            headers=headers,
            method=self.command,
        )
        try:
            resp = OPENER.open(req, timeout=1800)
        except urllib.error.HTTPError as exc:
            err_body = exc.read(MAX_BODY)
            self._send_bytes(
                exc.code,
                err_body,
                exc.headers.get("Content-Type", "application/json"),
                {"Connection": "close"},
            )
            return True
        except Exception:
            return False

        try:
            self.send_response(resp.status)
            for key, value in resp.headers.items():
                lower = key.lower()
                if lower in {
                    "transfer-encoding",
                    "connection",
                    "content-length",
                    "set-cookie",
                    "date",
                    "server",
                }:
                    continue
                self.send_header(key, value)
            self.send_header("Connection", "close")
            self.end_headers()
            while True:
                chunk = resp.read(4096)
                if not chunk:
                    break
                self.wfile.write(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            resp.close()
        return True

    do_GET = _handle_all
    do_POST = _handle_all
    do_PUT = _handle_all
    do_DELETE = _handle_all
    do_OPTIONS = _handle_all
    do_HEAD = _handle_all


def main() -> None:
    if not GATEWAY_KEY:
        sys.exit("KLLM_GATEWAY_KEY não definido")
    if not ALLOWED_HOSTS:
        print(
            "[colab] registro desativado: defina COLAB_ALLOWED_HOSTS (ex.: trycloudflare.com)",
            file=sys.stderr,
            flush=True,
        )
    server = ThreadingHTTPServer(("127.0.0.1", ROUTER_PORT), RouterHandler)
    server.daemon_threads = True
    print(
        f"[colab] 127.0.0.1:{ROUTER_PORT} -> kllm {KLLM_INTERNAL_URL}; "
        f"hosts={','.join(ALLOWED_HOSTS) or '-'}",
        file=sys.stderr,
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
