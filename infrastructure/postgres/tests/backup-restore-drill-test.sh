#!/usr/bin/env bash
# ==============================================================================
# REWIT - DRILL AUTOMATIZADO DE BACKUP, RESTORE E PITR LABORATORIAL (F2-DEPLOY-04.1)
# ==============================================================================
# Executa validação ponta a ponta em infraestrutura 100% descartável (sem portas
# publicadas no host, sem leitura de .env, sem acesso a bancos persistentes
# rewit_dev/rewit_ext/rewit_prod/prod e com limpeza seletiva por run-id de
# containers, rede e volumes temporários):
#
# Nota sobre imagens de container (DRL-01):
#   - `JRE_IMAGE` utiliza o digest imutável canônico de `backend.Dockerfile`.
#   - `PG_IMAGE`, `REDIS_IMAGE` e `S3_IMAGE` seguem as tags canônicas usadas no
#     repositório (`docker-compose*.yml`, `scripts/test-infra.sh` e suítes);
#     essas tags são mutáveis e não são declaradas como pinadas por digest.
#
# Parte A — Backup Lógico Autenticado (`REWIT-PG-BACKUP-V1`) e Restore Isolado:
#   1. Dois servidores PostgreSQL 18 + PostGIS 3.6 independentes com TLS real
#      (`ssl=on`, `sslmode=verify-full`): `src` e `dst`.
#   2. Provisionamento canônico (`01-init-postgis.sql`, `02-create-app-role.sh`,
#      `provision-backup-role.sql` com `ALTER DEFAULT PRIVILEGES` para objetos
#      futuros do migrator, sem `pg_read_all_data`).
#   3. Aplicação de V1–V46 em `src` pelo runner oficial `RewitMigrationRunner`,
#      mais prova de leitura automática pela `rewit_backup` de tabela/sequence
#      futuras criadas sob `rewit_migrator` após o provisionamento (RST-02).
#   4. Carga de dados 100% sintéticos em tabelas de domínio e PostGIS sob `rewit_app`.
#   5. Execução de `scripts/deploy/pg-logical-backup.sh` como `rewit_backup`:
#      - Envelope autenticado `REWIT-PG-BACKUP-V1` (PBKDF2 600k + chaves
#        independentes + AES-256-CBC + HMAC-SHA256 sobre cabeçalho + ciphertext).
#      - Recusa determinística em repo Git (dentro de `$PG_IMAGE` e no host),
#        role runtime, frase-chave curta, sobrescrita, symlink quebrado em
#        artefato e sidecar, concorrência no mesmo destino e interrupção SIGTERM
#        sem deixar artefato parcial (BKP-01 / DRL-01).
#   6. Regressões fail-closed em `scripts/deploy/pg-logical-restore.sh`:
#      - CRY-01: adulteração de 1 byte de ciphertext + sidecar SHA-256 recalculado
#        rejeitada por falha de autenticação HMAC-SHA256 ANTES de descriptografar
#        (com e sem sidecar); adulteração de metadado autenticado rejeitada;
#        formato legado `Salted__` rejeitado; frase-chave errada, truncamento e
#        sidecar SHA-256 inválido rejeitados.
#      - RST-01: bloqueio incondicional de `rewit_prod` (com e sem
#        `--allow-insecure-lab-tls`), `rewit_dev`, `rewit_ext`,
#        `rewit_external_test`, `postgres`; recusa sem `--confirm-target-dbname`
#        ou divergente; recusa quando destino tem o mesmo `source_db` autenticado;
#        recusa de destinos com view de usuário, função de usuário ou schema
#        adicional; aceitação de banco limpo com as 5 extensões homologadas.
#      - RST-02: recusa de `postgres`, superuser do drill, `managed_admin`
#        (`CREATEROLE`) e role com membership privilegiada (`pg_read_all_data`).
#      - RST-03: recusa de TOC vazio após filtro e TOC sem `flyway_schema_history`.
#      - Concorrência (RST-01): advisory lock compartilhado com
#        `RewitMigrationRunner` (`5933303725002543665`), timeout de lock (`exit=5`),
#        dois restores concorrentes no mesmo destino serializados sem corrupção,
#        coordenação real restore <-> `RewitMigrationRunner` e liberação após
#        sucesso e após falha.
#   7. Restauração real no servidor independente `dst` como `rewit_migrator`.
#   8. Auditoria profunda em `dst`: dados sintéticos, PostGIS (`ST_DWithin`/
#      `ST_Distance`), `unaccent`, Flyway V1–V46 + `RewitMigrationRunner`
#      idempotente (`executadas=0`), constraints, índices, triggers, 5 funções
#      `SECURITY DEFINER`, `rewit_assert_runtime_privileges()` e 3 roles runtime.
#   9. API real `SPRING_PROFILES_ACTIVE=prod` contra `dst` (Redis 8 TLS +
#      SeaweedFS 4.47 HTTPS), validando `/actuator/health/readiness` (porta 8081),
#      `/readyz`, `/livez`, `ReadOnlyFlywaySchemaValidator`, registro JWT e
#      leitura HTTP autenticada `GET /api/v1/places/<id>` (DRL-01).
#
# Parte B — Demonstração Laboratorial Separada de WAL Archiving e PITR (PITR-01):
#   - Volumes descartáveis `0700` (zero `chmod 0777`), `archive_command` atômico
#     (temp + `mv`), captura exata dos segmentos WAL pré/pós-incidente via
#     `pg_walfile_name(pg_switch_wal())` (sem contar `.backup`), teste de falha
#     de arquivamento/timeout sem resíduos e validação PITR preservando `pitr-src`.
#   - NÃO equivale a PITR gerenciado em produção.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
BACKUP_SCRIPT="${REPO_ROOT}/scripts/deploy/pg-logical-backup.sh"
RESTORE_SCRIPT="${REPO_ROOT}/scripts/deploy/pg-logical-restore.sh"
PROVISION_BACKUP_SQL="${REPO_ROOT}/infrastructure/postgres/provision-backup-role.sql"

RUNTIME="${BACKUP_DRILL_RUNTIME:-}"
PG_IMAGE="${BACKUP_DRILL_PG_IMAGE:-docker.io/postgis/postgis:18-3.6}"
JRE_IMAGE="${BACKUP_DRILL_JRE_IMAGE:-docker.io/library/eclipse-temurin:25-jre-noble@sha256:f3dd0838e69b881cc382237d5901e74ae3705b1056ad964b2e0e523b174fef99}"
REDIS_IMAGE="${BACKUP_DRILL_REDIS_IMAGE:-docker.io/library/redis:8-alpine}"
S3_IMAGE="${BACKUP_DRILL_S3_IMAGE:-docker.io/chrislusf/seaweedfs:4.47}"

readonly MIGRATION_ADVISORY_LOCK_KEY="5933303725002543665"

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
VOLUMES=()
FAILURES=0

