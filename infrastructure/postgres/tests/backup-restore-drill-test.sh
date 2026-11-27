#!/usr/bin/env bash
# ==============================================================================
# REWIT - DRILL AUTOMATIZADO DE BACKUP, RESTORE E PITR LABORATORIAL (F2-DEPLOY-04.1)
# ==============================================================================
# Executa validação ponta a ponta em infraestrutura 100% descartável (sem portas
# publicadas no host, sem volumes nomeados, sem leitura de .env, sem acesso a
# bancos persistentes rewit_dev/rewit_ext/prod e com limpeza seletiva por run-id):
#
# Parte A — Backup Lógico (pg_dump -Fc) e Restauração em Instância Independente:
#   1. Dois servidores PostgreSQL 18 + PostGIS 3.6 independentes com TLS real
#      (`ssl=on`, `sslmode=verify-full`): `src` e `dst`.
#   2. Provisionamento canônico (01-init-postgis.sql + 02-create-app-role.sh +
#      topologia gerenciada 03.5.1 managed_admin -> rewit_migrator + role
#      dedicada somente leitura `rewit_backup`).
#   3. Aplicação de V1–V46 em `src` pelo runner oficial `RewitMigrationRunner`.
#   4. Carga de dados 100% sintéticos em tabelas de domínio e PostGIS sob `rewit_app`.
#   5. Execução de `scripts/deploy/pg-logical-backup.sh` como `rewit_backup`
#      (criptografia AES-256-CBC PBKDF2 + SHA-256 + permissões 0600 + recusa
#      em repositório Git e recusa de sobrescrita).
#   6. Cenários fail-closed de rejeição: artefato adulterado (SHA-256), senha
#      incorreta, dump truncado/corrompido, banco persistente (`rewit_dev`,
#      `rewit_ext`, `postgres`) e banco destino não vazio (`src`).
#   7. Restauração via `scripts/deploy/pg-logical-restore.sh` no servidor
#      independente `dst` como `rewit_migrator` (não-superuser).
#   8. Verificações profundas em `dst`: contagem/conteúdo sintético, queries
#      espaciais PostGIS (`ST_DWithin`/`ST_Distance`), `unaccent`, Flyway V1–V46
#      + execução idempotente do `RewitMigrationRunner` (`executadas=0`),
#      constraints, índices (incl. V16 e GIN), triggers de guarda V44–V46,
#      5 funções `SECURITY DEFINER`, `rewit_assert_runtime_privileges()`, login
#      e privilégios mínimos de `rewit_app`/`rewit_media`/`rewit_mod`.
#   9. Inicialização real da API (`SPRING_PROFILES_ACTIVE=prod`, zero variáveis
#      migrator) conectada ao banco restaurado `dst` (com Redis TLS e SeaweedFS
#      HTTPS), validando `PostgresRuntimeRoleIdentityValidator`,
#      `ReadOnlyFlywaySchemaValidator`, `/actuator/health/readiness` (200 UP) e
#      leitura HTTP real `GET /api/v1/places/<id>` do local restaurado.
#
# Parte B — Demonstração Laboratorial Separada de WAL Archiving e PITR:
#   - Ambiente de laboratório descartável (`pitr-src` -> `pg_basebackup` +
#     `archive_mode=on` -> incidente destrutivo -> `pitr-dst` restaurado em
#     `recovery_target_time` pré-incidente).
#   - NÃO substitui a validação de PITR do provedor gerenciado definitivo.
#
# Uso:
#   bash infrastructure/postgres/tests/backup-restore-drill-test.sh
#   BACKUP_DRILL_RUNTIME=podman bash infrastructure/postgres/tests/backup-restore-drill-test.sh
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
BACKUP_SCRIPT="${REPO_ROOT}/scripts/deploy/pg-logical-backup.sh"
RESTORE_SCRIPT="${REPO_ROOT}/scripts/deploy/pg-logical-restore.sh"

RUNTIME="${BACKUP_DRILL_RUNTIME:-}"
PG_IMAGE="${BACKUP_DRILL_PG_IMAGE:-docker.io/postgis/postgis:18-3.6}"
JRE_IMAGE="${BACKUP_DRILL_JRE_IMAGE:-docker.io/library/eclipse-temurin:25-jre-noble@sha256:f3dd0838e69b881cc382237d5901e74ae3705b1056ad964b2e0e523b174fef99}"
REDIS_IMAGE="${BACKUP_DRILL_REDIS_IMAGE:-docker.io/library/redis:8-alpine}"
S3_IMAGE="${BACKUP_DRILL_S3_IMAGE:-docker.io/chrislusf/seaweedfs:4.47}"

detect_runtime() {
  if [[ -n "$RUNTIME" ]]; then
    if [[ "$RUNTIME" != "docker" && "$RUNTIME" != "podman" ]]; then
      echo "ERRO: BACKUP_DRILL_RUNTIME deve ser 'docker' ou 'podman'." >&2
      exit 2
    fi
    command -v "$RUNTIME" >/dev/null 2>&1 || { echo "ERRO: runtime '${RUNTIME}' indisponível." >&2; exit 2; }
    return 0
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    RUNTIME="docker"
    return 0
  fi
  if command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
    RUNTIME="podman"
    return 0
  fi
  echo "ERRO: nenhum runtime de container acessível (docker ou podman)." >&2
  exit 2
}

detect_runtime

for dep in openssl sha256sum; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERRO: dependência ausente no host: ${dep}" >&2; exit 2; }
done

RUN_ID="bkdrill-$(date +%s)-$$"
NETWORK_NAME="rewit-${RUN_ID}-net"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rewit-${RUN_ID}.XXXXXX")"
chmod 0755 "$WORK"

MOUNT_RO="ro"
MOUNT_RW="rw"
if [[ "$RUNTIME" == "podman" ]]; then
  MOUNT_RO="ro,z"
  MOUNT_RW="rw,z"
fi

CONTAINERS=()
FAILURES=0

