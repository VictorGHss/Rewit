# Testes de Carga Automatizados (`F2-DEPLOY-04.2`)

Este documento é a referência canônica da suíte de testes de carga automatizados do **Rewit**, cobrindo a arquitetura descartável em rede isolada, o gerador determinístico de dataset sintético sem PII, o contrato de autenticação verificado empiricamente, os quatro perfis k6 (`smoke`, `normal`, `saturation` e `stress`), a telemetria coletada e a correlação direta com os *decision gates* arquiteturais de [`docs/roadmap/backend-roadmap.md`](../roadmap/backend-roadmap.md#11-decision-gates-critérios-de-decisão-técnica).

---

## 0. Escopo e Princípios Inegociáveis

| Invariante | Contrato implementado |
| :--- | :--- |
| **Infraestrutura 100% descartável** | Sobe PostgreSQL 18 + PostGIS 3.6 com TLS `verify-full`, Redis 8 com TLS (`--tls-port 6380 --port 0`), SeaweedFS 4.47 com HTTPS (`8443`), API real de `infrastructure/docker/backend.Dockerfile` em `SPRING_PROFILES_ACTIVE=prod` e `RewitMigrationRunner` (migrations `V1–V46`). |
| **Isolamento de rede e host** | Rede Docker/Podman criada com `--internal` (zero egress externo durante a execução) e **nenhuma porta publicada no host** para PostgreSQL, Redis, SeaweedFS ou porta de management (`8081`). |
| **Banco alvo exclusivo** | `rewit_load` por padrão, com allowlist sintática (`^[a-z_][a-z0-9_]{0,62}$`) e blocklist fail-closed (`rewit`, `rewit_dev`, `rewit_ext`, `rewit_prod`, `rewit_test`, `rewit_external_test`, `rewit_db`, `postgres`, `template0`, `template1`). Jamais lê `.env` nem acessa bancos persistentes. |
| **Zero alteração em produção** | Nenhum arquivo Java de produção, nenhuma migration `V1–V46`, nenhum validador fail-closed e nenhum rate limit (ADR-013) foram relaxados ou modificados. |
| **Imagens pinadas por digest** | PostgreSQL, Redis, SeaweedFS e `grafana/k6:1.0.0` fixados por versão + `@sha256:<digest>` em [`scripts/load-test.sh`](../../scripts/load-test.sh). |
| **Sem SLAs arbitrários pré-baseline** | Os perfis aplicam guardrails funcionais objetivos (`5xx == 0`, erros de transporte `== 0`, disponibilidade do Redis de rate limit `== 1`, zero exceções JS no k6, zero timeouts HikariCP em perfis não-estresse) e reportam p50/p95/p99 frente aos gates já documentados (`backend-roadmap.md §11`). |

---

## 1. Arquitetura Descartável e Artefatos

```text
scripts/load-test.sh                           # Orquestrador fail-closed (Docker e Podman rootless)
infrastructure/load-tests/
├── seed/generate-seed.py                      # Gerador determinístico de dataset sintético + JWTs efêmeros
├── sql/
│   ├── explain-critical-queries.sql           # 9 consultas SELECT com EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) em READ ONLY
│   └── collect-pg-metrics.sql                 # Snapshot JSON READ ONLY (pg_stat_database/activity/locks + rewit_monitoring.pg_stat_statements)
├── telemetry/
│   ├── collect-metrics.sh                     # Coletor interno (Actuator 8081, PG, Redis TLS, container stats)
│   └── build-report.py                        # Consolidador de deltas e gerador de report.json e report.md (PT-BR)
└── k6/
    ├── helpers/{config,data,metrics,flows,vu-budget}.js # Biblioteca compartilhada de fluxos HTTP, orçamento de VUs e métricas
    └── scenarios/{smoke,normal,saturation,stress}.js
scripts/tests/load-test-script-test.sh         # Suíte de regressão (argumentos, blocklist, determinismo, JWT, relatório e k6 inspect)
.github/workflows/load-benchmark.yml           # Workflow dedicado exclusivamente manual (workflow_dispatch)
```

### 1.1 Imagens Fixadas por Versão e Digest

| Componente | Referência pinada em `scripts/load-test.sh` |
| :--- | :--- |
| PostgreSQL 18 + PostGIS 3.6 | `docker.io/postgis/postgis:18-3.6@sha256:60f6ad1d21ea86a67d47780b9a0d1e1d200500f62b19293fa834d0dea80b8677` |
| Redis 8 (TLS) | `docker.io/library/redis:8-alpine@sha256:3811787313eba226a2ef38658c6ccb91cd5e110edc89c37767de373120a0e5a0` |
| SeaweedFS 4.47 (S3 HTTPS) | `docker.io/chrislusf/seaweedfs:4.47@sha256:ce9e796f1fe6f06968f4c04bdaf8f678dad9c8acdfef3d244133d71bfa6bf882` |
| Grafana k6 1.0.0 | `docker.io/grafana/k6:1.0.0@sha256:72f3a1dc3499819a5c608883f46e4ad8f464ba433969c45bcc97500f7e6a58dc` |
| API Rewit (`prod`) | Construída por `infrastructure/docker/backend.Dockerfile` ou reutilizada via `--image <ref>` |

### 1.2 Isolamento de `pg_stat_statements` e Permissões

- A extensão `pg_stat_statements` é carregada via `shared_preload_libraries=pg_stat_statements` e instalada no schema isolado `rewit_monitoring` (com `REVOKE ALL ON SCHEMA rewit_monitoring FROM PUBLIC;`), preservando o schema `public` 100% idêntico à produção e evitando conflito com a revogação de funções de `V36` e com `rewit_assert_runtime_privileges()`.
- O coletor **nunca** executa `pg_stat_statements_reset()`: captura snapshots `before` e `after` em transações `BEGIN TRANSACTION READ ONLY; ... ROLLBACK;` e calcula os deltas por `queryid`.
- O diretório temporário de execução (`$WORK`) permanece estritamente em modo `0700` (bloqueando a travessia de qualquer outro usuário local no host), com isolamento de segredos TLS por serviço: `ca.key` é descartada imediatamente após emitir os certificados; `rewit-pg` e `rewit-redis` recebem diretórios `0700` próprios com chaves `0600`; `rewit-s3` recebe `certs-s3` exclusivo sob `$WORK` (`0700`) com `s3.key` `0644` (exigido pelo handshake TLS interno do SeaweedFS 4.47, mantido inacessível a outros usuários no host pela proteção `0700` do diretório pai); a API e o `RewitMigrationRunner` montam exclusivamente `certs-public` (`ca.crt` e `truststore.p12`), sem acesso a nenhuma chave privada.
- Credenciais efêmeras jamais trafegam em `argv` de processos filhos: a API recebe suas variáveis via `--env-file` `0600` removido imediatamente após `run -d`; o `redis-server` recebe `requirepass` via arquivo de configuração dedicado (`redis-conf/redis.conf`, diretório `0700` e arquivo `0600`, montado exclusivamente em `rewit-redis` e removido no cleanup), sem `--requirepass` em `argv`; `psql`/`redis-cli` recebem senhas somente por nome de variável (`-e PGPASSWORD`/`-e REDISCLI_AUTH`) e os fluxos de bootstrap HTTP usam stdin (`curl --config -` com validação estrita do formato JWT base64url, `curl --data-binary @-`) e variáveis de ambiente no Python. A única senha efêmera passada em argumentos internos da JVM/`keytool` é `TRUSTSTORE_PASS`, usada exclusivamente para integridade do `truststore.p12` (que contém apenas a CA pública efêmera, sem chaves privadas ou credenciais de acesso).
- Os diretórios efêmeros com tokens e saída do k6 usam permissão `0700` e arquivos `0600` (sem `chmod 0777`): o container k6 executa com `--user "$(id -u):$(id -g)"` (e `--userns=keep-id` em Podman rootless).
- Todos os logs e relatórios passam por auditoria fail-closed contra vazamento de segredos efêmeros (`assert_no_secret_in_file`); em caso de violação, os artefatos de relatório são descartados antes do encerramento (`exit 3`). O teardown remove seletivamente os containers da execução pelo rótulo `rewit.load-test.run-id=<RUN_ID>`, a rede exclusiva e (quando construída localmente pelo script) a imagem temporária em `EXIT`/`HUP`/`INT`/`TERM`.

---

## 2. Contrato Real de Autenticação e Sessão (Verificação Empírica)

Inspeção direta de `SecurityConfig.java`, `JwtTokenService.java`, `AccountStatusPolicy.java`, `ModeratorRolePolicy.java` e `AuthService.java`:

1. **Access tokens stateless HS256**: `SecurityConfig` valida JWTs via `NimbusJwtDecoder` com a chave `JWT_SECRET` decodificada por `SecuritySecretValidator.decodeSecret`, exigindo `iss=rewit-api`, `aud=rewit-clients`, `sub=<userId>`, `role=USER|MODERATOR|ADMIN`, `iat`, `exp` e `jti`, sem consulta à tabela `auth_sessions` durante a autenticação do Bearer token. Mutações de conteúdo validam `users.account_status = 'ACTIVE'` via `AccountStatusPolicy`; rotas administrativas revalidam `role IN ('MODERATOR', 'ADMIN')` e `account_status = 'ACTIVE'` via `ModeratorRolePolicy`.
2. **Prova empírica obrigatória antes do k6**: o `generate-seed.py` assina JWTs HS256 idênticos ao `JwtTokenService` com o `JWT_SECRET` efêmero da execução (descartado no cleanup). Antes de iniciar qualquer cenário k6, `scripts/load-test.sh` executa `GET /api/v1/auth/me` na API real e **aborta em modo fail-closed** se a resposta não for `HTTP 200`.
3. **Categoria E (autenticação real)**: todos os fluxos medidos de `POST /api/v1/auth/register`, `POST /api/v1/auth/login` e `POST /api/v1/auth/refresh` passam pelos endpoints reais da API, exercitando Argon2id (`m=19456, t=2, p=1`), `PASSWORD_PEPPER_SECRET`, `REFRESH_TOKEN_SECRET`, rotação sequencial sem replay em `auth_sessions` e rate limiting distribuído no Redis. Um lote compacto (2 a 8 contas) é registrado via `POST /api/v1/auth/register` durante o bootstrap para alimentar `login` e `refresh` sem violar `REGISTRATION=30/min`.

---

## 3. Dataset Sintético Determinístico (`generate-seed.py`)

O gerador [`infrastructure/load-tests/seed/generate-seed.py`](../../infrastructure/load-tests/seed/generate-seed.py) produz SQL e manifesto JSON determinísticos a partir de `--seed` (padrão `20260402`), usando exclusivamente e-mails `@loadtest.rewit.invalid` (zero PII) e respeitando integralmente todas as constraints e triggers de `V1–V46`:

- **Distribuição geográfica realista**: clusters em cinco capitais brasileiras (São Paulo, Rio de Janeiro, Belo Horizonte, Curitiba e Recife) para exercitar índices `GIST` (`idx_places_coordinates`).
- **Normalização textual (`V22`)**: nomes e categorias em PT-BR com acentuação para exercitar `rewit_search_normalize` e os 5 índices `GIN` trigram.
- **Invariantes de schema**: `check_ins.coordinates = NULL` (`V43`), `reviews` inseridas com `is_verified_on_site = FALSE` promovidas pela trigger `trg_sync_check_in_to_review_verified` (`V3`), `profiles.show_in_rankings = TRUE` em 80% dos perfis e `ranking_configurations.rankings_activated_at = NOW() - 35 days` (`V42`) para popular rankings `WEEK`/`MONTH`.
- **Cobertura dos três pools HikariCP**: cada estabelecimento é vinculado a um criador (`created_by_user_id`) para permitir upload/primary/delete autênticos de um PNG 16x16 sintético (`rewit-media-pool` + SeaweedFS HTTPS), e 1 conta `MODERATOR` isolada + fila dedicada de avaliações `UNDER_REVIEW` permitem exercitar `rewit-mod-pool` sem alterar regras de autorização ou dados de leitura pública.

| Dataset | Usuários | Estabelecimentos | Produtos | Avaliações ativas | Fila `UNDER_REVIEW` | Check-ins | Reações | Discussões |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `small` | 100 | 200 | 100 | 1.000 | 12 | 400 | 600 | 500 |
| `benchmark` | 1.000 | 2.000 | 1.000 | 20.000 | 80 | 5.000 | 15.000 | 10.000 |

---

## 4. Rotas Reais Exercitadas (Categorias A–G)

Todas as rotas foram verificadas diretamente nos **35 controllers** reais em `backend/src/main/java/com/rewit/presentation/controller/`:

| Categoria | Endpoints reais exercitados | Observações de contrato |
| :--- | :--- | :--- |
| **A. Geográfico e catálogo** | `GET /api/v1/places/{id}`, `GET /api/v1/places/nearby`, `GET /api/v1/targets/{id}/reviews`, `GET /api/v1/places/{placeId}/media` | Substitui a rota documental inexistente `/api/v1/places/{placeId}/reviews` pela rota real `GET /api/v1/targets/{id}/reviews`. |
| **B. Busca textual** | `GET /api/v1/search?q=...` | Rate-limited (`SEARCH=60/60s` por usuário); exercita índices GIN trigram `V22`. |
| **C. Feed e rankings** | `GET /api/v2/feed`, `GET /api/v1/rankings/{check-ins\|places-explored\|helpful-votes}` | Cobre usuários com rede social (80%) e cold start (20%) + janelas `WEEK`/`MONTH`. |
| **D. Avaliações e discussões** | `GET /api/v1/reviews/{id}`, `GET /api/v1/reviews/{reviewId}/discussions` | Leitura paginada e árvore de discussões por leitor. |
| **E. Autenticação real** | `POST /api/v1/auth/register`, `POST /api/v1/auth/login`, `POST /api/v1/auth/refresh` | Sem bypass; rotação sequencial de refresh token sem replay. |
| **F. Escrita, mídia e moderação** | `POST /api/v1/reviews`, `POST /api/v1/reviews/{id}/helpful`, `POST /api/v1/reviews/{reviewId}/discussions`, `GET /api/v1/me/notifications`, ciclo de mídia (`POST` upload -> `PUT .../primary` -> `DELETE`) e `POST /api/v1/admin/reviews/{reviewId}/moderate` | Exercita `rewit-app-pool`, `rewit-media-pool` (em `normal`/`stress` ou `--enable-media`) e `rewit-mod-pool` (em `normal`/`stress` ou `--enable-moderation`). |
| **G. Saúde e métricas** | `GET /livez`, `GET /readyz`, `GET http://rewit-api:8081/actuator/prometheus` | Porta `8081` acessada exclusivamente pela rede interna isolada. |

---

## 5. Os Quatro Perfis de Carga

| Perfil | Script k6 | Dataset padrão | Objetivo e guardrails |
| :--- | :--- | :---: | :--- |
| **A — `smoke`** | `scenarios/smoke.js` | `small` | Smoke rápido (~45s, 8 VUs) adequado ao CI: cobre categorias A–G sem 429 (`5xx == 0`, `4xx == 0`, `429 == 0`, transporte `== 0`, `checks == 100%`). |
| **B — `normal`** | `scenarios/normal.js` | `benchmark` | Throughput sustentado (~80% leitura, ~15% escrita, ~5% auth) + ciclo de vida de mídia (`rewit-media-pool`) e moderação (`rewit-mod-pool`). Exige `5xx == 0`, `429 == 0`, `rewit_media_pool_ops > 0` e `rewit_mod_pool_ops > 0`. |
| **C — `saturation`** | `scenarios/saturation.js` | `small` | Saturação controlada e isolada das 5 ações protegidas (`SEARCH`, `DISCUSSION_CREATION`, `LOGIN`, `REFRESH`, `REGISTRATION`): exige `429 > 0` em todas as 5 ações com `code=RATE_LIMIT_EXCEEDED` e `Retry-After >= 1`, `5xx == 0` e `0` erros de transporte. |
| **D — `stress`** | `scenarios/stress.js` | `benchmark` | Rampa progressiva em degraus sob demanda para identificar ponto de inflexão de CPU, pools HikariCP, PG e Redis mantendo `5xx == 0` e transporte `== 0`. |

### 5.1 Orçamento Total de VUs (`--max-vus`) nos Perfis `normal` e `stress`

Nos perfis **`normal`** e **`stress`**, o parâmetro `--max-vus` (e a entrada `max_vus` de `.github/workflows/load-benchmark.yml`) define o **limite total agregado de VUs simultâneos do teste inteiro**, somando o cenário principal e todos os cenários auxiliares ativos (calculado por `infrastructure/load-tests/k6/helpers/vu-budget.js` e validado antecipadamente em `scripts/load-test.sh` antes de subir containers):

- **Cenários auxiliares contabilizados**: `auth_normal`/`auth_steady` (`2` VUs), `health_probes` (`1` VU), `media_lifecycle` (`1` VU quando `--enable-media` está ativo) e `moderation_lifecycle` (`1` VU quando `--enable-moderation` está ativo **e** a fila `moderation_queue` do dataset não está vazia). Se a fila de moderação estiver vazia, `moderation_lifecycle` não é criado e seu 1 VU permanece disponível para o cenário principal.
- **Defaults**: `30` VUs totais no perfil `normal` e `120` VUs totais no perfil `stress` (ambos com mídia e moderação habilitadas por padrão).
- **Mínimos válidos**: exigem pelo menos `1` VU para `normal_traffic` (`mínimo = auxVus + 1`, ou seja, `4` a `6` VUs) e pelo menos `4` VUs para `stress_ramp` (`mínimo = auxVus + 4`, ou seja, `7` a `9` VUs). Valores abaixo do mínimo são rejeitados em modo fail-closed (`exit 2`) antes da inicialização de containers e também no init do k6.
- **Rampa progressiva do `stress`**: recebe `rampMaxVus = totalMaxVus - auxVus` e calcula os quatro estágios de subida de forma proporcional (`20%`, `50%`, `80%`, `100%` de `rampMaxVus`, monotônicos e limitados a `[1, rampMaxVus]`), sem pisos absolutos capazes de exceder o teto solicitado.

| Combinação de flags (`media` / `moderation`) | Auxiliares (`auth + health + media + mod`) | `normal` padrão (`--max-vus 30`) | Mínimo `normal` | `stress` padrão (`--max-vus 120`) — estágios `stress_ramp` | Mínimo `stress` |
| :--- | :---: | :---: | :---: | :--- | :---: |
| `false` / `false` | `3` (`2+1+0+0`) | `27` principal + `3` aux = **30** | `4` | `117` rampa (`23 → 59 → 94 → 117`) + `3` aux = **120** | `7` |
| `true` / `false` | `4` (`2+1+1+0`) | `26` principal + `4` aux = **30** | `5` | `116` rampa (`23 → 58 → 93 → 116`) + `4` aux = **120** | `8` |
| `false` / `true` (fila > 0) | `4` (`2+1+0+1`) | `26` principal + `4` aux = **30** | `5` | `116` rampa (`23 → 58 → 93 → 116`) + `4` aux = **120** | `8` |
| `true` / `true` (fila > 0, padrão) | `5` (`2+1+1+1`) | `25` principal + `5` aux = **30** | `6` | `115` rampa (`23 → 58 → 92 → 115`) + `5` aux = **120** | `9` |

---

## 6. Execução Local e em CI

### 6.1 Execução Local (Docker ou Podman Rootless)

```bash
# 1. Perfil A (smoke rápido — compatível com CI)
./scripts/load-test.sh --profile smoke --dataset small --report-dir /tmp/rewit-load-smoke

# 2. Perfil C (saturação controlada do rate limiter Redis TLS)
./scripts/load-test.sh --profile saturation --dataset small --report-dir /tmp/rewit-load-sat

# 3. Perfil B (normal com mídia + moderação — teto total efetivo de 30 VUs: 25 principal + 5 auxiliares)
./scripts/load-test.sh --profile normal --dataset benchmark --duration 5m --max-vus 30 --report-dir /tmp/rewit-load-normal

# 4. Perfil D (estresse sob demanda — teto total efetivo de 120 VUs: rampa até 115 + 5 auxiliares)
./scripts/load-test.sh --profile stress --dataset benchmark --duration 2m --max-vus 120 --report-dir /tmp/rewit-load-stress

# Dica: para múltiplas execuções sem reconstruir a imagem Maven a cada rodada:
podman build -f infrastructure/docker/backend.Dockerfile -t rewit-backend:local-load ./backend
LOAD_TEST_RUNTIME=podman ./scripts/load-test.sh --profile smoke --image rewit-backend:local-load --report-dir /tmp/rewit-load-smoke
```

### 6.2 Integração no CI (`.github/workflows/ci.yml` vs `load-benchmark.yml`)

- **PRs e `push` em `main` (`.github/workflows/ci.yml`)**: o escopo `load_smoke` (em `scripts/ci/detect-changes.sh`) ativa o smoke leve (`--profile smoke --dataset small`) dentro do job `backend`, **reutilizando um único build frio** da imagem `infrastructure/docker/backend.Dockerfile` compartilhado com `migration-orchestration-test.sh` (zero builds Maven paralelos redundantes). Após aprovação dos guardrails e da auditoria anti-vazamento, anexa `report.md` ao `$GITHUB_STEP_SUMMARY` e publica explicitamente os 4 relatórios estruturados (`report.md`, `report.json`, `k6-summary.json` e `explain-analyze.txt`) via `actions/upload-artifact` fixada por SHA (`retention-days: 7`, nunca incluindo `tokens.json`, `auth-accounts.json`, chaves TLS ou `$WORK`).
- **Benchmarks dedicados (`.github/workflows/load-benchmark.yml`)**: disparado **exclusivamente** por `workflow_dispatch` (jamais em `pull_request` ou `push`), aceitando os perfis `normal`, `saturation` e `stress` (o perfil `smoke` é executado no `ci.yml` e localmente via `./scripts/load-test.sh --profile smoke`), além de dataset, seed, duração, `max_vus` e flags de mídia/moderação, anexando `report.md` ao `$GITHUB_STEP_SUMMARY` e publicando exclusivamente os 4 arquivos de relatório auditados via `actions/upload-artifact` fixada por SHA (`retention-days: 14`).

---

## 7. Baseline Empírica Inicial (Registro Histórico — Validação em Podman Rootless)

Evidências reais históricas obtidas na entrega inicial de `F2-DEPLOY-04.2` (antes do ajuste de orçamento total agregado de VUs da seção 5.1) contra a imagem `infrastructure/docker/backend.Dockerfile` (`prod`), PostgreSQL 18 + PostGIS 3.6 TLS, Redis 8 TLS e SeaweedFS 4.47 HTTPS (ambiente local Linux, Podman rootless, dataset `small`, seed `20260402`):

| Perfil executado | Duração | Requisições | Throughput | p50 / p95 / p99 | Status HTTP (`2xx / 4xx / 429 / 5xx`) | Cobertura de pools HikariCP (`aquisições delta`) | Gate `backend-roadmap.md §11` |
| :--- | ---: | ---: | ---: | :---: | :---: | :--- | :--- |
| **A — `smoke`** | `46s` | `794` | `17.35 req/s` | `6.51ms / 30.65ms / 91.84ms` | `794 / 0 / 0 / 0` | `app: 1145` (exercitado); `media/mod: monitorados` | Abaixo de ambos os gates (`EXPLAIN max 20.98ms`, `Outbox 1.609 msgs/s`) |
| **C — `saturation`** | `4s` | `186` | `55.99 req/s` | `17.96ms / 58.57ms / 85.72ms` | `133 / 10 / 43 / 0` | `app: 237` (5 ações saturadas, `43/43` `429` com `Retry-After >= 1` e `186` `EVALSHA` média `83.79 µs`) | Abaixo de ambos os gates (`EXPLAIN max 18.661ms`) |
| **B — `normal` (reduzido 60s, 12 VUs, mídia + moderação)** | `62s` | `1.486` | `24.05 req/s` | `6.18ms / 29.17ms / 72.34ms` | `1.486 / 0 / 0 / 0` | `app: 2020`, `media: 68` (48 ops S3/DB), `mod: 32` (12 ops moderação), `0` timeouts | Abaixo de ambos os gates (`EXPLAIN max 16.251ms`, `Outbox 1.774 msgs/s`) |

---

## 8. Limitações Conhecidas e Calibração Futura

1. **Ambiente de runner/host único**: os containers (PostgreSQL, Redis, SeaweedFS, API e k6) compartilham CPU/memória no mesmo host no modo local/CI. Os números obtidos estabelecem baseline comparativa e regressão funcional, mas **não substituem** dimensionamento final em ambiente de homologação com instâncias gerenciadas separadas.
2. **Dataset `benchmark` em perfil `stress` longo**: os perfis completos (`normal` 5m com `benchmark` e `stress` 120 VUs) foram desenhados para execução sob demanda via `.github/workflows/load-benchmark.yml` ou ambiente dedicado, evitando sobrecarregar o CI de PR.
3. **Calibração futura de thresholds de latência**: após acumular múltiplas execuções no ambiente-alvo de homologação, eventuais thresholds de p95/p99 poderão ser calibrados empiricamente sem depender de valores arbitrários.
4. **Provedores externos fora de escopo**: integrações com Google Places e push notifications externas permanecem isoladas (sem tráfego externo em rede `--internal`).
