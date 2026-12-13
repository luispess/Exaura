# Exaura

Gateway OpenAI-compatible que executa modelos GGUF nas GPUs gratuitas do Kaggle
via [`kllm`](https://github.com/SANTHAN-KUMAR/kllm), publicado no Railway atrás
de nginx. Inclui painel administrativo, MCP e uma ponte opcional para um worker
no Google Colab.

> **Aviso:** o uso da cota gratuita do Kaggle é pessoal e está sujeito aos
> [Termos de Serviço do Kaggle](https://www.kaggle.com/terms). Não exponha este
> serviço publicamente sem autenticação e sem entender o consumo de cota.
> Modelos *abliterated* não têm recusas; o conteúdo gerado é de responsabilidade
> de quem opera o serviço.

## Arquitetura

```
Internet
  │  TLS no edge do Railway
  ▼
nginx :$PORT
  ├─ /                  → basic auth → kllm :18080   (/admin)
  ├─ /v1/               → Bearer key → colab_router :18081 → Colab ou kllm
  ├─ /mcp               → Bearer key → kllm :18080
  ├─ /colab             → basic auth → colab_router :18081
  ├─ /colab/register    → Bearer key → colab_router :18081
  └─ /health            → kllm :18080/__relay/health (sem auth)

kllm :18080 → API do Kaggle → notebook 2×T4 → túnel → llama.cpp
```

O `supervisord` mantém `kllm`, o roteador e o nginx vivos e repassa `SIGTERM`.

## Variáveis obrigatórias

| Variável | Descrição |
|---|---|
| `KAGGLE_API_TOKEN` | Token `KGAT_...` de uma conta Kaggle com telefone verificado. |
| `KLLM_GATEWAY_KEY` | Chave do gateway. Use 16+ caracteres de `[A-Za-z0-9._~-]` (ex.: `openssl rand -hex 32`). |
| `TERMINAL_PASS` | Senha do basic auth do `/admin` e do `/colab`. |

## Variáveis opcionais

| Variável | Padrão | Descrição |
|---|---|---|
| `TERMINAL_USER` | `admin` | Usuário do basic auth. |
| `EXAURA_MODEL` | `qwen3.8-27b-abliterated-iq3` | Modelo padrão do `kllm`. |
| `EXAURA_KERNEL_SLUG` | `exaura` | Slug estável do kernel no Kaggle. Use um valor por conta. |
| `EXAURA_PUBLIC_HOST` | `RAILWAY_PUBLIC_DOMAIN` | Host público do painel (ex.: `exaura.up.railway.app`). Sem ele, o `/admin` pode ser recusado pelo guard do `kllm`. |
| `COLAB_ALLOWED_HOSTS` | vazio | Lista separada por vírgula de sufixos permitidos para workers Colab (ex.: `trycloudflare.com,ngrok-free.app`). **Vazio desativa o registro.** |
| `COLAB_UPSTREAM_KEY` | vazio | Se definido, é enviado como `Authorization: Bearer ...` ao worker Colab. A chave do gateway nunca é repassada a ele. |
| `PORT` | `3000` | Porta pública do nginx. O Railway define automaticamente (normalmente `8080`). |
| `KLLM_INTERNAL_PORT` | `18080` | Porta interna do `kllm`. |
| `ROUTER_PORT` | `18081` | Porta interna do roteador Colab. |

## Deploy no Railway

1. Crie o serviço apontando para este repositório (build via Dockerfile).
2. Configure as variáveis obrigatórias em **Variables**. Nunca comite segredos.
3. Exponha a porta que o Railway injetar em `PORT`. O `railway.toml` já escuta
   em `$PORT`; ajuste o *target port* do serviço se ele estiver fixo em outra
   porta.
4. O healthcheck é `GET /health`.
5. Acompanhe os logs do container; o `supervisord` mostra `kllm`, roteador e
   nginx no stdout/stderr.

> **Migração da versão anterior:** o `kllm` passou de `8080` para `18080`, o
> roteador de `8081` para `18081` e o nginx agora escuta em `$PORT` (em vez de
> forçar `3000`). Ajuste o *target port* do serviço no Railway se necessário.

## Usando a API

```bash
export EXAURA_URL="https://seu-dominio.up.railway.app"
export KLLM_GATEWAY_KEY="sua-chave"

curl -s "$EXAURA_URL/v1/models" \
  -H "Authorization: Bearer $KLLM_GATEWAY_KEY" | jq

curl -s "$EXAURA_URL/v1/chat/completions" \
  -H "Authorization: Bearer $KLLM_GATEWAY_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "qwen3.8-27b-abliterated-iq3",
    "messages": [{"role": "user", "content": "Olá"}]
  }' | jq
```

`x-api-key: <chave>` também é aceito. Sem a chave, `/v1` e `/mcp` retornam
`401`.

### MCP

```json
{
  "mcpServers": {
    "exaura": {
      "url": "https://seu-dominio.up.railway.app/mcp",
      "headers": { "Authorization": "Bearer SUA_CHAVE" }
    }
  }
}
```

O `/mcp` dá acesso a ferramentas que iniciam agentes. Mantenha a chave em
segredo e não exponha esse endpoint sem autenticação.

### OpenAI SDK

```python
from openai import OpenAI

client = OpenAI(
    base_url="https://seu-dominio.up.railway.app/v1",
    api_key="sua-chave",
)
print(client.chat.completions.create(
    model="qwen3.8-27b-abliterated-iq3",
    messages=[{"role": "user", "content": "Olá"}],
).choices[0].message.content)
```

## Painel e ponte Colab

- `/admin` usa basic auth (`TERMINAL_USER`/`TERMINAL_PASS`) e o guard de
  Host/CSRF do `kllm`. O host público precisa estar em `admin_allowed_hosts`;
  o `start.sh` preenche com `RAILWAY_PUBLIC_DOMAIN`/`EXAURA_PUBLIC_HOST`.
- `/colab` permite apontar as requisições para um worker Colab. O registro só
  aceita `https` de hosts em `COLAB_ALLOWED_HOSTS`, recusa IPs privados e não
  segue redirects. Workers automáticos expiram em 3 minutos; o registro manual
  vale por 4 horas.

## Segurança

- Segredos ficam apenas nas Variables do Railway. Se algum token foi exposto,
  **revogue e rotacione imediatamente**; veja [SECURITY.md](SECURITY.md).
- `/v1`, `/mcp` e `/colab/register` exigem `Authorization: Bearer` ou
  `x-api-key` e têm rate limit no nginx.
- O nginx não reescreve `Origin`/`Referer`; o guard de CSRF do `kllm` continua
  ativo. O `Authorization` do basic auth é removido antes de chegar ao `kllm`.
- O container ainda roda como root. Para produção, considere um usuário
  dedicado e um proxy de autenticação (Cloudflare Access, Tailscale etc.).
- O `opencode_bridge.py` não é copiado para a imagem nem iniciado; ele é
  experimental e não faz parte do deploy atual.

## Solução de problemas

| Sintoma | Verifique |
|---|---|
| `401` em `/v1` | `KLLM_GATEWAY_KEY` no cliente e nas Variables. |
| `403` no `/admin` | `RAILWAY_PUBLIC_DOMAIN`/`EXAURA_PUBLIC_HOST` e `admin_allowed_hosts`. |
| `502` | Logs do `kllm` em `/root/.config/kllm/logs/` e `docker logs`. |
| Healthcheck falhando | `GET /health` e se o `kllm` subiu na porta `18080`. |
| Colab recusado | `COLAB_ALLOWED_HOSTS` e se a URL é `https` de um host permitido. |
| Deploy não recebe tráfego | *Target port* do Railway igual a `$PORT`. |

## Desenvolvimento

```bash
bash -n start.sh
python3 -m py_compile colab_router.py render_nginx.py opencode_bridge.py
python3 -m unittest discover -s tests -v
```

Para gerar e validar o nginx localmente:

```bash
PORT=8080 KLLM_GATEWAY_KEY=sk-kllm-teste-0123456789abcdef \
  python3 render_nginx.py > /tmp/exaura.conf
```