cleanup() {
  local c v
  for c in "${CONTAINERS[@]}"; do
    "$RUNTIME" rm -f -v "$c" >/dev/null 2>&1 || true
  done
  for v in "${VOLUMES[@]}"; do
    "$RUNTIME" volume rm -f "$v" >/dev/null 2>&1 || true
  done
  "$RUNTIME" network rm "$NETWORK_NAME" >/dev/null 2>&1 || true
  if [[ -n "${ARTIFACTS_DIR:-}" && -d "${ARTIFACTS_DIR}" ]]; then
    "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
      -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
      "$PG_IMAGE" \
      bash -c 'rm -rf /artifacts/* /artifacts/.[!.]* /artifacts/..?*' >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

artifacts_exec() {
  "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
    -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
    "$PG_IMAGE" \
    bash -euo pipefail -c "$1"
}

artifacts_exec_stdin() {
  "$RUNTIME" run --rm -i "${COMMON_LABELS[@]}" \
    -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
    "$PG_IMAGE" \
    bash -euo pipefail -c "$1"
}

pass() { printf '  [OK]    %s\n' "$1"; }
fail() { printf '  [FALHA] %s\n' "$1" >&2; FAILURES=$((FAILURES + 1)); }

rand_hex() { openssl rand -hex "$1"; }
rand_b64() { openssl rand -base64 "$1" | tr -d '\n'; }

# Credenciais efêmeras exclusivas desta execução (jamais impressas)
PG_ADMIN_USER="rewit_drill_su"
PG_ADMIN_PASS="SuDrill-$(rand_hex 16)"
MGD_ADMIN_USER="managed_admin"
MGD_ADMIN_PASS="MgdDrill-$(rand_hex 16)"
MIG_USER="rewit_migrator"
MIG_PASS="MigDrill-$(rand_hex 16)"
BACKUP_USER="rewit_backup"
BACKUP_PASS="BkpDrill-$(rand_hex 16)"
PRIV_MEMBER_USER="rewit_priv_member_bad"
PRIV_MEMBER_PASS="PrivBad-$(rand_hex 16)"
APP_PASS="AppDrill-$(rand_hex 16)"
MEDIA_PASS="MedDrill-$(rand_hex 16)"
MOD_PASS="ModDrill-$(rand_hex 16)"
ENC_PASSPHRASE="EncDrillPassphrase-$(rand_hex 20)"
WRONG_PASSPHRASE="WrongPassphrase-$(rand_hex 20)"
REDIS_PASS="RedDrill-$(rand_hex 16)"
S3_ACCESS_KEY="rewitdrill$(rand_hex 8)"
S3_SECRET_KEY="S3Drill-$(rand_hex 20)"
S3_BUCKET="rewit-drill-media"
TRUSTSTORE_PASS="TsDrill-$(rand_hex 12)"

JWT_SECRET_VAL="$(rand_b64 48)"
PEPPER_SECRET_VAL="$(rand_hex 32)"
REFRESH_SECRET_VAL="$(rand_hex 32)"
MOD_AUDIT_SECRET_VAL="$(rand_hex 32)"
RATE_LIMIT_SECRET_VAL="$(rand_hex 32)"
EMAIL_RESERVATION_SECRET_VAL="$(rand_hex 32)"

SRC_DB="rewit_drill_src"
DST_DB="rewit_drill_dst"

SYN_USER1_ID="11111111-1111-4111-8111-111111111111"
SYN_USER2_ID="22222222-2222-4222-8222-222222222222"
SYN_PLACE_ID="33333333-3333-4333-8333-333333333333"
SYN_REVIEW1_ID="44444444-4444-4444-8444-444444444444"
SYN_REVIEW2_ID="55555555-5555-4555-8555-555555555555"
SYN_USER1_EMAIL="drill-author-1@rewit.invalid"
SYN_USER2_EMAIL="drill-author-2@rewit.invalid"
SYN_PLACE_NAME="Café Sintético Drill Paulista"
SYN_PLACE_SLUG="cafe-sintetico-drill-paulista"

ALL_SECRETS=(
  "$PG_ADMIN_PASS" "$MGD_ADMIN_PASS" "$MIG_PASS" "$BACKUP_PASS" "$PRIV_MEMBER_PASS"
  "$APP_PASS" "$MEDIA_PASS" "$MOD_PASS" "$ENC_PASSPHRASE" "$WRONG_PASSPHRASE"
  "$REDIS_PASS" "$S3_SECRET_KEY" "$TRUSTSTORE_PASS"
  "$JWT_SECRET_VAL" "$PEPPER_SECRET_VAL" "$REFRESH_SECRET_VAL"
  "$MOD_AUDIT_SECRET_VAL" "$RATE_LIMIT_SECRET_VAL" "$EMAIL_RESERVATION_SECRET_VAL"
  "$SYN_USER1_EMAIL" "$SYN_USER2_EMAIL"
)

assert_no_leak_in_file() {
  local label="$1"
  local file="$2"
  local secret
  for secret in "${ALL_SECRETS[@]}"; do
    if grep -qF -- "$secret" "$file" 2>/dev/null; then
      fail "vazamento de segredo/PII detectado em ${label}"
      return 1
    fi
  done
  pass "nenhum segredo ou e-mail vazado em ${label}"
  return 0
}

COMMON_LABELS=(
  --label "rewit.drill=backup-restore"
  --label "rewit.drill.run-id=${RUN_ID}"
)

echo "=== F2-DEPLOY-04.1: Drill Real de Backup, Restore e PITR Laboratorial (runtime=${RUNTIME}, run=${RUN_ID}) ==="

# ------------------------------------------------------------------------------
# 0. Garante o JAR oficial empacotado do backend (RewitMigrationRunner + API prod)
# ------------------------------------------------------------------------------
echo "== 0. Preparação do artefato JAR oficial (RewitMigrationRunner + API prod)"
JAR_PATH=""
if [[ -n "${BACKUP_DRILL_JAR_PATH:-}" && -f "${BACKUP_DRILL_JAR_PATH}" ]]; then
  JAR_PATH="$BACKUP_DRILL_JAR_PATH"
  pass "usando JAR pré-construído informado em BACKUP_DRILL_JAR_PATH"
else
  existing_jar="$(find "${REPO_ROOT}/backend/target" -maxdepth 1 -type f -name 'rewit-backend-*.jar' ! -name '*.original' 2>/dev/null | head -n1 || true)"
  if [[ -n "$existing_jar" && -f "$existing_jar" ]]; then
    JAR_PATH="$existing_jar"
    pass "reutilizando JAR já empacotado (${JAR_PATH})"
  else
    mvn_pkg_log="${WORK}/mvnw-package.log"
    mvn_pkg_rc=0
    if (cd "${REPO_ROOT}/backend" && MVNW_VERBOSE=true ./mvnw -B -ntp -DskipTests package >"$mvn_pkg_log" 2>&1); then
      JAR_PATH="$(find "${REPO_ROOT}/backend/target" -maxdepth 1 -type f -name 'rewit-backend-*.jar' ! -name '*.original' | head -n1)"
      if [[ -n "$JAR_PATH" && -f "$JAR_PATH" ]]; then
        pass "JAR do backend empacotado via Maven Wrapper (${JAR_PATH})"
      else
        fail "JAR empacotado não encontrado em backend/target"
        exit 1
      fi
    else
      mvn_pkg_rc=$?
      echo "  [DIAGNÓSTICO] saída do empacotamento Maven (exit=${mvn_pkg_rc}, últimas 80 linhas):" >&2
      tail -n 80 "$mvn_pkg_log" >&2 || true
      fail "falha ao empacotar backend via ./mvnw -B -ntp -DskipTests package (exit=${mvn_pkg_rc})"
      exit 1
    fi
  fi
fi

JAR_DIR="${WORK}/app-jar"
mkdir -p "$JAR_DIR"
cp "$JAR_PATH" "${JAR_DIR}/app.jar"
chmod 0644 "${JAR_DIR}/app.jar"

# ------------------------------------------------------------------------------
# 1. Rede isolada e PKI TLS efêmera (CA -> pg-src, pg-dst, redis, s3 + truststore)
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
# Permissões restritas (0700) no diretório de artefatos (ZERO chmod 0777 — BKP-01)
PG_STAGE="${WORK}/pg-stage"
SCRIPTS_STAGE="${WORK}/scripts-stage"
ARTIFACTS_DIR="${WORK}/artifacts"
mkdir -p "${PG_STAGE}/init" "${PG_STAGE}/sql" "$SCRIPTS_STAGE" "$ARTIFACTS_DIR"
cp "${REPO_ROOT}/infrastructure/postgres/init/"* "${PG_STAGE}/init/"
cp "${REPO_ROOT}/infrastructure/postgres/provision-runtime-role.sql" "${PG_STAGE}/sql/"
cp "$PROVISION_BACKUP_SQL" "${PG_STAGE}/sql/"
cp "$BACKUP_SCRIPT" "$RESTORE_SCRIPT" "$SCRIPTS_STAGE/"
chmod 0755 "${PG_STAGE}/init/02-create-app-role.sh" "${SCRIPTS_STAGE}/pg-logical-backup.sh" "${SCRIPTS_STAGE}/pg-logical-restore.sh"
chmod -R a+rX "$PG_STAGE" "$SCRIPTS_STAGE"
chmod 0700 "$ARTIFACTS_DIR"

# ------------------------------------------------------------------------------
# 2. Provisionamento de dois servidores PostgreSQL 18 + PostGIS 3.6 TLS independentes
# ------------------------------------------------------------------------------
echo "== 2. Provisionamento dos servidores descartáveis src e dst (topologia 03.5.1 + provision-backup-role.sql)"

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

  # Provisionamento canônico de rewit_backup (managed_admin mode=role + rewit_migrator mode=privileges)
  printf '%s\n%s\n' "$BACKUP_PASS" "$BACKUP_PASS" | PGPASSWORD="$MGD_ADMIN_PASS" "$RUNTIME" exec -i -e PGPASSWORD "$cname" sh -c \
    'setsid -w psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MGD_ADMIN_USER"' -d '"$dbname"' -v backup_user='"$BACKUP_USER"' -v migrator_user='"$MIG_USER"' -v mode=role -f /opt/rewit/postgres/provision-backup-role.sql' >/dev/null 2>&1
  PGPASSWORD="$MIG_PASS" "$RUNTIME" exec -e PGPASSWORD "$cname" sh -c \
    'psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MIG_USER"' -d '"$dbname"' -v backup_user='"$BACKUP_USER"' -v migrator_user='"$MIG_USER"' -v mode=privileges -f /opt/rewit/postgres/provision-backup-role.sql' >/dev/null 2>&1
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

provision_managed_roles "$PG_SRC" "$SRC_DB"
provision_managed_roles "$PG_DST" "$DST_DB"
pass "roles provisionadas via scripts canônicos nos dois servidores (managed_admin -> rewit_migrator + rewit_backup com DEFAULT PRIVILEGES + 3 roles runtime)"

# ------------------------------------------------------------------------------
# 3. Aplicação das migrations V1–V46 em src + teste de DEFAULT PRIVILEGES (RST-02)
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

# Nota RST-02: rewit_backup já herdou SELECT automaticamente em TODAS as 49 tabelas
# e flyway_schema_history criadas por rewit_migrator graças ao ALTER DEFAULT PRIVILEGES
# de provision-backup-role.sql (SEM conceder pg_read_all_data nem GRANT manual posterior!).
if PGPASSWORD="$BACKUP_PASS" "$RUNTIME" exec -e PGPASSWORD "$PG_SRC" sh -c \
   'PGSSLMODE=verify-full PGSSLROOTCERT=/certs/ca.crt psql -X -q -At -v ON_ERROR_STOP=1 -h rewit-pg-src -p 5432 -U '"$BACKUP_USER"' -d '"$SRC_DB"' -c "SELECT COUNT(*) FROM public.flyway_schema_history"' 2>/dev/null | grep -qx '46'; then
  pass "rewit_backup lê automaticamente V1–V46 via ALTER DEFAULT PRIVILEGES (sem GRANT manual pós-migration e sem pg_read_all_data)"
else
  fail "rewit_backup não recebeu SELECT automático em objetos criados por rewit_migrator"
fi

# Simula objeto FUTURO (tabela + sequence) criado por rewit_migrator em transação revertida/efêmera em banco auxiliar
"$RUNTIME" exec "$PG_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$SRC_DB" \
  -c "CREATE DATABASE rewit_future_priv_lab;" >/dev/null
"$RUNTIME" exec "$PG_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_future_priv_lab \
  -c "GRANT USAGE, CREATE ON SCHEMA public TO ${MGD_ADMIN_USER} WITH GRANT OPTION;" \
  -c "GRANT USAGE, CREATE ON SCHEMA public TO ${MIG_USER};" >/dev/null
PGPASSWORD="$MIG_PASS" "$RUNTIME" exec -e PGPASSWORD "$PG_SRC" sh -c \
  'psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MIG_USER"' -d rewit_future_priv_lab -v backup_user='"$BACKUP_USER"' -v migrator_user='"$MIG_USER"' -v mode=privileges -f /opt/rewit/postgres/provision-backup-role.sql' >/dev/null
PGPASSWORD="$MIG_PASS" "$RUNTIME" exec -e PGPASSWORD "$PG_SRC" sh -c \
  'psql -X -q -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$MIG_USER"' -d rewit_future_priv_lab -c "CREATE SEQUENCE public.future_mig_seq START 77; CREATE TABLE public.future_mig_tbl (id BIGINT DEFAULT nextval('\''public.future_mig_seq'\''), tag TEXT); INSERT INTO public.future_mig_tbl (tag) VALUES ('\''future_ok'\'');"' >/dev/null
FUTURE_READ="$(PGPASSWORD="$BACKUP_PASS" "$RUNTIME" exec -e PGPASSWORD "$PG_SRC" sh -c \
  'psql -X -q -At -v ON_ERROR_STOP=1 -h "$(hostname -i | cut -d" " -f1)" -U '"$BACKUP_USER"' -d rewit_future_priv_lab -c "SELECT (SELECT tag FROM public.future_mig_tbl), (SELECT last_value FROM public.future_mig_seq)"' 2>/dev/null || true)"
if [[ "$FUTURE_READ" == "future_ok|77" ]]; then
  pass "rewit_backup lê tabela e sequence futuras criadas por rewit_migrator automaticamente (RST-02)"
else
  fail "rewit_backup falhou ao ler objetos futuros simulados: '${FUTURE_READ}'"
fi
"$RUNTIME" exec "$PG_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$SRC_DB" \
  -c "DROP DATABASE rewit_future_priv_lab;" >/dev/null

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
# 5. Backup lógico autenticado (pg-logical-backup.sh) + regressões BKP-01 / DRL-01
# ------------------------------------------------------------------------------
echo "== 5. Backup lógico autenticado REWIT-PG-BACKUP-V1 e regressões BKP-01 / DRL-01"

# 5a. Recusa determinística em repo Git DENTRO de $PG_IMAGE (com pg_dump real) E no host (sem depender de pg_dump no PATH!)
GIT_REFUSE_CTR_LOG="${WORK}/backup-git-refuse-ctr.log"
mkdir -p "${WORK}/fake-git-repo/.git"
chmod 0700 "${WORK}/fake-git-repo"
rc=0
PGPASSWORD="$BACKUP_PASS" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${WORK}/fake-git-repo:/workspace:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" \
    --sslrootcert /certs/ca.crt --output /workspace/forbidden.dump \
  >"$GIT_REFUSE_CTR_LOG" 2>&1 || rc=$?
if (( rc == 2 )) && grep -q 'repositório Git' "$GIT_REFUSE_CTR_LOG"; then
  pass "pg-logical-backup.sh dentro de \$PG_IMAGE recusa caminho em repositório Git (exit=2, mensagem específica)"
else
  cat "$GIT_REFUSE_CTR_LOG" >&2
  fail "pg-logical-backup.sh em \$PG_IMAGE deveria recusar repo Git com exit=2 (obtido=${rc})"
fi

GIT_REFUSE_HOST_LOG="${WORK}/backup-git-refuse-host.log"
# Ambiente sintético determinístico no host (FINDING-006): contém bash/git/utilitários
# básicos, mas comprovadamente SEM pg_dump, pg_restore nem psql no PATH.
NO_PG_BIN="${WORK}/no-pg-bin"
mkdir -p "$NO_PG_BIN"
for tool_name in bash env git dirname basename mkdir stat mktemp chmod rm grep awk sed tr head tail cat cut wc find date ln mv sha256sum openssl; do
  tool_path="$(command -v "$tool_name" 2>/dev/null || true)"
  if [[ -n "$tool_path" ]]; then
    ln -sf "$tool_path" "${NO_PG_BIN}/${tool_name}"
  fi
done
if PATH="$NO_PG_BIN" command -v pg_dump >/dev/null 2>&1 \
   || PATH="$NO_PG_BIN" command -v pg_restore >/dev/null 2>&1 \
   || PATH="$NO_PG_BIN" command -v psql >/dev/null 2>&1; then
  fail "ambiente sintético NO_PG_BIN não deveria expor pg_dump/pg_restore/psql"
else
  rc=0
  PATH="$NO_PG_BIN" PGPASSWORD="$BACKUP_PASS" "$BACKUP_SCRIPT" \
    --host 127.0.0.1 --dbname "$SRC_DB" --user "$BACKUP_USER" \
    --output "${REPO_ROOT}/forbidden-backup-check.dump" >"$GIT_REFUSE_HOST_LOG" 2>&1 || rc=$?
  if (( rc == 2 )) && grep -q 'repositório Git' "$GIT_REFUSE_HOST_LOG" \
     && ! grep -q 'dependência obrigatória ausente' "$GIT_REFUSE_HOST_LOG" \
     && ! grep -qi 'command not found' "$GIT_REFUSE_HOST_LOG"; then
    pass "pg-logical-backup.sh no host sem pg_dump/pg_restore/psql no PATH recusa repo Git ANTES de exigir dependências PG (DRL-01/FINDING-006, exit=2)"
  else
    cat "$GIT_REFUSE_HOST_LOG" >&2
    fail "pg-logical-backup.sh no host deveria recusar repo Git especificamente com exit=2 (obtido=${rc})"
  fi
fi

# 5a-extra. Role de runtime e frase-chave curta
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

# 5b. Regressões BKP-01 / FINDING-007: symlinks quebrados (dump/sidecar) e destino transformado em diretório (ln -T --)
artifacts_exec 'ln -s /nonexistent/broken-target-dump /artifacts/broken-dump.symlink && ln -s /nonexistent/broken-target-sha /artifacts/broken-sha.dump.enc.sha256'

SYMLINK_DUMP_LOG="${WORK}/bkp-symlink-dump.log"
rc=0
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" --sslrootcert /certs/ca.crt \
    --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/broken-dump.symlink \
  >"$SYMLINK_DUMP_LOG" 2>&1 || rc=$?
if (( rc == 2 )) && grep -q 'symlink' "$SYMLINK_DUMP_LOG"; then
  pass "BKP-01: symlink quebrado no caminho do artefato recusado (exit=2)"
else
  cat "$SYMLINK_DUMP_LOG" >&2
  fail "BKP-01: symlink quebrado no artefato deveria retornar exit=2 (obtido=${rc})"
fi

SYMLINK_SHA_LOG="${WORK}/bkp-symlink-sha.log"
rc=0
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" --sslrootcert /certs/ca.crt \
    --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/broken-sha.dump.enc \
  >"$SYMLINK_SHA_LOG" 2>&1 || rc=$?
if (( rc == 2 )) && grep -q 'symlink' "$SYMLINK_SHA_LOG" && ! artifacts_exec 'test -e /artifacts/broken-sha.dump.enc'; then
  pass "BKP-01: symlink quebrado no sidecar SHA-256 recusado sem publicar artefato (exit=2)"
else
  cat "$SYMLINK_SHA_LOG" >&2
  fail "BKP-01: symlink quebrado no sidecar deveria retornar exit=2 (obtido=${rc})"
fi
artifacts_exec 'rm -f /artifacts/broken-dump.symlink /artifacts/broken-sha.dump.enc.sha256'

# 5b-dir. Regressão FINDING-007: corrida onde destino se transforma em diretório durante o backup (`ln -T --` não pode publicar dentro do diretório)
DIR_RACE_LOG="${WORK}/bkp-dir-race.log"
DIR_RACE_CTR="rewit-${RUN_ID}-bkp-dir-race"
CONTAINERS+=("$DIR_RACE_CTR")
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run -d --name "$DIR_RACE_CTR" "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  bash -c '
    /opt/rewit/deploy/pg-logical-backup.sh \
      --host rewit-pg-src --dbname '"$SRC_DB"' --user '"$BACKUP_USER"' --sslrootcert /certs/ca.crt \
      --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/dir-race.dump.enc &
    bkp_pid=$!
    for _ in $(seq 1 100); do
      if find /artifacts -maxdepth 1 -type d -name ".rewit-pg-backup.*" | grep -q .; then
        mkdir -p /artifacts/dir-race.dump.enc
        break
      fi
      sleep 0.05
    done
    wait "$bkp_pid"
  ' >/dev/null
DIR_RACE_EXIT="$("$RUNTIME" wait "$DIR_RACE_CTR")"
"$RUNTIME" logs "$DIR_RACE_CTR" >"$DIR_RACE_LOG" 2>&1 || true
DIR_RACE_INNER_COUNT="$(artifacts_exec 'find /artifacts/dir-race.dump.enc -mindepth 1 2>/dev/null | wc -l')"
DIR_RACE_TMP_LEFTOVERS="$(artifacts_exec 'find /artifacts -maxdepth 1 -name ".rewit-pg-*" | wc -l')"
if [[ "$DIR_RACE_EXIT" == "4" && "$DIR_RACE_INNER_COUNT" == "0" && "$DIR_RACE_TMP_LEFTOVERS" == "0" ]] \
   && ! artifacts_exec 'test -e /artifacts/dir-race.dump.enc.sha256'; then
  pass "FINDING-007: destino transformado em diretório durante corrida recusado por ln -T -- (exit=4, 0 arquivos no diretório, 0 sidecar/temporários)"
else
  cat "$DIR_RACE_LOG" >&2
  fail "FINDING-007: corrida de destino-diretório falhou (exit=${DIR_RACE_EXIT}, inner=${DIR_RACE_INNER_COUNT}, tmp=${DIR_RACE_TMP_LEFTOVERS})"
fi
artifacts_exec 'rm -rf /artifacts/dir-race.dump.enc /artifacts/dir-race.dump.enc.sha256'

# 5c. Backup real autenticado (REWIT-PG-BACKUP-V1: PBKDF2 600k + AES-256-CBC + HMAC-SHA256 EtM)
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
  pass "backup lógico autenticado REWIT-PG-BACKUP-V1 (AES-256-CBC + HMAC-SHA256 EtM) concluído como rewit_backup"
else
  cat "$BACKUP_LOG" >&2
  fail "pg-logical-backup.sh falhou"
  exit 1
fi
assert_no_leak_in_file "logs do pg-logical-backup.sh" "$BACKUP_LOG"

DUMP_MODE="$(artifacts_exec 'stat -c "%a" /artifacts/rewit-drill.dump.enc')"
SHA_MODE="$(artifacts_exec 'stat -c "%a" /artifacts/rewit-drill.dump.enc.sha256')"
if [[ "$DUMP_MODE" == "600" && "$SHA_MODE" == "600" ]]; then
  pass "permissões estritas 0600 comprovadas no artefato autenticado e no sidecar .sha256"
else
  fail "permissões inesperadas nos artefatos (dump=${DUMP_MODE}, sha=${SHA_MODE})"
fi

# 5c-1. Regressão independente FINDING-001: vetor oficial RFC 4231 Test Case 1 exercitando
#       a função REAL write_hmac_pads() + hmac_sha256_files() de backup e restore + 256 bytes
RFC4231_LOG="${WORK}/rfc4231-hmac.log"
if "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
   -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
   "$PG_IMAGE" \
   bash -euo pipefail -c '
     [[ "$(type -t printf)" == "builtin" ]] || { echo "printf não é builtin" >&2; exit 1; }
     tmp="$(mktemp -d)"; trap "rm -rf \"$tmp\"" EXIT
     printf "Hi There" > "$tmp/msg"
     expected_tc1="b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7"
     key_tc1="0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b"

     for script in /opt/rewit/deploy/pg-logical-backup.sh /opt/rewit/deploy/pg-logical-restore.sh; do
       fn_file="$tmp/fns.sh"
       sed -n "/^write_hmac_pads()/,/^}/p" "$script" > "$fn_file"
       sed -n "/^hmac_sha256_files()/,/^}/p" "$script" >> "$fn_file"
       grep -q "^write_hmac_pads()" "$fn_file" || { echo "write_hmac_pads ausente em $script" >&2; exit 1; }
       grep -q "^hmac_sha256_files()" "$fn_file" || { echo "hmac_sha256_files ausente em $script" >&2; exit 1; }
       # shellcheck disable=SC1090
       source "$fn_file"
       write_hmac_pads "$key_tc1" "$tmp/ipad" "$tmp/opad"
       ipad_sz="$(stat -c "%s" "$tmp/ipad")"
       opad_sz="$(stat -c "%s" "$tmp/opad")"
       [[ "$ipad_sz" == "64" && "$opad_sz" == "64" ]] || { echo "pads != 64 bytes ($ipad_sz/$opad_sz) em $script" >&2; exit 1; }
       got="$(hmac_sha256_files "$tmp/ipad" "$tmp/opad" "$tmp/msg")"
       [[ "$got" == "$expected_tc1" ]] || { echo "RFC 4231 TC1 divergiu em $script: got=$got expected=$expected_tc1" >&2; exit 1; }
       echo "OK $script rfc4231_tc1=$got ipad=$ipad_sz opad=$opad_sz"
     done

     # Verifica todos os 256 valores de byte (0..255) no builtin printf %b
     all_oct=""
     for (( i = 0; i < 256; i++ )); do
       builtin printf -v all_oct "%s\\\\0%03o" "$all_oct" "$i"
     done
     builtin printf "%b" "$all_oct" > "$tmp/all256"
     all_sha="$(sha256sum "$tmp/all256" | awk "{print \$1}")"
     [[ "$(stat -c "%s" "$tmp/all256")" == "256" && "$all_sha" == "40aff2e9d2d8922e47afd4648e6967497158785fbd1da870e7110266bf944880" ]] || {
       echo "falha na codificação de todos os 256 bytes: sha=$all_sha" >&2; exit 1;
     }
     echo "OK all256 sha256=$all_sha"
   ' >"$RFC4231_LOG" 2>&1; then
  pass "FINDING-001: RFC 4231 Test Case 1 (write_hmac_pads real em backup/restore) + 256 bytes comprovados"
else
  cat "$RFC4231_LOG" >&2
  fail "FINDING-001: verificação RFC 4231 Test Case 1 falhou"
fi

# 5c-2. Regressão independente FINDING-001: verificador Python 3 (hashlib + hmac, zero reuso de write_hmac_pads)
#       validando o artefato real REWIT-PG-BACKUP-V1 (stream via container para manter 0600 sem leitura no host)
PY_VERIFY_LOG="${WORK}/py-independent-verify.log"
PY_VERIFY_SCRIPT="${WORK}/verify_rewit_envelope.py"
cat > "$PY_VERIFY_SCRIPT" <<'PYEOF'
import hashlib, hmac, os, subprocess, sys

raw = sys.stdin.buffer.read()
sep = b"---CIPHERTEXT---\n"
idx = raw.find(sep)
assert idx > 0, "separador ---CIPHERTEXT--- ausente"

header_block = raw[:idx]
ciphertext = raw[idx + len(sep):]
lines = header_block.decode("ascii").splitlines()
assert lines[0] == "REWIT-PG-BACKUP-V1", f"magic inválido: {lines[0]!r}"

fields = {}
auth_lines = [lines[0]]
for line in lines[1:]:
    k, v = line.split("=", 1)
    assert k not in fields, f"campo duplicado: {k}"
    fields[k] = v
    if k != "mac_hex":
        auth_lines.append(line)

assert fields["format_version"] == "1"
assert fields["cipher"] == "aes-256-cbc-etm-hmac-sha256"
assert fields["kdf"] == "pbkdf2-hmac-sha256"
assert fields["kdf_iter"] == "600000"
assert fields["mac_alg"] == "hmac-sha256"
assert len(ciphertext) == int(fields["ciphertext_bytes"]), (len(ciphertext), fields["ciphertext_bytes"])

passphrase = os.environ["REWIT_BACKUP_ENC_KEY"].encode("utf-8")
kdf_salt = bytes.fromhex(fields["kdf_salt"])

# OpenSSL enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256 deriva 32B key + 16B iv
ikm = hashlib.pbkdf2_hmac("sha256", passphrase, kdf_salt, 600000, dklen=48)[:32]
enc_key = hmac.new(ikm, b"rewit-pg-backup-v1-enc\x01", hashlib.sha256).hexdigest()
mac_key = hmac.new(ikm, b"rewit-pg-backup-v1-mac\x01", hashlib.sha256).digest()
assert enc_key != mac_key.hex(), "ENC_KEY e MAC_KEY devem ser independentes"

auth_header_bytes = ("\n".join(auth_lines) + "\n").encode("ascii")
computed_mac = hmac.new(mac_key, auth_header_bytes + sep + ciphertext, hashlib.sha256).hexdigest()
assert hmac.compare_digest(computed_mac, fields["mac_hex"]), (
    f"HMAC independente divergiu: computed={computed_mac} envelope={fields['mac_hex']}"
)

# Comprova também que a ENC_KEY derivada independentemente em Python decifra para um dump PG custom válido (magic PGDMP)
env = dict(os.environ)
env["_PY_IND_ENC_KEY"] = enc_key
dec = subprocess.run(
    ["openssl", "enc", "-d", "-aes-256-cbc", "-pbkdf2", "-iter", "1", "-md", "sha256",
     "-S", fields["enc_salt"], "-pass", "env:_PY_IND_ENC_KEY"],
    input=ciphertext, capture_output=True, env=env, check=True,
)
assert dec.stdout[:5] == b"PGDMP", f"plaintext decifrado não possui magic PGDMP: {dec.stdout[:16]!r}"
print(f"OK independent_hmac={computed_mac} ct_bytes={len(ciphertext)} plaintext_magic=PGDMP")
PYEOF
if command -v python3 >/dev/null 2>&1; then
  if "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
       -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
       "$PG_IMAGE" cat /artifacts/rewit-drill.dump.enc \
     | REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" python3 "$PY_VERIFY_SCRIPT" >"$PY_VERIFY_LOG" 2>&1; then
    pass "FINDING-001: verificador independente Python (hashlib PBKDF2 + hmac) validou PBKDF2, ENC_KEY/MAC_KEY e HMAC do artefato real REWIT-PG-BACKUP-V1"
  else
    cat "$PY_VERIFY_LOG" >&2
    fail "FINDING-001: verificador independente Python rejeitou artefato real REWIT-PG-BACKUP-V1"
  fi
else
  fail "FINDING-001: python3 ausente no host para verificador independente de REWIT-PG-BACKUP-V1"
fi

# 5d. Recusa sobrescrever artefato existente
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
       --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
       --output /artifacts/rewit-drill.dump.enc >/dev/null 2>&1; then
  fail "pg-logical-backup.sh não deveria sobrescrever artefato existente"
else
  pass "pg-logical-backup.sh recusa sobrescrever artefato existente"
fi

# 5e. Regressão BKP-01: duas execuções concorrentes visando o MESMO destino (exatamente 1 vence, 0 sobrescrita)
RACE_BKP_LOG1="${WORK}/bkp-race-1.log"
RACE_BKP_LOG2="${WORK}/bkp-race-2.log"
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" --sslrootcert /certs/ca.crt \
    --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/race-target.dump.enc \
  >"$RACE_BKP_LOG1" 2>&1 &
PID_BKP1=$!

PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-src --dbname "$SRC_DB" --user "$BACKUP_USER" --sslrootcert /certs/ca.crt \
    --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/race-target.dump.enc \
  >"$RACE_BKP_LOG2" 2>&1 &
PID_BKP2=$!

RC_BKP1=0; wait "$PID_BKP1" || RC_BKP1=$?
RC_BKP2=0; wait "$PID_BKP2" || RC_BKP2=$?
if (( (RC_BKP1 == 0 && RC_BKP2 != 0) || (RC_BKP1 != 0 && RC_BKP2 == 0) )) \
   && artifacts_exec 'test -f /artifacts/race-target.dump.enc && test -f /artifacts/race-target.dump.enc.sha256'; then
  pass "BKP-01: corrida concorrente de 2 backups no mesmo destino — 1 venceu e 1 falhou sem sobrescrita (rc=${RC_BKP1}/${RC_BKP2})"
else
  fail "BKP-01: corrida concorrente de backup teve resultado inesperado (rc=${RC_BKP1}/${RC_BKP2})"
fi
artifacts_exec 'rm -f /artifacts/race-target.dump.enc /artifacts/race-target.dump.enc.sha256'

# 5f. Regressão BKP-01 / FINDING-006: interrupção por SIGTERM durante backup retorna exatamente 143
#     e não deixa artefato final parcial nem diretório temporário
SIG_BKP_CTR="rewit-${RUN_ID}-bkp-sigterm"
CONTAINERS+=("$SIG_BKP_CTR")
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run -d --name "$SIG_BKP_CTR" "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  bash -c '
    /opt/rewit/deploy/pg-logical-backup.sh \
      --host rewit-pg-src --dbname '"$SRC_DB"' --user '"$BACKUP_USER"' --sslrootcert /certs/ca.crt \
      --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY --output /artifacts/sigterm-interrupted.dump.enc &
    pid=$!
    for _ in $(seq 1 100); do
      if find /artifacts -maxdepth 1 -type d -name ".rewit-pg-backup.*" | grep -q .; then
        kill -TERM "$pid"
        break
      fi
      sleep 0.05
    done
    wait "$pid"
  ' >/dev/null
SIG_WAIT_EXIT="$("$RUNTIME" wait "$SIG_BKP_CTR")"
TMP_LEFTOVERS="$(artifacts_exec 'find /artifacts -maxdepth 1 -name ".rewit-pg-*" | wc -l')"
if [[ "$SIG_WAIT_EXIT" == "143" ]] \
   && ! artifacts_exec 'test -e /artifacts/sigterm-interrupted.dump.enc || test -e /artifacts/sigterm-interrupted.dump.enc.sha256' \
   && (( TMP_LEFTOVERS == 0 )); then
  pass "BKP-01/FINDING-006: interrupção por SIGTERM retornou exit=143, limpou temporários e não publicou artefato parcial"
else
  fail "BKP-01/FINDING-006: interrupção por SIGTERM falhou (exit=${SIG_WAIT_EXIT}, tmp=${TMP_LEFTOVERS})"
fi

# ------------------------------------------------------------------------------
# 6. Cenários fail-closed de rejeição (CRY-01, RST-01, RST-02, RST-03)
# ------------------------------------------------------------------------------
echo "== 6. Regressões fail-closed no pg-logical-restore.sh (CRY-01, RST-01, RST-02, RST-03)"

run_restore_in_pg() {
  local extra_env=("$@")
  "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
    --network "$NETWORK_NAME" \
    -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
    -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
    -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
    "${extra_env[@]}"
}

# 6a. CRY-01 / FINDING-002: altera 1 byte do ciphertext E recalcula o sidecar SHA-256
#     INTEGRALMENTE dentro do container $PG_IMAGE (preservando 0600 sem leitura pelo host,
#     compatível com Docker rootful no CI ubuntu-24.04).
artifacts_exec '
  cp /artifacts/rewit-drill.dump.enc /artifacts/tampered-ct.dump.enc
  tamper_size="$(stat -c "%s" /artifacts/tampered-ct.dump.enc)"
  tamper_offset=$((tamper_size - 8))
  orig_byte_hex="$(od -An -tx1 -j "$tamper_offset" -N 1 /artifacts/tampered-ct.dump.enc | tr -d " \n")"
  flip_val=$(( 16#${orig_byte_hex} ^ 0xFF ))
  builtin printf -v flip_oct "\\\\0%03o" "$flip_val"
  builtin printf "%b" "$flip_oct" \
    | dd of=/artifacts/tampered-ct.dump.enc bs=1 seek="$tamper_offset" conv=notrunc status=none
  chmod 0600 /artifacts/tampered-ct.dump.enc
  recalc_sha="$(sha256sum /artifacts/tampered-ct.dump.enc | awk "{print \$1}")"
  printf "%s  tampered-ct.dump.enc\n" "$recalc_sha" > /artifacts/tampered-ct.dump.enc.sha256
  chmod 0600 /artifacts/tampered-ct.dump.enc.sha256
  [[ "$(stat -c "%a" /artifacts/tampered-ct.dump.enc)" == "600" && "$(stat -c "%a" /artifacts/tampered-ct.dump.enc.sha256)" == "600" ]]
'

CRY_TAMPER_WITH_SHA_LOG="${WORK}/cry-tamper-with-sha.log"
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/tampered-ct.dump.enc \
    --sha256-file /artifacts/tampered-ct.dump.enc.sha256 \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
  >"$CRY_TAMPER_WITH_SHA_LOG" 2>&1 || rc=$?
if (( rc == 4 )) && grep -q 'autenticação criptográfica (HMAC-SHA256 divergente' "$CRY_TAMPER_WITH_SHA_LOG" && ! grep -q 'pg_restore' "$CRY_TAMPER_WITH_SHA_LOG"; then
  pass "CRY-01/FINDING-002: ciphertext adulterado + sidecar SHA-256 recalculado (manipulado in-container 0600) rejeitado via HMAC-SHA256 antes de descriptografar (exit=4)"
else
  cat "$CRY_TAMPER_WITH_SHA_LOG" >&2
  fail "CRY-01: ciphertext adulterado + sidecar recalculado deveria falhar por HMAC-SHA256 com exit=4 (obtido=${rc})"
fi

# Mesmo teste SEM sidecar SHA-256 (comprova independência total do sidecar)
CRY_TAMPER_NO_SHA_LOG="${WORK}/cry-tamper-no-sha.log"
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/tampered-ct.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
  >"$CRY_TAMPER_NO_SHA_LOG" 2>&1 || rc=$?
if (( rc == 4 )) && grep -q 'autenticação criptográfica (HMAC-SHA256 divergente' "$CRY_TAMPER_NO_SHA_LOG"; then
  pass "CRY-01: ciphertext adulterado SEM sidecar rejeitado igualmente via HMAC-SHA256 (exit=4)"
else
  cat "$CRY_TAMPER_NO_SHA_LOG" >&2
  fail "CRY-01: ciphertext adulterado sem sidecar deveria falhar por HMAC-SHA256 com exit=4 (obtido=${rc})"
fi

# 6b. CRY-01 / FINDING-002: adulteração de metadado autenticado (`source_db`) in-container (0600)
artifacts_exec "
  LC_ALL=C sed 's/^source_db=${SRC_DB}\$/source_db=rewit_drill_bad/' /artifacts/rewit-drill.dump.enc > /artifacts/tampered-meta.dump.enc
  chmod 0600 /artifacts/tampered-meta.dump.enc
"
CRY_META_LOG="${WORK}/cry-tamper-meta.log"
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/tampered-meta.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >"$CRY_META_LOG" 2>&1 || rc=$?
if (( rc == 4 )) && grep -q 'autenticação criptográfica (HMAC-SHA256 divergente' "$CRY_META_LOG"; then
  pass "CRY-01: adulteração de metadado (source_db) no envelope rejeitada via HMAC-SHA256 (exit=4)"
else
  cat "$CRY_META_LOG" >&2
  fail "CRY-01: adulteração de metadado deveria retornar exit=4 por HMAC-SHA256 (obtido=${rc})"
fi

# 6c. CRY-01: formato criptografado legado sem autenticação (`Salted__`) rejeitado por padrão
artifacts_exec '
  printf "Salted__12345678legacyunauthenticatedciphertext" > /artifacts/legacy-salted.dump.enc
  chmod 0600 /artifacts/legacy-salted.dump.enc
'
LEGACY_LOG="${WORK}/cry-legacy.log"
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/legacy-salted.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >"$LEGACY_LOG" 2>&1 || rc=$?
if (( rc == 4 )) && grep -q 'legado' "$LEGACY_LOG"; then
  pass "CRY-01: formato criptografado legado (Salted__) sem autenticação rejeitado por padrão (exit=4)"
else
  cat "$LEGACY_LOG" >&2
  fail "CRY-01: formato legado deveria ser rejeitado com exit=4 (obtido=${rc})"
fi

# 6d. Sidecar SHA-256 inválido, frase-chave errada, truncamento e anexação indevida (in-container 0600)
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/tampered-ct.dump.enc \
    --sha256-file /artifacts/rewit-drill.dump.enc.sha256 \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
if (( rc == 4 )); then
  pass "sidecar SHA-256 divergente rejeitado (detecção de corrupção acidental, exit=4)"
else
  fail "sidecar SHA-256 divergente deveria retornar exit=4 (obtido=${rc})"
fi

rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$WRONG_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
if (( rc == 4 )); then
  pass "frase-chave incorreta rejeitada via HMAC-SHA256 antes de descriptografar (exit=4)"
else
  fail "frase-chave incorreta deveria retornar exit=4 (obtido=${rc})"
fi

artifacts_exec '
  head -c 512 /artifacts/rewit-drill.dump.enc > /artifacts/truncated-env.dump.enc
  chmod 0600 /artifacts/truncated-env.dump.enc
  cp /artifacts/rewit-drill.dump.enc /artifacts/extended-env.dump.enc
  printf "X" >> /artifacts/extended-env.dump.enc
  chmod 0600 /artifacts/extended-env.dump.enc
'
rc_trunc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/truncated-env.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_trunc=$?
rc_ext=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/extended-env.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_ext=$?
if (( rc_trunc == 4 && rc_ext == 4 )); then
  pass "envelope autenticado truncado ou com conteúdo extra anexado rejeitado antes de tocar no destino (exit=4/4)"
else
  fail "truncamento/extensão de envelope deveriam retornar exit=4 (trunc=${rc_trunc}, ext=${rc_ext})"
fi

# 6d-kdf. Regressão FINDING-004: kdf_iter extremo, inválido, ausente ou duplicado rejeitado
#         IMEDIATAMENTE antes de executar PBKDF2 (comprovado via sentinel no binário openssl)
KDF_GUARD_LOG="${WORK}/cry-kdf-guard.log"
if PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
     -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
     "$PG_IMAGE" \
     bash -euo pipefail -c '
       work="$(mktemp -d)"; trap "rm -rf \"$work\"" EXIT
       sentinel_bin="$work/sentinel-bin"
       mkdir -p "$sentinel_bin"
       cat > "$sentinel_bin/openssl" <<EOF
#!/usr/bin/env bash
touch "$work/openssl-called"
exit 99
EOF
       chmod 0755 "$sentinel_bin/openssl"

       run_kdf_case() {
         local label="$1" file="$2"
         rm -f "$work/openssl-called"
         local rc=0
         PATH="$sentinel_bin:$PATH" /opt/rewit/deploy/pg-logical-restore.sh \
           --host rewit-pg-dst --dbname "'"$DST_DB"'" --confirm-target-dbname "'"$DST_DB"'" \
           --user "'"$MIG_USER"'" --sslrootcert /certs/ca.crt \
           --input "$file" --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
         if (( rc != 4 )); then
           echo "FALHA kdf_case=$label esperado exit=4 obtido=$rc" >&2
           exit 1
         fi
         if [[ -e "$work/openssl-called" ]]; then
           echo "FALHA kdf_case=$label invocou openssl/PBKDF2 antes de rejeitar kdf_iter!" >&2
           exit 1
         fi
       }

       for bad_val in "999999999" "18446744073709551616" "599999" "0" "notanumber" "+600000" "0600000"; do
         LC_ALL=C sed "s/^kdf_iter=600000$/kdf_iter=${bad_val}/" /artifacts/rewit-drill.dump.enc > "$work/bad.enc"
         chmod 0600 "$work/bad.enc"
         run_kdf_case "$bad_val" "$work/bad.enc"
       done

       # Campo kdf_iter ausente
       LC_ALL=C sed "/^kdf_iter=600000$/d" /artifacts/rewit-drill.dump.enc > "$work/missing.enc"
       chmod 0600 "$work/missing.enc"
       run_kdf_case "missing" "$work/missing.enc"

       # Campo kdf_iter duplicado
       LC_ALL=C sed "s/^kdf_iter=600000$/kdf_iter=600000\nkdf_iter=600000/" /artifacts/rewit-drill.dump.enc > "$work/dup.enc"
       chmod 0600 "$work/dup.enc"
       run_kdf_case "duplicate" "$work/dup.enc"
       echo "OK todos os 9 casos kdf_iter rejeitados sem invocar openssl"
     ' >"$KDF_GUARD_LOG" 2>&1; then
  pass "FINDING-004: kdf_iter extremo (999999999, 18446744073709551616), inválido, ausente e duplicado rejeitados com exit=4 sem invocar PBKDF2"
else
  cat "$KDF_GUARD_LOG" >&2
  fail "FINDING-004: rejeição pré-KDF de kdf_iter falhou"
fi

# 6e-conninfo. Regressão FINDING-003: strings conninfo/URI/espaços/>63B/vazio/divergente em --dbname
#              rejeitados com exit=2 ANTES de qualquer invocação de psql ou pg_restore (sentinel)
CONNINFO_GUARD_LOG="${WORK}/rst-conninfo-guard.log"
if PGPASSWORD="$MIG_PASS" \
   "$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
     -e PGPASSWORD \
     -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
     -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
     -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
     "$PG_IMAGE" \
     bash -euo pipefail -c '
       work="$(mktemp -d)"; trap "rm -rf \"$work\"" EXIT
       sentinel_bin="$work/sentinel-bin"
       mkdir -p "$sentinel_bin"
       for tool in psql pg_restore; do
         cat > "$sentinel_bin/$tool" <<EOF
#!/usr/bin/env bash
touch "$work/pg-connect-called"
exit 99
EOF
         chmod 0755 "$sentinel_bin/$tool"
       done

       run_db_case() {
         local label="$1" db_val="$2" confirm_val="$3"
         rm -f "$work/pg-connect-called"
         local rc=0
         PATH="$sentinel_bin:$PATH" /opt/rewit/deploy/pg-logical-restore.sh \
           --host rewit-pg-dst --dbname "$db_val" --confirm-target-dbname "$confirm_val" \
           --user "'"$MIG_USER"'" --sslrootcert /certs/ca.crt \
           --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc=$?
         if (( rc != 2 )); then
           echo "FALHA dbname_case=$label esperado exit=2 obtido=$rc" >&2
           exit 1
         fi
         if [[ -e "$work/pg-connect-called" ]]; then
           echo "FALHA dbname_case=$label executou psql/pg_restore!" >&2
           exit 1
         fi
       }

       long64="$(printf "a%.0s" {1..64})"
       run_db_case "conninfo_sslmode" "sslmode=disable dbname=rewit_drill_dst" "sslmode=disable dbname=rewit_drill_dst"
       run_db_case "uri_postgresql" "postgresql://rewit-pg-dst/rewit_drill_dst" "postgresql://rewit-pg-dst/rewit_drill_dst"
       run_db_case "uri_postgres" "postgres://rewit-pg-dst:5432/rewit_drill_dst?sslmode=disable" "postgres://rewit-pg-dst:5432/rewit_drill_dst?sslmode=disable"
       run_db_case "extra_params" "rewit_drill_dst host=rogue.example" "rewit_drill_dst host=rogue.example"
       run_db_case "too_long_64" "$long64" "$long64"
       run_db_case "empty" "" ""
       run_db_case "mismatch_confirm" "'"$DST_DB"'" "outro_banco"
       echo "OK todos os 7 casos dbname/conninfo/URI rejeitados sem conectar"
     ' >"$CONNINFO_GUARD_LOG" 2>&1; then
  pass "FINDING-003: conninfo, URIs postgresql:// e postgres://, espaços, >63 bytes, vazio e confirmação divergente rejeitados com exit=2 sem invocar psql/pg_restore"
else
  cat "$CONNINFO_GUARD_LOG" >&2
  fail "FINDING-003: guarda sintática pré-conexão de --dbname falhou"
fi

# 6e. RST-01: blocklist (`rewit_prod` com/sem --allow-insecure-lab-tls, rewit_dev, rewit_ext, postgres),
#     confirmação obrigatória ausente/divergente e bloqueio de mesmo source_db
blocked_targets_ok=1
for forbidden_db in rewit_prod rewit_dev rewit_ext rewit_external_test postgres template0 template1; do
  rc=0
  PGPASSWORD="$MIG_PASS" \
  run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
    /opt/rewit/deploy/pg-logical-restore.sh \
      --host rewit-pg-dst --dbname "$forbidden_db" --confirm-target-dbname "$forbidden_db" \
      --user "$MIG_USER" --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc=$?
  if (( rc != 2 )); then
    fail "RST-01: database proibido '${forbidden_db}' deveria retornar exit=2 (obtido=${rc})"
    blocked_targets_ok=0
  fi
done
# Testa rewit_prod também com --allow-insecure-lab-tls (nunca pode liberar!)
rc=0
PGPASSWORD="$MIG_PASS" \
run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_prod --confirm-target-dbname rewit_prod \
    --allow-insecure-lab-tls --user "$MIG_USER" --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc=$?
if (( rc != 2 )); then
  fail "RST-01: rewit_prod com --allow-insecure-lab-tls deveria retornar exit=2 (obtido=${rc})"
  blocked_targets_ok=0
fi
if (( blocked_targets_ok == 1 )); then
  pass "RST-01: rewit_prod (com e sem --allow-insecure-lab-tls) e bancos persistentes/templates bloqueados (exit=2)"
fi

rc_missing=0
PGPASSWORD="$MIG_PASS" \
run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --user "$MIG_USER" \
    --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc_missing=$?
rc_mismatch=0
PGPASSWORD="$MIG_PASS" \
run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "outro_banco" \
    --user "$MIG_USER" --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc_mismatch=$?
if (( rc_missing == 2 && rc_mismatch == 2 )); then
  pass "RST-01: ausência ou divergência de --confirm-target-dbname recusadas (exit=2)"
else
  fail "RST-01: validação de --confirm-target-dbname falhou (missing=${rc_missing}, mismatch=${rc_mismatch})"
fi

# Mesmo nome do source_db autenticado (rewit_drill_src) recusado sem --allow-same-source-dbname
rc=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$SRC_DB" --confirm-target-dbname "$SRC_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc=$?
if (( rc == 2 )); then
  pass "RST-01: destino com mesmo nome do metadado autenticado source_db recusado em modo fail-closed (exit=2)"
else
  fail "RST-01: mesmo source_db deveria retornar exit=2 (obtido=${rc})"
fi

# 6f. RST-02: recusa de `postgres`, role runtime, SUPERUSER do drill, `managed_admin` (CREATEROLE) e role com membership privilegiada
rc_pg=0
PGPASSWORD="$PG_ADMIN_PASS" run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user postgres --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc_pg=$?
rc_app=0
PGPASSWORD="$APP_PASS" run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user rewit_app --input /artifacts/rewit-drill.dump.enc >/dev/null 2>&1 || rc_app=$?
if (( rc_pg == 2 && rc_app == 2 )); then
  pass "RST-02: roles proibidas 'postgres' e 'rewit_app' recusadas imediatamente (exit=2)"
else
  fail "RST-02: postgres/rewit_app deveriam retornar exit=2 (pg=${rc_pg}, app=${rc_app})"
fi

# Cria role temporária em dst com membership privilegiada (pg_read_all_data) para testar rejeição transitiva
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "CREATE ROLE ${PRIV_MEMBER_USER} WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;" \
  -c "GRANT CONNECT ON DATABASE ${DST_DB} TO ${PRIV_MEMBER_USER};" \
  -c "GRANT USAGE, CREATE ON SCHEMA public TO ${PRIV_MEMBER_USER};" \
  -c "GRANT pg_read_all_data TO ${PRIV_MEMBER_USER};" >/dev/null
printf '%s\n%s\n' "$PRIV_MEMBER_PASS" "$PRIV_MEMBER_PASS" | "$RUNTIME" exec -i "$PG_DST" \
  setsid -w psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" -c "\\password ${PRIV_MEMBER_USER}" >/dev/null 2>&1

rc_su=0
PGPASSWORD="$PG_ADMIN_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$PG_ADMIN_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_su=$?

rc_cr=0
PGPASSWORD="$MGD_ADMIN_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MGD_ADMIN_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_cr=$?

rc_mem=0
PGPASSWORD="$PRIV_MEMBER_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$PRIV_MEMBER_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_mem=$?

if (( rc_su == 3 && rc_cr == 3 && rc_mem == 3 )); then
  pass "RST-02: SUPERUSER (${PG_ADMIN_USER}), CREATEROLE (${MGD_ADMIN_USER}) e membership privilegiada (pg_read_all_data) recusados (exit=3)"
else
  fail "RST-02: rejeição de roles privilegiadas falhou (su=${rc_su}, createrole=${rc_cr}, member=${rc_mem})"
fi

# 6g. RST-03: TOC filtrado vazio e TOC sem flyway_schema_history
# Cria dump custom contendo SOMENTE extensões (sem tabelas) -> TOC filtrado fica vazio!
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "CREATE DATABASE rewit_toc_empty_src;" \
  -c "CREATE DATABASE rewit_toc_nohist_src;" >/dev/null
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_toc_empty_src \
  -f /docker-entrypoint-initdb.d/01-init-postgis.sql >/dev/null
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_toc_nohist_src \
  -c "CREATE TABLE public.dummy_without_history (id INT PRIMARY KEY); INSERT INTO public.dummy_without_history VALUES (1);" >/dev/null
# Um dump com tabela dummy + comentário mencionando flyway_schema_history mas sem TABLE/TABLE DATA public flyway_schema_history
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_toc_nohist_src \
  -c "COMMENT ON TABLE public.dummy_without_history IS 'mention flyway_schema_history without actual table';" >/dev/null

"$RUNTIME" exec "$PG_DST" pg_dump -U "$PG_ADMIN_USER" -d rewit_toc_empty_src -Fc \
  | artifacts_exec_stdin 'cat > /artifacts/toc-empty.dump && chmod 0600 /artifacts/toc-empty.dump'
"$RUNTIME" exec "$PG_DST" pg_dump -U "$PG_ADMIN_USER" -d rewit_toc_nohist_src -Fc \
  | artifacts_exec_stdin 'cat > /artifacts/toc-nohist.dump && chmod 0600 /artifacts/toc-nohist.dump'

rc_toc_empty=0
PGPASSWORD="$MIG_PASS" run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt --input /artifacts/toc-empty.dump >/dev/null 2>&1 || rc_toc_empty=$?

rc_toc_nohist=0
PGPASSWORD="$MIG_PASS" run_restore_in_pg -e PGPASSWORD "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt --input /artifacts/toc-nohist.dump >/dev/null 2>&1 || rc_toc_nohist=$?

if (( rc_toc_empty == 4 && rc_toc_nohist == 4 )); then
  pass "RST-03: TOC vazio após filtragem e TOC sem entradas reais de flyway_schema_history rejeitados antes do pg_restore (exit=4)"
else
  fail "RST-03: validação de TOC filtrado falhou (empty=${rc_toc_empty}, nohist=${rc_toc_nohist})"
fi
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "DROP DATABASE rewit_toc_empty_src;" \
  -c "DROP DATABASE rewit_toc_nohist_src;" >/dev/null

# 6h. RST-01: validação abrangente de banco vazio (rejeita view, função e schema adicional sem tabelas)
setup_scratch_db() {
  local sdb="$1"
  local dirty_sql="$2"
  "$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
    -c "CREATE DATABASE ${sdb};" >/dev/null
  "$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$sdb" \
    -f /docker-entrypoint-initdb.d/01-init-postgis.sql >/dev/null
  "$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$sdb" \
    -c "GRANT CONNECT ON DATABASE ${sdb} TO ${MIG_USER};" \
    -c "GRANT USAGE, CREATE ON SCHEMA public TO ${MIG_USER};" \
    -c "$dirty_sql" >/dev/null
}

setup_scratch_db "rewit_dirty_view" "CREATE VIEW public.v_user_leftover AS SELECT 1 AS ok;"
setup_scratch_db "rewit_dirty_fn" "CREATE FUNCTION public.fn_user_leftover() RETURNS INT LANGUAGE SQL AS 'SELECT 1';"
setup_scratch_db "rewit_dirty_schema" "CREATE SCHEMA extra_app_schema;"

rc_view=0; rc_fn=0; rc_schema=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_dirty_view --confirm-target-dbname rewit_dirty_view \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_view=$?

PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_dirty_fn --confirm-target-dbname rewit_dirty_fn \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_fn=$?

PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_dirty_schema --confirm-target-dbname rewit_dirty_schema \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_schema=$?

if (( rc_view == 3 && rc_fn == 3 && rc_schema == 3 )); then
  pass "RST-01: destinos com view de usuário, função de usuário ou schema extra recusados (exit=3)"
else
  fail "RST-01: checagem abrangente de banco vazio falhou (view=${rc_view}, fn=${rc_fn}, schema=${rc_schema})"
fi
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "DROP DATABASE rewit_dirty_view;" \
  -c "DROP DATABASE rewit_dirty_fn;" \
  -c "DROP DATABASE rewit_dirty_schema;" >/dev/null

# 6i. RST-01: Concorrência e advisory lock compartilhado com RewitMigrationRunner (5933303725002543665)
# 6i-1: Sessão externa detém o lock canônico -> pg-logical-restore.sh expira com exit=5 (LOCK_TIMEOUT)
HOLDER_CTR="rewit-${RUN_ID}-lock-holder"
HOLDER_APP_NAME="rewit-lock-holder-${RUN_ID}"
CONTAINERS+=("$HOLDER_CTR")
PGPASSWORD="$MIG_PASS" "$RUNTIME" run -d --name "$HOLDER_CTR" "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e "PGAPPNAME=${HOLDER_APP_NAME}" -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/certs/ca.crt \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" "$PG_IMAGE" \
  psql -X -q -v ON_ERROR_STOP=1 --no-password -h rewit-pg-dst -p 5432 -U "$MIG_USER" -d "$DST_DB" \
    -c "SELECT pg_catalog.pg_advisory_lock(${MIGRATION_ADVISORY_LOCK_KEY}); SELECT pg_sleep(60);" >/dev/null

# Aguarda lock efetivamente aparecer em pg_locks e identifica o PID exato do backend do HOLDER_CTR
lock_seen=0
HOLDER_BACKEND_PID=""
for _ in $(seq 1 40); do
  if holder_pid_probe="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
     -c "SELECT a.pid
         FROM pg_catalog.pg_locks l
         JOIN pg_catalog.pg_stat_activity a ON a.pid = l.pid
         WHERE l.database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database())
           AND l.locktype = 'advisory'
           AND l.granted
           AND ((l.classid::bigint << 32) | l.objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}
           AND a.datname = current_database()
           AND a.application_name = '${HOLDER_APP_NAME}'
         LIMIT 1" 2>/dev/null)"; then
    holder_pid_probe="${holder_pid_probe//[[:space:]]/}"
    if [[ "$holder_pid_probe" =~ ^[0-9]+$ ]] && (( holder_pid_probe > 0 )); then
      HOLDER_BACKEND_PID="$holder_pid_probe"
      lock_seen=1
      break
    fi
  fi
  sleep 0.25
done

rc_lock_to="not_run"
holder_term_res="not_run"
holder_stat_after="unknown"
holder_locks_after="unknown"
holder_released=0
if (( lock_seen == 1 )) && [[ "$HOLDER_BACKEND_PID" =~ ^[0-9]+$ ]] && (( HOLDER_BACKEND_PID > 0 )); then
  rc_lock_to=0
  PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
  run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
    /opt/rewit/deploy/pg-logical-restore.sh \
      --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
      --user "$MIG_USER" --sslrootcert /certs/ca.crt \
      --lock-timeout-seconds 2 \
      --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_lock_to=$?

  # Encerra exclusivamente o backend identificado do HOLDER_CTR antes de remover o container cliente
  holder_term_res="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
    -c "SELECT pg_catalog.pg_terminate_backend(pid)
        FROM pg_catalog.pg_stat_activity
        WHERE pid = ${HOLDER_BACKEND_PID}
          AND datname = current_database()
          AND application_name = '${HOLDER_APP_NAME}'" 2>/dev/null || echo "error")"
  holder_term_res="${holder_term_res//[[:space:]]/}"
  [[ -n "$holder_term_res" ]] || holder_term_res="none"

  for _ in $(seq 1 100); do
    if holder_cleanup_probe="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
      -c "SELECT (SELECT COUNT(*) FROM pg_catalog.pg_stat_activity WHERE pid = ${HOLDER_BACKEND_PID}) || '|' || (SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY})" 2>/dev/null)"; then
      holder_cleanup_probe="${holder_cleanup_probe//[[:space:]]/}"
      holder_stat_after="${holder_cleanup_probe%%|*}"
      holder_locks_after="${holder_cleanup_probe#*|}"
      if [[ "$holder_stat_after" == "0" && "$holder_locks_after" == "0" ]]; then
        holder_released=1
        break
      fi
    fi
    sleep 0.1
  done

  if (( holder_released == 1 )); then
    "$RUNTIME" rm -f "$HOLDER_CTR" >/dev/null 2>&1 || true
  fi
else
  "$RUNTIME" rm -f "$HOLDER_CTR" >/dev/null 2>&1 || true
fi

if (( lock_seen == 1 )) && [[ "$rc_lock_to" == "5" && "$holder_term_res" == "t" ]] && (( holder_released == 1 )); then
  pass "RST-01: advisory lock canônico (RWTMIGR1) bloqueia restore concorrente com timeout determinístico (exit=5, holder_pid=${HOLDER_BACKEND_PID}, pg_terminate_backend=${holder_term_res}, stat_activity=${holder_stat_after}, locks=${holder_locks_after})"
else
  fail "RST-01: timeout/encerramento de advisory lock falhou (lock_seen=${lock_seen}, rc=${rc_lock_to}, holder_pid=${HOLDER_BACKEND_PID:-none}, pg_terminate_backend=${holder_term_res}, stat_activity=${holder_stat_after}, locks=${holder_locks_after})"
fi

# 6i-2: Confirma que lock está 100% livre após falha/timeout
LOCKS_AFTER_FAIL="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}")"
if [[ "$LOCKS_AFTER_FAIL" == "0" ]]; then
  pass "RST-01: advisory lock confirmado liberado após falha/timeout"
