#!/usr/bin/env bash
# ==============================================================================
# REWIT - BACKUP LÓGICO AUTENTICADO POSTGRESQL (pg_dump -Fc) (F2-DEPLOY-04.1)
# ==============================================================================
# Gera um snapshot lógico consistente (REPEATABLE READ) em formato custom do
# PostgreSQL (`pg_dump -Fc`), verifica integridade do TOC (`pg_restore --list`),
# protege o artefato com criptografia autenticada Encrypt-then-MAC versionada
# (`REWIT-PG-BACKUP-V1`: PBKDF2-HMAC-SHA256 600k -> chaves independentes com
# separação de domínio -> AES-256-CBC + HMAC-SHA256 sobre cabeçalho/metadados +
# ciphertext) e gera sidecar `.sha256` opcional para detecção de corrupção
# acidental (jamais usado como substituto de autenticidade).
#
# Garantias de segurança (fail-closed — CRY-01 / BKP-01 / DRL-01):
#   - Verificações de segurança de caminho, symlinks e repo Git executam ANTES
#     da validação de dependências PostgreSQL.
#   - Jamais grava artefatos ou sidecars dentro de qualquer worktree/repo Git
#     (verificação via `git` e caminhamento ancestral de `.git`).
#   - Detecta e recusa arquivos existentes e symlinks (inclusive quebrados: -e || -L).
#   - Cria temporários no mesmo filesystem do destino (`OUT_DIR` / `SHA_DIR`),
#     com `umask 077`, diretórios `0700` e artefatos `0600`.
#   - Publicação atômica sem sobrescrita usando `ln` (link(2)) + verificação de
#     inode (`-ef`) + limpeza garantida em `EXIT`, `HUP`, `INT` e `TERM`.
#   - Zero credenciais ou chaves em `argv`, logs ou mensagens de erro.
#   - Exige TLS estrito (`PGSSLMODE=verify-full`) por padrão.
#   - Verifica compatibilidade de versão principal (`pg_dump >= servidor`).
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
  PGPASSWORD="<segredo>" REWIT_BACKUP_ENC_KEY="<passphrase>" \
    ./scripts/deploy/pg-logical-backup.sh \
      --host <host> \
      --dbname <database> \
      --user <role_backup_ou_migrator> \
      --output <caminho_fora_do_git> \
      --encrypt-passphrase-env REWIT_BACKUP_ENC_KEY \
      [opções]

Opções:
  --host <host>                     Host do servidor PostgreSQL (obrigatório).
  --port <porta>                    Porta TCP (padrão: 5432).
  --dbname <db>                     Nome do database alvo (obrigatório).
  --user <role>                     Role PostgreSQL de leitura/backup (obrigatório; recusa roles runtime).
  --output <arquivo>                Caminho final do artefato fora de qualquer repo Git (obrigatório).
  --sha256-output <arquivo>         Caminho do sidecar SHA-256 de integridade acidental (padrão: <output>.sha256).
  --sslrootcert <arquivo>           Certificado CA para verificação TLS verify-full.
  --compress <0..9>                 Nível de compressão do formato custom (padrão: 6).
  --encrypt-passphrase-env <VAR>    Nome da variável de ambiente com a frase-chave (>= 16 chars)
                                    para envelope autenticado REWIT-PG-BACKUP-V1 (Encrypt-then-MAC:
                                    PBKDF2 600k + chaves separadas + AES-256-CBC + HMAC-SHA256).
                                    Nunca passe o valor na CLI.
  --allow-insecure-lab-tls          Exclusivo de laboratório descartável (recusa bancos persistentes).
  -h, --help                        Exibe esta ajuda e encerra com código 0.

Códigos de saída:
  0  Backup lógico gerado, validado e publicado atomicamente com sucesso.
  2  Configuração, role, caminho, symlink, repo Git ou destino inválido (fail-closed).
  3  Incompatibilidade de versão principal (`pg_dump < servidor`).
  4  Falha de dump, validação TOC, cifra, MAC ou publicação atômica.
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

# ------------------------------------------------------------------------------
# 1. Validações de configuração, identidade e caminhos (ANTES de exigir pg_dump)
# ------------------------------------------------------------------------------
if [[ -z "$HOST" || -z "$DBNAME" || -z "$USER_NAME" || -z "$OUTPUT_FILE" ]]; then
  echo "ERRO: informe --host, --dbname, --user e --output." >&2
  exit 2
