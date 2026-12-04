-- ==============================================================================
-- REWIT - ANÁLISE DE PLANOS DE EXECUÇÃO (EXPLAIN ANALYZE, BUFFERS, FORMAT JSON)
-- ==============================================================================
-- Executa exclusivamente consultas SELECT em transação READ ONLY + ROLLBACK,
-- sem qualquer efeito colateral ou mutação no banco descartável `rewit_load`.
-- Valida o uso real dos índices GIST (PostGIS), GIN trigram (V22), B-Tree (V7)
-- e índices parciais (V12, V14, V18, V42).
-- ==============================================================================

\pset tuples_only on
\pset format unaligned

BEGIN TRANSACTION READ ONLY;

-- 1. PostGIS GIST: descoberta geográfica (PlaceJpaRepository.findNearbyWithDistance)
\echo --QUERY_START:places_nearby_2000m
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT
    p.id,
    p.name,
    ST_Distance(p.coordinates, ST_SetSRID(ST_MakePoint(-46.633308, -23.550520), 4326)::geography) AS distance_meters
FROM places p
WHERE p.status = 'ACTIVE'
  AND p.coordinates IS NOT NULL
  AND ST_DWithin(p.coordinates, ST_SetSRID(ST_MakePoint(-46.633308, -23.550520), 4326)::geography, 2000.0)
ORDER BY ST_Distance(p.coordinates, ST_SetSRID(ST_MakePoint(-46.633308, -23.550520), 4326)::geography) ASC, p.id ASC
LIMIT 20;
\echo --QUERY_END:places_nearby_2000m

-- 2. GIN trigram V22: busca global sem acento (CatalogSearchRepositoryAdapter.search)
\echo --QUERY_START:catalog_search_cafe
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT * FROM (
    SELECT
        p.id AS id,
        p.name AS name,
        GREATEST(
            similarity(rewit_search_normalize(p.name), rewit_search_normalize('cafe')),
            similarity(COALESCE(rewit_search_normalize(p.category), ''), rewit_search_normalize('cafe'))
        ) AS relevance
    FROM places p
    WHERE p.status = 'ACTIVE'
      AND (
            rewit_search_normalize(p.name) LIKE rewit_search_normalize('%cafe%') ESCAPE '\'
            OR rewit_search_normalize(p.category) LIKE rewit_search_normalize('%cafe%') ESCAPE '\'
            OR rewit_search_normalize(p.city) LIKE rewit_search_normalize('%cafe%') ESCAPE '\'
      )
    UNION ALL
    SELECT
        pr.id AS id,
        pr.name AS name,
        GREATEST(
            similarity(rewit_search_normalize(pr.name), rewit_search_normalize('cafe')),
            similarity(COALESCE(rewit_search_normalize(pr.category), ''), rewit_search_normalize('cafe'))
        ) AS relevance
    FROM products pr
    WHERE pr.status = 'ACTIVE'
      AND (
            rewit_search_normalize(pr.name) LIKE rewit_search_normalize('%cafe%') ESCAPE '\'
            OR rewit_search_normalize(pr.category) LIKE rewit_search_normalize('%cafe%') ESCAPE '\'
      )
) ranked
ORDER BY ranked.relevance DESC, ranked.name ASC, ranked.id ASC
LIMIT 20 OFFSET 0;
\echo --QUERY_END:catalog_search_cafe

-- 3. GIN trigram V22: termo curto (2 caracteres)
\echo --QUERY_START:catalog_search_short_sp
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT p.id, p.name
FROM places p
WHERE p.status = 'ACTIVE'
  AND (
        rewit_search_normalize(p.name) LIKE rewit_search_normalize('%sp%') ESCAPE '\'
        OR rewit_search_normalize(p.category) LIKE rewit_search_normalize('%sp%') ESCAPE '\'
        OR rewit_search_normalize(p.city) LIKE rewit_search_normalize('%sp%') ESCAPE '\'
  )
LIMIT 20;
\echo --QUERY_END:catalog_search_short_sp

-- 4. B-Tree V7: listagem paginada de avaliações por RateableTarget (TargetStatsController)
\echo --QUERY_START:target_reviews_rating_desc
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT r.id, rt.rating, r.created_at
FROM reviews r
JOIN review_targets rt ON rt.review_id = r.id
WHERE rt.target_id = (SELECT target_id FROM rateable_target_stats ORDER BY reviews_count DESC, target_id ASC LIMIT 1)
  AND r.status = 'ACTIVE'
  AND r.visibility = 'PUBLIC'
