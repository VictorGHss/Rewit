#!/usr/bin/env bash
# ==============================================================================
# REWIT - BACKUP LÓGICO SEGURO POSTGRESQL (pg_dump -Fc) (F2-DEPLOY-04.1)
# ==============================================================================
# Gera um snapshot lógico consistente (REPEATABLE READ) em formato custom do
# PostgreSQL (`pg_dump -Fc`), verifica integridade do TOC (`pg_restore --list`),
# calcula checksum SHA-256 e oferece criptografia opcional em repouso via OpenSSL
# AES-256-CBC + PBKDF2 (600.000 iterações).
#
# Garantias de segurança (fail-closed):
#   - Jamais grava artefatos dentro de qualquer worktree ou repositório Git.
#   - Jamais sobrescreve artefato ou arquivo .sha256 existente.
#   - Permissões restritas (umask 077, diretórios 0700, artefatos 0600).
#   - Credenciais somente via ambiente (`PGPASSWORD` / variável de passphrase);
#     jamais aceitas por argumento CLI nem registradas em log.
#   - Exige TLS estrito (`PGSSLMODE=verify-full`) por padrão.
#   - Verifica compatibilidade de versão principal (`pg_dump >= servidor`).
#   - Remove arquivos temporários e parciais em qualquer falha (`trap EXIT`).
#
# Nota arquitetural:
#   Backup lógico é COMPLEMENTAR ao PITR/WAL contínuo do PostgreSQL gerenciado
#   e não o substitui (ver docs/deployment/backup-restore.md).
# ==============================================================================

set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
Uso:
  PGPASSWORD="<segredo>" ./scripts/deploy/pg-logical-backup.sh \
    --host <host> \
    --dbname <database> \
    --user <role_backup_ou_migrator> \
    --output <caminho_fora_do_git> \
    [opções]

Opções:
  --host <host>                     Host do servidor PostgreSQL (obrigatório).
  --port <porta>                    Porta TCP (padrão: 5432).
  --dbname <db>                     Nome do database alvo (obrigatório).
  --user <role>                     Role PostgreSQL de leitura/backup (obrigatório).
  --output <arquivo>                Caminho final do artefato fora de qualquer repo Git (obrigatório).
  --sha256-output <arquivo>         Caminho do arquivo SHA-256 (padrão: <output>.sha256).
  --sslrootcert <arquivo>           Certificado CA para verificação TLS verify-full.
  --compress <0..9>                 Nível de compressão do formato custom (padrão: 6).
  --encrypt-passphrase-env <VAR>    Nome da variável de ambiente com a frase-chave para criptografia
                                    AES-256-CBC (PBKDF2 600k iter). Nunca passe o valor na CLI.
  --allow-insecure-lab-tls          Exclusivo de laboratório descartável (recusa bancos persistentes).
  -h, --help                        Exibe esta ajuda e encerra com código 0.
EOF
}

