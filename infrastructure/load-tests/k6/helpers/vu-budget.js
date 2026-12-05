// Cálculo puro e determinístico do orçamento agregado de VUs (F2-DEPLOY-04.2)
// Garante que --max-vus represente o limite total simultâneo de todos os cenários
// (tráfego principal + auth + health + mídia opcional + moderação opcional).

export const AUTH_VUS = 2;
export const HEALTH_VUS = 1;
export const MEDIA_VUS = 1;
export const MODERATION_VUS = 1;

export const DEFAULT_NORMAL_MAX_VUS = 30;
export const MIN_NORMAL_MAIN_VUS = 1;

export const DEFAULT_STRESS_MAX_VUS = 120;
export const MIN_STRESS_RAMP_VUS = 4;

function normalizeNonNegativeInt(value, fallback = 0) {
  const n = Number(value);
  if (!Number.isFinite(n) || n < 0) {
    return fallback;
  }
  return Math.floor(n);
}

export function computeAuxiliaryBudget({
  mediaEnabled = false,
  moderationEnabled = false,
  moderationQueueLength = 0,
} = {}) {
  const mediaActive = Boolean(mediaEnabled);
  const queueLen = normalizeNonNegativeInt(moderationQueueLength, 0);
  const moderationActive = Boolean(moderationEnabled) && queueLen > 0;

  const authVus = AUTH_VUS;
  const healthVus = HEALTH_VUS;
  const mediaVus = mediaActive ? MEDIA_VUS : 0;
  const moderationVus = moderationActive ? MODERATION_VUS : 0;
  const auxVus = authVus + healthVus + mediaVus + moderationVus;

  return {
    authVus,
    healthVus,
    mediaVus,
    moderationVus,
    mediaActive,
    moderationActive,
    auxVus,
  };
}

export function resolveNormalBudget({
  maxVus = 0,
  mediaEnabled = false,
  moderationEnabled = false,
  moderationQueueLength = 0,
} = {}) {
  const aux = computeAuxiliaryBudget({
    mediaEnabled,
    moderationEnabled,
    moderationQueueLength,
  });
  const requested = normalizeNonNegativeInt(maxVus, 0);
  const totalMaxVus = requested > 0 ? requested : DEFAULT_NORMAL_MAX_VUS;
  const minTotalVus = aux.auxVus + MIN_NORMAL_MAIN_VUS;

  if (totalMaxVus < minTotalVus) {
    throw new Error(
      `Orçamento insuficiente para perfil normal: --max-vus=${totalMaxVus}, mas cenários auxiliares ativos consomem ${aux.auxVus} VUs (auth=${aux.authVus}, health=${aux.healthVus}, media=${aux.mediaVus}, moderation=${aux.moderationVus}) e o tráfego principal exige pelo menos ${MIN_NORMAL_MAIN_VUS} VU (mínimo total: ${minTotalVus}).`
    );
  }

  const mainVus = totalMaxVus - aux.auxVus;
  const peakTotalVus = mainVus + aux.auxVus;

  return {
    ...aux,
    totalMaxVus,
    minTotalVus,
    mainVus,
    peakTotalVus,
  };
}

export function resolveStressBudget({
  maxVus = 0,
  mediaEnabled = false,
  moderationEnabled = false,
  moderationQueueLength = 0,
} = {}) {
  const aux = computeAuxiliaryBudget({
    mediaEnabled,
    moderationEnabled,
    moderationQueueLength,
  });
  const requested = normalizeNonNegativeInt(maxVus, 0);
  const totalMaxVus = requested > 0 ? requested : DEFAULT_STRESS_MAX_VUS;
  const minTotalVus = aux.auxVus + MIN_STRESS_RAMP_VUS;

  if (totalMaxVus < minTotalVus) {
    throw new Error(
      `Orçamento insuficiente para perfil stress: --max-vus=${totalMaxVus}, mas cenários auxiliares ativos consomem ${aux.auxVus} VUs (auth=${aux.authVus}, health=${aux.healthVus}, media=${aux.mediaVus}, moderation=${aux.moderationVus}) e a rampa stress_ramp exige pelo menos ${MIN_STRESS_RAMP_VUS} VUs (mínimo total: ${minTotalVus}).`
    );
  }

  const rampMaxVus = totalMaxVus - aux.auxVus;
  const step1 = Math.max(1, Math.min(rampMaxVus, Math.round(rampMaxVus * 0.2)));
  const step2 = Math.max(step1, Math.min(rampMaxVus, Math.round(rampMaxVus * 0.5)));
  const step3 = Math.max(step2, Math.min(rampMaxVus, Math.round(rampMaxVus * 0.8)));
  const step4 = rampMaxVus;

  const peakTotalVus = Math.max(step1, step2, step3, step4) + aux.auxVus;

  return {
    ...aux,
    totalMaxVus,
    minTotalVus,
    rampMaxVus,
    startVUs: step1,
    stages: [step1, step2, step3, step4],
    peakTotalVus,
  };
}