fi

# Impede injeção de quebras de linha ou caracteres de controle nos metadados autenticados
if ! [[ "$DBNAME" =~ ^[A-Za-z0-9_.-]{1,63}$ ]]; then
  echo "ERRO: nome de database inválido em --dbname: '${DBNAME}'." >&2
  exit 2
fi

case "${USER_NAME,,}" in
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
  case "${DBNAME,,}" in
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

if [[ "$OUTPUT_FILE" == "$SHA256_FILE" ]]; then
  echo "ERRO: --output e --sha256-output não podem apontar para o mesmo caminho." >&2
  exit 2
fi

# Rejeita destino já existente OU symlink (inclusive symlink quebrado: -e || -L)
reject_existing_or_symlink() {
  local path="$1"
  local label="$2"
  if [[ -L "$path" ]]; then
    echo "ERRO: destino de ${label} é um symlink (ativo ou quebrado) e foi recusado: ${path}" >&2
    exit 2
  fi
  if [[ -e "$path" ]]; then
    echo "ERRO: arquivo de destino de ${label} já existe e não será sobrescrito: ${path}" >&2
    exit 2
  fi
}

reject_existing_or_symlink "$OUTPUT_FILE" "artefato de backup"
reject_existing_or_symlink "$SHA256_FILE" "sidecar SHA-256"

OUT_DIR="$(dirname "$OUTPUT_FILE")"
SHA_DIR="$(dirname "$SHA256_FILE")"

# Rejeita diretório destino que seja symlink antes de criar/gravar
if [[ -L "$OUT_DIR" ]]; then
  echo "ERRO: diretório de destino do backup não pode ser symlink: ${OUT_DIR}" >&2
  exit 2
fi
if [[ -L "$SHA_DIR" ]]; then
  echo "ERRO: diretório de destino do sidecar SHA-256 não pode ser symlink: ${SHA_DIR}" >&2
  exit 2
fi

# Bloqueio absoluto contra gravação dentro de qualquer worktree/repositório Git
# (funciona mesmo antes de mkdir e mesmo sem binário `git` instalado).
check_path_not_in_git_repo() {
  local dir_path="$1"
  local label="$2"

  # 1. Encontra o ancestral existente mais próximo para inspeção antes de criar subdiretórios
  local probe="$dir_path"
  while [[ ! -e "$probe" && "$probe" != "/" && "$probe" != "." ]]; do
    probe="$(dirname "$probe")"
  done
  local resolved_dir
  resolved_dir="$(cd "$probe" 2>/dev/null && pwd -P)" || {
    echo "ERRO: diretório pai inacessível para ${label}: ${dir_path}" >&2
    exit 2
  }

  if command -v git >/dev/null 2>&1 && git -C "$resolved_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "ERRO: proibido gravar ${label} dentro de um repositório Git (${resolved_dir}). Use diretório externo seguro." >&2
    exit 2
  fi

  local cur="$resolved_dir"
  while true; do
    if [[ -e "${cur}/.git" || -L "${cur}/.git" ]]; then
      echo "ERRO: proibido gravar ${label} dentro de um repositório Git (${cur}). Use diretório externo seguro." >&2
      exit 2
    fi
    if [[ "$cur" == "/" ]]; then
      break
    fi
    cur="$(dirname "$cur")"
  done
}

check_path_not_in_git_repo "$OUT_DIR" "artefato de backup"
check_path_not_in_git_repo "$SHA_DIR" "checksum de backup"

