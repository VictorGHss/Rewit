# Backup, Restauração e Recuperação PostgreSQL (F2-DEPLOY-04.1)

Este documento estabelece o contrato técnico, o runbook operacional, os controles de segurança criptográfica e as propostas de RPO/RTO para backup, restauração e recuperação do PostgreSQL do **Rewit**. Ele complementa [overview.md](overview.md) (seções `5.9`, `5.10` e `5.11`) e serve como base auditável antes da escolha do provedor cloud de produção.

---

## 0. Delimitação de Escopo (Estado Real do Repositório)

Para evitar qualquer ambiguidade operacional, o estado atual separa explicitamente o que está implementado e comprovado do que ainda depende de infraestrutura externa e decisões do mantenedor:

| Classificação | Escopo real |
| :--- | :--- |
| **Implementado e testado no repositório** | Script fail-closed de backup lógico autenticado [`scripts/deploy/pg-logical-backup.sh`](../../scripts/deploy/pg-logical-backup.sh) (envelope versionado `REWIT-PG-BACKUP-V1` Encrypt-then-MAC); script fail-closed de restore não destrutivo [`scripts/deploy/pg-logical-restore.sh`](../../scripts/deploy/pg-logical-restore.sh) com confirmação explícita de destino, validação abrangente de banco vazio, auditoria de menor privilégio da role de restore e coordenação pelo advisory lock canônico do `RewitMigrationRunner`; provisionamento canônico [`infrastructure/postgres/provision-backup-role.sql`](../../infrastructure/postgres/provision-backup-role.sql) com `ALTER DEFAULT PRIVILEGES` para objetos futuros; suíte descartável [`infrastructure/postgres/tests/backup-restore-drill-test.sh`](../../infrastructure/postgres/tests/backup-restore-drill-test.sh) em job paralelo dedicado no CI (`backup-restore-drill`); runbook operacional em 14 etapas. |
| **Validado somente em laboratório descartável** | Demonstração controlada de arquivamento WAL atômico + `pg_basebackup` + recuperação PITR por `recovery_target_time` em containers e volumes descartáveis `0700` (`Parte B` de `backup-restore-drill-test.sh`). **Esta demonstração comprova apenas o mecanismo nativo do PostgreSQL 18 em laboratório e NÃO equivale a PITR gerenciado em produção.** |
| **Dependente da escolha do provedor cloud** | Instância gerenciada de PostgreSQL 18 + PostGIS 3.6 com arquivamento contínuo de WAL e PITR gerenciado; armazenamento externo (off-host) com criptografia KMS, versionamento e imutabilidade (WORM / Object Lock) contra exclusão; agendamento automatizado de backups lógicos; replicação cross-region; monitoramento e alertas de falha de backup/WAL. |
| **Pendente antes do go-live** | Aprovação formal do mantenedor para os valores de RPO, RTO e retenção (Seção 3); seleção do provedor cloud e coleta das evidências de homologação do PITR gerenciado (Seção 2.3); execução dos perfis dedicados de benchmark/estresse em ambiente de homologação após a entrega da suíte `F2-DEPLOY-04.2` ([load-testing.md](load-testing.md)). |

> [!IMPORTANT]
> **PITR gerenciado em produção ainda NÃO está operacional** porque o provedor cloud de produção não foi definido. Nenhuma configuração específica de AWS RDS/Aurora, Google Cloud SQL, Azure Database for PostgreSQL, Neon ou Supabase foi inventada neste documento.

---

## 1. Estratégia de Backup Lógico (`pg_dump -Fc`) e Formato Autenticado `REWIT-PG-BACKUP-V1`

O backup lógico via `pg_dump` em formato customizado (`-Fc`) oferece portabilidade, verificação estrutural independente do cluster físico, proteção contra corrupção lógica silenciosa e capacidade de restaurar em nova instância/versão compatível.

**Papel arquitetural:** o backup lógico é **estritamente complementar** ao arquivamento contínuo de WAL e PITR gerenciado. Ele **não substitui** PITR para recuperação a um instante arbitrário entre janelas de dump nem sustenta sozinho um RPO de minutos.

### 1.1 Requisitos Técnicos Obrigatórios

1. **Snapshot transacional consistente:** `pg_dump` executa em uma única transação `REPEATABLE READ`, garantindo consistência referencial entre todas as 49 tabelas de aplicação, `flyway_schema_history`, triggers e estatísticas sem bloquear leituras/escritas concorrentes da API.
2. **Compatibilidade de versão cliente/servidor:** o binário `pg_dump` deve ter versão principal **maior ou igual** à versão principal do servidor PostgreSQL (`pg_dump_major >= server_major`). A baseline homologada é **PostgreSQL 18.6 + PostGIS 3.6**. O script `pg-logical-backup.sh` aborta em modo fail-closed (`exit=3`) se `pg_dump` for inferior ao servidor.
3. **Cobertura completa do schema e objetos do Rewit:**
   - **Extensões e PostGIS:** preserva colunas `GEOGRAPHY(Point, 4326)`, índices `GIST`, dados espaciais e referências às 5 extensões pré-instaladas em `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`). As extensões são pré-instaladas administrativamente no destino (`01-init-postgis.sql`) antes do restore.
   - **Estrutura e integridade:** preserva dados, constraints (`CHECK`, `UNIQUE`, `FOREIGN KEY`, `PRIMARY KEY`), índices (incluindo GIN trigram `V22` e índices parciais `V13`/`V14`/`V16`/`V25`), triggers (incluindo guards imutáveis `V44`/`V45`/`V46` e triggers `DEFERRABLE INITIALLY DEFERRED`), as **5 funções `SECURITY DEFINER`**, `rewit_assert_runtime_privileges()`, sequences, `flyway_schema_history` e privilégios (`GRANT`/`REVOKE`) das 3 roles runtime.
   - **Separação de globais/roles:** usa `pg_dump` (escopo de database) e **não** `pg_dumpall`. Roles e senhas **nunca** são extraídos para arquivos SQL: a recriação de roles é declarativa (`provision-runtime-role.sql`, `02-create-app-role.sh` e `provision-backup-role.sql`) e os segredos vêm exclusivamente do cofre de segredos.