cleanup() {
  local c
  for c in "${CONTAINERS[@]}"; do
    "$RUNTIME" rm -f -v "$c" >/dev/null 2>&1 || true
  done
  "$RUNTIME" network rm "$NETWORK_NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { printf '  [OK]    %s\n' "$1"; }
fail() { printf '  [FALHA] %s\n' "$1" >&2; FAILURES=$((FAILURES + 1)); }

rand_hex() { openssl rand -hex "$1"; }
rand_b64() { openssl rand -base64 "$1" | tr -d '\n'; }

# Credenciais efêmeras exclusivas desta execução (jamais impressas)
PG_ADMIN_USER="rewit_drill_su"
PG_ADMIN_PASS="$(rand_hex 20)"
MGD_ADMIN_USER="managed_admin"
MGD_ADMIN_PASS="$(rand_hex 20)"
MIG_USER="rewit_migrator"
MIG_PASS="$(rand_hex 20)"
BACKUP_USER="rewit_backup"
BACKUP_PASS="$(rand_hex 20)"
APP_PASS="$(rand_hex 20)"
MEDIA_PASS="$(rand_hex 20)"
MOD_PASS="$(rand_hex 20)"
ENC_PASSPHRASE="$(rand_hex 24)"
WRONG_PASSPHRASE="$(rand_hex 24)"
REDIS_PASS="$(rand_hex 20)"
S3_ACCESS_KEY="$(rand_hex 16)"
S3_SECRET_KEY="$(rand_hex 24)"
S3_BUCKET="rewit-drill-prod"
TRUSTSTORE_PASS="$(rand_hex 16)"
JWT_SECRET_VAL="$(rand_b64 40)"
PEPPER_SECRET_VAL="$(rand_b64 40)"
REFRESH_SECRET_VAL="$(rand_b64 40)"
MOD_AUDIT_SECRET_VAL="$(rand_b64 40)"
RATE_LIMIT_SECRET_VAL="$(rand_b64 40)"
EMAIL_RESERVATION_SECRET_VAL="$(rand_b64 40)"

SRC_DB="rewit_drill_src"
DST_DB="rewit_drill_dst"

# Identificadores sintéticos determinísticos (sem PII real)
SYN_USER1_ID="11111111-1111-4111-8111-111111111111"
SYN_USER2_ID="22222222-2222-4222-8222-222222222222"
SYN_USER1_EMAIL="synthetic-drill-user1@example.invalid"
SYN_USER2_EMAIL="synthetic-drill-user2@example.invalid"
SYN_PLACE_ID="33333333-3333-4333-8333-333333333333"
SYN_PLACE_SLUG="cafe-synthetic-drill-paulista"
SYN_PLACE_NAME="Café Sintético Paulista Drill"
SYN_REVIEW1_ID="44444444-4444-4444-8444-444444444444"
SYN_REVIEW2_ID="55555555-5555-4555-8555-555555555555"

ALL_SECRETS=(
  "$PG_ADMIN_PASS" "$MGD_ADMIN_PASS" "$MIG_PASS" "$BACKUP_PASS"
  "$APP_PASS" "$MEDIA_PASS" "$MOD_PASS" "$ENC_PASSPHRASE" "$WRONG_PASSPHRASE"
  "$REDIS_PASS" "$S3_SECRET_KEY" "$TRUSTSTORE_PASS"
  "$JWT_SECRET_VAL" "$PEPPER_SECRET_VAL" "$REFRESH_SECRET_VAL"
  "$MOD_AUDIT_SECRET_VAL" "$RATE_LIMIT_SECRET_VAL" "$EMAIL_RESERVATION_SECRET_VAL"
)

assert_no_leak_in_file() {
  local label="$1"
  local file="$2"
  local secret
  for secret in "${ALL_SECRETS[@]}"; do
    if grep -qF -- "$secret" "$file"; then
      fail "segredo vazado em ${label}"
      return 1
    fi
  done
  if grep -qF -- "$SYN_USER1_EMAIL" "$file" || grep -qF -- "$SYN_USER2_EMAIL" "$file"; then
    fail "e-mail sintético vazado em ${label}"
    return 1
  fi
  pass "nenhum segredo ou e-mail vazado em ${label}"
}

COMMON_LABELS=(
  --label "rewit.backup-drill=true"
  --label "rewit.backup-drill.run-id=${RUN_ID}"
)

echo "=== F2-DEPLOY-04.1: Drill Real de Backup, Restore e PITR Laboratorial (runtime=${RUNTIME}, run=${RUN_ID}) ==="

# ------------------------------------------------------------------------------
# 0. Localiza ou empacota o JAR executável do backend (PropertiesLauncher ZIP)
# ------------------------------------------------------------------------------
echo "== 0. Preparação do artefato JAR oficial (RewitMigrationRunner + API prod)"
APP_JAR="${BACKUP_DRILL_APP_JAR:-}"
if [[ -z "$APP_JAR" ]]; then
  EXISTING_JAR="$(find "${REPO_ROOT}/backend/target" -maxdepth 1 -type f -name 'rewit-backend-*.jar' ! -name '*.original' 2>/dev/null | head -n1 || true)"
  if [[ -n "$EXISTING_JAR" && -r "$EXISTING_JAR" ]]; then
    APP_JAR="$EXISTING_JAR"
    pass "reutilizando JAR já empacotado (${APP_JAR})"
  else
    PKG_LOG="${WORK}/mvn-package.log"
    if (cd "${REPO_ROOT}/backend" && ./mvnw -q -B -ntp -DskipTests package) >"$PKG_LOG" 2>&1; then
      APP_JAR="$(find "${REPO_ROOT}/backend/target" -maxdepth 1 -type f -name 'rewit-backend-*.jar' ! -name '*.original' | head -n1)"
      pass "JAR do backend empacotado via Maven Wrapper (${APP_JAR})"
    else
      cat "$PKG_LOG" >&2
      fail "falha ao empacotar JAR do backend"
      exit 1
    fi
  fi
fi

# Copia o JAR para staging com permissão somente leitura acessível ao container
JAR_DIR="${WORK}/app"
mkdir -p "$JAR_DIR"
cp "$APP_JAR" "${JAR_DIR}/app.jar"
chmod 0444 "${JAR_DIR}/app.jar"
chmod 0755 "$JAR_DIR"

# ------------------------------------------------------------------------------
# 1. Rede isolada, CA efêmera e certificados TLS (src, dst, redis, s3 + truststore)
# ------------------------------------------------------------------------------
echo "== 1. Rede descartável e certificados TLS efêmeros"
"$RUNTIME" network create "$NETWORK_NAME" >/dev/null

CERT_DIR="${WORK}/certs"
mkdir -p "$CERT_DIR"
chmod 0755 "$CERT_DIR"

openssl req -x509 -newkey rsa:2048 -sha256 -days 2 -nodes \
  -keyout "${CERT_DIR}/ca.key" -out "${CERT_DIR}/ca.crt" \
  -subj "/CN=rewit-drill-ephemeral-ca" >/dev/null 2>&1

issue_cert() {
  local name="$1"
  local dns="$2"
  local ext_file="${WORK}/${name}.ext"
  cat > "$ext_file" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${dns}
EOF
  openssl req -newkey rsa:2048 -nodes \
    -keyout "${CERT_DIR}/${name}.key" -out "${WORK}/${name}.csr" \
    -subj "/CN=${dns}" >/dev/null 2>&1
  openssl x509 -req -in "${WORK}/${name}.csr" \
    -CA "${CERT_DIR}/ca.crt" -CAkey "${CERT_DIR}/ca.key" -CAcreateserial \
    -out "${CERT_DIR}/${name}.crt" -days 2 -sha256 -extfile "$ext_file" >/dev/null 2>&1
  chmod 0644 "${CERT_DIR}/${name}.crt" "${CERT_DIR}/${name}.key"
}

issue_cert "pg-src" "rewit-pg-src"
issue_cert "pg-dst" "rewit-pg-dst"
issue_cert "redis" "rewit-drill-redis"
issue_cert "s3" "rewit-drill-s3"
chmod 0644 "${CERT_DIR}/ca.crt"

# Cria truststore JVM PKCS12 contendo a CA efêmera
TRUSTSTORE_CONTAINER="rewit-${RUN_ID}-truststore"
CONTAINERS+=("$TRUSTSTORE_CONTAINER")
TRUSTSTORE_PASS="$TRUSTSTORE_PASS" "$RUNTIME" run --rm --name "$TRUSTSTORE_CONTAINER" \
  "${COMMON_LABELS[@]}" \
  --user 0 \
  --entrypoint sh \
  -e TRUSTSTORE_PASS \
  -v "${CERT_DIR}:/certs:${MOUNT_RW}" \
  "$JRE_IMAGE" \
  -c 'cp "$JAVA_HOME/lib/security/cacerts" /certs/truststore.p12 && chmod 0644 /certs/truststore.p12 && "$JAVA_HOME/bin/keytool" -storepasswd -keystore /certs/truststore.p12 -storepass changeit -new "$TRUSTSTORE_PASS" >/dev/null 2>&1 && "$JAVA_HOME/bin/keytool" -importcert -noprompt -alias rewit-drill-ca -file /certs/ca.crt -keystore /certs/truststore.p12 -storepass "$TRUSTSTORE_PASS" >/dev/null 2>&1 && chmod 0644 /certs/truststore.p12'
pass "CA efêmera, certificados TLS e truststore JVM gerados"

# Staging dos scripts canônicos de provisionamento PostgreSQL e scripts de backup/restore
PG_STAGE="${WORK}/pg-stage"
SCRIPTS_STAGE="${WORK}/scripts-stage"
ARTIFACTS_DIR="${WORK}/artifacts"
mkdir -p "${PG_STAGE}/init" "${PG_STAGE}/sql" "$SCRIPTS_STAGE" "$ARTIFACTS_DIR"
cp "${REPO_ROOT}/infrastructure/postgres/init/"* "${PG_STAGE}/init/"
cp "${REPO_ROOT}/infrastructure/postgres/provision-runtime-role.sql" "${PG_STAGE}/sql/"
cp "$BACKUP_SCRIPT" "$RESTORE_SCRIPT" "$SCRIPTS_STAGE/"
chmod 0755 "${PG_STAGE}/init/02-create-app-role.sh" "${SCRIPTS_STAGE}/pg-logical-backup.sh" "${SCRIPTS_STAGE}/pg-logical-restore.sh"
chmod -R a+rX "$PG_STAGE" "$SCRIPTS_STAGE"
chmod 0777 "$ARTIFACTS_DIR"

# ------------------------------------------------------------------------------
# 2. Provisionamento de dois servidores PostgreSQL 18 + PostGIS 3.6 TLS independentes
# ------------------------------------------------------------------------------
echo "== 2. Provisionamento dos servidores descartáveis src e dst (topologia 03.5.1)"

start_pg_tls() {
  local cname="$1"
  local alias="$2"
  local dbname="$3"
  local cert_prefix="$4"
  CONTAINERS+=("$cname")
  POSTGRES_PASSWORD="$PG_ADMIN_PASS" APP_DB_PASSWORD="$APP_PASS" MEDIA_DB_PASSWORD="$MEDIA_PASS" MOD_DB_PASSWORD="$MOD_PASS" \
  "$RUNTIME" run -d --name "$cname" \
    "${COMMON_LABELS[@]}" \
    --network "$NETWORK_NAME" --network-alias "$alias" \
    -e "POSTGRES_USER=${PG_ADMIN_USER}" \
    -e POSTGRES_PASSWORD \
    -e "POSTGRES_DB=${dbname}" \
    -e APP_DB_USER=rewit_app -e APP_DB_PASSWORD \
    -e MEDIA_DB_USER=rewit_media -e MEDIA_DB_PASSWORD \
    -e MOD_DB_USER=rewit_mod -e MOD_DB_PASSWORD \
    -v "${PG_STAGE}/init:/docker-entrypoint-initdb.d:${MOUNT_RO}" \
    -v "${PG_STAGE}/sql:/opt/rewit/postgres:${MOUNT_RO}" \
    -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
    --entrypoint sh \
    "$PG_IMAGE" \
    -c "mkdir -p /tmp/pg-tls && cp /certs/${cert_prefix}.crt /tmp/pg-tls/server.crt && cp /certs/${cert_prefix}.key /tmp/pg-tls/server.key && chown -R postgres:postgres /tmp/pg-tls && chmod 0600 /tmp/pg-tls/server.key && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/pg-tls/server.crt -c ssl_key_file=/tmp/pg-tls/server.key" >/dev/null
}

wait_pg_ready() {
  local cname="$1"
  local dbname="$2"
  local ok=0
  for _ in $(seq 1 90); do
    if "$RUNTIME" logs "$cname" 2>&1 | grep -q 'PostgreSQL init process complete' \
       && "$RUNTIME" exec "$cname" pg_isready -h 127.0.0.1 -U "$PG_ADMIN_USER" -d "$dbname" >/dev/null 2>&1; then
      ok=1
      break
    fi
    sleep 1
  done
  (( ok == 1 ))
}

provision_managed_roles() {
  local cname="$1"
  local dbname="$2"
  local create_backup_role="$3"
  "$RUNTIME" exec "$cname" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$dbname" \
    -c "CREATE ROLE ${MGD_ADMIN_USER} WITH LOGIN NOSUPERUSER NOCREATEDB CREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;" \
    -c "GRANT CONNECT ON DATABASE ${dbname} TO ${MGD_ADMIN_USER};" \
    -c "GRANT USAGE, CREATE ON SCHEMA public TO ${MGD_ADMIN_USER} WITH GRANT OPTION;" >/dev/null
  printf '%s\n%s\n' "$MGD_ADMIN_PASS" "$MGD_ADMIN_PASS" | "$RUNTIME" exec -i "$cname" \
    setsid -w psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$dbname" -c "\\password ${MGD_ADMIN_USER}" >/dev/null 2>&1

  PGPASSWORD="$MGD_ADMIN_PASS" "$RUNTIME" exec -e PGPASSWORD "$cname" sh -c \
    'psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MGD_ADMIN_USER"' -d '"$dbname"' \
     -c "CREATE ROLE '"$MIG_USER"' WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT;" \
     -c "GRANT USAGE, CREATE ON SCHEMA public TO '"$MIG_USER"';"' >/dev/null
  printf '%s\n%s\n' "$MIG_PASS" "$MIG_PASS" | PGPASSWORD="$MGD_ADMIN_PASS" "$RUNTIME" exec -i -e PGPASSWORD "$cname" sh -c \
    'setsid -w psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MGD_ADMIN_USER"' -d '"$dbname"' -c "\password '"$MIG_USER"'"' >/dev/null 2>&1
  "$RUNTIME" exec "$cname" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$dbname" \
    -c "GRANT CONNECT ON DATABASE ${dbname} TO ${MIG_USER};" >/dev/null

  if [[ "$create_backup_role" == "yes" ]]; then
    PGPASSWORD="$MGD_ADMIN_PASS" "$RUNTIME" exec -e PGPASSWORD "$cname" sh -c \
      'psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MGD_ADMIN_USER"' -d '"$dbname"' \
       -c "CREATE ROLE '"$BACKUP_USER"' WITH LOGIN NOCREATEDB NOCREATEROLE NOINHERIT;" \
       -c "GRANT USAGE ON SCHEMA public TO '"$BACKUP_USER"';"' >/dev/null
    printf '%s\n%s\n' "$BACKUP_PASS" "$BACKUP_PASS" | PGPASSWORD="$MGD_ADMIN_PASS" "$RUNTIME" exec -i -e PGPASSWORD "$cname" sh -c \
      'setsid -w psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MGD_ADMIN_USER"' -d '"$dbname"' -c "\password '"$BACKUP_USER"'"' >/dev/null 2>&1
    "$RUNTIME" exec "$cname" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$dbname" \
      -c "GRANT CONNECT ON DATABASE ${dbname} TO ${BACKUP_USER};" >/dev/null
  fi
}

PG_SRC="rewit-${RUN_ID}-pg-src"
PG_DST="rewit-${RUN_ID}-pg-dst"
start_pg_tls "$PG_SRC" "rewit-pg-src" "$SRC_DB" "pg-src"
start_pg_tls "$PG_DST" "rewit-pg-dst" "$DST_DB" "pg-dst"

if wait_pg_ready "$PG_SRC" "$SRC_DB" && wait_pg_ready "$PG_DST" "$DST_DB"; then
  pass "ambos os servidores PostgreSQL 18 + PostGIS 3.6 TLS (src e dst) prontos"
else
  fail "servidores PostgreSQL TLS não ficaram prontos no prazo"
  exit 1
fi

provision_managed_roles "$PG_SRC" "$SRC_DB" "yes"
provision_managed_roles "$PG_DST" "$DST_DB" "yes"
pass "roles provisionadas nos dois servidores (managed_admin -> rewit_migrator + rewit_backup somente leitura + 3 roles runtime)"

# ------------------------------------------------------------------------------
# 3. Aplicação das migrations V1–V46 em src pelo runner oficial (RewitMigrationRunner)
# ------------------------------------------------------------------------------
echo "== 3. Aplicação de V1–V46 em src via RewitMigrationRunner oficial (TLS verify-full)"
SRC_JDBC_URL="jdbc:postgresql://rewit-pg-src:5432/${SRC_DB}?sslmode=verify-full&sslrootcert=/certs/ca.crt"
DST_JDBC_URL="jdbc:postgresql://rewit-pg-dst:5432/${DST_DB}?sslmode=verify-full&sslrootcert=/certs/ca.crt"

MIG_SRC_LOG="${WORK}/mig-src.log"
if DATABASE_URL="$SRC_JDBC_URL" FLYWAY_DB_USER="$MIG_USER" FLYWAY_DB_PASSWORD="$MIG_PASS" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
     -v "${JAR_DIR}:/app:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -e DATABASE_URL -e FLYWAY_DB_USER -e FLYWAY_DB_PASSWORD \
     "$JRE_IMAGE" \
     java -Dloader.main=com.rewit.migration.RewitMigrationRunner -jar /app/app.jar \
     >"$MIG_SRC_LOG" 2>&1; then
  if grep -q 'executadas=46' "$MIG_SRC_LOG" && grep -q 'versaoAtual=46' "$MIG_SRC_LOG" && grep -q 'rewit_assert_runtime_privileges=OK' "$MIG_SRC_LOG"; then
    pass "RewitMigrationRunner aplicou V1–V46 em src (executadas=46, versaoAtual=46, rewit_assert_runtime_privileges=OK)"
  else
    cat "$MIG_SRC_LOG" >&2
    fail "saída inesperada do RewitMigrationRunner em src"
  fi
else
  cat "$MIG_SRC_LOG" >&2
  fail "RewitMigrationRunner falhou em src"
  exit 1
fi
assert_no_leak_in_file "logs do RewitMigrationRunner em src" "$MIG_SRC_LOG"

# Concede leitura estrita à role dedicada rewit_backup (sem escrita/DDL) sobre objetos de src
PGPASSWORD="$MIG_PASS" "$RUNTIME" exec -e PGPASSWORD "$PG_SRC" sh -c \
  'psql -X -q -v ON_ERROR_STOP=1 -h rewit-pg-src -p 5432 -U '"$MIG_USER"' -d '"$SRC_DB"' \
   -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO '"$BACKUP_USER"';" \
   -c "GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO '"$BACKUP_USER"';"' >/dev/null

# Comprova que rewit_backup NÃO pode escrever nem criar objetos em src
if PGPASSWORD="$BACKUP_PASS" "$RUNTIME" exec -e PGPASSWORD "$PG_SRC" sh -c \
   'PGSSLMODE=verify-full PGSSLROOTCERT=/certs/ca.crt psql -X -q -v ON_ERROR_STOP=1 -h rewit-pg-src -p 5432 -U '"$BACKUP_USER"' -d '"$SRC_DB"' -c "CREATE TABLE public.should_fail_backup_ddl(id INT)"' >/dev/null 2>&1; then
  fail "rewit_backup não deveria conseguir executar DDL"
else
  pass "role dedicada rewit_backup confirmada estritamente somente leitura (DDL recusado)"
fi

# ------------------------------------------------------------------------------
# 4. Carga de dados 100% sintéticos em src sob identidade runtime rewit_app
# ------------------------------------------------------------------------------
echo "== 4. Inserção de dados 100% sintéticos em src (sob rewit_app via TLS verify-full)"
SYNTHETIC_HASH_1="pw2\$v1\$v1\$argon2id\$v=19\$m=19456,t=2,p=1\$syntheticSaltDrillOne123\$syntheticHashDrillValueOne123456"
SYNTHETIC_HASH_2="pw2\$v1\$v1\$argon2id\$v=19\$m=19456,t=2,p=1\$syntheticSaltDrillTwo456\$syntheticHashDrillValueTwo654321"

SEED_SQL="${WORK}/seed-synthetic.sql"
cat > "$SEED_SQL" <<EOF
BEGIN;
INSERT INTO public.users (id, email, password_hash, auth_provider, is_active, is_verified, role, account_status)
VALUES
  ('${SYN_USER1_ID}', '${SYN_USER1_EMAIL}', '${SYNTHETIC_HASH_1}', 'LOCAL', TRUE, TRUE, 'USER', 'ACTIVE'),
  ('${SYN_USER2_ID}', '${SYN_USER2_EMAIL}', '${SYNTHETIC_HASH_2}', 'LOCAL', TRUE, TRUE, 'USER', 'ACTIVE');

INSERT INTO public.profiles (user_id, handle, display_name, bio)
VALUES
  ('${SYN_USER1_ID}', 'drill_author_one', 'Autor Sintético Um', 'Perfil sintético de drill'),
  ('${SYN_USER2_ID}', 'drill_author_two', 'Autor Sintético Dois', 'Segundo perfil sintético');

INSERT INTO public.user_follows (follower_user_id, followed_user_id)
VALUES ('${SYN_USER2_ID}', '${SYN_USER1_ID}');

INSERT INTO public.rateable_targets (id, target_type)
VALUES ('${SYN_PLACE_ID}', 'PLACE');

INSERT INTO public.places (
  id, name, slug, category, description, address_text, city, state, country,
  coordinates, validation_radius_meters, origin, is_verified, status
) VALUES (
  '${SYN_PLACE_ID}',
  '${SYN_PLACE_NAME}',
  '${SYN_PLACE_SLUG}',
  'CAFE',
  'Estabelecimento 100% sintético para validação de backup/restore PostGIS',
  'Av. Paulista, 1000',
  'São Paulo',
  'SP',
  'BR',
  public.ST_GeogFromText('SRID=4326;POINT(-46.655981 -23.561414)'),
  250,
  'USER',
  FALSE,
  'ACTIVE'
);

INSERT INTO public.reviews (id, user_id, context_place_id, experience_text, is_anonymous, is_verified_on_site, status, visibility)
VALUES
  ('${SYN_REVIEW1_ID}', '${SYN_USER1_ID}', '${SYN_PLACE_ID}', 'Avaliação sintética identificada para drill de restauração', FALSE, FALSE, 'ACTIVE', 'PUBLIC'),
  ('${SYN_REVIEW2_ID}', '${SYN_USER2_ID}', '${SYN_PLACE_ID}', 'Avaliação sintética anônima preservando privacidade', TRUE, FALSE, 'ACTIVE', 'PUBLIC');

INSERT INTO public.review_targets (review_id, target_id, rating, specific_comment)
VALUES
  ('${SYN_REVIEW1_ID}', '${SYN_PLACE_ID}', 5.0, 'Excelente referência sintética'),
  ('${SYN_REVIEW2_ID}', '${SYN_PLACE_ID}', 4.0, 'Referência anônima sintética');

INSERT INTO public.check_ins (review_id, user_id, place_id, coordinates, distance_to_centroid_meters, status, verified_at)
VALUES ('${SYN_REVIEW1_ID}', '${SYN_USER1_ID}', '${SYN_PLACE_ID}', NULL, 18.50, 'VERIFIED', NOW());

INSERT INTO public.tags (code, display_name, category)
VALUES ('DRILL_CAFE_ESPECIAL', 'Café Especial Drill', 'EXPERIENCIA');

INSERT INTO public.review_tags (review_id, tag_id)
SELECT '${SYN_REVIEW1_ID}', id FROM public.tags WHERE code = 'DRILL_CAFE_ESPECIAL';
COMMIT;
EOF
chmod 0644 "$SEED_SQL"

if PGPASSWORD="$APP_PASS" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     -e PGPASSWORD -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/certs/ca.crt \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${SEED_SQL}:/tmp/seed.sql:${MOUNT_RO}" \
     "$PG_IMAGE" \
     psql -X -q -v ON_ERROR_STOP=1 --no-password -h rewit-pg-src -p 5432 -U rewit_app -d "$SRC_DB" -f /tmp/seed.sql >/dev/null; then
  pass "dados sintéticos inseridos sob rewit_app em src (users, profiles, follows, places/PostGIS, reviews, check_ins, tags)"
else
  fail "falha ao inserir dados sintéticos em src"
  exit 1
fi

# ------------------------------------------------------------------------------
# 5. Execução do backup lógico (pg-logical-backup.sh) + testes de segurança
# ------------------------------------------------------------------------------
echo "== 5. Backup lógico criptografado via scripts/deploy/pg-logical-backup.sh (como rewit_backup)"

# 5a. Recusa gravar artefato dentro de um repositório Git
GIT_REFUSE_LOG="${WORK}/backup-git-refuse.log"
mkdir -p "${WORK}/fake-git-repo/.git"
if PGPASSWORD="$BACKUP_PASS" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     -e PGPASSWORD \
     -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${WORK}/fake-git-repo:/workspace:${MOUNT_RW}" \
     "$PG_IMAGE" \
     bash -c 'git config --global --add safe.directory /workspace >/dev/null 2>&1 || true; /opt/rewit/deploy/pg-logical-backup.sh --host rewit-pg-src --dbname '"$SRC_DB"' --user '"$BACKUP_USER"' --sslrootcert /certs/ca.crt --output /workspace/forbidden.dump' \
     >"$GIT_REFUSE_LOG" 2>&1; then
  # Caso git não esteja instalado na imagem do postgres, testamos no host diretamente
  if PGPASSWORD="$BACKUP_PASS" "$BACKUP_SCRIPT" --host 127.0.0.1 --dbname "$SRC_DB" --user "$BACKUP_USER" --output "${REPO_ROOT}/forbidden-backup-check.dump" >"$GIT_REFUSE_LOG" 2>&1; then
    fail "pg-logical-backup.sh deveria recusar gravação dentro de repositório Git"
  else
    pass "pg-logical-backup.sh recusa gravação de dump dentro de repositório Git"
  fi
else
  # Garante teste explícito no host onde `git` está presente
  if PGPASSWORD="$BACKUP_PASS" "$BACKUP_SCRIPT" --host 127.0.0.1 --dbname "$SRC_DB" --user "$BACKUP_USER" --output "${REPO_ROOT}/forbidden-backup-check.dump" >"$GIT_REFUSE_LOG" 2>&1; then
    fail "pg-logical-backup.sh no host deveria recusar gravação dentro de repositório Git"
  elif grep -q 'repositório Git' "$GIT_REFUSE_LOG"; then
    pass "pg-logical-backup.sh recusa gravação de dump dentro de repositório Git"
  else
    cat "$GIT_REFUSE_LOG" >&2
    fail "pg-logical-backup.sh falhou por motivo inesperado ao testar proteção contra repo Git"
  fi
fi

# 5a-extra. Recusa role de runtime (rewit_app) e frase-chave curta (<16 chars) no pg-logical-backup.sh
rc=0
PGPASSWORD="$APP_PASS" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  -e PGPASSWORD \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user rewit_app --output /artifacts/forbidden-role.dump >/dev/null 2>&1 || rc=$?
if (( rc == 2 )); then
  pass "pg-logical-backup.sh recusa role de runtime rewit_app (exit=2)"
else
  fail "pg-logical-backup.sh deveria recusar rewit_app com exit=2 (obtido=${rc})"
fi

rc=0
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="curta123" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" \
    --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/forbidden-shortkey.dump.enc >/dev/null 2>&1 || rc=$?
if (( rc == 2 )); then
  pass "pg-logical-backup.sh recusa frase-chave de criptografia curta (<16 chars, exit=2)"
else
  fail "pg-logical-backup.sh deveria recusar frase-chave curta com exit=2 (obtido=${rc})"
fi

# 5b. Backup real criptografado (AES-256-CBC PBKDF2 + SHA-256)
BACKUP_LOG="${WORK}/backup-enc.log"
if PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
     -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
     "$PG_IMAGE" \
     /opt/rewit/deploy/pg-logical-backup.sh \
       --host rewit-pg-src \
       --port 5432 \
       --dbname "$SRC_DB" \
       --user "$BACKUP_USER" \
       --sslrootcert /certs/ca.crt \
       --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
       --output /artifacts/rewit-drill.dump.enc \
     >"$BACKUP_LOG" 2>&1; then
  pass "backup lógico custom criptografado (AES-256-CBC + SHA-256) concluído como rewit_backup"
else
  cat "$BACKUP_LOG" >&2
  fail "falha ao gerar backup lógico criptografado"
  exit 1
fi
assert_no_leak_in_file "logs do pg-logical-backup.sh" "$BACKUP_LOG"

DUMP_MODE="$(stat -c '%a' "${ARTIFACTS_DIR}/rewit-drill.dump.enc")"
SHA_MODE="$(stat -c '%a' "${ARTIFACTS_DIR}/rewit-drill.dump.enc.sha256")"
if [[ "$DUMP_MODE" == "600" && "$SHA_MODE" == "600" ]]; then
  pass "permissões estritas 0600 comprovadas no artefato criptografado e no arquivo .sha256"
else
  fail "permissões inesperadas nos artefatos (dump=${DUMP_MODE}, sha256=${SHA_MODE})"
fi

# 5c. Recusa sobrescrita de artefato existente
if PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
     -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
     "$PG_IMAGE" \
     /opt/rewit/deploy/pg-logical-backup.sh \
       --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" --sslrootcert /certs/ca.crt \
       --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/rewit-drill.dump.enc >/dev/null 2>&1; then
  fail "pg-logical-backup.sh não deveria sobrescrever artefato existente"
else
  pass "pg-logical-backup.sh recusa sobrescrever artefato existente"
fi

# ------------------------------------------------------------------------------
# 6. Cenários fail-closed de rejeição (corrupção, truncamento, banco persistente e não vazio)
# ------------------------------------------------------------------------------
echo "== 6. Cenários fail-closed de rejeição no pg-logical-restore.sh"

# 6a. Artefato adulterado (checksum SHA-256 divergente)
cp "${ARTIFACTS_DIR}/rewit-drill.dump.enc" "${ARTIFACTS_DIR}/tampered.dump.enc"
printf 'CORRUPTED_BYTES' >> "${ARTIFACTS_DIR}/tampered.dump.enc"
chmod 0600 "${ARTIFACTS_DIR}/tampered.dump.enc"

rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/tampered.dump.enc \
    --sha256-file /artifacts/rewit-drill.dump.enc.sha256 \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
if (( rc == 4 )); then
  pass "artefato adulterado rejeitado antes de conectar via verificação SHA-256 (exit=4)"
else
  fail "artefato adulterado deveria retornar exit=4 (obtido=${rc})"
fi

# 6b. Frase-chave de descriptografia incorreta
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$WRONG_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc \
    --sha256-file /artifacts/rewit-drill.dump.enc.sha256 \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
if (( rc == 4 )); then
  pass "frase-chave incorreta rejeitada de forma fail-closed (exit=4)"
else
  fail "frase-chave incorreta deveria retornar exit=4 (obtido=${rc})"
fi

# 6c. Arquivo custom-format truncado/corrompido (sem criptografia)
head -c 64 "${ARTIFACTS_DIR}/rewit-drill.dump.enc" > "${ARTIFACTS_DIR}/truncated.dump"
chmod 0600 "${ARTIFACTS_DIR}/truncated.dump"
rc=0
PGPASSWORD="$MIG_PASS" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/truncated.dump >/dev/null 2>&1 || rc=$?
if (( rc == 4 )); then
  pass "artefato truncado/corrompido rejeitado por pg_restore --list antes de tocar no destino (exit=4)"
else
  fail "artefato truncado deveria retornar exit=4 (obtido=${rc})"
fi

# 6d. Rejeição de bancos persistentes/reservados (rewit_dev, rewit_ext, postgres) e role runtime (rewit_app)
blocked_targets_ok=1
for forbidden_db in rewit_dev rewit_ext rewit_external_test postgres; do
  rc=0
  PGPASSWORD="$MIG_PASS" \
  "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
    -e PGPASSWORD \
    -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
    -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
    "$PG_IMAGE" \
    /opt/rewit/deploy/pg-logical-restore.sh \
      --host rewit-pg-dst --dbname "$forbidden_db" --user "$MIG_USER" \
      --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc=$?
  if (( rc != 2 )); then
    fail "database proibido '${forbidden_db}' deveria retornar exit=2 (obtido=${rc})"
    blocked_targets_ok=0
  fi
done
if (( blocked_targets_ok == 1 )); then
  pass "databases persistentes/reservados (rewit_dev, rewit_ext, rewit_external_test, postgres) recusados com exit=2"
fi

rc=0
PGPASSWORD="$APP_PASS" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  -e PGPASSWORD \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --user rewit_app \
    --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc=$?
if (( rc == 2 )); then
  pass "role de runtime (rewit_app) recusada como identidade de restore (exit=2)"
else
  fail "role de runtime deveria ser recusada no restore com exit=2 (obtido=${rc})"
fi

# 6e. Rejeição de banco destino não vazio (tenta restaurar sobre src -> exit=3 sem sobrescrever!)
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc \
    --sha256-file /artifacts/rewit-drill.dump.enc.sha256 \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
if (( rc == 3 )); then
  pass "database destino não vazio (src) recusado de forma fail-closed contra sobrescrita (exit=3)"
else
  fail "database destino não vazio deveria retornar exit=3 (obtido=${rc})"
fi

# Confirma que dst permaneceu 100% vazio após todos os cenários rejeitados
DST_TABLES_BEFORE="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" -c "SELECT COUNT(*) FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'spatial_ref_sys'")"
if [[ "$DST_TABLES_BEFORE" == "0" ]]; then
  pass "database dst permaneceu intocado (0 tabelas de domínio) após todos os casos rejeitados"
