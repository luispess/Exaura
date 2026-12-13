# Segurança

## Reportar uma vulnerabilidade

Não abra uma issue pública com detalhes exploráveis. Fale com o mantenedor
(`@luispess`) em particular e inclua: versão, passos de reprodução, impacto e
uma sugestão de correção, se tiver.

## Se um segredo foi exposto

Considere qualquer token que já apareceu em um repositório público, log, print
ou mensagem como **comprometido**. Remover o valor do código **não** o torna
seguro de novo; rotacione primeiro.

### Checklist de rotação

1. **Kaggle:** acesse `kaggle.com -> Settings -> API`, revogue o token antigo e
   crie um novo (`KGAT_...`). Confira também notebooks/kernels e chaves SSH que
   possam ter sido criados pela conta.
2. **Gateway:** gere uma chave nova:
   ```bash
   openssl rand -hex 32
   ```
   Atualize `KLLM_GATEWAY_KEY` nas Variables do Railway.
3. **Painel:** troque `TERMINAL_PASS` e, se necessário, `TERMINAL_USER`.
4. **Redeploy** do serviço e confirme que a chave antiga retorna `401`:
   ```bash
   curl -i https://SEU-DOMINIO/v1/models \
     -H "Authorization: Bearer CHAVE_ANTIGA"
   ```
5. Se o token do Kaggle foi usado por terceiros, verifique o histórico de
   kernels, o consumo de cota e os datasets/notebooks da conta.

O `.gitignore` cobre `.env`, `kaggle.json` e `access_token`, mas ele não protege
valores escritos dentro de arquivos versionados.

## Limpando o histórico do Git

Um PR normal não apaga o conteúdo de commits antigos. Enquanto o commit antigo
existir (em `main`, em forks, em caches do GitHub ou em clones), os valores
continuam acessíveis. Depois de rotacionar as chaves, reescreva o histórico.

### Repositório com um único commit

```bash
git clone https://github.com/luispess/Exaura.git
cd Exaura
# edite start.sh/README/etc. para remover os valores antigos
git add -A
git commit --amend --no-edit
git push --force-with-lease origin main
```

### Vários commits (recomendado: git-filter-repo)

Crie um arquivo `replacements.txt` **fora do repositório**:

```
VALOR_ANTIGO_1==>REDACTED
VALOR_ANTIGO_2==>REDACTED
```

Depois:

```bash
pipx install git-filter-repo
git clone --mirror https://github.com/luispess/Exaura.git exaura.git
cd exaura.git
git filter-repo --replace-text /caminho/seguro/replacements.txt
git push --force --all
git push --force --tags
```

Avisos:

- Force-push reescreve a história; colaboradores precisam re-clonar.
- O GitHub pode manter objetos antigos em cache por um tempo.
- Forks e clones locais mantêm os valores antigos; por isso a rotação é
  obrigatória, não opcional.
- Ative *secret scanning* e *push protection* nas configurações do repositório.

## Boas práticas para este deploy

- Nunca comite `KAGGLE_API_TOKEN`, `KLLM_GATEWAY_KEY`, `TERMINAL_PASS`,
  `COLAB_UPSTREAM_KEY` ou arquivos `kaggle.json`/`access_token`.
- Use o menor privilégio possível na conta Kaggle e uma conta dedicada.
- Mantenha `/admin` e `/mcp` fora da internet aberta quando possível
  (Tailscale, túnel SSH ou Cloudflare Access).
- Rode o container como não-root em produção.
- Fixe versões e verifique checksums de binários baixados no build.
- Revise os logs do nginx e do `kllm` periodicamente.
