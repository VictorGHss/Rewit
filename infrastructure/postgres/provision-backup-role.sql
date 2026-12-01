-- ==============================================================================
-- REWIT - PROVISIONAMENTO CANÔNICO DA ROLE DEDICADA DE BACKUP LÓGICO (RST-02)
-- ==============================================================================
-- Cria ou endurece de forma idempotente a role dedicada somente leitura para
-- backups lógicos (`rewit_backup` por padrão), compatível tanto com SUPERUSER
-- local quanto com PostgreSQL gerenciado não-superuser (F2-DEPLOY-03.5.1),
-- sem conceder `pg_read_all_data`.
--
-- Modos de execução (`-v mode=...`):
--   * `full` (padrão — SUPERUSER ou conta com CREATEROLE + SET no migrator):
--       cria/endurece a role, define senha (\password), concede CONNECT/USAGE,
--       concede SELECT nas tabelas/sequences existentes e configura
--       ALTER DEFAULT PRIVILEGES FOR ROLE <migrator_user>, auditando tudo.
--   * `role` (conta administrativa gerenciada não-superuser com CREATEROLE):
--       cria/endurece a role, define senha (\password), concede CONNECT/USAGE
--       e audita atributos, zero memberships e zero ownership (PG 16+ não concede
--       SET ROLE automático ao criador da role migrator).
--   * `privileges` (executado pelo próprio `<migrator_user>` ou SUPERUSER):
--       concede SELECT em tabelas/sequences existentes em `public`, configura
--       ALTER DEFAULT PRIVILEGES FOR ROLE <migrator_user> IN SCHEMA public
--       GRANT SELECT ON TABLES/SEQUENCES TO <backup_user> e comprova ambos os
--       registros em `pg_catalog.pg_default_acl` (sem alterar senha).
--
-- Garantias de menor privilégio (fail-closed):
--   * LOGIN, NOSUPERUSER, NOCREATEDB, NOCREATEROLE, NOINHERIT, NOREPLICATION,
--     NOBYPASSRLS.
--   * ZERO memberships próprias (sem `pg_read_all_data`, sem roles runtime/migrator).
--   * ZERO ownership de database, schemas ou objetos.
--   * CONNECT no database, USAGE (sem CREATE) em `public`, SELECT nas tabelas e
--     sequences existentes e futuras do migrator em `public`.
-- ==============================================================================

\set ON_ERROR_STOP on
\if :{?backup_user}
\else
\set backup_user rewit_backup
\endif
\if :{?migrator_user}
\else
\set migrator_user rewit_migrator
\endif
\if :{?mode}
\else
\set mode full
\endif
\if :{?skip_password}
\else
\set skip_password off
\endif

SET rewit.provision_backup_user = :'backup_user';
SET rewit.provision_backup_migrator = :'migrator_user';
SET rewit.provision_backup_mode = :'mode';

DO $$
DECLARE
    v_backup_user TEXT := current_setting('rewit.provision_backup_user');
    v_migrator_user TEXT := current_setting('rewit.provision_backup_migrator');
    v_mode TEXT := current_setting('rewit.provision_backup_mode');
    v_caller_is_super BOOLEAN;
    v_caller_can_createrole BOOLEAN;
    v_caller_can_createdb BOOLEAN;
    v_existing RECORD;
    v_privileged_attrs TEXT;
    v_alter_clauses TEXT;
    v_obj RECORD;
