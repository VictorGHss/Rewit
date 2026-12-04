// Carregamento compartilhado em memória (SharedArray) do dataset sintético e credenciais efêmeras

import { SharedArray } from 'k6/data';
import encoding from 'k6/encoding';
import { DATA_DIR } from './config.js';

const manifestBox = new SharedArray('manifest', function () {
  return [JSON.parse(open(`${DATA_DIR}/manifest.json`))];
});

const tokensBox = new SharedArray('tokens', function () {
  return [JSON.parse(open(`${DATA_DIR}/tokens.json`))];
});

const authAccountsBox = new SharedArray('auth_accounts', function () {
  return [JSON.parse(open(`${DATA_DIR}/auth-accounts.json`))];
});

export const manifest = manifestBox[0];
export const tokens = tokensBox[0];
export const authAccounts = authAccountsBox[0];

// Bytes do PNG 16x16 sintético (decodificados uma vez por VU)
let cachedPngBytes = null;
export function getSyntheticPngBytes() {
  if (cachedPngBytes === null) {
    cachedPngBytes = encoding.b64decode(manifest.synthetic_png_base64, 'std', 'b');
  }
  return cachedPngBytes;
}

function safeIndex(index, length) {
  if (!Number.isFinite(index) || length <= 0) {
    return 0;
  }
  return Math.abs(Math.trunc(index)) % length;
}

export function pickUser(index) {
  const users = manifest.users;
  const u = users[safeIndex(index, users.length)];
  return {
    user: u,
    token: tokens.user_tokens[u.id],
  };
}

export function pickPlace(index) {
  const places = manifest.places;
  return places[safeIndex(index, places.length)];
}

export function pickPublicReviewForVoter(index, voterId) {
  const list = manifest.public_reviews;
  const len = list.length;
  const start = safeIndex(index, len);
  for (let offset = 0; offset < len; offset++) {
    const rev = list[(start + offset) % len];
    if (rev.author_id !== voterId) {
      return rev;
    }
  }
  return list[0];
}
