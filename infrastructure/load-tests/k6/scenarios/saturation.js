// Perfil C: Saturação controlada e isolada do Rate Limiting Distribuído (ADR-013)
// Valida separadamente as 5 ações alvo: SEARCH, DISCUSSION_CREATION, LOGIN, REGISTRATION e REFRESH.
// Verifica HTTP 429, code=RATE_LIMIT_EXCEEDED, header Retry-After >= 1 e ausência de replay de refresh token.

import http from 'k6/http';
import { check } from 'k6';
import exec from 'k6/execution';
import { Counter } from 'k6/metrics';
import { API_BASE_URL, RUN_ID, authHeaders, jsonHeaders } from '../helpers/config.js';
import { authAccounts, pickPublicReviewForVoter, pickUser } from '../helpers/data.js';
import { isValid429Problem, recordResponse } from '../helpers/metrics.js';

// 401 (login com senha incorreta) e 429 (saturação esperada) fazem parte do contrato deste perfil
http.setResponseCallback(http.expectedStatuses(200, 201, 401, 429));

const satSearch429 = new Counter('sat_search_429');
const satDiscussion429 = new Counter('sat_discussion_429');
const satLogin429 = new Counter('sat_login_429');
const satRegistration429 = new Counter('sat_registration_429');
const satRefresh429 = new Counter('sat_refresh_429');
const sat429InvalidContract = new Counter('sat_429_invalid_contract');

export const options = {
  scenarios: {
    sat_search: {
      executor: 'per-vu-iterations',
      vus: 1,
      iterations: 75, // Limite real: 60 / 60s por usuário
      maxDuration: '60s',
      exec: 'saturateSearch',
    },
    sat_discussion: {
      executor: 'per-vu-iterations',
      vus: 1,
      iterations: 22, // Limite real: 15 / 60s por usuário
      maxDuration: '60s',
      exec: 'saturateDiscussion',
    },
    sat_login: {
      executor: 'per-vu-iterations',
      vus: 1,
      iterations: 15, // Limite real: 10 falhas / 15m por e-mail
      maxDuration: '60s',
      exec: 'saturateLogin',
    },
    sat_refresh: {
      executor: 'per-vu-iterations',
      vus: 1,
      iterations: 36, // Limite real: 30 rotações / 5m por usuário (sequencial, sem replay)
      maxDuration: '60s',
      exec: 'saturateRefresh',
    },
    sat_registration: {
      executor: 'per-vu-iterations',
      vus: 1,
      iterations: 38, // Limite real: 30 / 60s global
      maxDuration: '90s',
      startTime: '2s',
      exec: 'saturateRegistration',
    },
  },
  thresholds: {
    rewit_http_5xx: ['count==0'],
    rewit_http_transport_errors: ['count==0'],
    sat_429_invalid_contract: ['count==0'],
    sat_search_429: ['count>0'],
    sat_discussion_429: ['count>0'],
    sat_login_429: ['count>0'],
    sat_refresh_429: ['count>0'],
    sat_registration_429: ['count>0'],
    checks: ['rate==1'],
  },
};

function verify429(res, actionCounter, label) {
  if (res.status === 429) {
    actionCounter.add(1);
    const valid = isValid429Problem(res);
    if (!valid) {
      sat429InvalidContract.add(1);
    }
    check(res, {
      [`${label} 429 contrato RFC7807 + Retry-After>=1`]: () => valid,
    });
    return true;
  }
  return false;
}

export function saturateSearch() {
  // Usuário dedicado índice 0
  const { token } = pickUser(0);
  const res = http.get(`${API_BASE_URL}/api/v1/search?q=cafe&page=0&size=10`, {
    headers: authHeaders(token),
    tags: { category: 'C_sat_search', endpoint: 'GET /api/v1/search' },
  });
  recordResponse(res);
  if (!verify429(res, satSearch429, 'SEARCH')) {
    check(res, { 'SEARCH permitido 200': (r) => r.status === 200 });
  }
}

export function saturateDiscussion() {
  // Usuário dedicado índice 1
  const { user, token } = pickUser(1);
  const rev = pickPublicReviewForVoter(1, user.id);
  const iter = exec.vu.iterationInScenario;
  const payload = JSON.stringify({ content: `Saturacao controlada de comentarios #${iter}` });
  const res = http.post(`${API_BASE_URL}/api/v1/reviews/${rev.id}/discussions`, payload, {
    headers: jsonHeaders(token),
    tags: { category: 'C_sat_discussion', endpoint: 'POST /api/v1/reviews/{reviewId}/discussions' },
  });
  recordResponse(res);
  if (!verify429(res, satDiscussion429, 'DISCUSSION_CREATION')) {
    check(res, { 'DISCUSSION permitido 201': (r) => r.status === 201 });
  }
}

export function saturateLogin() {
  // E-mail dedicado sintético com credencial propositalmente inválida derivada do RUN_ID
  // para atingir o limite real de 10 falhas / 15min sem gravar literais de senha no código
  const payload = JSON.stringify({
    email: 'sat-login-target@loadtest.rewit.invalid',
    password: `Invalid-${RUN_ID}-Probe!`,
  });
  const res = http.post(`${API_BASE_URL}/api/v1/auth/login`, payload, {
    headers: jsonHeaders(null),
    tags: { category: 'C_sat_login', endpoint: 'POST /api/v1/auth/login' },
  });
  recordResponse(res);
  if (!verify429(res, satLogin429, 'LOGIN')) {
    check(res, { 'LOGIN falha esperada 401': (r) => r.status === 401 });
  }
}

let satRefreshToken = null;

export function saturateRefresh() {
  // Conta real dedicada índice 0, com rotação estritamente sequencial (zero replay):
  // quando o 31º refresh recebe 429, o AuthService faz rollback sem consumir o token atual.
  const accounts = authAccounts.accounts || [];
  if (satRefreshToken === null) {
    satRefreshToken = accounts[0].refreshToken;
  }
  const payload = JSON.stringify({ refreshToken: satRefreshToken });
  const res = http.post(`${API_BASE_URL}/api/v1/auth/refresh`, payload, {
    headers: jsonHeaders(null),
    tags: { category: 'C_sat_refresh', endpoint: 'POST /api/v1/auth/refresh' },
  });
  recordResponse(res);
  if (!verify429(res, satRefresh429, 'REFRESH')) {
    const ok = check(res, { 'REFRESH rotacionado 200': (r) => r.status === 200 });
    if (ok) {
      const next = res.json('refreshToken');
      if (next) {
        satRefreshToken = next;
      }
    }
  }
}

export function saturateRegistration() {
  const iter = exec.vu.iterationInScenario;
  const tag = RUN_ID.replace(/[^a-zA-Z0-9]/g, '').slice(-6);
  const payload = JSON.stringify({
    email: `sat-reg-${tag}-${iter}@loadtest.rewit.invalid`,
    password: authAccounts.default_password,
    handle: `sr_${tag}_${iter}`.slice(0, 28),
    displayName: `Sat Reg ${iter}`,
  });
  const res = http.post(`${API_BASE_URL}/api/v1/auth/register`, payload, {
    headers: jsonHeaders(null),
    tags: { category: 'C_sat_registration', endpoint: 'POST /api/v1/auth/register' },
  });
  recordResponse(res);
  if (!verify429(res, satRegistration429, 'REGISTRATION')) {
    check(res, { 'REGISTRATION permitido 201': (r) => r.status === 201 });
  }
}
