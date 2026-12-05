#!/usr/bin/env bash
# ==============================================================================
# REWIT - ORQUESTRADOR FAIL-CLOSED DE TESTES DE CARGA (F2-DEPLOY-04.2)
# ==============================================================================
# Sobe uma infraestrutura 100% descartável e isolada em rede interna (sem egress
# externo e sem publicação de portas no host) reproduzindo o perfil `prod` real:
#   - PostgreSQL 18 + PostGIS 3.6 com TLS `verify-full` e `pg_stat_statements`
#   - Redis 8 com TLS (`--tls-port 6380 --port 0`) e autenticação obrigatória
#   - SeaweedFS 4.47 com S3 HTTPS (`8443`) e bucket pré-provisionado
#   - API real construída por `infrastructure/docker/backend.Dockerfile` em `prod`
#   - `RewitMigrationRunner` aplicando migrations V1–V46 + auditoria de privilégios
#   - Dataset sintético determinístico sem PII (`generate-seed.py`)
#   - Gerador de carga k6 em container descartável (Perfis A, B, C e D)
#   - Coletor de observabilidade (Actuator 8081 interno, PG deltas, Redis, stats)
#   - Planos `EXPLAIN (ANALYZE, BUFFERS)` em transação READ ONLY + ROLLBACK
#   - Teardown seletivo garantido por `run-id` em EXIT/HUP/INT/TERM
#
# Códigos de saída contratuais:
#   0  — Execução aprovada (todos os guardrails atendidos e limpeza concluída)
#   1  — Falha de carga, guardrail/threshold violado ou erro de execução
#   2  — Erro de uso / argumento inválido
#   3  — Bloqueio de segurança (banco proibido, relatório dentro de repo Git, vazamento)
#   4  — Erro de ambiente/dependência ou runtime de container inacessível
# ==============================================================================

set -Eeuo pipefail

readonly EXIT_OK=0
readonly EXIT_FAIL=1
readonly EXIT_USAGE=2
readonly EXIT_BLOCKED=3
readonly EXIT_ENV=4

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BACKEND_DOCKERFILE="${REPO_ROOT}/infrastructure/docker/backend.Dockerfile"
SEED_GENERATOR="${REPO_ROOT}/infrastructure/load-tests/seed/generate-seed.py"
EXPLAIN_SQL="${REPO_ROOT}/infrastructure/load-tests/sql/explain-critical-queries.sql"
PG_METRICS_SQL="${REPO_ROOT}/infrastructure/load-tests/sql/collect-pg-metrics.sql"
COLLECTOR_SCRIPT="${REPO_ROOT}/infrastructure/load-tests/telemetry/collect-metrics.sh"
REPORT_BUILDER="${REPO_ROOT}/infrastructure/load-tests/telemetry/build-report.py"
K6_ROOT="${REPO_ROOT}/infrastructure/load-tests/k6"

# Imagens fixadas por versão e digest verificado (Docker Hub / OCI)
PG_IMAGE="${LOAD_TEST_PG_IMAGE:-docker.io/postgis/postgis:18-3.6@sha256:60f6ad1d21ea86a67d47780b9a0d1e1d200500f62b19293fa834d0dea80b8677}"
REDIS_IMAGE="${LOAD_TEST_REDIS_IMAGE:-docker.io/library/redis:8-alpine@sha256:3811787313eba226a2ef38658c6ccb91cd5e110edc89c37767de373120a0e5a0}"
S3_IMAGE="${LOAD_TEST_S3_IMAGE:-docker.io/chrislusf/seaweedfs:4.47@sha256:ce9e796f1fe6f06968f4c04bdaf8f678dad9c8acdfef3d244133d71bfa6bf882}"
K6_IMAGE="${LOAD_TEST_K6_IMAGE:-docker.io/grafana/k6:1.0.0@sha256:72f3a1dc3499819a5c608883f46e4ad8f464ba433969c45bcc97500f7e6a58dc}"

# Blocklist absoluta de bancos persistentes/reservados (nunca aceitos)
readonly FORBIDDEN_DB_NAMES="rewit rewit_dev rewit_ext rewit_prod rewit_test rewit_external_test rewit_db postgres template0 template1"

usage() {
  cat <<'EOF'
Uso:
  ./scripts/load-test.sh [opções]

Opções:
  --profile <perfil>        Perfil de carga: smoke (padrão), normal, saturation ou stress.
  --dataset <tamanho>       Dataset sintético: small ou benchmark (padrão depende do perfil).
  --seed <inteiro>          Seed determinística do dataset (padrão: 20260402).
  --duration <duração>      Sobrescreve a duração do cenário k6 (ex.: 45s, 2m, 5m).
  --max-vus <inteiro>       Teto total agregado de VUs simultâneos (incluindo cenários auxiliares) nos perfis normal/stress.
  --image <ref>             Reutiliza imagem backend já construída (evita cold build Maven).
  --report-dir <dir>        Diretório de saída dos relatórios (obrigatório fora de repo Git).
  --db-name <nome>          Nome do banco descartável (padrão: rewit_load).
  --runtime <docker|podman> Runtime explícito (ou variável LOAD_TEST_RUNTIME).
  --sample-interval <seg>   Intervalo de amostragem do coletor em segundos (padrão: 5).
  --enable-media            Habilita fluxo de ciclo de vida de mídia (rewit-media-pool + S3).
  --disable-media           Desabilita fluxo de mídia.
  --enable-moderation       Habilita cenário sintético de moderação (rewit-mod-pool).
  --disable-moderation      Desabilita cenário de moderação.
  -h, --help                Exibe esta ajuda e encerra com código 0.
EOF
}

PROFILE="smoke"
DATASET=""
SEED="20260402"
DURATION_OVERRIDE=""
MAX_VUS_OVERRIDE=""
EXTERNAL_IMAGE=""
REPORT_DIR=""
PG_DB="rewit_load"
RUNTIME="${LOAD_TEST_RUNTIME:-}"
SAMPLE_INTERVAL="5"
MEDIA_FLAG=""
MODERATION_FLAG=""

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit "$EXIT_OK"
      ;;
    --profile)
      (( $# >= 2 )) || { echo "ERRO: --profile exige um valor." >&2; exit "$EXIT_USAGE"; }
      PROFILE="$2"; shift 2 ;;
    --profile=*)
      PROFILE="${1#--profile=}"; shift ;;
    --dataset)
      (( $# >= 2 )) || { echo "ERRO: --dataset exige um valor." >&2; exit "$EXIT_USAGE"; }
      DATASET="$2"; shift 2 ;;
    --dataset=*)
      DATASET="${1#--dataset=}"; shift ;;
    --seed)
      (( $# >= 2 )) || { echo "ERRO: --seed exige um valor." >&2; exit "$EXIT_USAGE"; }
      SEED="$2"; shift 2 ;;
    --seed=*)
      SEED="${1#--seed=}"; shift ;;
    --duration)
      (( $# >= 2 )) || { echo "ERRO: --duration exige um valor." >&2; exit "$EXIT_USAGE"; }
      DURATION_OVERRIDE="$2"; shift 2 ;;
    --duration=*)
      DURATION_OVERRIDE="${1#--duration=}"; shift ;;
    --max-vus)
      (( $# >= 2 )) || { echo "ERRO: --max-vus exige um valor." >&2; exit "$EXIT_USAGE"; }
      MAX_VUS_OVERRIDE="$2"; shift 2 ;;
    --max-vus=*)
      MAX_VUS_OVERRIDE="${1#--max-vus=}"; shift ;;
    --image)
      (( $# >= 2 )) || { echo "ERRO: --image exige um valor." >&2; exit "$EXIT_USAGE"; }
      EXTERNAL_IMAGE="$2"; shift 2 ;;
    --image=*)
      EXTERNAL_IMAGE="${1#--image=}"; shift ;;
    --report-dir)
      (( $# >= 2 )) || { echo "ERRO: --report-dir exige um valor." >&2; exit "$EXIT_USAGE"; }
      REPORT_DIR="$2"; shift 2 ;;
    --report-dir=*)
      REPORT_DIR="${1#--report-dir=}"; shift ;;
    --db-name)
      (( $# >= 2 )) || { echo "ERRO: --db-name exige um valor." >&2; exit "$EXIT_USAGE"; }
      PG_DB="$2"; shift 2 ;;
    --db-name=*)
      PG_DB="${1#--db-name=}"; shift ;;
    --runtime)
      (( $# >= 2 )) || { echo "ERRO: --runtime exige um valor." >&2; exit "$EXIT_USAGE"; }
      RUNTIME="$2"; shift 2 ;;
    --runtime=*)
      RUNTIME="${1#--runtime=}"; shift ;;
    --sample-interval)
      (( $# >= 2 )) || { echo "ERRO: --sample-interval exige um valor." >&2; exit "$EXIT_USAGE"; }
      SAMPLE_INTERVAL="$2"; shift 2 ;;
    --sample-interval=*)
      SAMPLE_INTERVAL="${1#--sample-interval=}"; shift ;;
    --enable-media)
      MEDIA_FLAG="true"; shift ;;
    --disable-media)
      MEDIA_FLAG="false"; shift ;;
    --enable-moderation)
      MODERATION_FLAG="true"; shift ;;
    --disable-moderation)
      MODERATION_FLAG="false"; shift ;;
    *)
      echo "ERRO: opção desconhecida em load-test.sh: $1" >&2
      exit "$EXIT_USAGE"
      ;;
  esac