else
  fail "RST-01: advisory lock permaneceu retido após falha (count=${LOCKS_AFTER_FAIL})"
fi

# 6i-3: Dois restores concorrentes no MESMO banco vazio (`rewit_race_dst`) -> 1 vence (exit=0), 1 falha limpo (exit=3/5)
setup_scratch_db "rewit_race_dst" "SELECT 1;"
RACE_R1_LOG="${WORK}/restore-race-1.log"
RACE_R2_LOG="${WORK}/restore-race-2.log"

PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_race_dst --confirm-target-dbname rewit_race_dst \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt --lock-timeout-seconds 60 \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
  >"$RACE_R1_LOG" 2>&1 &
PID_R1=$!

PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_race_dst --confirm-target-dbname rewit_race_dst \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt --lock-timeout-seconds 60 \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
  >"$RACE_R2_LOG" 2>&1 &
PID_R2=$!

RC_R1=0; wait "$PID_R1" || RC_R1=$?
RC_R2=0; wait "$PID_R2" || RC_R2=$?
LOCKS_RACE_AFTER="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_race_dst \
  -c "SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}")"
if (( (RC_R1 == 0 && (RC_R2 == 3 || RC_R2 == 5)) || ((RC_R1 == 3 || RC_R1 == 5) && RC_R2 == 0) )) && [[ "$LOCKS_RACE_AFTER" == "0" ]]; then
  pass "RST-01: 2 restores concorrentes serializados pelo advisory lock — 1 venceu e 1 falhou fail-closed (rc=${RC_R1}/${RC_R2}, locks=${LOCKS_RACE_AFTER})"
