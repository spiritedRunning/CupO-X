/// Self-contained ES6+ JavaScript runtime prelude injected into every CatVodOpen
/// spider sandbox (iOS/macOS `JavaScriptCore`, Android offscreen `WebView`, and
/// desktop `node` worker).
///
/// Provides 100% deterministic, zero-external-dependency implementations of:
/// - `req(url, options)` / `http(url, options)` bridged to Dart `Dio` + `DohResolver`
/// - `pdfh(html, rule)` / `pdfa(html, rule)` / `pd(html, rule, baseUrl)` + full `cheerio.load`
/// - `CryptoJS` (`AES` CBC/ECB PKCS7/Zero/NoPadding, `MD5`, `SHA1`, `SHA256`,
///   `HmacMD5`, `HmacSHA1`, `HmacSHA256`, `enc.Utf8/Base64/Hex/Latin1`)
/// - Official CatVodOpen `cat.js` runtime exports (`load`, `Crypto`, `Uri`,
///   `jinja2`, `dayjs`, `_` lodash) + `axios`, `qs`, `http`/`https`, `node-rsa`,
///   `hls-parser`, `gbk` virtual built-ins + CatPawOpen Fastify adapter
/// - `base64Encode` / `base64Decode` / `md5X` / `aesX` / `joinUrl` / `js2Proxy`
/// - `local.get(ns, key)` / `local.set(ns, key, val)` / `local.delete(ns, key)`
const String kCatVodJsPrelude = r'''
(function (global) {
  'use strict';

  if (typeof global.globalThis === 'undefined') {
    global.globalThis = global;
  }

  if (global.__cupoPreludeLoaded) return;
  global.__cupoPreludeLoaded = true;

  // Safe console methods across JSC / Node / WebView
  if (!global.console) {
    global.console = {};
  }
  ['log', 'info', 'warn', 'error', 'debug'].forEach(function (m) {
    if (typeof global.console[m] !== 'function') {
      global.console[m] = function () {};
    }
  });

  // -------------------------------------------------------------------------
  // UTF-8 & Base64 helpers (works identically in JSC, WebView, Node, JXA)
  // -------------------------------------------------------------------------
  const B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  const B64_LOOKUP = new Int16Array(128).fill(-1);
  for (let i = 0; i < B64_CHARS.length; i++) B64_LOOKUP[B64_CHARS.charCodeAt(i)] = i;

  function utf8ToBytes(str) {
    const s = String(str == null ? '' : str);
    const out = [];
    for (let i = 0; i < s.length; i++) {
      let c = s.charCodeAt(i);
      if (c < 0x80) {
        out.push(c);
      } else if (c < 0x800) {
        out.push(0xc0 | (c >> 6), 0x80 | (c & 0x3f));
      } else if ((c & 0xfc00) === 0xd800 && i + 1 < s.length && (s.charCodeAt(i + 1) & 0xfc00) === 0xdc00) {
        c = 0x10000 + ((c & 0x3ff) << 10) + (s.charCodeAt(++i) & 0x3ff);
        out.push(
          0xf0 | (c >> 18),
          0x80 | ((c >> 12) & 0x3f),
          0x80 | ((c >> 6) & 0x3f),
          0x80 | (c & 0x3f)
        );
      } else {
        out.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 0x3f), 0x80 | (c & 0x3f));
      }
    }
    return new Uint8Array(out);
  }

  function bytesToUtf8(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length;) {
      const b0 = bytes[i++];
      if (b0 < 0x80) {
        out += String.fromCharCode(b0);
      } else if ((b0 & 0xe0) === 0xc0 && i < bytes.length) {
        const b1 = bytes[i++];
        out += String.fromCharCode(((b0 & 0x1f) << 6) | (b1 & 0x3f));
      } else if ((b0 & 0xf0) === 0xe0 && i + 1 < bytes.length) {
        const b1 = bytes[i++], b2 = bytes[i++];
        out += String.fromCharCode(((b0 & 0x0f) << 12) | ((b1 & 0x3f) << 6) | (b2 & 0x3f));
      } else if ((b0 & 0xf8) === 0xf0 && i + 2 < bytes.length) {
        const b1 = bytes[i++], b2 = bytes[i++], b3 = bytes[i++];
        let cp = ((b0 & 0x07) << 18) | ((b1 & 0x3f) << 12) | ((b2 & 0x3f) << 6) | (b3 & 0x3f);
        cp -= 0x10000;
        out += String.fromCharCode(0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
      } else {
        out += String.fromCharCode(b0);
      }
    }
    return out;
  }

  function bytesToBase64(bytes) {
    let out = '';
    const len = bytes.length;
    for (let i = 0; i < len; i += 3) {
      const a = bytes[i];
      const b = i + 1 < len ? bytes[i + 1] : 0;
      const c = i + 2 < len ? bytes[i + 2] : 0;
      const n = (a << 16) | (b << 8) | c;
      out += B64_CHARS[(n >> 18) & 63];
      out += B64_CHARS[(n >> 12) & 63];
      out += i + 1 < len ? B64_CHARS[(n >> 6) & 63] : '=';
      out += i + 2 < len ? B64_CHARS[n & 63] : '=';
    }
    return out;
  }

  function base64ToBytes(str) {
    const clean = String(str == null ? '' : str)
      .replace(/[\r\n\s]/g, '')
      .replace(/-/g, '+')
      .replace(/_/g, '/');
    const out = [];
    for (let i = 0; i < clean.length; i += 4) {
      const c0 = clean.charCodeAt(i);
      const c1 = clean.charCodeAt(i + 1);
      const c2 = clean.charCodeAt(i + 2);
      const c3 = clean.charCodeAt(i + 3);
      const v0 = c0 < 128 ? B64_LOOKUP[c0] : -1;
      const v1 = c1 < 128 ? B64_LOOKUP[c1] : -1;
      const v2 = c2 < 128 ? B64_LOOKUP[c2] : -1;
      const v3 = c3 < 128 ? B64_LOOKUP[c3] : -1;
      if (v0 < 0 || v1 < 0) break;
      out.push((v0 << 2) | (v1 >> 4));
      if (v2 >= 0) {
        out.push(((v1 & 15) << 4) | (v2 >> 2));
        if (v3 >= 0) out.push(((v2 & 3) << 6) | v3);
      }
    }
    return new Uint8Array(out);
  }

  function bytesToHex(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i++) {
      out += (bytes[i] < 16 ? '0' : '') + bytes[i].toString(16);
    }
    return out;
  }

  function hexToBytes(hex) {
    const clean = String(hex == null ? '' : hex).replace(/[^0-9a-fA-F]/g, '');
    const out = new Uint8Array(Math.floor(clean.length / 2));
    for (let i = 0; i < out.length; i++) {
      out[i] = parseInt(clean.substr(i * 2, 2), 16);
    }
    return out;
  }

  function latin1ToBytes(str) {
    const s = String(str == null ? '' : str);
    const out = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i) & 0xff;
    return out;
  }

  function bytesToLatin1(bytes) {
    let out = '';
    for (let i = 0; i < bytes.length; i++) out += String.fromCharCode(bytes[i]);
    return out;
  }

  global.base64Encode = function (str) {
    return bytesToBase64(utf8ToBytes(str));
  };
  global.base64Decode = function (str) {
    return bytesToUtf8(base64ToBytes(str));
  };
  if (typeof global.btoa !== 'function') {
    global.btoa = function (s) { return bytesToBase64(latin1ToBytes(s)); };
  }
  if (typeof global.atob !== 'function') {
    global.atob = function (s) { return bytesToLatin1(base64ToBytes(s)); };
  }

  // -------------------------------------------------------------------------
  // CryptoJS (WordArray, enc, MD5, SHA1, SHA256, Hmac*, AES CBC/ECB)
  // -------------------------------------------------------------------------
  function WordArray(words, sigBytes) {
    this.words = words || [];
    this.sigBytes = sigBytes != null ? sigBytes : this.words.length * 4;
  }
  WordArray.fromBytes = function (bytes) {
    const words = [];
    for (let i = 0; i < bytes.length; i++) {
      words[i >>> 2] = (words[i >>> 2] || 0) | ((bytes[i] & 0xff) << (24 - (i % 4) * 8));
    }
    return new WordArray(words, bytes.length);
  };
  WordArray.prototype.toBytes = function () {
    const out = new Uint8Array(this.sigBytes);
    for (let i = 0; i < this.sigBytes; i++) {
      out[i] = ((this.words[i >>> 2] || 0) >>> (24 - (i % 4) * 8)) & 0xff;
    }
    return out;
  };
  WordArray.prototype.clone = function () {
    return new WordArray(this.words.slice(), this.sigBytes);
  };
  WordArray.prototype.toString = function (encoder) {
    return (encoder || encHex).stringify(this);
  };

  const encHex = {
    parse: function (s) { return WordArray.fromBytes(hexToBytes(s)); },
    stringify: function (wa) { return bytesToHex(wa.toBytes()); }
  };
  const encUtf8 = {
    parse: function (s) { return WordArray.fromBytes(utf8ToBytes(s)); },
    stringify: function (wa) { return bytesToUtf8(wa.toBytes()); }
  };
  const encBase64 = {
    parse: function (s) { return WordArray.fromBytes(base64ToBytes(s)); },
    stringify: function (wa) { return bytesToBase64(wa.toBytes()); }
  };
  const encLatin1 = {
    parse: function (s) { return WordArray.fromBytes(latin1ToBytes(s)); },
    stringify: function (wa) { return bytesToLatin1(wa.toBytes()); }
  };

  function toInputBytes(msg) {
    if (msg instanceof WordArray) return msg.toBytes();
    if (msg instanceof Uint8Array) return msg;
    return utf8ToBytes(msg);
  }

  // MD5
  const MD5_S = [
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21
  ];
  const MD5_K = new Uint32Array(64);
  for (let i = 0; i < 64; i++) MD5_K[i] = Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) >>> 0;

  function md5Bytes(data) {
    const len = data.length;
    const bitLen = len * 8;
    const padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    const buf = new Uint8Array(len + 1 + padLen + 8);
    buf.set(data);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, bitLen >>> 0, true);
    dv.setUint32(buf.length - 4, Math.floor(bitLen / 0x100000000) >>> 0, true);

    let a0 = 0x67452301, b0 = 0xefcdab89, c0 = 0x98badcfe, d0 = 0x10325476;
    const M = new Uint32Array(16);
    for (let o = 0; o < buf.length; o += 64) {
      for (let j = 0; j < 16; j++) M[j] = dv.getUint32(o + j * 4, true);
      let A = a0, B = b0, C = c0, D = d0;
      for (let i = 0; i < 64; i++) {
        let F, g;
        if (i < 16) { F = (B & C) | ((~B) & D); g = i; }
        else if (i < 32) { F = (D & B) | ((~D) & C); g = (5 * i + 1) % 16; }
        else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16; }
        else { F = C ^ (B | (~D)); g = (7 * i) % 16; }
        const sum = (A + F + MD5_K[i] + M[g]) >>> 0;
        A = D; D = C; C = B;
        B = (B + (((sum << MD5_S[i]) | (sum >>> (32 - MD5_S[i]))) >>> 0)) >>> 0;
      }
      a0 = (a0 + A) >>> 0;
      b0 = (b0 + B) >>> 0;
      c0 = (c0 + C) >>> 0;
      d0 = (d0 + D) >>> 0;
    }
    const out = new Uint8Array(16);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, a0, true);
    odv.setUint32(4, b0, true);
    odv.setUint32(8, c0, true);
    odv.setUint32(12, d0, true);
    return out;
  }

  // SHA-1
  function sha1Bytes(data) {
    const len = data.length;
    const bitLen = len * 8;
    const padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    const buf = new Uint8Array(len + 1 + padLen + 8);
    buf.set(data);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, Math.floor(bitLen / 0x100000000) >>> 0, false);
    dv.setUint32(buf.length - 4, bitLen >>> 0, false);

    let h0 = 0x67452301, h1 = 0xefcdab89, h2 = 0x98badcfe, h3 = 0x10325476, h4 = 0xc3d2e1f0;
    const W = new Uint32Array(80);
    for (let o = 0; o < buf.length; o += 64) {
      for (let i = 0; i < 16; i++) W[i] = dv.getUint32(o + i * 4, false);
      for (let i = 16; i < 80; i++) {
        const v = W[i - 3] ^ W[i - 8] ^ W[i - 14] ^ W[i - 16];
        W[i] = ((v << 1) | (v >>> 31)) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4;
      for (let i = 0; i < 80; i++) {
        let f, k;
        if (i < 20) { f = (b & c) | ((~b) & d); k = 0x5a827999; }
        else if (i < 40) { f = b ^ c ^ d; k = 0x6ed9eba1; }
        else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc; }
        else { f = b ^ c ^ d; k = 0xca62c1d6; }
        const tmp = ((((a << 5) | (a >>> 27)) >>> 0) + f + e + k + W[i]) >>> 0;
        e = d; d = c; c = ((b << 30) | (b >>> 2)) >>> 0; b = a; a = tmp;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0;
      h3 = (h3 + d) >>> 0; h4 = (h4 + e) >>> 0;
    }
    const out = new Uint8Array(20);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, h0, false); odv.setUint32(4, h1, false);
    odv.setUint32(8, h2, false); odv.setUint32(12, h3, false);
    odv.setUint32(16, h4, false);
    return out;
  }

  // SHA-256
  const SHA256_K = new Uint32Array([
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ]);

  function sha256Bytes(data) {
    const len = data.length;
    const bitLen = len * 8;
    const padLen = ((56 - ((len + 1) % 64)) + 64) % 64;
    const buf = new Uint8Array(len + 1 + padLen + 8);
    buf.set(data);
    buf[len] = 0x80;
    const dv = new DataView(buf.buffer);
    dv.setUint32(buf.length - 8, Math.floor(bitLen / 0x100000000) >>> 0, false);
    dv.setUint32(buf.length - 4, bitLen >>> 0, false);

    let h0 = 0x6a09e667, h1 = 0xbb67ae85, h2 = 0x3c6ef372, h3 = 0xa54ff53a;
    let h4 = 0x510e527f, h5 = 0x9b05688c, h6 = 0x1f83d9ab, h7 = 0x5be0cd19;
    const W = new Uint32Array(64);
    for (let o = 0; o < buf.length; o += 64) {
      for (let i = 0; i < 16; i++) W[i] = dv.getUint32(o + i * 4, false);
      for (let i = 16; i < 64; i++) {
        const w15 = W[i - 15], w2 = W[i - 2];
        const s0 = (((w15 >>> 7) | (w15 << 25)) ^ ((w15 >>> 18) | (w15 << 14)) ^ (w15 >>> 3)) >>> 0;
        const s1 = (((w2 >>> 17) | (w2 << 15)) ^ ((w2 >>> 19) | (w2 << 13)) ^ (w2 >>> 10)) >>> 0;
        W[i] = (W[i - 16] + s0 + W[i - 7] + s1) >>> 0;
      }
      let a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
      for (let i = 0; i < 64; i++) {
        const S1 = (((e >>> 6) | (e << 26)) ^ ((e >>> 11) | (e << 21)) ^ ((e >>> 25) | (e << 7))) >>> 0;
        const ch = ((e & f) ^ ((~e) & g)) >>> 0;
        const t1 = (h + S1 + ch + SHA256_K[i] + W[i]) >>> 0;
        const S0 = (((a >>> 2) | (a << 30)) ^ ((a >>> 13) | (a << 19)) ^ ((a >>> 22) | (a << 10))) >>> 0;
        const maj = ((a & b) ^ (a & c) ^ (b & c)) >>> 0;
        const t2 = (S0 + maj) >>> 0;
        h = g; g = f; f = e; e = (d + t1) >>> 0;
        d = c; c = b; b = a; a = (t1 + t2) >>> 0;
      }
      h0 = (h0 + a) >>> 0; h1 = (h1 + b) >>> 0; h2 = (h2 + c) >>> 0; h3 = (h3 + d) >>> 0;
      h4 = (h4 + e) >>> 0; h5 = (h5 + f) >>> 0; h6 = (h6 + g) >>> 0; h7 = (h7 + h) >>> 0;
    }
    const out = new Uint8Array(32);
    const odv = new DataView(out.buffer);
    odv.setUint32(0, h0, false); odv.setUint32(4, h1, false);
    odv.setUint32(8, h2, false); odv.setUint32(12, h3, false);
    odv.setUint32(16, h4, false); odv.setUint32(20, h5, false);
    odv.setUint32(24, h6, false); odv.setUint32(28, h7, false);
    return out;
  }

  function hmacGeneric(hashFn, digestSize, msgBytes, keyBytes) {
    const k = keyBytes.length > 64 ? hashFn(keyBytes) : keyBytes;
    const ipad = new Uint8Array(64 + msgBytes.length);
    const opad = new Uint8Array(64 + digestSize);
    for (let i = 0; i < 64; i++) {
      const kb = i < k.length ? k[i] : 0;
      ipad[i] = kb ^ 0x36;
      opad[i] = kb ^ 0x5c;
    }
    ipad.set(msgBytes, 64);
    opad.set(hashFn(ipad), 64);
    return hashFn(opad);
  }

  // AES-128 / AES-192 / AES-256 (CBC & ECB, PKCS7 / ZeroPadding / NoPadding)
  const AES_SBOX = new Uint8Array([
    0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
    0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
    0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
    0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
    0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
    0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
    0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
    0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
    0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
    0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
    0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
    0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
    0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
    0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
    0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
    0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16
  ]);
  const AES_INV_SBOX = new Uint8Array(256);
  for (let i = 0; i < 256; i++) AES_INV_SBOX[AES_SBOX[i]] = i;
  const AES_RCON = [0x00,0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36];

  function xtime(a) { return ((a << 1) ^ ((a & 0x80) ? 0x1b : 0)) & 0xff; }
  function gmul(a, b) {
    let p = 0;
    for (let i = 0; i < 8; i++) {
      if (b & 1) p ^= a;
      a = xtime(a);
      b >>>= 1;
    }
    return p;
  }

  function normalizeAesKey(keyBytes) {
    if (keyBytes.length === 16 || keyBytes.length === 24 || keyBytes.length === 32) return keyBytes;
    const target = keyBytes.length <= 16 ? 16 : (keyBytes.length <= 24 ? 24 : 32);
    const out = new Uint8Array(target);
    out.set(keyBytes.subarray(0, Math.min(keyBytes.length, target)));
    return out;
  }

  function expandAesKey(rawKey) {
    const key = normalizeAesKey(rawKey);
    const nk = key.length >>> 2;
    const nr = nk + 6;
    const w = new Uint8Array(16 * (nr + 1));
    w.set(key);
    for (let i = nk; i < 4 * (nr + 1); i++) {
      let t0 = w[(i - 1) * 4], t1 = w[(i - 1) * 4 + 1], t2 = w[(i - 1) * 4 + 2], t3 = w[(i - 1) * 4 + 3];
      if (i % nk === 0) {
        const tmp = t0;
        t0 = AES_SBOX[t1] ^ AES_RCON[i / nk];
        t1 = AES_SBOX[t2];
        t2 = AES_SBOX[t3];
        t3 = AES_SBOX[tmp];
      } else if (nk > 6 && i % nk === 4) {
        t0 = AES_SBOX[t0]; t1 = AES_SBOX[t1]; t2 = AES_SBOX[t2]; t3 = AES_SBOX[t3];
      }
      w[i * 4]     = w[(i - nk) * 4]     ^ t0;
      w[i * 4 + 1] = w[(i - nk) * 4 + 1] ^ t1;
      w[i * 4 + 2] = w[(i - nk) * 4 + 2] ^ t2;
      w[i * 4 + 3] = w[(i - nk) * 4 + 3] ^ t3;
    }
    return { w, nr };
  }

  function aesEncryptBlock(block, w, nr) {
    const s = new Uint8Array(block);
    for (let i = 0; i < 16; i++) s[i] ^= w[i];
    for (let round = 1; round <= nr; round++) {
      for (let i = 0; i < 16; i++) s[i] = AES_SBOX[s[i]];
      let t = s[1]; s[1] = s[5]; s[5] = s[9]; s[9] = s[13]; s[13] = t;
      t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
      t = s[15]; s[15] = s[11]; s[11] = s[7]; s[7] = s[3]; s[3] = t;
      if (round < nr) {
        for (let c = 0; c < 4; c++) {
          const i = c * 4;
          const a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
          const x = a0 ^ a1 ^ a2 ^ a3;
          s[i]     ^= x ^ xtime(a0 ^ a1);
          s[i + 1] ^= x ^ xtime(a1 ^ a2);
          s[i + 2] ^= x ^ xtime(a2 ^ a3);
          s[i + 3] ^= x ^ xtime(a3 ^ a0);
        }
      }
      const rk = round * 16;
      for (let i = 0; i < 16; i++) s[i] ^= w[rk + i];
    }
    return s;
  }

  function aesDecryptBlock(block, w, nr) {
    const s = new Uint8Array(block);
    const rkLast = nr * 16;
    for (let i = 0; i < 16; i++) s[i] ^= w[rkLast + i];
    for (let round = nr - 1; round >= 0; round--) {
      let t = s[13]; s[13] = s[9]; s[9] = s[5]; s[5] = s[1]; s[1] = t;
      t = s[2]; s[2] = s[10]; s[10] = t; t = s[6]; s[6] = s[14]; s[14] = t;
      t = s[3]; s[3] = s[7]; s[7] = s[11]; s[11] = s[15]; s[15] = t;
      for (let i = 0; i < 16; i++) s[i] = AES_INV_SBOX[s[i]];
      const rk = round * 16;
      for (let i = 0; i < 16; i++) s[i] ^= w[rk + i];
      if (round > 0) {
        for (let c = 0; c < 4; c++) {
          const i = c * 4;
          const a0 = s[i], a1 = s[i + 1], a2 = s[i + 2], a3 = s[i + 3];
          s[i]     = gmul(a0, 14) ^ gmul(a1, 11) ^ gmul(a2, 13) ^ gmul(a3, 9);
          s[i + 1] = gmul(a0, 9)  ^ gmul(a1, 14) ^ gmul(a2, 11) ^ gmul(a3, 13);
          s[i + 2] = gmul(a0, 13) ^ gmul(a1, 9)  ^ gmul(a2, 14) ^ gmul(a3, 11);
          s[i + 3] = gmul(a0, 11) ^ gmul(a1, 13) ^ gmul(a2, 9)  ^ gmul(a3, 14);
        }
      }
    }
    return s;
  }

  function applyPadding(bytes, padName) {
    if (padName === 'NoPadding') {
      if (bytes.length % 16 === 0) return bytes;
      const out = new Uint8Array(bytes.length + (16 - (bytes.length % 16)));
      out.set(bytes);
      return out;
    }
    if (padName === 'ZeroPadding') {
      const rem = bytes.length % 16;
      const pad = rem === 0 ? 0 : 16 - rem;
      const out = new Uint8Array(bytes.length + pad);
      out.set(bytes);
      return out;
    }
    const pad = 16 - (bytes.length % 16);
    const out = new Uint8Array(bytes.length + pad);
    out.set(bytes);
    out.fill(pad, bytes.length);
    return out;
  }

  function removePadding(bytes, padName) {
    if (bytes.length === 0) return bytes;
    if (padName === 'NoPadding') return bytes;
    if (padName === 'ZeroPadding') {
      let end = bytes.length;
      while (end > 0 && bytes[end - 1] === 0) end--;
      return bytes.subarray(0, end);
    }
    const pad = bytes[bytes.length - 1];
    if (pad < 1 || pad > 16 || pad > bytes.length) return bytes;
    for (let i = bytes.length - pad; i < bytes.length; i++) {
      if (bytes[i] !== pad) return bytes;
    }
    return bytes.subarray(0, bytes.length - pad);
  }

  function aesCrypt(isEncrypt, dataBytes, keyBytes, cfg) {
    const mode = (cfg && cfg.mode && cfg.mode.name) || 'CBC';
    const padName = (cfg && cfg.padding && cfg.padding.name) || 'Pkcs7';
    const { w, nr } = expandAesKey(keyBytes);
    const ivRaw = cfg && cfg.iv ? toInputBytes(cfg.iv) : new Uint8Array(16);
    const iv = new Uint8Array(16);
    iv.set(ivRaw.subarray(0, Math.min(16, ivRaw.length)));

    if (isEncrypt) {
      const padded = applyPadding(dataBytes, padName);
      const out = new Uint8Array(padded.length);
      let prev = iv;
      for (let off = 0; off < padded.length; off += 16) {
        const block = padded.slice(off, off + 16);
        if (mode === 'CBC') {
          for (let i = 0; i < 16; i++) block[i] ^= prev[i];
        }
        const enc = aesEncryptBlock(block, w, nr);
        out.set(enc, off);
        prev = enc;
      }
      return out;
    } else {
      const len = dataBytes.length - (dataBytes.length % 16);
      const out = new Uint8Array(len);
      let prev = iv;
      for (let off = 0; off < len; off += 16) {
        const block = dataBytes.subarray(off, off + 16);
        const dec = aesDecryptBlock(block, w, nr);
        if (mode === 'CBC') {
          for (let i = 0; i < 16; i++) dec[i] ^= prev[i];
          prev = block;
        }
        out.set(dec, off);
      }
      return removePadding(out, padName);
    }
  }

  function CipherParams(ciphertext) {
    this.ciphertext = ciphertext;
  }
  CipherParams.prototype.toString = function (formatter) {
    if (formatter && typeof formatter.stringify === 'function') {
      return formatter.stringify(this.ciphertext);
    }
    return encBase64.stringify(this.ciphertext);
  };

  const CryptoJS = {
    lib: { WordArray, CipherParams },
    enc: { Utf8: encUtf8, Base64: encBase64, Hex: encHex, Latin1: encLatin1 },
    mode: { CBC: { name: 'CBC' }, ECB: { name: 'ECB' } },
    pad: {
      Pkcs7: { name: 'Pkcs7' },
      NoPadding: { name: 'NoPadding' },
      ZeroPadding: { name: 'ZeroPadding' }
    },
    MD5: function (msg) { return WordArray.fromBytes(md5Bytes(toInputBytes(msg))); },
    SHA1: function (msg) { return WordArray.fromBytes(sha1Bytes(toInputBytes(msg))); },
    SHA256: function (msg) { return WordArray.fromBytes(sha256Bytes(toInputBytes(msg))); },
    HmacMD5: function (msg, key) {
      return WordArray.fromBytes(hmacGeneric(md5Bytes, 16, toInputBytes(msg), toInputBytes(key)));
    },
    HmacSHA1: function (msg, key) {
      return WordArray.fromBytes(hmacGeneric(sha1Bytes, 20, toInputBytes(msg), toInputBytes(key)));
    },
    HmacSHA256: function (msg, key) {
      return WordArray.fromBytes(hmacGeneric(sha256Bytes, 32, toInputBytes(msg), toInputBytes(key)));
    },
    AES: {
      encrypt: function (message, key, cfg) {
        const encBytes = aesCrypt(true, toInputBytes(message), toInputBytes(key), cfg || {});
        return new CipherParams(WordArray.fromBytes(encBytes));
      },
      decrypt: function (ciphertext, key, cfg) {
        let ctBytes;
        if (ciphertext && ciphertext.ciphertext instanceof WordArray) {
          ctBytes = ciphertext.ciphertext.toBytes();
        } else if (ciphertext instanceof WordArray) {
          ctBytes = ciphertext.toBytes();
        } else {
          ctBytes = base64ToBytes(String(ciphertext == null ? '' : ciphertext));
        }
        const decBytes = aesCrypt(false, ctBytes, toInputBytes(key), cfg || {});
        return WordArray.fromBytes(decBytes);
      }
    }
  };
  global.CryptoJS = CryptoJS;
  global.md5X = function (text) {
    return bytesToHex(md5Bytes(utf8ToBytes(text)));
  };
  global.aesX = function (mode, encrypt, input, inBase64, key, iv, outBase64) {
    const m = String(mode || 'AES/CBC/PKCS7').toUpperCase();
    const isEcb = m.indexOf('ECB') >= 0;
    const isZero = m.indexOf('ZERO') >= 0;
    const isNoPad = m.indexOf('NOPAD') >= 0;
    const inBytes = inBase64 ? base64ToBytes(input) : utf8ToBytes(input);
    const cfg = {
      mode: isEcb ? CryptoJS.mode.ECB : CryptoJS.mode.CBC,
      padding: isNoPad ? CryptoJS.pad.NoPadding : (isZero ? CryptoJS.pad.ZeroPadding : CryptoJS.pad.Pkcs7),
      iv: iv ? WordArray.fromBytes(utf8ToBytes(iv)) : undefined
    };
    const out = aesCrypt(Boolean(encrypt), inBytes, utf8ToBytes(key), cfg);
    return outBase64 ? bytesToBase64(out) : bytesToUtf8(out);
  };

  // -------------------------------------------------------------------------
  // URL Join helper & CatVodOpen jsuri-compatible `Uri` class
  // -------------------------------------------------------------------------
  function joinUrl(base, rel) {
    const r = String(rel == null ? '' : rel).trim();
    if (!r) return '';
    if (/^(https?:|magnet:|ed2k:|push:|ftp:|data:|javascript:)/i.test(r)) return r;
    const b = String(base == null ? '' : base).trim();
    if (!b) return r;
    const m = b.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\/\/([^\/?#]+)(\/[^?#]*)?/);
    if (!m) return r;
    const scheme = m[1], auth = m[2], basePath = m[3] || '/';
    if (r.startsWith('//')) return scheme + ':' + r;
    let combined;
    if (r.startsWith('/')) {
      combined = r;
    } else if (r.startsWith('?')) {
      combined = basePath + r;
    } else {
      const dir = basePath.substring(0, basePath.lastIndexOf('/') + 1);
      combined = dir + r;
    }
    const qIdx = combined.indexOf('?');
    const pathOnly = qIdx >= 0 ? combined.substring(0, qIdx) : combined;
    const queryPart = qIdx >= 0 ? combined.substring(qIdx) : '';
    const segs = [];
    for (const seg of pathOnly.split('/')) {
      if (seg === '' || seg === '.') continue;
      if (seg === '..') { if (segs.length) segs.pop(); }
      else segs.push(seg);
    }
    return scheme + '://' + auth + '/' + segs.join('/') + queryPart;
  }
  global.joinUrl = joinUrl;

  function parseQueryPairs(q) {
    const s = String(q == null ? '' : q).replace(/^\?/, '');
    if (!s) return [];
    const pairs = [];
    for (const part of s.split('&')) {
      if (!part) continue;
      const eq = part.indexOf('=');
      if (eq < 0) {
        pairs.push([safeDecodeUri(part), '']);
      } else {
        pairs.push([safeDecodeUri(part.slice(0, eq)), safeDecodeUri(part.slice(eq + 1))]);
      }
    }
    return pairs;
  }

  function safeDecodeUri(s) {
    try { return decodeURIComponent(String(s).replace(/\+/g, ' ')); }
    catch (_) { return String(s); }
  }

  function formatQueryPairs(pairs) {
    if (!pairs || !pairs.length) return '';
    return pairs.map(function (p) {
      const k = encodeURIComponent(p[0]);
      return p[1] === undefined || p[1] === null ? k : (k + '=' + encodeURIComponent(String(p[1])));
    }).join('&');
  }

  function Uri(str) {
    if (!(this instanceof Uri)) return new Uri(str);
    this._protocol = '';
    this._userInfo = '';
    this._host = '';
    this._port = '';
    this._path = '';
    this._params = [];
    this._anchor = '';
    this._hasAuthority = false;
    if (str != null && str !== '') {
      let s = String(str);
      const hashIdx = s.indexOf('#');
      if (hashIdx >= 0) {
        this._anchor = s.slice(hashIdx + 1);
        s = s.slice(0, hashIdx);
      }
      const qIdx = s.indexOf('?');
      if (qIdx >= 0) {
        this._params = parseQueryPairs(s.slice(qIdx + 1));
        s = s.slice(0, qIdx);
      }
      const protoMatch = s.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):(\/\/)?(.*)$/);
      if (protoMatch) {
        this._protocol = protoMatch[1];
        this._hasAuthority = Boolean(protoMatch[2]);
        s = protoMatch[3];
      } else if (s.startsWith('//')) {
        this._hasAuthority = true;
        s = s.slice(2);
      }
      if (this._hasAuthority) {
        const slashIdx = s.indexOf('/');
        let authority = slashIdx >= 0 ? s.slice(0, slashIdx) : s;
        this._path = slashIdx >= 0 ? s.slice(slashIdx) : '';
        const atIdx = authority.lastIndexOf('@');
        if (atIdx >= 0) {
          this._userInfo = authority.slice(0, atIdx);
          authority = authority.slice(atIdx + 1);
        }
        const colonIdx = authority.lastIndexOf(':');
        if (colonIdx >= 0 && authority.indexOf(']') < colonIdx) {
          this._host = authority.slice(0, colonIdx);
          this._port = authority.slice(colonIdx + 1);
        } else {
          this._host = authority;
        }
      } else {
        this._path = s;
      }
    }
  }
  Uri.prototype.protocol = function (v) {
    if (arguments.length === 0) return this._protocol;
    this._protocol = String(v == null ? '' : v).replace(/:$/, '');
    return this;
  };
  Uri.prototype.scheme = Uri.prototype.protocol;
  Uri.prototype.userInfo = function (v) {
    if (arguments.length === 0) return this._userInfo;
    this._userInfo = String(v == null ? '' : v);
    return this;
  };
  Uri.prototype.host = function (v) {
    if (arguments.length === 0) return this._host;
    this._host = String(v == null ? '' : v);
    if (this._host) this._hasAuthority = true;
    return this;
  };
  Uri.prototype.port = function (v) {
    if (arguments.length === 0) return this._port;
    this._port = v == null ? '' : String(v);
    return this;
  };
  Uri.prototype.path = function (v) {
    if (arguments.length === 0) return this._path;
    const p = String(v == null ? '' : v);
    this._path = (this._hasAuthority && p && !p.startsWith('/')) ? ('/' + p) : p;
    return this;
  };
  Uri.prototype.query = function (v) {
    if (arguments.length === 0) {
      const q = formatQueryPairs(this._params);
      return q ? ('?' + q) : '';
    }
    this._params = parseQueryPairs(v);
    return this;
  };
  Uri.prototype.anchor = function (v) {
    if (arguments.length === 0) return this._anchor;
    this._anchor = String(v == null ? '' : v).replace(/^#/, '');
    return this;
  };
  Uri.prototype.origin = function () {
    return (this._protocol ? this._protocol + '://' : '') + this._host + (this._port ? ':' + this._port : '');
  };
  Uri.prototype.getQueryParamValue = function (key) {
    for (let i = 0; i < this._params.length; i++) {
      if (this._params[i][0] === key) return this._params[i][1];
    }
    return undefined;
  };
  Uri.prototype.getQueryParamValues = function (key) {
    const out = [];
    for (let i = 0; i < this._params.length; i++) {
      if (this._params[i][0] === key) out.push(this._params[i][1]);
    }
    return out;
  };
  Uri.prototype.hasQueryParam = function (key) {
    return this.getQueryParamValue(key) !== undefined;
  };
  Uri.prototype.addQueryParam = function (key, val) {
    this._params.push([String(key), val == null ? '' : String(val)]);
    return this;
  };
  Uri.prototype.replaceQueryParam = function (key, newVal, oldVal) {
    let replaced = false;
    const next = [];
    for (let i = 0; i < this._params.length; i++) {
      const p = this._params[i];
      if (p[0] === key && (oldVal === undefined || p[1] === String(oldVal))) {
        if (!replaced) {
          next.push([String(key), newVal == null ? '' : String(newVal)]);
          replaced = true;
        }
      } else {
        next.push(p);
      }
    }
    if (!replaced) next.push([String(key), newVal == null ? '' : String(newVal)]);
    this._params = next;
    return this;
  };
  Uri.prototype.deleteQueryParam = function (key, val) {
    this._params = this._params.filter(function (p) {
      if (p[0] !== key) return true;
      return val !== undefined && p[1] !== String(val);
    });
    return this;
  };
  Uri.prototype.clone = function () { return new Uri(this.toString()); };
  Uri.prototype.toString = function () {
    let out = '';
    if (this._protocol) out += this._protocol + ':';
    if (this._hasAuthority || this._host) {
      out += '//';
      if (this._userInfo) out += this._userInfo + '@';
      out += this._host;
      if (this._port) out += ':' + this._port;
    }
    out += this._path;
    const q = formatQueryPairs(this._params);
    if (q) out += '?' + q;
    if (this._anchor) out += '#' + this._anchor;
    return out;
  };
  global.Uri = Uri;

  // -------------------------------------------------------------------------
  // Practical Day.js compatible implementation
  // -------------------------------------------------------------------------
  function padNum(n, w) {
    const s = String(Math.abs(Math.trunc(n)));
    return (n < 0 ? '-' : '') + (s.length >= w ? s : '0'.repeat(w - s.length) + s);
  }

  function parseDateInput(input) {
    if (input instanceof DayjsObj) return new Date(input.$d.getTime());
    if (input instanceof Date) return new Date(input.getTime());
    if (input === undefined || input === null) return new Date();
    if (typeof input === 'number') return new Date(input);
    const s = String(input).trim();
    if (!s) return new Date();
    if (/^\d{10}$/.test(s)) return new Date(parseInt(s, 10) * 1000);
    if (/^\d{13}$/.test(s)) return new Date(parseInt(s, 10));
    const m = s.match(/^(\d{4})[-/](\d{1,2})[-/](\d{1,2})(?:[T\s](\d{1,2}):(\d{1,2})(?::(\d{1,2})(?:\.(\d+))?)?)?$/);
    if (m) {
      return new Date(
        parseInt(m[1], 10),
        parseInt(m[2], 10) - 1,
        parseInt(m[3], 10),
        m[4] ? parseInt(m[4], 10) : 0,
        m[5] ? parseInt(m[5], 10) : 0,
        m[6] ? parseInt(m[6], 10) : 0,
        m[7] ? parseInt(m[7].slice(0, 3).padEnd(3, '0'), 10) : 0
      );
    }
    return new Date(s);
  }

  function normUnit(u) {
    const s = String(u || 'ms').trim();
    if (s === 'M') return 'month';
    if (s === 'm') return 'minute';
    const l = s.toLowerCase().replace(/s$/, '');
    if (l === 'y' || l === 'year') return 'year';
    if (l === 'month') return 'month';
    if (l === 'w' || l === 'week') return 'week';
    if (l === 'd' || l === 'day' || l === 'date') return 'day';
    if (l === 'h' || l === 'hour') return 'hour';
    if (l === 'minute') return 'minute';
    if (l === 'second' || l === 'sec') return 'second';
    return 'millisecond';
  }

  function DayjsObj(input) {
    this.$d = parseDateInput(input);
  }
  DayjsObj.prototype.isValid = function () { return !isNaN(this.$d.getTime()); };
  DayjsObj.prototype.valueOf = function () { return this.$d.getTime(); };
  DayjsObj.prototype.unix = function () { return Math.floor(this.$d.getTime() / 1000); };
  DayjsObj.prototype.toDate = function () { return new Date(this.$d.getTime()); };
  DayjsObj.prototype.toISOString = function () { return this.$d.toISOString(); };
  DayjsObj.prototype.toString = function () { return this.$d.toUTCString(); };
  DayjsObj.prototype.clone = function () { return new DayjsObj(this.$d); };
  DayjsObj.prototype.year = function () { return this.$d.getFullYear(); };
  DayjsObj.prototype.month = function () { return this.$d.getMonth(); };
  DayjsObj.prototype.date = function () { return this.$d.getDate(); };
  DayjsObj.prototype.day = function () { return this.$d.getDay(); };
  DayjsObj.prototype.hour = function () { return this.$d.getHours(); };
  DayjsObj.prototype.minute = function () { return this.$d.getMinutes(); };
  DayjsObj.prototype.second = function () { return this.$d.getSeconds(); };
  DayjsObj.prototype.millisecond = function () { return this.$d.getMilliseconds(); };
  DayjsObj.prototype.format = function (tpl) {
    if (!this.isValid()) return 'Invalid Date';
    const str = tpl || 'YYYY-MM-DDTHH:mm:ssZ';
    const d = this.$d;
    const Y = d.getFullYear();
    const M = d.getMonth() + 1;
    const D = d.getDate();
    const H = d.getHours();
    const h = H % 12 || 12;
    const m = d.getMinutes();
    const s = d.getSeconds();
    const ms = d.getMilliseconds();
    const tzOff = -d.getTimezoneOffset();
    const tzSign = tzOff >= 0 ? '+' : '-';
    const tzAbs = Math.abs(tzOff);
    const tzStr = tzSign + padNum(Math.floor(tzAbs / 60), 2) + ':' + padNum(tzAbs % 60, 2);
    const map = {
      YYYY: padNum(Y, 4),
      YY: String(Y).slice(-2),
      MM: padNum(M, 2),
      M: String(M),
      DD: padNum(D, 2),
      D: String(D),
      HH: padNum(H, 2),
      H: String(H),
      hh: padNum(h, 2),
      h: String(h),
      mm: padNum(m, 2),
      m: String(m),
      ss: padNum(s, 2),
      s: String(s),
      SSS: padNum(ms, 3),
      A: H >= 12 ? 'PM' : 'AM',
      a: H >= 12 ? 'pm' : 'am',
      d: String(d.getDay()),
      Z: tzStr
    };
    return String(str).replace(/\[([^\]]+)\]|YYYY|YY|MM|M|DD|D|HH|H|hh|h|mm|m|ss|s|SSS|A|a|d|Z/g, function (tok, esc) {
      return esc !== undefined ? esc : (map[tok] !== undefined ? map[tok] : tok);
    });
  };
  DayjsObj.prototype.add = function (val, unit) {
    const d = new Date(this.$d.getTime());
    const n = Number(val) || 0;
    const u = normUnit(unit);
    if (u === 'year') d.setFullYear(d.getFullYear() + n);
    else if (u === 'month') d.setMonth(d.getMonth() + n);
    else if (u === 'week') d.setDate(d.getDate() + n * 7);
    else if (u === 'day') d.setDate(d.getDate() + n);
    else if (u === 'hour') d.setHours(d.getHours() + n);
    else if (u === 'minute') d.setMinutes(d.getMinutes() + n);
    else if (u === 'second') d.setSeconds(d.getSeconds() + n);
    else d.setMilliseconds(d.getMilliseconds() + n);
    return new DayjsObj(d);
  };
  DayjsObj.prototype.subtract = function (val, unit) {
    return this.add(-(Number(val) || 0), unit);
  };
  DayjsObj.prototype.startOf = function (unit) {
    const d = new Date(this.$d.getTime());
    const u = normUnit(unit);
    if (u === 'year') d.setMonth(0, 1);
    if (u === 'year' || u === 'month') d.setDate(1);
    if (u === 'year' || u === 'month' || u === 'day') d.setHours(0, 0, 0, 0);
    else if (u === 'hour') d.setMinutes(0, 0, 0);
    else if (u === 'minute') d.setSeconds(0, 0);
    else if (u === 'second') d.setMilliseconds(0);
    return new DayjsObj(d);
  };
  DayjsObj.prototype.endOf = function (unit) {
    const u = normUnit(unit);
    return this.startOf(u).add(1, u).subtract(1, 'ms');
  };
  DayjsObj.prototype.diff = function (other, unit, asFloat) {
    const o = dayjs(other);
    const msDiff = this.$d.getTime() - o.$d.getTime();
    const u = normUnit(unit);
    let res = msDiff;
    if (u === 'second') res = msDiff / 1000;
    else if (u === 'minute') res = msDiff / 60000;
    else if (u === 'hour') res = msDiff / 3600000;
    else if (u === 'day') res = msDiff / 86400000;
    else if (u === 'week') res = msDiff / 604800000;
    else if (u === 'month') res = (this.year() - o.year()) * 12 + (this.month() - o.month());
    else if (u === 'year') res = this.year() - o.year();
    return asFloat ? res : (res < 0 ? Math.ceil(res) : Math.floor(res));
  };
  DayjsObj.prototype.isBefore = function (other) { return this.valueOf() < dayjs(other).valueOf(); };
  DayjsObj.prototype.isAfter = function (other) { return this.valueOf() > dayjs(other).valueOf(); };
  DayjsObj.prototype.isSame = function (other, unit) {
    if (!unit) return this.valueOf() === dayjs(other).valueOf();
    return this.startOf(unit).valueOf() === dayjs(other).startOf(unit).valueOf();
  };

  function dayjs(input) {
    return new DayjsObj(input);
  }
  dayjs.unix = function (sec) { return new DayjsObj(Number(sec) * 1000); };
  dayjs.isDayjs = function (v) { return v instanceof DayjsObj; };
  dayjs.extend = function () { return dayjs; };
  global.dayjs = dayjs;

  // -------------------------------------------------------------------------
  // Practical Jinja2 template renderer (`jinja2.render(tpl, ctx)`)
  // -------------------------------------------------------------------------
  function jinjaEvalExpr(expr, ctx) {
    const parts = [];
    let cur = '';
    let inStr = null;
    let depth = 0;
    for (let i = 0; i < expr.length; i++) {
      const ch = expr[i];
      if (inStr) {
        cur += ch;
        if (ch === '\\' && i + 1 < expr.length) { cur += expr[++i]; continue; }
        if (ch === inStr) inStr = null;
      } else if (ch === '"' || ch === "'") {
        inStr = ch; cur += ch;
      } else if (ch === '(' || ch === '[' || ch === '{') {
        depth++; cur += ch;
      } else if (ch === ')' || ch === ']' || ch === '}') {
        depth--; cur += ch;
      } else if (ch === '|' && depth === 0 && expr[i + 1] !== '|' && expr[i - 1] !== '|') {
        parts.push(cur.trim());
        cur = '';
      } else {
        cur += ch;
      }
    }
    if (cur.trim()) parts.push(cur.trim());
    if (!parts.length) return '';

    let val = jinjaEvalCore(parts[0], ctx);
    for (let i = 1; i < parts.length; i++) {
      val = jinjaApplyFilter(val, parts[i], ctx);
    }
    return val;
  }

  function jinjaEvalCore(raw, ctx) {
    const s = raw.trim();
    if (!s) return undefined;
    if (s === 'true' || s === 'True') return true;
    if (s === 'false' || s === 'False') return false;
    if (s === 'null' || s === 'none' || s === 'None') return null;
    if (/^-?\d+(\.\d+)?$/.test(s)) return Number(s);
    if ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) {
      return s.slice(1, -1);
    }
    const keys = Object.keys(ctx || {});
    const vals = keys.map(function (k) { return ctx[k]; });
    const jsExpr = s
      .replace(/\bTrue\b/g, 'true')
      .replace(/\bFalse\b/g, 'false')
      .replace(/\bNone\b/g, 'null')
      .replace(/\band\b/g, '&&')
      .replace(/\bor\b/g, '||')
      .replace(/\bnot\s+/g, '!');
    try {
      const fn = new Function(keys.join(','), 'return (' + jsExpr + ');');
      return fn.apply(null, vals);
    } catch (_) {
      return undefined;
    }
  }

  function jinjaApplyFilter(val, filterSpec, ctx) {
    const m = filterSpec.match(/^([A-Za-z_][A-Za-z0-9_]*)(?:\(([\s\S]*)\))?$/);
    if (!m) return val;
    const name = m[1];
    const argStr = m[2] != null ? m[2].trim() : '';
    const args = argStr ? argStr.split(',').map(function (a) { return jinjaEvalCore(a, ctx); }) : [];
    if (name === 'default' || name === 'd') return (val === undefined || val === null || val === '') ? (args[0] !== undefined ? args[0] : '') : val;
    if (name === 'length') return val == null ? 0 : (val.length != null ? val.length : Object.keys(val).length);
    if (name === 'lower') return String(val == null ? '' : val).toLowerCase();
    if (name === 'upper') return String(val == null ? '' : val).toUpperCase();
    if (name === 'trim') return String(val == null ? '' : val).trim();
    if (name === 'int') return parseInt(val, 10) || 0;
    if (name === 'float') return parseFloat(val) || 0;
    if (name === 'string') return String(val == null ? '' : val);
    if (name === 'join') return Array.isArray(val) ? val.join(args[0] != null ? String(args[0]) : '') : String(val == null ? '' : val);
    if (name === 'replace') return String(val == null ? '' : val).split(String(args[0] || '')).join(String(args[1] || ''));
    if (name === 'urlencode') return encodeURIComponent(String(val == null ? '' : val));
    if (name === 'tojson') return JSON.stringify(val);
    if (name === 'first') return Array.isArray(val) ? val[0] : (typeof val === 'string' ? val[0] : val);
    if (name === 'last') return Array.isArray(val) ? val[val.length - 1] : (typeof val === 'string' ? val[val.length - 1] : val);
    if (name === 'reverse') return Array.isArray(val) ? val.slice().reverse() : String(val == null ? '' : val).split('').reverse().join('');
    if (name === 'escape' || name === 'e') {
      return String(val == null ? '' : val)
        .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    }
    return val;
  }

  function tokenizeJinja(tpl) {
    const tokens = [];
    const re = /(\{#[\s\S]*?#\}|\{\{-?[\s\S]*?-?\}\}|\{%-?[\s\S]*?-?%\})/g;
    let last = 0;
    let m;
    while ((m = re.exec(tpl)) !== null) {
      if (m.index > last) tokens.push({ type: 'text', val: tpl.slice(last, m.index) });
      const raw = m[1];
      if (raw.startsWith('{#')) {
        // comment
      } else if (raw.startsWith('{{')) {
        tokens.push({ type: 'expr', val: raw.replace(/^\{\{-?/, '').replace(/-?\}\}$/, '').trim() });
      } else {
        tokens.push({ type: 'tag', val: raw.replace(/^\{%-?/, '').replace(/-?%\}$/, '').trim() });
      }
      last = m.index + raw.length;
    }
    if (last < tpl.length) tokens.push({ type: 'text', val: tpl.slice(last) });
    return tokens;
  }

  function renderJinjaTokens(tokens, start, end, ctx) {
    let out = '';
    let i = start;
    while (i < end) {
      const t = tokens[i];
      if (t.type === 'text') {
        out += t.val;
        i++;
      } else if (t.type === 'expr') {
        const v = jinjaEvalExpr(t.val, ctx);
        out += v == null ? '' : String(v);
        i++;
      } else if (t.type === 'tag') {
        const setMatch = t.val.match(/^set\s+([A-Za-z_$][A-Za-z0-9_$]*)\s*=\s*([\s\S]+)$/);
        if (setMatch) {
          ctx[setMatch[1]] = jinjaEvalExpr(setMatch[2], ctx);
          i++;
          continue;
        }
        const forMatch = t.val.match(/^for\s+([A-Za-z_$][A-Za-z0-9_$]*(?:\s*,\s*[A-Za-z_$][A-Za-z0-9_$]*)?)\s+in\s+([\s\S]+)$/);
        if (forMatch) {
          let depth = 1;
          let j = i + 1;
          while (j < end && depth > 0) {
            if (tokens[j].type === 'tag') {
              if (/^for\b/.test(tokens[j].val)) depth++;
              else if (/^endfor\b/.test(tokens[j].val)) depth--;
            }
            if (depth > 0) j++;
          }
          const vars = forMatch[1].split(',').map(function (x) { return x.trim(); });
          const iter = jinjaEvalExpr(forMatch[2], ctx);
          if (iter && typeof iter === 'object') {
            const entries = Array.isArray(iter)
              ? iter.map(function (v, idx) { return [idx, v]; })
              : Object.keys(iter).map(function (k) { return [k, iter[k]]; });
            for (let idx = 0; idx < entries.length; idx++) {
              const childCtx = Object.assign({}, ctx);
              if (vars.length === 1) childCtx[vars[0]] = entries[idx][1];
              else { childCtx[vars[0]] = entries[idx][0]; childCtx[vars[1]] = entries[idx][1]; }
              childCtx.loop = {
                index: idx + 1,
                index0: idx,
                first: idx === 0,
                last: idx === entries.length - 1,
                length: entries.length
              };
              out += renderJinjaTokens(tokens, i + 1, j, childCtx);
            }
          }
          i = j + 1;
          continue;
        }
        const ifMatch = t.val.match(/^if\s+([\s\S]+)$/);
        if (ifMatch) {
          const branches = [{ cond: ifMatch[1], start: i + 1, end: -1 }];
          let depth = 1;
          let j = i + 1;
          while (j < end && depth > 0) {
            if (tokens[j].type === 'tag') {
              const tv = tokens[j].val;
              if (/^if\b/.test(tv)) depth++;
              else if (/^endif\b/.test(tv)) {
                depth--;
                if (depth === 0) { branches[branches.length - 1].end = j; break; }
              } else if (depth === 1 && /^elif\s+/.test(tv)) {
                branches[branches.length - 1].end = j;
                branches.push({ cond: tv.replace(/^elif\s+/, ''), start: j + 1, end: -1 });
              } else if (depth === 1 && /^else\b/.test(tv)) {
                branches[branches.length - 1].end = j;
                branches.push({ cond: null, start: j + 1, end: -1 });
              }
            }
            j++;
          }
          for (let b = 0; b < branches.length; b++) {
            const br = branches[b];
            if (br.end < 0) br.end = j;
            if (br.cond === null || jinjaEvalExpr(br.cond, ctx)) {
              out += renderJinjaTokens(tokens, br.start, br.end, Object.assign({}, ctx));
              break;
            }
          }
          i = j + 1;
          continue;
        }
        i++;
      }
    }
    return out;
  }

  const jinja2 = {
    render: function (template, context) {
      const tokens = tokenizeJinja(String(template == null ? '' : template));
      return renderJinjaTokens(tokens, 0, tokens.length, Object.assign({}, context || {}));
    },
    compile: function (template) {
      return {
        render: function (context) { return jinja2.render(template, context); }
      };
    }
  };
  global.jinja2 = jinja2;

  // -------------------------------------------------------------------------
  // Comprehensive Lodash-compatible `_` utility (Array + Array-like/Cheerio + Object)
  // -------------------------------------------------------------------------
  function isArrayLikeCol(v) {
    return v != null && typeof v !== 'function' && typeof v !== 'string' &&
      typeof v.length === 'number' && v.length >= 0 && v.length <= 0xffffffff;
  }

  function toIteratee(fn) {
    if (typeof fn === 'function') return fn;
    if (typeof fn === 'string') return function (obj) { return lodash.get(obj, fn); };
    if (Array.isArray(fn) && fn.length >= 2) {
      return function (obj) { return lodash.get(obj, fn[0]) === fn[1]; };
    }
    if (fn && typeof fn === 'object') {
      const keys = Object.keys(fn);
      return function (obj) {
        if (!obj || typeof obj !== 'object') return false;
        for (let i = 0; i < keys.length; i++) {
          if (obj[keys[i]] !== fn[keys[i]]) return false;
        }
        return true;
      };
    }
    return function (x) { return x; };
  }

  function pathToSegments(path) {
    if (Array.isArray(path)) return path.map(String);
    const out = [];
    String(path == null ? '' : path).replace(/[^.[\]]+|\[(?:(-?\d+(?:\.\d+)?)|(["'])((?:(?!\2)[^\\]|\\.)*?)\2)\]/g, function (m, num, q, str) {
      out.push(q ? str.replace(/\\(.)/g, '$1') : (num !== undefined ? num : m));
    });
    return out;
  }

  function deepCloneValue(val) {
    if (val === null || typeof val !== 'object') return val;
    if (val instanceof Date) return new Date(val.getTime());
    if (val instanceof RegExp) return new RegExp(val.source, val.flags);
    if (Array.isArray(val)) return val.map(deepCloneValue);
    const out = {};
    for (const k of Object.keys(val)) out[k] = deepCloneValue(val[k]);
    return out;
  }

  function deepMergeTarget(target, src) {
    if (!src || typeof src !== 'object') return target;
    for (const k of Object.keys(src)) {
      const sv = src[k];
      const tv = target[k];
      if (sv && typeof sv === 'object' && !Array.isArray(sv) && tv && typeof tv === 'object' && !Array.isArray(tv)) {
        deepMergeTarget(tv, sv);
      } else {
        target[k] = sv;
      }
    }
    return target;
  }

  function deepEqualValues(a, b) {
    if (a === b) return true;
    if (!a || !b || typeof a !== 'object' || typeof b !== 'object') return false;
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    const ka = Object.keys(a), kb = Object.keys(b);
    if (ka.length !== kb.length) return false;
    for (let i = 0; i < ka.length; i++) {
      const k = ka[i];
      if (!Object.prototype.hasOwnProperty.call(b, k) || !deepEqualValues(a[k], b[k])) return false;
    }
    return true;
  }

  function toCollectionEntries(col) {
    if (col == null) return [];
    if (Array.isArray(col) || isArrayLikeCol(col)) {
      const out = [];
      for (let i = 0; i < col.length; i++) out.push([i, col[i]]);
      return out;
    }
    if (typeof col === 'string') {
      const out = [];
      for (let i = 0; i < col.length; i++) out.push([i, col[i]]);
      return out;
    }
    if (typeof col === 'object') {
      return Object.keys(col).map(function (k) { return [k, col[k]]; });
    }
    return [];
  }

  const lodash = {
    isArray: Array.isArray,
    isArrayLike: isArrayLikeCol,
    isString: function (v) { return typeof v === 'string' || v instanceof String; },
    isNumber: function (v) { return typeof v === 'number' || v instanceof Number; },
    isBoolean: function (v) { return typeof v === 'boolean' || v instanceof Boolean; },
    isFunction: function (v) { return typeof v === 'function'; },
    isObject: function (v) { return v != null && (typeof v === 'object' || typeof v === 'function'); },
    isPlainObject: function (v) {
      if (!v || typeof v !== 'object') return false;
      const proto = Object.getPrototypeOf(v);
      return proto === Object.prototype || proto === null;
    },
    isNil: function (v) { return v == null; },
    isNull: function (v) { return v === null; },
    isUndefined: function (v) { return v === undefined; },
    isEqual: deepEqualValues,
    isEmpty: function (v) {
      if (v == null || typeof v === 'boolean' || typeof v === 'number') return true;
      if (typeof v === 'string' || Array.isArray(v)) return v.length === 0;
      if (v instanceof Map || v instanceof Set) return v.size === 0;
      if (isArrayLikeCol(v)) return v.length === 0;
      if (typeof v === 'object') return Object.keys(v).length === 0;
      return true;
    },
    toArray: function (col) {
      return toCollectionEntries(col).map(function (e) { return e[1]; });
    },
    toNumber: function (v) { return Number(v); },
    toString: function (v) { return v == null ? '' : String(v); },

    // Collection
    each: function (col, fn) {
      const entries = toCollectionEntries(col);
      for (let i = 0; i < entries.length; i++) {
        if (fn(entries[i][1], entries[i][0], col) === false) break;
      }
      return col;
    },
    forEach: function (col, fn) { return lodash.each(col, fn); },
    map: function (col, fn) {
      const it = toIteratee(fn);
      const entries = toCollectionEntries(col);
      const out = [];
      for (let i = 0; i < entries.length; i++) {
        out.push(it(entries[i][1], entries[i][0], col));
      }
      return out;
    },
    filter: function (col, fn) {
      const it = toIteratee(fn);
      const entries = toCollectionEntries(col);
      const out = [];
      for (let i = 0; i < entries.length; i++) {
        if (it(entries[i][1], entries[i][0], col)) out.push(entries[i][1]);
      }
      return out;
    },
    reject: function (col, fn) {
      const it = toIteratee(fn);
      return lodash.filter(col, function (v, k, c) { return !it(v, k, c); });
    },
    find: function (col, fn) {
      const it = toIteratee(fn);
      const entries = toCollectionEntries(col);
      for (let i = 0; i < entries.length; i++) {
        if (it(entries[i][1], entries[i][0], col)) return entries[i][1];
      }
      return undefined;
    },
    findIndex: function (arr, fn, fromIdx) {
      const list = lodash.toArray(arr);
      const it = toIteratee(fn);
      for (let i = Math.max(0, fromIdx || 0); i < list.length; i++) {
        if (it(list[i], i, list)) return i;
      }
      return -1;
    },
    some: function (col, fn) {
      const it = toIteratee(fn);
      const entries = toCollectionEntries(col);
      for (let i = 0; i < entries.length; i++) {
        if (it(entries[i][1], entries[i][0], col)) return true;
      }
      return false;
    },
    every: function (col, fn) {
      const it = toIteratee(fn);
      const entries = toCollectionEntries(col);
      for (let i = 0; i < entries.length; i++) {
        if (!it(entries[i][1], entries[i][0], col)) return false;
      }
      return true;
    },
    reduce: function (col, fn, acc) {
      const entries = toCollectionEntries(col);
      let idx = 0;
      let result = acc;
      if (arguments.length < 3 && entries.length) {
        result = entries[0][1];
        idx = 1;
      }
      for (; idx < entries.length; idx++) {
        result = fn(result, entries[idx][1], entries[idx][0], col);
      }
      return result;
    },
    includes: function (col, target) {
      if (typeof col === 'string') return col.indexOf(String(target)) >= 0;
      const list = lodash.toArray(col);
      return list.indexOf(target) >= 0;
    },
    size: function (col) {
      if (col == null) return 0;
      if (typeof col === 'string' || Array.isArray(col) || isArrayLikeCol(col)) return col.length;
      if (col instanceof Map || col instanceof Set) return col.size;
      if (typeof col === 'object') return Object.keys(col).length;
      return 0;
    },
    sortBy: function (col, iteratees) {
      const list = lodash.toArray(col);
      const fns = (Array.isArray(iteratees) ? iteratees : [iteratees]).map(toIteratee);
      return list.slice().sort(function (a, b) {
        for (let i = 0; i < fns.length; i++) {
          const va = fns[i](a), vb = fns[i](b);
          if (va < vb) return -1;
          if (va > vb) return 1;
        }
        return 0;
      });
    },
    orderBy: function (col, iteratees, orders) {
      const list = lodash.toArray(col);
      const fns = (Array.isArray(iteratees) ? iteratees : [iteratees]).map(toIteratee);
      const ords = Array.isArray(orders) ? orders : (orders ? [orders] : []);
      return list.slice().sort(function (a, b) {
        for (let i = 0; i < fns.length; i++) {
          const va = fns[i](a), vb = fns[i](b);
          const desc = ords[i] === 'desc';
          if (va < vb) return desc ? 1 : -1;
          if (va > vb) return desc ? -1 : 1;
        }
        return 0;
      });
    },
    groupBy: function (col, fn) {
      const it = toIteratee(fn);
      const out = {};
      lodash.each(col, function (v) {
        const k = String(it(v));
        if (!out[k]) out[k] = [];
        out[k].push(v);
      });
      return out;
    },
    keyBy: function (col, fn) {
      const it = toIteratee(fn);
      const out = {};
      lodash.each(col, function (v) { out[String(it(v))] = v; });
      return out;
    },
    countBy: function (col, fn) {
      const it = toIteratee(fn);
      const out = {};
      lodash.each(col, function (v) {
        const k = String(it(v));
        out[k] = (out[k] || 0) + 1;
      });
      return out;
    },
    partition: function (col, fn) {
      const it = toIteratee(fn);
      const a = [], b = [];
      lodash.each(col, function (v) { (it(v) ? a : b).push(v); });
      return [a, b];
    },
    sample: function (col) {
      const list = lodash.toArray(col);
      return list.length ? list[Math.floor(Math.random() * list.length)] : undefined;
    },
    shuffle: function (col) {
      const list = lodash.toArray(col);
      for (let i = list.length - 1; i > 0; i--) {
        const j = Math.floor(Math.random() * (i + 1));
        const t = list[i]; list[i] = list[j]; list[j] = t;
      }
      return list;
    },

    // Array
    uniq: function (arr) {
      const seen = new Set();
      const out = [];
      for (const v of lodash.toArray(arr)) {
        if (!seen.has(v)) { seen.add(v); out.push(v); }
      }
      return out;
    },
    uniqBy: function (arr, fn) {
      const it = toIteratee(fn);
      const seen = new Set();
      const out = [];
      for (const v of lodash.toArray(arr)) {
        const k = it(v);
        if (!seen.has(k)) { seen.add(k); out.push(v); }
      }
      return out;
    },
    chunk: function (arr, size) {
      const list = lodash.toArray(arr);
      const s = Math.max(1, parseInt(size, 10) || 1);
      const out = [];
      for (let i = 0; i < list.length; i += s) out.push(list.slice(i, i + s));
      return out;
    },
    flatten: function (arr) {
      const out = [];
      for (const v of lodash.toArray(arr)) {
        if (Array.isArray(v)) out.push.apply(out, v);
        else out.push(v);
      }
      return out;
    },
    flattenDeep: function (arr) {
      const out = [];
      (function walk(a) {
        for (const v of lodash.toArray(a)) {
          if (Array.isArray(v)) walk(v);
          else out.push(v);
        }
      })(arr);
      return out;
    },
    compact: function (arr) { return lodash.toArray(arr).filter(Boolean); },
    concat: function (arr) {
      const out = lodash.toArray(arr);
      for (let i = 1; i < arguments.length; i++) {
        const a = arguments[i];
        if (Array.isArray(a)) out.push.apply(out, a);
        else out.push(a);
      }
      return out;
    },
    head: function (arr) { const l = lodash.toArray(arr); return l[0]; },
    first: function (arr) { const l = lodash.toArray(arr); return l[0]; },
    last: function (arr) { const l = lodash.toArray(arr); return l.length ? l[l.length - 1] : undefined; },
    tail: function (arr) { return lodash.toArray(arr).slice(1); },
    initial: function (arr) { const l = lodash.toArray(arr); return l.slice(0, Math.max(0, l.length - 1)); },
    take: function (arr, n) { return lodash.toArray(arr).slice(0, n == null ? 1 : n); },
    drop: function (arr, n) { return lodash.toArray(arr).slice(n == null ? 1 : n); },
    slice: function (arr, start, end) { return lodash.toArray(arr).slice(start, end); },
    without: function (arr) {
      const ex = new Set(Array.prototype.slice.call(arguments, 1));
      return lodash.toArray(arr).filter(function (v) { return !ex.has(v); });
    },
    difference: function (arr, values) {
      const ex = new Set(lodash.toArray(values));
      return lodash.toArray(arr).filter(function (v) { return !ex.has(v); });
    },
    intersection: function (arr, values) {
      const s = new Set(lodash.toArray(values));
      return lodash.uniq(lodash.toArray(arr).filter(function (v) { return s.has(v); }));
    },
    union: function () {
      const out = [];
      for (let i = 0; i < arguments.length; i++) out.push.apply(out, lodash.toArray(arguments[i]));
      return lodash.uniq(out);
    },
    fromPairs: function (pairs) {
      const out = {};
      for (const p of lodash.toArray(pairs)) {
        if (Array.isArray(p) && p.length >= 2) out[p[0]] = p[1];
      }
      return out;
    },
    indexOf: function (arr, val, from) { return lodash.toArray(arr).indexOf(val, from || 0); },
    reverse: function (arr) { return Array.isArray(arr) ? arr.reverse() : lodash.toArray(arr).reverse(); },
    range: function (start, end, step) {
      let s = start, e = end, st = step;
      if (end === undefined) { e = start; s = 0; }
      if (st === undefined) st = s < e ? 1 : -1;
      const out = [];
      if (st === 0) return out;
      if (st > 0) { for (let i = s; i < e; i += st) out.push(i); }
      else { for (let i = s; i > e; i += st) out.push(i); }
      return out;
    },

    // Object
    keys: function (obj) { return obj && typeof obj === 'object' ? Object.keys(obj) : []; },
    values: function (obj) { return obj && typeof obj === 'object' ? Object.values(obj) : []; },
    entries: function (obj) { return obj && typeof obj === 'object' ? Object.entries(obj) : []; },
    toPairs: function (obj) { return obj && typeof obj === 'object' ? Object.entries(obj) : []; },
    assign: function (target) {
      const t = target || {};
      for (let i = 1; i < arguments.length; i++) {
        if (arguments[i] && typeof arguments[i] === 'object') Object.assign(t, arguments[i]);
      }
      return t;
    },
    extend: function () { return lodash.assign.apply(null, arguments); },
    defaults: function (target) {
      const t = target || {};
      for (let i = 1; i < arguments.length; i++) {
        const s = arguments[i];
        if (!s || typeof s !== 'object') continue;
        for (const k of Object.keys(s)) {
          if (t[k] === undefined) t[k] = s[k];
        }
      }
      return t;
    },
    merge: function (target) {
      const t = target || {};
      for (let i = 1; i < arguments.length; i++) deepMergeTarget(t, arguments[i]);
      return t;
    },
    clone: function (v) {
      if (Array.isArray(v)) return v.slice();
      if (v && typeof v === 'object') return Object.assign({}, v);
      return v;
    },
    cloneDeep: deepCloneValue,
    get: function (obj, path, defaultValue) {
      if (obj == null) return defaultValue;
      const segs = pathToSegments(path);
      let cur = obj;
      for (let i = 0; i < segs.length; i++) {
        if (cur == null) return defaultValue;
        cur = cur[segs[i]];
      }
      return cur === undefined ? defaultValue : cur;
    },
    set: function (obj, path, val) {
      if (!obj || typeof obj !== 'object') return obj;
      const segs = pathToSegments(path);
      let cur = obj;
      for (let i = 0; i < segs.length - 1; i++) {
        const k = segs[i];
        if (cur[k] == null || typeof cur[k] !== 'object') {
          cur[k] = /^\d+$/.test(segs[i + 1]) ? [] : {};
        }
        cur = cur[k];
      }
      if (segs.length) cur[segs[segs.length - 1]] = val;
      return obj;
    },
    has: function (obj, path) {
      if (obj == null) return false;
      const segs = pathToSegments(path);
      let cur = obj;
      for (let i = 0; i < segs.length; i++) {
        if (cur == null || !Object.prototype.hasOwnProperty.call(cur, segs[i])) return false;
        cur = cur[segs[i]];
      }
      return segs.length > 0;
    },
    pick: function (obj, keys) {
      const out = {};
      if (!obj || typeof obj !== 'object') return out;
      const list = Array.isArray(keys) ? keys : Array.prototype.slice.call(arguments, 1);
      for (const k of list) {
        if (k in obj) out[k] = obj[k];
      }
      return out;
    },
    omit: function (obj, keys) {
      const out = {};
      if (!obj || typeof obj !== 'object') return out;
      const ex = new Set(Array.isArray(keys) ? keys : Array.prototype.slice.call(arguments, 1));
      for (const k of Object.keys(obj)) {
        if (!ex.has(k)) out[k] = obj[k];
      }
      return out;
    },
    mapValues: function (obj, fn) {
      const it = toIteratee(fn);
      const out = {};
      if (obj && typeof obj === 'object') {
        for (const k of Object.keys(obj)) out[k] = it(obj[k], k, obj);
      }
      return out;
    },
    mapKeys: function (obj, fn) {
      const it = toIteratee(fn);
      const out = {};
      if (obj && typeof obj === 'object') {
        for (const k of Object.keys(obj)) out[String(it(obj[k], k, obj))] = obj[k];
      }
      return out;
    },
    invert: function (obj) {
      const out = {};
      if (obj && typeof obj === 'object') {
        for (const k of Object.keys(obj)) out[String(obj[k])] = k;
      }
      return out;
    },
    findKey: function (obj, fn) {
      const it = toIteratee(fn);
      if (obj && typeof obj === 'object') {
        for (const k of Object.keys(obj)) {
          if (it(obj[k], k, obj)) return k;
        }
      }
      return undefined;
    },

    // String
    trim: function (s, chars) {
      const str = String(s == null ? '' : s);
      if (!chars) return str.trim();
      const esc = String(chars).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      return str.replace(new RegExp('^[' + esc + ']+|[' + esc + ']+$', 'g'), '');
    },
    trimStart: function (s, chars) {
      const str = String(s == null ? '' : s);
      if (!chars) return str.replace(/^\s+/, '');
      const esc = String(chars).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      return str.replace(new RegExp('^[' + esc + ']+'), '');
    },
    trimEnd: function (s, chars) {
      const str = String(s == null ? '' : s);
      if (!chars) return str.replace(/\s+$/, '');
      const esc = String(chars).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
      return str.replace(new RegExp('[' + esc + ']+$'), '');
    },
    split: function (s, sep, limit) { return String(s == null ? '' : s).split(sep, limit); },
    join: function (arr, sep) { return lodash.toArray(arr).join(sep === undefined ? ',' : sep); },
    startsWith: function (s, target, pos) { return String(s == null ? '' : s).startsWith(String(target), pos || 0); },
    endsWith: function (s, target, len) {
      const str = String(s == null ? '' : s);
      return str.endsWith(String(target), len === undefined ? str.length : len);
    },
    replace: function (s, pat, rep) { return String(s == null ? '' : s).replace(pat, rep); },
    toLower: function (s) { return String(s == null ? '' : s).toLowerCase(); },
    toUpper: function (s) { return String(s == null ? '' : s).toUpperCase(); },
    lowerCase: function (s) { return String(s == null ? '' : s).toLowerCase(); },
    upperCase: function (s) { return String(s == null ? '' : s).toUpperCase(); },
    capitalize: function (s) {
      const str = String(s == null ? '' : s);
      return str ? str[0].toUpperCase() + str.slice(1).toLowerCase() : '';
    },
    padStart: function (s, len, ch) { return String(s == null ? '' : s).padStart(len || 0, ch === undefined ? ' ' : ch); },
    padEnd: function (s, len, ch) { return String(s == null ? '' : s).padEnd(len || 0, ch === undefined ? ' ' : ch); },
    repeat: function (s, n) { return String(s == null ? '' : s).repeat(Math.max(0, n || 0)); },
    escape: function (s) {
      return String(s == null ? '' : s)
        .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
    },
    unescape: function (s) {
      return String(s == null ? '' : s)
        .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>')
        .replace(/&quot;/g, '"').replace(/&#39;/g, "'");
    },

    // Math
    floor: function (n, prec) {
      const p = prec ? Math.pow(10, prec) : 1;
      return Math.floor(Number(n) * p) / p;
    },
    ceil: function (n, prec) {
      const p = prec ? Math.pow(10, prec) : 1;
      return Math.ceil(Number(n) * p) / p;
    },
    round: function (n, prec) {
      const p = prec ? Math.pow(10, prec) : 1;
      return Math.round(Number(n) * p) / p;
    },
    clamp: function (n, lower, upper) { return Math.min(Math.max(Number(n), lower), upper); },
    random: function (lower, upper, floating) {
      let lo = lower, hi = upper;
      if (hi === undefined) { hi = lo === undefined ? 1 : lo; lo = 0; }
      const r = lo + Math.random() * (hi - lo);
      return floating ? r : Math.floor(lo + Math.random() * (hi - lo + 1));
    },
    min: function (arr) { const l = lodash.toArray(arr); return l.length ? Math.min.apply(null, l) : undefined; },
    max: function (arr) { const l = lodash.toArray(arr); return l.length ? Math.max.apply(null, l) : undefined; },
    sum: function (arr) { return lodash.toArray(arr).reduce(function (a, b) { return a + Number(b || 0); }, 0); },
    sumBy: function (arr, fn) {
      const it = toIteratee(fn);
      return lodash.toArray(arr).reduce(function (a, b) { return a + Number(it(b) || 0); }, 0);
    },
    mean: function (arr) { const l = lodash.toArray(arr); return l.length ? lodash.sum(l) / l.length : NaN; },
    inRange: function (n, start, end) {
      let s = start, e = end;
      if (e === undefined) { e = s; s = 0; }
      return n >= Math.min(s, e) && n < Math.max(s, e);
    },

    // Util
    identity: function (x) { return x; },
    noop: function () {},
    constant: function (x) { return function () { return x; }; },
    times: function (n, fn) {
      const out = [];
      for (let i = 0; i < (n || 0); i++) out.push(fn ? fn(i) : i);
      return out;
    }
  };
  global._ = lodash;

  // -------------------------------------------------------------------------
  // Pure-JS HTML5-tolerant DOM Parser & TVBox/drpy/CatVod pdfa / pdfh / pd
  // -------------------------------------------------------------------------
  const VOID_TAGS = new Set([
    'area','base','br','col','embed','hr','img','input','link','meta','param','source','track','wbr'
  ]);
  const HTML_ENTITIES = {
    '&amp;': '&', '&lt;': '<', '&gt;': '>', '&quot;': '"', '&#39;': "'", '&apos;': "'", '&nbsp;': ' '
  };
  function decodeEntities(s) {
    if (!s || s.indexOf('&') < 0) return s || '';
    return s.replace(/&(?:#x([0-9a-fA-F]+)|#(\d+)|([a-zA-Z]+));/g, function (m, hex, dec) {
      if (hex) {
        const cp = parseInt(hex, 16);
        return (cp >= 0 && cp <= 0x10FFFF) ? String.fromCodePoint(cp) : m;
      }
      if (dec) {
        const cp = parseInt(dec, 10);
        return (cp >= 0 && cp <= 0x10FFFF) ? String.fromCodePoint(cp) : m;
      }
      return HTML_ENTITIES[m] || m;
    });
  }

  function makeTextNode(rawText, parent) {
    return { type: 'text', text: rawText, data: decodeEntities(rawText), parent: parent || null };
  }

  function parseHtmlDom(html) {
    const src = String(html == null ? '' : html);
    const root = { type: 'root', tag: '#root', name: '#root', attrs: {}, attribs: {}, children: [], parent: null };
    const stack = [root];
    let i = 0;
    const len = src.length;
    while (i < len) {
      const lt = src.indexOf('<', i);
      if (lt < 0) {
        if (i < len) {
          const par = stack[stack.length - 1];
          par.children.push(makeTextNode(src.substring(i), par));
        }
        break;
      }
      if (lt > i) {
        const par = stack[stack.length - 1];
        par.children.push(makeTextNode(src.substring(i, lt), par));
      }
      if (src.startsWith('<!--', lt)) {
        const end = src.indexOf('-->', lt + 4);
        i = end < 0 ? len : end + 3;
        continue;
      }
      if (src.startsWith('<!', lt) || src.startsWith('<?', lt)) {
        const gt = src.indexOf('>', lt + 2);
        i = gt < 0 ? len : gt + 1;
        continue;
      }
      if (src[lt + 1] === '/') {
        const gt = src.indexOf('>', lt + 2);
        const closeTag = (gt < 0 ? src.substring(lt + 2) : src.substring(lt + 2, gt)).trim().toLowerCase();
        for (let k = stack.length - 1; k >= 1; k--) {
          if (stack[k].tag === closeTag) {
            stack.length = k;
            break;
          }
        }
        i = gt < 0 ? len : gt + 1;
        continue;
      }
      let p = lt + 1;
      while (p < len && /[A-Za-z0-9:-]/.test(src[p])) p++;
      const tag = src.substring(lt + 1, p).toLowerCase();
      if (!tag) {
        const par = stack[stack.length - 1];
        par.children.push(makeTextNode('<', par));
        i = lt + 1;
        continue;
      }
      const attrs = {};
      let selfClose = false;
      while (p < len) {
        while (p < len && /\s/.test(src[p])) p++;
        if (p >= len) break;
        const startPos = p;
        if (src[p] === '>') { p++; break; }
        if (src[p] === '/' && src[p + 1] === '>') { selfClose = true; p += 2; break; }
        if (src[p] === '/') { p++; continue; }
        let aStart = p;
        while (p < len && !/[\s=\/>]/.test(src[p])) p++;
        const aName = src.substring(aStart, p).toLowerCase();
        while (p < len && /\s/.test(src[p])) p++;
        let aVal = '';
        if (src[p] === '=') {
          p++;
          while (p < len && /\s/.test(src[p])) p++;
          if (src[p] === '"' || src[p] === "'") {
            const q = src[p++];
            const vStart = p;
            const vEnd = src.indexOf(q, p);
            if (vEnd < 0) { aVal = src.substring(vStart); p = len; }
            else { aVal = src.substring(vStart, vEnd); p = vEnd + 1; }
          } else {
            const vStart = p;
            while (p < len && !/[\s>]/.test(src[p])) p++;
            aVal = src.substring(vStart, p);
          }
        }
        if (aName) attrs[aName] = decodeEntities(aVal);
        if (p === startPos) { p++; }
      }
      const parent = stack[stack.length - 1];
      const node = { type: 'el', tag: tag, name: tag, attrs: attrs, attribs: attrs, children: [], parent: parent };
      parent.children.push(node);
      if (tag === 'script' || tag === 'style') {
        const closeRe = new RegExp('</' + tag + '\\s*>', 'i');
        const rest = src.substring(p);
        const m = closeRe.exec(rest);
        if (m) {
          node.children.push(makeTextNode(rest.substring(0, m.index), node));
          i = p + m.index + m[0].length;
        } else {
          node.children.push(makeTextNode(rest, node));
          i = len;
        }
        continue;
      }
      if (!selfClose && !VOID_TAGS.has(tag)) {
        stack.push(node);
      }
      i = p;
    }
    return root;
  }

  function serializeInnerHtml(node) {
    let out = '';
    for (const c of node.children || []) {
      if (c.type === 'text') out += c.text;
      else out += serializeOuterHtml(c);
    }
    return out;
  }

  function serializeOuterHtml(node) {
    if (node.type === 'root') return serializeInnerHtml(node);
    if (node.type === 'text') return node.text;
    let out = '<' + node.tag;
    for (const k of Object.keys(node.attrs || {})) {
      const v = String(node.attrs[k] == null ? '' : node.attrs[k]).replace(/"/g, '&quot;');
      out += ' ' + k + '="' + v + '"';
    }
    if (VOID_TAGS.has(node.tag)) return out + '>';
    return out + '>' + serializeInnerHtml(node) + '</' + node.tag + '>';
  }

  function extractText(node, excludeSet) {
    if (!node || (excludeSet && excludeSet.has(node))) return '';
    if (node.type === 'text') return node.data != null ? node.data : decodeEntities(node.text);
    let out = '';
    for (const c of node.children || []) out += extractText(c, excludeSet);
    return out;
  }

  // Nesting-aware selector splitter (respects (...) and [...] so :contains(>) is never split!)
  function splitSelectorTopLevel(str, delim) {
    const out = [];
    let cur = '';
    let pDepth = 0, bDepth = 0;
    let quote = null;
    for (let i = 0; i < str.length; i++) {
      const ch = str[i];
      if (quote) {
        cur += ch;
        if (ch === '\\' && i + 1 < str.length) { cur += str[++i]; continue; }
        if (ch === quote) quote = null;
      } else if (ch === '"' || ch === "'") {
        quote = ch; cur += ch;
      } else if (ch === '(') {
        pDepth++; cur += ch;
      } else if (ch === ')') {
        if (pDepth > 0) pDepth--; cur += ch;
      } else if (ch === '[') {
        bDepth++; cur += ch;
      } else if (ch === ']') {
        if (bDepth > 0) bDepth--; cur += ch;
      } else if (ch === delim && pDepth === 0 && bDepth === 0) {
        out.push(cur.trim());
        cur = '';
      } else {
        cur += ch;
      }
    }
    if (cur.trim()) out.push(cur.trim());
    return out;
  }

  function tokenizeSelectorChain(group) {
    const tokens = [];
    let cur = '';
    let pDepth = 0, bDepth = 0;
    let quote = null;
    for (let i = 0; i < group.length; i++) {
      const ch = group[i];
      if (quote) {
        cur += ch;
        if (ch === '\\' && i + 1 < group.length) { cur += group[++i]; continue; }
        if (ch === quote) quote = null;
      } else if (ch === '"' || ch === "'") {
        quote = ch; cur += ch;
      } else if (ch === '(') {
        pDepth++; cur += ch;
      } else if (ch === ')') {
        if (pDepth > 0) pDepth--; cur += ch;
      } else if (ch === '[') {
        bDepth++; cur += ch;
      } else if (ch === ']') {
        if (bDepth > 0) bDepth--; cur += ch;
      } else if (pDepth === 0 && bDepth === 0 && (ch === '>' || ch === '+' || ch === '~')) {
        if (cur.trim()) tokens.push(cur.trim());
        tokens.push(ch);
        cur = '';
      } else if (pDepth === 0 && bDepth === 0 && /\s/.test(ch)) {
        if (cur.trim()) { tokens.push(cur.trim()); cur = ''; }
      } else {
        cur += ch;
      }
    }
    if (cur.trim()) tokens.push(cur.trim());
    return tokens;
  }

  function stripQuotes(s) {
    const t = String(s == null ? '' : s).trim();
    if ((t.startsWith('"') && t.endsWith('"')) || (t.startsWith("'") && t.endsWith("'"))) {
      return t.slice(1, -1);
    }
    return t;
  }

  function parseSimpleSelector(sel) {
    const out = {
      tag: null, id: null, classes: [], attrs: [],
      eq: null, first: false, last: false,
      firstChild: false, lastChild: false, nthChild: null,
      even: false, odd: false, gt: null, lt: null,
      contains: [], hasList: [], notList: []
    };
    let s = sel.trim();
    // Extract functional pseudos carefully with balanced parens
    s = s.replace(/:(contains|has|not|eq|gt|lt|nth-child)\(([^)]*)\)/gi, function (_, name, arg) {
      const n = name.toLowerCase();
      if (n === 'eq') out.eq = parseInt(arg.trim(), 10);
      else if (n === 'gt') out.gt = parseInt(arg.trim(), 10);
      else if (n === 'lt') out.lt = parseInt(arg.trim(), 10);
      else if (n === 'nth-child') out.nthChild = parseInt(arg.trim(), 10);
      else if (n === 'contains') out.contains.push(stripQuotes(arg));
      else if (n === 'has') out.hasList.push(arg.trim());
      else if (n === 'not') out.notList.push(arg.trim());
      return '';
    });
    if (/:first-child\b/i.test(s)) { out.firstChild = true; s = s.replace(/:first-child\b/i, ''); }
    if (/:last-child\b/i.test(s)) { out.lastChild = true; s = s.replace(/:last-child\b/i, ''); }
    if (/:first\b/i.test(s)) { out.first = true; s = s.replace(/:first\b/i, ''); }
    if (/:last\b/i.test(s)) { out.last = true; s = s.replace(/:last\b/i, ''); }
    if (/:even\b/i.test(s)) { out.even = true; s = s.replace(/:even\b/i, ''); }
    if (/:odd\b/i.test(s)) { out.odd = true; s = s.replace(/:odd\b/i, ''); }
    // Attribute selectors
    s = s.replace(/\[\s*([A-Za-z0-9_:-]+)\s*(?:([*^$|~]?=)\s*(?:"([^"]*)"|'([^']*)'|([^\]]*)))?\s*\]/g,
      function (_, name, op, q1, q2, q3) {
        out.attrs.push({ name: name.toLowerCase(), op: op || '', val: q1 !== undefined ? q1 : (q2 !== undefined ? q2 : (q3 ? q3.trim() : '')) });
        return '';
      });
    // ID & classes & tag
    const idMatch = s.match(/#([A-Za-z0-9_-]+)/);
    if (idMatch) { out.id = idMatch[1]; s = s.replace(idMatch[0], ''); }
    s = s.replace(/\.([A-Za-z0-9_-]+)/g, function (_, cls) { out.classes.push(cls); return ''; });
    const tag = s.trim().toLowerCase();
    if (tag && tag !== '*') out.tag = tag;
    return out;
  }

  function getElementSiblings(node) {
    if (!node || !node.parent) return [];
    return (node.parent.children || []).filter(function (c) { return c.type === 'el'; });
  }

  function matchesSimple(node, spec) {
    if (!node || node.type !== 'el') return false;
    if (spec.tag && node.tag !== spec.tag) return false;
    if (spec.id && node.attrs.id !== spec.id) return false;
    if (spec.classes.length) {
      const clsList = (node.attrs.class || '').split(/\s+/).filter(Boolean);
      for (const c of spec.classes) {
        if (clsList.indexOf(c) < 0) return false;
      }
    }
    for (const a of spec.attrs) {
      if (!(a.name in node.attrs)) return false;
      const v = String(node.attrs[a.name] || '');
      if (a.op === '=' && v !== a.val) return false;
      if (a.op === '*=' && v.indexOf(a.val) < 0) return false;
      if (a.op === '^=' && !v.startsWith(a.val)) return false;
      if (a.op === '$=' && !v.endsWith(a.val)) return false;
      if (a.op === '~=' && v.split(/\s+/).indexOf(a.val) < 0) return false;
      if (a.op === '|=' && v !== a.val && !v.startsWith(a.val + '-')) return false;
    }
    if (spec.firstChild || spec.lastChild || spec.nthChild != null) {
      const sibs = getElementSiblings(node);
      const idx = sibs.indexOf(node);
      if (spec.firstChild && idx !== 0) return false;
      if (spec.lastChild && idx !== sibs.length - 1) return false;
      if (spec.nthChild != null && idx + 1 !== spec.nthChild) return false;
    }
    if (spec.contains.length) {
      const txt = extractText(node);
      for (const needle of spec.contains) {
        if (txt.indexOf(needle) < 0) return false;
      }
    }
    if (spec.hasList.length) {
      for (const subSel of spec.hasList) {
        if (querySelectorNodes([node], subSel, false).length === 0) return false;
      }
    }
    if (spec.notList.length) {
      for (const notSel of spec.notList) {
        if (matchesSimple(node, parseSimpleSelector(notSel))) return false;
      }
    }
    return true;
  }

  function collectDescendants(roots, directOnly) {
    const out = [];
    function walk(node) {
      for (const c of node.children || []) {
        if (c.type !== 'el') continue;
        out.push(c);
        if (!directOnly) walk(c);
      }
    }
    for (const r of roots) {
      if (r) walk(r);
    }
    return out;
  }

  function querySelectorNodes(roots, selector, includeSelf) {
    const trimmed = String(selector || '').trim();
    if (!trimmed) return roots;
    const allowSelf = includeSelf !== undefined ? includeSelf : true;
    const unionGroups = splitSelectorTopLevel(trimmed, ',');
    const resultSet = new Set();
    const results = [];
    for (const group of unionGroups) {
      if (!group) continue;
      const tokens = tokenizeSelectorChain(group);
      let current = roots.slice();
      let combinator = '';
      let firstToken = true;
      for (const tok of tokens) {
        if (tok === '>' || tok === '+' || tok === '~') { combinator = tok; continue; }
        const spec = parseSimpleSelector(tok);
        const candidates = [];
        if (combinator === '+' || combinator === '~') {
          for (const r of current) {
            const sibs = getElementSiblings(r);
            const idx = sibs.indexOf(r);
            if (idx < 0) continue;
            if (combinator === '+') {
              const nxt = sibs[idx + 1];
              if (nxt && matchesSimple(nxt, spec) && candidates.indexOf(nxt) < 0) candidates.push(nxt);
            } else {
              for (let k = idx + 1; k < sibs.length; k++) {
                if (matchesSimple(sibs[k], spec) && candidates.indexOf(sibs[k]) < 0) candidates.push(sibs[k]);
              }
            }
          }
        } else {
          if (firstToken && allowSelf && combinator !== '>') {
            for (const r of current) {
              if (r && r.type === 'el' && matchesSimple(r, spec)) candidates.push(r);
            }
          }
          const desc = collectDescendants(current, combinator === '>');
          for (const d of desc) {
            if (matchesSimple(d, spec) && candidates.indexOf(d) < 0) candidates.push(d);
          }
        }
        let filtered = candidates;
        if (spec.even) filtered = filtered.filter(function (_, idx) { return idx % 2 === 0; });
        if (spec.odd) filtered = filtered.filter(function (_, idx) { return idx % 2 === 1; });
        if (spec.gt != null) filtered = filtered.filter(function (_, idx) { return idx > spec.gt; });
        if (spec.lt != null) filtered = filtered.filter(function (_, idx) { return idx < spec.lt; });
        if (spec.eq != null) {
          const idx = spec.eq < 0 ? filtered.length + spec.eq : spec.eq;
          current = (idx >= 0 && idx < filtered.length) ? [filtered[idx]] : [];
        } else if (spec.first) {
          current = filtered.length ? [filtered[0]] : [];
        } else if (spec.last) {
          current = filtered.length ? [filtered[filtered.length - 1]] : [];
        } else {
          current = filtered;
        }
        combinator = '';
        firstToken = false;
      }
      for (const n of current) {
        if (!resultSet.has(n)) { resultSet.add(n); results.push(n); }
      }
    }
    return results;
  }

  function applyRuleChain(roots, steps) {
    let nodes = roots;
    let excludeSet = null;
    for (const rawStep of steps) {
      const step = rawStep.trim();
      if (!step) continue;
      if (/^-?\d+$/.test(step)) {
        const idx = parseInt(step, 10);
        const realIdx = idx < 0 ? nodes.length + idx : idx;
        nodes = (realIdx >= 0 && realIdx < nodes.length) ? [nodes[realIdx]] : [];
        continue;
      }
      const eqOnly = step.match(/^eq\(\s*(-?\d+)\s*\)$/i);
      if (eqOnly) {
        const idx = parseInt(eqOnly[1], 10);
        const realIdx = idx < 0 ? nodes.length + idx : idx;
        nodes = (realIdx >= 0 && realIdx < nodes.length) ? [nodes[realIdx]] : [];
        continue;
      }
      const exclParts = step.split('--');
      const mainSel = exclParts[0].trim();
      if (mainSel) {
        nodes = querySelectorNodes(nodes, mainSel, true);
      }
      if (exclParts.length > 1 && nodes.length) {
        excludeSet = excludeSet || new Set();
        for (let k = 1; k < exclParts.length; k++) {
          const exSel = exclParts[k].trim();
          if (exSel) {
            for (const exNode of querySelectorNodes(nodes, exSel, true)) excludeSet.add(exNode);
          }
        }
      }
    }
    return { nodes, excludeSet };
  }

  function pdfa(html, rule) {
    if (!html || !rule) return [];
    const doc = parseHtmlDom(html);
    const branches = String(rule).split('||');
    for (const branch of branches) {
      const steps = branch.split('&&').map(s => s.trim()).filter(Boolean);
      if (!steps.length) continue;
      const { nodes } = applyRuleChain([doc], steps);
      if (nodes.length) {
        return nodes.map(serializeOuterHtml);
      }
    }
    return [];
  }

  function pdfh(html, rule) {
    if (!html || !rule) return '';
    const doc = parseHtmlDom(html);
    const rawRule = String(rule).trim();
    const topBranches = rawRule.split('||');
    let expandedBranches = [];
    if (topBranches.length > 1 && topBranches[0].indexOf('&&') >= 0) {
      const firstParts = topBranches[0].split('&&');
      const prefix = firstParts.slice(0, -1).join('&&');
      expandedBranches.push(topBranches[0]);
      for (let i = 1; i < topBranches.length; i++) {
        const b = topBranches[i].trim();
        if (b.indexOf('&&') < 0 && !/[\s.#\[\]>:]/.test(b)) {
          expandedBranches.push(prefix + '&&' + b);
        } else {
          expandedBranches.push(b);
        }
      }
    } else {
      expandedBranches = topBranches;
    }

    for (const branch of expandedBranches) {
      const parts = branch.split('&&').map(s => s.trim()).filter(Boolean);
      if (!parts.length) continue;
      const last = parts[parts.length - 1];
      const lastLower = last.toLowerCase();
      let selectorSteps = parts;
      let extractMode = 'text';
      let attrName = '';

      if (parts.length >= 2) {
        if (lastLower === 'text') {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'text';
        } else if (lastLower === 'html') {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'html';
        } else if (lastLower === 'outerhtml') {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'outerhtml';
        } else if (!/[\s.#\[\]>:]/.test(last) && !/^-?\d+$/.test(last) && !/^eq\(/i.test(last)) {
          selectorSteps = parts.slice(0, -1);
          extractMode = 'attr';
          attrName = lastLower;
        }
      } else {
        if (lastLower === 'text') { selectorSteps = []; extractMode = 'text'; }
        else if (lastLower === 'html') { selectorSteps = []; extractMode = 'html'; }
        else if (lastLower === 'outerhtml') { selectorSteps = []; extractMode = 'outerhtml'; }
      }

      const startNodes = doc.children.filter(c => c.type === 'el').length === 1 && selectorSteps.length === 0
        ? [doc.children.find(c => c.type === 'el')]
        : [doc];
      const { nodes, excludeSet } = selectorSteps.length
        ? applyRuleChain([doc], selectorSteps)
        : { nodes: startNodes, excludeSet: null };

      if (!nodes.length) continue;
      const target = nodes[0];
      let val = '';
      if (extractMode === 'text') {
        val = extractText(target, excludeSet).replace(/\s+/g, ' ').trim();
      } else if (extractMode === 'html') {
        val = serializeInnerHtml(target).trim();
      } else if (extractMode === 'outerhtml') {
        val = serializeOuterHtml(target).trim();
      } else if (extractMode === 'attr') {
        val = String((target.attrs && target.attrs[attrName]) || '').trim();
      }
      if (val) return val;
    }
    return '';
  }

  function pd(html, rule, baseUrl) {
    const val = pdfh(html, rule);
    if (!val) return '';
    return joinUrl(baseUrl || '', val);
  }

  global.pdfa = pdfa;
  global.pdfh = pdfh;
  global.pd = pd;

  // Full-featured Cheerio-compatible shim (Symbol.iterator, attribs, children[].data,
  // :contains/:has/:not, parent/next/prev/siblings/filter/closest/contents/etc.)
  function filterNodesBySelector(nodes, sel) {
    if (!sel) return nodes;
    if (typeof sel === 'function') {
      return nodes.filter(function (n, idx) { return sel.call(n, idx, n); });
    }
    const groups = splitSelectorTopLevel(String(sel), ',');
    const specs = groups.map(parseSimpleSelector);
    return nodes.filter(function (n) {
      return specs.some(function (sp) { return matchesSimple(n, sp); });
    });
  }

  function wrapCheerio(nodes, docRoot) {
    const list = (nodes || []).filter(Boolean);
    const obj = {
      __isCheerio: true,
      length: list.length,
      each: function (fn) {
        for (let i = 0; i < list.length; i++) {
          if (fn.call(list[i], i, list[i]) === false) break;
        }
        return obj;
      },
      map: function (fn) {
        const res = [];
        for (let i = 0; i < list.length; i++) {
          const val = fn.call(list[i], i, list[i]);
          if (val !== undefined && val !== null) {
            if (Array.isArray(val)) res.push.apply(res, val);
            else res.push(val);
          }
        }
        const mapped = {
          length: res.length,
          get: function (idx) { return idx == null ? res.slice() : res[idx]; },
          toArray: function () { return res.slice(); }
        };
        for (let i = 0; i < res.length; i++) mapped[i] = res[i];
        mapped[Symbol.iterator] = function () {
          let idx = 0;
          return {
            next: function () {
              return idx < res.length ? { value: res[idx++], done: false } : { value: undefined, done: true };
            }
          };
        };
        return mapped;
      },
      toArray: function () { return list.slice(); },
      get: function (i) {
        if (i == null) return list.slice();
        const idx = i < 0 ? list.length + i : i;
        return list[idx];
      },
      eq: function (i) {
        const idx = i < 0 ? list.length + i : i;
        return wrapCheerio(idx >= 0 && idx < list.length ? [list[idx]] : [], docRoot);
      },
      slice: function (start, end) {
        return wrapCheerio(list.slice(start, end), docRoot);
      },
      first: function () { return wrapCheerio(list.length ? [list[0]] : [], docRoot); },
      last: function () { return wrapCheerio(list.length ? [list[list.length - 1]] : [], docRoot); },
      find: function (sel) { return wrapCheerio(querySelectorNodes(list, sel, false), docRoot); },
      children: function (sel) {
        const kids = collectDescendants(list, true);
        return wrapCheerio(filterNodesBySelector(kids, sel), docRoot);
      },
      contents: function () {
        const out = [];
        for (const n of list) {
          for (const c of n.children || []) out.push(c);
        }
        return wrapCheerio(out, docRoot);
      },
      parent: function (sel) {
        const seen = new Set();
        const out = [];
        for (const n of list) {
          if (n.parent && n.parent.type === 'el' && !seen.has(n.parent)) {
            seen.add(n.parent); out.push(n.parent);
          }
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      parents: function (sel) {
        const seen = new Set();
        const out = [];
        for (const n of list) {
          let cur = n.parent;
          while (cur && cur.type === 'el') {
            if (!seen.has(cur)) { seen.add(cur); out.push(cur); }
            cur = cur.parent;
          }
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      closest: function (sel) {
        const out = [];
        const seen = new Set();
        for (const n of list) {
          let cur = n;
          while (cur && cur.type === 'el') {
            if (filterNodesBySelector([cur], sel).length) {
              if (!seen.has(cur)) { seen.add(cur); out.push(cur); }
              break;
            }
            cur = cur.parent;
          }
        }
        return wrapCheerio(out, docRoot);
      },
      next: function (sel) {
        const out = [];
        for (const n of list) {
          const sibs = getElementSiblings(n);
          const idx = sibs.indexOf(n);
          if (idx >= 0 && idx + 1 < sibs.length) out.push(sibs[idx + 1]);
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      nextAll: function (sel) {
        const out = [];
        const seen = new Set();
        for (const n of list) {
          const sibs = getElementSiblings(n);
          const idx = sibs.indexOf(n);
          if (idx < 0) continue;
          for (let k = idx + 1; k < sibs.length; k++) {
            if (!seen.has(sibs[k])) { seen.add(sibs[k]); out.push(sibs[k]); }
          }
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      prev: function (sel) {
        const out = [];
        for (const n of list) {
          const sibs = getElementSiblings(n);
          const idx = sibs.indexOf(n);
          if (idx > 0) out.push(sibs[idx - 1]);
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      prevAll: function (sel) {
        const out = [];
        const seen = new Set();
        for (const n of list) {
          const sibs = getElementSiblings(n);
          const idx = sibs.indexOf(n);
          for (let k = idx - 1; k >= 0; k--) {
            if (!seen.has(sibs[k])) { seen.add(sibs[k]); out.push(sibs[k]); }
          }
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      siblings: function (sel) {
        const out = [];
        const seen = new Set();
        for (const n of list) {
          for (const s of getElementSiblings(n)) {
            if (s !== n && !seen.has(s)) { seen.add(s); out.push(s); }
          }
        }
        return wrapCheerio(filterNodesBySelector(out, sel), docRoot);
      },
      filter: function (sel) { return wrapCheerio(filterNodesBySelector(list, sel), docRoot); },
      not: function (sel) {
        const matched = new Set(filterNodesBySelector(list, sel));
        return wrapCheerio(list.filter(function (n) { return !matched.has(n); }), docRoot);
      },
      is: function (sel) { return filterNodesBySelector(list, sel).length > 0; },
      has: function (sel) {
        return wrapCheerio(list.filter(function (n) {
          return querySelectorNodes([n], sel, false).length > 0;
        }), docRoot);
      },
      text: function (val) {
        if (arguments.length > 0) {
          const t = String(val == null ? '' : val);
          for (const n of list) n.children = [makeTextNode(t, n)];
          return obj;
        }
        return list.map(function (n) { return extractText(n); }).join('');
      },
      html: function (val) {
        if (arguments.length > 0) {
          const parsed = parseHtmlDom(val);
          for (const n of list) n.children = parsed.children.slice();
          return obj;
        }
        return list.length ? serializeInnerHtml(list[0]) : '';
      },
      attr: function (name, val) {
        if (name === undefined) {
          return list.length && list[0].attrs ? Object.assign({}, list[0].attrs) : undefined;
        }
        const key = String(name).toLowerCase();
        if (arguments.length > 1) {
          for (const n of list) {
            if (n.attrs) n.attrs[key] = String(val == null ? '' : val);
          }
          return obj;
        }
        if (!list.length || !list[0].attrs) return undefined;
        return list[0].attrs[key];
      },
      data: function (name) {
        if (!list.length || !list[0].attrs) return undefined;
        if (name === undefined) {
          const out = {};
          for (const k of Object.keys(list[0].attrs)) {
            if (k.startsWith('data-')) out[k.slice(5)] = list[0].attrs[k];
          }
          return out;
        }
        return list[0].attrs['data-' + String(name).toLowerCase()];
      },
      hasClass: function (cls) {
        if (!list.length || !list[0].attrs) return false;
        return (list[0].attrs.class || '').split(/\s+/).indexOf(String(cls)) >= 0;
      },
      val: function () { return obj.attr('value') || ''; }
    };
    for (let i = 0; i < list.length; i++) obj[i] = list[i];
    obj[Symbol.iterator] = function () {
      let idx = 0;
      return {
        next: function () {
          return idx < list.length ? { value: list[idx++], done: false } : { value: undefined, done: true };
        }
      };
    };
    return obj;
  }

  const cheerioShim = {
    load: function (html) {
      const root = parseHtmlDom(html);
      const $ = function (sel, context) {
        if (typeof sel === 'string') {
          if (context) {
            const ctxNodes = context.__isCheerio
              ? context.toArray()
              : (context.type ? [context] : (typeof context === 'string' ? querySelectorNodes([root], context, false) : [root]));
            return wrapCheerio(querySelectorNodes(ctxNodes, sel, false), root);
          }
          return wrapCheerio(querySelectorNodes([root], sel, false), root);
        }
        if (sel && sel.__isCheerio) return sel;
        if (Array.isArray(sel)) return wrapCheerio(sel, root);
        if (sel && sel.type) return wrapCheerio([sel], root);
        return wrapCheerio([], root);
      };
      $.html = function (el) {
        if (!el) return serializeInnerHtml(root);
        if (el.__isCheerio) return el.toArray().map(serializeOuterHtml).join('');
        return serializeOuterHtml(el);
      };
      $.text = function (el) {
        if (!el) return extractText(root);
        if (el.__isCheerio) return el.text();
        return extractText(el);
      };
      $.root = function () { return wrapCheerio([root], root); };
      return $;
    }
  };
  global.cheerio = cheerioShim;

  // -------------------------------------------------------------------------
  // Synchronous `local` KV storage (per-call dirty tracking, concurrent-safe)
  // -------------------------------------------------------------------------
  global.__cupoLocal = global.__cupoLocal || {};
  global.__cupoLocalDirty = global.__cupoLocalDirty || {};
  let localTrackSeq = 1;
  const activeLocalTracks = Object.create(null);

  global.__cupoBeginLocalTrack = function () {
    const id = 'lt_' + (localTrackSeq++);
    activeLocalTracks[id] = {};
    return id;
  };
  global.__cupoEndLocalTrack = function (id) {
    const bucket = activeLocalTracks[id] || {};
    delete activeLocalTracks[id];
    return bucket;
  };

  function recordLocalMutation(k, v) {
    global.__cupoLocalDirty[k] = v;
    for (const id in activeLocalTracks) {
      activeLocalTracks[id][k] = v;
    }
  }

  function localKey(ns, key) {
    if (key === undefined) return String(ns == null ? '' : ns);
    return (ns ? String(ns) + ':' : '') + String(key == null ? '' : key);
  }

  global.local = {
    get: function (ns, key) {
      const k = localKey(ns, key);
      const v = global.__cupoLocal[k];
      return v == null ? '' : String(v);
    },
    set: function (ns, key, val) {
      const k = val === undefined ? localKey(ns) : localKey(ns, key);
      const v = val === undefined ? String(key == null ? '' : key) : String(val == null ? '' : val);
      global.__cupoLocal[k] = v;
      recordLocalMutation(k, v);
    },
    delete: function (ns, key) {
      const k = localKey(ns, key);
      delete global.__cupoLocal[k];
      recordLocalMutation(k, null);
    }
  };

  // -------------------------------------------------------------------------
  // Async `req(url, options)` bridge -> Dart Dio + DohResolver
  // (Normalizes `set-cookie` header to always be an Array across all platforms)
  // -------------------------------------------------------------------------
  function normalizeResponseHeaders(headers) {
    if (!headers || typeof headers !== 'object') return {};
    const out = {};
    for (const k of Object.keys(headers)) {
      const lk = String(k).toLowerCase();
      const v = headers[k];
      if (lk === 'set-cookie') {
        if (Array.isArray(v)) out['set-cookie'] = v.slice();
        else if (v != null && String(v).length > 0) out['set-cookie'] = [String(v)];
      } else {
        out[lk] = v;
      }
    }
    return out;
  }

  let nextReqSeq = 1;
  const pendingReqs = Object.create(null);

  global.__cupoResolveReq = function (reqId, responseJson) {
    const entry = pendingReqs[reqId];
    if (!entry) return;
    delete pendingReqs[reqId];
    try {
      const parsed = typeof responseJson === 'string' ? JSON.parse(responseJson) : responseJson;
      if (parsed && typeof parsed === 'object') {
        parsed.headers = normalizeResponseHeaders(parsed.headers);
        entry.resolve(parsed);
      } else {
        entry.resolve({ code: 0, content: '', headers: {} });
      }
    } catch (e) {
      entry.resolve({ code: 0, content: '', headers: {} });
    }
  };

  function req(url, options) {
    const opts = options && typeof options === 'object' ? options : {};
    const completeCb = typeof opts.complete === 'function' ? opts.complete : null;
    const cleanOpts = {};
    for (const k of Object.keys(opts)) {
      if (k !== 'complete') cleanOpts[k] = opts[k];
    }
    const promise = new Promise(function (resolve) {
      const reqId = 'r_' + (nextReqSeq++);
      pendingReqs[reqId] = { resolve: resolve };
      if (typeof global.__cupoNativeReq === 'function') {
        try {
          global.__cupoNativeReq(reqId, String(url == null ? '' : url), JSON.stringify(cleanOpts));
        } catch (err) {
          delete pendingReqs[reqId];
          resolve({ code: 0, content: '', headers: {}, error: String(err) });
        }
      } else {
        delete pendingReqs[reqId];
        resolve({ code: 0, content: '', headers: {} });
      }
    });
    if (completeCb) {
      promise.then(function (res) { completeCb(res); });
    }
    return promise;
  }

  global.req = req;
  global.http = req;
  global._http = req;

  // CatVodOpen proxy URL helpers (prevents ReferenceError in Bili/drpy spiders)
  if (typeof global.js2Proxy !== 'function') {
    global.js2Proxy = async function (dynamic, siteType, siteKey, url, obj) {
      const base = 'http://127.0.0.1/proxy?do=js&siteKey=' + encodeURIComponent(String(siteKey || '')) + '&url=';
      return base + String(url || '');
    };
  }
  if (typeof global.getProxyUrl !== 'function') {
    global.getProxyUrl = function () { return 'http://127.0.0.1/proxy'; };
  }

  // -------------------------------------------------------------------------
  // Bare npm package adapters (axios, qs, http/https, node-rsa, hls-parser, gbk)
  // -------------------------------------------------------------------------
  const qsShim = {
    parse: function (str) {
      const out = {};
      for (const p of parseQueryPairs(str)) {
        if (out[p[0]] === undefined) out[p[0]] = p[1];
        else if (Array.isArray(out[p[0]])) out[p[0]].push(p[1]);
        else out[p[0]] = [out[p[0]], p[1]];
      }
      return out;
    },
    stringify: function (obj) {
      if (!obj || typeof obj !== 'object') return '';
      const pairs = [];
      for (const k of Object.keys(obj)) {
        const v = obj[k];
        if (v === undefined) continue;
        if (Array.isArray(v)) {
          for (const item of v) pairs.push([k, item]);
        } else {
          pairs.push([k, v]);
        }
      }
      return formatQueryPairs(pairs);
    }
  };

  function createAxiosInstance(defaultCfg) {
    const defaults = Object.assign({ headers: {} }, defaultCfg || {});

    async function axiosRequest(urlOrCfg, maybeCfg) {
      let cfg;
      if (typeof urlOrCfg === 'string') {
        cfg = Object.assign({ url: urlOrCfg }, maybeCfg || {});
      } else {
        cfg = Object.assign({}, urlOrCfg || {});
      }
      const mergedHeaders = Object.assign(
        {},
        (defaults.headers && defaults.headers.common) || {},
        defaults.headers || {},
        cfg.headers || {}
      );
      delete mergedHeaders.common;

      let fullUrl = String(cfg.url || '');
      if (defaults.baseURL && fullUrl && !/^https?:\/\//i.test(fullUrl)) {
        fullUrl = joinUrl(defaults.baseURL, fullUrl);
      }
      if (cfg.params && typeof cfg.params === 'object') {
        const qsStr = qsShim.stringify(cfg.params);
        if (qsStr) fullUrl += (fullUrl.indexOf('?') >= 0 ? '&' : '?') + qsStr;
      }

      const method = String(cfg.method || 'GET').toUpperCase();
      let postType = cfg.postType || '';
      if (!postType) {
        for (const hk of Object.keys(mergedHeaders)) {
          if (hk.toLowerCase() === 'content-type') {
            const ct = String(mergedHeaders[hk] || '').toLowerCase();
            if (ct.indexOf('application/x-www-form-urlencoded') >= 0) postType = 'form';
            else if (ct.indexOf('application/json') >= 0) postType = 'json';
            else if (ct.indexOf('multipart/form-data') >= 0) postType = 'form-data';
          }
        }
      }

      const respType = String(cfg.responseType || '').toLowerCase();
      const bufferMode = respType === 'arraybuffer' ? 1 : (respType === 'base64' ? 2 : (cfg.buffer || 0));

      const res = await req(fullUrl, {
        method: method,
        headers: mergedHeaders,
        data: cfg.data !== undefined ? cfg.data : cfg.body,
        postType: postType,
        timeout: cfg.timeout || defaults.timeout || 15000,
        redirect: cfg.maxRedirects === 0 ? 0 : cfg.redirect,
        buffer: bufferMode
      });

      let parsedData = res.content;
      if (bufferMode === 0 && respType !== 'text' && typeof parsedData === 'string') {
        const ct = String((res.headers && res.headers['content-type']) || '').toLowerCase();
        const trimmed = parsedData.trim();
        if (ct.indexOf('json') >= 0 || trimmed.startsWith('{') || trimmed.startsWith('[')) {
          try { parsedData = JSON.parse(trimmed); } catch (_) {}
        }
      }

      return {
        data: parsedData,
        content: parsedData,
        status: res.code,
        statusText: res.code >= 200 && res.code < 300 ? 'OK' : '',
        headers: res.headers || {},
        config: cfg
      };
    }

    const inst = function (urlOrCfg, maybeCfg) {
      return axiosRequest(urlOrCfg, maybeCfg);
    };
    inst.request = axiosRequest;
    inst.get = function (url, cfg) { return axiosRequest(Object.assign({}, cfg || {}, { url: url, method: 'GET' })); };
    inst.delete = function (url, cfg) { return axiosRequest(Object.assign({}, cfg || {}, { url: url, method: 'DELETE' })); };
    inst.head = function (url, cfg) { return axiosRequest(Object.assign({}, cfg || {}, { url: url, method: 'HEAD' })); };
    inst.post = function (url, data, cfg) { return axiosRequest(Object.assign({}, cfg || {}, { url: url, method: 'POST', data: data })); };
    inst.put = function (url, data, cfg) { return axiosRequest(Object.assign({}, cfg || {}, { url: url, method: 'PUT', data: data })); };
    inst.patch = function (url, data, cfg) { return axiosRequest(Object.assign({}, cfg || {}, { url: url, method: 'PATCH', data: data })); };
    inst.create = function (nextCfg) { return createAxiosInstance(Object.assign({}, defaults, nextCfg || {})); };
    inst.defaults = defaults;
    inst.interceptors = {
      request: { use: function () { return 0; }, eject: function () {} },
      response: { use: function () { return 0; }, eject: function () {} }
    };
    inst.isAxiosError = function () { return false; };
    return inst;
  }

  const axiosShim = createAxiosInstance({});

  function NodeHttpAgent(opts) { this.options = opts || {}; }
  const nodeHttpShim = { Agent: NodeHttpAgent, globalAgent: new NodeHttpAgent({}) };

  function NodeRsaShim(key) {
    this._key = key || '';
  }
  NodeRsaShim.prototype.setPublicKey = function (k) { this._key = k; };
  NodeRsaShim.prototype.setPrivateKey = function (k) { this._key = k; };
  NodeRsaShim.prototype.importKey = function (k) { this._key = k; return this; };
  NodeRsaShim.prototype.encrypt = function (v) { return bytesToBase64(utf8ToBytes(v)); };
  NodeRsaShim.prototype.decrypt = function (v) { return bytesToUtf8(base64ToBytes(v)); };

  const hlsParserShim = {
    parse: function (text) {
      const lines = String(text || '').split(/\r?\n/);
      const isMaster = lines.some(function (l) { return l.startsWith('#EXT-X-STREAM-INF'); });
      if (isMaster) {
        const variants = [];
        for (let i = 0; i < lines.length; i++) {
          if (lines[i].startsWith('#EXT-X-STREAM-INF')) {
            const nextUri = (lines[i + 1] || '').trim();
            if (nextUri && !nextUri.startsWith('#')) {
              variants.push({ uri: nextUri, info: lines[i] });
            }
          }
        }
        return { isMasterPlaylist: true, variants: variants, segments: [] };
      }
      const segments = [];
      for (let i = 0; i < lines.length; i++) {
        const l = lines[i].trim();
        if (l && !l.startsWith('#')) segments.push({ uri: l });
      }
      return { isMasterPlaylist: false, variants: null, segments: segments };
    },
    stringify: function (pl) {
      if (!pl) return '';
      if (pl.variants && pl.variants.length) {
        return '#EXTM3U\n' + pl.variants.map(function (v) {
          return (v.info || '#EXT-X-STREAM-INF:BANDWIDTH=1000000') + '\n' + v.uri;
        }).join('\n');
      }
      return '#EXTM3U\n' + (pl.segments || []).map(function (s) { return s.uri; }).join('\n');
    }
  };

  const gbkShim = {
    gbkTool: function () {
      return {
        encode: function (str) { return encodeURIComponent(String(str == null ? '' : str)); },
        decode: function (str) { return safeDecodeUri(str); }
      };
    },
    encode: function (str) { return encodeURIComponent(String(str == null ? '' : str)); },
    decode: function (str) { return safeDecodeUri(str); }
  };

  // CatPawOpen Fastify spider -> standard __JS_SPIDER__ adapter
  global.__cupoWrapCatPawSpider = function (mod) {
    const routes = Object.create(null);
    let initialized = false;
    const metaKey = (mod && mod.meta && mod.meta.key) ? String(mod.meta.key) : 'catpaw';
    let serverConfig = {};
    const db = {
      getObjectDefault: async function (key, defVal) {
        const raw = global.local.get('catpaw_db', key);
        if (!raw) return defVal;
        try { return JSON.parse(raw); } catch (_) { return defVal; }
      },
      getData: async function (key) {
        const raw = global.local.get('catpaw_db', key);
        if (!raw) return undefined;
        try { return JSON.parse(raw); } catch (_) { return raw; }
      },
      push: async function (key, val) {
        global.local.set('catpaw_db', key, JSON.stringify(val));
      },
      delete: async function (key) {
        global.local.delete('catpaw_db', key);
      }
    };
    const server = {
      prefix: '/spider/' + metaKey,
      db: db,
      config: serverConfig
    };
    const fastify = {
      post: function (path, handler) { routes[String(path)] = handler; },
      get: function (path, handler) { routes[String(path)] = handler; },
      all: function (path, handler) { routes[String(path)] = handler; }
    };
    const outResp = {
      code: function () { return outResp; },
      header: function () { return outResp; },
      type: function () { return outResp; },
      send: function (v) { return v; }
    };

    async function ensureRoutes() {
      if (!initialized) {
        initialized = true;
        if (typeof mod.api === 'function') {
          await mod.api(fastify);
        }
      }
    }

    async function invokeRoute(path, body) {
      await ensureRoutes();
      const handler = routes[path];
      if (typeof handler !== 'function') return '{}';
      const res = await handler({ server: server, body: body || {}, params: {}, query: {} }, outResp);
      return typeof res === 'string' ? res : JSON.stringify(res == null ? {} : res);
    }

    return {
      init: async function (cfg) {
        if (cfg && typeof cfg === 'object') {
          const ext = cfg.ext !== undefined ? cfg.ext : cfg;
          if (ext && typeof ext === 'object') {
            server.config = ext;
          }
          if (cfg.skey) server.prefix = '/spider/' + String(cfg.skey);
        }
        return await invokeRoute('/init', {});
      },
      home: async function (filter) {
        return await invokeRoute('/home', { filter: Boolean(filter) });
      },
      homeVod: async function () {
        if (typeof routes['/homeVod'] === 'function') return await invokeRoute('/homeVod', {});
        return '{}';
      },
      category: async function (tid, pg, filter, extend) {
        return await invokeRoute('/category', {
          id: tid,
          page: pg || 1,
          filter: Boolean(filter),
          filters: extend && typeof extend === 'object' ? extend : {}
        });
      },
      detail: async function (id) {
        return await invokeRoute('/detail', { id: id });
      },
      play: async function (flag, id, flags) {
        return await invokeRoute('/play', { flag: flag, id: id, flags: flags || [] });
      },
      search: async function (wd, quick, pg) {
        return await invokeRoute('/search', { wd: wd, quick: Boolean(quick), page: pg || 1 });
      }
    };
  };

  // Built-in virtual modules for `import ... from 'assets://js/lib/...'` & bare npm packages
  const catModule = {
    load: cheerioShim.load,
    cheerio: cheerioShim,
    Crypto: CryptoJS,
    CryptoJS: CryptoJS,
    Uri: Uri,
    jinja2: jinja2,
    dayjs: dayjs,
    _: lodash
  };

  // Lightweight Buffer & URL/URLSearchParams shims for JSC / legacy WebView
  function decorateBuffer(bytes) {
    bytes.__isCupoBuffer = true;
    bytes.toString = function (encoding, start, end) {
      const slice = (start !== undefined || end !== undefined)
        ? bytes.subarray(start || 0, end === undefined ? bytes.length : end)
        : bytes;
      const enc = String(encoding || 'utf8').toLowerCase();
      if (enc === 'base64') return bytesToBase64(slice);
      if (enc === 'hex') return bytesToHex(slice);
      if (enc === 'latin1' || enc === 'binary' || enc === 'ascii') return bytesToLatin1(slice);
      return bytesToUtf8(slice);
    };
    return bytes;
  }

  function BufferShim(arg, encoding) {
    return BufferShim.from(arg, encoding);
  }
  BufferShim.from = function (input, encoding) {
    if (input instanceof Uint8Array) return decorateBuffer(new Uint8Array(input));
    if (Array.isArray(input)) return decorateBuffer(new Uint8Array(input));
    if (input && typeof input === 'object' && input.buffer instanceof ArrayBuffer) {
      return decorateBuffer(new Uint8Array(input.buffer, input.byteOffset || 0, input.byteLength));
    }
    const enc = String(encoding || 'utf8').toLowerCase();
    const s = String(input == null ? '' : input);
    if (enc === 'base64') return decorateBuffer(base64ToBytes(s));
    if (enc === 'hex') return decorateBuffer(hexToBytes(s));
    if (enc === 'latin1' || enc === 'binary' || enc === 'ascii') return decorateBuffer(latin1ToBytes(s));
    return decorateBuffer(utf8ToBytes(s));
  };
  BufferShim.alloc = function (size, fill) {
    const out = new Uint8Array(Math.max(0, Number(size) || 0));
    if (fill !== undefined) {
      if (typeof fill === 'number') out.fill(fill & 0xff);
      else if (typeof fill === 'string' && fill.length > 0) {
        const fb = utf8ToBytes(fill);
        for (let i = 0; i < out.length; i++) out[i] = fb[i % fb.length];
      }
    }
    return decorateBuffer(out);
  };
  BufferShim.allocUnsafe = function (size) { return BufferShim.alloc(size); };
  BufferShim.isBuffer = function (v) { return Boolean(v && (v.__isCupoBuffer || v instanceof Uint8Array)); };
  BufferShim.concat = function (list, totalLength) {
    const arrs = (list || []).map(function (b) { return b instanceof Uint8Array ? b : BufferShim.from(b); });
    const len = totalLength != null
      ? Math.max(0, Number(totalLength) || 0)
      : arrs.reduce(function (s, a) { return s + a.length; }, 0);
    const out = new Uint8Array(len);
    let offset = 0;
    for (const a of arrs) {
      if (offset >= len) break;
      const take = Math.min(a.length, len - offset);
      out.set(a.subarray(0, take), offset);
      offset += take;
    }
    return decorateBuffer(out);
  };
  BufferShim.byteLength = function (str, encoding) { return BufferShim.from(str, encoding).length; };

  function URLSearchParamsShim(init) {
    this._pairs = [];
    if (typeof init === 'string') {
      this._pairs = parseQueryPairs(init);
    } else if (Array.isArray(init)) {
      for (const p of init) {
        if (Array.isArray(p) && p.length >= 2) this._pairs.push([String(p[0]), String(p[1])]);
      }
    } else if (init && typeof init === 'object') {
      for (const k of Object.keys(init)) this._pairs.push([String(k), String(init[k])]);
    }
  }
  URLSearchParamsShim.prototype.get = function (k) {
    for (const p of this._pairs) if (p[0] === String(k)) return p[1];
    return null;
  };
  URLSearchParamsShim.prototype.getAll = function (k) {
    return this._pairs.filter(function (p) { return p[0] === String(k); }).map(function (p) { return p[1]; });
  };
  URLSearchParamsShim.prototype.has = function (k) { return this.get(k) !== null; };
  URLSearchParamsShim.prototype.append = function (k, v) { this._pairs.push([String(k), String(v)]); };
  URLSearchParamsShim.prototype.set = function (k, v) {
    const key = String(k), val = String(v);
    let setOnce = false;
    this._pairs = this._pairs.filter(function (p) {
      if (p[0] !== key) return true;
      if (!setOnce) { p[1] = val; setOnce = true; return true; }
      return false;
    });
    if (!setOnce) this._pairs.push([key, val]);
  };
  URLSearchParamsShim.prototype.delete = function (k) {
    this._pairs = this._pairs.filter(function (p) { return p[0] !== String(k); });
  };
  URLSearchParamsShim.prototype.forEach = function (fn) {
    for (const p of this._pairs) fn(p[1], p[0], this);
  };
  URLSearchParamsShim.prototype.toString = function () { return formatQueryPairs(this._pairs); };
  URLSearchParamsShim.prototype[Symbol.iterator] = function () {
    const list = this._pairs.slice();
    let idx = 0;
    return { next: function () { return idx < list.length ? { value: list[idx++], done: false } : { value: undefined, done: true }; } };
  };

  function URLShim(input, base) {
    const resolved = base ? joinUrl(String(base), String(input)) : String(input || '');
    const u = new Uri(resolved);
    this._uri = u;
    this.protocol = u.protocol() ? (u.protocol() + ':') : '';
    this.hostname = u.host();
    this.port = u.port();
    this.host = this.hostname + (this.port ? ':' + this.port : '');
    this.origin = this.protocol && this.host ? (this.protocol + '//' + this.host) : '';
    this.pathname = u.path() || '/';
    this.search = u.query();
    this.hash = u.anchor() ? ('#' + u.anchor()) : '';
    this.searchParams = new URLSearchParamsShim(this.search);
    this.href = u.toString();
  }
  URLShim.prototype.toString = function () {
    const q = this.searchParams.toString();
    return this.origin + this.pathname + (q ? '?' + q : '') + this.hash;
  };

  const CompatBuffer = typeof global.Buffer === 'function' ? global.Buffer : BufferShim;
  const CompatURL = typeof global.URL === 'function' ? global.URL : URLShim;
  const CompatURLSearchParams = typeof global.URLSearchParams === 'function' ? global.URLSearchParams : URLSearchParamsShim;
  if (typeof global.Buffer === 'undefined') global.Buffer = CompatBuffer;
  if (typeof global.URL === 'undefined') global.URL = CompatURL;
  if (typeof global.URLSearchParams === 'undefined') global.URLSearchParams = CompatURLSearchParams;

  global.__cupoBuiltins = {
    'cat': Object.assign({ default: catModule }, catModule),
    'crypto-js': Object.assign({ default: CryptoJS }, CryptoJS),
    'cheerio': Object.assign({ default: cheerioShim }, cheerioShim),
    'lodash': Object.assign({ default: lodash }, lodash),
    'dayjs': Object.assign({ default: dayjs }, { dayjs: dayjs, unix: dayjs.unix }),
    'uri': { default: Uri, Uri: Uri },
    'jinja2': Object.assign({ default: jinja2 }, jinja2),
    'axios': Object.assign({ default: axiosShim }, axiosShim),
    'qs': Object.assign({ default: qsShim }, qsShim),
    'http': Object.assign({ default: nodeHttpShim }, nodeHttpShim),
    'https': Object.assign({ default: nodeHttpShim }, nodeHttpShim),
    'node-rsa': { default: NodeRsaShim, NodeRSA: NodeRsaShim, JSEncrypt: NodeRsaShim },
    'hls-parser': Object.assign({ default: hlsParserShim }, hlsParserShim),
    'gbk': Object.assign({ default: gbkShim }, gbkShim),
    'url': {
      default: { URL: CompatURL, URLSearchParams: CompatURLSearchParams, parse: function (s) { return new Uri(s); } },
      URL: CompatURL,
      URLSearchParams: CompatURLSearchParams,
      parse: function (s) { return new Uri(s); }
    },
    'buffer': { default: { Buffer: CompatBuffer }, Buffer: CompatBuffer }
  };

  // Module registry for bundled relative ESM / CJS modules
  global.__cupoModules = global.__cupoModules || {};
  global.__cupoRequire = function (id) {
    if (global.__cupoModules[id]) return global.__cupoModules[id];
    if (global.__cupoBuiltins[id]) return global.__cupoBuiltins[id];
    return {};
  };

  // Pure-ES2018 CJS & CatVodNode hook fallbacks for mobile JSC / Android WebView
  if (typeof global.require !== 'function') {
    global.require = global.__cupoRequire;
  }
  if (typeof global.catDartServerPort !== 'function') {
    global.catDartServerPort = function () { return 0; };
  }
  if (typeof global.messageToDart !== 'function') {
    global.messageToDart = async function () { return null; };
  }

  // Async evaluation envelope used by iOS JSC / macOS JSC / Android WebView
  global.__cupoRunAsync = function (callId, asyncFn) {
    const trackId = global.__cupoBeginLocalTrack();
    Promise.resolve()
      .then(asyncFn)
      .then(function (val) {
        const dirty = global.__cupoEndLocalTrack(trackId);
        const payload = JSON.stringify({
          ok: true,
          value: val === undefined ? null : val,
          localDirty: dirty
        });
        if (typeof global.__cupoFinish === 'function') {
          global.__cupoFinish(callId, payload);
        }
      })
      .catch(function (err) {
        const dirty = global.__cupoEndLocalTrack(trackId);
        const msg = err && err.stack ? String(err.stack) : String(err);
        const payload = JSON.stringify({
          ok: false,
          error: msg,
          localDirty: dirty
        });
        if (typeof global.__cupoFinish === 'function') {
          global.__cupoFinish(callId, payload);
        }
      });
  };
})(typeof globalThis !== 'undefined' ? globalThis : (typeof window !== 'undefined' ? window : (typeof self !== 'undefined' ? self : this)));
''';