else
  fail "dst não deveria conter tabelas antes do restore válido (encontradas=${DST_TABLES_BEFORE})"
fi

# ------------------------------------------------------------------------------
# 7. Restauração real em dst (servidor PostgreSQL 18 + PostGIS 3.6 independente)
# ------------------------------------------------------------------------------
echo "== 7. Restauração lógica no servidor independente dst via scripts/deploy/pg-logical-restore.sh"
RESTORE_LOG="${WORK}/restore-dst.log"
if PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
     -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
     "$PG_IMAGE" \
     /opt/rewit/deploy/pg-logical-restore.sh \
       --host rewit-pg-dst \
       --port 5432 \
       --dbname "$DST_DB" \
       --user "$MIG_USER" \
       --sslrootcert /certs/ca.crt \
       --input /artifacts/rewit-drill.dump.enc \
       --sha256-file /artifacts/rewit-drill.dump.enc.sha256 \
       --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
     >"$RESTORE_LOG" 2>&1; then
  pass "pg-logical-restore.sh concluiu restauração e verificações pós-restore em dst (exit=0)"
else
  cat "$RESTORE_LOG" >&2
  fail "pg-logical-restore.sh falhou em dst"
  exit 1
fi
assert_no_leak_in_file "logs do pg-logical-restore.sh" "$RESTORE_LOG"

