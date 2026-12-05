// Fluxos HTTP aderentes aos contratos reais dos 35 controllers do Rewit (Categorias A–G)

import http from 'k6/http';
import { check } from 'k6';
import { API_BASE_URL, MGMT_BASE_URL, RUN_ID, authHeaders, jsonHeaders } from './config.js';
import { manifest, tokens, getSyntheticPngBytes, pickPlace, pickPublicReviewForVoter, pickUser } from './data.js';
import { recordResponse, mediaPoolOps, modPoolOps } from './metrics.js';

const RANKING_TYPES = ['check-ins', 'places-explored', 'helpful-votes'];
const RANKING_STATES = ['SP', 'RJ', 'MG', 'PR', 'PE'];

// Categoria A: Leitura e descoberta geográfica
export function runCategoryA(seedIdx, token) {
  const place = pickPlace(seedIdx);
  const sub = Math.abs(seedIdx) % 4;
  let res;

  if (sub === 0) {
    res = http.get(`${API_BASE_URL}/api/v1/places/${place.id}`, {
      headers: authHeaders(token),
      tags: { category: 'A_geo', endpoint: 'GET /api/v1/places/{id}' },
    });
    recordResponse(res);
    check(res, { 'A place by id 200': (r) => r.status === 200 });
  } else if (sub === 1) {
    const cluster = manifest.clusters[Math.abs(seedIdx) % manifest.clusters.length];
    const radius = [500, 2000, 10000][Math.abs(seedIdx) % 3];
    res = http.get(
      `${API_BASE_URL}/api/v1/places/nearby?latitude=${cluster.lat}&longitude=${cluster.lon}&radiusMeters=${radius}&limit=20`,
      {
        headers: authHeaders(token),
        tags: { category: 'A_geo', endpoint: 'GET /api/v1/places/nearby' },
      }
    );
    recordResponse(res);
    check(res, { 'A places nearby 200': (r) => r.status === 200 });
  } else if (sub === 2) {
    // Rota real do TargetStatsController (substitui /api/v1/places/{placeId}/reviews inexistente)
    const sort = ['newest', 'rating_desc', 'rating_asc'][Math.abs(seedIdx) % 3];
    res = http.get(`${API_BASE_URL}/api/v1/targets/${place.id}/reviews?page=0&size=10&sort=${sort}`, {
      headers: authHeaders(token),
      tags: { category: 'A_geo', endpoint: 'GET /api/v1/targets/{id}/reviews' },
    });
    recordResponse(res);
    check(res, { 'A target reviews 200': (r) => r.status === 200 });
  } else {
    res = http.get(`${API_BASE_URL}/api/v1/places/${place.id}/media`, {
      headers: authHeaders(token),
      tags: { category: 'A_geo', endpoint: 'GET /api/v1/places/{id}/media' },
    });
    recordResponse(res);
    check(res, { 'A place media 200': (r) => r.status === 200 });
  }
  return res;
}

// Categoria B: Busca textual (rate-limited SEARCH: 60/60s por usuário)
export function runCategoryB(seedIdx, token) {
  const term = manifest.search_terms[Math.abs(seedIdx) % manifest.search_terms.length];
  const res = http.get(`${API_BASE_URL}/api/v1/search?q=${encodeURIComponent(term)}&page=0&size=20`, {
    headers: authHeaders(token),
    tags: { category: 'B_search', endpoint: 'GET /api/v1/search' },
  });
  recordResponse(res);
  check(res, { 'B search 200': (r) => r.status === 200 });
  return res;
}