# Rejeita diretórios world-writable sem sticky bit (inseguros contra ataques de symlink)
validate_dir_safety() {
  local dir_path="$1"
  local label="$2"
  mkdir -p "$dir_path"
  if [[ -L "$dir_path" || ! -d "$dir_path" ]]; then
    echo "ERRO: diretório de destino de ${label} inválido ou symlink: ${dir_path}" >&2
    exit 2
  fi
  local mode_oct
  mode_oct="$(stat -c '%a' "$dir_path" 2>/dev/null || true)"
  if [[ -n "$mode_oct" ]]; then
    local perms=$((8#${mode_oct}))
    # World-writable (0002) sem sticky bit (01000) é inseguro
    if (( (perms & 0002) != 0 && (perms & 01000) == 0 )); then
      echo "ERRO: diretório de destino de ${label} é world-writable sem sticky bit (${mode_oct}): ${dir_path}" >&2
      exit 2
    fi
  fi
}

validate_dir_safety "$OUT_DIR" "artefato de backup"
validate_dir_safety "$SHA_DIR" "sidecar SHA-256"

# Revalida contra repo Git após criação e resolução física definitiva
check_path_not_in_git_repo "$OUT_DIR" "artefato de backup"
check_path_not_in_git_repo "$SHA_DIR" "checksum de backup"

# ------------------------------------------------------------------------------
# 2. Validação de dependências externas (após verificações de caminho/segurança)
# ------------------------------------------------------------------------------
for dep in pg_dump pg_restore psql sha256sum stat; do
  command -v "$dep" >/dev/null 2>&1 || { echo "ERRO: dependência obrigatória ausente: ${dep}" >&2; exit 2; }
done
if [[ -n "$ENCRYPT_ENV" ]]; then
  command -v openssl >/dev/null 2>&1 || { echo "ERRO: openssl obrigatório quando --encrypt-passphrase-env é utilizado." >&2; exit 2; }
fi

# ------------------------------------------------------------------------------
# 3. Área temporária no MESMO filesystem do destino + traps seguros de sinais
# ------------------------------------------------------------------------------
WORK_DIR="$(mktemp -d "${OUT_DIR}/.rewit-pg-backup.XXXXXX")"
chmod 0700 "$WORK_DIR"
SHA_TMP_DIR=""
if [[ "$SHA_DIR" != "$OUT_DIR" ]]; then
  SHA_TMP_DIR="$(mktemp -d "${SHA_DIR}/.rewit-pg-sha.XXXXXX")"
  chmod 0700 "$SHA_TMP_DIR"
else
  SHA_TMP_DIR="$WORK_DIR"
fi

PUBLISHED_OUTPUT=0
PUBLISHED_SHA=0
PUBLICATION_COMMITTED=0

cleanup() {
  local exit_rc=$?
  # Se não concluímos a publicação integral, remove eventual arquivo publicado parcialmente
  if (( PUBLICATION_COMMITTED == 0 )); then
    if (( PUBLISHED_SHA == 1 )) && [[ -f "$SHA256_FILE" && ! -L "$SHA256_FILE" ]]; then
      rm -f "$SHA256_FILE" || true
    fi
    if (( PUBLISHED_OUTPUT == 1 )) && [[ -f "$OUTPUT_FILE" && ! -L "$OUTPUT_FILE" ]]; then
      rm -f "$OUTPUT_FILE" || true
    fi
  fi
  rm -rf "$WORK_DIR" || true
  if [[ -n "$SHA_TMP_DIR" && "$SHA_TMP_DIR" != "$WORK_DIR" ]]; then
    rm -rf "$SHA_TMP_DIR" || true
  fi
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
# 4. Primitivas RFC 2104 HMAC-SHA256 sem chave em argv (arquivos 0600 em 0700)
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

# ------------------------------------------------------------------------------
# 5. Compatibilidade cliente/servidor e execução do snapshot lógico consistente
# ------------------------------------------------------------------------------
export PGSSLMODE="$EFFECTIVE_SSLMODE"
if [[ -n "$SSLROOTCERT" ]]; then
  export PGSSLROOTCERT="$SSLROOTCERT"
fi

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
CREATED_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "[pg-logical-backup] Iniciando snapshot lógico consistente (host=${HOST}, porta=${PORT}, db=${DBNAME}, user=${USER_NAME}, sslmode=${EFFECTIVE_SSLMODE}, pg_dump=${CLIENT_MAJOR}, server=${SERVER_MAJOR})."

if ! pg_dump \
  --host="$HOST" \
  --port="$PORT" \
  --username="$USER_NAME" \
  --dbname="$DBNAME" \
  --no-password \
  --format=custom \
  --compress="$COMPRESS" \
  --encoding=UTF8 \
  --file="$RAW_DUMP"; then
  echo "ERRO: pg_dump falhou ao extrair snapshot lógico de '${DBNAME}'." >&2
  exit 4
fi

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
if (( TOC_ENTRIES == 0 )); then
  echo "ERRO: TOC do backup gerado não contém entradas restauráveis." >&2
  exit 4
fi

# ------------------------------------------------------------------------------
# 6. Envelope autenticado REWIT-PG-BACKUP-V1 (CRY-01: Encrypt-then-MAC)
# ------------------------------------------------------------------------------
if [[ -n "$ENCRYPT_ENV" ]]; then
  KDF_ITER=600000
  KDF_SALT="$(openssl rand -hex 8)"
  ENC_SALT="$(openssl rand -hex 8)"

  # Derivação PBKDF2-HMAC-SHA256 (600.000 iterações) lendo passphrase via env: (zero segredo em argv)
  IKM_HEX="$(openssl enc -aes-256-cbc -pbkdf2 -iter "$KDF_ITER" -md sha256 \
    -S "$KDF_SALT" -pass "env:${ENCRYPT_ENV}" -P 2>/dev/null \
    | awk -F= '/^key=/{print tolower($2)}')"
  if [[ ! "$IKM_HEX" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERRO: falha na derivação PBKDF2 da chave mestra do backup." >&2
    exit 4
  fi

  # Separação de domínio (HKDF-Expand sobre IKM): chaves independentes para cifra e autenticação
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

  if [[ ! "$ENC_KEY_HEX" =~ ^[0-9a-f]{64}$ || ! "$MAC_KEY_HEX" =~ ^[0-9a-f]{64}$ || "$ENC_KEY_HEX" == "$MAC_KEY_HEX" ]]; then
    unset ENC_KEY_HEX MAC_KEY_HEX
    echo "ERRO: falha na derivação de chaves independentes de cifra e MAC." >&2
    exit 4
  fi

  # Cifragem AES-256-CBC usando ENC_KEY independente via env: (zero chave em argv)
  CT_FILE="${WORK_DIR}/ciphertext.bin"
  if ! _REWIT_ENC_SUBKEY="$ENC_KEY_HEX" openssl enc -aes-256-cbc -pbkdf2 -iter 1 -md sha256 \
      -S "$ENC_SALT" \
      -in "$RAW_DUMP" \
      -out "$CT_FILE" \
      -pass env:_REWIT_ENC_SUBKEY; then
    unset ENC_KEY_HEX MAC_KEY_HEX
    echo "ERRO: falha ao cifrar o artefato de backup." >&2
    exit 4
  fi
  unset ENC_KEY_HEX
  chmod 0600 "$CT_FILE"
  # Remove imediatamente o dump em texto claro assim que a cifragem conclui
  rm -f "$RAW_DUMP"

  CT_BYTES="$(stat -c '%s' "$CT_FILE")"
  HEADER_FILE="${WORK_DIR}/header.txt"
  SEP_FILE="${WORK_DIR}/sep.txt"
  cat > "$HEADER_FILE" <<EOF
REWIT-PG-BACKUP-V1
format_version=1
cipher=aes-256-cbc-etm-hmac-sha256
kdf=pbkdf2-hmac-sha256
kdf_iter=${KDF_ITER}
kdf_salt=${KDF_SALT}
enc_salt=${ENC_SALT}
source_db=${DBNAME}
pg_major=${SERVER_MAJOR}
created_utc=${CREATED_UTC}
ciphertext_bytes=${CT_BYTES}
mac_alg=hmac-sha256
EOF
  printf '%s\n' '---CIPHERTEXT---' > "$SEP_FILE"
  chmod 0600 "$HEADER_FILE" "$SEP_FILE"

  # Autentica TODOS os metadados + separador + ciphertext completo (Encrypt-then-MAC)
  MAC_IPAD="${WORK_DIR}/mac.ipad"
  MAC_OPAD="${WORK_DIR}/mac.opad"
  write_hmac_pads "$MAC_KEY_HEX" "$MAC_IPAD" "$MAC_OPAD"
  unset MAC_KEY_HEX

  MAC_HEX="$(hmac_sha256_files "$MAC_IPAD" "$MAC_OPAD" "$HEADER_FILE" "$SEP_FILE" "$CT_FILE")"
  rm -f "$MAC_IPAD" "$MAC_OPAD"

  if [[ ! "$MAC_HEX" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERRO: falha ao calcular tag HMAC-SHA256 do backup." >&2
    exit 4
  fi

  {
    cat "$HEADER_FILE"
    printf 'mac_hex=%s\n' "$MAC_HEX"
    cat "$SEP_FILE"
    cat "$CT_FILE"
  } > "$FINAL_STAGED"
  chmod 0600 "$FINAL_STAGED"
  rm -f "$HEADER_FILE" "$SEP_FILE" "$CT_FILE"
  CRYPTO_STATUS="REWIT-PG-BACKUP-V1(AES-256-CBC+HMAC-SHA256-EtM)"
else
  echo "[pg-logical-backup] AVISO: artefato sem envelope autenticado local; em produção utilize --encrypt-passphrase-env (REWIT-PG-BACKUP-V1) além de KMS no storage externo." >&2
  mv "$RAW_DUMP" "$FINAL_STAGED"
  chmod 0600 "$FINAL_STAGED"
  CRYPTO_STATUS="SEM_ENVELOPE_LOCAL(KMS_EXTERNO_OBRIGATORIO)"
fi

# Calcula sidecar SHA-256 (apenas integridade contra corrupção acidental, nunca autenticação)
OUT_BASE="$(basename "$OUTPUT_FILE")"
ARTIFACT_SHA256="$(sha256sum "$FINAL_STAGED" | awk '{print $1}')"
SHA_STAGED="${SHA_TMP_DIR}/artifact.sha256"
printf '%s  %s\n' "$ARTIFACT_SHA256" "$OUT_BASE" > "$SHA_STAGED"
chmod 0600 "$SHA_STAGED"
ARTIFACT_BYTES="$(stat -c '%s' "$FINAL_STAGED")"

# ------------------------------------------------------------------------------
# 7. Publicação atômica sem sobrescrita (link(2) + verificação explícita de inode)
# ------------------------------------------------------------------------------
publish_atomic_no_clobber() {
  local staged="$1"
  local target="$2"
  local label="$3"

  if [[ -L "$target" ]]; then
    echo "ERRO: destino de ${label} é symlink e não será sobrescrito: ${target}" >&2
    return 1
  fi
  if [[ -e "$target" ]]; then
    echo "ERRO: destino de ${label} já existe e não será sobrescrito: ${target}" >&2
    return 1
  fi

  # `ln -T --` invoca link(2) no mesmo filesystem sem tratar destino como diretório:
  # falha atomicamente (EEXIST) se outra execução concorrente, diretório ou symlink
  # ocupar `target` antes desta chamada.
  if ! ln -T -- "$staged" "$target" 2>/dev/null; then
    echo "ERRO: falha na publicação atômica sem sobrescrita de ${label} em ${target} (destino já existente, diretório concorrente, corrida concorrente ou symlink)." >&2
    return 1
  fi

  # Confirma explicitamente que `target` não é symlink e compartilha o mesmo inode de `staged`
  if [[ -L "$target" ]] || [[ ! "$staged" -ef "$target" ]]; then
    echo "ERRO: verificação pós-publicação falhou para ${label} em ${target} (inode divergente)." >&2
    return 1
  fi

  rm -f "$staged"
  chmod 0600 "$target"
  return 0
}

if ! publish_atomic_no_clobber "$FINAL_STAGED" "$OUTPUT_FILE" "artefato de backup"; then
  exit 4
fi
PUBLISHED_OUTPUT=1

if ! publish_atomic_no_clobber "$SHA_STAGED" "$SHA256_FILE" "sidecar SHA-256"; then
  # cleanup() removerá OUTPUT_FILE publicado nesta execução pois PUBLICATION_COMMITTED=0
  exit 4
fi
PUBLISHED_SHA=1
PUBLICATION_COMMITTED=1

echo "[pg-logical-backup] Backup concluído com sucesso: arquivo=${OUTPUT_FILE}, bytes=${ARTIFACT_BYTES}, tocEntries=${TOC_ENTRIES}, formato=${CRYPTO_STATUS}, sourceDb=${DBNAME}, pgMajor=${SERVER_MAJOR}, createdUtc=${CREATED_UTC}, sha256=${ARTIFACT_SHA256}."
