-- ==============================================================================
-- REWIT - COLETA SOMENTE LEITURA DE MÉTRICAS POSTGRESQL (F2-DEPLOY-04.2)
-- ==============================================================================
-- Produz um único documento JSON contendo snapshot de:
--   - pg_stat_statements (sem reset global; deltas calculados entre antes/depois)
--   - pg_stat_database (cache hit ratio, commits, rollbacks, deadlocks, temp_files)
--   - pg_stat_activity (conexões por estado e wait_event_type)
--   - pg_locks (contagem de locks concedidos e aguardando)
-- ==============================================================================

\pset tuples_only on
\pset format unaligned

BEGIN TRANSACTION READ ONLY;

SELECT json_build_object(
    'captured_at', NOW(),
    'database', current_database(),
    'stat_database', (
        SELECT json_build_object(
            'numbackends', numbackends,
            'xact_commit', xact_commit,
            'xact_rollback', xact_rollback,
            'blks_read', blks_read,
            'blks_hit', blks_hit,
            'cache_hit_ratio', CASE
                WHEN (blks_hit + blks_read) > 0
                THEN ROUND((blks_hit::numeric / (blks_hit + blks_read)) * 100.0, 2)
                ELSE 100.0
            END,
            'deadlocks', deadlocks,
            'temp_files', temp_files,
            'temp_bytes', temp_bytes
        )
        FROM pg_stat_database
        WHERE datname = current_database()
    ),
    'activity_by_state', COALESCE((
        SELECT json_agg(row_to_json(a))
        FROM (
            SELECT
                COALESCE(usename, 'unknown') AS usename,
                COALESCE(state, 'unknown') AS state,
                COALESCE(wait_event_type, 'none') AS wait_event_type,
                COUNT(*) AS count
            FROM pg_stat_activity
            WHERE datname = current_database()
            GROUP BY usename, state, wait_event_type
            ORDER BY count DESC
        ) a
    ), '[]'::json),
    'locks_summary', COALESCE((
        SELECT json_agg(row_to_json(l))
        FROM (
            SELECT mode, granted, COUNT(*) AS count
            FROM pg_locks
            WHERE database = (SELECT oid FROM pg_database WHERE datname = current_database())
            GROUP BY mode, granted
            ORDER BY granted ASC, count DESC
        ) l
    ), '[]'::json),
    'stat_statements', COALESCE((
        SELECT json_agg(row_to_json(s))
        FROM (
            SELECT
                queryid::text AS queryid,
                calls,
                ROUND(total_exec_time::numeric, 3) AS total_exec_time_ms,
                ROUND(mean_exec_time::numeric, 3) AS mean_exec_time_ms,
                ROUND(max_exec_time::numeric, 3) AS max_exec_time_ms,
                rows,
                shared_blks_hit,
                shared_blks_read,
                LEFT(regexp_replace(query, '\s+', ' ', 'g'), 180) AS query_sample
            FROM rewit_monitoring.pg_stat_statements
            WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
              AND query NOT ILIKE '%pg_stat_%'
              AND query NOT ILIKE '%pg_locks%'
            ORDER BY total_exec_time DESC
            LIMIT 40
        ) s
    ), '[]'::json)
);

ROLLBACK;