else
  cat "$RACE_R1_LOG" "$RACE_R2_LOG" >&2
  fail "RST-01: restores concorrentes tiveram resultado inesperado (rc=${RC_R1}/${RC_R2}, locks=${LOCKS_RACE_AFTER})"
fi
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "DROP DATABASE rewit_race_dst;" >/dev/null

# 6j. Regressão FINDING-005: payload grande (>= 2.5 MiB) no envelope REWIT-PG-BACKUP-V1
#     comprovando extração eficiente (tail -c +N), HMAC integral e rejeição de truncamento/extensão
setup_scratch_db "rewit_large_src" "SELECT 1;"
setup_scratch_db "rewit_large_dst" "SELECT 1;"
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_large_src \
  -c "GRANT CONNECT ON DATABASE rewit_large_src TO ${BACKUP_USER};" \
  -c "GRANT USAGE ON SCHEMA public TO ${BACKUP_USER};" >/dev/null
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_large_src --confirm-target-dbname rewit_large_src \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-drill.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null

# Insere ~2.72 MiB de bytes incompressíveis (170.000 digests MD5) e provisiona SELECT para rewit_backup
PGPASSWORD="$MIG_PASS" "$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e PGSSLMODE=verify-full -e PGSSLROOTCERT=/certs/ca.crt \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" "$PG_IMAGE" \
  psql -X -q -v ON_ERROR_STOP=1 --no-password -h rewit-pg-dst -p 5432 -U "$MIG_USER" -d rewit_large_src \
    -c "CREATE TABLE public.drill_large_payload (id INT PRIMARY KEY, payload BYTEA NOT NULL);" \
    -c "INSERT INTO public.drill_large_payload (id, payload) SELECT 1, decode(string_agg(md5(g::text), ''), 'hex') FROM generate_series(1, 170000) AS g;" \
    -c "GRANT SELECT ON TABLE public.drill_large_payload TO ${BACKUP_USER};" \
    -c "GRANT SELECT ON ALL TABLES IN SCHEMA public TO ${BACKUP_USER};" \
    -c "GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO ${BACKUP_USER};" >/dev/null