done

# ------------------------------------------------------------------------------
# 1. Validações fail-closed de argumentos, banco e caminhos (ANTES de containers)
# ------------------------------------------------------------------------------
case "$PROFILE" in
  smoke|normal|saturation|stress) ;;
  *)
    echo "ERRO: perfil inválido '${PROFILE}' (use smoke, normal, saturation ou stress)." >&2
    exit "$EXIT_USAGE"
    ;;
esac

if [[ -z "$DATASET" ]]; then
  case "$PROFILE" in
    smoke|saturation) DATASET="small" ;;
    normal|stress) DATASET="benchmark" ;;
  esac
fi

if [[ "$DATASET" != "small" && "$DATASET" != "benchmark" ]]; then
  echo "ERRO: --dataset inválido '${DATASET}' (use small ou benchmark)." >&2
  exit "$EXIT_USAGE"
fi

if ! [[ "$SEED" =~ ^[0-9]+$ ]]; then
  echo "ERRO: --seed deve ser um inteiro não negativo: '${SEED}'." >&2
  exit "$EXIT_USAGE"
fi

if [[ -n "$MAX_VUS_OVERRIDE" ]] && ! [[ "$MAX_VUS_OVERRIDE" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERRO: --max-vus deve ser inteiro positivo: '${MAX_VUS_OVERRIDE}'." >&2
  exit "$EXIT_USAGE"
fi

if [[ -n "$DURATION_OVERRIDE" ]] && ! [[ "$DURATION_OVERRIDE" =~ ^[1-9][0-9]*[smh]$ ]]; then
  echo "ERRO: --duration deve seguir formato k6 (ex.: 45s, 2m, 1h): '${DURATION_OVERRIDE}'." >&2
  exit "$EXIT_USAGE"
fi

if ! [[ "$SAMPLE_INTERVAL" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERRO: --sample-interval deve ser inteiro positivo: '${SAMPLE_INTERVAL}'." >&2
  exit "$EXIT_USAGE"
fi

# Allowlist sintática e blocklist absoluta de nomes de banco
if ! (LC_ALL=C; [[ "$PG_DB" =~ ^[a-z_][a-z0-9_]{0,62}$ ]]); then
  echo "BLOQUEADO: nome de banco inválido '${PG_DB}' (use apenas [a-z0-9_], sem URI/conninfo)." >&2
  exit "$EXIT_BLOCKED"
fi

for forbidden_db in $FORBIDDEN_DB_NAMES; do
  if [[ "$PG_DB" == "$forbidden_db" ]]; then
    echo "BLOQUEADO: banco '${PG_DB}' pertence à blocklist de bancos persistentes/reservados. Use um banco descartável (ex.: rewit_load)." >&2
    exit "$EXIT_BLOCKED"
  fi
done

# Defaults de cobertura de mídia e moderação por perfil
if [[ -z "$MEDIA_FLAG" ]]; then
  if [[ "$PROFILE" == "normal" || "$PROFILE" == "stress" ]]; then
    MEDIA_FLAG="true"
  else
    MEDIA_FLAG="false"
  fi
fi

if [[ -z "$MODERATION_FLAG" ]]; then
  if [[ "$PROFILE" == "normal" || "$PROFILE" == "stress" ]]; then
    MODERATION_FLAG="true"
  else
    MODERATION_FLAG="false"
  fi
fi

# Validação antecipada do orçamento total de VUs (--max-vus) ANTES de iniciar containers.
# Deve permanecer sincronizada com infrastructure/load-tests/k6/helpers/vu-budget.js.
if [[ -n "$MAX_VUS_OVERRIDE" && ( "$PROFILE" == "normal" || "$PROFILE" == "stress" ) ]]; then
  aux_vus=3 # auth (2) + health_probes (1)
  media_vus=0
  mod_vus=0
  if [[ "$MEDIA_FLAG" == "true" ]]; then
    media_vus=1
    aux_vus=$(( aux_vus + 1 ))
  fi
  if [[ "$MODERATION_FLAG" == "true" ]]; then
    mod_vus=1
    aux_vus=$(( aux_vus + 1 ))
  fi
  min_main_vus=1
  if [[ "$PROFILE" == "stress" ]]; then
    min_main_vus=4
  fi
  min_total_vus=$(( aux_vus + min_main_vus ))
  if (( MAX_VUS_OVERRIDE < min_total_vus )); then
    echo "ERRO: --max-vus=${MAX_VUS_OVERRIDE} insuficiente para perfil '${PROFILE}': cenários auxiliares habilitados consomem ${aux_vus} VUs (auth=2, health=1, media=${media_vus}, moderation=${mod_vus}) e o cenário principal exige pelo menos ${min_main_vus} VUs (mínimo total: ${min_total_vus})." >&2
    exit "$EXIT_USAGE"
  fi
fi

# Valida que REPORT_DIR não reside em nenhum repositório/worktree Git nem atravessa symlinks inseguros
check_path_outside_git() {
  local raw_path="$1"
  local probe_dir="$raw_path"
  if [[ -L "$raw_path" ]]; then
    echo "BLOQUEADO: --report-dir não pode ser um symlink: '${raw_path}'." >&2
    exit "$EXIT_BLOCKED"
  fi
  while [[ ! -e "$probe_dir" && "$probe_dir" != "/" && "$probe_dir" != "." ]]; do
    probe_dir="$(dirname "$probe_dir")"
  done
  local abs_probe
  abs_probe="$(realpath -e -- "$probe_dir" 2>/dev/null || true)"
  if [[ -z "$abs_probe" ]]; then
    echo "BLOQUEADO: não foi possível resolver diretório ancestral de '${raw_path}'." >&2
    exit "$EXIT_BLOCKED"
  fi

  local repo_real
  repo_real="$(realpath -e -- "$REPO_ROOT")"
  if [[ "$abs_probe" == "$repo_real" || "$abs_probe" == "${repo_real}/"* ]]; then
    echo "BLOQUEADO: --report-dir não pode apontar para dentro do repositório Git ('${raw_path}')." >&2
    exit "$EXIT_BLOCKED"
  fi

  local cur="$abs_probe"
  while true; do
    if [[ -e "${cur}/.git" ]]; then
      echo "BLOQUEADO: --report-dir reside dentro de uma árvore Git ('${cur}'). Informe um diretório fora do repositório." >&2
      exit "$EXIT_BLOCKED"
    fi
    [[ "$cur" == "/" ]] && break
    cur="$(dirname "$cur")"
  done

  if command -v git >/dev/null 2>&1; then
    if git -C "$abs_probe" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      echo "BLOQUEADO: --report-dir está dentro de uma worktree Git ('${raw_path}')." >&2
      exit "$EXIT_BLOCKED"
    fi
  fi
}

RUN_ID="load-$(date -u +%Y%m%d%H%M%S)-$$"
if [[ -z "$REPORT_DIR" ]]; then
  REPORT_DIR="${TMPDIR:-/tmp}/rewit-load-reports/${RUN_ID}"
fi
check_path_outside_git "$REPORT_DIR"

# ------------------------------------------------------------------------------
# 2. Dependências de ambiente e detecção do runtime de containers
# ------------------------------------------------------------------------------
detect_runtime() {
  if [[ -n "$RUNTIME" ]]; then
    if [[ "$RUNTIME" != "docker" && "$RUNTIME" != "podman" ]]; then
      echo "ERRO: runtime deve ser 'docker' ou 'podman' (recebido: '${RUNTIME}')." >&2
      exit "$EXIT_USAGE"
    fi
    if ! command -v "$RUNTIME" >/dev/null 2>&1 || ! "$RUNTIME" info >/dev/null 2>&1; then
      echo "ERRO: runtime '${RUNTIME}' indisponível ou daemon inacessível." >&2
      exit "$EXIT_ENV"
    fi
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
  exit "$EXIT_ENV"
}

for dep in openssl python3 realpath; do
  if ! command -v "$dep" >/dev/null 2>&1; then
    echo "ERRO: dependência obrigatória ausente no PATH: ${dep}" >&2
    exit "$EXIT_ENV"
  fi
done
detect_runtime

# ------------------------------------------------------------------------------
# 3. Preparação efêmera, segredos CSPRNG e teardown seletivo garantido
# ------------------------------------------------------------------------------
umask 077
NETWORK_NAME="rewit-${RUN_ID}-net"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rewit-${RUN_ID}.XXXXXX")"
chmod 0700 "$WORK"
mkdir -p "$REPORT_DIR"
chmod 0700 "$REPORT_DIR"

MOUNT_RO="ro"
MOUNT_RW="rw"
if [[ "$RUNTIME" == "podman" ]]; then
  MOUNT_RO="ro,z"
  MOUNT_RW="rw,z"
fi

COMMON_LABELS=(
  --label "rewit.load-test=true"
  --label "rewit.load-test.run-id=${RUN_ID}"
)

BUILT_IMAGE_LOCAL=0
IMAGE_TAG=""
COLLECTOR_PID=""
CLEANUP_DONE=0

cleanup() {
  local rc=$?
  trap - EXIT HUP INT TERM
  if (( CLEANUP_DONE == 1 )); then
    exit "$rc"
  fi
  CLEANUP_DONE=1

  if [[ -n "$COLLECTOR_PID" ]] && kill -0 "$COLLECTOR_PID" 2>/dev/null; then
    kill -TERM "$COLLECTOR_PID" 2>/dev/null || true
    wait "$COLLECTOR_PID" 2>/dev/null || true
  fi

  # Remoção estritamente seletiva pelos rótulos exclusivos desta execução (jamais prune)
  local cid
  while IFS= read -r cid; do
    [[ -z "$cid" ]] && continue
    "$RUNTIME" rm -f -v "$cid" >/dev/null 2>&1 || true
  done < <("$RUNTIME" ps -a -q --filter "label=rewit.load-test.run-id=${RUN_ID}" 2>/dev/null || true)

  "$RUNTIME" network rm "$NETWORK_NAME" >/dev/null 2>&1 || true

  if (( BUILT_IMAGE_LOCAL == 1 )) && [[ -n "$IMAGE_TAG" ]]; then
    "$RUNTIME" rmi -f "$IMAGE_TAG" >/dev/null 2>&1 || true
  fi

  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT HUP INT TERM

rand_hex() { openssl rand -hex "$1"; }
rand_b64() { openssl rand -base64 "$1" | tr -d '\n'; }

# Credenciais efêmeras exclusivas desta execução (nunca gravadas no repositório nem impressas)
PG_ADMIN_USER="rewit_pgsu"
PG_ADMIN_PASS="$(rand_hex 20)"
MGD_ADMIN_USER="managed_admin"
MGD_ADMIN_PASS="$(rand_hex 20)"
MIG_USER="rewit_migrator"
MIG_PASS="$(rand_hex 20)"
APP_PASS="$(rand_hex 20)"
MEDIA_PASS="$(rand_hex 20)"
MOD_PASS="$(rand_hex 20)"
REDIS_PASS="$(rand_hex 20)"
S3_ACCESS_KEY="$(rand_hex 16)"
S3_SECRET_KEY="$(rand_hex 24)"
S3_BUCKET="rewit-load-media"
TRUSTSTORE_PASS="$(rand_hex 16)"
JWT_SECRET_VAL="$(rand_b64 40)"
PEPPER_SECRET_VAL="$(rand_b64 40)"
REFRESH_SECRET_VAL="$(rand_b64 40)"
MOD_AUDIT_SECRET_VAL="$(rand_b64 40)"
RATE_LIMIT_SECRET_VAL="$(rand_b64 40)"
EMAIL_RESERVATION_SECRET_VAL="$(rand_b64 40)"
SYNTH_AUTH_PASSWORD="LoadTest!$(rand_hex 10)"

ALL_SECRETS=(
  "$PG_ADMIN_PASS" "$MGD_ADMIN_PASS" "$MIG_PASS"
  "$APP_PASS" "$MEDIA_PASS" "$MOD_PASS"
  "$REDIS_PASS" "$S3_SECRET_KEY" "$TRUSTSTORE_PASS"
  "$JWT_SECRET_VAL" "$PEPPER_SECRET_VAL" "$REFRESH_SECRET_VAL"
  "$MOD_AUDIT_SECRET_VAL" "$RATE_LIMIT_SECRET_VAL" "$EMAIL_RESERVATION_SECRET_VAL"
  "$SYNTH_AUTH_PASSWORD"
)

assert_no_secret_in_file() {
  local label="$1"
  local file="$2"
  [[ -f "$file" ]] || return 0
  local secret
  for secret in "${ALL_SECRETS[@]}"; do
    if grep -qF -- "$secret" "$file"; then
      echo "BLOQUEADO: segredo efêmero detectado em ${label}." >&2
      return 1
    fi
  done
  return 0
}

echo "=== Rewit Load Test (F2-DEPLOY-04.2) ==="
echo "  Run ID     : ${RUN_ID}"
echo "  Runtime    : ${RUNTIME}"
echo "  Perfil     : ${PROFILE} (dataset=${DATASET}, seed=${SEED})"
echo "  Banco alvo : ${PG_DB} (100% descartável)"
echo "  Mídia/Mod  : media=${MEDIA_FLAG}, moderation=${MODERATION_FLAG}"
echo "  Relatórios : ${REPORT_DIR}"

# ------------------------------------------------------------------------------
# 4. Imagem real do backend (reutilização via --image ou build único)
# ------------------------------------------------------------------------------
if [[ -n "$EXTERNAL_IMAGE" ]]; then
  if ! "$RUNTIME" image inspect "$EXTERNAL_IMAGE" >/dev/null 2>&1; then
    echo "ERRO: imagem informada em --image não encontrada no daemon '${RUNTIME}': ${EXTERNAL_IMAGE}" >&2
    exit "$EXIT_ENV"
  fi
  IMAGE_TAG="$EXTERNAL_IMAGE"
  echo "[OK] Reutilizando imagem backend existente: ${IMAGE_TAG}"
else
  IMAGE_TAG="rewit-backend:${RUN_ID}"
  # Registra propriedade da imagem ANTES do build para garantir limpeza mesmo em SIGINT/SIGTERM (L-02)
  BUILT_IMAGE_LOCAL=1
  BUILD_LOG="${WORK}/backend-build.log"
  echo "[..] Construindo imagem real via infrastructure/docker/backend.Dockerfile..."
  if "$RUNTIME" build -f "$BACKEND_DOCKERFILE" -t "$IMAGE_TAG" "${REPO_ROOT}/backend" >"$BUILD_LOG" 2>&1; then
    echo "[OK] Imagem backend construída: ${IMAGE_TAG}"
  else
    tail -n 60 "$BUILD_LOG" >&2 || true
    echo "ERRO: falha no build da imagem backend." >&2
    exit "$EXIT_FAIL"
  fi
fi

# ------------------------------------------------------------------------------
# 5. Rede interna (sem egress externo), CA efêmera, certificados TLS e truststore
# ------------------------------------------------------------------------------
NETWORK_MODE="internal"
if ! "$RUNTIME" network create --internal "$NETWORK_NAME" >/dev/null 2>&1; then
  echo "ERRO: falha ao criar rede isolada --internal '${NETWORK_NAME}'." >&2
  exit "$EXIT_ENV"
fi
echo "[OK] Rede isolada criada (modo=${NETWORK_MODE}, sem egress externo): ${NETWORK_NAME}"

# Separação estrita de segredos TLS por serviço sob $WORK (0700 — bloqueia travessia de outros usuários no host):
# - certs-ca (0700): guarda ca.key (0600) apenas durante a emissão e é removido em seguida
# - certs-public (0755 sob $WORK 0700): somente ca.crt e truststore.p12 (montado na API/migrator; zero chaves privadas)
# - certs-pg / certs-redis (0700): chave privada 0600 exclusiva de cada serviço
# - certs-s3 (0755 sob $WORK 0700): s3.key em 0644 exigido pelo handshake interno do SeaweedFS 4.47,
#   protegido no host pelo diretório pai $WORK (0700) e montado exclusivamente no container rewit-s3
CERT_CA_DIR="${WORK}/certs-ca"
CERT_PUBLIC_DIR="${WORK}/certs-public"
CERT_PG_DIR="${WORK}/certs-pg"
CERT_REDIS_DIR="${WORK}/certs-redis"
CERT_S3_DIR="${WORK}/certs-s3"
mkdir -p "$CERT_CA_DIR" "$CERT_PUBLIC_DIR" "$CERT_PG_DIR" "$CERT_REDIS_DIR" "$CERT_S3_DIR"
chmod 0700 "$CERT_CA_DIR" "$CERT_PG_DIR" "$CERT_REDIS_DIR"
chmod 0755 "$CERT_PUBLIC_DIR" "$CERT_S3_DIR"

openssl req -x509 -newkey rsa:2048 -sha256 -days 2 -nodes \
  -keyout "${CERT_CA_DIR}/ca.key" -out "${CERT_PUBLIC_DIR}/ca.crt" \
  -subj "/CN=rewit-load-ephemeral-ca" >/dev/null 2>&1
chmod 0600 "${CERT_CA_DIR}/ca.key"
chmod 0644 "${CERT_PUBLIC_DIR}/ca.crt"

issue_server_cert() {
  local name="$1"
  local dns="$2"
  local target_dir="$3"
  local key_mode="${4:-0600}"
  local ext_file="${WORK}/${name}.ext"
  cat > "$ext_file" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:${dns}
EOF
  openssl req -newkey rsa:2048 -nodes \
    -keyout "${target_dir}/${name}.key" -out "${WORK}/${name}.csr" \
    -subj "/CN=${dns}" >/dev/null 2>&1
  openssl x509 -req -in "${WORK}/${name}.csr" \
    -CA "${CERT_PUBLIC_DIR}/ca.crt" -CAkey "${CERT_CA_DIR}/ca.key" -CAcreateserial \
    -out "${target_dir}/${name}.crt" -days 2 -sha256 -extfile "$ext_file" >/dev/null 2>&1
  cp "${CERT_PUBLIC_DIR}/ca.crt" "${target_dir}/ca.crt"
  chmod 0644 "${target_dir}/ca.crt" "${target_dir}/${name}.crt"
  chmod "$key_mode" "${target_dir}/${name}.key"
  rm -f "${WORK}/${name}.csr" "$ext_file"
}

issue_server_cert "pg" "rewit-pg" "$CERT_PG_DIR" "0600"
issue_server_cert "redis" "rewit-redis" "$CERT_REDIS_DIR" "0600"
issue_server_cert "s3" "rewit-s3" "$CERT_S3_DIR" "0644"

# Remove chave privada da CA imediatamente após emitir os certificados dos serviços
rm -rf "$CERT_CA_DIR"

# Truststore PKCS12 contendo apenas a CA pública efêmera (sem acesso a qualquer chave privada)
TRUSTSTORE_CONTAINER="rewit-${RUN_ID}-truststore"
TRUSTSTORE_PASS="$TRUSTSTORE_PASS" "$RUNTIME" run --rm \
  "${COMMON_LABELS[@]}" \
  --name "$TRUSTSTORE_CONTAINER" \
  --user 0 \
  --entrypoint sh \
  -e TRUSTSTORE_PASS \
  -v "${CERT_PUBLIC_DIR}:/certs:${MOUNT_RW}" \
  "$IMAGE_TAG" \
  -c 'cp "$JAVA_HOME/lib/security/cacerts" /certs/truststore.p12 && chmod 0644 /certs/truststore.p12 && "$JAVA_HOME/bin/keytool" -storepasswd -keystore /certs/truststore.p12 -storepass changeit -new "$TRUSTSTORE_PASS" >/dev/null 2>&1 && "$JAVA_HOME/bin/keytool" -importcert -noprompt -alias rewit-load-ca -file /certs/ca.crt -keystore /certs/truststore.p12 -storepass "$TRUSTSTORE_PASS" >/dev/null 2>&1 && chmod 0644 /certs/truststore.p12'
echo "[OK] CA efêmera, certificados TLS isolados por serviço (chaves 0600) e truststore JVM gerados"

# ------------------------------------------------------------------------------
# 6. Subida da infraestrutura descartável (PG 18 TLS + Redis 8 TLS + SeaweedFS HTTPS)
# ------------------------------------------------------------------------------
PG_STAGE="${WORK}/pg-stage"
mkdir -p "${PG_STAGE}/init" "${PG_STAGE}/sql"
cp "${REPO_ROOT}/infrastructure/postgres/init/"* "${PG_STAGE}/init/"
cp "${REPO_ROOT}/infrastructure/postgres/provision-runtime-role.sql" "${PG_STAGE}/sql/"
chmod 0755 "${PG_STAGE}/init/02-create-app-role.sh"
chmod -R a+rX "$PG_STAGE"

PG_CONTAINER="rewit-${RUN_ID}-pg"
REDIS_CONTAINER="rewit-${RUN_ID}-redis"
S3_CONTAINER="rewit-${RUN_ID}-s3"
API_CONTAINER="rewit-${RUN_ID}-api"
K6_CONTAINER="rewit-${RUN_ID}-k6"

POSTGRES_PASSWORD="$PG_ADMIN_PASS" APP_DB_PASSWORD="$APP_PASS" MEDIA_DB_PASSWORD="$MEDIA_PASS" MOD_DB_PASSWORD="$MOD_PASS" \
"$RUNTIME" run -d \
  "${COMMON_LABELS[@]}" \
  --name "$PG_CONTAINER" \
  --network "$NETWORK_NAME" --network-alias rewit-pg \
  -e "POSTGRES_USER=${PG_ADMIN_USER}" \
  -e POSTGRES_PASSWORD \
  -e "POSTGRES_DB=${PG_DB}" \
  -e APP_DB_USER=rewit_app -e APP_DB_PASSWORD \
  -e MEDIA_DB_USER=rewit_media -e MEDIA_DB_PASSWORD \
  -e MOD_DB_USER=rewit_mod -e MOD_DB_PASSWORD \
  -v "${PG_STAGE}/init:/docker-entrypoint-initdb.d:${MOUNT_RO}" \
  -v "${PG_STAGE}/sql:/opt/rewit/postgres:${MOUNT_RO}" \
  -v "${CERT_PG_DIR}:/certs:${MOUNT_RO}" \
  --entrypoint sh \
  "$PG_IMAGE" \
  -c 'mkdir -p /tmp/pg-tls && cp /certs/pg.crt /tmp/pg-tls/server.crt && cp /certs/pg.key /tmp/pg-tls/server.key && chown -R postgres:postgres /tmp/pg-tls && chmod 0600 /tmp/pg-tls/server.key && exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tmp/pg-tls/server.crt -c ssl_key_file=/tmp/pg-tls/server.key -c shared_preload_libraries=pg_stat_statements -c pg_stat_statements.track=all -c pg_stat_statements.max=5000 -c max_connections=120' >/dev/null

REDIS_CONF_DIR="${WORK}/redis-conf"
mkdir -p "$REDIS_CONF_DIR"
chmod 0700 "$REDIS_CONF_DIR"
REDIS_CONF_FILE="${REDIS_CONF_DIR}/redis.conf"
cat > "$REDIS_CONF_FILE" <<EOF
port 0
tls-port 6380
tls-cert-file /certs/redis.crt
tls-key-file /certs/redis.key
tls-ca-cert-file /certs/ca.crt
tls-auth-clients no
requirepass ${REDIS_PASS}
EOF
chmod 0600 "$REDIS_CONF_FILE"

"$RUNTIME" run -d \
  "${COMMON_LABELS[@]}" \
  --name "$REDIS_CONTAINER" \
  --network "$NETWORK_NAME" --network-alias rewit-redis \
  -v "${CERT_REDIS_DIR}:/certs:${MOUNT_RO}" \
  -v "${REDIS_CONF_DIR}:/etc/redis-load:${MOUNT_RO}" \
  --entrypoint redis-server \
  "$REDIS_IMAGE" \
  /etc/redis-load/redis.conf >/dev/null

AWS_ACCESS_KEY_ID="$S3_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$S3_SECRET_KEY" \
"$RUNTIME" run -d \
  "${COMMON_LABELS[@]}" \
  --name "$S3_CONTAINER" \
  --network "$NETWORK_NAME" --network-alias rewit-s3 \
  -e AWS_ACCESS_KEY_ID \
  -e AWS_SECRET_ACCESS_KEY \
  -v "${CERT_S3_DIR}:/certs:${MOUNT_RO}" \
  "$S3_IMAGE" \
  mini -dir=/data -s3.port=8333 -s3.port.https=8443 -s3.cert.file=/certs/s3.crt -s3.key.file=/certs/s3.key -bucket="$S3_BUCKET" >/dev/null

pg_ready=0
for _ in $(seq 1 90); do
  if "$RUNTIME" logs "$PG_CONTAINER" 2>&1 | grep -q 'PostgreSQL init process complete' \
     && "$RUNTIME" exec "$PG_CONTAINER" pg_isready -h 127.0.0.1 -U "$PG_ADMIN_USER" -d "$PG_DB" >/dev/null 2>&1; then
    pg_ready=1
    break
  fi
  sleep 1
done
if (( pg_ready != 1 )); then
  "$RUNTIME" logs "$PG_CONTAINER" >&2 || true
  echo "ERRO: PostgreSQL TLS não ficou pronto no prazo." >&2
  exit "$EXIT_FAIL"
fi

# Provisiona topologia não-superuser (03.5.1) + extensão pg_stat_statements em schema isolado
# (mantém o schema public idêntico à produção e senhas fora de argv)
PG_ROLES_SQL="${WORK}/provision-migrator.sql"
cat > "$PG_ROLES_SQL" <<SQL
CREATE SCHEMA IF NOT EXISTS rewit_monitoring;
REVOKE ALL ON SCHEMA rewit_monitoring FROM PUBLIC;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements WITH SCHEMA rewit_monitoring;
CREATE ROLE ${MGD_ADMIN_USER} LOGIN NOSUPERUSER NOCREATEDB CREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD '${MGD_ADMIN_PASS}';
GRANT CONNECT ON DATABASE ${PG_DB} TO ${MGD_ADMIN_USER};
GRANT USAGE, CREATE ON SCHEMA public TO ${MGD_ADMIN_USER};
CREATE ROLE ${MIG_USER} LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS PASSWORD '${MIG_PASS}';
GRANT CONNECT ON DATABASE ${PG_DB} TO ${MIG_USER};
GRANT USAGE, CREATE ON SCHEMA public TO ${MIG_USER};
SQL
chmod 0600 "$PG_ROLES_SQL"
"$RUNTIME" exec -i "$PG_CONTAINER" psql -X -q -v ON_ERROR_STOP=1 -U "$PG_ADMIN_USER" -d "$PG_DB" < "$PG_ROLES_SQL"
rm -f "$PG_ROLES_SQL"

redis_ready=0
for _ in $(seq 1 30); do
  if REDISCLI_AUTH="$REDIS_PASS" "$RUNTIME" exec -e REDISCLI_AUTH "$REDIS_CONTAINER" \
       redis-cli --tls --cacert /certs/ca.crt -h rewit-redis -p 6380 PING 2>/dev/null | grep -qx 'PONG'; then
    redis_ready=1
    break
  fi
  sleep 1
done
if (( redis_ready != 1 )); then
  "$RUNTIME" logs "$REDIS_CONTAINER" >&2 || true
  echo "ERRO: Redis TLS não respondeu PONG." >&2
  exit "$EXIT_FAIL"
fi

s3_tcp_ready=0
for _ in $(seq 1 45); do
  if "$RUNTIME" exec "$S3_CONTAINER" sh -c 'nc -z -w 2 127.0.0.1 8443' >/dev/null 2>&1; then
    s3_tcp_ready=1
    break
  fi
  sleep 1
done
if (( s3_tcp_ready != 1 )); then
  "$RUNTIME" logs "$S3_CONTAINER" >&2 || true
  echo "ERRO: SeaweedFS não abriu a porta TCP 8443 no prazo." >&2
  exit "$EXIT_FAIL"
fi

# Validação real de handshake TLS com a CA efêmera e hostname 'rewit-s3' (sem -k/--insecure; N-02).
# Não substitui a validação do bucket S3, que ocorre no readiness da API (etapa 9).
s3_tls_ready=0
s3_tls_last_rc=0
s3_tls_max_attempts="${LOAD_TEST_S3_TLS_PROBE_ATTEMPTS:-15}"
for attempt in $(seq 1 "$s3_tls_max_attempts"); do
  s3_tls_last_rc=0
  "$RUNTIME" exec "$S3_CONTAINER" \
    curl -sS -o /dev/null --connect-timeout 2 --max-time 4 \
    --cacert /certs/ca.crt \
    --resolve rewit-s3:8443:127.0.0.1 \
    "https://rewit-s3:8443/" >/dev/null 2>&1 || s3_tls_last_rc=$?
  if (( s3_tls_last_rc == 0 )); then
    s3_tls_ready=1
    break
  fi
  if (( attempt < s3_tls_max_attempts )); then
    sleep 1
  fi
done
if (( s3_tls_ready != 1 )); then
  "$RUNTIME" logs "$S3_CONTAINER" >&2 || true
  if (( s3_tls_last_rc == 28 )); then
    echo "ERRO: SeaweedFS abriu TCP 8443, mas atingiu timeout no handshake HTTPS para 'rewit-s3' (curl rc=28)." >&2
  else
    echo "ERRO: SeaweedFS abriu TCP 8443, mas falhou no handshake TLS/validação da CA efêmera para 'rewit-s3' (curl rc=${s3_tls_last_rc})." >&2
  fi
  exit "$EXIT_FAIL"
fi
echo "[OK] Infraestrutura descartável pronta (PG 18 TLS + pg_stat_statements, Redis 8 TLS, SeaweedFS TLS validado para rewit-s3; bucket S3 validado no readiness da API)"

# ------------------------------------------------------------------------------
# 7. Migrations V1–V46 via RewitMigrationRunner (mesma imagem real)
# ------------------------------------------------------------------------------
DATABASE_URL_TLS="jdbc:postgresql://rewit-pg:5432/${PG_DB}?sslmode=verify-full&sslrootcert=/certs/ca.crt"
MIGRATE_LOG="${WORK}/migrate.log"
MIGRATE_CONTAINER="rewit-${RUN_ID}-migrate"

FLYWAY_DB_PASSWORD="$MIG_PASS" "$RUNTIME" run --rm \
  "${COMMON_LABELS[@]}" \
  --name "$MIGRATE_CONTAINER" \
  --network "$NETWORK_NAME" \
  --read-only --tmpfs /tmp \
  --cap-drop ALL --security-opt no-new-privileges:true \
  --entrypoint java \
  -e "DATABASE_URL=${DATABASE_URL_TLS}" \
  -e "FLYWAY_DB_USER=${MIG_USER}" \
  -e FLYWAY_DB_PASSWORD \
  -v "${CERT_PUBLIC_DIR}:/certs:${MOUNT_RO}" \
  "$IMAGE_TAG" \
  -Dloader.main=com.rewit.migration.RewitMigrationRunner -jar /app/app.jar \
  >"$MIGRATE_LOG" 2>&1 || {
    cat "$MIGRATE_LOG" >&2
    echo "ERRO: RewitMigrationRunner falhou ao aplicar V1–V46." >&2
    exit "$EXIT_FAIL"
  }
assert_no_secret_in_file "logs do RewitMigrationRunner" "$MIGRATE_LOG" || exit "$EXIT_BLOCKED"
echo "[OK] RewitMigrationRunner aplicou V1–V46 e validou rewit_assert_runtime_privileges()"

# ------------------------------------------------------------------------------
# 8. Geração e aplicação do dataset sintético determinístico + JWTs efêmeros
# ------------------------------------------------------------------------------
K6_DATA_DIR="${WORK}/k6-data"
K6_SCRIPTS_STAGE="${WORK}/k6-scripts"
K6_OUT_DIR="${WORK}/k6-out"
TELEMETRY_DIR="${WORK}/telemetry"
mkdir -p "$K6_DATA_DIR" "$K6_SCRIPTS_STAGE" "$K6_OUT_DIR" "$TELEMETRY_DIR"
chmod 0700 "$K6_DATA_DIR" "$K6_OUT_DIR" "$TELEMETRY_DIR"
chmod 0755 "$K6_SCRIPTS_STAGE"

cp -R "${K6_ROOT}/." "${K6_SCRIPTS_STAGE}/"
chmod -R u=rwX,go=rX "$K6_SCRIPTS_STAGE"

SEED_SQL="${WORK}/seed.sql"
MANIFEST_JSON="${K6_DATA_DIR}/manifest.json"
TOKENS_JSON="${K6_DATA_DIR}/tokens.json"

LOAD_TEST_JWT_SECRET="$JWT_SECRET_VAL" python3 "$SEED_GENERATOR" \
  --dataset "$DATASET" \
  --seed "$SEED" \
  --sql-out "$SEED_SQL" \
  --manifest-out "$MANIFEST_JSON" \
  --tokens-out "$TOKENS_JSON" \
  --jwt-secret-env LOAD_TEST_JWT_SECRET \
  --jwt-ttl-seconds 3600

# Mantém manifesto e tokens restritos ao dono; container k6 executa com o mesmo UID:GID do host
chmod 0600 "$MANIFEST_JSON" "$TOKENS_JSON"

PGPASSWORD="$MIG_PASS" "$RUNTIME" exec -i \
  -e PGPASSWORD \
  -e PGSSLMODE=verify-full \
  -e PGSSLROOTCERT=/certs/ca.crt \
  "$PG_CONTAINER" \
  psql -X -q -v ON_ERROR_STOP=1 -h rewit-pg -p 5432 -U "$MIG_USER" -d "$PG_DB" \
  < "$SEED_SQL"

# Confirma privilégios e integridade após carga do seed
PGPASSWORD="$MIG_PASS" "$RUNTIME" exec \
  -e PGPASSWORD \
  -e PGSSLMODE=verify-full \
  -e PGSSLROOTCERT=/certs/ca.crt \
  "$PG_CONTAINER" \
  psql -X -q -v ON_ERROR_STOP=1 -h rewit-pg -p 5432 -U "$MIG_USER" -d "$PG_DB" \
  -c "SELECT public.rewit_assert_runtime_privileges();" >/dev/null

echo "[OK] Dataset sintético determinístico (${DATASET}, seed=${SEED}) aplicado e ANALYZE concluído"

# ------------------------------------------------------------------------------
# 9. Subida da API real em perfil `prod` (zero variáveis migrator; 8081 interna)
# ------------------------------------------------------------------------------
API_LOG="${WORK}/api-prod.log"
API_JAVA_OPTS="-XX:MaxRAMPercentage=75.0 -XX:+UseG1GC -XX:+ExitOnOutOfMemoryError -Djavax.net.ssl.trustStore=/certs/truststore.p12 -Djavax.net.ssl.trustStorePassword=${TRUSTSTORE_PASS}"

API_ENV_FILE="${WORK}/api-prod.env"
cat > "$API_ENV_FILE" <<EOF
SPRING_PROFILES_ACTIVE=prod
ENVIRONMENT=homolog
SERVER_PORT=8080
MANAGEMENT_SERVER_PORT=8081
MANAGEMENT_SERVER_ADDRESS=0.0.0.0
DATABASE_URL=${DATABASE_URL_TLS}
APP_DB_USER=rewit_app
APP_DB_PASSWORD=${APP_PASS}
MEDIA_DB_USER=rewit_media
MEDIA_DB_PASSWORD=${MEDIA_PASS}
MOD_DB_USER=rewit_mod
MOD_DB_PASSWORD=${MOD_PASS}
REDIS_HOST=rewit-redis
REDIS_PORT=6380
REDIS_PASSWORD=${REDIS_PASS}
REDIS_SSL_ENABLED=true
OBJECT_STORAGE_ENDPOINT=https://rewit-s3:8443
OBJECT_STORAGE_ACCESS_KEY=${S3_ACCESS_KEY}
OBJECT_STORAGE_SECRET_KEY=${S3_SECRET_KEY}
OBJECT_STORAGE_BUCKET=${S3_BUCKET}
OBJECT_STORAGE_AUTO_CREATE_BUCKET=false
JWT_SECRET=${JWT_SECRET_VAL}
PASSWORD_PEPPER_SECRET=${PEPPER_SECRET_VAL}
PASSWORD_PEPPER_KEY_ID=v1
REFRESH_TOKEN_SECRET=${REFRESH_SECRET_VAL}
MODERATION_AUDIT_SECRET=${MOD_AUDIT_SECRET_VAL}
MODERATION_AUDIT_KEY_ID=v1
RATE_LIMIT_KEY_SECRET=${RATE_LIMIT_SECRET_VAL}
ACCOUNT_EMAIL_RESERVATION_SECRET=${EMAIL_RESERVATION_SECRET_VAL}
JAVA_OPTS=${API_JAVA_OPTS}
EOF
chmod 0600 "$API_ENV_FILE"

"$RUNTIME" run -d \
  "${COMMON_LABELS[@]}" \
  --name "$API_CONTAINER" \
  --network "$NETWORK_NAME" --network-alias rewit-api \
  --read-only --tmpfs /tmp \
  --cap-drop ALL --security-opt no-new-privileges:true \
  --env-file "$API_ENV_FILE" \
  -v "${CERT_PUBLIC_DIR}:/certs:${MOUNT_RO}" \
  "$IMAGE_TAG" >/dev/null
rm -f "$API_ENV_FILE"

api_ready=0
for _ in $(seq 1 90); do
  if "$RUNTIME" exec "$API_CONTAINER" curl -fsS --max-time 4 "http://127.0.0.1:8081/actuator/health/readiness" 2>/dev/null | grep -q '"status":"UP"' \
     && "$RUNTIME" exec "$API_CONTAINER" curl -fsS --max-time 4 "http://127.0.0.1:8080/readyz" 2>/dev/null | grep -q '"status":"UP"' \
     && "$RUNTIME" exec "$API_CONTAINER" curl -fsS --max-time 4 "http://127.0.0.1:8080/livez" 2>/dev/null | grep -q '"status":"UP"'; then
    api_ready=1
    break
  fi
  if ! "$RUNTIME" container inspect -f '{{.State.Running}}' "$API_CONTAINER" 2>/dev/null | grep -qx 'true'; then
    break
  fi
  sleep 1
done

"$RUNTIME" logs "$API_CONTAINER" >"$API_LOG" 2>&1 || true
if (( api_ready != 1 )); then
  tail -n 80 "$API_LOG" >&2 || true
  echo "ERRO: API prod não atingiu readiness UP no prazo (verifique logs acima para DB, Redis ou readiness S3/objectStorage)." >&2
  exit "$EXIT_FAIL"
fi
echo "[OK] API prod operacional (/livez, /readyz e 8081/actuator/health/readiness = 200 UP)"

# ------------------------------------------------------------------------------
# 10. Prova empírica do contrato JWT (§3) e bootstrap de contas reais via /auth/register
# ------------------------------------------------------------------------------
FIRST_USER_TOKEN="$(python3 - "$MANIFEST_JSON" "$TOKENS_JSON" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
t = json.load(open(sys.argv[2], encoding="utf-8"))
print(t["user_tokens"][m["users"][0]["id"]])
PY
)"

# Valida estritamente o formato JWT base64url (3 segmentos, sem aspas, controles ou quebras de linha)
# antes de compor a diretiva stdin do curl (N-05); nunca imprime o valor em caso de falha
if [[ "$FIRST_USER_TOKEN" == *$'\n'* || "$FIRST_USER_TOKEN" == *$'\r'* ]] \
   || ! (LC_ALL=C; [[ "$FIRST_USER_TOKEN" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]); then
  echo "ERRO: token JWT efêmero fora do formato base64url esperado para validação via curl --config -." >&2
  exit "$EXIT_FAIL"
fi

# Trafega header Authorization exclusivamente via stdin (curl --config -), jamais em argv (M-01)
ME_STATUS="$(printf 'header = "Authorization: Bearer %s"\n' "$FIRST_USER_TOKEN" \
  | "$RUNTIME" exec -i "$API_CONTAINER" \
      curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      --config - \
      "http://127.0.0.1:8080/api/v1/auth/me")"
if [[ "$ME_STATUS" != "200" ]]; then
  echo "ERRO: validação do contrato JWT contra GET /api/v1/auth/me falhou (HTTP ${ME_STATUS})." >&2
  exit "$EXIT_FAIL"
fi
echo "[OK] Contrato JWT HS256 verificado contra GET /api/v1/auth/me real (HTTP 200)"

# Registra lote enxuto de contas reais via POST /api/v1/auth/register para login/refresh reais
# (mantém folga ampla dentro do limite global REGISTRATION=30/min; senha nunca passa em argv)
AUTH_ACCOUNTS_COUNT=6
if [[ "$PROFILE" == "saturation" ]]; then
  AUTH_ACCOUNTS_COUNT=2
elif [[ "$PROFILE" == "normal" || "$PROFILE" == "stress" ]]; then
  AUTH_ACCOUNTS_COUNT=8
fi

AUTH_ACCOUNTS_JSON="${K6_DATA_DIR}/auth-accounts.json"
accounts_tmp="${WORK}/auth-accounts-raw.jsonl"
: > "$accounts_tmp"

for idx in $(seq 1 "$AUTH_ACCOUNTS_COUNT"); do
  reg_tag="${RUN_ID//[^a-zA-Z0-9]/}"
  reg_tag="${reg_tag: -8}"
  reg_email="auth-seed-${reg_tag}-${idx}@loadtest.rewit.invalid"
  reg_handle="as_${reg_tag}_${idx}"
  reg_handle="${reg_handle:0:28}"
  reg_resp="$(LOAD_TEST_AUTH_PASS="$SYNTH_AUTH_PASSWORD" python3 - "$reg_email" "$reg_handle" "$idx" <<'PY' \
    | "$RUNTIME" exec -i "$API_CONTAINER" \
        curl -fsS --max-time 10 \
        -X POST "http://127.0.0.1:8080/api/v1/auth/register" \
        -H "Content-Type: application/json" \
        --data-binary @-
import json, os, sys
print(json.dumps({
    "email": sys.argv[1],
    "password": os.environ["LOAD_TEST_AUTH_PASS"],
    "handle": sys.argv[2],
    "displayName": f"Auth Seed {sys.argv[3]}",
}))
PY
)"
  printf '%s\t%s\t%s\n' "$reg_email" "$reg_handle" "$reg_resp" >> "$accounts_tmp"
done

LOAD_TEST_AUTH_PASS="$SYNTH_AUTH_PASSWORD" python3 - "$accounts_tmp" "$AUTH_ACCOUNTS_JSON" <<'PY'
import json, os, sys
default_pass = os.environ["LOAD_TEST_AUTH_PASS"]
rows = []
with open(sys.argv[1], encoding="utf-8") as fh:
    for line in fh:
        line = line.strip()
        if not line:
            continue
        email, handle, raw_resp = line.split("\t", 2)
        parsed = json.loads(raw_resp)
        rows.append({
            "email": email,
            "handle": handle,
            "password": default_pass,
            "userId": parsed["user"]["id"],
            "accessToken": parsed["accessToken"],
            "refreshToken": parsed["refreshToken"],
        })
with open(sys.argv[2], "w", encoding="utf-8") as out:
    json.dump({"default_password": default_pass, "accounts": rows}, out, ensure_ascii=False)
    out.write("\n")
PY
chmod 0600 "$AUTH_ACCOUNTS_JSON"
rm -f "$accounts_tmp"
echo "[OK] ${AUTH_ACCOUNTS_COUNT} contas reais registradas via POST /api/v1/auth/register para fluxos de login/refresh"

# ------------------------------------------------------------------------------
# 11. Planos EXPLAIN (ANALYZE, BUFFERS) READ ONLY e snapshot inicial (before)
# ------------------------------------------------------------------------------
EXPLAIN_RAW="${REPORT_DIR}/explain-analyze.txt"
PGPASSWORD="$APP_PASS" "$RUNTIME" exec -i \
  -e PGPASSWORD \
  -e PGSSLMODE=verify-full \
  -e PGSSLROOTCERT=/certs/ca.crt \
  "$PG_CONTAINER" \
  psql -X -q -v ON_ERROR_STOP=1 -h rewit-pg -p 5432 -U rewit_app -d "$PG_DB" \
  < "$EXPLAIN_SQL" > "$EXPLAIN_RAW"
echo "[OK] EXPLAIN (ANALYZE, BUFFERS) das 9 consultas críticas coletado em transação READ ONLY"

PGPASSWORD="$PG_ADMIN_PASS" REDISCLI_AUTH="$REDIS_PASS" \
  bash "$COLLECTOR_SCRIPT" snapshot \
    --runtime "$RUNTIME" \
    --out-dir "$TELEMETRY_DIR" \
    --label before \
    --api-container "$API_CONTAINER" \
    --pg-container "$PG_CONTAINER" \
    --redis-container "$REDIS_CONTAINER" \
    --s3-container "$S3_CONTAINER" \
    --pg-user "$PG_ADMIN_USER" \
    --pg-db "$PG_DB" \
    --pg-sql "$PG_METRICS_SQL"

# Inicia amostragem periódica em background (nunca toca porta 8080 da API)
PGPASSWORD="$PG_ADMIN_PASS" REDISCLI_AUTH="$REDIS_PASS" \
  bash "$COLLECTOR_SCRIPT" loop \
    --interval "$SAMPLE_INTERVAL" \
    --runtime "$RUNTIME" \
    --out-dir "$TELEMETRY_DIR" \
    --api-container "$API_CONTAINER" \
    --pg-container "$PG_CONTAINER" \
    --redis-container "$REDIS_CONTAINER" \
    --s3-container "$S3_CONTAINER" \
    --k6-container "$K6_CONTAINER" \
    --pg-user "$PG_ADMIN_USER" \
    --pg-db "$PG_DB" \
    --pg-sql "$PG_METRICS_SQL" &
COLLECTOR_PID=$!

# ------------------------------------------------------------------------------
# 12. Execução do k6 em container descartável na rede interna isolada
# ------------------------------------------------------------------------------
K6_SCRIPT_REL="/scripts/scenarios/${PROFILE}.js"
K6_SUMMARY_JSON="${K6_OUT_DIR}/k6-summary.json"
K6_CONSOLE_LOG="${REPORT_DIR}/k6-console.log"

K6_USER_ARGS=(--user "$(id -u):$(id -g)")
if [[ "$RUNTIME" == "podman" ]]; then
  K6_USER_ARGS+=(--userns=keep-id)
fi

start_epoch="$(date +%s)"
k6_rc=0
"$RUNTIME" run --rm \
  "${COMMON_LABELS[@]}" \
  "${K6_USER_ARGS[@]}" \
  --name "$K6_CONTAINER" \
  --network "$NETWORK_NAME" \
  --cap-drop ALL --security-opt no-new-privileges:true \
  -e API_BASE_URL=http://rewit-api:8080 \
  -e MGMT_BASE_URL=http://rewit-api:8081 \
  -e LOAD_DATA_DIR=/data \
  -e "LOAD_RUN_ID=${RUN_ID}" \
  -e "LOAD_MEDIA_ENABLED=${MEDIA_FLAG}" \
  -e "LOAD_MODERATION_ENABLED=${MODERATION_FLAG}" \
  -e "LOAD_DURATION=${DURATION_OVERRIDE}" \
  -e "LOAD_MAX_VUS=${MAX_VUS_OVERRIDE}" \
  -v "${K6_SCRIPTS_STAGE}:/scripts:${MOUNT_RO}" \
  -v "${K6_DATA_DIR}:/data:${MOUNT_RO}" \
  -v "${K6_OUT_DIR}:/out:${MOUNT_RW}" \
  "$K6_IMAGE" \
  run \
  --summary-trend-stats="avg,min,med,max,p(90),p(95),p(99)" \
  --summary-export=/out/k6-summary.json \
  "$K6_SCRIPT_REL" \
  >"$K6_CONSOLE_LOG" 2>&1 || k6_rc=$?
end_epoch="$(date +%s)"
elapsed_secs=$(( end_epoch - start_epoch ))
(( elapsed_secs < 1 )) && elapsed_secs=1

# Interrompe coletor e captura snapshot final (after)
if [[ -n "$COLLECTOR_PID" ]] && kill -0 "$COLLECTOR_PID" 2>/dev/null; then
  kill -TERM "$COLLECTOR_PID" 2>/dev/null || true
  wait "$COLLECTOR_PID" 2>/dev/null || true
fi
COLLECTOR_PID=""

PGPASSWORD="$PG_ADMIN_PASS" REDISCLI_AUTH="$REDIS_PASS" \
  bash "$COLLECTOR_SCRIPT" snapshot \
    --runtime "$RUNTIME" \
    --out-dir "$TELEMETRY_DIR" \
    --label after \
    --api-container "$API_CONTAINER" \
    --pg-container "$PG_CONTAINER" \
    --redis-container "$REDIS_CONTAINER" \
    --s3-container "$S3_CONTAINER" \
    --pg-user "$PG_ADMIN_USER" \
    --pg-db "$PG_DB" \
    --pg-sql "$PG_METRICS_SQL"

"$RUNTIME" logs "$API_CONTAINER" >"$API_LOG" 2>&1 || true

# ------------------------------------------------------------------------------
# 13. Consolidação de relatório (JSON + Markdown) e auditoria de vazamento
# ------------------------------------------------------------------------------
cp "$K6_SUMMARY_JSON" "${REPORT_DIR}/k6-summary.json" 2>/dev/null || true
cp "$MANIFEST_JSON" "${REPORT_DIR}/manifest.json" 2>/dev/null || true

REPORT_JSON="${REPORT_DIR}/report.json"
REPORT_MD="${REPORT_DIR}/report.md"

python3 "$REPORT_BUILDER" \
  --telemetry-dir "$TELEMETRY_DIR" \
  --k6-summary "${REPORT_DIR}/k6-summary.json" \
  --explain-file "$EXPLAIN_RAW" \
  --manifest-file "${REPORT_DIR}/manifest.json" \
  --profile "$PROFILE" \
  --dataset "$DATASET" \
  --seed "$SEED" \
  --duration-seconds "$elapsed_secs" \
  --media-enabled "$MEDIA_FLAG" \
  --moderation-enabled "$MODERATION_FLAG" \
  --json-out "$REPORT_JSON" \
  --md-out "$REPORT_MD"

# Auditoria fail-closed contra vazamento de segredos em logs e relatórios:
# se qualquer arquivo vazar segredo, remove artefatos publicáveis antes de encerrar (M-02)
purge_report_artifacts_on_leak() {
  rm -f "$REPORT_JSON" "$REPORT_MD" "${REPORT_DIR}/k6-summary.json" "$EXPLAIN_RAW" "$K6_CONSOLE_LOG"
}
assert_no_secret_in_file "logs da API prod" "$API_LOG" || { purge_report_artifacts_on_leak; exit "$EXIT_BLOCKED"; }
assert_no_secret_in_file "console do k6" "$K6_CONSOLE_LOG" || { purge_report_artifacts_on_leak; exit "$EXIT_BLOCKED"; }
assert_no_secret_in_file "report.json" "$REPORT_JSON" || { purge_report_artifacts_on_leak; exit "$EXIT_BLOCKED"; }
assert_no_secret_in_file "report.md" "$REPORT_MD" || { purge_report_artifacts_on_leak; exit "$EXIT_BLOCKED"; }
assert_no_secret_in_file "k6-summary.json" "${REPORT_DIR}/k6-summary.json" || { purge_report_artifacts_on_leak; exit "$EXIT_BLOCKED"; }
assert_no_secret_in_file "explain-analyze.txt" "$EXPLAIN_RAW" || { purge_report_artifacts_on_leak; exit "$EXIT_BLOCKED"; }
echo "[OK] Nenhum segredo vazado em logs da API, saída do k6 ou relatórios"

# Valida integridade da execução k6 (zero exceções JS, requisições > 0), disponibilidade do Redis e pools HikariCP
GATE_CHECK_RC=0
if grep -q 'source=stacktrace' "$K6_CONSOLE_LOG" 2>/dev/null; then
  echo "FALHA DE GUARDRAIL: exceção JavaScript detectada na execução do k6 (source=stacktrace em ${K6_CONSOLE_LOG})." >&2
  GATE_CHECK_RC=1
fi
python3 - "$REPORT_JSON" "$PROFILE" <<'PY' || GATE_CHECK_RC=$?
import json, sys
rep = json.load(open(sys.argv[1], encoding="utf-8"))
profile = sys.argv[2]
errs = []
if rep["k6"]["total_requests"] <= 0:
    errs.append("k6 registrou 0 requisições HTTP válidas")
rl = rep["application"]["rate_limit"]
if rl["min_backend_available"] < 1.0:
    errs.append(f"rewit_rate_limit_backend_available caiu abaixo de 1 ({rl['min_backend_available']})")
if rl["delta_backend_errors"] > 0:
    errs.append(f"rewit_rate_limit_backend_errors_total > 0 ({rl['delta_backend_errors']})")
for pname, pdata in rep["application"]["hikari_pools"].items():
    if pdata["delta_timeouts"] > 0 and profile != "stress":
        errs.append(f"pool {pname} registrou timeouts ({pdata['delta_timeouts']})")
if errs:
    for e in errs:
        print(f"FALHA DE GUARDRAIL: {e}", file=sys.stderr)
    sys.exit(1)
PY

echo ""
cat "$REPORT_MD"
echo ""

if (( k6_rc != 0 )); then
  echo "ERRO: k6 encerrou com código ${k6_rc} (ver ${K6_CONSOLE_LOG})." >&2
  tail -n 40 "$K6_CONSOLE_LOG" >&2 || true
  exit "$EXIT_FAIL"
fi

if (( GATE_CHECK_RC != 0 )); then
  echo "ERRO: um ou mais guardrails de observabilidade falharam." >&2
  exit "$EXIT_FAIL"
fi

echo "=== SUCESSO: Perfil '${PROFILE}' (${DATASET}) concluído com todos os guardrails aprovados ==="
echo "  Relatório Markdown : ${REPORT_MD}"
echo "  Relatório JSON     : ${REPORT_JSON}"
exit "$EXIT_OK"