// Categoria C: Feed V2 (social + cold start) e Rankings V1
export function runCategoryC(seedIdx, token) {
  const sub = Math.abs(seedIdx) % 2;
  let res;
  if (sub === 0) {
    res = http.get(`${API_BASE_URL}/api/v2/feed?page=0&size=10`, {
      headers: authHeaders(token),
      tags: { category: 'C_feed_rankings', endpoint: 'GET /api/v2/feed' },
    });
    recordResponse(res);
    check(res, { 'C feed v2 200': (r) => r.status === 200 });
  } else {
    const rtype = RANKING_TYPES[Math.abs(seedIdx) % RANKING_TYPES.length];
    const state = RANKING_STATES[Math.abs(seedIdx) % RANKING_STATES.length];
    const period = Math.abs(seedIdx) % 3 === 0 ? 'MONTH' : 'WEEK';
    res = http.get(`${API_BASE_URL}/api/v1/rankings/${rtype}?state=${state}&period=${period}&page=0&size=20`, {
      headers: authHeaders(token),
      tags: { category: 'C_feed_rankings', endpoint: `GET /api/v1/rankings/${rtype}` },
    });
    recordResponse(res);
    check(res, { 'C ranking 200': (r) => r.status === 200 });
  }
  return res;
}

// Categoria D: Leitura de avaliações e árvore de discussões
export function runCategoryD(seedIdx, token, voterId) {
  const rev = pickPublicReviewForVoter(seedIdx, voterId);
  const sub = Math.abs(seedIdx) % 2;
  let res;
  if (sub === 0) {
    res = http.get(`${API_BASE_URL}/api/v1/reviews/${rev.id}`, {
      headers: authHeaders(token),
      tags: { category: 'D_reviews_discussions', endpoint: 'GET /api/v1/reviews/{id}' },
    });
    recordResponse(res);
    check(res, { 'D review by id 200': (r) => r.status === 200 });
  } else {
    res = http.get(`${API_BASE_URL}/api/v1/reviews/${rev.id}/discussions?page=0&size=20`, {
      headers: authHeaders(token),
      tags: { category: 'D_reviews_discussions', endpoint: 'GET /api/v1/reviews/{reviewId}/discussions' },
    });
    recordResponse(res);
    check(res, { 'D discussions 200': (r) => r.status === 200 });
  }
  return res;
}

// Categoria E: Autenticação real (login sucesso / refresh sequencial / register)
export function runAuthLogin(account) {
  const payload = JSON.stringify({ email: account.email, password: account.password });
  const res = http.post(`${API_BASE_URL}/api/v1/auth/login`, payload, {
    headers: jsonHeaders(null),
    tags: { category: 'E_auth', endpoint: 'POST /api/v1/auth/login' },
  });
  recordResponse(res);
  check(res, { 'E login 200': (r) => r.status === 200 });
  return res;
}

export function runAuthRefresh(currentRefreshToken) {
  const payload = JSON.stringify({ refreshToken: currentRefreshToken });
  const res = http.post(`${API_BASE_URL}/api/v1/auth/refresh`, payload, {
    headers: jsonHeaders(null),
    tags: { category: 'E_auth', endpoint: 'POST /api/v1/auth/refresh' },
  });
  recordResponse(res);
  check(res, { 'E refresh 200': (r) => r.status === 200 });
  if (res.status === 200) {
    try {
      const body = res.json();
      if (body && body.refreshToken) {
        return { res, nextRefreshToken: body.refreshToken };
      }
    } catch (_) {
      return { res, nextRefreshToken: currentRefreshToken };
    }
  }
  return { res, nextRefreshToken: currentRefreshToken };
}

export function runAuthRegister(uniqueSeq, password) {
  const suffix = `${RUN_ID.replace(/[^a-zA-Z0-9]/g, '').slice(-6)}_${uniqueSeq}`;
  const handle = `lr_${suffix}`.slice(0, 28);
  const email = `load-reg-${suffix}@loadtest.rewit.invalid`;
  const payload = JSON.stringify({
    email,
    password,
    handle,
    displayName: `Usuario Reg ${uniqueSeq}`,
  });
  const res = http.post(`${API_BASE_URL}/api/v1/auth/register`, payload, {
    headers: jsonHeaders(null),
    tags: { category: 'E_auth', endpoint: 'POST /api/v1/auth/register' },
  });
  recordResponse(res);
  check(res, { 'E register 201': (r) => r.status === 201 });
  return res;
}