ORDER BY rt.rating DESC, r.created_at DESC, r.id ASC
LIMIT 10;
\echo --QUERY_END:target_reviews_rating_desc

-- 5. Feed V2 social: candidate retrieval com join em user_follows
\echo --QUERY_START:feed_v2_social_candidates
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT r.id, r.user_id, r.context_place_id, r.created_at, r.is_verified_on_site, r.is_anonymous
FROM reviews r
JOIN user_follows uf ON uf.followed_user_id = r.user_id
WHERE uf.follower_user_id = (SELECT follower_user_id FROM user_follows GROUP BY follower_user_id ORDER BY COUNT(*) DESC, follower_user_id ASC LIMIT 1)
  AND r.status = 'ACTIVE'
  AND (r.visibility = 'PUBLIC' OR (r.visibility = 'FOLLOWERS' AND r.is_anonymous = FALSE))
ORDER BY r.created_at DESC, r.id ASC
LIMIT 100;
\echo --QUERY_END:feed_v2_social_candidates

-- 6. Rankings V1 (V42): check-ins por UF (SP)
\echo --QUERY_START:ranking_checkins_sp_week
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT
    DENSE_RANK() OVER (ORDER BY COUNT(c.id) DESC) AS rank_pos,
    p.user_id,
    COUNT(c.id) AS score
FROM check_ins c
JOIN reviews r ON r.id = c.review_id
JOIN places pl ON pl.id = c.place_id
JOIN users u ON u.id = c.user_id
JOIN profiles p ON p.user_id = u.id
WHERE p.show_in_rankings = TRUE
  AND u.account_status = 'ACTIVE'
  AND c.status = 'VERIFIED'
  AND c.verified_at >= NOW() - INTERVAL '7 days'
  AND c.verified_at < NOW() + INTERVAL '1 day'
  AND r.status = 'ACTIVE'
  AND r.visibility = 'PUBLIC'
  AND r.is_anonymous = FALSE
  AND UPPER(TRIM(pl.state)) = 'SP'
GROUP BY p.user_id
ORDER BY score DESC, p.user_id ASC
LIMIT 100;
\echo --QUERY_END:ranking_checkins_sp_week

-- 7. Rankings V1 (V42): votos úteis por UF (SP)
\echo --QUERY_START:ranking_helpful_sp_week
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT
    DENSE_RANK() OVER (ORDER BY COUNT(rx.id) DESC) AS rank_pos,
    p.user_id,
    COUNT(rx.id) AS score
FROM review_reactions rx
JOIN reviews r ON r.id = rx.review_id
JOIN places pl ON pl.id = r.context_place_id
JOIN users author_u ON author_u.id = r.user_id
JOIN profiles p ON p.user_id = author_u.id
JOIN users voter_u ON voter_u.id = rx.user_id
WHERE p.show_in_rankings = TRUE
  AND author_u.account_status = 'ACTIVE'
  AND voter_u.account_status = 'ACTIVE'
  AND rx.user_id != r.user_id
  AND rx.reaction_type = 'HELPFUL'
  AND rx.created_at >= NOW() - INTERVAL '7 days'
  AND rx.created_at < NOW() + INTERVAL '1 day'
  AND r.status = 'ACTIVE'
  AND r.visibility = 'PUBLIC'
  AND r.is_anonymous = FALSE
  AND UPPER(TRIM(pl.state)) = 'SP'
GROUP BY p.user_id
ORDER BY score DESC, p.user_id ASC
LIMIT 100;
\echo --QUERY_END:ranking_helpful_sp_week

-- 8. Discussões V18: listagem paginada de comentários ativos
\echo --QUERY_START:review_discussions_listing
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT d.id, d.parent_id, d.created_at
FROM review_discussions d
WHERE d.review_id = (SELECT review_id FROM review_discussions GROUP BY review_id ORDER BY COUNT(*) DESC, review_id ASC LIMIT 1)
  AND d.status = 'ACTIVE'
ORDER BY d.created_at ASC, d.id ASC
LIMIT 20;
\echo --QUERY_END:review_discussions_listing

-- 9. Outbox V12/V14: consulta de elegíveis PENDING
\echo --QUERY_START:outbox_pending_oldest
EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
SELECT id, created_at
FROM outbox_messages
WHERE status = 'PENDING'
ORDER BY created_at ASC
LIMIT 10;
\echo --QUERY_END:outbox_pending_oldest

ROLLBACK;
