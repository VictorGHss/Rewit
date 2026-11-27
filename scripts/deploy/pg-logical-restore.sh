#!/usr/bin/env bash
# ==============================================================================
# REWIT - RESTAURAÇÃO LÓGICA SEGURA POSTGRESQL (pg_restore) (F2-DEPLOY-04.1)
# ==============================================================================
# Restaura um artefato de backup lógico (`pg_dump -Fc`, puro ou criptografado
# com AES-256-CBC/PBKDF2) exclusivamente em um database PostgreSQL 18 + PostGIS 3.6
# NOVO, ISOLADO e VAZIO, sem jamais sobrescrever o banco original.
#
# Garantias de segurança (fail-closed):
#   - Jamais usa `--clean`, `DROP DATABASE`, `repair`, `baseline` ou `clean`.
#   - Recusa incondicionalmente bancos persistentes/reservados (`rewit_dev`,
#     `rewit_ext`, `rewit_external_test`, `postgres`, `template0`, `template1`).
#   - Recusa qualquer database destino não vazio (presença de `flyway_schema_history`
#     ou qualquer tabela em `public` além de `spatial_ref_sys`).
#   - Valida checksum SHA-256, descriptografia (em diretório temporário 0700) e
#     integridade do TOC (`pg_restore --list`) ANTES de escrever no destino.
#   - Compatível com PostgreSQL gerenciado não-superuser (F2-DEPLOY-03.5.1):
#     verifica as 5 extensões pré-instaladas em `public` e as 3 roles runtime
#     provisionadas, filtra apenas entradas `EXTENSION` e `COMMENT ... EXTENSION`
#     do TOC e executa `pg_restore --no-owner --exit-on-error --single-transaction`
#     preservando todas as ACLs (`GRANT`/`REVOKE`).
#   - Pós-restauração obrigatória: verifica `flyway_schema_history` (0 falhas),
#     PostGIS e executa `SELECT public.rewit_assert_runtime_privileges()`.
# ==============================================================================

set -euo pipefail
umask 077

usage() {
  cat <<'EOF'
Uso:
  PGPASSWORD="<segredo_migrator>" ./scripts/deploy/pg-logical-restore.sh \
    --host <host_destino> \
    --dbname <database_novo_vazio> \
    --user <role_migrator> \
    --input <artefato_backup> \
    [opções]

Opções:
  --host <host>                     Host do servidor PostgreSQL destino (obrigatório).
  --port <porta>                    Porta TCP (padrão: 5432).
  --dbname <db>                     Database novo e vazio de destino (obrigatório).
  --user <role>                     Role migrator/restauradora (obrigatório).
  --input <arquivo>                 Artefato de backup lógico (.dump ou .dump.enc) (obrigatório).
  --sha256-file <arquivo>           Arquivo .sha256 para validação prévia de integridade.
  --decrypt-passphrase-env <VAR>    Nome da variável de ambiente com a frase-chave AES-256-CBC.
  --sslrootcert <arquivo>           Certificado CA para verificação TLS verify-full.
  --allow-insecure-lab-tls          Exclusivo de laboratório descartável.
  -h, --help                        Exibe esta ajuda e encerra com código 0.

Códigos de saída:
  0  Restauração e verificações pós-restore concluídas com sucesso.
  2  Configuração inválida ou target proibido/reservado (fail-closed).
  3  Database destino não vazio ou pré-condições de extensões/roles ausentes (fail-closed).
  4  Artefato corrompido, checksum divergente, falha de descriptografia ou erro no pg_restore/validação.
EOF
}

