#!/usr/bin/env bash
# ==============================================================================
# REWIT - COLETOR DE OBSERVABILIDADE PARA TESTES DE CARGA (F2-DEPLOY-04.2)
# ==============================================================================
# Coleta snapshots e amostras periódicas sem interferir na porta da API (8080):
#   - Actuator Prometheus na porta de management (8081, rede privada/loopback)
#   - PostgreSQL: pg_stat_statements (snapshot/delta sem reset), pg_stat_activity,
#     pg_locks e pg_stat_database
#   - Redis TLS: INFO stats, commandstats, latency, memory e SLOWLOG
#   - Containers: CPU, RAM e I/O via `<runtime> stats --no-stream`
#
# Credenciais chegam apenas por variáveis de ambiente (PGPASSWORD, REDISCLI_AUTH),
# jamais por argumentos CLI nem gravadas em arquivos de saída.
# ==============================================================================

set -euo pipefail

usage() {
  cat <<'EOF'
Uso:
  collect-metrics.sh snapshot --runtime <docker|podman> --out-dir <dir> --label <before|after|sample-N> \
    --api-container <nome> --pg-container <nome> --redis-container <nome> --s3-container <nome> \
    --pg-user <user> --pg-db <db> --pg-sql <arquivo.sql> [--k6-container <nome>]

  collect-metrics.sh loop --interval <segundos> [mesmas opções de snapshot]
EOF
}

if (( $# < 1 )); then
  usage >&2
  exit 2
fi

MODE="$1"
shift

RUNTIME=""
OUT_DIR=""
LABEL=""
API_CONTAINER=""
PG_CONTAINER=""
REDIS_CONTAINER=""
S3_CONTAINER=""
K6_CONTAINER=""
PG_USER=""
PG_DB=""
PG_SQL=""
INTERVAL="5"

while (( $# > 0 )); do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --runtime) RUNTIME="${2:-}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:-}"; shift 2 ;;
    --label) LABEL="${2:-}"; shift 2 ;;
    --api-container) API_CONTAINER="${2:-}"; shift 2 ;;
    --pg-container) PG_CONTAINER="${2:-}"; shift 2 ;;
    --redis-container) REDIS_CONTAINER="${2:-}"; shift 2 ;;
    --s3-container) S3_CONTAINER="${2:-}"; shift 2 ;;
    --k6-container) K6_CONTAINER="${2:-}"; shift 2 ;;
    --pg-user) PG_USER="${2:-}"; shift 2 ;;
    --pg-db) PG_DB="${2:-}"; shift 2 ;;
    --pg-sql) PG_SQL="${2:-}"; shift 2 ;;
    --interval) INTERVAL="${2:-}"; shift 2 ;;
    *)
      echo "ERRO: opção desconhecida em collect-metrics.sh: $1" >&2
      exit 2
      ;;
  esac
done

if [[ "$MODE" != "snapshot" && "$MODE" != "loop" ]]; then
  echo "ERRO: modo inválido '${MODE}' (use snapshot ou loop)." >&2
  exit 2
fi

if [[ "$RUNTIME" != "docker" && "$RUNTIME" != "podman" ]]; then
  echo "ERRO: --runtime deve ser docker ou podman." >&2
  exit 2
fi

if [[ -z "$OUT_DIR" || -z "$API_CONTAINER" || -z "$PG_CONTAINER" || -z "$REDIS_CONTAINER" || -z "$PG_USER" || -z "$PG_DB" || -z "$PG_SQL" ]]; then
  echo "ERRO: parâmetros obrigatórios ausentes em collect-metrics.sh." >&2
  exit 2
fi

mkdir -p "$OUT_DIR"

collect_one() {
  local tag="$1"
  local ts_utc
  ts_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  # 1. Scrape Prometheus na porta interna de management (8081, nunca toca porta 8080)
  "$RUNTIME" exec "$API_CONTAINER" \
    curl -fsS --max-time 5 "http://127.0.0.1:8081/actuator/prometheus" \
    > "${OUT_DIR}/prometheus-${tag}.txt" 2>/dev/null || true

  # 2. Métricas PostgreSQL (transação READ ONLY + ROLLBACK, sem reset)
  "$RUNTIME" exec -i \
    -e PGPASSWORD \
    -e PGSSLMODE=verify-full \
    -e PGSSLROOTCERT=/certs/ca.crt \
    "$PG_CONTAINER" \
    psql -X -q -v ON_ERROR_STOP=1 \
      -h rewit-pg -p 5432 -U "$PG_USER" -d "$PG_DB" \
    < "$PG_SQL" > "${OUT_DIR}/pg-${tag}.json" 2>/dev/null || true

  # 3. Métricas Redis TLS (sem expor senha em argv — via REDISCLI_AUTH)
  {
    printf '# captured_at=%s\n' "$ts_utc"
    "$RUNTIME" exec -e REDISCLI_AUTH "$REDIS_CONTAINER" \
      redis-cli --tls --cacert /certs/ca.crt -h rewit-redis -p 6380 \
      INFO stats commandstats latency memory 2>/dev/null || true
    printf '\n# SLOWLOG\n'
    "$RUNTIME" exec -e REDISCLI_AUTH "$REDIS_CONTAINER" \
      redis-cli --tls --cacert /certs/ca.crt -h rewit-redis -p 6380 \
      SLOWLOG GET 10 2>/dev/null || true
  } > "${OUT_DIR}/redis-${tag}.txt"

  # 4. Recursos de containers (CPU, memória, I/O)
  local targets=("$API_CONTAINER" "$PG_CONTAINER" "$REDIS_CONTAINER")
  if [[ -n "$S3_CONTAINER" ]]; then
    targets+=("$S3_CONTAINER")
  fi
  if [[ -n "$K6_CONTAINER" ]]; then
    targets+=("$K6_CONTAINER")
  fi
  local running=()
  local c
  for c in "${targets[@]}"; do
    if "$RUNTIME" container inspect -f '{{.State.Running}}' "$c" 2>/dev/null | grep -qx 'true'; then
      running+=("$c")
    fi
  done
  if (( ${#running[@]} > 0 )); then
    "$RUNTIME" stats --no-stream --format json "${running[@]}" \
      > "${OUT_DIR}/containers-${tag}.json" 2>/dev/null || true
  fi
}

if [[ "$MODE" == "snapshot" ]]; then
  if [[ -z "$LABEL" ]]; then
    echo "ERRO: --label é obrigatório no modo snapshot." >&2
    exit 2
  fi
  collect_one "$LABEL"
  exit 0
fi

# Modo loop: amostra periodicamente até receber SIGTERM/SIGINT
STOP_LOOP=0
on_stop() {
  STOP_LOOP=1
}
trap on_stop INT TERM

sample_idx=0
while (( STOP_LOOP == 0 )); do
  sample_idx=$((sample_idx + 1))
  collect_one "sample-$(printf '%04d' "$sample_idx")"
  local_waited=0
  while (( STOP_LOOP == 0 && local_waited < INTERVAL )); do
    sleep 1
    local_waited=$((local_waited + 1))
  done
done
exit 0
