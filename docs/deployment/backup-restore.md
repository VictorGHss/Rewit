# Backup, Restauração e Recuperação PostgreSQL (F2-DEPLOY-04.1)

Este documento estabelece o contrato técnico, o runbook operacional, os controles de segurança e as propostas de RPO/RTO para backup, restauração e recuperação do PostgreSQL do **Rewit**. Ele complementa [overview.md](overview.md) (seções `5.9`, `5.10` e `5.11`) e serve como base auditável antes da escolha do provedor cloud de produção.

---

## 0. Delimitação de Escopo (Estado Real do Repositório)

Para evitar qualquer ambiguidade operacional, o estado atual separa explicitamente o que está implementado e comprovado do que ainda depende de infraestrutura externa e decisões do mantenedor:

| Classificação | Escopo real |
| :--- | :--- |
| **Implementado e testado no repositório** | Script fail-closed de backup lógico [`scripts/deploy/pg-logical-backup.sh`](../../scripts/deploy/pg-logical-backup.sh); script fail-closed de restore não destrutivo [`scripts/deploy/pg-logical-restore.sh`](../../scripts/deploy/pg-logical-restore.sh); suíte descartável automatizada [`infrastructure/postgres/tests/backup-restore-drill-test.sh`](../../infrastructure/postgres/tests/backup-restore-drill-test.sh) validada sobre **PostgreSQL 18.6 + PostGIS 3.6**, **Flyway V1–V46**, **3 roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`)** e inicialização real da API em perfil `prod`; runbook operacional de restauração em 14 etapas. |
| **Validado somente em laboratório descartável** | Demonstração controlada de arquivamento WAL + `pg_basebackup` + recuperação PITR por `recovery_target_time` em containers descartáveis (`Parte B` de `backup-restore-drill-test.sh`). **Esta demonstração comprova apenas o mecanismo do PostgreSQL em laboratório e NÃO equivale a PITR gerenciado em produção.** |
| **Dependente da escolha do provedor cloud** | Instância gerenciada de PostgreSQL 18 + PostGIS 3.6 com arquivamento contínuo de WAL e PITR gerenciado; armazenamento externo (off-host) com criptografia KMS, versionamento e imutabilidade (WORM / Object Lock); agendamento automatizado de backups lógicos; replicação cross-region; monitoramento e alertas de falha de backup/WAL. |
| **Pendente antes do go-live** | Aprovação formal do mantenedor para os valores de RPO, RTO e retenção (Seção 3); seleção do provedor cloud e coleta das evidências de homologação do PITR gerenciado (Seção 2.3); execução dos testes de carga automatizados (`F2-DEPLOY-04.2`, Seção 7). |

> [!IMPORTANT]
> **PITR gerenciado em produção ainda NÃO está operacional** porque o provedor cloud de produção não foi definido. Nenhuma configuração específica de AWS RDS/Aurora, Google Cloud SQL, Azure Database for PostgreSQL, Neon ou Supabase foi inventada neste documento.

---

## 1. Estratégia de Backup Lógico (`pg_dump -Fc`)

O backup lógico via `pg_dump` em formato customizado (`-Fc`) oferece portabilidade, verificação estrutural independente do cluster físico, proteção contra corrupção lógica silenciosa e capacidade de restaurar em nova instância/versão compatível.

**Papel arquitetural:** o backup lógico é **estritamente complementar** ao arquivamento contínuo de WAL e PITR gerenciado. Ele **não substitui** PITR para recuperação a um instante arbitrário entre janelas de dump nem sustenta sozinho um RPO de minutos.

### 1.1 Requisitos Técnicos Obrigatórios

1. **Snapshot transacional consistente:** `pg_dump` executa em uma única transação `REPEATABLE READ`, garantindo consistência referencial entre todas as 49 tabelas de aplicação, `flyway_schema_history`, triggers e estatísticas sem bloquear leituras/escritas concorrentes da API (respeitando impacto de I/O e retenção de snapshots durante o dump).
2. **Compatibilidade de versão cliente/servidor:** o binário `pg_dump` deve ter versão principal **maior ou igual** à versão principal do servidor PostgreSQL (`pg_dump_major >= server_major`). A baseline homologada é **PostgreSQL 18.6 + PostGIS 3.6** (`postgis/postgis:18-3.6`). O script `pg-logical-backup.sh` aborta em modo fail-closed se `pg_dump` for inferior ao servidor.
3. **Cobertura completa do schema e objetos do Rewit:**
   - **Extensões e PostGIS:** o dump preserva colunas `GEOGRAPHY(Point, 4326)`, índices `GIST`, dados espaciais e referências às 5 extensões pré-instaladas em `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`). As extensões são pré-instaladas administrativamente no destino (`01-init-postgis.sql`) antes do restore.
   - **Estrutura e integridade:** preserva dados, constraints (`CHECK`, `UNIQUE`, `FOREIGN KEY`, `PRIMARY KEY`), índices (incluindo GIN trigram `V22` e índices parciais `V13`/`V14`/`V16`/`V25`), triggers (incluindo guards imutáveis `V44`/`V45`/`V46` e triggers `DEFERRABLE INITIALLY DEFERRED`), as **5 funções `SECURITY DEFINER`**, `rewit_assert_runtime_privileges()`, sequences, `flyway_schema_history` e privilégios (`GRANT`/`REVOKE`) das 3 roles runtime.
   - **Separação de globais/roles:** o backup lógico utiliza `pg_dump` (escopo de database) e **não** `pg_dumpall`. Roles e senhas **nunca** são extraídos para arquivos SQL: a recriação de roles é declarativa (`infrastructure/postgres/provision-runtime-role.sql` / `02-create-app-role.sh`) e os segredos vêm exclusivamente do cofre de segredos.
4. **Codificação e verificação imediata de integridade:**
   - Codificação explícita `UTF8` (`--encoding=UTF8`) e `compress=6` (formato customizado `-Fc`).
   - Imediatamente após o dump, `pg-logical-backup.sh` executa `pg_restore --list` sobre o artefato gerado, confirmando legibilidade do cabeçalho/TOC e presença obrigatória da tabela `flyway_schema_history`.
   - Gera manifesto criptográfico SHA-256 (`.sha256` em formato compatível com `sha256sum -c`) sempre após eventual criptografia do artefato final.
5. **Criptografia em trânsito e em repouso:**
   - **Em trânsito:** `PGSSLMODE=verify-full` e `--sslrootcert` (ou `PGSSLROOTCERT`) apontando para o bundle de CA válido são obrigatórios por padrão (fail-closed; `disable`, `allow`, `prefer` e `require` são rejeitados).
   - **Em repouso (camada cliente, opcional mas recomendada antes do envio off-host):** quando `--encrypt-passphrase-env <VAR>` é informado (ex.: `REWIT_BACKUP_ENC_KEY`), `pg-logical-backup.sh` lê a passphrase exclusivamente da variável de ambiente indicada (mínimo de 16 caracteres; jamais via argumento CLI) e cifra o `.dump` em `.dump.enc` usando `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt`, removendo o `.dump` em texto claro imediatamente e gerando o `.sha256` sobre o artefato final.
   - **Em repouso (camada storage externo):** o repositório off-host deve adicionalmente aplicar criptografia gerenciada por KMS com chaves segregadas do host do banco.
6. **Contrato agnóstico de armazenamento fora do host (off-host):**
   - O arquivo gerado em disco local é apenas área transitória (`umask 077`, permissão `0600`, fora de qualquer repositório Git).
   - Todo backup operacional deve ser transferido para armazenamento externo em **domínio de falha e conta/credencial separados** do host da API e da instância do banco, com:
     - permissão **append-only / write-once** para o job de backup (sem permissão de `DeleteObject` ou sobrescrita de versões anteriores);
     - **versionamento + imutabilidade (WORM / Object Lock)** durante a janela mínima de retenção para mitigar ransomware e exclusão administrativa acidental ou maliciosa;
     - **criptografia em repouso (KMS)** e acesso exclusivo por TLS;
     - **trilha de auditoria** de gravação, listagem, leitura e expiração;
     - **descarte seguro** governado por política de ciclo de vida / expiração automática (ou destruição criptográfica de chave quando aplicável), alinhado à retenção aprovada e obrigações de privacidade (LGPD).
7. **Privilégio mínimo e auditoria de execução:**
   - O backup lógico deve rodar com uma role dedicada somente leitura (ex.: `rewit_backup`, `LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS`, com `pg_read_all_data` ou `CONNECT` + `USAGE` + `SELECT` nas tabelas e sequences de `public`), distinta de `rewit_migrator` e das 3 roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`).
   - `pg-logical-backup.sh` bloqueia explicitamente o uso das roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`) e nunca imprime senhas, passphrases ou `PGPASSWORD` em logs/stdout/stderr.

### 1.2 Uso Canônico de `scripts/deploy/pg-logical-backup.sh`

```bash
export PGPASSWORD="<segredo-rewit_backup-do-cofre>"
export REWIT_BACKUP_ENC_KEY="<passphrase-do-cofre>"