4. **Codificação e validação imediata do TOC:**
   - Codificação explícita `UTF8` (`--encoding=UTF8`) e `compress=6` (formato customizado `-Fc`).
   - Imediatamente após o dump, `pg-logical-backup.sh` executa `pg_restore --list`, confirmando legibilidade do cabeçalho/TOC, número positivo de entradas restauráveis e presença obrigatória de `flyway_schema_history`.
5. **Separação estrita entre integridade contra corrupção acidental e autenticidade contra adulteração ativa (CRY-01):**
   - **Sidecar `.sha256` (apenas corrupção acidental):** o arquivo `.sha256` gerado ao lado do artefato serve **exclusivamente** para detectar erros de transferência ou corrupção acidental em repouso. Um SHA-256 simples **não fornece autenticidade criptográfica**, pois um atacante capaz de modificar o artefato também poderia recalcular o arquivo `.sha256`. A segurança do restore **nunca** depende da presença ou confiança nesse sidecar.
   - **Envelope autenticado `REWIT-PG-BACKUP-V1` (confidencialidade + autenticidade ativa — Encrypt-then-MAC):**
     - **Derivação de chave mestra (KDF):** `PBKDF2-HMAC-SHA256` com **600.000 iterações** e `kdf_salt` aleatório de 64 bits (16 hex), lendo a frase-chave exclusivamente de variável de ambiente (`--encrypt-passphrase-env <VAR>`, mínimo de 16 caracteres; nunca em `argv`).
     - **Separação de domínio (chaves independentes):** a partir do material mestre de 256 bits (`IKM`), derivam-se duas chaves criptograficamente independentes via `HMAC-SHA256` (estilo HKDF-Expand, sem nunca passar chaves em `argv`):
       - `ENC_KEY = HMAC-SHA256(IKM, "rewit-pg-backup-v1-enc\x01")` (256 bits, exclusiva para cifra);
       - `MAC_KEY = HMAC-SHA256(IKM, "rewit-pg-backup-v1-mac\x01")` (256 bits, exclusiva para autenticação).
     - **Cifra:** `AES-256-CBC` com `ENC_KEY` (via `env:`) e `enc_salt` aleatório de 64 bits por backup.
     - **Metadados autocontidos autenticados:** o cabeçalho versionado registra `REWIT-PG-BACKUP-V1`, `format_version=1`, `cipher=aes-256-cbc-etm-hmac-sha256`, `kdf=pbkdf2-hmac-sha256`, `kdf_iter=600000`, `kdf_salt`, `enc_salt`, `source_db`, `pg_major`, `created_utc`, `ciphertext_bytes`, `mac_alg=hmac-sha256` e `mac_hex`.
     - **Autenticação obrigatória antes da descriptografia:** `mac_hex = HMAC-SHA256(MAC_KEY, cabeçalho_canônico || "---CIPHERTEXT---\n" || ciphertext_bruto)`. No restore, `pg-logical-restore.sh` valida o formato, exige o valor literal fixo `kdf_iter=600000` na `V1` (rejeitando downgrade, valores extremos ou campos duplicados **antes** de executar PBKDF2), confirma o tamanho exato do ciphertext e compara `mac_hex` em **tempo constante** integralmente **antes** de qualquer tentativa de descriptografia ou conexão ao PostgreSQL. Qualquer alteração futura dos parâmetros KDF exigirá nova versão explícita do envelope.
     - **Rejeição de formatos legados:** artefatos criptografados em formato OpenSSL legado sem MAC (`Salted__`) são **rejeitados por padrão** (`exit=4`).
     - **Modelo de ameaça e limitações explícitas:**
       - *Protege contra:* leitura não autorizada do artefato no storage/trânsito, modificação ativa de qualquer byte do ciphertext ou dos metadados (`source_db`, `pg_major`, `created_utc`, parâmetros KDF), truncamento, anexação de bytes extras e substituição do sidecar `.sha256`.
       - *Limitações conhecidas:* depende da entropia e guarda segura da frase-chave (passphrase) no cofre de segredos (não substitui KMS gerenciado/rotação no provedor); como `pg_restore --list` exige leitura aleatória para validar o TOC antes da cifra, existe uma janela curta em que o dump em claro permanece em diretório temporário `0700` com arquivo `0600` no mesmo filesystem, sendo imediatamente removido após a cifragem e em qualquer sinal/erro (`EXIT`/`HUP`/`INT`/`TERM`).
   - **Criptografia em trânsito:** `PGSSLMODE=verify-full` e `--sslrootcert` (ou `PGSSLROOTCERT`) são obrigatórios por padrão (fail-closed).
6. **Contrato agnóstico de armazenamento fora do host (off-host — pendente de provedor):**
   - O arquivo gerado em disco local é apenas área transitória (`umask 077`, diretório `0700`, arquivos `0600`, fora de qualquer repositório Git).
   - **Ainda não implementado no repositório (depende do provedor cloud):** transferência automática para storage externo em domínio de falha/conta separados, permissão *append-only / write-once* para o job de backup, versionamento + imutabilidade (WORM / Object Lock), criptografia KMS do storage, trilha de auditoria de acesso e política de descarte seguro alinhada à LGPD.
