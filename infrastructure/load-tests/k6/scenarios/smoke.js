// Perfil A: Smoke de carga curto, determinístico e adequado ao CI (F2-DEPLOY-04.2)
// Cobertura funcional das categorias A–G sem serviços externos e sem 429 esperado.

import { sleep } from 'k6';
import exec from 'k6/execution';
import { DURATION } from '../helpers/config.js';
import { authAccounts, pickUser } from '../helpers/data.js';
import {
  runAuthLogin,
  runAuthRefresh,
  runAuthRegister,
  runCategoryA,
  runCategoryB,
  runCategoryC,
  runCategoryD,
  runCategoryG,
  runReadNotifications,
  runWriteDiscussion,
  runWriteHelpful,
  runWriteReview,
} from '../helpers/flows.js';

const mainDuration = DURATION || '45s';

export const options = {
  scenarios: {
    main_mix: {
      executor: 'constant-vus',
      vus: 6,
      duration: mainDuration,
      exec: 'mainMix',
    },
    auth_real: {
      executor: 'constant-vus',
      vus: 1,
      duration: mainDuration,
      exec: 'authReal',
    },
    health_probes: {
      executor: 'constant-vus',
      vus: 1,
      duration: mainDuration,
      exec: 'healthProbes',
    },
  },
  thresholds: {
    // Guardrails funcionais objetivos (sem SLAs arbitrários de p95/p99 antes da baseline)
    rewit_http_5xx: ['count==0'],
    rewit_http_transport_errors: ['count==0'],
    rewit_http_429: ['count==0'],
    rewit_http_4xx_non_429: ['count==0'],
    checks: ['rate==1'],
  },
};

export function mainMix() {
  const iter = exec.vu.iterationInScenario;
  const vuIdx = Math.max(0, (exec.vu.idInTest || 1) - 1);
  // Rotaciona por múltiplos usuários sintéticos para permanecer muito abaixo de SEARCH (60/60s) e DISCUSSION (15/60s)
  const userSlot = vuIdx + iter * 6;
  const { user, token } = pickUser(userSlot);
  const bucket = (iter * 7 + vuIdx) % 20;

  if (bucket < 7) {
    // 35% Categoria A (geográfico/catálogo)
    runCategoryA(userSlot + bucket, token);
  } else if (bucket < 9) {
    // 10% Categoria B (busca textual GIN V22)
    runCategoryB(userSlot, token);
  } else if (bucket < 13) {
    // 20% Categoria C (Feed V2 social + cold start e Rankings V1)
    runCategoryC(userSlot + bucket, token);
  } else if (bucket < 15) {
    // 10% Categoria D (avaliações e discussões)
    runCategoryD(userSlot, token, user.id);
  } else if (bucket === 15) {
    runWriteReview(userSlot, token);
  } else if (bucket === 16) {
    runWriteHelpful(userSlot, token, user.id);
  } else if (bucket === 17) {
    runWriteDiscussion(userSlot, token, user.id);
  } else {
    runReadNotifications(token);
  }

  sleep(0.35);
}

// Estado local do VU de autenticação real (rotação sequencial de refresh token sem replay)
let currentRefreshToken = null;
let registerCount = 0;

export function authReal() {
  const iter = exec.vu.iterationInScenario;
  const accounts = authAccounts.accounts || [];
  if (accounts.length === 0) {
    sleep(1);
    return;
  }

  if (currentRefreshToken === null) {
    currentRefreshToken = accounts[0].refreshToken;
  }

  const step = iter % 4;
  if (step === 0 || step === 2) {
    const acc = accounts[iter % accounts.length];
    runAuthLogin(acc);
  } else if (step === 1) {
    const out = runAuthRefresh(currentRefreshToken);
    currentRefreshToken = out.nextRefreshToken;
  } else if (registerCount < 4) {
    // Limite global REGISTRATION=30/min: mantém <= 4 cadastros no smoke (+ bootstrap <= 10 no total)
    registerCount += 1;
    runAuthRegister(registerCount, authAccounts.default_password);
  } else {
    const acc = accounts[iter % accounts.length];
    runAuthLogin(acc);
  }

  sleep(2.5);
}

export function healthProbes() {
  const iter = exec.vu.iterationInScenario;
  runCategoryG(iter);
  sleep(1.5);
}