BEGIN
    IF v_mode NOT IN ('full', 'role', 'privileges') THEN
        RAISE EXCEPTION 'Modo inválido em provision-backup-role.sql: % (aceitos: full, role, privileges).', v_mode;
    END IF;

    IF v_backup_user !~ '^[a-z_][a-z0-9_]{0,62}$' THEN
        RAISE EXCEPTION 'Nome de role de backup inválido: use apenas [a-z_][a-z0-9_]* (até 63 caracteres)';
    END IF;
    IF v_backup_user IN ('postgres', 'rewit_app', 'rewit_media', 'rewit_mod')
       OR v_backup_user LIKE 'pg\_%'
       OR v_backup_user = current_user
       OR v_backup_user = v_migrator_user THEN
        RAISE EXCEPTION 'A role de backup (%) não pode coincidir com postgres, pg_*, current_user, migrator ou roles runtime.', v_backup_user;
    END IF;

    IF v_migrator_user !~ '^[a-z_][a-z0-9_]{0,62}$' THEN
        RAISE EXCEPTION 'Nome de role migrator inválido: %', v_migrator_user;
    END IF;

    SELECT r.rolsuper, r.rolcreaterole, r.rolcreatedb
    INTO v_caller_is_super, v_caller_can_createrole, v_caller_can_createdb
    FROM pg_catalog.pg_roles r
    WHERE r.rolname = current_user;

    -- Fase A: criação/endurecimento da role e permissões de entrada (modos full e role)
    IF v_mode IN ('full', 'role') THEN
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_backup_user) THEN
            IF NOT COALESCE(v_caller_is_super, FALSE) AND NOT COALESCE(v_caller_can_createrole, FALSE) THEN
                RAISE EXCEPTION 'A conta % precisa de SUPERUSER ou CREATEROLE para criar a role de backup %.',
                    current_user, v_backup_user;
            END IF;

            IF COALESCE(v_caller_is_super, FALSE) THEN
                EXECUTE format(
                    'CREATE ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
                    v_backup_user);
            ELSE
                v_alter_clauses := 'LOGIN NOINHERIT NOCREATEROLE';
                IF COALESCE(v_caller_can_createdb, FALSE) THEN
                    v_alter_clauses := v_alter_clauses || ' NOCREATEDB';
                END IF;
                EXECUTE format('CREATE ROLE %I WITH %s', v_backup_user, v_alter_clauses);
            END IF;
        ELSE
            IF COALESCE(v_caller_is_super, FALSE) THEN
                EXECUTE format(
                    'ALTER ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS',
                    v_backup_user);
            ELSE
                SELECT r.rolsuper, r.rolreplication, r.rolbypassrls, r.rolcreatedb, r.rolcreaterole
                INTO v_existing
                FROM pg_catalog.pg_roles r
                WHERE r.rolname = v_backup_user;

                SELECT string_agg(attr, ', ')
                INTO v_privileged_attrs
                FROM (VALUES
                    ('SUPERUSER', v_existing.rolsuper),
                    ('REPLICATION', v_existing.rolreplication),
                    ('BYPASSRLS', v_existing.rolbypassrls),
                    ('CREATEDB', v_existing.rolcreatedb AND NOT COALESCE(v_caller_can_createdb, FALSE)),
                    ('CREATEROLE', v_existing.rolcreaterole AND NOT COALESCE(v_caller_can_createrole, FALSE))
                ) AS a(attr, blocked)
                WHERE a.blocked;

                IF v_privileged_attrs IS NOT NULL THEN
                    RAISE EXCEPTION 'A role de backup preexistente % possui atributo(s) privilegiado(s) (%) que a conta % não pode remover.',
                        v_backup_user, v_privileged_attrs, current_user;
                END IF;

                IF COALESCE(v_caller_can_createrole, FALSE) THEN
                    v_alter_clauses := 'LOGIN NOINHERIT NOCREATEROLE';
                    IF COALESCE(v_caller_can_createdb, FALSE) THEN
                        v_alter_clauses := v_alter_clauses || ' NOCREATEDB';
                    END IF;
                    EXECUTE format('ALTER ROLE %I WITH %s', v_backup_user, v_alter_clauses);
                END IF;
            END IF;
        END IF;

        IF COALESCE(v_caller_is_super, FALSE)
           OR pg_catalog.has_database_privilege(current_user, current_database(), 'CREATE')
           OR EXISTS (
               SELECT 1 FROM pg_catalog.pg_database d
               JOIN pg_catalog.pg_roles r ON r.oid = d.datdba
               WHERE d.datname = current_database() AND r.rolname = current_user
           ) THEN
            EXECUTE format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), v_backup_user);
        END IF;

        IF pg_catalog.has_schema_privilege(current_user, 'public', 'USAGE') THEN
            BEGIN
                EXECUTE format('REVOKE CREATE ON SCHEMA public FROM %I', v_backup_user);
            EXCEPTION WHEN insufficient_privilege THEN
                NULL;
            END;
            BEGIN
                EXECUTE format('GRANT USAGE ON SCHEMA public TO %I', v_backup_user);
            EXCEPTION WHEN insufficient_privilege THEN
                NULL;
            END;
        END IF;
    END IF;

    -- Fase B: SELECT em objetos existentes + ALTER DEFAULT PRIVILEGES FOR ROLE migrator (modos full e privileges)
    IF v_mode IN ('full', 'privileges') THEN
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_backup_user) THEN
            RAISE EXCEPTION 'Role de backup % não existe. Execute primeiro em mode=role (ou full).', v_backup_user;
        END IF;

        FOR v_obj IN
            SELECT c.oid, c.relname, c.relkind, pg_catalog.pg_get_userbyid(c.relowner) AS owner_name
            FROM pg_catalog.pg_class c
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE n.nspname = 'public'
              AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
              AND NOT EXISTS (
                  SELECT 1
                  FROM pg_catalog.pg_depend dep
                  WHERE dep.classid = 'pg_catalog.pg_class'::regclass
                    AND dep.objid = c.oid
                    AND dep.deptype = 'e'
              )
        LOOP
            BEGIN
                IF v_obj.relkind = 'S' THEN
                    EXECUTE format('GRANT SELECT ON SEQUENCE public.%I TO %I', v_obj.relname, v_backup_user);
                ELSE
                    EXECUTE format('GRANT SELECT ON TABLE public.%I TO %I', v_obj.relname, v_backup_user);
                END IF;
            EXCEPTION WHEN insufficient_privilege THEN
                -- Não oculta falha de concessão: só prossegue se a role de backup já
                -- comprovar privilégio SELECT efetivo no objeto; caso contrário falha fail-closed.
                IF v_obj.relkind = 'S' THEN
                    IF NOT pg_catalog.has_sequence_privilege(v_backup_user, v_obj.oid, 'SELECT') THEN
                        RAISE EXCEPTION
                            'A conta % não possui autoridade para conceder SELECT na sequence preexistente public.% (owner: %), e % não possui SELECT sobre ela. Execute provision-backup-role.sql em mode=privileges conectado como o owner (%) ou conta administrativa autorizada.',
                            current_user, v_obj.relname, v_obj.owner_name, v_backup_user, v_obj.owner_name;
                    END IF;
                ELSE
                    IF NOT pg_catalog.has_table_privilege(v_backup_user, v_obj.oid, 'SELECT') THEN
                        RAISE EXCEPTION
                            'A conta % não possui autoridade para conceder SELECT na relação preexistente public.% (relkind=%, owner: %), e % não possui SELECT sobre ela. Execute provision-backup-role.sql em mode=privileges conectado como o owner (%) ou conta administrativa autorizada.',
                            current_user, v_obj.relname, v_obj.relkind, v_obj.owner_name, v_backup_user, v_obj.owner_name;
                    END IF;
                END IF;
            END;
        END LOOP;

        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = v_migrator_user) THEN
            RAISE EXCEPTION 'Role migrator % não existe para configurar ALTER DEFAULT PRIVILEGES.', v_migrator_user;
        END IF;

        EXECUTE format(
            'ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT SELECT ON TABLES TO %I',
            v_migrator_user, v_backup_user);
        EXECUTE format(
            'ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT SELECT ON SEQUENCES TO %I',
            v_migrator_user, v_backup_user);
    END IF;