7. **Privilégio mínimo da role de backup e acesso a objetos futuros (`provision-backup-role.sql` — RST-02):**
   - A role dedicada `rewit_backup` é provisionada de forma canônica por [`infrastructure/postgres/provision-backup-role.sql`](../../infrastructure/postgres/provision-backup-role.sql) com `LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS`, **zero memberships** (não recebe `pg_read_all_data`, mantendo o menor privilégio estrito ao schema `public` do database alvo) e **zero ownership**.
   - Recebe `CONNECT` no database, `USAGE` (sem `CREATE`) em `public`, `SELECT` em tabelas/sequences existentes em `public` e:
     ```sql
     ALTER DEFAULT PRIVILEGES FOR ROLE rewit_migrator IN SCHEMA public
         GRANT SELECT ON TABLES TO rewit_backup;
     ALTER DEFAULT PRIVILEGES FOR ROLE rewit_migrator IN SCHEMA public
         GRANT SELECT ON SEQUENCES TO rewit_backup;
     ```
     garantindo que novas tabelas e sequences criadas por futuras migrations sob `rewit_migrator` sejam automaticamente legíveis por `rewit_backup` sem alterar migrations históricas `V1–V46` nem conceder acesso amplo `pg_read_all_data`.
   - `pg-logical-backup.sh` recusa explicitamente o uso das roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`).

### 1.2 Uso Canônico de `scripts/deploy/pg-logical-backup.sh`

```bash
export PGPASSWORD="<segredo-rewit_backup-do-cofre>"
export REWIT_BACKUP_ENC_KEY="<passphrase-de-alta-entropia-do-cofre>"

./scripts/deploy/pg-logical-backup.sh \
  --host "pg.exemplo.internal" \
  --port 5432 \
  --dbname "rewit" \
  --user "rewit_backup" \
  --sslrootcert "/etc/ssl/certs/rewit-pg-ca.pem" \
  --output "/var/backups/rewit/staging/rewit-logical-$(date -u +%Y%m%dT%H%M%SZ).dump.enc" \
  --encrypt-passphrase-env "REWIT_BACKUP_ENC_KEY"
