// Perfil D: Estresse / Capacidade em degraus progressivos (benchmark dedicado sob demanda)
// Não mistura rajada artificial de autenticação/cadastro com o throughput principal.

import { sleep } from 'k6';
import exec from 'k6/execution';
import { DURATION, MAX_VUS, MEDIA_ENABLED, MODERATION_ENABLED } from '../helpers/config.js';
import { authAccounts, manifest, pickUser } from '../helpers/data.js';
import { resolveStressBudget } from '../helpers/vu-budget.js';
import {
  runAuthLogin,
  runAuthRefresh,
  runCategoryA,
  runCategoryB,
  runCategoryC,
  runCategoryD,
  runCategoryG,
  runMediaLifecycle,
  runModerationItem,
  runReadNotifications,
  runWriteDiscussion,
  runWriteHelpful,
  runWriteReview,
} from '../helpers/flows.js';

const moderationQueueLength = (manifest.moderation_queue || []).length;
const budget = resolveStressBudget({
  maxVus: MAX_VUS,
  mediaEnabled: MEDIA_ENABLED,
  moderationEnabled: MODERATION_ENABLED,
  moderationQueueLength,
});
const rampMaxVus = budget.rampMaxVus;
const [step1, step2, step3, step4] = budget.stages;
const stageDur = DURATION || '2m';

function parseDurationSeconds(raw) {
  const m = /^(\d+)([smh])$/.exec(raw);
  if (!m) {
    return 120;
  }
  const n = parseInt(m[1], 10);
  if (m[2] === 'h') return n * 3600;
  if (m[2] === 'm') return n * 60;
  return n;
}

const totalRampDur = `${parseDurationSeconds(stageDur) * 4 + 30}s`;

const scenarios = {
  stress_ramp: {
    executor: 'ramping-vus',
    startVUs: budget.startVUs,
    stages: [
      { duration: stageDur, target: step1 },
      { duration: stageDur, target: step2 },
      { duration: stageDur, target: step3 },
      { duration: stageDur, target: step4 },
      { duration: '30s', target: 0 },
    ],
    exec: 'stressMix',
  },
  auth_steady: {
    executor: 'constant-vus',
    vus: budget.authVus,
    duration: totalRampDur,
    exec: 'authSteady',
  },
  health_probes: {
    executor: 'constant-vus',
    vus: budget.healthVus,
    duration: totalRampDur,
    exec: 'healthProbes',
  },
};

if (budget.mediaActive) {
  scenarios.media_lifecycle = {
    executor: 'constant-vus',
    vus: budget.mediaVus,
    duration: totalRampDur,
    exec: 'mediaLifecycle',
  };
}

if (budget.moderationActive) {
  scenarios.moderation_lifecycle = {
    executor: 'shared-iterations',
    vus: budget.moderationVus,
    iterations: moderationQueueLength,
    maxDuration: totalRampDur,
    exec: 'moderationLifecycle',
  };
}

export const options = {
  scenarios,
  thresholds: {
    // No estresse, medimos ponto de inflexão sem falhar por SLAs artificiais, mantendo integridade de 5xx/erros de rede
    rewit_http_5xx: ['count==0'],
    rewit_http_transport_errors: ['count==0'],
  },
};

export function stressMix() {
  const iter = exec.vu.iterationInScenario;
  const vuIdx = Math.max(0, (exec.vu.idInTest || 1) - 1);
  const userSlot = vuIdx + iter * rampMaxVus;
  const { user, token } = pickUser(userSlot);
  const r = (iter * 17 + vuIdx * 11) % 100;

  if (r < 34) {
    runCategoryA(userSlot + r, token);
  } else if (r < 44) {
    runCategoryB(userSlot, token);
  } else if (r < 64) {
    runCategoryC(userSlot + r, token);
  } else if (r < 76) {
    runCategoryD(userSlot, token, user.id);
  } else if (r < 84) {
    runReadNotifications(token);
  } else if (r < 90) {
    runWriteReview(userSlot, token);
  } else if (r < 96) {
    runWriteHelpful(userSlot, token, user.id);
  } else {
    runWriteDiscussion(userSlot, token, user.id);
  }

  sleep(0.15);
}

let stressRefreshToken = null;

export function authSteady() {
  const iter = exec.vu.iterationInScenario;
  const vuIdx = Math.max(0, (exec.vu.idInTest || 1) - 1);
  const accounts = authAccounts.accounts || [];
  if (accounts.length === 0) {
    sleep(1);
    return;
  }
  const acc = accounts[vuIdx % accounts.length];
  if (stressRefreshToken === null) {
    stressRefreshToken = acc.refreshToken;
  }
  if (iter % 2 === 0) {
    runAuthLogin(accounts[(vuIdx + iter) % accounts.length]);
  } else {
    const out = runAuthRefresh(stressRefreshToken);
    stressRefreshToken = out.nextRefreshToken;
  }
  sleep(4.0);
}

export function mediaLifecycle() {
  const iter = exec.vu.iterationInScenario;
  runMediaLifecycle(iter);
  sleep(3.0);
}

export function moderationLifecycle() {
  const idx = exec.scenario.iterationInTest;
  runModerationItem(idx);
  sleep(2.0);
}

export function healthProbes() {
  const iter = exec.vu.iterationInScenario;
  runCategoryG(iter);
  sleep(2.0);
}