// Categoria F: Escrita autenticada + leitura de notificações
export function runWriteReview(seedIdx, token) {
  const place = pickPlace(seedIdx);
  const rating = [3.5, 4.0, 4.5, 5.0][Math.abs(seedIdx) % 4];
  const payload = JSON.stringify({
    contextPlaceId: place.id,
    experienceText: `Avaliação sintética de carga #${seedIdx} com experiência positiva.`,
    isAnonymous: false,
    visibility: 'PUBLIC',
    targets: [
      {
        rateableTargetId: place.id,
        rating,
        specificComment: 'Comentário sintético do alvo.',
      },
    ],
  });
  const res = http.post(`${API_BASE_URL}/api/v1/reviews`, payload, {
    headers: jsonHeaders(token),
    tags: { category: 'F_writes', endpoint: 'POST /api/v1/reviews' },
  });
  recordResponse(res);
  check(res, { 'F create review 201': (r) => r.status === 201 });
  return res;
}

export function runWriteHelpful(seedIdx, token, voterId) {
  const rev = pickPublicReviewForVoter(seedIdx, voterId);
  const res = http.post(`${API_BASE_URL}/api/v1/reviews/${rev.id}/helpful`, null, {
    headers: authHeaders(token),
    tags: { category: 'F_writes', endpoint: 'POST /api/v1/reviews/{id}/helpful' },
  });
  recordResponse(res);
  check(res, { 'F helpful 200': (r) => r.status === 200 });
  return res;
}

export function runWriteDiscussion(seedIdx, token, voterId) {
  const rev = pickPublicReviewForVoter(seedIdx, voterId);
  const payload = JSON.stringify({
    content: `Discussão sintética de carga #${seedIdx} dentro dos limites normais.`,
  });
  const res = http.post(`${API_BASE_URL}/api/v1/reviews/${rev.id}/discussions`, payload, {
    headers: jsonHeaders(token),
    tags: { category: 'F_writes', endpoint: 'POST /api/v1/reviews/{reviewId}/discussions' },
  });
  recordResponse(res);
  check(res, { 'F create discussion 201': (r) => r.status === 201 });
  return res;
}

export function runReadNotifications(token) {
  const res = http.get(`${API_BASE_URL}/api/v1/me/notifications?page=0&size=20`, {
    headers: authHeaders(token),
    tags: { category: 'F_writes', endpoint: 'GET /api/v1/me/notifications' },
  });
  recordResponse(res);
  check(res, { 'F notifications 200': (r) => r.status === 200 });
  return res;
}