HOST=""
PORT="5432"
DBNAME=""
USER_NAME=""
OUTPUT_FILE=""
SHA256_FILE=""
SSLROOTCERT=""
COMPRESS="6"
ENCRYPT_ENV=""
ALLOW_INSECURE_LAB_TLS=0

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --host)
      (( $# >= 2 )) || { echo "ERRO: --host exige um valor." >&2; exit 2; }
      HOST="$2"; shift 2
      ;;
    --port)
      (( $# >= 2 )) || { echo "ERRO: --port exige um valor." >&2; exit 2; }
      PORT="$2"; shift 2
      ;;
    --dbname)
      (( $# >= 2 )) || { echo "ERRO: --dbname exige um valor." >&2; exit 2; }
      DBNAME="$2"; shift 2
      ;;
    --user)
      (( $# >= 2 )) || { echo "ERRO: --user exige um valor." >&2; exit 2; }
      USER_NAME="$2"; shift 2
      ;;
    --output)
      (( $# >= 2 )) || { echo "ERRO: --output exige um valor." >&2; exit 2; }
      OUTPUT_FILE="$2"; shift 2
      ;;
    --sha256-output)
      (( $# >= 2 )) || { echo "ERRO: --sha256-output exige um valor." >&2; exit 2; }
      SHA256_FILE="$2"; shift 2
      ;;
    --sslrootcert)
      (( $# >= 2 )) || { echo "ERRO: --sslrootcert exige um valor." >&2; exit 2; }
      SSLROOTCERT="$2"; shift 2
      ;;
    --compress)
      (( $# >= 2 )) || { echo "ERRO: --compress exige um inteiro entre 0 e 9." >&2; exit 2; }
      COMPRESS="$2"; shift 2
      ;;
    --encrypt-passphrase-env)
      (( $# >= 2 )) || { echo "ERRO: --encrypt-passphrase-env exige o nome da variável de ambiente." >&2; exit 2; }
      ENCRYPT_ENV="$2"; shift 2
      ;;
    --allow-insecure-lab-tls)
      ALLOW_INSECURE_LAB_TLS=1; shift
      ;;
    *)
      echo "ERRO: argumento desconhecido: $1" >&2
      exit 2
      ;;
  esac
done

for dep in pg_dump pg_restore psql sha256sum; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERRO: dependência obrigatória ausente: ${dep}" >&2; exit 2; }
done

if [[ -z "$HOST" || -z "$DBNAME" || -z "$USER_NAME" || -z "$OUTPUT_FILE" ]]; then
  echo "ERRO: informe --host, --dbname, --user e --output." >&2
  exit 2
fi

case "$USER_NAME" in
  rewit_app|rewit_media|rewit_mod)
    echo "ERRO: role de runtime '${USER_NAME}' não pode ser utilizada para backup lógico. Use uma role dedicada somente leitura (ex.: rewit_backup) ou o migrator." >&2
    exit 2
    ;;
esac

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "ERRO: porta inválida: ${PORT}" >&2
  exit 2
fi

if ! [[ "$COMPRESS" =~ ^[0-9]$ ]]; then
  echo "ERRO: --compress deve ser um dígito entre 0 e 9." >&2
  exit 2
fi

if [[ -z "${PGPASSWORD:-}" ]]; then
  echo "ERRO: defina PGPASSWORD no ambiente (credenciais nunca são aceitas por argumento CLI)." >&2
  exit 2
fi

if [[ -n "$ENCRYPT_ENV" ]]; then
  if ! [[ "$ENCRYPT_ENV" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "ERRO: nome de variável inválido em --encrypt-passphrase-env: ${ENCRYPT_ENV}" >&2
    exit 2
  fi
  command -v openssl >/dev/null 2>&1 || { echo "ERRO: openssl obrigatório quando --encrypt-passphrase-env é utilizado." >&2; exit 2; }
  if [[ -z "${!ENCRYPT_ENV:-}" ]]; then
    echo "ERRO: variável '${ENCRYPT_ENV}' está ausente ou vazia." >&2
    exit 2
  fi
  ENC_PASS_VALUE="${!ENCRYPT_ENV}"
  if (( ${#ENC_PASS_VALUE} < 16 )); then
    echo "ERRO: a frase-chave em '${ENCRYPT_ENV}' deve possuir pelo menos 16 caracteres." >&2
    exit 2
  fi
  unset ENC_PASS_VALUE
fi

# Bloqueia uso de --allow-insecure-lab-tls contra bancos persistentes/produção conhecidos
if (( ALLOW_INSECURE_LAB_TLS == 1 )); then
  case "$DBNAME" in
    rewit_dev|rewit_ext|rewit_external_test|rewit_prod|postgres|template0|template1)
      echo "ERRO: --allow-insecure-lab-tls é proibido contra o database '${DBNAME}'." >&2
      exit 2
      ;;
  esac
  EFFECTIVE_SSLMODE="${PGSSLMODE:-disable}"
else
  EFFECTIVE_SSLMODE="${PGSSLMODE:-verify-full}"
  if [[ "$EFFECTIVE_SSLMODE" != "verify-full" ]]; then
    echo "ERRO: PGSSLMODE deve ser 'verify-full' em operação padrão (recebido: '${EFFECTIVE_SSLMODE}')." >&2
    exit 2
  fi
fi

if [[ -n "$SSLROOTCERT" && ! -r "$SSLROOTCERT" ]]; then
  echo "ERRO: certificado CA ilegível em --sslrootcert: ${SSLROOTCERT}" >&2
  exit 2
fi

if [[ -z "$SHA256_FILE" ]]; then
  SHA256_FILE="${OUTPUT_FILE}.sha256"
fi

OUT_DIR="$(dirname "$OUTPUT_FILE")"
SHA_DIR="$(dirname "$SHA256_FILE")"
mkdir -p "$OUT_DIR" "$SHA_DIR"

# Bloqueio absoluto contra gravação de dumps dentro de qualquer worktree/repositório Git
check_not_in_git_repo() {
  local dir_path="$1"
  local label="$2"
  local resolved_dir
  resolved_dir="$(cd "$dir_path" && pwd -P)"
  if command -v git >/dev/null 2>&1 && git -C "$resolved_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "ERRO: proibido gravar ${label} dentro de um repositório Git (${resolved_dir}). Use diretório externo seguro." >&2
    exit 2
  fi
  local cur="$resolved_dir"
  while true; do
    if [[ -e "${cur}/.git" ]]; then
      echo "ERRO: proibido gravar ${label} dentro de um repositório Git (${cur}). Use diretório externo seguro." >&2
      exit 2
    fi
    if [[ "$cur" == "/" ]]; then
      break
    fi
    cur="$(dirname "$cur")"
  done
}
check_not_in_git_repo "$OUT_DIR" "artefato de backup"
check_not_in_git_repo "$SHA_DIR" "checksum de backup"

if [[ -e "$OUTPUT_FILE" ]]; then
  echo "ERRO: arquivo de destino já existe e não será sobrescrito: ${OUTPUT_FILE}" >&2
  exit 2
fi
if [[ -e "$SHA256_FILE" ]]; then
  echo "ERRO: arquivo SHA-256 de destino já existe e não será sobrescrito: ${SHA256_FILE}" >&2
  exit 2
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rewit-pg-backup.XXXXXX")"
chmod 0700 "$WORK_DIR"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

export PGSSLMODE="$EFFECTIVE_SSLMODE"
if [[ -n "$SSLROOTCERT" ]]; then
  export PGSSLROOTCERT="$SSLROOTCERT"
fi

# Verifica compatibilidade de versão principal (pg_dump major >= servidor major)
CLIENT_MAJOR="$(pg_dump --version | grep -oE '[0-9]+' | head -n1)"
SERVER_VER_NUM="$(psql -X -q -At --no-password -h "$HOST" -p "$PORT" -U "$USER_NAME" -d "$DBNAME" -c "SHOW server_version_num")"
SERVER_MAJOR=$((SERVER_VER_NUM / 10000))

if (( CLIENT_MAJOR < SERVER_MAJOR )); then
  echo "ERRO: versão do pg_dump (${CLIENT_MAJOR}) é inferior à do servidor PostgreSQL (${SERVER_MAJOR}). Use pg_dump >= ${SERVER_MAJOR}." >&2
  exit 3
fi

RAW_DUMP="${WORK_DIR}/logical.dump"
TOC_FILE="${WORK_DIR}/logical.toc"
FINAL_STAGED="${WORK_DIR}/artifact.final"

echo "[pg-logical-backup] Iniciando snapshot lógico consistente (host=${HOST}, porta=${PORT}, db=${DBNAME}, user=${USER_NAME}, sslmode=${EFFECTIVE_SSLMODE}, pg_dump=${CLIENT_MAJOR}, server=${SERVER_MAJOR})."

pg_dump \
  --host="$HOST" \
  --port="$PORT" \
  --username="$USER_NAME" \
  --dbname="$DBNAME" \
  --no-password \
  --format=custom \
  --compress="$COMPRESS" \
  --encoding=UTF8 \
  --file="$RAW_DUMP"

chmod 0600 "$RAW_DUMP"

# Validação imediata de integridade do formato custom e presença de flyway_schema_history
if ! pg_restore --list "$RAW_DUMP" >"$TOC_FILE"; then
  echo "ERRO: pg_restore --list falhou ao inspecionar o artefato gerado." >&2
  exit 4
fi
if ! grep -q 'flyway_schema_history' "$TOC_FILE"; then
  echo "ERRO: tabela flyway_schema_history não encontrada no TOC do backup gerado." >&2
  exit 4
fi
TOC_ENTRIES="$(grep -cvE '^[[:space:]]*(;|$)' "$TOC_FILE" || true)"

if [[ -n "$ENCRYPT_ENV" ]]; then
  openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt \
    -in "$RAW_DUMP" \
    -out "$FINAL_STAGED" \
    -pass "env:${ENCRYPT_ENV}"
  chmod 0600 "$FINAL_STAGED"
  rm -f "$RAW_DUMP"
  CRYPTO_STATUS="AES-256-CBC-PBKDF2"
else
  echo "[pg-logical-backup] AVISO: artefato não criptografado pelo script; em produção utilize --encrypt-passphrase-env e/ou criptografia obrigatória em repouso (KMS) no storage externo." >&2
  mv "$RAW_DUMP" "$FINAL_STAGED"
  chmod 0600 "$FINAL_STAGED"
  CRYPTO_STATUS="EXTERNA_OBRIGATORIA"
fi

# Move atomicamente sem sobrescrever e grava SHA-256 com nome-base portátil
mv -n "$FINAL_STAGED" "$OUTPUT_FILE"
if [[ ! -f "$OUTPUT_FILE" ]]; then
  echo "ERRO: falha ao publicar artefato em ${OUTPUT_FILE}." >&2
  exit 4
fi
chmod 0600 "$OUTPUT_FILE"

OUT_BASE="$(basename "$OUTPUT_FILE")"
ARTIFACT_SHA256="$(sha256sum "$OUTPUT_FILE" | awk '{print $1}')"
printf '%s  %s\n' "$ARTIFACT_SHA256" "$OUT_BASE" > "${WORK_DIR}/artifact.sha256"
chmod 0600 "${WORK_DIR}/artifact.sha256"
mv -n "${WORK_DIR}/artifact.sha256" "$SHA256_FILE"
chmod 0600 "$SHA256_FILE"

ARTIFACT_BYTES="$(wc -c < "$OUTPUT_FILE" | tr -d ' ')"
echo "[pg-logical-backup] Backup concluído com sucesso: arquivo=${OUTPUT_FILE}, bytes=${ARTIFACT_BYTES}, tocEntries=${TOC_ENTRIES}, criptografia=${CRYPTO_STATUS}, sha256=${ARTIFACT_SHA256}."