# ------------------------------------------------------------------------------
# 8. Verificações profundas de integridade em dst (dados, PostGIS, Flyway, triggers, roles)
# ------------------------------------------------------------------------------
echo "== 8. Auditoria pós-restauração em dst (dados, PostGIS, Flyway, triggers, funções e roles)"

dst_sql_as() {
  local role="$1"
  local pw="$2"
  local sql="$3"
  PGPASSWORD="$pw" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
    --network "$NETWORK_NAME" \
    -e PGPASSWORD -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/certs/ca.crt \
    -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
    "$PG_IMAGE" \
    psql -X -q -At -v ON_ERROR_STOP=1 --no-password -h rewit-pg-dst -p 5432 -U "$role" -d "$DST_DB" -c "$sql"
}

COUNTS_DST="$(dst_sql_as rewit_app "$APP_PASS" "SELECT (SELECT COUNT(*) FROM users), (SELECT COUNT(*) FROM profiles), (SELECT COUNT(*) FROM user_follows), (SELECT COUNT(*) FROM places), (SELECT COUNT(*) FROM reviews WHERE is_verified_on_site = TRUE), (SELECT COUNT(*) FROM reviews), (SELECT COUNT(*) FROM review_targets), (SELECT COUNT(*) FROM check_ins), (SELECT COUNT(*) FROM tags WHERE code = 'DRILL_CAFE_ESPECIAL'), (SELECT COUNT(*) FROM review_tags)")"
if [[ "$COUNTS_DST" == "2|2|1|1|1|2|2|1|1|1" ]]; then
  pass "contagem íntegra de todos os dados sintéticos restaurados em dst (2|2|1|1|1|2|2|1|1|1)"