// Fluxo de ciclo de vida de mídia (exercita SeaweedFS HTTPS + ImageSanitizer + rewit-media-pool)
export function runMediaLifecycle(seedIdx) {
  const place = pickPlace(seedIdx);
  const owner = pickUser(place.owner_user_index);
  const pngBytes = getSyntheticPngBytes();
  const idempKey = `load-media-${RUN_ID}-${seedIdx}`;

  // 1. Upload (rewit-app-pool + ImageSanitizer + SeaweedFS PUT)
  const uploadRes = http.post(
    `${API_BASE_URL}/api/v1/places/${place.id}/media`,
    { file: http.file(pngBytes, 'synthetic.png', 'image/png') },
    {
      headers: {
        Authorization: `Bearer ${owner.token}`,
        Accept: 'application/json',
        'Idempotency-Key': idempKey,
      },
      tags: { category: 'F_media', endpoint: 'POST /api/v1/places/{id}/media' },
    }
  );
  recordResponse(uploadRes);
  const uploaded = check(uploadRes, { 'Media upload 201': (r) => r.status === 201 });
  if (!uploaded) {
    return uploadRes;
  }

  let mediaId = null;
  try {
    mediaId = uploadRes.json('id');
  } catch (_) {
    mediaId = null;
  }
  if (!mediaId) {
    return uploadRes;
  }

  // 2. Definir como capa (PUT /primary -> @MediaLifecycleTransactional -> rewit-media-pool)
  const primaryRes = http.put(`${API_BASE_URL}/api/v1/places/${place.id}/media/${mediaId}/primary`, null, {
    headers: authHeaders(owner.token),
    tags: { category: 'F_media', endpoint: 'PUT /api/v1/places/{id}/media/{mediaId}/primary' },
  });
  recordResponse(primaryRes);
  if (check(primaryRes, { 'Media set primary 200': (r) => r.status === 200 })) {
    mediaPoolOps.add(1);
  }

  // 3. Remover fotografia sintética (DELETE -> mediaLifecycleTransactionExecutor -> rewit-media-pool)
  // Libera o slot abaixo de MAX_MEDIA_PER_PLACE (5) evitando esgotamento durante execuções longas
  const delRes = http.del(`${API_BASE_URL}/api/v1/places/${place.id}/media/${mediaId}`, null, {
    headers: authHeaders(owner.token),
    tags: { category: 'F_media', endpoint: 'DELETE /api/v1/places/{id}/media/{mediaId}' },
  });
  recordResponse(delRes);
  if (check(delRes, { 'Media delete 204': (r) => r.status === 204 })) {
    mediaPoolOps.add(1);
  }
  return delRes;
}

// Fluxo administrativo sintético de moderação (exercita @ModerationTransactional -> rewit-mod-pool)
export function runModerationItem(queueIndex) {
  const queue = manifest.moderation_queue || [];
  if (queueIndex < 0 || queueIndex >= queue.length) {
    return null;
  }
  const item = queue[queueIndex];
  const payload = JSON.stringify({
    action: 'RESTORE_REVIEW',
    reasonCode: 'LOAD_BENCHMARK_RESTORE',
    justification: 'Decisao sintetica de benchmark de carga exercitando o pool rewit-mod-pool com menor privilegio.',
  });
  const res = http.post(`${API_BASE_URL}/api/v1/admin/reviews/${item.review_id}/moderate`, payload, {
    headers: jsonHeaders(tokens.moderator_token),
    tags: { category: 'F_moderation', endpoint: 'POST /api/v1/admin/reviews/{reviewId}/moderate' },
  });
  recordResponse(res);
  if (check(res, { 'Moderation restore 200': (r) => r.status === 200 })) {
    modPoolOps.add(1);
  }
  return res;
}

// Categoria G: Probes de saúde e scrape Prometheus (porta 8080 e porta interna 8081)
export function runCategoryG(seedIdx) {
  const sub = Math.abs(seedIdx) % 3;
  let res;
  if (sub === 0) {
    res = http.get(`${API_BASE_URL}/livez`, {
      tags: { category: 'G_health', endpoint: 'GET /livez' },
    });
    recordResponse(res);
    check(res, { 'G livez 200 UP': (r) => r.status === 200 && r.body.indexOf('"UP"') >= 0 });
  } else if (sub === 1) {
    res = http.get(`${API_BASE_URL}/readyz`, {
      tags: { category: 'G_health', endpoint: 'GET /readyz' },
    });
    recordResponse(res);
    check(res, { 'G readyz 200 UP': (r) => r.status === 200 && r.body.indexOf('"UP"') >= 0 });
  } else {
    res = http.get(`${MGMT_BASE_URL}/actuator/prometheus`, {
      tags: { category: 'G_health', endpoint: 'GET /actuator/prometheus' },
    });
    recordResponse(res);
    check(res, { 'G prometheus 200': (r) => r.status === 200 && r.body.indexOf('hikaricp_connections') >= 0 });
  }
  return res;
}
