// Client-only export. No credentials, account data or audit history.
export const maxBytes = 20 * 1024 * 1024;
const format = 'client-monitor/aes-gcm-v1';
const encoder = new TextEncoder();
const encode = bytes => {
  let binary = '';
  for (let i=0; i<bytes.length; i+=16384) binary += String.fromCharCode(...bytes.subarray(i,i+16384));
  return btoa(binary);
};
const decode = text => Uint8Array.from(atob(text), ch => ch.charCodeAt(0));

async function derive(password, salt) {
  const material = await crypto.subtle.importKey('raw', encoder.encode(password), 'PBKDF2', false, ['deriveKey']);
  return crypto.subtle.deriveKey(
    { name:'PBKDF2', hash:'SHA-256', salt, iterations:600000 }, material,
    { name:'AES-GCM', length:256 }, false, ['encrypt','decrypt']
  );
}

export async function encryptClients(rows, password) {
  if (password.trim().length < 14) throw new Error('Use at least 14 characters.');
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const key = await derive(password, salt);
  const bytes = encoder.encode(JSON.stringify(rows));
  const sealed = await crypto.subtle.encrypt({name:'AES-GCM', iv}, key, bytes);
  const file = JSON.stringify({format, salt:encode(salt), iv:encode(iv), ciphertext:encode(new Uint8Array(sealed))});
  if (file.length > maxBytes) throw new Error('Client export exceeds the import limit.');
  return file;
}

export async function readClients(text, password, fromLegacy) {
  const file = JSON.parse(text);
  let rows;
  if (file.format === format) {
    const iv = decode(file.iv), salt = decode(file.salt);
    if (!password || iv.length !== 12 || salt.length !== 16) throw new Error('Invalid file or passphrase.');
    const key = await derive(password, salt);
    const plain = await crypto.subtle.decrypt({name:'AES-GCM', iv}, key, decode(file.ciphertext));
    rows = JSON.parse(new TextDecoder().decode(plain));
  } else if (!file.format && Array.isArray(file.c)) {
    // Older exports use the browser's field names.
    rows = file.c.map(fromLegacy);
  }
  if (!Array.isArray(rows) || !rows.length) throw new Error('No clients.');
  const ids = new Set();
  for (const row of rows) {
    if (!Number.isSafeInteger(row.id) || ids.has(row.id) || typeof row.name !== 'string' || !row.name.trim()
        || (row.modules != null && (!Array.isArray(row.modules) || row.modules.some(m => typeof m !== 'string')))) {
      throw new Error('Invalid client.');
    }
    ids.add(row.id);
  }
  return rows;
}
