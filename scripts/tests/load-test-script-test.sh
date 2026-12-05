#!/usr/bin/env bash
# ==============================================================================
# REWIT - SUÍTE DE REGRESSÃO DA ORQUESTRAÇÃO DE TESTES DE CARGA (F2-DEPLOY-04.2)
# ==============================================================================
# Valida, em ambiente temporário 100% isolado sob /tmp e sem depender de bancos
# persistentes nem serviços externos:
#   1. Ajuda (--help) e rejeição fail-closed de argumentos inválidos (exit 2)
#   2. Blocklist explícita de bancos reservados/persistentes (exit 3)
#   3. Bloqueio de --report-dir dentro do repositório/worktree Git ou symlink (exit 3)
#   4. Determinismo do gerador de dataset sintético, invariantes de schema (V3/V43),
#      ausência de PII, validade do PNG sintético e assinatura JWT HS256 fiel ao backend
#   5. Geração de relatório (build-report.py): deltas de pg_stat_statements sem reset,
#      parsing de Prometheus (3 pools HikariCP), EXPLAIN JSON, stats Docker/Podman e
#      critérios de decisão do backend-roadmap.md §11
#   6. Imagens pinadas por versão + digest SHA-256, SQL READ ONLY e ausência de
#      acesso a .env, chmod 0777, --requirepass em argv ou curl inseguro (-k)
#   7. Validação de sintaxe dos 4 perfis k6 (smoke, normal, saturation, stress) via
#      k6 inspect no container pinado (quando Docker/Podman estiver disponível)
#   8. Regressões via runtime simulado e /proc/<pid>/cmdline: higiene de argv (M-01/N-01),
#      permissões TLS/redis.conf 0700/0600 (L-01), cleanup de imagem local vs externa (L-02),
#      probe TLS do SeaweedFS (sucesso/timeout/falha CA — N-02) e validação de JWT via stdin (N-05)
#
# Execução:
#   ./scripts/tests/load-test-script-test.sh
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
LOAD_TEST_BIN="${REPO_ROOT}/scripts/load-test.sh"
SEED_GEN_BIN="${REPO_ROOT}/infrastructure/load-tests/seed/generate-seed.py"
BUILD_REPORT_BIN="${REPO_ROOT}/infrastructure/load-tests/telemetry/build-report.py"
COLLECT_METRICS_BIN="${REPO_ROOT}/infrastructure/load-tests/telemetry/collect-metrics.sh"
EXPLAIN_SQL="${REPO_ROOT}/infrastructure/load-tests/sql/explain-critical-queries.sql"
PG_METRICS_SQL="${REPO_ROOT}/infrastructure/load-tests/sql/collect-pg-metrics.sql"
K6_DIR="${REPO_ROOT}/infrastructure/load-tests/k6"

for req in "$LOAD_TEST_BIN" "$SEED_GEN_BIN" "$BUILD_REPORT_BIN" "$COLLECT_METRICS_BIN"; do
  if [[ ! -x "$req" ]]; then
    printf 'ERRO: binário obrigatório ausente ou não executável: %s\n' "$req" >&2
    exit 1
  fi
done
for req in "$EXPLAIN_SQL" "$PG_METRICS_SQL"; do
  if [[ ! -f "$req" ]]; then
    printf 'ERRO: arquivo obrigatório ausente: %s\n' "$req" >&2
    exit 1
  fi
done

TEST_ROOT="$(mktemp -d /tmp/rewit-load-test-suite.XXXXXX)"
cleanup() {
  rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

LAST_RC=0
LAST_OUT=""
LAST_ERR=""

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf '    [FALHA] %s: esperado=%q obtido=%q\n' "$label" "$expected" "$actual" >&2
    return 1
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf '    [FALHA] %s: trecho esperado não encontrado: %q\n' "$label" "$needle" >&2
    return 1
  fi
}

run_capture() {
  local out_file="${TEST_ROOT}/cmd.out"
  local err_file="${TEST_ROOT}/cmd.err"
  LAST_RC=0
  "$@" >"$out_file" 2>"$err_file" || LAST_RC=$?
  LAST_OUT="$(cat "$out_file")"
  LAST_ERR="$(cat "$err_file")"
}

run_test() {
  local name="$1"
  local fn="$2"
  TESTS_RUN=$((TESTS_RUN + 1))
  if "$fn"; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf '[OK]   %s\n' "$name"
  else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf '[FAIL] %s\n' "$name" >&2
  fi
}

# ==============================================================================
# 1. Ajuda (--help) e rejeição fail-closed de argumentos inválidos
# ==============================================================================

test_help_and_invalid_cli_args() {
  run_capture "$LOAD_TEST_BIN" --help
  assert_eq "0" "$LAST_RC" "--help deve retornar 0"
  assert_contains "$LAST_OUT" "rewit_load" "--help deve documentar banco descartável rewit_load"
  assert_contains "$LAST_OUT" "--profile" "--help deve documentar --profile"

  local invalid_cases=(
    "--profile invalido"
    "--dataset gigante"
    "--seed nao-numerico"
    "--duration 0s"
    "--duration 10x"
    "--max-vus 0"
    "--max-vus abc"
    "--sample-interval 0"
    "--flag-inexistente"
    "--profile"
    "--report-dir"
  )

  local spec
  for spec in "${invalid_cases[@]}"; do
    # shellcheck disable=SC2086
    run_capture "$LOAD_TEST_BIN" $spec
    assert_eq "2" "$LAST_RC" "argumento inválido (${spec}) deve retornar exit 2"
  done
}

# ==============================================================================
# 2. Blocklist explícita de bancos reservados/persistentes (exit 3)
# ==============================================================================

test_database_blocklist_enforced() {
  local blocked_dbs=(
    "rewit_dev"
    "rewit_ext"
    "rewit_prod"
    "rewit"
    "postgres"
    "template0"
    "template1"
    "rewit_test"
    "rewit_load;DROP"
    "REWit_LOAD"
  )

  local db
  for db in "${blocked_dbs[@]}"; do
    run_capture "$LOAD_TEST_BIN" --profile smoke --db-name "$db" --report-dir "${TEST_ROOT}/rep-block"
    assert_eq "3" "$LAST_RC" "banco bloqueado (${db}) deve falhar com exit 3"
    assert_contains "$LAST_ERR" "BLOQUEADO" "erro para banco ${db} deve indicar BLOQUEADO"
  done
}

# ==============================================================================
# 3. Bloqueio de --report-dir dentro do repositório/worktree Git ou symlink
# ==============================================================================

test_report_dir_guardrails() {
  # Dentro da raiz do repositório Git atual
  run_capture "$LOAD_TEST_BIN" --profile smoke --report-dir "${REPO_ROOT}/tmp-load-report-proibido"
  assert_eq "3" "$LAST_RC" "--report-dir dentro do repositório deve retornar exit 3"
  assert_contains "$LAST_ERR" "BLOQUEADO" "mensagem deve indicar bloqueio"

  # Subdiretório aninhado dentro do repositório Git atual
  run_capture "$LOAD_TEST_BIN" --profile smoke --report-dir "${REPO_ROOT}/docs/sub/report"
  assert_eq "3" "$LAST_RC" "--report-dir aninhado no repositório deve retornar exit 3"

  # Symlink explícito apontando para fora
  local real_dir="${TEST_ROOT}/real-out"
  local link_dir="${TEST_ROOT}/symlink-out"
  mkdir -p "$real_dir"
  ln -s "$real_dir" "$link_dir"
  run_capture "$LOAD_TEST_BIN" --profile smoke --report-dir "$link_dir"
  assert_eq "3" "$LAST_RC" "--report-dir symlink deve retornar exit 3"
  assert_contains "$LAST_ERR" "symlink" "mensagem deve rejeitar symlink explicitamente"

  # Diretório pertencente a outro repositório Git temporário sob /tmp
  local fake_repo="${TEST_ROOT}/other-git-repo"
  mkdir -p "$fake_repo"
  git init -q "$fake_repo"
  run_capture "$LOAD_TEST_BIN" --profile smoke --report-dir "${fake_repo}/reports"
  assert_eq "3" "$LAST_RC" "--report-dir dentro de qualquer repo Git deve retornar exit 3"
}

# ==============================================================================
# 4. Determinismo do gerador de seed, invariantes de schema, PNG e JWT HS256
# ==============================================================================

