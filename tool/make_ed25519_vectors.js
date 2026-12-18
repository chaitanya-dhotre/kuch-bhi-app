// Makes native/kb_signal/tests/vectors/ed25519.json with tweetnacl-js 1.0.3, the library the
// P4 server hook uses (signal-protocol.md P2). Run once; the file is committed and fixed.
//
//   npm install tweetnacl@1.0.3   (in a scratch folder)
//   NODE_PATH=<scratch>/node_modules node tool/make_ed25519_vectors.js
//
// "plain" entries: a fixed seed and message. "reset" entries: the reset key derived from a
// recovery key and user id exactly as §5 says (HKDF-SHA256, salt "kuchbhi-rk-v3|<uid>",
// info "kuchbhi reset ed25519 v1"), so kb_reset_sign must give the same signature.
const crypto = require('crypto');
const fs = require('fs');
const path = require('path');
const nacl = require('tweetnacl');

const hex = (b) => Buffer.from(b).toString('hex');
const sign = (seed, msg) => {
  const kp = nacl.sign.keyPair.fromSeed(seed);
  return { pub: hex(kp.publicKey), sig: hex(nacl.sign.detached(msg, kp.secretKey)) };
};

const plain = [
  [Buffer.alloc(32, 0), ''],
  [Buffer.from([...Array(32).keys()]), 'kuch bhi'],
  [crypto.createHash('sha256').update('kb seed 3').digest(), 'x'.repeat(300)],
].map(([seed, m]) => ({ seed: hex(seed), msg: hex(Buffer.from(m)), ...sign(seed, Buffer.from(m)) }));

const reset = [
  ['7KQ2M9XHMA4BCDEFGHJKMNPQR', 'abc123def456ghi', 'kb-reset-v1|abc123def456ghi|1'],
  ['0000000000000000000000000', 'zzzzzzzzzzzzzzz', ''],
  ['ZYXWVTSRQPNMKJHGFEDCBA987', 'r4nd0mus3r1d000', '{"t":"reset","n":2}'],
].map(([rk, uid, m]) => {
  const seed = Buffer.from(crypto.hkdfSync('sha256', Buffer.from(rk),
      Buffer.from(`kuchbhi-rk-v3|${uid}`), Buffer.from('kuchbhi reset ed25519 v1'), 32));
  return { rk, uid, msg: hex(Buffer.from(m)), ...sign(seed, Buffer.from(m)) };
});

const out = path.join(__dirname, '..', 'native', 'kb_signal', 'tests', 'vectors', 'ed25519.json');
fs.writeFileSync(out, JSON.stringify({ tweetnacl: '1.0.3', plain, reset }, null, 1) + '\n');
console.log(`wrote ${out}`);
