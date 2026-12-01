#!/usr/bin/env bash
# ==============================================================================
# REWIT - RESTAURAÇÃO LÓGICA SEGURA POSTGRESQL (pg_restore) (F2-DEPLOY-04.1)
# ==============================================================================
# Restaura um artefato de backup lógico (`REWIT-PG-BACKUP-V1` autenticado ou
# `pg_dump -Fc` em claro) exclusivamente em um database PostgreSQL 18 + PostGIS 3.6
# NOVO, ISOLADO e VAZIO, sem jamais sobrescrever o banco original.
#
# Garantias de segurança (fail-closed — CRY-01 / RST-01 / RST-02 / RST-03):
#   - Jamais usa `--clean`, `DROP DATABASE`, `repair`, `baseline` ou `clean`.
#   - Recusa incondicionalmente bancos persistentes/reservados (`rewit_dev`,
#     `rewit_ext`, `rewit_external_test`, `rewit_prod`, `postgres`, `template0`,
#     `template1`), inclusive com `--allow-insecure-lab-tls` ou confirmação.
#   - Exige confirmação explícita `--confirm-target-dbname <dbname>`, validada
#     tanto contra `--dbname` quanto contra `SELECT current_database()` da conexão.
#   - Autenticidade criptográfica obrigatória ANTES de descriptografar (CRY-01):
#     verifica envelope `REWIT-PG-BACKUP-V1` (PBKDF2 600k + chaves separadas +
#     HMAC-SHA256 em tempo constante sobre cabeçalho/metadados + ciphertext);
#     rejeita formatos criptografados legados (`Salted__`) sem autenticação.
#   - Compara metadado autenticado `source_db` contra o destino (fail-closed se
#     iguais, salvo opt-in explícito `--allow-same-source-dbname` para servidor
#     isolado distinto).
#   - Valida que o TOC filtrado não está vazio e preserva a definição e os dados
#     de `flyway_schema_history` antes de invocar `pg_restore` (RST-03).
#   - Valida a role efetiva da conexão no mesmo modelo de menor privilégio do
#     `RewitMigrationRunner` (`pg_roles` + `pg_has_role` transitivo): recusa
#     `postgres`, `SUPERUSER`, `CREATEROLE`, `CREATEDB`, `REPLICATION`,
#     `BYPASSRLS`, memberships privilegiadas e roles runtime (RST-02).
#   - Coordena concorrência com o advisory lock canônico do `RewitMigrationRunner`
#     (`0x5257544D49475231` = `5933303725002543665`) em sessão `psql` persistente
#     dedicada, mantida durante a checagem final de banco vazio, `pg_restore` e
#     validações pós-restore, com liberação garantida em sucesso, erro ou sinal.
#   - Verificação abrangente de banco vazio sob lock: schemas extras, tabelas,
#     views, matviews, sequences, funções/procedures, tipos/domínios/enums e
#     extensões inesperadas, aceitando somente objetos ligados por `pg_depend`
#     (`deptype='e'`) às 5 extensões homologadas do Rewit.
#   - Pós-restauração obrigatória: verifica `flyway_schema_history` (0 falhas),
#     PostGIS e executa `SELECT public.rewit_assert_runtime_privileges()`.
# ==============================================================================

set -euo pipefail
umask 077

# Chave canônica do advisory lock compartilhada com RewitMigrationRunner
# (`0x5257544D49475231L` = ASCII "RWTMIGR1").
readonly MIGRATION_ADVISORY_LOCK_KEY="5933303725002543665"

usage() {
  cat <<'EOF'
Uso:
  PGPASSWORD="<segredo_migrator>" REWIT_BACKUP_ENC_KEY="<passphrase>" \
    ./scripts/deploy/pg-logical-restore.sh \
      --host <host_destino> \
      --dbname <database_novo_vazio> \
      --confirm-target-dbname <database_novo_vazio> \
      --user <role_migrator> \
      --input <artefato_backup> \
      --decrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
      [opções]

Opções:
  --host <host>                     Host do servidor PostgreSQL destino (obrigatório).
  --port <porta>                    Porta TCP (padrão: 5432).
  --dbname <db>                     Database novo e vazio de destino (obrigatório).
  --confirm-target-dbname <db>      Confirmação explícita e exata do database destino (obrigatório).
  --user <role>                     Role migrator não-superuser (obrigatório; ex.: rewit_migrator).
  --input <arquivo>                 Artefato de backup lógico (.dump.enc autenticado ou .dump) (obrigatório).
  --sha256-file <arquivo>           Sidecar .sha256 opcional para detecção de corrupção acidental
                                    (não substitui a autenticação criptográfica do envelope).
  --decrypt-passphrase-env <VAR>    Nome da variável de ambiente com a frase-chave do envelope
                                    autenticado REWIT-PG-BACKUP-V1.
  --sslrootcert <arquivo>           Certificado CA para verificação TLS verify-full.
  --lock-timeout-seconds <seg>      Timeout em segundos para o advisory lock compartilhado com
                                    RewitMigrationRunner (padrão: 300).
  --allow-same-source-dbname        Opt-in explícito para restaurar quando o destino possui o mesmo
                                    nome de database registrado em `source_db` (ex.: outra instância
                                    isolada). Não libera nomes canônicos bloqueados.
  --allow-insecure-lab-tls          Exclusivo de laboratório descartável (NÃO libera bancos bloqueados).
  -h, --help                        Exibe esta ajuda e encerra com código 0.

Códigos de saída:
  0  Restauração e verificações pós-restore concluídas com sucesso.
  2  Configuração inválida, confirmação divergente, target proibido/reservado ou role proibida.
  3  Role com privilégios excessivos, database destino não vazio ou pré-condições ausentes.
  4  Falha de autenticação HMAC, formato legado/corrompido, TOC inválido ou erro no pg_restore/validação.
  5  Timeout ao aguardar o advisory lock compartilhado com RewitMigrationRunner ou outro restore.
EOF
}