HOST=""
PORT="5432"
DBNAME=""
USER_NAME=""
INPUT_FILE=""
SHA256_FILE=""
DECRYPT_ENV=""
SSLROOTCERT=""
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
    --input)
      (( $# >= 2 )) || { echo "ERRO: --input exige um valor." >&2; exit 2; }
      INPUT_FILE="$2"; shift 2
      ;;
    --sha256-file)
      (( $# >= 2 )) || { echo "ERRO: --sha256-file exige um valor." >&2; exit 2; }
      SHA256_FILE="$2"; shift 2
      ;;
    --decrypt-passphrase-env)
      (( $# >= 2 )) || { echo "ERRO: --decrypt-passphrase-env exige o nome da variável de ambiente." >&2; exit 2; }
      DECRYPT_ENV="$2"; shift 2
      ;;
    --sslrootcert)
      (( $# >= 2 )) || { echo "ERRO: --sslrootcert exige um valor." >&2; exit 2; }
      SSLROOTCERT="$2"; shift 2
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

for dep in pg_restore psql sha256sum; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERRO: dependência obrigatória ausente: ${dep}" >&2; exit 2; }
done

if [[ -z "$HOST" || -z "$DBNAME" || -z "$USER_NAME" || -z "$INPUT_FILE" ]]; then
  echo "ERRO: informe --host, --dbname, --user e --input." >&2
  exit 2
fi

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "ERRO: porta inválida: ${PORT}" >&2
  exit 2
fi

# Bloqueio absoluto de bancos persistentes conhecidos ou reservados do PostgreSQL
case "$DBNAME" in
  rewit_dev|rewit_ext|rewit_external_test|postgres|template0|template1)
    echo "ERRO: database '${DBNAME}' é persistente/reservado e proibido como destino de restore (crie um database novo isolado)." >&2
    exit 2
    ;;
esac

# Role de runtime jamais pode executar restore/DDL
case "$USER_NAME" in
  rewit_app|rewit_media|rewit_mod)
    echo "ERRO: role de runtime '${USER_NAME}' não pode executar restauração (use a role migrator dedicada)." >&2
    exit 2
    ;;
esac

if [[ -z "${PGPASSWORD:-}" ]]; then
  echo "ERRO: defina PGPASSWORD no ambiente (credenciais nunca são aceitas por argumento CLI)." >&2
  exit 2
fi

if [[ ! -f "$INPUT_FILE" || ! -r "$INPUT_FILE" || ! -s "$INPUT_FILE" ]]; then
  echo "ERRO: artefato de backup ausente, ilegível ou vazio: ${INPUT_FILE}" >&2
  exit 4
fi

if [[ -n "$SHA256_FILE" && ( ! -f "$SHA256_FILE" || ! -r "$SHA256_FILE" ) ]]; then
  echo "ERRO: arquivo SHA-256 ausente ou ilegível: ${SHA256_FILE}" >&2
  exit 4
fi

if [[ -n "$DECRYPT_ENV" ]]; then
  if ! [[ "$DECRYPT_ENV" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "ERRO: nome de variável inválido em --decrypt-passphrase-env: ${DECRYPT_ENV}" >&2
    exit 2
  fi
  command -v openssl >/dev/null 2>&1 || { echo "ERRO: openssl obrigatório quando --decrypt-passphrase-env é utilizado." >&2; exit 2; }
  if [[ -z "${!DECRYPT_ENV:-}" ]]; then
    echo "ERRO: variável '${DECRYPT_ENV}' está ausente ou vazia." >&2
    exit 2
  fi
fi

if (( ALLOW_INSECURE_LAB_TLS == 1 )); then
  if [[ "$DBNAME" == "rewit_prod" ]]; then
    echo "ERRO: --allow-insecure-lab-tls é proibido contra 'rewit_prod'." >&2
    exit 2
  fi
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

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rewit-pg-restore.XXXXXX")"
chmod 0700 "$WORK_DIR"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
# 1. Validação prévia do artefato (ANTES de conectar ou alterar o banco destino)
# ------------------------------------------------------------------------------
if [[ -n "$SHA256_FILE" ]]; then
  EXPECTED_SHA="$(awk 'NR==1 {print $1}' "$SHA256_FILE")"
  ACTUAL_SHA="$(sha256sum "$INPUT_FILE" | awk '{print $1}')"
  if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
    echo "ERRO: checksum SHA-256 divergente para ${INPUT_FILE} (artefato corrompido ou adulterado)." >&2
    exit 4
  fi
  echo "[pg-logical-restore] Checksum SHA-256 verificado com sucesso (${ACTUAL_SHA})."
fi

ARCHIVE_TO_RESTORE="$INPUT_FILE"
if [[ -n "$DECRYPT_ENV" ]]; then
  DECRYPTED_DUMP="${WORK_DIR}/decrypted.dump"
  if ! openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 \
      -in "$INPUT_FILE" \
      -out "$DECRYPTED_DUMP" \
      -pass "env:${DECRYPT_ENV}" 2>/dev/null; then
    echo "ERRO: falha ao descriptografar artefato (frase-chave incorreta ou arquivo corrompido)." >&2
    exit 4
  fi
  chmod 0600 "$DECRYPTED_DUMP"
  ARCHIVE_TO_RESTORE="$DECRYPTED_DUMP"
fi

RAW_TOC="${WORK_DIR}/raw.toc"
FILTERED_TOC="${WORK_DIR}/filtered.toc"
if ! pg_restore --list "$ARCHIVE_TO_RESTORE" >"$RAW_TOC" 2>/dev/null; then
  echo "ERRO: artefato inválido, truncado ou corrompido (pg_restore --list falhou)." >&2
  exit 4
fi
if ! grep -q 'flyway_schema_history' "$RAW_TOC"; then
  echo "ERRO: artefato não contém tabela flyway_schema_history esperada pelo Rewit." >&2
  exit 4
fi

# Filtra apenas objetos gerenciados pelo bootstrap administrativo/extensão PostGIS:
#   - EXTENSION e COMMENT - EXTENSION (pré-instaladas via 01-init-postgis.sql)
#   - COMMENT - SCHEMA public e ACL - SCHEMA public (gerenciados pelo superuser/provedor
#     e validados no provisionamento declarativo)
#   - TABLE DATA / ACL de public.spatial_ref_sys (tabela de configuração da extensão
#     PostGIS já populada e com SELECT auditado por provision-runtime-role.sql)
# mantendo TODAS as tabelas de aplicação, dados, índices, constraints, triggers,
# funções, sequences e ACLs (GRANT/REVOKE) de todas as tabelas e funções do Rewit.
grep -vE '^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+(EXTENSION[[:space:]]|COMMENT[[:space:]]+-[[:space:]]+EXTENSION[[:space:]]|COMMENT[[:space:]]+-[[:space:]]+SCHEMA[[:space:]]+public[[:space:]]|ACL[[:space:]]+-[[:space:]]+SCHEMA[[:space:]]+public[[:space:]]|TABLE[[:space:]]+DATA[[:space:]]+public[[:space:]]+spatial_ref_sys[[:space:]]|ACL[[:space:]]+public[[:space:]]+TABLE[[:space:]]+spatial_ref_sys[[:space:]])' "$RAW_TOC" >"$FILTERED_TOC"

# ------------------------------------------------------------------------------
# 2. Validação do servidor e guarda fail-closed contra sobrescrita no destino
# ------------------------------------------------------------------------------
export PGSSLMODE="$EFFECTIVE_SSLMODE"
if [[ -n "$SSLROOTCERT" ]]; then
  export PGSSLROOTCERT="$SSLROOTCERT"
fi

psql_query() {
  psql -X -q -At -v ON_ERROR_STOP=1 --no-password \
    -h "$HOST" -p "$PORT" -U "$USER_NAME" -d "$DBNAME" -c "$1"
}

CLIENT_MAJOR="$(pg_restore --version | grep -oE '[0-9]+' | head -n1)"
SERVER_VER_NUM="$(psql_query "SHOW server_version_num")"
SERVER_MAJOR=$((SERVER_VER_NUM / 10000))
if (( CLIENT_MAJOR < SERVER_MAJOR )); then
  echo "ERRO: versão do pg_restore (${CLIENT_MAJOR}) é inferior à do servidor destino (${SERVER_MAJOR})." >&2
  exit 3
fi

# Verifica que o database destino está vazio (jamais sobrescreve banco existente!)
HIST_EXISTS="$(psql_query "SELECT to_regclass('public.flyway_schema_history') IS NOT NULL")"
EXISTING_TABLES="$(psql_query "SELECT COUNT(*) FROM pg_catalog.pg_tables WHERE schemaname = 'public' AND tablename <> 'spatial_ref_sys'")"
if [[ "$HIST_EXISTS" == "t" ]] || (( EXISTING_TABLES > 0 )); then
  echo "ERRO: database destino '${DBNAME}' NÃO está vazio (flyway_schema_history=${HIST_EXISTS}, tabelas_public=${EXISTING_TABLES}). Restauração recusada (fail-closed contra sobrescrita)." >&2
  exit 3
fi

# Verifica pré-instalação das 5 extensões obrigatórias em public
EXT_COUNT="$(psql_query "SELECT COUNT(*) FROM pg_catalog.pg_extension e JOIN pg_catalog.pg_namespace n ON n.oid = e.extnamespace WHERE n.nspname = 'public' AND e.extname IN ('uuid-ossp','postgis','pg_trgm','pgcrypto','unaccent')")"
if [[ "$EXT_COUNT" != "5" ]]; then
  echo "ERRO: pré-condição não atendida no destino '${DBNAME}': esperadas 5 extensões obrigatórias em public, encontradas ${EXT_COUNT}. Execute 01-init-postgis.sql antes do restore." >&2
  exit 3
fi

# Verifica pré-provisionamento seguro das 3 roles runtime fixas
SAFE_RUNTIME_ROLES="$(psql_query "SELECT COUNT(*) FROM pg_catalog.pg_roles WHERE rolname IN ('rewit_app','rewit_media','rewit_mod') AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb AND NOT rolreplication AND NOT rolbypassrls AND NOT rolinherit AND rolcanlogin")"
if [[ "$SAFE_RUNTIME_ROLES" != "3" ]]; then
  echo "ERRO: pré-condição não atendida no destino '${DBNAME}': as 3 roles runtime (rewit_app, rewit_media, rewit_mod) devem estar provisionadas via provision-runtime-role.sql antes do restore (encontradas seguras: ${SAFE_RUNTIME_ROLES})." >&2
  exit 3
fi

# ------------------------------------------------------------------------------
# 3. Restauração atômica (sem --clean, sem --no-acl, com --no-owner e --exit-on-error)
# ------------------------------------------------------------------------------
echo "[pg-logical-restore] Iniciando restauração em destino isolado vazio (host=${HOST}, porta=${PORT}, db=${DBNAME}, user=${USER_NAME}, sslmode=${EFFECTIVE_SSLMODE})."

if ! pg_restore \
  --host="$HOST" \
  --port="$PORT" \
  --username="$USER_NAME" \
  --dbname="$DBNAME" \
  --no-password \
  --no-owner \
  --exit-on-error \
  --single-transaction \
  --use-list="$FILTERED_TOC" \
  "$ARCHIVE_TO_RESTORE"; then
  echo "ERRO: pg_restore falhou durante a restauração atômica em '${DBNAME}' (nenhuma operação automática de repair/clean foi executada)." >&2
  exit 4
fi

# ------------------------------------------------------------------------------
# 4. Validações obrigatórias pós-restauração (fail-closed)
# ------------------------------------------------------------------------------
HISTORY_SUMMARY="$(psql_query "SELECT COUNT(*), COUNT(*) FILTER (WHERE NOT success), COALESCE(MAX(installed_rank), 0) FROM public.flyway_schema_history WHERE version IS NOT NULL")"
APPLIED_COUNT="${HISTORY_SUMMARY%%|*}"
REST_PART="${HISTORY_SUMMARY#*|}"
FAILED_COUNT="${REST_PART%%|*}"
LATEST_VERSION="$(psql_query "SELECT version FROM public.flyway_schema_history WHERE version IS NOT NULL AND success = TRUE ORDER BY installed_rank DESC LIMIT 1")"

if (( APPLIED_COUNT == 0 )) || (( FAILED_COUNT > 0 )); then
  echo "ERRO: histórico Flyway inconsistente após restore (aplicadas=${APPLIED_COUNT}, falhas=${FAILED_COUNT})." >&2
  exit 4
fi

POSTGIS_VER="$(psql_query "SELECT public.postgis_version()")"
if [[ -z "$POSTGIS_VER" ]]; then
  echo "ERRO: verificação PostGIS falhou após restore." >&2
  exit 4
fi

if ! psql_query "SELECT public.rewit_assert_runtime_privileges()" >/dev/null; then
  echo "ERRO: public.rewit_assert_runtime_privileges() falhou após restore em '${DBNAME}'." >&2
  exit 4
fi

echo "[pg-logical-restore] Restauração concluída e validada em '${DBNAME}': versaoAtual=V${LATEST_VERSION}, totalAplicadas=${APPLIED_COUNT}, falhasHistorico=${FAILED_COUNT}, postgis='${POSTGIS_VER}', rewit_assert_runtime_privileges=OK."