else
  fail "divergência na contagem de dados restaurados em dst: ${COUNTS_DST}"
fi

SPATIAL_CHECK="$(dst_sql_as rewit_app "$APP_PASS" "SELECT slug, ROUND(public.ST_Distance(coordinates, public.ST_GeogFromText('SRID=4326;POINT(-46.655981 -23.561414)'))::numeric, 2) FROM public.places WHERE public.ST_DWithin(coordinates, public.ST_GeogFromText('SRID=4326;POINT(-46.6560 -23.5615)'), 100)")"
if [[ "$SPATIAL_CHECK" == "${SYN_PLACE_SLUG}|0.00" ]]; then
  pass "consulta espacial PostGIS (ST_DWithin + ST_Distance) validada no local restaurado"
else
  fail "falha na consulta espacial PostGIS após restore: ${SPATIAL_CHECK}"
fi

UNACCENT_CHECK="$(dst_sql_as rewit_app "$APP_PASS" "SELECT public.rewit_search_normalize('Café São Paulo')")"
if [[ "$UNACCENT_CHECK" == "cafe sao paulo" ]]; then
  pass "extensão unaccent e função rewit_search_normalize operacionais em dst"
else
  fail "rewit_search_normalize divergente em dst: ${UNACCENT_CHECK}"