LARGE_SRC_META="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_large_src \
  -c "SELECT octet_length(payload) || '|' || md5(payload) FROM public.drill_large_payload WHERE id = 1")"

# Backup com --compress 0 para garantir ciphertext > 2.5 MiB
PGPASSWORD="$BACKUP_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RW}" \
  "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-backup.sh \
    --host rewit-pg-dst --dbname rewit_large_src --user "$BACKUP_USER" --sslrootcert /certs/ca.crt \
    --compress 0 --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
    --output /artifacts/rewit-large.dump.enc >/dev/null

LARGE_ENC_BYTES="$(artifacts_exec 'stat -c "%s" /artifacts/rewit-large.dump.enc')"
LARGE_RESTORE_LOG="${WORK}/restore-large.log"
rc_large=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname rewit_large_dst --confirm-target-dbname rewit_large_dst \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-large.dump.enc --sha256-file /artifacts/rewit-large.dump.enc.sha256 \
    --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >"$LARGE_RESTORE_LOG" 2>&1 || rc_large=$?

LARGE_DST_META="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_large_dst \
  -c "SELECT octet_length(payload) || '|' || md5(payload) FROM public.drill_large_payload WHERE id = 1" 2>/dev/null || echo "missing")"

# Testa truncamento (1 byte a menos) e extensão (1 byte a mais) no payload grande
artifacts_exec '
  sz="$(stat -c "%s" /artifacts/rewit-large.dump.enc)"
  head -c $((sz - 1)) /artifacts/rewit-large.dump.enc > /artifacts/rewit-large-trunc.dump.enc
  cp /artifacts/rewit-large.dump.enc /artifacts/rewit-large-ext.dump.enc
  printf "Z" >> /artifacts/rewit-large-ext.dump.enc
  chmod 0600 /artifacts/rewit-large-trunc.dump.enc /artifacts/rewit-large-ext.dump.enc
