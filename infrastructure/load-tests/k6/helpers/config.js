// Configuração central e variáveis de ambiente dos cenários k6 (F2-DEPLOY-04.2)

export const API_BASE_URL = __ENV.API_BASE_URL || 'http://rewit-api:8080';
export const MGMT_BASE_URL = __ENV.MGMT_BASE_URL || 'http://rewit-api:8081';
export const DATA_DIR = __ENV.LOAD_DATA_DIR || '/data';
export const RUN_ID = __ENV.LOAD_RUN_ID || 'local';
export const MEDIA_ENABLED = (__ENV.LOAD_MEDIA_ENABLED || 'false').toLowerCase() === 'true';
export const MODERATION_ENABLED = (__ENV.LOAD_MODERATION_ENABLED || 'false').toLowerCase() === 'true';
export const DURATION = __ENV.LOAD_DURATION || '';
export const MAX_VUS = parseInt(__ENV.LOAD_MAX_VUS || '0', 10);

export function authHeaders(token, extra = {}) {
  return Object.assign(
    {
      Authorization: `Bearer ${token}`,
      Accept: 'application/json',
    },
    extra
  );
}

export function jsonHeaders(token) {
  const base = {
    'Content-Type': 'application/json',
    Accept: 'application/json',
  };
  if (token) {
    base.Authorization = `Bearer ${token}`;
  }
  return base;
}