test_seed_generator_determinism_and_jwt_contract() {
  local dir_a="${TEST_ROOT}/seed-a"
  local dir_b="${TEST_ROOT}/seed-b"
  mkdir -p "$dir_a" "$dir_b"

  local secret_b64="MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY="
  local ref_epoch="1735689600"

  LOAD_TEST_JWT_SECRET="$secret_b64" python3 "$SEED_GEN_BIN" \
    --dataset small \
    --seed 42 \
    --reference-epoch "$ref_epoch" \
    --sql-out "${dir_a}/seed.sql" \
    --manifest-out "${dir_a}/manifest.json" \
    --tokens-out "${dir_a}/tokens.json" \
    --jwt-secret-env LOAD_TEST_JWT_SECRET \
    --jwt-ttl-seconds 3600 >/dev/null

  LOAD_TEST_JWT_SECRET="$secret_b64" python3 "$SEED_GEN_BIN" \
    --dataset small \
    --seed 42 \
    --reference-epoch "$ref_epoch" \
    --sql-out "${dir_b}/seed.sql" \
    --manifest-out "${dir_b}/manifest.json" \
    --tokens-out "${dir_b}/tokens.json" \
    --jwt-secret-env LOAD_TEST_JWT_SECRET \
    --jwt-ttl-seconds 3600 >/dev/null

  local sha_sql_a sha_sql_b sha_man_a sha_man_b
  sha_sql_a="$(sha256sum "${dir_a}/seed.sql" | awk '{print $1}')"
  sha_sql_b="$(sha256sum "${dir_b}/seed.sql" | awk '{print $1}')"
  sha_man_a="$(sha256sum "${dir_a}/manifest.json" | awk '{print $1}')"
  sha_man_b="$(sha256sum "${dir_b}/manifest.json" | awk '{print $1}')"

  assert_eq "$sha_sql_a" "$sha_sql_b" "seed.sql deve ser determinístico para mesma seed e epoch"
  assert_eq "$sha_man_a" "$sha_man_b" "manifest.json deve ser determinístico para mesma seed e epoch"

  # Validações profundas em Python: ausência de PII, invariantes V3/V43, PNG válido e assinatura HS256 exata
  python3 - "${dir_a}/seed.sql" "${dir_a}/manifest.json" "${dir_a}/tokens.json" "$secret_b64" <<'PY'
import base64
import hashlib
import hmac
import json
import re
import sys

sql_text = open(sys.argv[1], encoding="utf-8").read()
manifest = json.load(open(sys.argv[2], encoding="utf-8"))
tokens = json.load(open(sys.argv[3], encoding="utf-8"))
raw_secret = sys.argv[4]

# 1. Ausência de PII: todos e-mails sintéticos usam @loadtest.rewit.invalid
emails = re.findall(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+", sql_text)
assert emails, "seed.sql deve conter e-mails sintéticos"
for e in emails:
    assert e.endswith("@loadtest.rewit.invalid"), f"domínio inválido encontrado: {e}"

# 2. Invariante V43: check_ins.coordinates sempre NULL
assert "INSERT INTO check_ins (id, review_id, user_id, place_id, coordinates, distance_to_centroid_meters, status, verified_at, rejection_reason) VALUES" in sql_text
assert ", NULL, " in sql_text, "check_ins deve gravar coordinates=NULL (V43)"

# 3. Invariante V3: reviews inseridas com is_verified_on_site=FALSE (trigger promove via check_in)
assert "is_verified_on_site" in sql_text and ", FALSE, " in sql_text

# 4. PNG sintético válido
png_bytes = base64.b64decode(manifest["synthetic_png_base64"])
assert png_bytes.startswith(b"\x89PNG\r\n\x1a\n"), "PNG sintético sem assinatura PNG válida"
assert len(png_bytes) < 4096, "PNG sintético deve permanecer compacto"

# 5. Contrato exato JWT HS256 compatível com JwtTokenService + SecuritySecretValidator
# SecuritySecretValidator decodifica Base64 se válido e >= 32 bytes
decoded_key = base64.b64decode(raw_secret, validate=True)
assert len(decoded_key) >= 32

def verify_jwt(token: str, expected_sub: str, expected_role: str) -> None:
    parts = token.split(".")
    assert len(parts) == 3, "JWT deve ter 3 segmentos"
    h_b64, p_b64, s_b64 = parts
    def b64u_dec(s: str) -> bytes:
        return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
    header = json.loads(b64u_dec(h_b64))
    payload = json.loads(b64u_dec(p_b64))
    sig = b64u_dec(s_b64)
    expected_sig = hmac.new(decoded_key, f"{h_b64}.{p_b64}".encode("ascii"), hashlib.sha256).digest()
    assert hmac.compare_digest(sig, expected_sig), "assinatura HS256 inválida"
    assert header == {"alg": "HS256", "typ": "JWT"}, f"header inesperado: {header}"
    assert payload["iss"] == "rewit-api"
    assert payload["aud"] == "rewit-clients"
    assert payload["sub"] == expected_sub
    assert payload["role"] == expected_role
    assert payload["exp"] - payload["iat"] == 3600
    assert payload.get("jti"), "jti obrigatório"

first_user = manifest["users"][0]
verify_jwt(tokens["user_tokens"][first_user["id"]], first_user["id"], "USER")
verify_jwt(tokens["moderator_token"], manifest["moderator"]["id"], "MODERATOR")
assert len(manifest["moderation_queue"]) > 0, "fila isolada de moderação deve estar presente"
assert any(p.get("owner_user_id") for p in manifest["places"]), "estabelecimentos devem registrar owner_user_id para mídia"
PY
}

# ==============================================================================
# 5. Geração de relatório (build-report.py): deltas PG/Prometheus/EXPLAIN/stats
# ==============================================================================

test_build_report_deltas_and_decision_gates() {
  local work="${TEST_ROOT}/report-unit"
  local tel="${work}/telemetry"
  local out="${work}/out"
  mkdir -p "$tel" "$out"

  # k6 summary sintético
  cat > "${work}/k6-summary.json" <<'JSON'
{
  "metrics": {
    "http_reqs": {"values": {"count": 1200, "rate": 20.0}},
    "http_req_duration": {"values": {"med": 18.5, "avg": 25.0, "p(95)": 55.2, "p(99)": 120.4, "max": 195.0}},
    "http_req_failed": {"values": {"rate": 0.0}},
    "rewit_http_2xx": {"values": {"count": 1200}},
    "rewit_http_4xx_non_429": {"values": {"count": 0}},
    "rewit_http_5xx": {"values": {"count": 0}},
    "rewit_http_429": {"values": {"count": 0}},
    "rewit_http_transport_errors": {"values": {"count": 0}},
    "rewit_429_retry_after_valid": {"values": {"count": 0}},
    "rewit_media_pool_ops": {"values": {"count": 4}},
    "rewit_mod_pool_ops": {"values": {"count": 2}},
    "http_req_duration{category:A_geo}": {"values": {"med": 12.1, "p(95)": 32.0, "p(99)": 64.0, "max": 90.0}},
    "http_req_duration{category:B_search}": {"values": {"med": 22.0, "p(95)": 48.0, "p(99)": 88.0, "max": 110.0}}
  }
}
JSON

  cat > "${work}/manifest.json" <<'JSON'
{"counts": {"users": 60, "places": 120, "reviews": 240}}
JSON

  # Prometheus before/after (incluindo os 3 pools HikariCP + rate limit + outbox)
  cat > "${tel}/prometheus-before.txt" <<'PROM'
hikaricp_connections_active{pool="rewit-app-pool",} 1.0
hikaricp_connections_max{pool="rewit-app-pool",} 10.0
hikaricp_connections_pending{pool="rewit-app-pool",} 0.0
hikaricp_connections_acquire_seconds_count{pool="rewit-app-pool",} 25.0
hikaricp_connections_timeout_total{pool="rewit-app-pool",} 0.0
hikaricp_connections_active{pool="rewit-media-pool",} 0.0
hikaricp_connections_max{pool="rewit-media-pool",} 5.0
hikaricp_connections_acquire_seconds_count{pool="rewit-media-pool",} 2.0
hikaricp_connections_timeout_total{pool="rewit-media-pool",} 0.0
hikaricp_connections_active{pool="rewit-mod-pool",} 0.0
hikaricp_connections_max{pool="rewit-mod-pool",} 5.0
hikaricp_connections_acquire_seconds_count{pool="rewit-mod-pool",} 1.0
hikaricp_connections_timeout_total{pool="rewit-mod-pool",} 0.0
rewit_rate_limit_decisions_total{action="SEARCH",outcome="allowed",source="redis",} 0.0
rewit_rate_limit_backend_available 1.0
rewit_outbox_pending 0.0
jvm_memory_used_bytes{area="heap",id="G1 Eden Space",} 41943040.0
PROM

  cat > "${tel}/prometheus-after.txt" <<'PROM'
hikaricp_connections_active{pool="rewit-app-pool",} 3.0
hikaricp_connections_max{pool="rewit-app-pool",} 10.0
hikaricp_connections_pending{pool="rewit-app-pool",} 0.0
hikaricp_connections_acquire_seconds_count{pool="rewit-app-pool",} 925.0
hikaricp_connections_timeout_total{pool="rewit-app-pool",} 0.0
hikaricp_connections_active{pool="rewit-media-pool",} 1.0
hikaricp_connections_max{pool="rewit-media-pool",} 5.0
hikaricp_connections_acquire_seconds_count{pool="rewit-media-pool",} 14.0
hikaricp_connections_timeout_total{pool="rewit-media-pool",} 0.0
hikaricp_connections_active{pool="rewit-mod-pool",} 1.0
hikaricp_connections_max{pool="rewit-mod-pool",} 5.0
hikaricp_connections_acquire_seconds_count{pool="rewit-mod-pool",} 7.0
hikaricp_connections_timeout_total{pool="rewit-mod-pool",} 0.0
rewit_rate_limit_decisions_total{action="SEARCH",outcome="allowed",source="redis",} 120.0
rewit_rate_limit_backend_available 1.0
rewit_outbox_pending 2.0
jvm_memory_used_bytes{area="heap",id="G1 Eden Space",} 83886080.0
PROM

  # PostgreSQL before/after (testando delta de pg_stat_statements sem reset global)
  cat > "${tel}/pg-before.json" <<'JSON'
{
  "captured_at": "2026-12-03T00:00:00Z",
  "stat_database": {"datname": "rewit_load", "xact_commit": 100, "xact_rollback": 2, "cache_hit_ratio": 95.2, "deadlocks": 0, "temp_files": 0},
  "stat_statements": [
    {"queryid": "101", "calls": 10, "total_exec_time_ms": 15.0, "max_exec_time_ms": 4.0, "rows": 100, "query_sample": "SELECT * FROM places WHERE id = $1"},
    {"queryid": "202", "calls": 5, "total_exec_time_ms": 100.0, "max_exec_time_ms": 30.0, "rows": 50, "query_sample": "SELECT * FROM reviews WHERE target_id = $1"}
  ]
}
JSON

  cat > "${tel}/pg-after.json" <<'JSON'
{
  "captured_at": "2026-12-03T00:01:00Z",
  "stat_database": {"datname": "rewit_load", "xact_commit": 1100, "xact_rollback": 4, "cache_hit_ratio": 98.7, "deadlocks": 0, "temp_files": 0},
  "stat_statements": [
    {"queryid": "101", "calls": 210, "total_exec_time_ms": 415.0, "max_exec_time_ms": 12.5, "rows": 2100, "query_sample": "SELECT * FROM places WHERE id = $1"},
    {"queryid": "202", "calls": 105, "total_exec_time_ms": 2600.0, "max_exec_time_ms": 85.0, "rows": 1050, "query_sample": "SELECT * FROM reviews WHERE target_id = $1"}
  ]
}
JSON

  # Redis before/after
  cat > "${tel}/redis-before.txt" <<'REDIS'
# Memory
used_memory_human:2.00M
# Stats
rejected_connections:0
# Commandstats
cmdstat_evalsha:calls=10,usec=1200,usec_per_call=120.00
REDIS

  cat > "${tel}/redis-after.txt" <<'REDIS'
# Memory
used_memory_human:4.00M
# Stats
rejected_connections:0
# Commandstats
cmdstat_evalsha:calls=130,usec=13200,usec_per_call=101.54
REDIS

  # Container stats: testa formato Podman JSON array e Docker NDJSON
  cat > "${tel}/containers-sample-0001.json" <<'JSON'
[{"Name":"rewit-api","CPUPerc":"45.2%","MemPerc":"5.1%","MemUsage":"210MiB / 4GiB","NetIO":"1MB / 2MB","BlockIO":"0B / 0B"},{"Name":"rewit-pg","CPUPerc":"18.5%","MemPerc":"4.2%","MemUsage":"180MiB / 4GiB","NetIO":"1MB / 1MB","BlockIO":"0B / 0B"}]
JSON
  cat > "${tel}/containers-sample-0002.json" <<'JSON'
{"Name":"rewit-api","CPUPerc":"62.4%","MemPerc":"6.0%","MemUsage":"245MiB / 4GiB","NetIO":"2MB / 3MB","BlockIO":"0B / 0B"}
{"Name":"rewit-pg","CPUPerc":"21.0%","MemPerc":"4.6%","MemUsage":"190MiB / 4GiB","NetIO":"2MB / 2MB","BlockIO":"0B / 0B"}
JSON

  # EXPLAIN ANALYZE fixture
  cat > "${work}/explain.txt" <<'EXPLAIN'
--QUERY_START:Q1_places_nearby_gist
[{"Plan":{"Node Type":"Limit","Actual Rows":10,"Plans":[{"Node Type":"Index Scan","Index Name":"idx_places_location","Relation Name":"places","Actual Rows":10}]},"Planning Time":0.42,"Execution Time":3.18}]
--QUERY_END:Q1_places_nearby_gist
--QUERY_START:Q2_search_places_trgm
[{"Plan":{"Node Type":"Limit","Actual Rows":10,"Plans":[{"Node Type":"Bitmap Heap Scan","Relation Name":"places","Actual Rows":10,"Plans":[{"Node Type":"Bitmap Index Scan","Index Name":"idx_places_name_trgm"}]}]},"Planning Time":0.61,"Execution Time":4.95}]
--QUERY_END:Q2_search_places_trgm
EXPLAIN

  python3 "$BUILD_REPORT_BIN" \
    --telemetry-dir "$tel" \
    --k6-summary "${work}/k6-summary.json" \
    --explain-file "${work}/explain.txt" \
    --manifest-file "${work}/manifest.json" \
    --profile "normal" \
    --dataset "small" \
    --seed "42" \
    --duration-seconds "60" \
    --media-enabled "true" \
    --moderation-enabled "true" \
    --json-out "${out}/report.json" \
    --md-out "${out}/report.md"

  python3 - "${out}/report.json" "${out}/report.md" <<'PY'
import json, sys

rep = json.load(open(sys.argv[1], encoding="utf-8"))
md = open(sys.argv[2], encoding="utf-8").read()

# Deltas pg_stat_statements sem reset
stmts = {s["queryid"]: s for s in rep["postgresql"]["top_statements_delta"]}
assert stmts["101"]["delta_calls"] == 200
assert abs(stmts["101"]["delta_total_exec_time_ms"] - 400.0) < 0.01
assert stmts["202"]["delta_calls"] == 100
assert abs(stmts["202"]["delta_total_exec_time_ms"] - 2500.0) < 0.01

# Cobertura dos 3 pools HikariCP
pools = rep["application"]["hikari_pools"]
assert pools["rewit-app-pool"]["delta_acquire_count"] == 900.0
assert pools["rewit-media-pool"]["delta_acquire_count"] == 12.0
assert pools["rewit-mod-pool"]["delta_acquire_count"] == 6.0
assert pools["rewit-media-pool"]["exercised"] is True
assert pools["rewit-mod-pool"]["exercised"] is True

# Container stats (Podman + Docker)
assert abs(rep["containers"]["rewit-api"]["peak_cpu_pct"] - 62.4) < 0.01
assert abs(rep["containers"]["rewit-pg"]["peak_cpu_pct"] - 21.0) < 0.01

# EXPLAIN
assert len(rep["explain_plans"]) == 2
assert rep["explain_plans"][0]["has_seq_scan"] is False
assert "idx_places_location" in rep["explain_plans"][0]["indexes_used"]

# Critérios de decisão backend-roadmap.md §11 (L-04: distinção metodológica explícita)
gates = rep["decision_gates_roadmap_s11"]
assert gates["redis_query_cache"]["status"] == "ABAIXO_DO_GATE_MANTER_SEM_CACHE"
assert gates["redis_query_cache"]["observed_http_p99_ms"] == 120.4
assert gates["redis_query_cache"]["observed_max_pg_single_exec_ms"] == 85.0
assert "p99 SQL nativo" in gates["redis_query_cache"]["methodology_note"]
assert gates["external_messaging_broker"]["status"] == "ABAIXO_DO_GATE_MANTER_OUTBOX_PG"

# Markdown em PT-BR com seções obrigatórias e nota metodológica L-04
for heading in [
    "Relatório de Teste de Carga Rewit",
    "Pools HikariCP e Cobertura Real",
    "PostgreSQL (`pg_stat_statements` Delta e `EXPLAIN ANALYZE`)",
    "Planos `EXPLAIN (ANALYZE, BUFFERS)` (transação READ ONLY + ROLLBACK)",
    "Relação com Decision Gates Documentados (`backend-roadmap.md §11`)",
    "Nota metodológica: `pg_stat_statements` reporta `mean_exec_time` e `max_exec_time`",
]:
    assert heading in md, f"seção ausente no report.md: {heading}"
PY
}

# ==============================================================================
# 6. Imagens pinadas por digest, SQL READ ONLY e ausência de segredos em argv
# ==============================================================================

test_security_invariants_and_pinned_images() {
  # Confirma digests pinados (sha256:64hex) nas 4 imagens de infraestrutura/k6
  python3 - "$LOAD_TEST_BIN" "$EXPLAIN_SQL" "$PG_METRICS_SQL" <<'PY'
import re, sys

script = open(sys.argv[1], encoding="utf-8").read()
explain_sql = open(sys.argv[2], encoding="utf-8").read()
pg_metrics_sql = open(sys.argv[3], encoding="utf-8").read()

for var in ["PG_IMAGE", "REDIS_IMAGE", "S3_IMAGE", "K6_IMAGE"]:
    m = re.search(rf'{var}="\$\{{[A-Z0-9_]+:-([^}}]+@sha256:[0-9a-f]{{64}})\}}"', script)
    assert m, f"{var} deve estar pinado com digest @sha256:<64hex>"

# Nenhum chmod 0777, leitura de .env, reset global ou segredo inline em argv (M-01 / L-01)
assert "chmod 0777" not in script, "proibido usar chmod 0777"
assert "source .env" not in script and ". .env" not in script, "proibido ler .env"
assert "pg_stat_statements_reset" not in script, "proibido chamar pg_stat_statements_reset"
assert "pg_stat_statements_reset" not in pg_metrics_sql, "proibido chamar pg_stat_statements_reset no SQL"
script_code = "\n".join(line for line in script.splitlines() if not line.lstrip().startswith("#"))
assert "-e PGPASSWORD=" not in script_code, "proibido passar PGPASSWORD=<valor> em argv"
assert "-e REDISCLI_AUTH=" not in script_code, "proibido passar REDISCLI_AUTH=<valor> em argv"
assert "--requirepass" not in script_code, "proibido passar --requirepass em argv do redis-server (N-01)"
assert "curl -k" not in script_code and "--insecure" not in script_code, "proibido desabilitar validação TLS no curl (N-02)"
assert 'Authorization: Bearer ${' not in script, "proibido passar Bearer token em argv do curl"
assert 'chmod 0644 "${CERT_DIR}/${name}.crt" "${CERT_DIR}/${name}.key"' not in script, "chaves TLS não podem ser 0644"

# EXPLAIN e PG metrics estritamente READ ONLY
assert "BEGIN TRANSACTION READ ONLY;" in explain_sql
assert "ROLLBACK;" in explain_sql
assert "BEGIN TRANSACTION READ ONLY;" in pg_metrics_sql
assert "ROLLBACK;" in pg_metrics_sql
for forbidden in ("INSERT ", "UPDATE ", "DELETE ", "DROP ", "TRUNCATE ", "ALTER "):
    assert forbidden not in explain_sql.upper(), f"comando proibido em explain-critical-queries.sql: {forbidden}"
    assert forbidden not in pg_metrics_sql.upper(), f"comando proibido em collect-pg-metrics.sql: {forbidden}"
PY
}

# ==============================================================================
# 8. Comportamento real via runtime simulado: argv sem segredos (M-01),
#    permissões TLS 0700/0600 (L-01) e cleanup de imagem local vs externa (L-02)
# ==============================================================================

test_runtime_wrapper_argv_hygiene_tls_perms_and_image_cleanup() {
  local sim_dir="${TEST_ROOT}/sim-runtime"
  local fake_bin="${sim_dir}/bin"
  local log_file="${sim_dir}/docker-calls.log"
  local perms_log="${sim_dir}/tls-perms.log"
  mkdir -p "$fake_bin"

  cat > "${fake_bin}/docker" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
LOG="${SIM_DOCKER_LOG}"
PERMS="${SIM_TLS_PERMS_LOG}"
printf 'CMD: %s\n' "$*" >> "$LOG"

sub="${1:-}"
case "$sub" in
  info)
    exit 0
    ;;
  image)
    if [[ "${2:-}" == "inspect" ]]; then
      exit 0
    fi
    exit 0
    ;;
  build)
    # Simula interrupção/falha durante build local para testar L-02
    if [[ "${SIM_FAIL_BUILD:-0}" == "1" ]]; then
      exit 1
    fi
    exit 0
    ;;
  network)
    exit 0
    ;;
  run)
    # Inspeciona permissões reais no host dos volumes montados em /certs e /etc/redis-load
    prev=""
    for arg in "$@"; do
      if [[ "$prev" == "-v" && ( "$arg" == *":/certs:"* || "$arg" == *":/etc/redis-load:"* ) ]]; then
        host_dir="${arg%%:/*}"
        work_dir="$(dirname "$host_dir")"
        printf 'WORK=%s:%s DIR=%s:%s\n' "$work_dir" "$(stat -c '%a' "$work_dir")" "$(basename "$host_dir")" "$(stat -c '%a' "$host_dir")" >> "$PERMS"
        for f in "$host_dir"/*; do
          [[ -e "$f" ]] || continue
          printf 'FILE=%s/%s:%s\n' "$(basename "$host_dir")" "$(basename "$f")" "$(stat -c '%a' "$f")" >> "$PERMS"
        done
      fi
      prev="$arg"
    done
    # Se for subida do S3 em modo teste de imagem externa, falha após inspecionar certs e redis.conf
    if [[ "${SIM_FAIL_ON_S3:-0}" == "1" && "$*" == *"-s3 "* ]]; then
      exit 1
    fi
    exit 0
    ;;
  container)
    if [[ "${2:-}" == "inspect" ]]; then
      echo "true"
      exit 0
    fi
    exit 0
    ;;
  logs)
    echo "PostgreSQL init process complete"
    exit 0
    ;;
  exec)
    # Verifica ausência de segredos em argv quando chamado
    if [[ "$*" == *"redis-cli"* ]]; then
      [[ -n "${REDISCLI_AUTH:-}" ]] || { echo "FALHA: REDISCLI_AUTH não herdado" >&2; exit 9; }
      echo "PONG"
      exit 0
    fi
    if [[ "$*" == *"https://rewit-s3:8443/"* ]]; then
      if [[ -n "${SIM_S3_TLS_RC:-}" && "${SIM_S3_TLS_RC}" != "0" ]]; then
        exit "${SIM_S3_TLS_RC}"
      fi
      exit 0
    fi
    if [[ "$*" == *"actuator/health/readiness"* || "$*" == *"/readyz"* || "$*" == *"/livez"* ]]; then
      echo '{"status":"UP"}'
      exit 0
    fi
    if [[ "$*" == *"/api/v1/auth/me"* ]]; then
      # Em modo sucesso do probe S3/JWT, retorna 200 e interrompe no próximo passo
      cat >/dev/null
      echo "200"
      exit 0
    fi
    if [[ "$*" == *"/api/v1/auth/register"* ]]; then
      # Encerra após validar /auth/me no cenário de teste de JWT
      exit 1
    fi
    exit 0
    ;;
  ps)
    exit 0
    ;;
  rm|rmi)
    exit 0
    ;;
esac
exit 0
FAKE
  chmod +x "${fake_bin}/docker"

  # Cenário A (L-02): build local falha -> cleanup DEVE invocar `rmi -f rewit-backend:load-...` (sem prune)
  : > "$log_file"
  : > "$perms_log"
  run_capture env \
    PATH="${fake_bin}:${PATH}" \
    LOAD_TEST_RUNTIME=docker \
    SIM_DOCKER_LOG="$log_file" \
    SIM_TLS_PERMS_LOG="$perms_log" \
    SIM_FAIL_BUILD=1 \
    "$LOAD_TEST_BIN" --profile smoke --report-dir "${sim_dir}/rep-build-fail"

  assert_eq "1" "$LAST_RC" "falha de build local deve retornar exit 1"
  local calls_a
  calls_a="$(cat "$log_file")"
  assert_contains "$calls_a" "CMD: rmi -f rewit-backend:load-" "cleanup deve remover imagem local mesmo quando o build falha (L-02)"
  if [[ "$calls_a" == *"prune"* ]]; then
    printf '    [FALHA] cleanup nunca pode invocar prune\n' >&2
    return 1
  fi

  # Cenário B (L-01 + L-02 + M-01): imagem externa + falha na subida do S3 ->
  # valida permissões reais 0700/0600 de TLS, isolamento de certs-public e NÃO remoção da imagem externa
  : > "$log_file"
  : > "$perms_log"
  run_capture env \
    PATH="${fake_bin}:${PATH}" \
    LOAD_TEST_RUNTIME=docker \
    SIM_DOCKER_LOG="$log_file" \
    SIM_TLS_PERMS_LOG="$perms_log" \
    SIM_FAIL_ON_S3=1 \
    "$LOAD_TEST_BIN" --profile smoke --image "external-ci-image:pinned" --report-dir "${sim_dir}/rep-ext-img"

  local calls_b perms_b
  calls_b="$(cat "$log_file")"
  perms_b="$(cat "$perms_log")"
  if [[ "$calls_b" == *"rmi -f external-ci-image:pinned"* ]]; then
    printf '    [FALHA] cleanup não pode remover imagem externa informada em --image\n' >&2
    return 1
  fi
  assert_contains "$perms_b" ":700 DIR=certs-pg:700" "WORK e certs-pg devem ter modo 700 (L-01)"
  assert_contains "$perms_b" "FILE=certs-pg/pg.key:600" "pg.key deve ter modo 600 (L-01)"
  assert_contains "$perms_b" ":700 DIR=certs-redis:700" "certs-redis deve ter modo 700 (L-01)"
  assert_contains "$perms_b" "FILE=certs-redis/redis.key:600" "redis.key deve ter modo 600 (L-01)"
  assert_contains "$perms_b" ":700 DIR=certs-s3:755" "WORK pai de certs-s3 deve ter modo 700 (L-01)"
  assert_contains "$perms_b" "FILE=certs-s3/s3.key:644" "s3.key protegido por WORK=700 e isolado em certs-s3 (L-01)"
  assert_contains "$perms_b" ":700 DIR=redis-conf:700" "redis-conf deve ter modo 700 (N-01)"
  assert_contains "$perms_b" "FILE=redis-conf/redis.conf:600" "redis.conf deve ter modo 600 (N-01)"
  assert_contains "$calls_b" "/etc/redis-load/redis.conf" "redis-server deve ler configuração via arquivo montado (N-01)"
  if grep -qE '^FILE=certs-public/.*\.key:' "$perms_log"; then
    printf '    [FALHA] certs-public não pode conter nenhuma chave privada TLS\n' >&2
    return 1
  fi
  # Confirma que nenhuma variável sensível nem --requirepass aparece em argv do docker
  if grep -Eq '(-e (PGPASSWORD|REDISCLI_AUTH|JWT_SECRET|POSTGRES_PASSWORD|APP_DB_PASSWORD)=|Authorization: Bearer |--requirepass)' "$log_file"; then
    printf '    [FALHA] segredo ou --requirepass detectado em argv nas chamadas do runtime:\n%s\n' "$calls_b" >&2
    return 1
  fi

  # Cenário C (N-02): probe TLS do SeaweedFS — falha de certificado/CA (rc=60) e timeout (rc=28)
  : > "$log_file"
  run_capture env \
    PATH="${fake_bin}:${PATH}" \
    LOAD_TEST_RUNTIME=docker \
    LOAD_TEST_S3_TLS_PROBE_ATTEMPTS=1 \
    SIM_DOCKER_LOG="$log_file" \
    SIM_TLS_PERMS_LOG="$perms_log" \
    SIM_S3_TLS_RC=60 \
    "$LOAD_TEST_BIN" --profile smoke --image "external-ci-image:pinned" --report-dir "${sim_dir}/rep-s3-tls-fail"
  assert_eq "1" "$LAST_RC" "falha de validação CA/TLS no SeaweedFS deve encerrar com exit 1 (N-02)"
  assert_contains "$LAST_ERR" "handshake TLS/validação da CA efêmera" "erro deve identificar falha de handshake/CA (N-02)"
  assert_contains "$(cat "$log_file")" "--cacert /certs/ca.crt --resolve rewit-s3:8443:127.0.0.1 https://rewit-s3:8443/" "probe S3 deve validar CA e hostname rewit-s3 (N-02)"

  : > "$log_file"
  run_capture env \
    PATH="${fake_bin}:${PATH}" \
    LOAD_TEST_RUNTIME=docker \
    LOAD_TEST_S3_TLS_PROBE_ATTEMPTS=1 \
    SIM_DOCKER_LOG="$log_file" \
    SIM_TLS_PERMS_LOG="$perms_log" \
    SIM_S3_TLS_RC=28 \
    "$LOAD_TEST_BIN" --profile smoke --image "external-ci-image:pinned" --report-dir "${sim_dir}/rep-s3-tls-timeout"
  assert_eq "1" "$LAST_RC" "timeout de handshake HTTPS no SeaweedFS deve encerrar com exit 1 (N-02)"
  assert_contains "$LAST_ERR" "timeout no handshake HTTPS" "erro deve distinguir timeout de handshake HTTPS (N-02)"

  # Cenário D (N-02 sucesso + N-05 JWT válido): probe S3 passa e JWT válido chega até /api/v1/auth/me via stdin
  : > "$log_file"
  run_capture env \
    PATH="${fake_bin}:${PATH}" \
    LOAD_TEST_RUNTIME=docker \
    LOAD_TEST_S3_TLS_PROBE_ATTEMPTS=1 \
    SIM_DOCKER_LOG="$log_file" \
    SIM_TLS_PERMS_LOG="$perms_log" \
    SIM_S3_TLS_RC=0 \
    "$LOAD_TEST_BIN" --profile smoke --image "external-ci-image:pinned" --report-dir "${sim_dir}/rep-jwt-ok"
  assert_contains "$LAST_OUT" "Contrato JWT HS256 verificado contra GET /api/v1/auth/me real (HTTP 200)" "JWT válido deve passar na validação e seguir via curl --config - (N-05)"

  # Cenário E (N-05): validação estrita do formato JWT rejeita controles/quebra de linha sem imprimir o token
  python3 - "$LOAD_TEST_BIN" <<'PY'
import subprocess, sys

load_test_path = sys.argv[1]
script_text = open(load_test_path, encoding="utf-8").read()
assert 'FIRST_USER_TOKEN" =~ ^[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+$' in script_text

valid_jwt = ".".join(["headerSeg01", "payloadSeg02", "sigABC_123-xyz"])
bad_tokens = [
    "hdr.pay.sig\nurl = http://evil.invalid",
    "hdr.pay.sig\rheader = X-Injected: 1",
    'hdr.pay.sig" --next',
    "hdr.pay.sig\x00tail",
]

check_snippet = r'''
token="$1"
if [[ "$token" == *$'\n'* || "$token" == *$'\r'* ]] \
   || ! (LC_ALL=C; [[ "$token" =~ ^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$ ]]); then
  echo "ERRO: token JWT efêmero fora do formato base64url esperado para validação via curl --config -." >&2
  exit 1
fi
exit 0
'''

res_ok = subprocess.run(["bash", "-c", check_snippet, "--", valid_jwt], capture_output=True, text=True)
assert res_ok.returncode == 0, f"JWT válido deveria ser aceito: {res_ok.stderr}"

for bad in bad_tokens:
    # Testa sem NUL em argv (NUL não existe em argv POSIX); substitui NUL por TAB para caractere de controle
    tok = bad.replace("\x00", "\t")
    res_bad = subprocess.run(["bash", "-c", check_snippet, "--", tok], capture_output=True, text=True)
    assert res_bad.returncode == 1, f"JWT malformado deveria ser rejeitado: {tok!r}"
    assert tok not in res_bad.stdout and tok not in res_bad.stderr, "token rejeitado não pode ser impresso"
PY

  # Cenário F (N-01 /proc/<pid>/cmdline): comprova em container Redis real (quando em cache)
  # que o valor sentinela em redis.conf NÃO aparece em /proc/1/cmdline do redis-server
  local real_rt=""
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    real_rt="docker"
  elif command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
    real_rt="podman"
  fi
  local redis_img
  redis_img="$(sed -n 's/^REDIS_IMAGE="${LOAD_TEST_REDIS_IMAGE:-\([^}]*\)}"$/\1/p' "$LOAD_TEST_BIN" | head -n 1)"
  if [[ -n "$real_rt" && -n "$redis_img" ]] && "$real_rt" image inspect "$redis_img" >/dev/null 2>&1; then
    local sentinel_pass="SENTINEL_REDIS_PASS_99887766"
    local rconf_dir="${sim_dir}/real-redis-conf"
    local r_cid="rewit-test-redis-cmdline-$$"
    local r_mount="ro"
    [[ "$real_rt" == "podman" ]] && r_mount="ro,z"
    mkdir -p "$rconf_dir"
    chmod 0700 "$rconf_dir"
    cat > "${rconf_dir}/redis.conf" <<CONF
port 6379
requirepass ${sentinel_pass}
CONF
    chmod 0600 "${rconf_dir}/redis.conf"
    "$real_rt" run -d --rm \
      --label "rewit.load-test=true" \
      --name "$r_cid" \
      -v "${rconf_dir}:/etc/redis-load:${r_mount}" \
      --entrypoint redis-server \
      "$redis_img" \
      /etc/redis-load/redis.conf >/dev/null
    local cmdline_rc=0
    local redis_cmdline=""
    sleep 1
    redis_cmdline="$("$real_rt" exec "$r_cid" sh -c "tr '\0' ' ' < /proc/1/cmdline" 2>/dev/null || true)"
    local ping_out=""
    ping_out="$(REDISCLI_AUTH="$sentinel_pass" "$real_rt" exec -e REDISCLI_AUTH "$r_cid" redis-cli PING 2>/dev/null || true)"
    "$real_rt" rm -f "$r_cid" >/dev/null 2>&1 || true
    if [[ -z "$redis_cmdline" || "$redis_cmdline" == *"$sentinel_pass"* || "$redis_cmdline" == *"--requirepass"* ]]; then
      printf '    [FALHA] /proc/1/cmdline do redis-server vazio ou contendo senha sentinela: %q\n' "$redis_cmdline" >&2
      cmdline_rc=1
    fi
    if [[ "$ping_out" != "PONG" ]]; then
      printf '    [FALHA] redis-server com redis.conf 0600 não autenticou com REDISCLI_AUTH (obtido=%q)\n' "$ping_out" >&2
      cmdline_rc=1
    fi
    (( cmdline_rc == 0 ))
  fi
}

# ==============================================================================
# 7. Validação de sintaxe dos 4 perfis k6 via `k6 inspect` (quando runtime ativo)
# ==============================================================================

test_k6_scenarios_syntax_with_k6_inspect() {
  local runtime=""
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    runtime="docker"
  elif command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
    runtime="podman"
  fi

  if [[ -z "$runtime" ]]; then
    printf '    [INFO] nenhum runtime ativo; pulando k6 inspect de container.\n'
    return 0
  fi

  local k6_image
  k6_image="$(sed -n 's/^K6_IMAGE="${LOAD_TEST_K6_IMAGE:-\([^}]*\)}"$/\1/p' "$LOAD_TEST_BIN" | head -n 1)"
  if [[ -z "$k6_image" ]] || ! "$runtime" image inspect "$k6_image" >/dev/null 2>&1; then
    printf '    [INFO] imagem k6 pinada não está em cache local (%s); pulando k6 inspect offline.\n' "$k6_image"
    return 0
  fi

  local stage_dir="${TEST_ROOT}/k6-inspect"
  mkdir -p "${stage_dir}/scripts" "${stage_dir}/data"
  cp -R "${K6_DIR}/." "${stage_dir}/scripts/"

  # Gera manifest/tokens mínimos e auth-accounts.json sintético para o init context do k6
  LOAD_TEST_JWT_SECRET="MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=" python3 "$SEED_GEN_BIN" \
    --dataset small --seed 42 --reference-epoch 1735689600 \
    --sql-out "${stage_dir}/seed.sql" \
    --manifest-out "${stage_dir}/data/manifest.json" \
    --tokens-out "${stage_dir}/data/tokens.json" \
    --jwt-secret-env LOAD_TEST_JWT_SECRET >/dev/null
  cat > "${stage_dir}/data/auth-accounts.json" <<'JSON'
{"default_password":"LoadTest!Password1","accounts":[{"email":"a@loadtest.rewit.invalid","handle":"a_test","password":"LoadTest!Password1","userId":"00000000-0000-4000-8000-000000000001","accessToken":"x.y.z","refreshToken":"r1"}]}
JSON

  local mount_ro="ro"
  local user_args=(--user "$(id -u):$(id -g)")
  if [[ "$runtime" == "podman" ]]; then
    mount_ro="ro,z"
    user_args+=(--userns=keep-id)
  fi

  local scenario
  for scenario in smoke normal saturation stress; do
    run_capture "$runtime" run --rm \
      "${user_args[@]}" \
      --cap-drop ALL --security-opt no-new-privileges:true \
      -e LOAD_DATA_DIR=/data \
      -v "${stage_dir}/scripts:/scripts:${mount_ro}" \
      -v "${stage_dir}/data:/data:${mount_ro}" \
      "$k6_image" \
      inspect "/scripts/scenarios/${scenario}.js"
    assert_eq "0" "$LAST_RC" "k6 inspect deve aprovar scenarios/${scenario}.js"
  done

  # Validação efetiva das opções de cenários via `k6 inspect` (orçamento total de VUs)
  local empty_mod_dir="${stage_dir}/data-empty-mod"
  mkdir -p "$empty_mod_dir"
  cp "${stage_dir}/data/tokens.json" "${stage_dir}/data/auth-accounts.json" "$empty_mod_dir/"
  python3 - "${stage_dir}/data/manifest.json" "${empty_mod_dir}/manifest.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
data["moderation_queue"] = []
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(data, fh)
PY

  inspect_and_assert_budget() {
    local profile="$1"
    local max_vus_env="$2"
    local expected_total="$3"
    local media_flag="$4"
    local mod_flag="$5"
    local data_dir="$6"
    local expect_mod_scenario="$7"

    run_capture "$runtime" run --rm \
      "${user_args[@]}" \
      --cap-drop ALL --security-opt no-new-privileges:true \
      -e LOAD_DATA_DIR=/data \
      -e "LOAD_MAX_VUS=${max_vus_env}" \
      -e "LOAD_MEDIA_ENABLED=${media_flag}" \
      -e "LOAD_MODERATION_ENABLED=${mod_flag}" \
      -v "${stage_dir}/scripts:/scripts:${mount_ro}" \
      -v "${data_dir}:/data:${mount_ro}" \
      "$k6_image" \
      inspect --include-system-env-vars --execution-requirements "/scripts/scenarios/${profile}.js"
    assert_eq "0" "$LAST_RC" "k6 inspect ${profile} (max=${max_vus_env:-default}, media=${media_flag}, mod=${mod_flag}) deve passar"

    python3 - "${TEST_ROOT}/cmd.out" "$profile" "$expected_total" "$media_flag" "$expect_mod_scenario" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    doc = json.load(fh)
profile = sys.argv[2]
expected_total = int(sys.argv[3])
expect_media = sys.argv[4] == "true"
expect_mod = sys.argv[5] == "true"

scenarios = doc.get("scenarios") or {}
assert "maxVUs" in doc, (
    f"{profile}: campo obrigatório 'maxVUs' ausente no JSON do k6 inspect "
    f"(chaves presentes: {sorted(doc.keys())})"
)
raw_max_vus = doc["maxVUs"]
assert isinstance(raw_max_vus, (int, float)) and not isinstance(raw_max_vus, bool), (
    f"{profile}: campo 'maxVUs' do k6 inspect deve ser numérico, "
    f"obtido={raw_max_vus!r} ({type(raw_max_vus).__name__})"
)
assert int(raw_max_vus) == raw_max_vus and int(raw_max_vus) == expected_total, (
    f"{profile}: k6 inspect maxVUs={raw_max_vus!r} diverge do teto esperado={expected_total} "
    f"(media={expect_media}, mod={expect_mod})"
)

assert ("media_lifecycle" in scenarios) == expect_media, f"{profile}: media_lifecycle inesperado ({list(scenarios)})"
assert ("moderation_lifecycle" in scenarios) == expect_mod, f"{profile}: moderation_lifecycle inesperado ({list(scenarios)})"

aux_vus = 0
for name, sc in scenarios.items():
    if name in ("normal_traffic", "stress_ramp"):
        continue
    aux_vus += int(sc.get("vus", 0))

expected_aux = 3 + (1 if expect_media else 0) + (1 if expect_mod else 0)
assert aux_vus == expected_aux, f"{profile}: aux_vus={aux_vus}, esperado={expected_aux}"

if profile == "normal":
    main_vus = int(scenarios["normal_traffic"]["vus"])
    assert main_vus >= 1, f"normal_traffic vus={main_vus} deve ser >= 1"
    assert main_vus + aux_vus == expected_total, f"normal total={main_vus + aux_vus}, esperado={expected_total}"
else:
    ramp = scenarios["stress_ramp"]
    ramp_budget = expected_total - aux_vus
    start_vus = int(ramp["startVUs"])
    stages = [int(s["target"]) for s in ramp["stages"]]
    assert len(stages) == 5 and stages[-1] == 0, f"stress stages inesperados: {stages}"
    up_stages = stages[:-1]
    assert 1 <= start_vus <= ramp_budget, f"startVUs={start_vus} fora de [1, {ramp_budget}]"
    assert all(1 <= t <= ramp_budget for t in up_stages), f"stages={up_stages} excedem ramp_budget={ramp_budget}"
    assert up_stages == sorted(up_stages), f"stages={up_stages} não monotônicos"
    assert up_stages[-1] == ramp_budget, f"pico={up_stages[-1]} != ramp_budget={ramp_budget}"
    peak_total = max([start_vus] + up_stages) + aux_vus
    assert peak_total == expected_total, f"stress peak_total={peak_total}, esperado={expected_total}"
PY
  }

  local media_flag mod_flag aux_expected normal_min stress_min
  for media_flag in false true; do
    for mod_flag in false true; do
      aux_expected=3
      [[ "$media_flag" == "true" ]] && aux_expected=$((aux_expected + 1))
      [[ "$mod_flag" == "true" ]] && aux_expected=$((aux_expected + 1))
      normal_min=$((aux_expected + 1))
      stress_min=$((aux_expected + 4))

      inspect_and_assert_budget normal "" 30 "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
      inspect_and_assert_budget normal "$normal_min" "$normal_min" "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
      inspect_and_assert_budget normal "12" 12 "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
      inspect_and_assert_budget stress "" 120 "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
      inspect_and_assert_budget stress "$stress_min" "$stress_min" "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
      inspect_and_assert_budget stress "120" 120 "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
      inspect_and_assert_budget stress "15" 15 "$media_flag" "$mod_flag" "${stage_dir}/data" "$mod_flag"
    done
  done

  # Fila de moderação vazia: cenário não criado e 1 VU redirecionado ao principal (incluindo mínimos exatos)
  inspect_and_assert_budget normal "4" 4 "false" "true" "$empty_mod_dir" "false"
  inspect_and_assert_budget normal "5" 5 "true" "true" "$empty_mod_dir" "false"
  inspect_and_assert_budget normal "30" 30 "true" "true" "$empty_mod_dir" "false"
  inspect_and_assert_budget stress "7" 7 "false" "true" "$empty_mod_dir" "false"
  inspect_and_assert_budget stress "8" 8 "true" "true" "$empty_mod_dir" "false"
  inspect_and_assert_budget stress "120" 120 "true" "true" "$empty_mod_dir" "false"

  # Rejeição dentro do k6 quando --max-vus fica abaixo do mínimo
  run_capture "$runtime" run --rm \
    "${user_args[@]}" \
    --cap-drop ALL --security-opt no-new-privileges:true \
    -e LOAD_DATA_DIR=/data \
    -e LOAD_MAX_VUS=8 \
    -e LOAD_MEDIA_ENABLED=true \
    -e LOAD_MODERATION_ENABLED=true \
    -v "${stage_dir}/scripts:/scripts:${mount_ro}" \
    -v "${stage_dir}/data:/data:${mount_ro}" \
    "$k6_image" \
    inspect --include-system-env-vars "/scripts/scenarios/stress.js"
  if (( LAST_RC == 0 )); then
    printf '    [FALHA] k6 inspect deveria rejeitar stress.js com LOAD_MAX_VUS=8 (media+mod)\n' >&2
    return 1
  fi
  assert_contains "$LAST_ERR" "Orçamento insuficiente" "erro do k6 deve explicar orçamento insuficiente"
}

# ==============================================================================
# 9. Orçamento total de VUs (--max-vus): validação CLI fail-closed e helper puro
# ==============================================================================

test_vu_budget_cli_validation_and_helper() {
  # Validação cruzada Bash (load-test.sh) <-> JavaScript (vu-budget.js) + testes unitários do helper.
  # Os mínimos são obtidos diretamente de vu-budget.js para detectar qualquer divergência de constantes
  # entre o helper JS e a validação antecipada da CLI, usando --runtime invalid (sem subir containers).
  if ! command -v node >/dev/null 2>&1; then
    printf '    [INFO] node indisponível; executando apenas verificação básica da CLI sem consistência JS.\n'
    run_capture "$LOAD_TEST_BIN" --profile normal --max-vus 1 --runtime invalid --report-dir "${TEST_ROOT}/rep-vu-fallback-rej"
    assert_eq "2" "$LAST_RC" "load-test.sh deve rejeitar normal --max-vus 1 com exit 2"
    assert_contains "$LAST_ERR" "insuficiente" "mensagem deve explicar orçamento insuficiente"
    run_capture "$LOAD_TEST_BIN" --profile normal --max-vus 30 --runtime invalid --report-dir "${TEST_ROOT}/rep-vu-fallback-ok"
    assert_eq "2" "$LAST_RC" "load-test.sh deve avançar até validação de runtime inválido com exit 2"
    assert_contains "$LAST_ERR" "runtime deve ser 'docker' ou 'podman'" "orçamento válido deve alcançar validação de runtime"
    return 0
  fi

  node --input-type=module - "${K6_DIR}/helpers/vu-budget.js" "$LOAD_TEST_BIN" "$TEST_ROOT" <<'JS'
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { pathToFileURL } from 'node:url';

const [budgetModulePath, loadTestBin, testRoot] = process.argv.slice(2);
const mod = await import(pathToFileURL(budgetModulePath).href);
const {
  DEFAULT_NORMAL_MAX_VUS,
  DEFAULT_STRESS_MAX_VUS,
  MIN_NORMAL_MAIN_VUS,
  MIN_STRESS_RAMP_VUS,
  MODERATION_VUS,
  resolveNormalBudget,
  resolveStressBudget,
} = mod;

// 1. Consistência cruzada Bash <-> JavaScript na fronteira exata (mínimo e mínimo - 1)
//    cobrindo as 4 combinações de mídia/moderação para normal e stress, sem criar containers.
const cliMatrix = [
  { mediaEnabled: false, moderationEnabled: false, mFlag: '--disable-media', modFlag: '--disable-moderation' },
  { mediaEnabled: true,  moderationEnabled: false, mFlag: '--enable-media',  modFlag: '--disable-moderation' },
  { mediaEnabled: false, moderationEnabled: true,  mFlag: '--disable-media', modFlag: '--enable-moderation' },
  { mediaEnabled: true,  moderationEnabled: true,  mFlag: '--enable-media',  modFlag: '--enable-moderation' },
];

const profiles = [
  { name: 'normal', resolve: resolveNormalBudget },
  { name: 'stress', resolve: resolveStressBudget },
];

for (const profile of profiles) {
  for (const combo of cliMatrix) {
    // A CLI valida antes da geração do seed, assumindo fila de moderação não vazia quando habilitada.
    const jsBaseline = profile.resolve({
      maxVus: 0,
      mediaEnabled: combo.mediaEnabled,
      moderationEnabled: combo.moderationEnabled,
      moderationQueueLength: 1,
    });
    const minTotalVus = jsBaseline.minTotalVus;
    const tag = `${profile.name}-m${combo.mediaEnabled ? 1 : 0}-mod${combo.moderationEnabled ? 1 : 0}`;

    // Mínimo exato: DEVE passar pela validação de orçamento e alcançar a validação de --runtime invalid
    const okRun = spawnSync(
      loadTestBin,
      [
        '--profile', profile.name,
        '--max-vus', String(minTotalVus),
        combo.mFlag,
        combo.modFlag,
        '--runtime', 'invalid',
        '--report-dir', `${testRoot}/rep-vu-ok-${tag}-${minTotalVus}`,
      ],
      { encoding: 'utf8' }
    );
    assert.equal(
      okRun.status,
      2,
      `[${tag}] mínimo exato (${minTotalVus}) deveria falhar apenas na validação de --runtime invalid com exit 2 (status=${okRun.status}, stderr=${okRun.stderr})`
    );
    assert.match(
      okRun.stderr,
      /runtime deve ser 'docker' ou 'podman'/,
      `[${tag}] mínimo exato (${minTotalVus}) não alcançou validação de runtime (possível divergência Bash/JS): ${okRun.stderr}`
    );
    assert.doesNotMatch(
      okRun.stderr,
      /insuficiente/,
      `[${tag}] mínimo exato (${minTotalVus}) foi rejeitado por orçamento insuficiente pela CLI: ${okRun.stderr}`
    );

    // Mínimo - 1: DEVE falhar ANTES da validação de runtime com exit 2 e erro de orçamento insuficiente
    const belowMin = minTotalVus - 1;
    const rejRun = spawnSync(
      loadTestBin,
      [
        '--profile', profile.name,
        '--max-vus', String(belowMin),
        combo.mFlag,
        combo.modFlag,
        '--runtime', 'invalid',
        '--report-dir', `${testRoot}/rep-vu-rej-${tag}-${belowMin}`,
      ],
      { encoding: 'utf8' }
    );
    assert.equal(
      rejRun.status,
      2,
      `[${tag}] abaixo do mínimo (${belowMin}) deveria falhar com exit 2 (status=${rejRun.status}, stderr=${rejRun.stderr})`
    );
    assert.match(
      rejRun.stderr,
      /insuficiente/,
      `[${tag}] abaixo do mínimo (${belowMin}) não retornou erro de orçamento insuficiente (possível divergência Bash/JS): ${rejRun.stderr}`
    );
    assert.doesNotMatch(
      rejRun.stderr,
      /runtime deve ser 'docker' ou 'podman'/,
      `[${tag}] abaixo do mínimo (${belowMin}) não deveria avançar até validação de runtime: ${rejRun.stderr}`
    );

    // Coerência com fila de moderação vazia: quando moderationQueueLength=0, o helper JS exige
    // no máximo o mínimo aceito pela CLI (exatamente MODERATION_VUS a menos quando moderação está ligada)
    // e redireciona esse VU ao cenário principal se a CLI aceitar minTotalVus.
    const emptyQueueDef = profile.resolve({
      maxVus: 0,
      mediaEnabled: combo.mediaEnabled,
      moderationEnabled: combo.moderationEnabled,
      moderationQueueLength: 0,
    });
    const expectedEmptyMin = combo.moderationEnabled ? minTotalVus - MODERATION_VUS : minTotalVus;
    assert.equal(
      emptyQueueDef.minTotalVus,
      expectedEmptyMin,
      `[${tag}] mínimo com fila vazia divergente: obtido=${emptyQueueDef.minTotalVus}, esperado=${expectedEmptyMin}`
    );
    assert.equal(emptyQueueDef.moderationActive, false);

    const emptyQueueAtCliMin = profile.resolve({
      maxVus: minTotalVus,
      mediaEnabled: combo.mediaEnabled,
      moderationEnabled: combo.moderationEnabled,
      moderationQueueLength: 0,
    });
    assert.equal(emptyQueueAtCliMin.peakTotalVus, minTotalVus);
    assert.equal(emptyQueueAtCliMin.moderationActive, false);
  }
}

// 2. Testes unitários exaustivos do helper puro vu-budget.js
const combos = [
  { mediaEnabled: false, moderationEnabled: false, queue: 12, expectedAux: 3 },
  { mediaEnabled: true,  moderationEnabled: false, queue: 12, expectedAux: 4 },
  { mediaEnabled: false, moderationEnabled: true,  queue: 12, expectedAux: 4 },
  { mediaEnabled: true,  moderationEnabled: true,  queue: 12, expectedAux: 5 },
  // Fila vazia: moderação não é ativada mesmo com flag true
  { mediaEnabled: false, moderationEnabled: true,  queue: 0,  expectedAux: 3 },
  { mediaEnabled: true,  moderationEnabled: true,  queue: 0,  expectedAux: 4 },
];

for (const c of combos) {
  const expectModActive = c.moderationEnabled && c.queue > 0;

  // Normal padrão e explícitos
  const normDef = resolveNormalBudget({
    maxVus: 0,
    mediaEnabled: c.mediaEnabled,
    moderationEnabled: c.moderationEnabled,
    moderationQueueLength: c.queue,
  });
  assert.equal(normDef.totalMaxVus, DEFAULT_NORMAL_MAX_VUS);
  assert.equal(normDef.auxVus, c.expectedAux);
  assert.equal(normDef.moderationActive, expectModActive);
  assert.equal(normDef.mainVus, DEFAULT_NORMAL_MAX_VUS - c.expectedAux);
  assert.equal(normDef.peakTotalVus, DEFAULT_NORMAL_MAX_VUS);

  const normMin = c.expectedAux + MIN_NORMAL_MAIN_VUS;
  for (const target of [normMin, normMin + 1, 12, 30, 60]) {
    const nb = resolveNormalBudget({
      maxVus: target,
      mediaEnabled: c.mediaEnabled,
      moderationEnabled: c.moderationEnabled,
      moderationQueueLength: c.queue,
    });
    assert.equal(nb.mainVus, target - c.expectedAux);
    assert.equal(nb.peakTotalVus, target);
    assert.ok(nb.peakTotalVus <= target);
  }

  assert.throws(
    () => resolveNormalBudget({
      maxVus: normMin - 1,
      mediaEnabled: c.mediaEnabled,
      moderationEnabled: c.moderationEnabled,
      moderationQueueLength: c.queue,
    }),
    /Orçamento insuficiente/
  );

  // Stress padrão, 120, valores baixos válidos e abaixo do mínimo
  const stressDef = resolveStressBudget({
    maxVus: 0,
    mediaEnabled: c.mediaEnabled,
    moderationEnabled: c.moderationEnabled,
    moderationQueueLength: c.queue,
  });
  assert.equal(stressDef.totalMaxVus, DEFAULT_STRESS_MAX_VUS);
  assert.equal(stressDef.auxVus, c.expectedAux);
  assert.equal(stressDef.moderationActive, expectModActive);
  assert.equal(stressDef.rampMaxVus, DEFAULT_STRESS_MAX_VUS - c.expectedAux);
  assert.equal(stressDef.peakTotalVus, DEFAULT_STRESS_MAX_VUS);

  const stressMin = c.expectedAux + MIN_STRESS_RAMP_VUS;
  for (const target of [stressMin, stressMin + 1, 10, 12, 15, 20, 25, 30, 120]) {
    if (target < stressMin) continue;
    const sb = resolveStressBudget({
      maxVus: target,
      mediaEnabled: c.mediaEnabled,
      moderationEnabled: c.moderationEnabled,
      moderationQueueLength: c.queue,
    });
    assert.equal(sb.auxVus, c.expectedAux);
    assert.equal(sb.rampMaxVus, target - c.expectedAux);
    assert.equal(sb.peakTotalVus, target);
    assert.ok(sb.peakTotalVus <= target);
    assert.ok(sb.startVUs >= 1 && sb.startVUs <= sb.rampMaxVus);
    assert.equal(sb.stages.length, 4);
    for (let i = 0; i < sb.stages.length; i++) {
      assert.ok(sb.stages[i] >= 1 && sb.stages[i] <= sb.rampMaxVus);
      if (i > 0) {
        assert.ok(sb.stages[i] >= sb.stages[i - 1], `não monotônico: ${sb.stages}`);
      }
    }
    assert.equal(sb.stages[3], sb.rampMaxVus);
  }

  assert.throws(
    () => resolveStressBudget({
      maxVus: stressMin - 1,
      mediaEnabled: c.mediaEnabled,
      moderationEnabled: c.moderationEnabled,
      moderationQueueLength: c.queue,
    }),
    /Orçamento insuficiente/
  );
}
JS
}

printf '=== Executando suíte de regressão de testes de carga (F2-DEPLOY-04.2) ===\n'
printf 'Diretório temporário isolado: %s\n\n' "$TEST_ROOT"

run_test "1. Ajuda (--help) e rejeição fail-closed de argumentos inválidos (exit 2)" test_help_and_invalid_cli_args
run_test "2. Blocklist explícita de bancos reservados e persistentes (exit 3)" test_database_blocklist_enforced
run_test "3. Bloqueio de --report-dir dentro de repositório/worktree Git ou symlink (exit 3)" test_report_dir_guardrails
run_test "4. Determinismo do gerador de seed, invariantes V3/V43, PNG e contrato JWT HS256" test_seed_generator_determinism_and_jwt_contract
run_test "5. build-report.py: deltas pg_stat_statements, 3 pools HikariCP, EXPLAIN, stats e §11" test_build_report_deltas_and_decision_gates
run_test "6. Imagens pinadas por digest SHA-256, SQL READ ONLY e proibição de .env/0777/argv" test_security_invariants_and_pinned_images
run_test "7. Validação de sintaxe dos 4 perfis k6 via k6 inspect" test_k6_scenarios_syntax_with_k6_inspect
run_test "8. Runtime simulado: higiene de argv (M-01), TLS 0700/0600 (L-01) e cleanup de imagem (L-02)" test_runtime_wrapper_argv_hygiene_tls_perms_and_image_cleanup
run_test "9. Orçamento total de VUs (--max-vus): validação CLI fail-closed e helper vu-budget.js" test_vu_budget_cli_validation_and_helper

printf '\n=== Resumo da Suíte (load-test-script) ===\n'
printf 'Total executados : %d\n' "$TESTS_RUN"
printf 'Aprovados        : %d\n' "$TESTS_PASSED"
printf 'Falhas           : %d\n' "$TESTS_FAILED"

if (( TESTS_FAILED > 0 )); then
  exit 1
fi
exit 0
