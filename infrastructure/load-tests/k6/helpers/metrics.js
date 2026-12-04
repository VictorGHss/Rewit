// Métricas padronizadas e registro determinístico de status HTTP no k6 (F2-DEPLOY-04.2)

import { Counter } from 'k6/metrics';

export const http2xx = new Counter('rewit_http_2xx');
export const http4xxNon429 = new Counter('rewit_http_4xx_non_429');
export const http429 = new Counter('rewit_http_429');
export const http5xx = new Counter('rewit_http_5xx');
export const httpTransportErrors = new Counter('rewit_http_transport_errors');
export const valid429RetryAfter = new Counter('rewit_429_retry_after_valid');
export const mediaPoolOps = new Counter('rewit_media_pool_ops');
export const modPoolOps = new Counter('rewit_mod_pool_ops');

export function recordResponse(res) {
  // No k6, respostas HTTP 4xx/5xx também preenchem res.error_code (14xx/15xx);
  // falhas reais de transporte/DNS/timeout retornam res.status === 0.
  if (!res || res.status === 0) {
    httpTransportErrors.add(1);
    return;
  }
  if (res.status >= 200 && res.status < 300) {
    http2xx.add(1);
  } else if (res.status === 429) {
    http429.add(1);
  } else if (res.status >= 400 && res.status < 500) {
    http4xxNon429.add(1);
  } else if (res.status >= 500) {
    http5xx.add(1);
  }
}

export function getHeaderCaseInsensitive(headers, name) {
  if (!headers) {
    return null;
  }
  const lower = name.toLowerCase();
  const keys = Object.keys(headers);
  for (let i = 0; i < keys.length; i++) {
    if (keys[i].toLowerCase() === lower) {
      return headers[keys[i]];
    }
  }
  return null;
}

export function isValid429Problem(res) {
  if (!res || res.status !== 429) {
    return false;
  }
  const retryRaw = getHeaderCaseInsensitive(res.headers, 'Retry-After');
  const retryNum = retryRaw !== null ? parseInt(String(retryRaw), 10) : NaN;
  if (!Number.isFinite(retryNum) || retryNum < 1) {
    return false;
  }
  try {
    const body = res.json();
    if (body && body.code === 'RATE_LIMIT_EXCEEDED') {
      valid429RetryAfter.add(1);
      return true;
    }
  } catch (_) {
    return false;
  }
  return false;
}