```

**Garantias fail-closed implementadas no script (`BKP-01` / `DRL-01`):**
- Valida segurança de caminhos, symlinks (inclusive quebrados: `-e || -L`), permissões de diretório (rejeita diretórios world-writable sem sticky bit) e proibição de gravação em repositório Git **antes** mesmo de exigir binários PostgreSQL no `PATH`.
- Cria temporários no mesmo filesystem do destino (`OUT_DIR`/`SHA_DIR`) e publica atomicamente sem sobrescrita via `ln -T --` (`link(2)` sem tratar destino concorrente como diretório) com verificação explícita de inode (`-ef`), eliminando corrida TOCTOU entre execuções concorrentes.
- Trata sinais `EXIT`, `HUP`, `INT` e `TERM` preservando o código de saída e removendo temporários ou publicações incompletas sem deixar artefatos parciais.
- Códigos de saída: `0` (sucesso), `2` (configuração/role/caminho/symlink/repo Git inválido), `3` (`pg_dump < servidor`), `4` (falha de dump, TOC, cifra, MAC ou publicação atômica).

---

## 2. Contrato Agnóstico de WAL Archiving e PITR (PostgreSQL Gerenciado)

O **Point-in-Time Recovery (PITR)** via arquivamento contínuo de WAL (*Write-Ahead Log*) é o mecanismo primário para atingir RPO reduzido (minutos) e recuperar contra erros humanos ou corrupções lógicas com precisão temporal. Como o provedor cloud ainda não foi selecionado, o Rewit estabelece abaixo o **contrato mínimo agnóstico de provedor** obrigatório para a escolha do serviço gerenciado de PostgreSQL.

### 2.1 Obrigações Mínimas do Serviço Gerenciado

Qualquer serviço gerenciado de PostgreSQL selecionado para produção do Rewit **deve** atender cumulativamente a todos os itens abaixo:

1. **Versão e extensões homologadas:** PostgreSQL **18.x** (ou 16+ compatível com `overview.md §5.9`, sendo **18.6 + PostGIS 3.6** a baseline homologada) com suporte às 5 extensões no schema `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`) e TLS obrigatório (`verify-full`).
2. **Captura e retenção contínua de WAL:** arquivamento contínuo e automático de segmentos WAL fora da instância primária (storage durável redundante), associado a snapshots físicos/basebackups periódicos automatizados, sem exigir acesso `SUPERUSER` ou gestão manual de filesystem pela equipe da API.
3. **Restauração para instante anterior arbitrário (PITR):** capacidade nativa de restaurar o banco para qualquer timestamp (ou LSN/transação) dentro da janela de retenção de WAL aprovada pelo mantenedor.
4. **Isolamento obrigatório (não sobrescrita):** toda operação de PITR deve criar uma **nova instância isolada**, preservando integralmente a instância original e seu histórico de backups/WAL até a conclusão formal do incidente.
5. **Visibilidade do instante recuperável:** o provedor deve expor de forma verificável o **instante mais recente recuperável** (*latest restorable time* / último WAL arquivado) e alertas quando o arquivamento de WAL atrasar ou falhar.
6. **Validação obrigatória antes do cutover:** o fluxo operacional deve permitir conectar ferramentas de validação (`RewitMigrationRunner`, `rewit_assert_runtime_privileges()`, smoke tests e instância da API `prod`) na instância restaurada **antes** de redirecionar qualquer tráfego de produção.
7. **Plano de volta (rollback) e comunicação:** procedimento claro para manter a instância original em modo somente leitura / quarentena durante o cutover, reverter o apontamento caso surjam anomalias e comunicar janelas de indisponibilidade ou perda máxima (`RPO`).
8. **Proteção contra exclusão administrativa, ransomware e comprometimento de credenciais:**
   - separação entre credenciais do banco (runtime/migrator/backup) e permissões do plano de controle cloud;
   - proteção contra deleção imediata de backups/snapshots (retenção mínima travada / cofre separado / aprovação multi-parte ou MFA para exclusão);
   - chaves KMS de backups isoladas das credenciais de runtime da API.
9. **Exercícios periódicos de restore:** suporte a restauração periódica em ambiente isolado e descartável para comprovar o RTO real ponta a ponta e a integridade do PITR sem impactar a instância primária.

### 2.2 Decisões Pendentes da Escolha do Provedor

Os itens abaixo permanecem **abertos** até a escolha formal do provedor cloud:
- Serviço gerenciado específico de PostgreSQL e topologia de alta disponibilidade (Multi-AZ / réplica síncrona ou assíncrona).
- Repositório off-host específico para backups lógicos (`pg_dump -Fc`), sua política de Object Lock/WORM e integração de KMS.
- Mecanismo de agendamento dos backups lógicos (CronJob / EventBridge / Cloud Scheduler) e roteamento de alertas de falha.
- Região secundária para cópia cross-region (disaster recovery regional) e impacto orçamentário correspondente.
- Integração de backup/replicação do Object Storage (mídias de reviews e locais), que é independente do PostgreSQL.

### 2.3 Evidências Obrigatórias para Homologar o PITR Gerenciado (Pré-Go-Live)

Antes de declarar o PITR de produção operacional, a equipe deve registrar em evidência auditável no ambiente gerenciado escolhido:
1. Captura de configuração comprovando retenção de WAL ativa, criptografia KMS e proteção contra exclusão de backups.
2. Teste real de PITR em instância nova e isolada para um timestamp anterior a uma mutação sintética conhecida, provando:
   - presença dos registros anteriores ao timestamp alvo;
   - ausência das mutações posteriores ao timestamp alvo;
   - integridade de `flyway_schema_history` (V1–V46), PostGIS e `SELECT public.rewit_assert_runtime_privileges()`;
   - inicialização saudável da API `prod` (`/actuator/health/readiness`, `/readyz` e `/livez` = `200 UP`) contra a instância restaurada.
3. Medição real do tempo total de recuperação ponta a ponta (`RTO` observado: detecção + decisão + provisionamento + restore + validações + cutover) comparada à meta aprovada pelo mantenedor.
4. Destruição controlada apenas da instância de drill temporária, preservando a instância original intacta.

### 2.4 Demonstração Laboratorial de WAL + PITR no Repositório

A `Parte B` de [`infrastructure/postgres/tests/backup-restore-drill-test.sh`](../../infrastructure/postgres/tests/backup-restore-drill-test.sh) executa uma demonstração controlada em containers e volumes descartáveis (`0700`, sem `chmod 0777`) de PostgreSQL 18.6 + PostGIS 3.6: habilita `archive_mode=on` com `archive_command` atômico (`cp` para temporário + `mv`), executa `pg_basebackup`, grava um marco sintético antes de `T_target`, captura os nomes exatos dos segmentos WAL pré e pós-incidente via `pg_walfile_name(pg_switch_wal())` (sem contar arquivos `.backup`), valida timeout de espera sem resíduos e recupera uma nova instância isolada até `recovery_target_time = T_target` com `recovery_target_action = 'promote'`.

> [!WARNING]
> A `Parte B` valida o comportamento nativo do PostgreSQL 18 em laboratório descartável com volume local efêmero. Ela **não substitui** nem comprova PITR gerenciado em produção, armazenamento durável off-host, imutabilidade WORM ou SLA de provedor cloud.

---

## 3. Política de RPO, RTO e Retenção (Propostas — Pendentes de Aprovação)

> [!CAUTION]
> **Nenhum valor contratual de RPO, RTO ou retenção foi aprovado ainda.** Os números abaixo são **propostas técnicas iniciais** (não SLAs aprovados) para avaliação do mantenedor antes do go-live.
>
> **Nota essencial sobre RTO:** o **RTO proposto é ponta a ponta**, abrangendo detecção e triagem do incidente, decisão PITR vs. lógico, provisionamento da nova instância isolada, recriação de roles/segredos, restauração dos dados, todas as validações pós-restore (etapas 6–12) e cutover da produção. O tempo isolado de `pg_restore` medido no drill laboratorial representa apenas uma pequena fração desse intervalo real.

| Parâmetro | Proposta técnica sugerida | Impacto operacional e de custo | Risco mitigado | Status |
| :--- | :--- | :--- | :--- | :--- |
| **RPO (perda máxima tolerável de dados)** | **≤ 5 minutos** via PITR/WAL gerenciado (e até **24 horas** no fallback exclusivo de backup lógico diário) | Baixo custo incremental em PostgreSQL gerenciado com WAL contínuo; reduz janela sem exigir replicação síncrona multi-região | Perda extensa de avaliações, check-ins, denúncias e auditoria de moderação em falha grave ou erro humano | **Decisão pendente do mantenedor** |
| **RTO ponta a ponta (tempo máximo até restabelecer operação)** | **≤ 60 minutos** (cenário single-region: detecção + decisão + provisionamento + restore PITR/lógico + validações + cutover) | Exige runbook treinado, automação de provisionamento/roles e exercícios periódicos; evita custo de cluster ativo-ativo 24/7 | Indisponibilidade prolongada da API e degradação da confiança dos usuários durante incidentes | **Decisão pendente do mantenedor** |
| **Frequência de backup lógico (`pg_dump -Fc`)** | **Diária** (1×/dia fora do pico de tráfego) + **sob demanda** antes de releases com migrations críticas ou mudanças estruturais | Consumo moderado de I/O durante a janela de dump e armazenamento proporcional ao tamanho compactado do banco | Falha correlacionada ou corrupção física nos snapshots do provedor; garante portabilidade independente | **Decisão pendente do mantenedor** |
| **Retenção de WAL / janela PITR gerenciada** | **7 dias** (mínimo operacional) a **14 dias** (recomendado) | Custo linear ao volume de escrita (geração de WAL) multiplicado pelos dias de retenção | Detecção tardia de corrupção lógica, bug de aplicação ou exclusão indevida | **Decisão pendente do mantenedor** |
| **Retenção de backups lógicos (diário / semanal / mensal)** | **14 diários**, **8 semanais**, **6 mensais** (com imutabilidade WORM mínima de 14 dias nos diários) | Custo baixo em object storage; atenção obrigatória à política LGPD de expurgo de contas (`V21`/30 dias) vs. retenção de backups | Necessidade de investigação/recuperação após descoberta tardia e proteção contra ransomware | **Decisão pendente do mantenedor** |
| **Cópia em região secundária (DR regional)** | **Opcional no lançamento inicial**; **recomendada** para backups lógicos/snapshots após tração inicial (RTO regional ponta a ponta estimado ≤ 4h) | Custo de transferência cross-region + armazenamento duplicado | Indisponibilidade ou perda catastrófica de uma região inteira do provedor cloud | **Decisão pendente do mantenedor** |
| **Periodicidade de exercícios de restore (drills)** | **Automático no CI** (job paralelo `backup-restore-drill`) + **drill gerenciado trimestral** (ou após upgrade major do PostgreSQL) | Esforço operacional baixo (1–2h/trimestre) + custo efêmero da instância de teste descartada ao final | "Backup de Schrödinger" (backups silenciosamente corrompidos ou incompatíveis na hora do incidente real) | **Decisão pendente do mantenedor** |

---

## 4. Runbook Operacional de Restauração (14 Etapas)

Este runbook aplica-se a qualquer restauração real ou simulada do PostgreSQL do Rewit. **Regra absoluta:** toda restauração deve ocorrer em um **destino novo e isolado**, sem jamais sobrescrever ou executar `DROP DATABASE` / `pg_restore --clean` sobre o banco original do incidente.

### 4.1 Requisitos da Role de Restore (`RST-02`)

Por usar `pg_restore --no-owner`, todos os objetos restaurados (incluindo as **5 funções `SECURITY DEFINER`**) passam a pertencer ao `current_user` da conexão de restore. Por isso, executar o restore com `postgres`, `SUPERUSER` ou role administrativa elevaria silenciosamente o privilégio de execução dessas funções.

`scripts/deploy/pg-logical-restore.sh` aplica exatamente o mesmo modelo fail-closed de menor privilégio do `RewitMigrationRunner`:
- Recusa explicitamente `postgres` e roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`).
- Consulta `pg_catalog.pg_roles` e `pg_catalog.pg_has_role(..., 'MEMBER')` (alcançabilidade direta e transitiva) e recusa (`exit=3`) qualquer role com `SUPERUSER`, `CREATEROLE`, `CREATEDB`, `REPLICATION`, `BYPASSRLS` ou membership em roles privilegiadas (`pg_*` predefinidas, inclusive `pg_read_all_data`, ou roles runtime).
- Exige apenas `CONNECT` no database destino e `USAGE, CREATE` em `public` — padrão atendido pela role canônica **`rewit_migrator`**.