'
rc_ltrunc=0; rc_lext=0
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-large-trunc.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_ltrunc=$?
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
run_restore_in_pg -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY "$PG_IMAGE" \
  /opt/rewit/deploy/pg-logical-restore.sh \
    --host rewit-pg-dst --dbname "$DST_DB" --confirm-target-dbname "$DST_DB" \
    --user "$MIG_USER" --sslrootcert /certs/ca.crt \
    --input /artifacts/rewit-large-ext.dump.enc --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY >/dev/null 2>&1 || rc_lext=$?

if (( rc_large == 0 && LARGE_ENC_BYTES >= 2600000 && rc_ltrunc == 4 && rc_lext == 4 )) && [[ "$LARGE_SRC_META" == "$LARGE_DST_META" ]]; then
  pass "FINDING-005: backup/restore de payload grande (${LARGE_ENC_BYTES} bytes >= 2.5 MiB) aprovado via tail -c +N com integridade exata e rejeição de truncamento/extensão"
else
  cat "$LARGE_RESTORE_LOG" >&2
  fail "FINDING-005: teste de payload grande falhou (rc=${rc_large}, bytes=${LARGE_ENC_BYTES}, src=${LARGE_SRC_META}, dst=${LARGE_DST_META}, trunc=${rc_ltrunc}, ext=${rc_lext})"
fi
artifacts_exec 'rm -f /artifacts/rewit-large*.dump.enc /artifacts/rewit-large*.sha256'
"$RUNTIME" exec "$PG_DST" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "DROP DATABASE rewit_large_src;" \
  -c "DROP DATABASE rewit_large_dst;" >/dev/null

# Confirma que dst permaneceu 100% vazio após todos os cenários rejeitados
DST_TABLES_BEFORE="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" -c "SELECT COUNT(*) FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'spatial_ref_sys'")"
if [[ "$DST_TABLES_BEFORE" == "0" ]]; then
  pass "database dst permaneceu intocado (0 tabelas de domínio) após todos os casos rejeitados"
else
  fail "dst não deveria conter tabelas antes do restore válido (encontradas=${DST_TABLES_BEFORE})"
fi

# ------------------------------------------------------------------------------
# 7. Restauração real em dst + coordenação DETERMINÍSTICA com RewitMigrationRunner
#    (FINDING-006 / FINDING-3A-001: restore fora de PID 1, SIGSTOP/SIGCONT
#     comprovados via /proc/<pid>/stat + pg_locks e evidência real de espera)
# ------------------------------------------------------------------------------
echo "== 7. Restauração lógica em dst coordenada deterministicamente com RewitMigrationRunner (mesmo advisory lock)"
RESTORE_LOG="${WORK}/restore-dst.log"
MIG_RACE_LOG="${WORK}/mig-dst-concurrent.log"
RESTORE_DST_CTR="rewit-${RUN_ID}-restore-dst"
CONTAINERS+=("$RESTORE_DST_CTR")

