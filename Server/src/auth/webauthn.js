// 通行密钥（WebAuthn）验证。只用于“已有账号绑定 / 登录”，不需要设备证明（attestation: none），
// 所以不验证证书链，只验证：challenge、origin、rpId 哈希、用户在场 / 验证标志、签名、计数器
import crypto from 'node:crypto';

export const b64url = {
  encode: (buf) => Buffer.from(buf).toString('base64url'),
  decode: (s) => Buffer.from(String(s), 'base64url'),
};

// MARK: - CBOR（只实现 WebAuthn 用到的部分）

export function decodeCBOR(buf) {
  let pos = 0;
  const readLength = (info) => {
    if (info < 24) return info;
    const size = { 24: 1, 25: 2, 26: 4, 27: 8 }[info];
    if (!size) throw new Error('不支持的 CBOR 长度');
    let n = 0;
    for (let i = 0; i < size; i++) n = n * 256 + buf[pos++];
    return n;
  };
  const item = () => {
    if (pos >= buf.length) throw new Error('CBOR 数据不完整');
    const byte = buf[pos++];
    const major = byte >> 5;
    const info = byte & 31;
    switch (major) {
      case 0: return readLength(info);
      case 1: return -1 - readLength(info);
      case 2: { const n = readLength(info); const v = buf.subarray(pos, pos + n); pos += n; return Buffer.from(v); }
      case 3: { const n = readLength(info); const v = buf.toString('utf8', pos, pos + n); pos += n; return v; }
      case 4: { const n = readLength(info); return Array.from({ length: n }, item); }
      case 5: {
        const n = readLength(info);
        const map = new Map();
        for (let i = 0; i < n; i++) { const k = item(); map.set(k, item()); }
        return map;
      }
      case 7:
        if (info === 20) return false;
        if (info === 21) return true;
        if (info === 22) return null;
        throw new Error('不支持的 CBOR 简单值');
      default: throw new Error('不支持的 CBOR 类型');
    }
  };
  const value = item();
  return { value, length: pos };
}

// MARK: - authenticatorData

function parseAuthData(data) {
  if (data.length < 37) throw new Error('authenticatorData 太短');
  const flags = data[32];
  const out = {
    rpIdHash: data.subarray(0, 32),
    userPresent: Boolean(flags & 0x01),
    userVerified: Boolean(flags & 0x04),
    backupEligible: Boolean(flags & 0x08),
    backedUp: Boolean(flags & 0x10),
    counter: data.readUInt32BE(33),
  };
  if (flags & 0x40) {
    let p = 37 + 16; // aaguid
    const idLength = data.readUInt16BE(p);
    p += 2;
    out.credentialId = data.subarray(p, p + idLength);
    p += idLength;
    const { value, length } = decodeCBOR(data.subarray(p));
    out.coseKey = value;
    out.coseKeyLength = length;
  }
  return out;
}

/** COSE 公钥 → JWK + 算法。支持 ES256、EdDSA、RS256 */
function coseToJWK(cose) {
  const kty = cose.get(1);
  const alg = cose.get(3);
  if (kty === 2 && alg === -7 && cose.get(-1) === 1) {
    return { alg, jwk: { kty: 'EC', crv: 'P-256', x: b64url.encode(cose.get(-2)), y: b64url.encode(cose.get(-3)) } };
  }
  if (kty === 1 && alg === -8 && cose.get(-1) === 6) {
    return { alg, jwk: { kty: 'OKP', crv: 'Ed25519', x: b64url.encode(cose.get(-2)) } };
  }
  if (kty === 3 && alg === -257) {
    return { alg, jwk: { kty: 'RSA', n: b64url.encode(cose.get(-1)), e: b64url.encode(cose.get(-2)) } };
  }
  throw new Error('不支持这种通行密钥的算法');
}

// MARK: - 校验

function checkClientData(clientDataJSON, { type, challenge, origins }) {
  let client;
  try {
    client = JSON.parse(b64url.decode(clientDataJSON).toString('utf8'));
  } catch {
    throw new Error('clientDataJSON 不是合法的 JSON');
  }
  if (client.type !== type) throw new Error('请求类型不对');
  if (!challenge || client.challenge !== challenge) throw new Error('challenge 不匹配');
  if (!origins.includes(client.origin)) throw new Error(`不允许的来源：${client.origin}`);
  if (client.crossOrigin === true) throw new Error('不允许跨域调用');
  return client;
}

function checkAuthData(auth, rpId, requireUV) {
  const expected = crypto.createHash('sha256').update(rpId).digest();
  if (!crypto.timingSafeEqual(auth.rpIdHash, expected)) throw new Error('rpId 不匹配');
  if (!auth.userPresent) throw new Error('没有用户在场确认');
  if (requireUV && !auth.userVerified) throw new Error('没有通过设备验证（面容 / 指纹 / 密码）');
}

/** 注册（绑定）：返回要存下来的凭据 */
export function verifyRegistration(response, { challenge, origins, rpId, requireUV = true }) {
  const { clientDataJSON, attestationObject } = response.response ?? {};
  checkClientData(clientDataJSON, { type: 'webauthn.create', challenge, origins });
  const att = decodeCBOR(b64url.decode(attestationObject)).value;
  if (!(att instanceof Map) || !Buffer.isBuffer(att.get('authData'))) throw new Error('attestationObject 格式不对');
  const auth = parseAuthData(att.get('authData'));
  checkAuthData(auth, rpId, requireUV);
  if (!auth.credentialId || !auth.coseKey) throw new Error('缺少凭据数据');
  if (b64url.encode(auth.credentialId) !== response.id) throw new Error('凭据 id 不一致');
  const { alg, jwk } = coseToJWK(auth.coseKey);
  crypto.createPublicKey({ key: jwk, format: 'jwk' }); // 能导入才算有效
  return {
    id: response.id, publicKey: jwk, algorithm: alg, counter: auth.counter, backedUp: auth.backedUp,
    transports: Array.isArray(response.response.transports) ? response.response.transports : [],
  };
}

/** 登录：stored 是数据库里的凭据，返回新的计数器 */
export function verifyAuthentication(response, stored, { challenge, origins, rpId, requireUV = true }) {
  const { clientDataJSON, authenticatorData, signature } = response.response ?? {};
  checkClientData(clientDataJSON, { type: 'webauthn.get', challenge, origins });
  const authData = b64url.decode(authenticatorData);
  const auth = parseAuthData(authData);
  checkAuthData(auth, rpId, requireUV);

  const signed = Buffer.concat([authData, crypto.createHash('sha256').update(b64url.decode(clientDataJSON)).digest()]);
  const key = crypto.createPublicKey({ key: stored.publicKey, format: 'jwk' });
  const sig = b64url.decode(signature);
  const ok = stored.algorithm === -8
    ? crypto.verify(null, signed, key, sig)
    : stored.algorithm === -257
      ? crypto.verify('sha256', signed, { key, padding: crypto.constants.RSA_PKCS1_PADDING }, sig)
      : crypto.verify('sha256', signed, { key, dsaEncoding: 'der' }, sig);
  if (!ok) throw new Error('签名不对');

  // 计数器：都为 0 表示设备不计数（同步的通行密钥常见）；否则必须递增，防克隆
  if ((auth.counter > 0 || stored.counter > 0) && auth.counter <= stored.counter) throw new Error('计数器异常，这个通行密钥可能被复制了');
  return { counter: auth.counter, backedUp: auth.backedUp };
}