### 4.2 Diferenciação entre Operações de Recuperação

| Operação | Quando usar | O que modifica | Ferramenta canônica | Observação crítica |
| :--- | :--- | :--- | :--- | :--- |
| **Recriação declarativa de roles e segredos** | Novo banco/instância isolada, rotação ou reconstrução de credenciais | Roles `rewit_app`, `rewit_media`, `rewit_mod`, `rewit_migrator`, `rewit_backup` (+ `ALTER DEFAULT PRIVILEGES`) e senhas | `01-init-postgis.sql` + `provision-runtime-role.sql` / `02-create-app-role.sh` + `provision-backup-role.sql` + cofre de segredos | Senhas **nunca** vêm do dump SQL; usar exclusivamente o cofre de segredos |
| **Restore lógico (`pg_restore`)** | Recuperação a partir de snapshot lógico autenticado (`REWIT-PG-BACKUP-V1`), migração entre provedores/instâncias ou validação independente | Popula um **banco novo, isolado e vazio** com schema, dados, triggers, funções, `flyway_schema_history` e ACLs sob `rewit_migrator` | `scripts/deploy/pg-logical-restore.sh` | Exige `--confirm-target-dbname`, verifica HMAC-SHA256 antes de descriptografar, adquire advisory lock `RWTMIGR1` e jamais usa `--clean` |
| **Restore PITR gerenciado** | Recuperação para instante exato `T` anterior a erro lógico/exclusão/incidente dentro da janela de WAL | Cria **nova instância isolada** no instante `T` via plano de controle do provedor | Console/CLI/API do provedor gerenciado | Exige pós-validação completa (etapas 6 a 12) antes do cutover |
| **Recuperação de migration falha (`V1–V46`)** | Falha durante deploy pré-API (`RewitMigrationRunner` `exit=4` ou histórico `success=false`) | Estado de schema/Flyway no banco alvo | `overview.md §5.11` + inspeção manual + `flyway repair` manual (apenas se necessário) | **Nunca** rodar `repair`, `baseline` ou `clean` automaticamente; em dúvida sobre dano lógico, preferir PITR |
| **Componentes externos (Redis e Object Storage)** | Incidentes simultâneos ou após restauração do PostgreSQL | **Redis:** cache/rate-limit/nonces voláteis (sem restore obrigatório; reiniciar limpo ciente do reset de janelas de rate limit e invalidação de nonces efêmeros de login social). **Object Storage (S3/SeaweedFS):** blobs de imagens são independentes do PG; exige estratégia própria de replicação/versionamento e, após restore do PG a um instante anterior, pode haver objetos órfãos no storage tratados pelo fluxo de reconciliação/quarentena do Storage GC (`V15`/`V46`, grace period ≥ 24h) | Política de storage + Storage GC (`storage-reconciliation.md`) | Nunca ativar expurgo imediato do Storage GC logo após um restore sem reconciliar primeiro em modo `dry-run` |

### 4.3 Procedimento Passo a Passo

1. **Declaração de incidente e definição de `T0`:**
   - Formalizar o incidente, designar um responsável único pela coordenação e congelar deploys/migrations (`rewit-migrate`) e jobs destrutivos (`STORAGE_GC_ENABLED=false`).
   - Registrar o instante exato do evento (`T0`), a última janela segura conhecida e coletar logs/métricas antes de qualquer mudança de estado.
