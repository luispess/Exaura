#!/usr/bin/env bash
set -e

mkdir -p "${HOME}/.kaggle"

if [ -n "${KAGGLE_API_TOKEN}" ]; then
  printf '%s' "${KAGGLE_API_TOKEN}" > "${HOME}/.kaggle/access_token"
  chmod 600 "${HOME}/.kaggle/access_token"
  echo "[kllm-railway] Credencial configurada via KAGGLE_API_TOKEN (access_token)."
elif [ -n "${KAGGLE_USERNAME}" ] && [ -n "${KAGGLE_KEY}" ]; then
  printf '{"username":"%s","key":"%s"}' "${KAGGLE_USERNAME}" "${KAGGLE_KEY}" > "${HOME}/.kaggle/kaggle.json"
  chmod 600 "${HOME}/.kaggle/kaggle.json"
  echo "[kllm-railway] Credencial configurada via kaggle.json."
else
  echo "[ERRO] Defina KAGGLE_API_TOKEN (ou KAGGLE_USERNAME + KAGGLE_KEY) nas Variables do Railway."
  exit 1
fi

EXTERNAL_PORT="${PORT:-3000}"

if kllm --help 2>&1 | grep -q -- "--host"; then
  echo "[kllm-railway] Iniciando kllm diretamente em 0.0.0.0:${EXTERNAL_PORT}..."
  exec kllm --host 0.0.0.0 --port "${EXTERNAL_PORT}"
else
  if [ "${EXTERNAL_PORT}" = "8080" ]; then
    EXTERNAL_PORT="3000"
  fi
  echo "[kllm-railway] Iniciando kllm em 127.0.0.1:8080 com proxy externo na porta ${EXTERNAL_PORT}..."
  kllm &
  KLLM_PID=$!
  sleep 3
  if ! kill -0 "${KLLM_PID}" 2>/dev/null; then
    echo "[ERRO] O processo kllm encerrou inesperadamente."
    exit 1
  fi
  exec socat TCP-LISTEN:${EXTERNAL_PORT},fork,reuseaddr,bind=0.0.0.0 TCP:127.0.0.1:8080
fi