./scripts/deploy/pg-logical-backup.sh \
  --host "pg.exemplo.internal" \
  --port 5432 \
  --dbname "rewit" \
  --user "rewit_backup" \
  --sslrootcert "/etc/ssl/certs/rewit-pg-ca.pem" \
  --output "/var/backups/rewit/staging/rewit-logical-$(date -u +%Y%m%dT%H%M%SZ).dump.enc" \
  --encrypt-passphrase-env "REWIT_BACKUP_ENC_KEY"
```

**Garantias fail-closed implementadas no script:**
- Rejeita execução dentro de qualquer árvore de trabalho Git (`git rev-parse --is-inside-work-tree` e detecção de `.git` em diretórios ancestrais).
- Recusa sobrescrever qualquer arquivo `.dump`, `.dump.enc` ou `.sha256` já existente.
- Usa arquivos temporários em diretório `0700` com `umask 077` (`0600` nos artefatos finais) e remove resíduos automaticamente em `trap EXIT` em caso de falha parcial.
- Emite códigos de saída determinísticos: `0` (sucesso), `2` (configuração/segurança/caminho inválido ou destino existente), `3` (incompatibilidade de versão `pg_dump < servidor`), `4` (falha na validação pós-dump do TOC/checksum ou na publicação atômica).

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
9. **Exercícios periódicos de restore:** suporte a restauração periódica em ambiente isolado e descartável para comprovar o RTO real e a integridade do PITR sem impactar a instância primária.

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
   - inicialização saudável da API `prod` (`/readyz` = `200 UP`) contra a instância restaurada.
3. Medição real do tempo total de recuperação (`RTO` observado) comparada à meta aprovada pelo mantenedor.
4. Destruição controlada apenas da instância de drill temporária, preservando a instância original intacta.

### 2.4 Demonstração Laboratorial de WAL + PITR no Repositório

A `Parte B` de [`infrastructure/postgres/tests/backup-restore-drill-test.sh`](../../infrastructure/postgres/tests/backup-restore-drill-test.sh) executa uma demonstração controlada em containers descartáveis de PostgreSQL 18.6 + PostGIS 3.6: habilita `archive_mode=on` + `archive_command` em volume temporário, executa `pg_basebackup`, grava um marco sintético antes do instante alvo (`T_target`), executa um `DELETE` destrutivo após `T_target`, força `pg_switch_wal()` e recupera uma nova instância isolada até `recovery_target_time = T_target` com `recovery_target_action = 'promote'`, comprovando que o registro anterior é recuperado e o `DELETE` posterior não é reaplicado.

> [!WARNING]
> A `Parte B` valida o comportamento nativo do PostgreSQL 18 em laboratório descartável com volume local efêmero. Ela **não substitui** nem comprova PITR gerenciado em produção, armazenamento durável off-host, imutabilidade WORM ou SLA de provedor cloud.

---

## 3. Política de RPO, RTO e Retenção (Propostas — Pendentes de Aprovação)

> [!CAUTION]
> **Nenhum valor contratual de RPO, RTO ou retenção foi aprovado ainda.** Os números abaixo são **propostas técnicas iniciais** para avaliação do mantenedor de negócio/produto antes do go-live, considerando o perfil de uma aplicação social/catálogo com avaliações, check-ins, moderação e auditoria.

| Parâmetro | Proposta técnica sugerida | Impacto operacional e de custo | Risco mitigado | Status |
| :--- | :--- | :--- | :--- | :--- |
| **RPO (perda máxima tolerável de dados)** | **≤ 5 minutos** via PITR/WAL gerenciado (e até **24 horas** no fallback exclusivo de backup lógico diário) | Baixo custo incremental em PostgreSQL gerenciado com WAL contínuo; reduz janela sem exigir replicação síncrona multi-região | Perda extensa de avaliações, check-ins, denúncias e auditoria de moderação em falha grave ou erro humano | **Decisão pendente do mantenedor** |
| **RTO (tempo máximo para restabelecer operação)** | **≤ 60 minutos** (cenário single-region: provisionamento + restore PITR/lógico + validações + cutover) | Exige runbook treinado, automação de provisionamento/roles e exercícios periódicos; evita custo de cluster ativo-ativo 24/7 | Indisponibilidade prolongada da API e degradação da confiança dos usuários durante incidentes | **Decisão pendente do mantenedor** |
| **Frequência de backup lógico (`pg_dump -Fc`)** | **Diária** (1×/dia fora do pico de tráfego) + **sob demanda** antes de releases com migrations críticas ou mudanças estruturais | Consumo moderado de I/O durante a janela de dump e armazenamento proporcional ao tamanho compactado do banco | Falha correlacionada ou corrupção física nos snapshots do provedor; garante portabilidade independente | **Decisão pendente do mantenedor** |
| **Retenção de WAL / janela PITR gerenciada** | **7 dias** (mínimo operacional) a **14 dias** (recomendado) | Custo linear ao volume de escrita (geração de WAL) multiplicado pelos dias de retenção | Detecção tardia de corrupção lógica, bug de aplicação ou exclusão indevida | **Decisão pendente do mantenedor** |
| **Retenção de backups lógicos (diário / semanal / mensal)** | **14 diários**, **8 semanais**, **6 mensais** (com imutabilidade WORM mínima de 14 dias nos diários) | Custo baixo em object storage; atenção obrigatória à política LGPD de expurgo de contas (`V21`/30 dias) vs. retenção de backups | Necessidade de investigação/recuperação após descoberta tardia e proteção contra ransomware | **Decisão pendente do mantenedor** |
| **Cópia em região secundária (DR regional)** | **Opcional no lançamento inicial**; **recomendada** para backups lógicos/snapshots após tração inicial (RTO regional estimado ≤ 4h) | Custo de transferência cross-region + armazenamento duplicado | Indisponibilidade ou perda catastrófica de uma região inteira do provedor cloud | **Decisão pendente do mantenedor** |
| **Periodicidade de exercícios de restore (drills)** | **Automático no CI** (em mudanças de DB/deploy) + **drill gerenciado trimestral** (ou após upgrade major do PostgreSQL) | Esforço operacional baixo (1–2h/trimestre) + custo efêmero da instância de teste descartada ao final | "Backup de Schrödinger" (backups silenciosamente corrompidos ou incompatíveis na hora do incidente real) | **Decisão pendente do mantenedor** |

---

## 4. Runbook Operacional de Restauração (14 Etapas)

Este runbook aplica-se a qualquer restauração real ou simulada do PostgreSQL do Rewit. **Regra absoluta:** nunca sobrescrever nem executar `DROP DATABASE` / `pg_restore --clean` sobre o banco original do incidente.

### 4.1 Diferenciação entre Operações de Recuperação

| Operação | Quando usar | O que modifica | Ferramenta canônica | Observação crítica |
| :--- | :--- | :--- | :--- | :--- |
| **Recriação declarativa de roles e segredos** | Novo banco/instância isolada, rotação ou reconstrução de credenciais | Roles `rewit_app`, `rewit_media`, `rewit_mod`, `rewit_migrator`, `rewit_backup` e senhas | `01-init-postgis.sql` + `provision-runtime-role.sql` / `02-create-app-role.sh` + cofre de segredos | Senhas **nunca** vêm do dump SQL; usar exclusivamente o cofre de segredos |
| **Restore lógico (`pg_restore`)** | Recuperação a partir de snapshot lógico `.dump`/`.dump.enc`, migração entre provedores/instâncias ou validação independente | Popula um **banco novo e vazio** com schema, dados, triggers, funções, `flyway_schema_history` e ACLs | `scripts/deploy/pg-logical-restore.sh` | Requer 5 extensões e 3 roles pré-provisionadas; jamais usa `--clean` |
| **Restore PITR gerenciado** | Recuperação para instante exato `T` anterior a erro lógico/exclusão/incidente dentro da janela de WAL | Cria **nova instância isolada** no instante `T` via plano de controle do provedor | Console/CLI/API do provedor gerenciado | Exige pós-validação completa (etapas 6 a 12) antes do cutover |
| **Recuperação de migration falha (`V1–V46`)** | Falha durante deploy pré-API (`RewitMigrationRunner` `exit=4` ou histórico `success=false`) | Estado de schema/Flyway no banco alvo | `overview.md §5.11` + inspeção manual + `flyway repair` manual (apenas se necessário) | **Nunca** rodar `repair`, `baseline` ou `clean` automaticamente; em dúvida sobre dano lógico, preferir PITR |
| **Componentes externos (Redis e Object Storage)** | Incidentes simultâneos ou após restauração do PostgreSQL | **Redis:** cache/rate-limit/nonces voláteis (sem restore obrigatório; reiniciar limpo ciente do reset de janelas de rate limit e invalidação de nonces efêmeros de login social). **Object Storage (S3/SeaweedFS):** blobs de imagens são independentes do PG; exige estratégia própria de replicação/versionamento e, após restore do PG a um instante anterior, pode haver objetos órfãos no storage tratados pelo fluxo de reconciliação/quarentena do Storage GC (`V15`/`V46`, grace period ≥ 24h) | Política de storage + Storage GC (`storage-reconciliation.md`) | Nunca ativar expurgo imediato do Storage GC logo após um restore sem reconciliar primeiro em modo `dry-run` |

### 4.2 Procedimento Passo a Passo

1. **Declaração de incidente e definição de `T0`:**
   - Formalizar o incidente, designar um responsável único pela coordenação e congelar deploys/migrations (`rewit-migrate`) e jobs destrutivos (`STORAGE_GC_ENABLED=false`).
   - Registrar o instante exato do evento (`T0`), a última janela segura conhecida e coletar logs/métricas antes de qualquer mudança de estado.
2. **Decisão PITR vs. Backup Lógico:**
   - Preferir **PITR gerenciado** quando o erro/corrupção ocorreu dentro da janela de WAL e exige minimizar perda de dados até um instante `T < T0`.
   - Utilizar **Backup Lógico (`pg-logical-restore.sh`)** quando o PITR estiver indisponível, quando o alvo for outra conta/provedor/versão compatível, ou para validação forense independente.
3. **Provisionar instância/banco novo e isolado:**
   - Criar uma **nova instância ou novo database vazio** na baseline homologada (**PostgreSQL 18.6 + PostGIS 3.6**) com TLS obrigatório (`verify-full`) e isolamento de rede (sem tráfego de produção).
   - **Nunca** reutilizar nem sobrescrever o banco original (`rewit_dev`, `rewit_ext` ou banco de produção afetado).
4. **Recriação declarativa de extensões, roles e segredos (via cofre):**
   - Executar [`infrastructure/postgres/init/01-init-postgis.sql`](../../infrastructure/postgres/init/01-init-postgis.sql) no novo database para garantir as 5 extensões no schema `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`).
   - Obter as senhas de `rewit_app`, `rewit_media`, `rewit_mod`, `rewit_migrator` e `rewit_backup` **exclusivamente do cofre de segredos** (nunca de dumps SQL ou arquivos locais).
   - Executar [`infrastructure/postgres/init/02-create-app-role.sh`](../../infrastructure/postgres/init/02-create-app-role.sh) (que invoca `provision-runtime-role.sql`) para provisionar e auditar as 3 roles runtime fixas sem `SUPERUSER`, sem `CREATEROLE`, sem memberships e sem ownership.
   - Garantir `rewit_migrator` não-superuser (`CONNECT` no novo database, `USAGE, CREATE` em `public`) e `rewit_backup` somente leitura.
   - *(Em PITR gerenciado, as roles do cluster costumam vir no snapshot físico; ainda assim, revalidar atributos/senhas via `provision-runtime-role.sql` e confirmar alinhamento com o cofre de segredos.)*
5. **Executar restauração controlada sem sobrescrita:**
   - **Para backup lógico:** baixar o artefato `.dump`/`.dump.enc` e o arquivo `.sha256` do storage off-host para diretório temporário seguro (`umask 077`, fora de repositórios Git) e executar:
     ```bash
     export PGPASSWORD="<segredo-migrator-do-cofre>"
     export REWIT_BACKUP_ENC_KEY="<passphrase-do-cofre>" # apenas para .dump.enc

     ./scripts/deploy/pg-logical-restore.sh \
       --host "<host-novo-isolado>" \
       --port 5432 \
       --dbname "<db-novo-isolado>" \
       --user "rewit_migrator" \
       --sslrootcert "/etc/ssl/certs/rewit-pg-ca.pem" \
       --input "/tmp/restore-staging/rewit-logical-YYYYMMDDTHHMMSSZ.dump.enc" \
       --sha256-file "/tmp/restore-staging/rewit-logical-YYYYMMDDTHHMMSSZ.dump.enc.sha256" \
       --decrypt-passphrase-env "REWIT_BACKUP_ENC_KEY"
     ```
   - O script valida SHA-256, descriptografa (se `--decrypt-passphrase-env`), valida o TOC via `pg_restore --list`, comprova que o database destino está vazio, verifica as 5 extensões e as 3 roles runtime, aplica `pg_restore --no-owner --exit-on-error --single-transaction` (filtrando apenas entradas gerenciadas pelo bootstrap administrativo/extensão PostGIS: `EXTENSION`, `COMMENT - EXTENSION`, `COMMENT - SCHEMA public`, `ACL - SCHEMA public` e `TABLE DATA / ACL` de `public.spatial_ref_sys`, preservando integralmente todas as tabelas de aplicação, dados, constraints, índices, triggers, funções e ACLs) e **nunca** usa `--clean` nem executa `DROP DATABASE`.
   - **Para PITR gerenciado:** acionar o restore do provedor para o timestamp alvo `T` na nova instância isolada e confirmar o timestamp real alcançado nos logs do PostgreSQL.
6. **Validar extensões e funcionalidade PostGIS:**
   - Confirmar presença das 5 extensões no schema `public` (`uuid-ossp`, `postgis`, `pg_trgm`, `pgcrypto`, `unaccent`).
   - Executar consulta espacial (`ST_DWithin` / `ST_Distance` sobre `places.coordinates` usando `GEOGRAPHY(Point, 4326)` e leitura em `public.spatial_ref_sys`).
7. **Validar `flyway_schema_history`, versão e checksums:**
   - Verificar que `public.flyway_schema_history` existe, possui `0` linhas com `success = false` e exibe a versão esperada (ex.: `46` para `V1–V46`).
   - Executar o runner oficial `RewitMigrationRunner` contra o banco restaurado para confirmar idempotência (`executadas=0`) e checksums válidos. **Jamais executar `flyway repair`, `baseline` ou `clean` automaticamente.** Se houver divergência de checksum ou versão, interromper o cutover e investigar a causa raiz.
8. **Validar integridade estrutural (constraints, índices, triggers, funções e sequences):**
   - Confirmar a existência das **49 tabelas de aplicação**, constraints ativas, índices GIN/GIST/parciais, triggers de governança (`trg_guard_user_role_assignment`, `trg_guard_auth_session_integrity`, `trg_a_guard_places_governance`, `trg_guard_storage_quarantine_integrity`), triggers `DEFERRABLE INITIALLY DEFERRED` e todas as **5 funções `SECURITY DEFINER`** autorizadas (`V44`/`V45`/`V46`).
   - Confirmar que sequences existentes (se aplicável) não ficaram defasadas.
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
    - Verificar HTTP `200 UP` em `/livez`, `/readyz` e `/actuator/health/readiness`, além de leituras HTTP smoke (ex.: `GET /api/v1/places/{id}`, `GET /api/v1/search`) com resposta íntegra.
13. **Aprovação formal de cutover e plano de retorno:**
    - Revisar todas as evidências das etapas 6–12 com o responsável do incidente.
    - Atualizar a configuração de conexão da produção para a nova instância restaurada, acompanhar métricas/logs de erro (HTTP 5xx, latência, pools `rewit-app-pool`, `rewit-media-pool`, `rewit-mod-pool`) e manter plano de retorno documentado caso surjam falhas pós-cutover.
    - Somente após estabilização, reconciliar eventuais objetos órfãos no Object Storage executando o Storage GC primeiro em modo `dry-run`.
14. **Preservar o banco original até o encerramento formal do incidente:**
    - Manter o banco original inacessível ao tráfego de produção (somente leitura / snapshot forense) até o fechamento oficial do incidente e post-mortem. Somente após aprovação formal do mantenedor a instância antiga pode ser descomissionada.

---

## 5. Controles de Segurança Auditados nos Scripts

Os scripts `scripts/deploy/pg-logical-backup.sh` e `scripts/deploy/pg-logical-restore.sh` aplicam controles fail-closed verificados por testes automatizados:

- **Bloqueio contra gravação em repositório Git:** `pg-logical-backup.sh` aborta imediatamente se o destino de `--output` ou `--sha256-output` estiver dentro de qualquer worktree Git ou diretório ancestral com `.git`, impedindo commits acidentais de dumps com dados de usuários.
- **Permissões restritivas:** executa `umask 077` desde o início e aplica `chmod 0600` aos artefatos finais (`.dump`, `.dump.enc`, `.sha256`).
- **Credenciais fora de linha de comando e logs:** `PGPASSWORD` e a variável indicada em `--encrypt-passphrase-env` / `--decrypt-passphrase-env` são lidos exclusivamente do ambiente (`env:`), jamais via flags CLI (`argv`) e jamais ecoados em stdout/stderr.
- **Separação de papéis:** `pg-logical-backup.sh` rejeita `rewit_app`, `rewit_media` e `rewit_mod`; `pg-logical-restore.sh` rejeita as 3 roles runtime e recusa alvos persistentes conhecidos (`rewit_dev`, `rewit_ext`, `rewit_external_test`, `postgres`, `template0`, `template1`).
- **Proteção contra sobrescrita e destino não vazio:** backup nunca sobrescreve artefatos existentes; restore recusa qualquer database de destino que já contenha tabelas de aplicação ou `flyway_schema_history`.
- **Validação prévia de integridade antes de conectar no destino:** `pg-logical-restore.sh` verifica SHA-256, descriptografa (quando `.enc`) e executa `pg_restore --list` antes mesmo de abrir conexão SQL de escrita no banco alvo, rejeitando dumps corrompidos, truncados, adulterados ou com passphrase incorreta.
- **Limpeza seletiva em falha:** diretórios temporários isolados (`mktemp -d`) são limpos via `trap EXIT` sem deixar dumps descriptografados em disco após erro ou conclusão.

---

## 6. Drill Automatizado Descartável (`backup-restore-drill-test.sh`)

O script [`infrastructure/postgres/tests/backup-restore-drill-test.sh`](../../infrastructure/postgres/tests/backup-restore-drill-test.sh) executa validação ponta a ponta reproduzível em containers descartáveis (Docker ou Podman, zero bancos persistentes, zero portas publicadas no host, credenciais CSPRNG efêmeras e limpeza seletiva pelo `RUN_ID` da própria execução):

- **Parte A — Backup lógico e restore completo + API `prod`:**
  1. Provisiona duas instâncias independentes `postgis/postgis:18-3.6` com TLS mútuo de servidor (`verify-full`): `src` e `dst`.
  2. Executa `01-init-postgis.sql` + `02-create-app-role.sh` (3 roles runtime) + `rewit_migrator` + `rewit_backup` (somente leitura).
  3. Aplica `V1–V46` em `src` exclusivamente via runner oficial `RewitMigrationRunner` e semeia dados sintéticos realistas (usuários, perfis, locais com `GEOGRAPHY(Point, 4326)`, `rateable_targets`, avaliações, `check_ins`, `tags`, `review_tags`) operando sob `rewit_app`.
  4. Executa `pg-logical-backup.sh --encrypt` como `rewit_backup` para diretório temporário fora do Git, validando `0600`, `.sha256` e ausência de segredos em logs.
  5. Valida cenários negativos fail-closed: destino dentro de repo Git, arquivo já existente, passphrase incorreta, checksum adulterado, dump corrompido, dump truncado, database persistente (`rewit_dev`) e database destino não vazio.
  6. Executa `pg-logical-restore.sh` contra `dst` (vazio, pré-provisionado) como `rewit_migrator`.
  7. Audita `dst`: equivalência exata de linhas e coordenadas PostGIS (`ST_DWithin`, `ST_Distance`), `flyway_schema_history` (46 migrations com `0` falhas + reexecução idempotente do `RewitMigrationRunner`), constraints, índices, triggers, 5 funções `SECURITY DEFINER`, `SELECT public.rewit_assert_runtime_privileges()` e comportamento isolado das 3 roles runtime (`rewit_app`, `rewit_media`, `rewit_mod`, incluindo bloqueio de `SET ROLE` e `DELETE` em `auth_sessions`).
  8. Sobe o container/processo real da API (`SPRING_PROFILES_ACTIVE=prod`) apontando para `dst` + Redis 8 TLS + SeaweedFS 4.47 HTTPS, comprovando `200 UP` em `/livez`, `/readyz` e `/actuator/health/readiness`, além de smoke HTTP real `GET /api/v1/places/<id>` retornando o estabelecimento restaurado com dados espaciais intactos.
- **Parte B — Demonstração laboratorial de WAL Archiving + PITR (não gerenciado):**
  - Configura `archive_mode=on` em instância descartável `pitr-src`, realiza `pg_basebackup`, registra dado sintético pré-corte e `T_target`, aplica `DELETE` pós-corte, força `pg_switch_wal()` e restaura em instância nova `pitr-dst` via `recovery_target_time`, comprovando recuperação exata do registro pré-corte e ausência da mutação pós-corte.

---

## 7. Preparação Inicial para `F2-DEPLOY-04.2 — Testes de Carga Automatizados`

> [!NOTE]
> Esta seção registra exclusivamente a inspeção arquitetural preparatória solicitada para a próxima etapa (`F2-DEPLOY-04.2`). **Nenhuma suíte k6 ou Gatling foi implementada ainda.**

### 7.1 Endpoints Críticos Candidatos a Carga

Com base nos 36 controllers REST atuais em `backend/src/main/java/com/rewit/presentation/controller/`:

| Categoria | Endpoints candidatos | Perfil de carga e gargalo principal esperado |
| :--- | :--- | :--- |
| **Leitura pública / descoberta geográfica** | `GET /api/v1/places/{id}`, `GET /api/v1/places/nearby`, `GET /api/v1/places/{placeId}/reviews`, `GET /api/v1/places/{placeId}/media` | Alta taxa de leitura; índices PostGIS `GIST` (`ST_DWithin` / `ST_Distance`), paginação e projeções sem N+1 |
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