stop_restore_processes() {
  local target_pid="$1"
  "$RUNTIME" exec "$RESTORE_DST_CTR" bash -c '
    set -eu
    target_pid="$1"
    if ! kill -STOP "$target_pid"; then
      echo "ERRO: falha ao enviar SIGSTOP para RESTORE_PID=${target_pid}." >&2
      exit 1
    fi
    for p in /proc/[0-9]*/stat; do
      [[ -e "$p" ]] || continue
      pid="${p#/proc/}"; pid="${pid%/stat}"
      [[ "$pid" == "1" || "$pid" == "$$" || "$pid" == "$target_pid" ]] && continue
      if ! kill -STOP "$pid" 2>/dev/null; then
        if kill -0 "$pid" 2>/dev/null; then
          echo "ERRO: falha ao enviar SIGSTOP para processo auxiliar pid=${pid}." >&2
          exit 1
        fi
      fi
    done
  ' _ "$target_pid"
}

resume_restore_processes() {
  local target_pid="${1:-}"
  local mode="${2:-strict}"
  local container_running
  container_running="$("$RUNTIME" inspect -f '{{.State.Running}}' "$RESTORE_DST_CTR" 2>/dev/null || echo "false")"
  if [[ "$container_running" != "true" ]]; then
    if [[ "$mode" == "strict" ]]; then
      echo "ERRO: container ${RESTORE_DST_CTR} não está mais em execução antes do SIGCONT." >&2
      return 1
    fi
    return 0
  fi
  "$RUNTIME" exec "$RESTORE_DST_CTR" bash -c '
    set -eu
    target_pid="$1"
    mode="$2"
    for p in /proc/[0-9]*/stat; do
      [[ -e "$p" ]] || continue
      pid="${p#/proc/}"; pid="${pid%/stat}"
      [[ "$pid" == "1" || "$pid" == "$$" ]] && continue
      if [[ -n "$target_pid" && "$pid" == "$target_pid" ]]; then
        continue
      fi
      if ! kill -CONT "$pid" 2>/dev/null; then
        if kill -0 "$pid" 2>/dev/null; then
          echo "ERRO: falha ao enviar SIGCONT para processo auxiliar pid=${pid}." >&2
          exit 1
        fi
      fi
    done
    if [[ -n "$target_pid" ]]; then
      if ! kill -CONT "$target_pid" 2>/dev/null; then
        if [[ "$mode" == "strict" ]] || kill -0 "$target_pid" 2>/dev/null; then
          echo "ERRO: falha ao enviar SIGCONT para RESTORE_PID=${target_pid}." >&2
          exit 1
        fi
      fi
    fi
  ' _ "$target_pid" "$mode"
}

# 1. Impede a otimização CMD_NO_FORK do bash -c executando pg-logical-restore.sh em
#    background, gravando restore_pid=$! (> 1) em /tmp/restore.pid e aguardando wait.
PGPASSWORD="$MIG_PASS" REWIT_BACKUP_ENC_KEY="$ENC_PASSPHRASE" \
"$RUNTIME" run -d --name "$RESTORE_DST_CTR" "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e PGPASSWORD -e REWIT_BACKUP_ENC_KEY \
  -v "${SCRIPTS_STAGE}:/opt/rewit/deploy:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -v "${ARTIFACTS_DIR}:/artifacts:${MOUNT_RO}" \
  "$PG_IMAGE" \
  bash -c '
    /opt/rewit/deploy/pg-logical-restore.sh \
      --host rewit-pg-dst \
      --port 5432 \
      --dbname "'"$DST_DB"'" \
      --confirm-target-dbname "'"$DST_DB"'" \
      --user "'"$MIG_USER"'" \
      --sslrootcert /certs/ca.crt \
      --input /artifacts/rewit-drill.dump.enc \
      --sha256-file /artifacts/rewit-drill.dump.enc.sha256 \
      --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY &
    restore_pid=$!
    printf "%s\n" "$restore_pid" > /tmp/restore.pid.tmp
    mv -f /tmp/restore.pid.tmp /tmp/restore.pid
    wait "$restore_pid"
  ' >/dev/null

# 2. Polling limitado até /tmp/restore.pid existir, conter inteiro > 1 (RESTORE_PID)
#    e /proc/${RESTORE_PID}/cmdline corresponder a /opt/rewit/deploy/pg-logical-restore.sh.
RESTORE_PID=""
restore_pid_ready=0
for _ in $(seq 1 100); do
  if candidate_pid="$("$RUNTIME" exec "$RESTORE_DST_CTR" bash -c '
    [[ -s /tmp/restore.pid ]] || exit 1
    pid="$(tr -d "[:space:]" < /tmp/restore.pid)"
    [[ "$pid" =~ ^[0-9]+$ ]] && (( pid > 1 )) || exit 1
    [[ -r "/proc/${pid}/cmdline" ]] || exit 1
    tr "\0" "\n" < "/proc/${pid}/cmdline" | grep -qxF "/opt/rewit/deploy/pg-logical-restore.sh" || exit 1
    printf "%s\n" "$pid"
  ' 2>/dev/null)"; then
    if [[ "$candidate_pid" =~ ^[0-9]+$ ]] && (( candidate_pid > 1 )); then
      RESTORE_PID="$candidate_pid"
      restore_pid_ready=1
      break
    fi
  fi
  if [[ "$("$RUNTIME" inspect -f '{{.State.Running}}' "$RESTORE_DST_CTR" 2>/dev/null || echo "false")" != "true" ]]; then
    break
  fi
  sleep 0.1
done

# 3. Polling em pg_locks até confirmar que pg-logical-restore.sh adquiriu o advisory lock
#    canônico (COUNT(*) == 1) ANTES de enviar SIGSTOP.
restore_lock_held=0
if (( restore_pid_ready == 1 )); then
  for _ in $(seq 1 300); do
    if "$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
       -c "SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND granted AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}" \
       2>/dev/null | grep -qx '1'; then
      restore_lock_held=1
      break
    fi
    if [[ "$("$RUNTIME" inspect -f '{{.State.Running}}' "$RESTORE_DST_CTR" 2>/dev/null || echo "false")" != "true" ]]; then
      break
    fi
    sleep 0.05
  done
fi

# 4. Envia SIGSTOP ao RESTORE_PID (> 1) e demais filhos (pid != 1 && pid != $$),
#    mantendo a sessão psql do advisory lock aberta no PostgreSQL.
stop_restore_ok=0
if (( restore_pid_ready == 1 && restore_lock_held == 1 )); then
  if stop_restore_processes "$RESTORE_PID"; then
    stop_restore_ok=1
  fi
fi

# 5. Confirma por polling limitado que /proc/${RESTORE_PID}/stat está no estado parado 'T'.
restore_stopped=0
restore_stop_state="unknown"
if (( stop_restore_ok == 1 )); then
  for _ in $(seq 1 50); do
    if state_probe="$("$RUNTIME" exec "$RESTORE_DST_CTR" awk '{sub(/.*\) /, ""); print $1}' "/proc/${RESTORE_PID}/stat" 2>/dev/null)"; then
      restore_stop_state="$state_probe"
      if [[ "$restore_stop_state" == "T" ]]; then
        restore_stopped=1
        break
      fi
    fi
    sleep 0.05
  done
fi

# 6. Com RESTORE_PID > 1, estado 'T' e pg_locks == 1 confirmados, inicia RewitMigrationRunner.
lock_confirmed_while_stopped=0
if (( restore_pid_ready == 1 && restore_lock_held == 1 && restore_stopped == 1 )); then
  if "$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
     -c "SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND granted AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}" \
     2>/dev/null | grep -qx '1'; then
    lock_confirmed_while_stopped=1
  fi
fi

if (( restore_pid_ready == 0 || restore_lock_held == 0 || stop_restore_ok == 0 || restore_stopped == 0 || lock_confirmed_while_stopped == 0 )); then
  recovery_resume_rc=0
  resume_restore_processes "${RESTORE_PID:-}" "cleanup" || recovery_resume_rc=$?
  rc_wait_abort=0
  wait_abort_err=0
  rc_wait_abort="$("$RUNTIME" wait "$RESTORE_DST_CTR" 2>/dev/null)" || wait_abort_err=$?
  if (( wait_abort_err != 0 )) || [[ -z "$rc_wait_abort" ]]; then
    rc_wait_abort="wait_failed(${wait_abort_err})"
  fi
  if ! "$RUNTIME" logs "$RESTORE_DST_CTR" >"$RESTORE_LOG" 2>&1; then
    echo "AVISO: não foi possível coletar logs de ${RESTORE_DST_CTR}." >&2
  fi
  if [[ -f "$RESTORE_LOG" ]]; then
    cat "$RESTORE_LOG" >&2
  fi
  fail "RST-01/FINDING-3A-001: falha na suspensão determinística de pg-logical-restore.sh antes do runner (pid_ready=${restore_pid_ready}, pid=${RESTORE_PID:-none}, lock_held=${restore_lock_held}, stop_ok=${stop_restore_ok}, stopped=${restore_stopped}, stop_state=${restore_stop_state}, lock_while_stopped=${lock_confirmed_while_stopped}, recovery_resume_rc=${recovery_resume_rc}, restore_exit=${rc_wait_abort})"
  exit 1
fi

DATABASE_URL="$DST_JDBC_URL" FLYWAY_DB_USER="$MIG_USER" FLYWAY_DB_PASSWORD="$MIG_PASS" \
"$RUNTIME" run --rm "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges:true \
  -v "${JAR_DIR}:/app:${MOUNT_RO}" \
  -v "${CERT_DIR}:/certs:${MOUNT_RO}" \
  -e DATABASE_URL -e FLYWAY_DB_USER -e FLYWAY_DB_PASSWORD \
  "$JRE_IMAGE" \
  java -Dloader.main=com.rewit.migration.RewitMigrationRunner -jar /app/app.jar \
  >"$MIG_RACE_LOG" 2>&1 &
PID_MIG_DST=$!

# 7. Polling limitado até RewitMigrationRunner registrar que tentou adquirir o lock e aguarda.
runner_waited_on_lock=0
for _ in $(seq 1 150); do
  if grep -q 'Outra instância detém o advisory lock de migrations' "$MIG_RACE_LOG" 2>/dev/null \
     && grep -q 'aguardando liberação' "$MIG_RACE_LOG" 2>/dev/null; then
    runner_waited_on_lock=1
    break
  fi
  kill -0 "$PID_MIG_DST" 2>/dev/null || break
  sleep 0.2
done

# 8. Antes de SIGCONT, confirma ausência de execução prematura, lock ainda retido
#    (pg_locks == 1) e RESTORE_PID ainda no estado 'T'.
runner_premature=0
if grep -q 'executadas=' "$MIG_RACE_LOG" 2>/dev/null \
   || grep -q 'Migrations concluídas' "$MIG_RACE_LOG" 2>/dev/null; then
  runner_premature=1
fi

lock_before_cont="error"
if lock_probe="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
   -c "SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND granted AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}" \
   2>/dev/null)"; then
  lock_before_cont="$lock_probe"
fi

state_before_cont="missing"
if state_probe="$("$RUNTIME" exec "$RESTORE_DST_CTR" awk '{sub(/.*\) /, ""); print $1}' "/proc/${RESTORE_PID}/stat" 2>/dev/null)"; then
  state_before_cont="$state_probe"
fi

# 9. Somente após a confirmação acima (e também em caminho de timeout/falha do polling),
#    envia SIGCONT ao RESTORE_PID e demais filhos (pid != 1 && pid != $$).
resume_rc=0
resume_restore_processes "$RESTORE_PID" "strict" || resume_rc=$?

# 10. Aguarda conclusão de RESTORE_DST_CTR sem suprimir exit code e coleta logs.
RC_RESTORE_DST="$("$RUNTIME" wait "$RESTORE_DST_CTR")"
if ! "$RUNTIME" logs "$RESTORE_DST_CTR" >"$RESTORE_LOG" 2>&1; then
  fail "falha ao coletar logs de ${RESTORE_DST_CTR}"
fi

# 11. Aguarda PID_MIG_DST antes de eventuais saídas de erro para não deixar container ativo.
RC_MIG_DST=0; wait "$PID_MIG_DST" || RC_MIG_DST=$?

if [[ "$RC_RESTORE_DST" == "0" ]] && (( resume_rc == 0 )); then
  pass "pg-logical-restore.sh concluiu restauração e verificações pós-restore em dst (exit=0, pid=${RESTORE_PID})"
else
  if [[ -f "$RESTORE_LOG" ]]; then
    cat "$RESTORE_LOG" >&2
  fi
  fail "pg-logical-restore.sh falhou em dst (exit=${RC_RESTORE_DST}, resume_rc=${resume_rc}, pid=${RESTORE_PID})"
  exit 1