HOST=""
PORT="5432"
DBNAME=""
CONFIRM_TARGET_DBNAME=""
USER_NAME=""
INPUT_FILE=""
SHA256_FILE=""
DECRYPT_ENV=""
SSLROOTCERT=""
LOCK_TIMEOUT_SECONDS="300"
ALLOW_SAME_SOURCE_DBNAME=0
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
    --confirm-target-dbname)
      (( $# >= 2 )) || { echo "ERRO: --confirm-target-dbname exige um valor." >&2; exit 2; }
      CONFIRM_TARGET_DBNAME="$2"; shift 2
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
    --lock-timeout-seconds)
      (( $# >= 2 )) || { echo "ERRO: --lock-timeout-seconds exige um inteiro." >&2; exit 2; }
      LOCK_TIMEOUT_SECONDS="$2"; shift 2
      ;;
    --allow-same-source-dbname)
      ALLOW_SAME_SOURCE_DBNAME=1; shift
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

# ------------------------------------------------------------------------------
# 1. Validações fail-closed de configuração, alvo bloqueado e confirmação
# ------------------------------------------------------------------------------
# Allowlist sintática estrita para identificadores simples de database (FINDING-003):
# recusa strings conninfo (`=`), URIs (`postgresql://`), espaços, caracteres de
# controle, valores vazios e nomes > 63 bytes antes de qualquer chamada libpq.
is_valid_simple_dbname() {
  local candidate="$1"
  [[ -n "$candidate" ]] || return 1
  [[ "$candidate" != *$'\n'* && "$candidate" != *$'\r'* ]] || return 1
  (
    LC_ALL=C
    [[ "$candidate" =~ ^[a-z_][a-z0-9_]{0,62}$ ]]
  )
}

if [[ -z "$HOST" || -z "$DBNAME" || -z "$USER_NAME" || -z "$INPUT_FILE" ]]; then
  echo "ERRO: informe --host, --dbname, --confirm-target-dbname, --user e --input." >&2
  exit 2
fi

if ! is_valid_simple_dbname "$DBNAME"; then
  echo "ERRO: nome de database inválido em --dbname: '${DBNAME}' (permitido apenas identificador simples ^[a-z_][a-z0-9_]{0,62}$; conninfo/URI/espaços/controle são proibidos)." >&2
  exit 2
fi

if [[ -z "$CONFIRM_TARGET_DBNAME" ]]; then
  echo "ERRO: confirmação explícita obrigatória ausente: informe --confirm-target-dbname '${DBNAME}'." >&2
  exit 2
fi

if ! is_valid_simple_dbname "$CONFIRM_TARGET_DBNAME"; then
  echo "ERRO: nome de database inválido em --confirm-target-dbname: '${CONFIRM_TARGET_DBNAME}' (permitido apenas identificador simples ^[a-z_][a-z0-9_]{0,62}$)." >&2
  exit 2
fi

if [[ "$CONFIRM_TARGET_DBNAME" != "$DBNAME" ]]; then
  echo "ERRO: --confirm-target-dbname ('${CONFIRM_TARGET_DBNAME}') diverge de --dbname ('${DBNAME}'). Restauração recusada." >&2
  exit 2
fi

# Neutraliza variáveis ambientais libpq que poderiam sobrescrever o alvo
unset PGDATABASE PGSERVICE PGSERVICEFILE

# Blocklist absoluta de bancos persistentes/produção/reservados (RST-01):
# jamais liberada por --confirm-target-dbname ou --allow-insecure-lab-tls.
is_blocked_dbname() {
  local candidate="${1,,}"
  case "$candidate" in
    rewit_dev|rewit_ext|rewit_external_test|rewit_prod|postgres|template0|template1)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

if is_blocked_dbname "$DBNAME"; then
  echo "ERRO: restauração PROIBIDA contra database persistente/produção/reservado '${DBNAME}'. Provisione um database novo e isolado." >&2
  exit 2
fi

# Rejeita explicitamente `postgres` e roles de runtime antes mesmo de conectar (RST-02)
case "${USER_NAME,,}" in
  postgres)
    echo "ERRO: conta administrativa 'postgres' é proibida como role de restore. Use role migrator dedicada sem SUPERUSER (ex.: rewit_migrator)." >&2
    exit 2
    ;;
  rewit_app|rewit_media|rewit_mod)
    echo "ERRO: role de runtime '${USER_NAME}' não pode executar restauração. Use a role migrator (ex.: rewit_migrator)." >&2
    exit 2
    ;;
esac