END
$$;

SELECT (:'mode' IN ('full', 'role') AND NOT (:'skip_password' = 'on')) AS should_set_password \gset
\if :should_set_password
\password :backup_user
\endif

-- Auditoria pós-provisionamento (fail-closed)
DO $$
DECLARE
    v_backup_user TEXT := current_setting('rewit.provision_backup_user');
    v_migrator_user TEXT := current_setting('rewit.provision_backup_migrator');
    v_mode TEXT := current_setting('rewit.provision_backup_mode');
    v_role RECORD;
    v_bad_attrs TEXT;
    v_memberships TEXT;
    v_migrator_oid OID;
    v_public_oid OID;
    v_has_table_defacl BOOLEAN := FALSE;
    v_has_seq_defacl BOOLEAN := FALSE;
    v_unreadable_objs TEXT;
BEGIN
    SELECT r.oid, r.rolsuper, r.rolcreaterole, r.rolcreatedb, r.rolreplication,
           r.rolbypassrls, r.rolcanlogin, r.rolinherit
    INTO v_role
    FROM pg_catalog.pg_roles r
    WHERE r.rolname = v_backup_user;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Role de backup % ausente após provisionamento.', v_backup_user;
    END IF;

    SELECT string_agg(attr, ', ')
    INTO v_bad_attrs
    FROM (VALUES
        ('SUPERUSER', v_role.rolsuper),
        ('CREATEROLE', v_role.rolcreaterole),
        ('CREATEDB', v_role.rolcreatedb),
        ('REPLICATION', v_role.rolreplication),
        ('BYPASSRLS', v_role.rolbypassrls),
        ('INHERIT', v_role.rolinherit),
        ('NOLOGIN', NOT v_role.rolcanlogin)
    ) AS a(attr, failed)
    WHERE a.failed;

    IF v_bad_attrs IS NOT NULL THEN
        RAISE EXCEPTION 'Role de backup % ficou com atributo(s) incompatível(is): %', v_backup_user, v_bad_attrs;
    END IF;

    -- Zero memberships próprias (inclusive bloqueia pg_read_all_data implícito)
    SELECT string_agg(g.rolname, ', ' ORDER BY g.rolname)
    INTO v_memberships
    FROM pg_catalog.pg_auth_members am
    JOIN pg_catalog.pg_roles g ON g.oid = am.roleid
    WHERE am.member = v_role.oid;

    IF v_memberships IS NOT NULL THEN
        RAISE EXCEPTION 'Role de backup % possui membership(s) proibida(s): %', v_backup_user, v_memberships;
    END IF;

    IF EXISTS (
        SELECT 1 FROM pg_catalog.pg_database d
        WHERE d.datname = current_database() AND d.datdba = v_role.oid
    ) OR EXISTS (
        SELECT 1 FROM pg_catalog.pg_namespace n
        WHERE n.nspowner = v_role.oid
    ) OR EXISTS (
        SELECT 1 FROM pg_catalog.pg_shdepend d
        WHERE d.refclassid = 'pg_authid'::regclass
          AND d.deptype = 'o'
          AND d.refobjid = v_role.oid
    ) THEN
        RAISE EXCEPTION 'Role de backup % possui ownership indevido de database, schema ou objeto.', v_backup_user;
    END IF;

    IF NOT pg_catalog.has_database_privilege(v_backup_user, current_database(), 'CONNECT') THEN
        RAISE EXCEPTION 'Role de backup % permanece sem CONNECT no database %.', v_backup_user, current_database();
    END IF;

    IF NOT pg_catalog.has_schema_privilege(v_backup_user, 'public', 'USAGE') THEN
        RAISE EXCEPTION 'Role de backup % permanece sem USAGE no schema public.', v_backup_user;
    END IF;

    IF pg_catalog.has_schema_privilege(v_backup_user, 'public', 'CREATE') THEN
        RAISE EXCEPTION 'Role de backup % não pode possuir CREATE no schema public.', v_backup_user;
    END IF;

    IF v_mode IN ('full', 'privileges') THEN
        SELECT r.oid INTO v_migrator_oid FROM pg_catalog.pg_roles r WHERE r.rolname = v_migrator_user;
        SELECT n.oid INTO v_public_oid FROM pg_catalog.pg_namespace n WHERE n.nspname = 'public';

        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_default_acl da
            CROSS JOIN LATERAL aclexplode(da.defaclacl) a
            WHERE da.defaclrole = v_migrator_oid
              AND da.defaclnamespace = v_public_oid
              AND da.defaclobjtype = 'r'
              AND a.grantee = v_role.oid
              AND a.privilege_type = 'SELECT'
        ) INTO v_has_table_defacl;

        SELECT EXISTS (
            SELECT 1
            FROM pg_catalog.pg_default_acl da
            CROSS JOIN LATERAL aclexplode(da.defaclacl) a
            WHERE da.defaclrole = v_migrator_oid
              AND da.defaclnamespace = v_public_oid
              AND da.defaclobjtype = 'S'
              AND a.grantee = v_role.oid
              AND a.privilege_type = 'SELECT'
        ) INTO v_has_seq_defacl;

        IF NOT v_has_table_defacl OR NOT v_has_seq_defacl THEN
            RAISE EXCEPTION 'DEFAULT PRIVILEGES de SELECT para % sobre objetos futuros de % em public não foram confirmados (tables=%, sequences=%).',
                v_backup_user, v_migrator_user, v_has_table_defacl, v_has_seq_defacl;
        END IF;

        -- Auditoria explícita de todas as tabelas, views, matviews, foreign tables e
        -- sequences preexistentes em public fora dos objetos internos de extensões.
        SELECT string_agg(
            format('public.%s(%s, owner=%s)', c.relname, c.relkind, pg_catalog.pg_get_userbyid(c.relowner)),
            ', ' ORDER BY c.relname
        )
        INTO v_unreadable_objs
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'public'
          AND c.relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
          AND NOT EXISTS (
              SELECT 1
              FROM pg_catalog.pg_depend dep
              WHERE dep.classid = 'pg_catalog.pg_class'::regclass
                AND dep.objid = c.oid
                AND dep.deptype = 'e'
          )
          AND (
              (c.relkind = 'S' AND NOT pg_catalog.has_sequence_privilege(v_backup_user, c.oid, 'SELECT'))
              OR (c.relkind <> 'S' AND NOT pg_catalog.has_table_privilege(v_backup_user, c.oid, 'SELECT'))
          );

        IF v_unreadable_objs IS NOT NULL THEN
            RAISE EXCEPTION 'Role de backup % permanece sem privilégio SELECT em objeto(s) preexistente(s) de public: %',
                v_backup_user, v_unreadable_objs;
        END IF;
    END IF;

    RAISE NOTICE 'Role de backup % auditada com sucesso (mode=%)', v_backup_user, v_mode;
END
$$;

RESET rewit.provision_backup_user;
RESET rewit.provision_backup_migrator;
RESET rewit.provision_backup_mode;