fi
assert_no_leak_in_file "logs do pg-logical-restore.sh" "$RESTORE_LOG"

# 12. Confirma 0 locks residuais após conclusão e valida coordenação determinística.
LOCKS_AFTER_OK="$("$RUNTIME" exec "$PG_DST" psql -X -q -At -U "$PG_ADMIN_USER" -d "$DST_DB" \
  -c "SELECT COUNT(*) FROM pg_catalog.pg_locks WHERE database = (SELECT oid FROM pg_catalog.pg_database WHERE datname = current_database()) AND locktype = 'advisory' AND ((classid::bigint << 32) | objid::bigint) = ${MIGRATION_ADVISORY_LOCK_KEY}")"

if (( runner_waited_on_lock == 1 && runner_premature == 0 && RC_MIG_DST == 0 )) \
   && [[ "$state_before_cont" == "T" && "$lock_before_cont" == "1" ]] \
   && grep -q 'Outra instância detém o advisory lock de migrations' "$MIG_RACE_LOG" \
   && grep -q 'aguardando liberação' "$MIG_RACE_LOG" \
   && grep -q 'Advisory lock de sessão de migrations adquirido após espera' "$MIG_RACE_LOG" \
   && grep -q 'executadas=0' "$MIG_RACE_LOG" \
   && grep -q 'versaoAtual=46' "$MIG_RACE_LOG" \
   && grep -q 'totalAplicadas=46' "$MIG_RACE_LOG" \
   && grep -q 'rewit_assert_runtime_privileges=OK' "$MIG_RACE_LOG"; then
  pass "RST-01/FINDING-006: disputa determinística de advisory lock restore <-> RewitMigrationRunner comprovada (pid=${RESTORE_PID}, state=${state_before_cont}, lock_before_cont=${lock_before_cont}, espera registrada, 0 execução prematura, aquisição após liberação, executadas=0, OK)"
else
  if [[ -f "$MIG_RACE_LOG" ]]; then
    cat "$MIG_RACE_LOG" >&2
  fi
  fail "RST-01/FINDING-006: coordenação determinística restore <-> RewitMigrationRunner falhou (pid=${RESTORE_PID}, state=${state_before_cont}, lock_before_cont=${lock_before_cont}, waited=${runner_waited_on_lock}, premature=${runner_premature}, exit=${RC_MIG_DST})"
fi
assert_no_leak_in_file "logs do RewitMigrationRunner em dst" "$MIG_RACE_LOG"

if [[ "$LOCKS_AFTER_OK" == "0" ]]; then
  pass "RST-01/FINDING-3A-001: advisory lock liberado após conclusão determinística com sucesso do restore e runner (pid=${RESTORE_PID}, state=${state_before_cont}, lock_before_cont=${lock_before_cont}, locks_after=${LOCKS_AFTER_OK})"
else
  fail "RST-01/FINDING-3A-001: advisory lock permaneceu retido após sucesso (pid=${RESTORE_PID}, state=${state_before_cont}, lock_before_cont=${lock_before_cont}, locks_after=${LOCKS_AFTER_OK})"
fi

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

# Confirma ownership não-superuser das 5 funções SECURITY DEFINER (pertencem a rewit_migrator, nunca superuser!)
SCHEMA_AUDIT="$(dst_sql_as "$MIG_USER" "$MIG_PASS" "SELECT
  (SELECT COUNT(*) FROM public.flyway_schema_history WHERE version IS NOT NULL AND success = TRUE),
  (SELECT COUNT(*) FROM public.flyway_schema_history WHERE version IS NOT NULL AND success = FALSE),
  (SELECT COUNT(*) FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname='public' AND c.relname='idx_auth_sessions_replaced_by_session_id' AND i.indisvalid AND i.indisready),
  (SELECT COUNT(*) FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname='public' AND NOT t.tgisinternal AND t.tgname IN ('trg_guard_user_role_assignment','trg_guard_auth_session_integrity','trg_a_guard_places_governance','trg_guard_storage_quarantine_integrity')),
  (SELECT COUNT(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace JOIN pg_roles r ON r.oid = p.proowner WHERE n.nspname='public' AND p.prosecdef AND r.rolname = '${MIG_USER}' AND NOT r.rolsuper AND p.proname IN ('rewit_purge_expired_auth_sessions','rewit_purge_deleted_user_auth_sessions','rewit_auto_resolve_removed_place_media_reports','rewit_release_place_quarantine_entry','rewit_confirm_storage_quarantine_entry')),
  (SELECT COUNT(*) FROM pg_constraint con JOIN pg_namespace n ON n.oid = con.connamespace WHERE n.nspname='public' AND con.conname IN ('uq_places_slug','chk_users_active_not_deleted','chk_checkin_coordinates_null'))")"
if [[ "$SCHEMA_AUDIT" == "46|0|1|4|5|3" ]]; then
  pass "histórico Flyway (46/0), índice V16 válido, 4 triggers, 5 funções SECURITY DEFINER sob rewit_migrator (não-superuser) e constraints verificados em dst"
else
  fail "auditoria estrutural em dst divergente (esperado 46|0|1|4|5|3, obtido ${SCHEMA_AUDIT})"
fi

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
echo "== 9. Inicialização real da API prod contra dst (validadores + readiness 8081/8080 + smoke HTTP)"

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

# DRL-01: chamada real ao endpoint interno de management `:8081/actuator/health/readiness`
ACTUATOR_READY_RESP="$("$RUNTIME" exec "$API_CONTAINER" bash -c 'exec 3<>/dev/tcp/127.0.0.1/8081 && printf "GET /actuator/health/readiness HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n" >&3 && cat <&3' 2>/dev/null || true)"
if printf '%s' "$ACTUATOR_READY_RESP" | grep -q 'HTTP/1\.1 200' && printf '%s' "$ACTUATOR_READY_RESP" | grep -q '"status":"UP"'; then
  pass "DRL-01: endpoint de management http://127.0.0.1:8081/actuator/health/readiness retornou HTTP 200 UP"
else
  fail "DRL-01: /actuator/health/readiness na porta 8081 falhou: ${ACTUATOR_READY_RESP}"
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
# 10. Parte B — Demonstração Laboratorial Separada de WAL Archiving e PITR (PITR-01)
#     (LABORATÓRIO DESCARTÁVEL — NÃO equivale a PITR gerenciado de produção)
# ------------------------------------------------------------------------------
echo "== 10. [LABORATÓRIO] Demonstração isolada de WAL Archiving e PITR (PITR-01)"

# Volumes descartáveis isolados com permissões mínimas 0700 pertencentes a postgres:postgres (ZERO chmod 0777)
PITR_WAL_VOL="rewit-${RUN_ID}-pitr-wal"
PITR_BASE_VOL="rewit-${RUN_ID}-pitr-base"
"$RUNTIME" volume create "${COMMON_LABELS[@]}" "$PITR_WAL_VOL" >/dev/null
"$RUNTIME" volume create "${COMMON_LABELS[@]}" "$PITR_BASE_VOL" >/dev/null
VOLUMES+=("$PITR_WAL_VOL" "$PITR_BASE_VOL")

PITR_SRC="rewit-${RUN_ID}-pitr-src"
CONTAINERS+=("$PITR_SRC")
POSTGRES_PASSWORD="$PG_ADMIN_PASS" "$RUNTIME" run -d --name "$PITR_SRC" \
  "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -e "POSTGRES_USER=${PG_ADMIN_USER}" \
  -e POSTGRES_PASSWORD \
  -e "POSTGRES_DB=rewit_pitr_lab" \
  -v "${PITR_WAL_VOL}:/wal-archive" \
  -v "${PITR_BASE_VOL}:/basebackup" \
  --entrypoint sh \
  "$PG_IMAGE" \
  -c 'chown postgres:postgres /wal-archive /basebackup && chmod 0700 /wal-archive /basebackup && exec docker-entrypoint.sh postgres -c wal_level=replica -c archive_mode=on -c "archive_command=test ! -f /wal-archive/%f && cp %p /wal-archive/.tmp.%f.$$ && mv /wal-archive/.tmp.%f.$$ /wal-archive/%f" -c archive_timeout=10' >/dev/null

if wait_pg_ready "$PITR_SRC" "rewit_pitr_lab"; then
  WAL_DIR_MODE="$("$RUNTIME" exec "$PITR_SRC" stat -c '%a' /wal-archive)"
  BASE_DIR_MODE="$("$RUNTIME" exec "$PITR_SRC" stat -c '%a' /basebackup)"
  if [[ "$WAL_DIR_MODE" == "700" && "$BASE_DIR_MODE" == "700" ]]; then
    pass "[LAB PITR] servidor primário descartável pronto com /wal-archive e /basebackup em 0700 (PITR-01)"
  else
    fail "[LAB PITR] permissões inesperadas nos diretórios PITR (wal=${WAL_DIR_MODE}, base=${BASE_DIR_MODE})"
  fi
else
  fail "[LAB PITR] servidor primário não ficou pronto"
  exit 1
fi

"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab \
  -c "CREATE TABLE public.pitr_lab_events (id SERIAL PRIMARY KEY, marker TEXT NOT NULL, created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp());" >/dev/null

# Basebackup físico antes do incidente
"$RUNTIME" exec "$PITR_SRC" gosu postgres pg_basebackup -U "$PG_ADMIN_USER" -D /basebackup/data -Ft -z -X none --checkpoint=fast >/dev/null

# Evento válido pré-incidente + captura exata do timestamp alvo + nome exato do segmento WAL pré-incidente
"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab \
  -c "INSERT INTO public.pitr_lab_events (marker) VALUES ('pre_incident_valid_state');" >/dev/null
PITR_TARGET_TIME="$("$RUNTIME" exec "$PITR_SRC" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US+00')")"
PRE_WAL_FILE="$("$RUNTIME" exec "$PITR_SRC" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT pg_catalog.pg_walfile_name(pg_catalog.pg_switch_wal())")"
sleep 2

# Simula incidente destrutivo acidental após T_TARGET + captura nome exato do segmento WAL pós-incidente
"$RUNTIME" exec "$PITR_SRC" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d rewit_pitr_lab \
  -c "DELETE FROM public.pitr_lab_events WHERE marker = 'pre_incident_valid_state'; INSERT INTO public.pitr_lab_events (marker) VALUES ('post_incident_accidental_mutation');" >/dev/null
POST_WAL_FILE="$("$RUNTIME" exec "$PITR_SRC" psql -X -q -At -U "$PG_ADMIN_USER" -d rewit_pitr_lab -c "SELECT pg_catalog.pg_walfile_name(pg_catalog.pg_switch_wal())")"

# Aguarda os DOIS segmentos WAL EXATOS (nunca conta arquivos `.backup` de pg_basebackup — PITR-01)
wait_exact_wal_files() {
  local cname="$1"
  local timeout_s="$2"
  shift 2
  local deadline=$(( $(date +%s) + timeout_s ))
  local f all_ok
  while true; do
    all_ok=1
    for f in "$@"; do
      if ! "$RUNTIME" exec "$cname" test -f "/wal-archive/${f}" 2>/dev/null; then
        all_ok=0
        break
      fi
    done
    if (( all_ok == 1 )); then
      return 0
    fi
    if (( $(date +%s) >= deadline )); then
      return 1
    fi
    sleep 0.5
  done
}

if [[ "$PRE_WAL_FILE" =~ ^[0-9A-F]{24}$ && "$POST_WAL_FILE" =~ ^[0-9A-F]{24}$ && "$PRE_WAL_FILE" != "$POST_WAL_FILE" ]] \
   && wait_exact_wal_files "$PITR_SRC" 30 "$PRE_WAL_FILE" "$POST_WAL_FILE"; then
  pass "[LAB PITR] segmentos WAL exatos arquivados atomicamente (pre=${PRE_WAL_FILE}, post=${POST_WAL_FILE}, sem contar .backup)"
else
  fail "[LAB PITR] falha ao arquivar os dois segmentos WAL exatos (pre=${PRE_WAL_FILE}, post=${POST_WAL_FILE})"
fi

# Regressão PITR-01: falha/timeout de espera por segmento WAL ausente encerra limpo sem resíduos
if wait_exact_wal_files "$PITR_SRC" 1 "FFFFFFFFFFFFFFFFFFFFFFFF"; then
  fail "[LAB PITR] espera por WAL inexistente deveria expirar por timeout"
else
  pass "[LAB PITR] timeout de espera por segmento WAL ausente detectado corretamente sem resíduos (PITR-01)"
fi

# Sobe NOVA instância isolada pitr-dst aplicando WAL até recovery_target_time
PITR_DST="rewit-${RUN_ID}-pitr-dst"
CONTAINERS+=("$PITR_DST")
"$RUNTIME" run -d --name "$PITR_DST" \
  "${COMMON_LABELS[@]}" \
  --network "$NETWORK_NAME" \
  -v "${PITR_WAL_VOL}:/wal-archive:ro" \
  -v "${PITR_BASE_VOL}:/basebackup:ro" \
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