2. **Decisão PITR vs. Backup Lógico:**
   - Preferir **PITR gerenciado** quando o erro/corrupção ocorreu dentro da janela de WAL e exige minimizar perda de dados até um instante `T < T0`.
   - Utilizar **Backup Lógico (`pg-logical-restore.sh`)** quando o PITR estiver indisponível, quando o alvo for outra conta/provedor/versão compatível, ou para validação forense independente.
3. **Provisionar instância/banco novo e isolado:**
   - Criar uma **nova instância ou novo database vazio** na baseline homologada (**PostgreSQL 18.6 + PostGIS 3.6**) com TLS obrigatório (`verify-full`) e isolamento de rede (sem tráfego de produção).
   - **Nunca** reutilizar nem sobrescrever o banco original (`rewit_prod`, `rewit_dev`, `rewit_ext` ou banco de produção afetado).
4. **Recriação declarativa de extensões, roles e segredos (via cofre):**
   - Executar [`infrastructure/postgres/init/01-init-postgis.sql`](../../infrastructure/postgres/init/01-init-postgis.sql) no novo database para garantir as 5 extensões no schema `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`).
   - Obter as senhas de `rewit_app`, `rewit_media`, `rewit_mod`, `rewit_migrator` e `rewit_backup` **exclusivamente do cofre de segredos** (nunca de dumps SQL ou arquivos locais).
   - Executar [`infrastructure/postgres/init/02-create-app-role.sh`](../../infrastructure/postgres/init/02-create-app-role.sh) (`provision-runtime-role.sql`) para provisionar e auditar as 3 roles runtime fixas.
   - Garantir `rewit_migrator` não-superuser (`CONNECT` no novo database, `USAGE, CREATE` em `public`) e executar [`infrastructure/postgres/provision-backup-role.sql`](../../infrastructure/postgres/provision-backup-role.sql) para provisionar `rewit_backup` com `ALTER DEFAULT PRIVILEGES FOR ROLE rewit_migrator`.
   - *(Em PITR gerenciado, as roles do cluster costumam vir no snapshot físico; ainda assim, revalidar atributos/senhas via `provision-runtime-role.sql` / `provision-backup-role.sql` e confirmar alinhamento com o cofre.)*
5. **Executar restauração controlada sem sobrescrita (com confirmação obrigatória):**
   - **Para backup lógico:** baixar o artefato autenticado `.dump.enc` (e opcionalmente o sidecar `.sha256`) do storage off-host para diretório temporário seguro (`umask 077`, `0700`, fora de repositórios Git) e executar:
     ```bash
     export PGPASSWORD="<segredo-migrator-do-cofre>"
     export REWIT_BACKUP_ENC_KEY="<passphrase-do-cofre>"

     ./scripts/deploy/pg-logical-restore.sh \
       --host "<host-novo-isolado>" \
       --port 5432 \
       --dbname "<db-novo-isolado>" \
       --confirm-target-dbname "<db-novo-isolado>" \
       --user "rewit_migrator" \
       --sslrootcert "/etc/ssl/certs/rewit-pg-ca.pem" \
       --input "/tmp/restore-staging/rewit-logical-YYYYMMDDTHHMMSSZ.dump.enc" \
       --sha256-file "/tmp/restore-staging/rewit-logical-YYYYMMDDTHHMMSSZ.dump.enc.sha256" \
       --decrypt-passphrase-env "REWIT_BACKUP_ENC_KEY"
     ```
   - O script valida o sidecar `.sha256` (se fornecido, apenas contra corrupção acidental), verifica o envelope `REWIT-PG-BACKUP-V1` e o **HMAC-SHA256 em tempo constante antes de descriptografar**, confirma que `source_db` difere do destino (ou exige `--allow-same-source-dbname` explícito em instância distinta — nunca liberando nomes bloqueados), valida o TOC antes e depois do filtro (`RST-03`), valida a identidade/menor privilégio da role de restore (`RST-02`) e `current_database()`, adquire o **advisory lock compartilhado com o `RewitMigrationRunner` (`RWTMIGR1` = `5933303725002543665`)**, verifica sob lock que o banco destino não contém schemas, relations, views, funções, tipos ou extensões extras além das 5 extensões homologadas, executa `pg_restore --no-owner --exit-on-error --single-transaction` preservando ACLs (jamais usa `--clean`, `DROP DATABASE` ou `repair`/`baseline`/`clean`) e libera o lock ao concluir ou falhar.
   - **Para PITR gerenciado:** acionar o restore do provedor para o timestamp alvo `T` na nova instância isolada e confirmar o timestamp real alcançado nos logs do PostgreSQL.
6. **Validar extensões e funcionalidade PostGIS:**
   - Confirmar presença das 5 extensões no schema `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`).
   - Executar consulta espacial (`ST_DWithin` / `ST_Distance` sobre `places.coordinates` usando `GEOGRAPHY(Point, 4326)` e leitura em `public.spatial_ref_sys`).
7. **Validar `flyway_schema_history`, versão e checksums:**
   - Verificar que `public.flyway_schema_history` existe, possui `0` linhas com `success = false` e exibe a versão esperada (ex.: `46` para `V1–V46`).
   - Executar o runner oficial `RewitMigrationRunner` contra o banco restaurado para confirmar idempotência (`executadas=0`) e checksums válidos. **Jamais executar `flyway repair`, `baseline` ou `clean` automaticamente.** Se houver divergência de checksum ou versão, interromper o cutover e investigar a causa raiz.
8. **Validar integridade estrutural (constraints, índices, triggers, funções e sequences):**
   - Confirmar a existência das **49 tabelas de aplicação**, constraints ativas, índices GIN/GIST/parciais, triggers de governança (`trg_guard_user_role_assignment`, `trg_guard_auth_session_integrity`, `trg_a_guard_places_governance`, `trg_guard_storage_quarantine_integrity`), triggers `DEFERRABLE INITIALLY DEFERRED` e todas as **5 funções `SECURITY DEFINER`** sob ownership de `rewit_migrator` (não-superuser).
   - Confirmar que sequences existentes não ficaram defasadas.
