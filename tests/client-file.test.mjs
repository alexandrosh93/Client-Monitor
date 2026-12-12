import test from 'node:test';
import assert from 'node:assert/strict';
import { encryptClients, readClients } from '../client-file.mjs';

const clients = [{id:1, name:'Example Άλφα', comment:'internal memo', modules:['Sales'], mtg_set:true}];
const pass = 'synthetic test passphrase';

test('encrypted exports round-trip Unicode and use a different salt and nonce each time', async () => {
  const first = await encryptClients(clients, pass);
  const second = await encryptClients(clients, pass);
  assert.ok(!first.includes('Example') && !first.includes('internal memo'));
  assert.notEqual(JSON.parse(first).iv, JSON.parse(second).iv);
  assert.notEqual(JSON.parse(first).salt, JSON.parse(second).salt);
  assert.deepEqual(await readClients(first, pass), clients);
});

test('wrong passphrases, changed ciphertext and short export keys fail', async () => {
  await assert.rejects(encryptClients(clients,'short'));
  const text = await encryptClients(clients, pass);
  await assert.rejects(readClients(text, 'incorrect passphrase'));
  const file = JSON.parse(text);
  file.ciphertext = (file.ciphertext[0]==='A'?'B':'A') + file.ciphertext.slice(1);
  await assert.rejects(readClients(JSON.stringify(file), pass));
});

test('legacy restore maps only client rows and rejects empty, malformed or duplicate files', async () => {
  const old = JSON.stringify({c:clients, audit:[{}]});
  assert.deepEqual(await readClients(old, '', c=>({id:c.id,name:c.name})), [{id:1,name:clients[0].name}]);
  for (const c of [[],[{}],[...clients,...clients],[{id:1,name:'A',modules:'wrong'}]]) {
    await assert.rejects(readClients(JSON.stringify({c}), '', x=>x));
  }
});