fi

# Confirma constraints, índices (incl. V16 e GIN), triggers de guarda V44-V46 e 5 funções SECURITY DEFINER
SCHEMA_AUDIT="$(dst_sql_as "$MIG_USER" "$MIG_PASS" "SELECT
  (SELECT COUNT(*) FROM public.flyway_schema_history WHERE version IS NOT NULL AND success = TRUE),
  (SELECT COUNT(*) FROM public.flyway_schema_history WHERE version IS NOT NULL AND success = FALSE),
  (SELECT COUNT(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname='public' AND c.relname='idx_auth_sessions_replaced_by_session_id' AND i.indisvalid AND i.indisready),
  (SELECT COUNT(*) FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname='public' AND NOT t.tgisinternal AND t.tgname IN ('trg_guard_user_role_assignment','trg_guard_auth_session_integrity','trg_a_guard_places_governance','trg_guard_storage_quarantine_integrity')),
  (SELECT COUNT(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname='public' AND p.prosecdef AND p.proname IN ('rewit_purge_expired_auth_sessions','rewit_purge_deleted_user_auth_sessions','rewit_auto_resolve_removed_place_media_reports','rewit_release_place_quarantine_entry','rewit_confirm_storage_quarantine_entry')),
  (SELECT COUNT(*) FROM pg_constraint con JOIN pg_namespace n ON n.oid = con.connamespace WHERE n.nspname='public' AND con.conname IN ('uq_places_slug','chk_users_active_not_deleted','chk_checkin_coordinates_null'))")"
if [[ "$SCHEMA_AUDIT" == "46|0|1|4|5|3" ]]; then
  pass "histórico Flyway (46/0), índice V16 válido, 4 triggers de guarda, 5 funções SECURITY DEFINER e constraints essenciais verificados em dst"
else
  fail "auditoria estrutural em dst divergente (esperado 46|0|1|4|5|3, obtido ${SCHEMA_AUDIT})"
fi

# Runner oficial contra dst comprova checksums idênticos das 46 migrations + idempotência (executadas=0) + assertion OK
MIG_DST_LOG="${WORK}/mig-dst-verify.log"
if DATABASE_URL="$DST_JDBC_URL" FLYWAY_DB_USER="$MIG_USER" FLYWAY_DB_PASSWORD="$MIG_PASS" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     --network "$NETWORK_NAME" \
     --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
     -v "${JAR_DIR}:/app:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -e DATABASE_URL -e FLYWAY_DB_USER -e FLYWAY_DB_PASSWORD \
     "$JRE_IMAGE" \
     java -Dloader.main=com.rewit.migration.RewitMigrationRunner -jar /app/app.jar \
     >"$MIG_DST_LOG" 2>&1; then
  if grep -q 'executadas=0' "$MIG_DST_LOG" && grep -q 'versaoAtual=46' "$MIG_DST_LOG" && grep -q 'totalAplicadas=46' "$MIG_DST_LOG" && grep -q 'rewit_assert_runtime_privileges=OK' "$MIG_DST_LOG"; then
    pass "RewitMigrationRunner validou checksums V1–V46 e privilégios em dst (executadas=0, totalAplicadas=46, OK)"
  else
    cat "$MIG_DST_LOG" >&2
    fail "validação do RewitMigrationRunner em dst divergente"
  fi
else
  cat "$MIG_DST_LOG" >&2
  fail "RewitMigrationRunner rejeitou o banco restaurado dst"
fi
assert_no_leak_in_file "logs do RewitMigrationRunner em dst" "$MIG_DST_LOG"

# Isolamento e menor privilégio das 3 roles runtime em dst
ROLE_LOGIN_APP="$(dst_sql_as rewit_app "$APP_PASS" "SELECT session_user || '|' || current_user")"
ROLE_LOGIN_MEDIA="$(dst_sql_as rewit_media "$MEDIA_PASS" "SELECT session_user || '|' || current_user")"
ROLE_LOGIN_MOD="$(dst_sql_as rewit_mod "$MOD_PASS" "SELECT session_user || '|' || current_user")"
if [[ "$ROLE_LOGIN_APP" == "rewit_app|rewit_app" && "$ROLE_LOGIN_MEDIA" == "rewit_media|rewit_media" && "$ROLE_LOGIN_MOD" == "rewit_mod|rewit_mod" ]]; then
  pass "login TLS verify-full confirmado para rewit_app, rewit_media e rewit_mod em dst"
else
  fail "falha de login das roles runtime em dst (${ROLE_LOGIN_APP}, ${ROLE_LOGIN_MEDIA}, ${ROLE_LOGIN_MOD})"
fi

if dst_sql_as rewit_app "$APP_PASS" "SELECT public.rewit_assert_runtime_privileges()" >/dev/null 2>&1; then
  fail "rewit_app não deveria poder executar rewit_assert_runtime_privileges()"
else
  pass "rewit_app impedida de executar rewit_assert_runtime_privileges() em dst"
fi

if dst_sql_as rewit_app "$APP_PASS" "DELETE FROM public.auth_sessions" >/dev/null 2>&1; then
  fail "rewit_app não deveria possuir DELETE em auth_sessions após restore"
else
  pass "revogação de DELETE em auth_sessions preservada para rewit_app após restore"
fi

if dst_sql_as rewit_app "$APP_PASS" "CREATE TABLE public.should_fail_app_ddl(id INT)" >/dev/null 2>&1; then
  fail "rewit_app não deveria possuir CREATE em public após restore"
else
  pass "rewit_app impedida de executar DDL em public após restore"
fi

if dst_sql_as rewit_app "$APP_PASS" "SET ROLE rewit_mod" >/dev/null 2>&1 \
   || dst_sql_as rewit_media "$MEDIA_PASS" "SET ROLE rewit_mod" >/dev/null 2>&1 \
   || dst_sql_as rewit_mod "$MOD_PASS" "SET ROLE rewit_app" >/dev/null 2>&1; then
  fail "SET ROLE cruzado entre roles runtime deveria falhar após restore"
else
  pass "isolamento de SET ROLE entre rewit_app, rewit_media e rewit_mod preservado em dst"
fi

# ------------------------------------------------------------------------------
# 9. Inicialização real da API `prod` contra o banco restaurado `dst` + smoke HTTP
# ------------------------------------------------------------------------------
echo "== 9. Inicialização real da API prod contra dst (validadores + readiness + smoke HTTP)"

REDIS_CONTAINER="rewit-${RUN_ID}-redis"
CONTAINERS+=("$REDIS_CONTAINER")
REDIS_PASS="$REDIS_PASS" "$RUNTIME" run -d --name "$REDIS_CONTAINER" \
  "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" --network-alias rewit-drill-redis \
  -e REDIS_PASS \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  "$REDIS_IMAGE" \
  sh -c 'exec redis-server --port 0 --tls-port 6380 --tls-cert-file /certs/redis.crt --tls-key-file /certs/redis.key --tls-ca-cert-file /certs/ca.crt --tls-auth-clients no --requirepass "$REDIS_PASS"' >/dev/null

S3_CONTAINER="rewit-${RUN_ID}-s3"
CONTAINERS+=("$S3_CONTAINER")
AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY" \
"$RUNTIME" run -d --name "$S3_CONTAINER" \
  "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" --network-alias rewit-drill-s3 \
  -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e "S3_BUCKET=${S3_BUCKET}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  "$S3_IMAGE" \
  mini -dir=/data -s3.port=8333 -s3.port.https=8443 -s3.cert.file=/certs/s3.crt -s3.key.file=/certs/s3.key -bucket="$S3_BUCKET" >/dev/null

redis_ready=0
for _ in $(seq 1 45); do
  if REDIS_PASS="$REDIS_PASS" "$RUNTIME" exec -e REDIS_PASS "$REDIS_CONTAINER" sh -c \
     'redis-cli --tls --cacert /certs/ca.crt -h rewit-drill-redis -p 6380 -a "$REDIS_PASS" --no-auth-warning PING' 2>/dev/null | grep -qx 'PONG'; then
    redis_ready=1
    break
  fi
  sleep 1
done
if (( redis_ready == 1 )); then
  pass "Redis 8 TLS auxiliar pronto (validação CA + SAN rewit-drill-redis)"
else
  fail "Redis TLS auxiliar não ficou pronto"
  exit 1
fi

s3_ready=0
for _ in $(seq 1 60); do
  if "$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" "$PG_IMAGE" \
     sh -c 'printf "GET / HTTP/1.1\r\nHost: rewit-drill-s3\r\nConnection: close\r\n\r\n" | openssl s_client -connect rewit-drill-s3:8443 -CAfile /certs/ca.crt -verify_return_error -servername rewit-drill-s3 -quiet 2>/dev/null | grep -q "HTTP/1\."' >/dev/null 2>&1; then
    s3_ready=1
    break
  fi
  sleep 1
done
if (( s3_ready == 1 )); then
  pass "SeaweedFS S3 HTTPS auxiliar pronto (validação CA + SAN rewit-drill-s3)"
else
  "$RUNTIME" logs "$S3_CONTAINER" >&2 || true
  fail "SeaweedFS S3 HTTPS auxiliar não ficou pronto"
  exit 1
fi

JVM_TLS_OPTS="-XX:MaxRAMPercentage=75.0 -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError -Djavax.net.ssl.trustStore=/certs/truststore.p12 -Djavax.net.ssl.trustStorePassword=${TRUSTSTORE_PASS} -Djavax.net.ssl.trustStoreType=PKCS12"
API_CONTAINER="rewit-${RUN_ID}-api-dst"
CONTAINERS+=("$API_CONTAINER")
env \
  "DATABASE_URL=${DST_JDBC_URL}" \
  "APP_DB_PASSWORD=${APP_PASS}" \
  "MEDIA_DB_PASSWORD=${MEDIA_PASS}" \
  "MOD_DB_PASSWORD=${MOD_PASS}" \
  "REDIS_PASSWORD=${REDIS_PASS}" \
  "OBJECT_STORAGE_ACCESS_KEY=${S3_ACCESS_KEY}" \
  "OBJECT_STORAGE_SECRET_KEY=${S3_SECRET_KEY}" \
  "JWT_SECRET=${JWT_SECRET_VAL}" \
  "PASSWORD_PEPPER_SECRET=${PEPPER_SECRET_VAL}" \
  "REFRESH_TOKEN_SECRET=${REFRESH_SECRET_VAL}" \
  "MODERATION_AUDIT_SECRET=${MOD_AUDIT_SECRET_VAL}" \
  "RATE_LIMIT_KEY_SECRET=${RATE_LIMIT_SECRET_VAL}" \
  "ACCOUNT_EMAIL_RESERVATION_SECRET=${EMAIL_RESERVATION_SECRET_VAL}" \
  "JAVA_OPTS=${JVM_TLS_OPTS}" \
  "$RUNTIME" run -d --name "$API_CONTAINER" \
    "${COMMON_LABELS[@]}" \
    --network "$NETWORK_NAME" --network-alias rewit-drill-api \
    --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
    -v "${JAR_DIR}:/app:${MOUNT_RO}" \
    -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
    -e SPRING_PROFILES_ACTIVE=prod \
    -e ENVIRONMENT=prod \
    -e DATABASE_URL \
    -e APP_DB_USER=rewit_app -e APP_DB_PASSWORD \
    -e MEDIA_DB_USER=rewit_media -e MEDIA_DB_PASSWORD \
    -e MOD_DB_USER=rewit_mod -e MOD_DB_PASSWORD \
    -e REDIS_HOST=rewit-drill-redis -e REDIS_PORT=6380 -e REDIS_PASSWORD -e REDIS_SSL_ENABLED=true \
    -e OBJECT_STORAGE_ENDPOINT=https://rewit-drill-s3:8443 \
    -e OBJECT_STORAGE_ACCESS_KEY -e OBJECT_STORAGE_SECRET_KEY \
    -e "OBJECT_STORAGE_BUCKET=${S3_BUCKET}" -e OBJECT_STORAGE_AUTO_CREATE_BUCKET=false \
    -e JWT_SECRET -e PASSWORD_PEPPER_SECRET -e PASSWORD_PEPPER_KEY_ID=v1 \
    -e REFRESH_TOKEN_SECRET -e MODERATION_AUDIT_SECRET -e MODERATION_AUDIT_KEY_ID=v1 \
    -e RATE_LIMIT_KEY_SECRET -e ACCOUNT_EMAIL_RESERVATION_SECRET \
    -e JAVA_OPTS \
    "$JRE_IMAGE" \
    sh -c 'exec java $JAVA_OPTS -jar /app/app.jar' >/dev/null

http_get_api() {
  local path="$1"
  local bearer="${2:-}"
  "$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
    -e "HTTP_PATH=${path}" -e "HTTP_BEARER=${bearer}" "$PG_IMAGE" \
    bash -c '
      exec 3<>/dev/tcp/rewit-drill-api/8080
      if [[ -n "$HTTP_BEARER" ]]; then
        printf "GET %s HTTP/1.1\r\nHost: rewit-drill-api\r\nAuthorization: Bearer %s\r\nConnection: close\r\n\r\n" "$HTTP_PATH" "$HTTP_BEARER" >&3
      else
        printf "GET %s HTTP/1.1\r\nHost: rewit-drill-api\r\nConnection: close\r\n\r\n" "$HTTP_PATH" >&3
      fi
      cat <&3
    ' 2>/dev/null || true
}

http_post_json_api() {
  local path="$1"
  local body="$2"
  "$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
    -e "HTTP_PATH=${path}" -e "HTTP_BODY=${body}" "$PG_IMAGE" \
    bash -c '
      exec 3<>/dev/tcp/rewit-drill-api/8080
      len=${#HTTP_BODY}
      printf "POST %s HTTP/1.1\r\nHost: rewit-drill-api\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" "$HTTP_PATH" "$len" "$HTTP_BODY" >&3
      cat <&3
    ' 2>/dev/null || true
}

api_ready=0
for _ in $(seq 1 90); do
  api_state="$("$RUNTIME" inspect -f '{{.State.Status}}' "$API_CONTAINER" 2>/dev/null || echo "gone")"
  if [[ "$api_state" == "exited" || "$api_state" == "dead" || "$api_state" == "stopped" ]]; then
    break
  fi
  ready_resp="$(http_get_api "/readyz")"
  if printf '%s' "$ready_resp" | grep -q 'HTTP/1\.1 200' && printf '%s' "$ready_resp" | grep -q '"status":"UP"'; then
    api_ready=1
    break
  fi
  sleep 1
done

API_LOG="${WORK}/api-dst.log"
"$RUNTIME" logs "$API_CONTAINER" >"$API_LOG" 2>&1 || true

if (( api_ready == 1 )); then
  pass "API prod iniciada contra banco restaurado dst (/readyz retornou HTTP 200 UP)"
else
  cat "$API_LOG" >&2
  fail "API prod não atingiu readiness UP contra o banco restaurado dst"
fi

LIVEZ_RESP="$(http_get_api "/livez")"
if printf '%s' "$LIVEZ_RESP" | grep -q 'HTTP/1\.1 200' && printf '%s' "$LIVEZ_RESP" | grep -q '"status":"UP"'; then
  pass "liveness probe /livez retornou HTTP 200 UP na API conectada a dst"
else
  fail "liveness probe /livez falhou na API conectada a dst"
fi

if grep -q 'Validação somente leitura do schema Flyway aprovada (rewit_app, readOnly=true): versaoAtual=46, migrationsAplicadas=46, pendentes=0' "$API_LOG"; then
  pass "ReadOnlyFlywaySchemaValidator e PostgresRuntimeRoleIdentityValidator aprovados no banco restaurado"
else
  fail "confirmação de ReadOnlyFlywaySchemaValidator ausente nos logs da API"
fi

SMOKE_USER_PASS="Dr1ll!$(rand_hex 10)"
REGISTER_BODY="{\"email\":\"drill-smoke@rewit.invalid\",\"password\":\"${SMOKE_USER_PASS}\",\"handle\":\"drill_smoke_usr\",\"displayName\":\"Smoke Drill\"}"
REGISTER_RESP="$(http_post_json_api "/api/v1/auth/register" "$REGISTER_BODY")"
ACCESS_TOKEN="$(printf '%s' "$REGISTER_RESP" | grep -oE '"accessToken":"[^"]+"' | head -n1 | sed 's/^"accessToken":"//; s/"$//')"
if printf '%s' "$REGISTER_RESP" | grep -qE 'HTTP/1\.1 20[01]' && [[ -n "$ACCESS_TOKEN" ]]; then
  pass "smoke test HTTP POST /api/v1/auth/register emitiu JWT válido contra o banco restaurado dst"
else
  fail "smoke test HTTP POST /api/v1/auth/register falhou na API conectada a dst"
fi

PLACE_HTTP_BODY="$(http_get_api "/api/v1/places/${SYN_PLACE_ID}" "$ACCESS_TOKEN")"
if printf '%s' "$PLACE_HTTP_BODY" | grep -q 'HTTP/1\.1 200' && printf '%s' "$PLACE_HTTP_BODY" | grep -qF "$SYN_PLACE_SLUG" && printf '%s' "$PLACE_HTTP_BODY" | grep -qF "$SYN_PLACE_NAME"; then
  pass "smoke test HTTP autenticado GET /api/v1/places/${SYN_PLACE_ID} retornou 200 com o local sintético restaurado"
else
  fail "smoke test HTTP em /api/v1/places/${SYN_PLACE_ID} falhou ou divergiu: ${PLACE_HTTP_BODY}"
fi
assert_no_leak_in_file "logs da API prod conectada ao banco restaurado" "$API_LOG"

# Confirma que o banco de origem src permaneceu integralmente preservado
SRC_PLACES_AFTER="$("$RUNTIME" exec "$PG_SRC" psql -X -q -At -U "$PG_ADMIN_USER" -d "$SRC_DB" -c "SELECT COUNT(*) FROM public.places WHERE slug = '${SYN_PLACE_SLUG}'")"
if [[ "$SRC_PLACES_AFTER" == "1" ]]; then
  pass "banco de origem src preservado intacto durante todo o drill"
else
  fail "banco de origem src alterado inesperadamente (places=${SRC_PLACES_AFTER})"
fi

# ------------------------------------------------------------------------------
# 10. Parte B — Demonstração Laboratorial Separada de WAL Archiving e PITR
#     (LABORATÓRIO DESCARTÁVEL — NÃO equivale a PITR gerenciado de produção)
# ------------------------------------------------------------------------------
echo "== 10. [LABORATÓRIO] Demonstração isolada de WAL Archiving e PITR por timestamp"

PITR_WAL_DIR="${WORK}/pitr-wal"
PITR_BASE_DIR="${WORK}/pitr-base"
mkdir -p "$PITR_WAL_DIR" "$PITR_BASE_DIR"
chmod 0777 "$PITR_WAL_DIR" "$PITR_BASE_DIR"

PITR_SRC="rewit-${RUN_ID}-pitr-src"
CONTAINERS+=("$PITR_SRC")
POSTGRES_PASSWORD="$PG_ADMIN_PASS" "$RUNTIME" run -d --name "$PITR_SRC" \
  "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e "POSTGRES_USER=${PG_ADMIN_USER}" \
  -e POSTGRES_PASSWORD \
  -e "POSTGRES_DB=rewit_pitr_lab" \
  -v "${PITR_WAL_DIR}:/wal-archive:${MOUNT_RW}" \
  -v "${PITR_BASE_DIR}:/basebackup:${MOUNT_RW}" \
  "$PG_IMAGE" \
  postgres -c wal_level=replica -c archive_mode=on -c "archive_command=cp %p /wal-archive/%f" -c archive_timeout=10 >/dev/null

if wait_pg_ready "$PITR_SRC" "rewit_pitr_lab"; then
  pass "[LAB PITR] servidor primário descartável com archive_mode=on pronto"
else
  fail "[LAB PITR] servidor primário não ficou pronto"
  exit 1
fi

"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab \
  -c "CREATE TABLE public.pitr_lab_events (id SERIAL PRIMARY KEY, marker TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp());" >/dev/null

# Basebackup físico antes do incidente
"$RUNTIME" exec "$PITR_SRC" pg_basebackup -U "$PG_ADMIN_USER" -D /basebackup/data -Ft -z -X none --checkpoint=fast >/dev/null

# Evento válido pré-incidente + captura do timestamp alvo + switch WAL
"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab \
  -c "INSERT INTO public.pitr_lab_events (marker) VALUES ('pre_incident_valid_state');" >/dev/null
PITR_TARGET_TIME="$("$RUNTIME" exec "$PITR_SRC" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US+00')")"
"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT pg_switch_wal();" >/dev/null
sleep 2

# Simula incidente destrutivo acidental após T_TARGET + switch WAL
"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab \
  -c "DELETE FROM public.pitr_lab_events WHERE marker = 'pre_incident_valid_state'; INSERT INTO public.pitr_lab_events (marker) VALUES ('post_incident_accidental_mutation');" \
  -c "SELECT pg_switch_wal();" >/dev/null

# Aguarda arquivamento efetivo dos segmentos WAL
wal_ready=0
for _ in $(seq 1 30); do
  if (( $(find "$PITR_WAL_DIR" -maxdepth 1 -type f | wc -l) >= 2 )); then
    wal_ready=1
    break
  fi
  sleep 1
done
if (( wal_ready == 1 )); then
  pass "[LAB PITR] basebackup físico e segmentos WAL arquivados (target_time=${PITR_TARGET_TIME})"
else
  fail "[LAB PITR] segmentos WAL não foram arquivados no prazo"
fi

# Sobe NOVA instância isolada pitr-dst aplicando WAL até recovery_target_time
PITR_DST="rewit-${RUN_ID}-pitr-dst"
CONTAINERS+=("$PITR_DST")
"$RUNTIME" run -d --name "$PITR_DST" \
  "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -v "${PITR_WAL_DIR}:/wal-archive:${MOUNT_RO}" \
  -v "${PITR_BASE_DIR}:/basebackup:${MOUNT_RO}" \
  --entrypoint sh \
  "$PG_IMAGE" \
  -c "mkdir -p /tmp/pgdata && tar -xzf /basebackup/data/base.tar.gz -C /tmp/pgdata && touch /tmp/pgdata/recovery.signal && printf \"restore_command = 'cp /wal-archive/%%f %%p'\\nrecovery_target_time = '${PITR_TARGET_TIME}'\\nrecovery_target_action = 'promote'\\narchive_mode = off\\n\" >> /tmp/pgdata/postgresql.auto.conf && chown -R postgres:postgres /tmp/pgdata && chmod 0700 /tmp/pgdata && exec gosu postgres postgres -D /tmp/pgdata" >/dev/null

pitr_ready=0
for _ in $(seq 1 60); do
  if "$RUNTIME" exec "$PITR_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT NOT pg_is_in_recovery()" 2>/dev/null | grep -qx 't'; then
    pitr_ready=1
    break
  fi
  sleep 1
done

if (( pitr_ready == 1 )); then
  PITR_MARKERS="$("$RUNTIME" exec "$PITR_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT COALESCE(string_agg(marker, ',' ORDER BY id), '') FROM public.pitr_lab_events")"
  PITR_SRC_MARKERS="$("$RUNTIME" exec "$PITR_SRC" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT COALESCE(string_agg(marker, ',' ORDER BY id), '') FROM public.pitr_lab_events")"
  if [[ "$PITR_MARKERS" == "pre_incident_valid_state" && "$PITR_SRC_MARKERS" == "post_incident_accidental_mutation" ]]; then
    pass "[LAB PITR] recuperação pontual comprovada em instância isolada (pitr-dst='${PITR_MARKERS}'; pitr-src preservado='${PITR_SRC_MARKERS}')"
  else
    fail "[LAB PITR] estado recuperado divergente (pitr-dst='${PITR_MARKERS}', pitr-src='${PITR_SRC_MARKERS}')"
  fi
else
  "$RUNTIME" logs "$PITR_DST" >&2 || true
  fail "[LAB PITR] instância pitr-dst não promoveu após recovery_target_time"
fi

echo ""
if (( FAILURES == 0 )); then
  echo "=== RESULTADO: DRILL COMPLETO DE BACKUP, RESTORE E PITR LABORATORIAL APROVADO (0 falhas) ==="
  exit 0
else
  echo "=== RESULTADO: ${FAILURES} FALHA(S) NO DRILL DE BACKUP/RESTORE ===" >&2
  exit 1
fi
