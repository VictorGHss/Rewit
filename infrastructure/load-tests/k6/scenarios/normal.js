// Perfil B: Throughput normal sustentado (~80% leitura, ~15% escrita, ~5% autenticação)
// Inclui ciclo de vida de mídia (SeaweedFS + rewit-media-pool) e moderação opcional (rewit-mod-pool).

import { sleep } from 'k6';
import exec from 'k6/execution';
import { DURATION, MAX_VUS, MEDIA_ENABLED, MODERATION_ENABLED } from '../helpers/config.js';
import { authAccounts, manifest, pickUser } from '../helpers/data.js';
import { resolveNormalBudget } from '../helpers/vu-budget.js';
import {
  runAuthLogin,
  runAuthRefresh,
  runAuthRegister,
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

const testDuration = DURATION || '5m';
const moderationQueueLength = (manifest.moderation_queue || []).length;
const budget = resolveNormalBudget({
  maxVus: MAX_VUS,
  mediaEnabled: MEDIA_ENABLED,
  moderationEnabled: MODERATION_ENABLED,
  moderationQueueLength,
});
const mainVus = budget.mainVus;

const scenarios = {
  normal_traffic: {
    executor: 'constant-vus',
    vus: mainVus,
    duration: testDuration,
    exec: 'normalTraffic',
  },
  auth_normal: {
    executor: 'constant-vus',
    vus: budget.authVus,
    duration: testDuration,
    exec: 'authNormal',
  },
  health_probes: {
    executor: 'constant-vus',
    vus: budget.healthVus,
    duration: testDuration,
    exec: 'healthProbes',
  },
};

if (budget.mediaActive) {
  scenarios.media_lifecycle = {
    executor: 'constant-vus',
    vus: budget.mediaVus,
    duration: testDuration,
    exec: 'mediaLifecycle',
  };
}

if (budget.moderationActive) {
  scenarios.moderation_lifecycle = {
    executor: 'shared-iterations',
    vus: budget.moderationVus,
    iterations: Math.min(moderationQueueLength, 40),
    maxDuration: testDuration,
    exec: 'moderationLifecycle',
  };
}

const thresholds = {
  // Guardrails funcionais sem impor SLAs arbitrários de p95/p99 antes da baseline empírica
  rewit_http_5xx: ['count==0'],
  rewit_http_transport_errors: ['count==0'],
  rewit_http_429: ['count==0'],
  rewit_http_4xx_non_429: ['count==0'],
  checks: ['rate==1'],
};

if (budget.mediaActive) {
  thresholds.rewit_media_pool_ops = ['count>0'];
}
if (budget.moderationActive) {
  thresholds.rewit_mod_pool_ops = ['count>0'];
}

export const options = { scenarios, thresholds };

export function normalTraffic() {
  const iter = exec.vu.iterationInScenario;
  const vuIdx = Math.max(0, (exec.vu.idInTest || 1) - 1);
  // Distribui requisições entre todo o pool de usuários sintéticos (respeitando SEARCH 60/60s e DISCUSSION 15/60s)
  const userSlot = vuIdx + iter * mainVus;
  const { user, token } = pickUser(userSlot);
  const r = (iter * 13 + vuIdx * 7) % 100;

  if (r < 32) {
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

  sleep(0.35);
}

let vuRefreshToken = null;
let vuRegSeq = 0;

export function authNormal() {
  const iter = exec.vu.iterationInScenario;
  const vuIdx = Math.max(0, (exec.vu.idInTest || 1) - 1);
  const accounts = authAccounts.accounts || [];
  if (accounts.length === 0) {
    sleep(1);
    return;
  }

  const myAccount = accounts[vuIdx % accounts.length];
  if (vuRefreshToken === null) {
    vuRefreshToken = myAccount.refreshToken;
  }

  // Pacing conservador: ~1 login a cada 6s, ~1 refresh a cada 18s por conta (<< 30/5min), <= 4 registers/min global
  const mod = iter % 6;
  if (mod === 0 || mod === 2 || mod === 4) {
    runAuthLogin(accounts[(vuIdx + iter) % accounts.length]);
  } else if (mod === 1 || mod === 3) {
    const out = runAuthRefresh(vuRefreshToken);
    vuRefreshToken = out.nextRefreshToken;
  } else if (vuIdx === 0) {
    vuRegSeq += 1;
    runAuthRegister(vuRegSeq, authAccounts.default_password);
  } else {
    runAuthLogin(myAccount);
  }

  sleep(3.0);
}

export function mediaLifecycle() {
  const iter = exec.vu.iterationInScenario;
  // Rotaciona por locais distintos (e seus respectivos criadores) mantendo cada usuário << 10 uploads/60s
  runMediaLifecycle(iter);
  sleep(2.5);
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