9. **Executar auditoria autoritativa de privilégios (`rewit_assert_runtime_privileges`):**
   - Executar `SELECT public.rewit_assert_runtime_privileges();` como `rewit_migrator` (já executado automaticamente ao final de `pg-logical-restore.sh`). Qualquer falha bloqueia o prosseguimento.
10. **Validar as 3 roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`):**
    - Conectar individualmente com cada role runtime via TLS `verify-full`, confirmar acesso esperado ao seu escopo mínimo e comprovar que:
      - `rewit_app` não consegue escrever nas trilhas de auditoria nem executar `DELETE` em `auth_sessions`;
      - `SET ROLE` cruzado entre `rewit_app`, `rewit_media` e `rewit_mod` falha em todas as direções;
      - `rewit_app`, `rewit_media` e `rewit_mod` conseguem ler `public.spatial_ref_sys` sem privilégio de escrita.
11. **Executar verificações de consistência de dados e smoke tests SQL:**
    - Conferir contagens esperadas de tabelas críticas (`users`, `places`, `reviews`, `check_ins`, `outbox_messages`, `moderation_audit_logs`) e verificar a ausência do evento destrutivo que motivou o incidente (no caso de PITR).
12. **Validar subida real da API em perfil `prod` e probes HTTP:**
    - Subir uma instância isolada da API (`SPRING_PROFILES_ACTIVE=prod`) apontada para o banco restaurado (sem variáveis `FLYWAY_DB_*`, `POSTGRES_*` ou `SPRING_FLYWAY_*`), mantendo `STORAGE_GC_ENABLED=false` até validação final.
    - Comprovar que `PostgresRuntimeRoleIdentityValidator`, `ReadOnlyFlywaySchemaValidator` e Hibernate (`ddl-auto=validate`) aprovam o startup.
    - Verificar HTTP `200 UP` em `http://127.0.0.1:8081/actuator/health/readiness`, `/readyz` e `/livez`, além de smoke autenticado (`POST /api/v1/auth/register` / `GET /api/v1/places/{id}`) com resposta íntegra.
13. **Aprovação formal de cutover e plano de retorno:**
    - Revisar todas as evidências das etapas 6–12 com o responsável do incidente.
    - Atualizar a configuração de conexão da produção para a nova instância restaurada, acompanhar métricas/logs de erro (HTTP 5xx, latência, pools `rewit-app-pool`, `rewit-media-pool`, `rewit-mod-pool`) e manter plano de retorno documentado caso surjam falhas pós-cutover.
    - Somente após estabilização, reconciliar eventuais objetos órfãos no Object Storage executando o Storage GC primeiro em modo `dry-run`.
14. **Preservar o banco original até o encerramento formal do incidente:**
    - Manter o banco original inacessível ao tráfego de produção (somente leitura / snapshot forense) até o fechamento oficial do incidente e post-mortem. Somente após aprovação formal do mantenedor a instância antiga pode ser descomissionada.

---

## 5. Controles de Segurança Auditados nos Scripts

Os scripts `scripts/deploy/pg-logical-backup.sh` e `scripts/deploy/pg-logical-restore.sh` aplicam controles fail-closed comprovados por testes de regressão:

- **Autenticidade criptográfica obrigatória (`CRY-01`):** envelope versionado `REWIT-PG-BACKUP-V1` (PBKDF2 literal `600000` iterações na V1 + chaves separadas para cifra e MAC + AES-256-CBC + HMAC-SHA256 em tempo constante sobre metadados + ciphertext); rejeita formatos legados sem MAC, valores `kdf_iter` divergentes antes do KDF e qualquer adulteração mesmo com `.sha256` recalculado.
- **Proteção contra symlinks, TOCTOU e sinais (`BKP-01`):** detecta arquivos e symlinks quebrados (`-e || -L`), cria temporários no mesmo filesystem, publica atomicamente via `ln -T --` (`link(2)` sem tratar diretório concorrente como destino) com checagem de inode (`-ef`), rejeita diretórios world-writable sem sticky bit e trata `EXIT`/`HUP`/`INT`/`TERM` sem deixar arquivos finais parciais.
- **Bloqueio contra gravação em repositório Git (`DRL-01`):** executado **antes** das dependências PostgreSQL, combinando `git rev-parse --is-inside-work-tree` e busca ancestral de `.git`.
- **Proteção rigorosa do destino e concorrência (`RST-01`):** allowlist sintática estrita (`^[a-z_][a-z0-9_]{0,62}$`) para `--dbname` e `--confirm-target-dbname` recusando `conninfo`/URIs `libpq` antes de qualquer conexão; blocklist absoluta incluindo `rewit_prod`, `rewit_dev`, `rewit_ext`, `rewit_external_test`, `postgres`, `template0`, `template1` (nunca liberada por `--allow-insecure-lab-tls` ou confirmação); `--confirm-target-dbname` validado contra `current_database()` real; proteção contra mesmo `source_db`; checagem abrangente de banco vazio (schemas, tabelas, views, matviews, sequences, funções, tipos e extensões extras) sob o advisory lock compartilhado com o `RewitMigrationRunner` (`RWTMIGR1` = `5933303725002543665`).
- **Menor privilégio de restore e backup (`RST-02`):** role de restore validada pelo mesmo modelo de `pg_roles` + `pg_has_role` transitivo do `RewitMigrationRunner` (recusando `postgres`, `SUPERUSER`, `CREATEROLE`, `CREATEDB`, `REPLICATION`, `BYPASSRLS` e memberships privilegiadas); role de backup provisionada com `ALTER DEFAULT PRIVILEGES` sem `pg_read_all_data`.
- **Validação pós-filtro do TOC (`RST-03`):** rejeita TOC vazio ou sem definição/dados de `public.flyway_schema_history` antes de invocar `pg_restore`.
- **Credenciais fora de linha de comando e logs:** `PGPASSWORD`, passphrases e chaves derivadas jamais entram em `argv` nem em stdout/stderr.

---

## 6. Drill Automatizado Descartável e Execução em CI (`backup-restore-drill-test.sh`)