if ! [[ "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "ERRO: porta inválida: ${PORT}" >&2
  exit 2
fi

if ! [[ "$LOCK_TIMEOUT_SECONDS" =~ ^[0-9]+$ ]] || (( LOCK_TIMEOUT_SECONDS > 3600 )); then
  echo "ERRO: --lock-timeout-seconds deve ser um inteiro entre 0 e 3600." >&2
  exit 2
fi

if [[ -z "${PGPASSWORD:-}" ]]; then
  echo "ERRO: defina PGPASSWORD no ambiente (credenciais nunca são aceitas por argumento CLI)." >&2
  exit 2
fi

if [[ ! -f "$INPUT_FILE" || ! -r "$INPUT_FILE" ]]; then
  echo "ERRO: artefato de backup ausente ou ilegível: ${INPUT_FILE}" >&2
  exit 2
fi

if [[ -n "$SHA256_FILE" && ! -r "$SHA256_FILE" ]]; then
  echo "ERRO: arquivo --sha256-file ilegível: ${SHA256_FILE}" >&2
  exit 2
fi

if [[ -n "$DECRYPT_ENV" ]]; then
  if ! [[ "$DECRYPT_ENV" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    echo "ERRO: nome de variável inválido em --decrypt-passphrase-env: ${DECRYPT_ENV}" >&2
    exit 2
  fi
  if [[ -z "${!DECRYPT_ENV:-}" ]]; then
    echo "ERRO: variável '${DECRYPT_ENV}' está ausente ou vazia." >&2
    exit 2
  fi
fi

if (( ALLOW_INSECURE_LAB_TLS == 1 )); then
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

for dep in pg_restore psql sha256sum stat tail grep awk; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERRO: dependência obrigatória ausente: ${dep}" >&2; exit 2; }
done
if [[ -n "$DECRYPT_ENV" ]]; then
  command -v openssl >/dev/null 2>&1 || { echo "ERRO: openssl obrigatório quando --decrypt-passphrase-env é utilizado." >&2; exit 2; }
fi

# ------------------------------------------------------------------------------
# 2. Workspace temporário isolado (0700) + gerenciamento confiável do advisory lock
# ------------------------------------------------------------------------------
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rewit-pg-restore.XXXXXX")"
chmod 0700 "$WORK_DIR"

LOCK_PSQL_PID=""
LOCK_ACQUIRED=0
LOCK_FDS_OPEN=0

release_advisory_lock() {
  if (( LOCK_FDS_OPEN == 1 )); then
    if (( LOCK_ACQUIRED == 1 )) && [[ -n "$LOCK_PSQL_PID" ]] && kill -0 "$LOCK_PSQL_PID" 2>/dev/null; then
      printf 'SELECT pg_catalog.pg_advisory_unlock(%s);\n\\q\n' "$MIGRATION_ADVISORY_LOCK_KEY" >&7 2>/dev/null || true
      IFS= read -r -t 5 _ <&8 2>/dev/null || true
    else
      printf '\\q\n' >&7 2>/dev/null || true
    fi
    exec 7>&- 2>/dev/null || true
    exec 8<&- 2>/dev/null || true
    LOCK_FDS_OPEN=0
  fi

  if [[ -n "$LOCK_PSQL_PID" ]]; then
    if kill -0 "$LOCK_PSQL_PID" 2>/dev/null; then
      # Aguarda encerramento gracioso breve; força TERM/KILL se travado para garantir liberação no servidor
      local i
      for i in 1 2 3 4 5; do
        kill -0 "$LOCK_PSQL_PID" 2>/dev/null || break
        sleep 0.1
      done
      if kill -0 "$LOCK_PSQL_PID" 2>/dev/null; then
        kill -TERM "$LOCK_PSQL_PID" 2>/dev/null || true
        sleep 0.2
      fi
      if kill -0 "$LOCK_PSQL_PID" 2>/dev/null; then
        kill -KILL "$LOCK_PSQL_PID" 2>/dev/null || true
      fi
    fi
    wait "$LOCK_PSQL_PID" 2>/dev/null || true
    LOCK_PSQL_PID=""
  fi
  LOCK_ACQUIRED=0
}

cleanup() {
  local exit_rc=$?
  release_advisory_lock || true
  rm -rf "$WORK_DIR" || true
  return "$exit_rc"
}

handle_signal() {
  local sig_num="$1"
  trap - EXIT HUP INT TERM
  cleanup || true
  exit $((128 + sig_num))
}

trap cleanup EXIT
trap 'handle_signal 1' HUP
trap 'handle_signal 2' INT
trap 'handle_signal 15' TERM

# ------------------------------------------------------------------------------
# 3. Primitivas criptográficas RFC 2104 HMAC-SHA256 e comparação em tempo constante
# ------------------------------------------------------------------------------
write_hmac_pads() {
  local key_hex="$1"
  local ipad_file="$2"
  local opad_file="$3"
  local i byte bval ix ox ipad_oct="" opad_oct=""
  for (( i = 0; i < 64; i++ )); do
    if (( i * 2 < ${#key_hex} )); then
      byte="${key_hex:i*2:2}"
      bval=$((16#${byte}))
    else
      bval=0
    fi
    ix=$(( bval ^ 0x36 ))
    ox=$(( bval ^ 0x5c ))
    builtin printf -v ipad_oct '%s\\0%03o' "$ipad_oct" "$ix"
    builtin printf -v opad_oct '%s\\0%03o' "$opad_oct" "$ox"
  done
  : > "$ipad_file"
  : > "$opad_file"
  chmod 0600 "$ipad_file" "$opad_file"
  builtin printf '%b' "$ipad_oct" > "$ipad_file"
  builtin printf '%b' "$opad_oct" > "$opad_file"
  if [[ "$(stat -c '%s' "$ipad_file")" != "64" || "$(stat -c '%s' "$opad_file")" != "64" ]]; then
    echo "ERRO: falha interna ao materializar pads HMAC-SHA256 de 64 bytes." >&2
    return 1
  fi
}

hmac_sha256_files() {
  local ipad_file="$1"
  local opad_file="$2"
  shift 2
  {
    cat "$opad_file"
    cat "$ipad_file" "$@" | openssl dgst -sha256 -binary
  } | openssl dgst -sha256 -r | awk '{print tolower($1)}'
}

const_time_hex64_eq() {
  local a="$1"
  local b="$2"
  if [[ ! "$a" =~ ^[0-9a-f]{64}$ || ! "$b" =~ ^[0-9a-f]{64}$ ]]; then
    return 1
  fi
  local i diff=0 ca cb va vb
  for (( i = 0; i < 64; i++ )); do
    ca="${a:i:1}"
    cb="${b:i:1}"
    printf -v va '%d' "'${ca}"
    printf -v vb '%d' "'${cb}"
    diff=$(( diff | (va ^ vb) ))
  done
  (( diff == 0 ))
}

# ------------------------------------------------------------------------------
# 4. Validação prévia do artefato (ANTES de conectar ou alterar o banco destino)
# ------------------------------------------------------------------------------
if [[ -n "$SHA256_FILE" ]]; then
  EXPECTED_SHA="$(awk 'NR==1 {print tolower($1)}' "$SHA256_FILE")"
  ACTUAL_SHA="$(sha256sum "$INPUT_FILE" | awk '{print tolower($1)}')"
  if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" != "$ACTUAL_SHA" ]]; then
    echo "ERRO: checksum SHA-256 do sidecar divergente para ${INPUT_FILE} (corrupção acidental ou alteração detectada)." >&2
    exit 4
  fi
  echo "[pg-logical-restore] Checksum SHA-256 do sidecar conferido (integridade contra corrupção acidental: ${ACTUAL_SHA})."
fi

# Inspeciona assinatura inicial (magic bytes) sem executar descriptografia
MAGIC_LINE="$(head -c 24 "$INPUT_FILE" 2>/dev/null | tr -d '\000' || true)"
AUTH_SOURCE_DB=""
AUTH_PG_MAJOR=""
AUTH_CREATED_UTC=""
ARCHIVE_TO_RESTORE="$INPUT_FILE"

if [[ -n "$DECRYPT_ENV" ]]; then
  # Rejeita explicitamente formato legado OpenSSL sem autenticação (Salted__)
  if [[ "$MAGIC_LINE" == Salted__* ]]; then
    echo "ERRO: artefato em formato criptografado legado ('Salted__') sem autenticidade criptográfica foi rejeitado por padrão (CRY-01)." >&2
    exit 4
  fi
  if [[ "$MAGIC_LINE" != REWIT-PG-BACKUP-V1$'\n'* ]]; then
    echo "ERRO: cabeçalho de envelope autenticado inválido ou ausente (esperado 'REWIT-PG-BACKUP-V1')." >&2
    exit 4
  fi

  # Localiza exatamente o delimitador `---CIPHERTEXT---` nos primeiros 4 KiB do cabeçalho
  HEADER_PROBE="${WORK_DIR}/header.probe"
  head -c 4096 "$INPUT_FILE" > "$HEADER_PROBE"
  chmod 0600 "$HEADER_PROBE"

  SEP_LINE_NUM="$(LC_ALL=C grep -a -n -m 1 '^---CIPHERTEXT---$' "$HEADER_PROBE" | cut -d: -f1 || true)"
  if [[ -z "$SEP_LINE_NUM" ]] || (( SEP_LINE_NUM < 13 || SEP_LINE_NUM > 32 )); then
    echo "ERRO: delimitador '---CIPHERTEXT---' ausente ou cabeçalho malformado no envelope autenticado." >&2
    exit 4
  fi

  FULL_HEADER="${WORK_DIR}/full_header.txt"
  AUTH_HEADER="${WORK_DIR}/auth_header.txt"
  SEP_FILE="${WORK_DIR}/sep.txt"
  head -n "$SEP_LINE_NUM" "$HEADER_PROBE" > "$FULL_HEADER"
  chmod 0600 "$FULL_HEADER"
  rm -f "$HEADER_PROBE"

  HEADER_TOTAL_BYTES="$(stat -c '%s' "$FULL_HEADER")"
  INPUT_TOTAL_BYTES="$(stat -c '%s' "$INPUT_FILE")"
  if (( HEADER_TOTAL_BYTES >= INPUT_TOTAL_BYTES )); then
    echo "ERRO: envelope truncado (ausência de ciphertext após cabeçalho)." >&2
    exit 4
  fi

  # Parse estrito dos campos do cabeçalho (rejeita campos desconhecidos, duplicados ou ausentes)
  ENV_FMT_VER=""
  ENV_CIPHER=""
  ENV_KDF=""
  ENV_KDF_ITER=""
  ENV_KDF_SALT=""
  ENV_ENC_SALT=""
  ENV_SOURCE_DB=""
  ENV_PG_MAJOR=""
  ENV_CREATED_UTC=""
  ENV_CT_BYTES=""
  ENV_MAC_ALG=""
  ENV_MAC_HEX=""

  : > "$AUTH_HEADER"
  chmod 0600 "$AUTH_HEADER"
  line_idx=0
  saw_mac_hex=0
  while IFS= read -r line; do
    line_idx=$((line_idx + 1))
    if (( line_idx == 1 )); then
      if [[ "$line" != "REWIT-PG-BACKUP-V1" ]]; then
        echo "ERRO: assinatura do envelope inválida na linha 1." >&2
        exit 4
      fi
      printf '%s\n' "$line" >> "$AUTH_HEADER"
      continue
    fi
    if (( line_idx == SEP_LINE_NUM )); then
      if [[ "$line" != "---CIPHERTEXT---" ]]; then
        echo "ERRO: delimitador final do cabeçalho inválido." >&2
        exit 4
      fi
      printf '%s\n' "$line" > "$SEP_FILE"
      chmod 0600 "$SEP_FILE"
      continue
    fi
    if (( saw_mac_hex == 1 )); then
      echo "ERRO: cabeçalho malformado (campos extras após mac_hex)." >&2
      exit 4
    fi
    key="${line%%=*}"
    val="${line#*=}"
    if [[ "$key" == "$line" || -z "$val" ]]; then
      echo "ERRO: linha de cabeçalho malformada no envelope." >&2
      exit 4
    fi
    case "$key" in
      format_version) [[ -z "$ENV_FMT_VER" ]] || { echo "ERRO: campo duplicado format_version." >&2; exit 4; }; ENV_FMT_VER="$val" ;;
      cipher) [[ -z "$ENV_CIPHER" ]] || { echo "ERRO: campo duplicado cipher." >&2; exit 4; }; ENV_CIPHER="$val" ;;
      kdf) [[ -z "$ENV_KDF" ]] || { echo "ERRO: campo duplicado kdf." >&2; exit 4; }; ENV_KDF="$val" ;;
      kdf_iter) [[ -z "$ENV_KDF_ITER" ]] || { echo "ERRO: campo duplicado kdf_iter." >&2; exit 4; }; ENV_KDF_ITER="$val" ;;
      kdf_salt) [[ -z "$ENV_KDF_SALT" ]] || { echo "ERRO: campo duplicado kdf_salt." >&2; exit 4; }; ENV_KDF_SALT="$val" ;;
      enc_salt) [[ -z "$ENV_ENC_SALT" ]] || { echo "ERRO: campo duplicado enc_salt." >&2; exit 4; }; ENV_ENC_SALT="$val" ;;
      source_db) [[ -z "$ENV_SOURCE_DB" ]] || { echo "ERRO: campo duplicado source_db." >&2; exit 4; }; ENV_SOURCE_DB="$val" ;;
      pg_major) [[ -z "$ENV_PG_MAJOR" ]] || { echo "ERRO: campo duplicado pg_major." >&2; exit 4; }; ENV_PG_MAJOR="$val" ;;
      created_utc) [[ -z "$ENV_CREATED_UTC" ]] || { echo "ERRO: campo duplicado created_utc." >&2; exit 4; }; ENV_CREATED_UTC="$val" ;;
      ciphertext_bytes) [[ -z "$ENV_CT_BYTES" ]] || { echo "ERRO: campo duplicado ciphertext_bytes." >&2; exit 4; }; ENV_CT_BYTES="$val" ;;
      mac_alg) [[ -z "$ENV_MAC_ALG" ]] || { echo "ERRO: campo duplicado mac_alg." >&2; exit 4; }; ENV_MAC_ALG="$val" ;;
      mac_hex) [[ -z "$ENV_MAC_HEX" ]] || { echo "ERRO: campo duplicado mac_hex." >&2; exit 4; }; ENV_MAC_HEX="$val"; saw_mac_hex=1 ;;
      *)
        echo "ERRO: campo desconhecido no cabeçalho do envelope: '${key}'." >&2
        exit 4
        ;;
    esac
    if [[ "$key" != "mac_hex" ]]; then
      printf '%s\n' "$line" >> "$AUTH_HEADER"
    fi
  done < "$FULL_HEADER"
  rm -f "$FULL_HEADER"

  # Validação estrita dos parâmetros criptográficos e anti-downgrade
  if [[ "$ENV_FMT_VER" != "1" ]] \
     || [[ "$ENV_CIPHER" != "aes-256-cbc-etm-hmac-sha256" ]] \
     || [[ "$ENV_KDF" != "pbkdf2-hmac-sha256" ]] \
     || [[ "$ENV_MAC_ALG" != "hmac-sha256" ]]; then
    echo "ERRO: algoritmo ou versão do envelope não suportados (version=${ENV_FMT_VER}, cipher=${ENV_CIPHER}, kdf=${ENV_KDF}, mac=${ENV_MAC_ALG})." >&2
    exit 4
  fi
  # Em REWIT-PG-BACKUP-V1, kdf_iter é fixo e literal ('600000') antes de qualquer KDF (FINDING-004):
  # comparação literal evita DoS pré-autenticação e overflow aritmético em Bash.
  if [[ "$ENV_KDF_ITER" != "600000" ]]; then
    echo "ERRO: parâmetro kdf_iter inválido para REWIT-PG-BACKUP-V1 (esperado literal '600000', recebido '${ENV_KDF_ITER}')." >&2
    exit 4
  fi
  if [[ ! "$ENV_KDF_SALT" =~ ^[0-9a-f]{16}$ || ! "$ENV_ENC_SALT" =~ ^[0-9a-f]{16}$ ]]; then
    echo "ERRO: kdf_salt ou enc_salt inválidos no cabeçalho do envelope." >&2
    exit 4
  fi
  if [[ ! "$ENV_MAC_HEX" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERRO: mac_hex inválido no cabeçalho do envelope." >&2
    exit 4
  fi
  if [[ ! "$ENV_SOURCE_DB" =~ ^[A-Za-z0-9_.-]{1,63}$ ]] || ! [[ "$ENV_PG_MAJOR" =~ ^[0-9]+$ ]] || [[ -z "$ENV_CREATED_UTC" ]]; then
    echo "ERRO: metadados obrigatórios (source_db, pg_major, created_utc) ausentes ou inválidos no envelope." >&2
    exit 4
  fi
  if ! [[ "$ENV_CT_BYTES" =~ ^[1-9][0-9]{0,17}$ ]]; then
    echo "ERRO: ciphertext_bytes inválido no envelope: '${ENV_CT_BYTES}'." >&2
    exit 4
  fi

  ACTUAL_CT_BYTES=$((INPUT_TOTAL_BYTES - HEADER_TOTAL_BYTES))
  if (( ACTUAL_CT_BYTES != ENV_CT_BYTES )); then
    echo "ERRO: tamanho real do ciphertext (${ACTUAL_CT_BYTES}) diverge do cabeçalho (${ENV_CT_BYTES}) — arquivo truncado ou adulterado." >&2
    exit 4
  fi

  # Extrai ciphertext bruto em bloco eficiente (tail -c +N, FINDING-005) ANTES de qualquer descriptografia
  CT_FILE="${WORK_DIR}/ciphertext.bin"
  CT_START_BYTE=$((HEADER_TOTAL_BYTES + 1))
  if ! tail -c +"${CT_START_BYTE}" "$INPUT_FILE" > "$CT_FILE"; then
    echo "ERRO: falha ao extrair ciphertext do envelope." >&2
    exit 4
  fi
  chmod 0600 "$CT_FILE"
  EXTRACTED_CT_BYTES="$(stat -c '%s' "$CT_FILE")"
  if [[ "$EXTRACTED_CT_BYTES" != "$ENV_CT_BYTES" ]]; then
    echo "ERRO: tamanho do ciphertext extraído (${EXTRACTED_CT_BYTES}) diverge do cabeçalho (${ENV_CT_BYTES}) — arquivo truncado ou adulterado." >&2
    exit 4
  fi

  # Deriva IKM -> ENC_KEY + MAC_KEY independentes com separação de domínio (zero segredo em argv)
  IKM_HEX="$(openssl enc -aes-256-cbc -pbkdf2 -iter "$ENV_KDF_ITER" -md sha256 \
    -S "$ENV_KDF_SALT" -pass "env:${DECRYPT_ENV}" -P 2>/dev/null \
    | awk -F= '/^key=/{print tolower($2)}')"
  if [[ ! "$IKM_HEX" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERRO: falha na derivação PBKDF2 da chave mestra." >&2
    exit 4
  fi

  IKM_IPAD="${WORK_DIR}/ikm.ipad"
  IKM_OPAD="${WORK_DIR}/ikm.opad"
  ENC_INFO="${WORK_DIR}/enc.info"
  MAC_INFO="${WORK_DIR}/mac.info"
  write_hmac_pads "$IKM_HEX" "$IKM_IPAD" "$IKM_OPAD"
  unset IKM_HEX

  printf 'rewit-pg-backup-v1-enc\001' > "$ENC_INFO"
  printf 'rewit-pg-backup-v1-mac\001' > "$MAC_INFO"
  chmod 0600 "$ENC_INFO" "$MAC_INFO"

  ENC_KEY_HEX="$(hmac_sha256_files "$IKM_IPAD" "$IKM_OPAD" "$ENC_INFO")"
  MAC_KEY_HEX="$(hmac_sha256_files "$IKM_IPAD" "$IKM_OPAD" "$MAC_INFO")"
  rm -f "$IKM_IPAD" "$IKM_OPAD" "$ENC_INFO" "$MAC_INFO"

  # VERIFICAÇÃO INTEGRAL DO HMAC-SHA256 EM TEMPO CONSTANTE ANTES DE DESCRIPTOGRAFAR!
  MAC_IPAD="${WORK_DIR}/mac.ipad"
  MAC_OPAD="${WORK_DIR}/mac.opad"
  write_hmac_pads "$MAC_KEY_HEX" "$MAC_IPAD" "$MAC_OPAD"
  unset MAC_KEY_HEX

  COMPUTED_MAC="$(hmac_sha256_files "$MAC_IPAD" "$MAC_OPAD" "$AUTH_HEADER" "$SEP_FILE" "$CT_FILE")"
  rm -f "$MAC_IPAD" "$MAC_OPAD" "$AUTH_HEADER" "$SEP_FILE"

  if ! const_time_hex64_eq "$COMPUTED_MAC" "$ENV_MAC_HEX"; then
    unset ENC_KEY_HEX
    rm -f "$CT_FILE"
    echo "ERRO: falha na autenticação criptográfica (HMAC-SHA256 divergente — ciphertext/metadados adulterados ou frase-chave incorreta). Descriptografia abortada." >&2
    exit 4
  fi

  AUTH_SOURCE_DB="$ENV_SOURCE_DB"
  AUTH_PG_MAJOR="$ENV_PG_MAJOR"
  AUTH_CREATED_UTC="$ENV_CREATED_UTC"
  echo "[pg-logical-restore] Autenticidade criptográfica verificada (REWIT-PG-BACKUP-V1, HMAC-SHA256 OK, sourceDb=${AUTH_SOURCE_DB}, pgMajor=${AUTH_PG_MAJOR}, createdUtc=${AUTH_CREATED_UTC})."

  # Proteção contra restauração no mesmo nome do banco de origem (RST-01 #5)
  if [[ "${AUTH_SOURCE_DB,,}" == "${DBNAME,,}" ]] && (( ALLOW_SAME_SOURCE_DBNAME == 0 )); then
    unset ENC_KEY_HEX
    rm -f "$CT_FILE"
    echo "ERRO: o database destino ('${DBNAME}') possui o mesmo nome registrado no metadado autenticado de origem ('${AUTH_SOURCE_DB}'). Use um novo database isolado ou informe --allow-same-source-dbname apenas se comprovadamente em instância distinta." >&2
    exit 2
  fi

  # Somente após autenticação MAC aprovada executa descriptografia AES-256-CBC
  DECRYPTED_DUMP="${WORK_DIR}/decrypted.dump"
  if ! _REWIT_ENC_SUBKEY="$ENC_KEY_HEX" openssl enc -d -aes-256-cbc -pbkdf2 -iter 1 -md sha256 \
      -S "$ENV_ENC_SALT" \
      -in "$CT_FILE" \
      -out "$DECRYPTED_DUMP" \
      -pass env:_REWIT_ENC_SUBKEY 2>/dev/null; then
    unset ENC_KEY_HEX
    rm -f "$CT_FILE" "$DECRYPTED_DUMP"
    echo "ERRO: falha ao descriptografar ciphertext após verificação MAC." >&2
    exit 4
  fi
  unset ENC_KEY_HEX
  rm -f "$CT_FILE"
  chmod 0600 "$DECRYPTED_DUMP"
  ARCHIVE_TO_RESTORE="$DECRYPTED_DUMP"
else
  if [[ "$MAGIC_LINE" == REWIT-PG-BACKUP-V1$'\n'* ]]; then
    echo "ERRO: artefato criptografado/autenticado REWIT-PG-BACKUP-V1 exige --decrypt-passphrase-env." >&2
    exit 2
  fi
  if [[ "$MAGIC_LINE" == Salted__* ]]; then
    echo "ERRO: artefato em formato criptografado legado ('Salted__') sem autenticação foi rejeitado (CRY-01)." >&2
    exit 4
  fi
fi

# ------------------------------------------------------------------------------
# 5. Inspeção e validação do TOC antes e depois da filtragem (RST-03)
# ------------------------------------------------------------------------------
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
grep -vE '^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+(EXTENSION[[:space:]]|COMMENT[[:space:]]+-[[:space:]]+EXTENSION[[:space:]]|COMMENT[[:space:]]+-[[:space:]]+SCHEMA[[:space:]]+public[[:space:]]|ACL[[:space:]]+-[[:space:]]+SCHEMA[[:space:]]+public[[:space:]]|TABLE[[:space:]]+DATA[[:space:]]+public[[:space:]]+spatial_ref_sys[[:space:]]|ACL[[:space:]]+public[[:space:]]+TABLE[[:space:]]+spatial_ref_sys[[:space:]])' "$RAW_TOC" >"$FILTERED_TOC" || true

# Validação pós-filtragem obrigatória (RST-03)
FILTERED_ENTRIES="$(grep -cvE '^[[:space:]]*(;|$)' "$FILTERED_TOC" || true)"
if (( FILTERED_ENTRIES == 0 )); then
  echo "ERRO: TOC filtrado está vazio (nenhuma entrada restaurável permaneceu após filtragem)." >&2
  exit 4
fi
if ! grep -qE '^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+TABLE[[:space:]]+public[[:space:]]+flyway_schema_history[[:space:]]' "$FILTERED_TOC" \
   || ! grep -qE '^[0-9]+;[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+TABLE[[:space:]]+DATA[[:space:]]+public[[:space:]]+flyway_schema_history[[:space:]]' "$FILTERED_TOC"; then
  echo "ERRO: TOC filtrado não contém as entradas obrigatórias de definição e dados de public.flyway_schema_history." >&2
  exit 4
fi

# ------------------------------------------------------------------------------
# 6. Validação da role efetiva e identidade do destino (RST-01 / RST-02)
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

# Consulta canônica de identidade e menor privilégio alinhada ao RewitMigrationRunner
ROLE_AUDIT="$(psql_query "
SELECT
    session_user::text,
    current_user::text,
    current_database()::text,
    r.rolsuper,
    r.rolcreaterole,
    r.rolcreatedb,
    r.rolreplication,
    r.rolbypassrls,
    pg_catalog.has_database_privilege(current_user, current_database(), 'CONNECT'),
    pg_catalog.has_schema_privilege(current_user, 'public', 'USAGE'),
    pg_catalog.has_schema_privilege(current_user, 'public', 'CREATE'),
    (
        SELECT COUNT(*)
        FROM pg_catalog.pg_roles g
        WHERE g.oid <> r.oid
          AND pg_catalog.pg_has_role(r.oid, g.oid, 'MEMBER')
          AND (
              g.rolsuper
              OR g.rolcreaterole
              OR g.rolcreatedb
              OR g.rolreplication
              OR g.rolbypassrls
              OR g.rolname IN (
                  'pg_execute_server_program',
                  'pg_read_server_files',
                  'pg_write_server_files',
                  'pg_read_all_data',
                  'pg_write_all_data',
                  'pg_read_all_settings',
                  'pg_read_all_stats',
                  'pg_stat_scan_tables',
                  'pg_monitor',
                  'pg_signal_backend',
                  'pg_signal_autovacuum_worker',
                  'pg_checkpoint',
                  'pg_create_subscription',
                  'pg_maintain',
                  'pg_use_reserved_connections',
                  'rewit_app',
                  'rewit_media',
                  'rewit_mod'
              )
          )
    ),
    (
        SELECT COALESCE(string_agg(g.rolname, ', ' ORDER BY g.rolname), '')
        FROM pg_catalog.pg_roles g
        WHERE g.oid <> r.oid
          AND pg_catalog.pg_has_role(r.oid, g.oid, 'MEMBER')
          AND (
              g.rolsuper
              OR g.rolcreaterole
              OR g.rolcreatedb
              OR g.rolreplication
              OR g.rolbypassrls
              OR g.rolname IN (
                  'pg_execute_server_program',
                  'pg_read_server_files',
                  'pg_write_server_files',
                  'pg_read_all_data',
                  'pg_write_all_data',
                  'pg_read_all_settings',
                  'pg_read_all_stats',
                  'pg_stat_scan_tables',
                  'pg_monitor',
                  'pg_signal_backend',
                  'pg_signal_autovacuum_worker',
                  'pg_checkpoint',
                  'pg_create_subscription',
                  'pg_maintain',
                  'pg_use_reserved_connections',
                  'rewit_app',
                  'rewit_media',
                  'rewit_mod'
              )
          )
    )
FROM pg_catalog.pg_roles r
WHERE r.rolname = current_user
")"

IFS='|' read -r SESS_USER CURR_USER LIVE_DB ROL_SUPER ROL_CREATEROLE ROL_CREATEDB ROL_REPL ROL_BYPASSRLS CAN_CONN CAN_USE_PUB CAN_CREATE_PUB PRIV_MEM_CNT PRIV_MEM_LIST <<< "$ROLE_AUDIT"

if [[ -z "$LIVE_DB" ]]; then
  echo "ERRO: não foi possível confirmar a identidade da conexão em pg_catalog.pg_roles." >&2
  exit 3
fi

# Confirmação efetiva contra current_database() retornado pelo servidor (RST-01 #3)
if [[ "$LIVE_DB" != "$DBNAME" ]] || [[ "$LIVE_DB" != "$CONFIRM_TARGET_DBNAME" ]]; then
  echo "ERRO: current_database() efetivo ('${LIVE_DB}') diverge da confirmação obrigatória ('${CONFIRM_TARGET_DBNAME}')." >&2
  exit 2
fi
if is_blocked_dbname "$LIVE_DB"; then
  echo "ERRO: current_database() efetivo ('${LIVE_DB}') pertence à lista bloqueada." >&2
  exit 2
fi

PRIV_ERRORS=()
if [[ "$SESS_USER" != "$USER_NAME" || "$CURR_USER" != "$USER_NAME" ]]; then
  PRIV_ERRORS+=("session_user='${SESS_USER}'/current_user='${CURR_USER}' divergem de --user '${USER_NAME}'")
fi
case "${CURR_USER,,}" in
  postgres|rewit_app|rewit_media|rewit_mod)
    PRIV_ERRORS+=("role efetiva proibida para restore: '${CURR_USER}'")
    ;;
esac
[[ "$ROL_SUPER" == "t" ]] && PRIV_ERRORS+=("atributo proibido SUPERUSER ativo")
[[ "$ROL_CREATEROLE" == "t" ]] && PRIV_ERRORS+=("atributo proibido CREATEROLE ativo")
[[ "$ROL_CREATEDB" == "t" ]] && PRIV_ERRORS+=("atributo proibido CREATEDB ativo")
[[ "$ROL_REPL" == "t" ]] && PRIV_ERRORS+=("atributo proibido REPLICATION ativo")
[[ "$ROL_BYPASSRLS" == "t" ]] && PRIV_ERRORS+=("atributo proibido BYPASSRLS ativo")
if [[ -n "$PRIV_MEM_CNT" ]] && (( PRIV_MEM_CNT > 0 )); then
  PRIV_ERRORS+=("membership direta ou transitiva em role privilegiada/proibida: ${PRIV_MEM_LIST} (${PRIV_MEM_CNT})")
fi
[[ "$CAN_CONN" != "t" ]] && PRIV_ERRORS+=("sem privilégio CONNECT em '${LIVE_DB}'")
[[ "$CAN_USE_PUB" != "t" || "$CAN_CREATE_PUB" != "t" ]] && PRIV_ERRORS+=("exige privilégios USAGE e CREATE em public")

if (( ${#PRIV_ERRORS[@]} > 0 )); then
  echo "ERRO: identidade ou privilégios da role de restore '${USER_NAME}' recusados (fail-closed, RST-02):" >&2
  for err_item in "${PRIV_ERRORS[@]}"; do
    echo "  - ${err_item}" >&2
  done
  exit 3
fi

# ------------------------------------------------------------------------------
# 7. Aquisição persistente do advisory lock compartilhado com RewitMigrationRunner
# ------------------------------------------------------------------------------
acquire_advisory_lock() {
  local fifo_in="${WORK_DIR}/lock.in"
  local fifo_out="${WORK_DIR}/lock.out"
  mkfifo -m 0600 "$fifo_in" "$fifo_out"

  psql -X -q -At -v ON_ERROR_STOP=1 --no-password \
    -h "$HOST" -p "$PORT" -U "$USER_NAME" -d "$DBNAME" \
    <"$fifo_in" >"$fifo_out" 2>"${WORK_DIR}/lock.err" &
  LOCK_PSQL_PID=$!

  exec 7>"$fifo_in"
  exec 8<"$fifo_out"
  LOCK_FDS_OPEN=1

  local deadline=$(( $(date +%s) + LOCK_TIMEOUT_SECONDS ))
  local waited_logged=0
  local lock_res=""

  while true; do
    if ! kill -0 "$LOCK_PSQL_PID" 2>/dev/null; then
      echo "ERRO: sessão dedicada do advisory lock encerrou inesperadamente antes da aquisição." >&2
      cat "${WORK_DIR}/lock.err" >&2 || true
      return 4
    fi

    printf 'SELECT pg_catalog.pg_try_advisory_lock(%s);\n' "$MIGRATION_ADVISORY_LOCK_KEY" >&7 || {
      echo "ERRO: falha ao enviar solicitação de advisory lock para sessão dedicada." >&2
      return 4
    }

    lock_res=""
    if ! IFS= read -r -t 15 lock_res <&8; then
      echo "ERRO: sem resposta da sessão dedicada do advisory lock." >&2
      cat "${WORK_DIR}/lock.err" >&2 || true
      return 4
    fi

    if [[ "$lock_res" == "t" ]]; then
      LOCK_ACQUIRED=1
      if (( waited_logged == 1 )); then
        echo "[pg-logical-restore] Advisory lock compartilhado (RWTMIGR1=${MIGRATION_ADVISORY_LOCK_KEY}) adquirido após espera."
      fi
      return 0
    fi

    if (( $(date +%s) >= deadline )); then
      echo "ERRO: timeout após ${LOCK_TIMEOUT_SECONDS}s ao aguardar advisory lock compartilhado (RWTMIGR1=${MIGRATION_ADVISORY_LOCK_KEY}) em '${DBNAME}' (outro restore ou RewitMigrationRunner em execução)." >&2
      return 5
    fi

    if (( waited_logged == 0 )); then
      waited_logged=1
      echo "[pg-logical-restore] Outra operação detém o advisory lock compartilhado em '${DBNAME}'; aguardando até ${LOCK_TIMEOUT_SECONDS}s..."
    fi
    sleep 0.25
  done
}

lock_rc=0
acquire_advisory_lock || lock_rc=$?
if (( lock_rc != 0 )); then
  exit "$lock_rc"
fi

# ------------------------------------------------------------------------------
# 8. Checagem abrangente de banco vazio e pré-condições (SOB ADVISORY LOCK!)
# ------------------------------------------------------------------------------
# Garante que a sessão detentora do lock ainda está viva antes de validar/restaurar
if ! kill -0 "$LOCK_PSQL_PID" 2>/dev/null; then
  echo "ERRO: sessão detentora do advisory lock caiu antes da validação final do destino." >&2
  exit 4
fi

# Verifica que o database destino contém APENAS o schema `public` + objetos
# pertencentes às 5 extensões pré-instaladas (`pg_depend.deptype = 'e'`).
EMPTY_AUDIT="$(psql_query "
WITH allowed_ext AS (
    SELECT e.oid, e.extname
    FROM pg_catalog.pg_extension e
    WHERE e.extname IN ('uuid-ossp','postgis','pg_trgm','pgcrypto','unaccent','plpgsql')
),
extra_schemas AS (
    SELECT n.nspname AS obj_name
    FROM pg_catalog.pg_namespace n
    WHERE n.nspname NOT IN ('public', 'pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg\_toast%'
      AND n.nspname NOT LIKE 'pg\_temp\_%'
      AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_depend d
          JOIN allowed_ext e ON e.oid = d.refobjid
          WHERE d.classid = 'pg_catalog.pg_namespace'::regclass
            AND d.objid = n.oid
            AND d.deptype = 'e'
      )
),
user_relations AS (
    SELECT n.nspname || '.' || c.relname || '(' || c.relkind::text || ')' AS obj_name
    FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg\_toast%'
      AND n.nspname NOT LIKE 'pg\_temp\_%'
      AND c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f')
      AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_depend d
          JOIN allowed_ext e ON e.oid = d.refobjid
          WHERE d.classid = 'pg_catalog.pg_class'::regclass
            AND d.objid = c.oid
            AND d.deptype = 'e'
      )
),
user_procs AS (
    SELECT n.nspname || '.' || p.proname AS obj_name
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg\_toast%'
      AND n.nspname NOT LIKE 'pg\_temp\_%'
      AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_depend d
          JOIN allowed_ext e ON e.oid = d.refobjid
          WHERE d.classid = 'pg_catalog.pg_proc'::regclass
            AND d.objid = p.oid
            AND d.deptype = 'e'
      )
),
user_types AS (
    SELECT n.nspname || '.' || t.typname AS obj_name
    FROM pg_catalog.pg_type t
    JOIN pg_catalog.pg_namespace n ON n.oid = t.typnamespace
    LEFT JOIN pg_catalog.pg_class c ON c.oid = t.typrelid
    WHERE n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg\_toast%'
      AND n.nspname NOT LIKE 'pg\_temp\_%'
      AND (
          t.typtype IN ('d', 'e', 'r', 'm')
          OR (t.typtype = 'c' AND COALESCE(c.relkind, '') = 'c')
      )
      AND NOT EXISTS (
          SELECT 1 FROM pg_catalog.pg_depend d
          JOIN allowed_ext e ON e.oid = d.refobjid
          WHERE d.classid = 'pg_catalog.pg_type'::regclass
            AND d.objid = t.oid
            AND d.deptype = 'e'
      )
),
unexpected_ext AS (
    SELECT e.extname AS obj_name
    FROM pg_catalog.pg_extension e
    WHERE e.extname NOT IN ('uuid-ossp','postgis','pg_trgm','pgcrypto','unaccent','plpgsql')
)
SELECT
    (SELECT COUNT(*) FROM extra_schemas),
    (SELECT COUNT(*) FROM user_relations),
    (SELECT COUNT(*) FROM user_procs),
    (SELECT COUNT(*) FROM user_types),
    (SELECT COUNT(*) FROM unexpected_ext),
    (SELECT COALESCE(string_agg(obj_name, ', '), '') FROM (
        SELECT 'schema:' || obj_name AS obj_name FROM extra_schemas
        UNION ALL SELECT 'rel:' || obj_name FROM user_relations
        UNION ALL SELECT 'fn:' || obj_name FROM user_procs
        UNION ALL SELECT 'type:' || obj_name FROM user_types
        UNION ALL SELECT 'ext:' || obj_name FROM unexpected_ext
        LIMIT 10
    ) s)
")"

IFS='|' read -r EXTRA_SCHEMAS USER_RELS USER_PROCS USER_TYPES UNEXPECTED_EXTS OFFENDING_SAMPLE <<< "$EMPTY_AUDIT"
if (( EXTRA_SCHEMAS > 0 || USER_RELS > 0 || USER_PROCS > 0 || USER_TYPES > 0 || UNEXPECTED_EXTS > 0 )); then
  echo "ERRO: database destino '${DBNAME}' NÃO está limpo (schemas=${EXTRA_SCHEMAS}, relations=${USER_RELS}, funcoes=${USER_PROCS}, tipos=${USER_TYPES}, extensoes_inesperadas=${UNEXPECTED_EXTS}; amostra: ${OFFENDING_SAMPLE}). Restauração recusada (fail-closed)." >&2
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
# 9. Restauração atômica sob lock (sem --clean, sem --no-acl, com --no-owner)
# ------------------------------------------------------------------------------
echo "[pg-logical-restore] Iniciando restauração sob advisory lock em destino isolado vazio (host=${HOST}, porta=${PORT}, db=${DBNAME}, user=${USER_NAME}, sslmode=${EFFECTIVE_SSLMODE}, tocEntries=${FILTERED_ENTRIES})."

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
# 10. Validações obrigatórias pós-restauração (fail-closed, ainda sob lock)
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

release_advisory_lock

echo "[pg-logical-restore] Restauração concluída e validada em '${DBNAME}': versaoAtual=V${LATEST_VERSION}, totalAplicadas=${APPLIED_COUNT}, falhasHistorico=${FAILED_COUNT}, postgis='${POSTGIS_VER}', rewit_assert_runtime_privileges=OK."