O script [`infrastructure/postgres/tests/backup-restore-drill-test.sh`](../../infrastructure/postgres/tests/backup-restore-drill-test.sh) executa a validação ponta a ponta em infraestrutura 100% descartável e roda em **job paralelo dedicado** no GitHub Actions (`backup-restore-drill`, `timeout-minutes: 20`, condicionado por `detect-changes.sh` e obrigatório em `push` na `main` e alterações no escopo de DB/backup/restore/migrations). Na preparação do JAR oficial (etapa `0`), o empacotamento via `MVNW_VERBOSE=true ./mvnw -B -ntp -DskipTests package` grava a saída em arquivo temporário dentro do diretório efêmero e, em caso de erro, exibe o trecho diagnóstico final no `stderr` (com o código de saída real e sem expor credenciais), preservando saída enxuta nas execuções bem-sucedidas.

**Nota sobre imagens no drill (`DRL-01`):** `eclipse-temurin:25-jre-noble` é fixada pelo digest imutável canônico de `infrastructure/docker/backend.Dockerfile`; `postgis/postgis:18-3.6`, `redis:8-alpine` e `chrislusf/seaweedfs:4.47` seguem as tags canônicas do repositório (`docker-compose*.yml`, `scripts/test-infra.sh`), reconhecidamente mutáveis até eventual política global de pinagem por digest.

---

## 7. Referência Cruzada para `F2-DEPLOY-04.2 — Testes de Carga Automatizados`

> [!NOTE]
> A etapa `F2-DEPLOY-04.2` foi implementada com **k6** em infraestrutura 100% descartável (`scripts/load-test.sh` e `infrastructure/load-tests/`). Consulte o documento canônico [load-testing.md](load-testing.md) para a arquitetura, perfis, métricas e baseline empírica. O inventário abaixo foi reconciliado com os contratos reais dos controllers.

### 7.1 Endpoints Críticos Exercitados na Suíte de Carga

Com base nos **35 controllers REST** atuais em `backend/src/main/java/com/rewit/presentation/controller/`:

| Categoria | Endpoints reais | Perfil de carga e gargalo principal esperado |
| :--- | :--- | :--- |
| **Leitura / descoberta geográfica** | `GET /api/v1/places/{id}`, `GET /api/v1/places/nearby`, `GET /api/v1/targets/{id}/reviews`, `GET /api/v1/places/{placeId}/media` | Alta taxa de leitura; índices PostGIS `GIST` (`ST_DWithin` / `ST_Distance`), paginação e projeções sem N+1 |
| **Busca textual no catálogo** | `GET /api/v1/search` (`CatalogSearchController`) | Índices GIN trigram (`V22`, `rewit_search_normalize`, `unaccent`); sensível a termos curtos e cardinalidade |
| **Feed e rankings** | `GET /api/v2/feed` (`FeedV2Controller`), `GET /api/v1/rankings/{check-ins\|places-explored\|helpful-votes}` | Candidate retrieval, hidratação em lote (`FeedV2Hydrator`), fallback de cold start e agregações |
| **Leitura de avaliações e discussões** | `GET /api/v1/reviews/{id}`, `GET /api/v1/reviews/{reviewId}/discussions` | Montagem de árvore de discussões no servidor e regras de visibilidade/tombstone por leitor |
| **Autenticação e sessão (rate-limited)** | `POST /api/v1/auth/register`, `POST /api/v1/auth/login`, `POST /api/v1/auth/refresh` | CPU de Argon2id (`m=19456, t=2, p=1`), HMAC-SHA256 de pepper/refresh token, locks pessimistas na rotação e scripts Lua de rate limit no Redis |
| **Escrita autenticada (rate-limited)** | `POST /api/v1/reviews`, `POST /api/v1/reviews/{id}/helpful`, `POST /api/v1/reviews/{reviewId}/discussions`, `GET /api/v1/me/notifications` | Contenção em `rateable_target_stats`, recomputação de reputação, enfileiramento transacional em `outbox_messages` (`V12`) e pressão nos pools HikariCP (`rewit-app-pool`, `rewit-media-pool`, `rewit-mod-pool`) |
| **Probes de saúde** | `GET /livez`, `GET /readyz`, `GET /actuator/prometheus` | Latência do `ObjectStorageHealthIndicator` (cache 5s) e sobrecarga sob scrape + readiness concorrentes |

### 7.2 Pré-Condições para Executar `F2-DEPLOY-04.2`

1. **Ambiente 100% descartável e isolado:** nunca apontar geradores de carga (k6/Gatling) para `rewit_dev`, `rewit_ext` ou qualquer banco/serviço persistente ou de produção. Provisionar PostgreSQL 18 + PostGIS 3.6 + Redis 8 + SeaweedFS dedicados ao teste de carga.
2. **Dataset sintético representativo:** script determinístico de seed com massa sintética realista (centenas de estabelecimentos com distribuição geográfica, milhares de usuários/avaliações/discussões/reputações/tags) sem PII real, permitindo medir planos reais de execução (`EXPLAIN ANALYZE`) dos índices GIST, GIN trigram e B-Tree.
3. **Política explícita para Rate Limiting (ADR-013):** rotas de escrita e autenticação são protegidas por janela deslizante no Redis (`ResilientRateLimiter`). A suíte de carga deve separar cenários de **throughput normal** (usuários sintéticos distribuídos dentro dos limites) de cenários de **teste de saturação do próprio rate limiter** (verificando respostas `429` e latência do Redis sob rajada), sem desabilitar validações fail-closed do perfil `prod`.
4. **Coleta de métricas observáveis (ADR-012):** capturar latências p50/p95/p99, taxa de erro HTTP, saturação dos três pools HikariCP (`rewit-app-pool`, `rewit-media-pool`, `rewit-mod-pool`), métricas de `rewit.rate_limit.*`, `rewit.outbox.*`, GC da JVM e `pg_stat_statements`/locks do PostgreSQL durante cada rodada.
