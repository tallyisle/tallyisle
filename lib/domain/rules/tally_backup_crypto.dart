import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../core/failure.dart';
import 'tally_backup.dart';

/// Local-only `ti_preference` key storing [BackupEncryptionConfig] JSON
/// (`docs/modules/backup-webdav.md` R7, `docs/reference/data-contract.md` §3).
const String prefKeyBackupEncryptionConfig = 'backup_encryption_config';

/// 8-byte ASCII magic header identifying an encrypted `.tally` envelope.
const String tallyEncryptedMagic = 'TALLYENC';

/// Current binary envelope version (`uint8 = 0x01`).
const int currentEncryptedEnvelopeVersion = 1;

/// Cipher suite identifier persisted in `header_json.cipher`.
const String tallyBackupCipherId = 'chacha20-poly1305';

/// Key derivation identifier persisted in `header_json.kdf`.
const String tallyBackupKdfId = 'pbkdf2-hmac-sha256';

/// Default PBKDF2-HMAC-SHA256 iteration count for new encrypted backups.
const int defaultBackupKdfIterations = 100000;

/// Minimum accepted PBKDF2 iteration count when opening an encrypted backup.
const int minBackupKdfIterations = 10000;

/// Maximum accepted PBKDF2 iteration count when opening an external file
/// (defends against CPU denial-of-service via crafted headers).
const int maxBackupKdfIterations = 2000000;

/// Random salt length in bytes (`128` bits).
const int backupSaltByteLength = 16;

/// Random ChaCha20-Poly1305 IETF nonce length in bytes (`96` bits).
const int backupNonceByteLength = 12;

/// Fast passphrase verification digest length in bytes (`128` bits).
const int backupKeyCheckByteLength = 16;

/// Poly1305 authentication tag length in bytes (`128` bits).
const int backupPoly1305TagByteLength = 16;

/// Minimum valid inner `.tally` ZIP archive byte length (22-byte ZIP EOCD).
const int minInnerTallyZipBytes = 22;

/// Fixed binary prefix length (`8B magic + 1B ver + 1B flags + 2B res + 4B len`).
const int encryptedEnvelopePrefixBytes = 16;

/// Maximum allowed UTF-8 `header_json` length in bytes (`16 KiB`).
const int maxEncryptedEnvelopeHeaderBytes = 16384;

/// Minimum user passphrase length in Unicode code points (runes).
const int minBackupPassphraseRunes = 6;

/// Maximum user passphrase length in UTF-8 encoded bytes.
const int maxBackupPassphraseUtf8Bytes = 1024;

const List<int> _magicBytes = <int>[
  0x54, // T
  0x41, // A
  0x4C, // L
  0x4C, // L
  0x59, // Y
  0x45, // E
  0x4E, // N
  0x43, // C
];

final List<int> _domainAeadInfo = <int>[
  ...utf8.encode('tallyisle-backup-enc-v1'),
  0x01,
];

final List<int> _domainKeyCheckPrefix = utf8.encode('tallyisle-backup-chk-v1');

final RegExp _hexPattern = RegExp(r'^[0-9a-fA-F]+$');
final RegExp _forbiddenControlChars = RegExp(r'[\x00\r\n]');

const Failure _wrongPassphraseFailure = Failure(
  FailureCode.authRequired,
  '口令不正确，请检查后重试',
);

const Failure _corruptEncryptedBackupFailure = Failure(
  FailureCode.corruptData,
  '备份文件已损坏或被修改，无法恢复',
);

/// Read-only, passphrase-free view of the local backup encryption policy
/// exposed to UI providers so plaintext passphrases never reside in widget state.
final class BackupEncryptionStatus {
  const BackupEncryptionStatus({this.enabled = false, this.updatedAtMs = 0});

  static const BackupEncryptionStatus disabled = BackupEncryptionStatus();

  final bool enabled;
  final int updatedAtMs;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BackupEncryptionStatus &&
          enabled == other.enabled &&
          updatedAtMs == other.updatedAtMs;

  @override
  int get hashCode => Object.hash(enabled, updatedAtMs);
}

/// Maximum bounded entries retained in [BackupEncryptionConfig.knownEncryptedFiles]
/// for O(1) `已加密` badge attribution on SAF/Bookmark/HarmonyOS & remote listings.
const int maxKnownEncryptedBackupEntries = 400;

/// Local-only backup encryption policy stored in `ti_preference`
/// (`backup_encryption_config`).
///
/// When [enabled] is `false`, [toJson] completely omits the `passphrase` field.
final class BackupEncryptionConfig {
  const BackupEncryptionConfig({
    this.enabled = false,
    this.passphrase = '',
    this.updatedAtMs = 0,
    this.knownEncryptedFiles = const <String>[],
  });

  static const BackupEncryptionConfig disabled = BackupEncryptionConfig();

  final bool enabled;
  final String passphrase;
  final int updatedAtMs;
  final List<String> knownEncryptedFiles;

  bool get isActive => enabled && passphrase.isNotEmpty;

  BackupEncryptionStatus get status => BackupEncryptionStatus(
    enabled: isActive,
    updatedAtMs: isActive ? updatedAtMs : 0,
  );

  BackupEncryptionConfig withRecordedEncryptedFile(String scopedKey) {
    final clean = scopedKey.trim();
    if (clean.isEmpty) return this;
    final next = <String>[
      for (final item in knownEncryptedFiles)
        if (item != clean) item,
      clean,
    ];
    final trimmed = next.length > maxKnownEncryptedBackupEntries
        ? next.sublist(next.length - maxKnownEncryptedBackupEntries)
        : next;
    return BackupEncryptionConfig(
      enabled: enabled,
      passphrase: passphrase,
      updatedAtMs: updatedAtMs,
      knownEncryptedFiles: List<String>.unmodifiable(trimmed),
    );
  }

  BackupEncryptionConfig withoutRecordedEncryptedFiles(
    Iterable<String> scopedKeys,
  ) {
    final removeSet = <String>{
      for (final k in scopedKeys)
        if (k.trim().isNotEmpty) k.trim(),
    };
    if (removeSet.isEmpty || knownEncryptedFiles.isEmpty) return this;
    final next = <String>[
      for (final item in knownEncryptedFiles)
        if (!removeSet.contains(item)) item,
    ];
    if (next.length == knownEncryptedFiles.length) return this;
    return BackupEncryptionConfig(
      enabled: enabled,
      passphrase: passphrase,
      updatedAtMs: updatedAtMs,
      knownEncryptedFiles: List<String>.unmodifiable(next),
    );
  }

  Map<String, Object> toJson() {
    if (!isActive) {
      return <String, Object>{
        'enabled': false,
        'updatedAtMs': updatedAtMs,
        if (knownEncryptedFiles.isNotEmpty)
          'knownEncryptedFiles': knownEncryptedFiles,
      };
    }
    return <String, Object>{
      'enabled': true,
      'passphrase': passphrase,
      'updatedAtMs': updatedAtMs,
      if (knownEncryptedFiles.isNotEmpty)
        'knownEncryptedFiles': knownEncryptedFiles,
    };
  }

  String encode() => jsonEncode(toJson());

  static List<String> _parseKnownEncryptedFiles(Object? rawList) {
    if (rawList is! List) return const <String>[];
    final seen = <String>{};
    final deduped = <String>[];
    for (final entry in rawList) {
      if (entry is String) {
        final clean = entry.trim();
        if (clean.isNotEmpty && clean.length <= 512 && seen.add(clean)) {
          deduped.add(clean);
        }
      }
    }
    if (deduped.isEmpty) return const <String>[];
    final bounded = deduped.length > maxKnownEncryptedBackupEntries
        ? deduped.sublist(deduped.length - maxKnownEncryptedBackupEntries)
        : deduped;
    return List<String>.unmodifiable(bounded);
  }

  static BackupEncryptionConfig parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) return disabled;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return disabled;
    }
    if (decoded is! Map<String, Object?>) return disabled;
    final enabled = decoded['enabled'];
    final updatedAtRaw = decoded['updatedAtMs'];
    final updatedAtMs = (updatedAtRaw is int && updatedAtRaw >= 0)
        ? updatedAtRaw
        : 0;
    final knownEncrypted = _parseKnownEncryptedFiles(
      decoded['knownEncryptedFiles'],
    );
    if (enabled != true) {
      return BackupEncryptionConfig(
        enabled: false,
        updatedAtMs: updatedAtMs,
        knownEncryptedFiles: knownEncrypted,
      );
    }
    final passphrase = decoded['passphrase'];
    if (passphrase is! String) {
      return BackupEncryptionConfig(
        enabled: false,
        knownEncryptedFiles: knownEncrypted,
      );
    }
    try {
      validateBackupPassphrase(passphrase);
    } on Failure {
      return BackupEncryptionConfig(
        enabled: false,
        knownEncryptedFiles: knownEncrypted,
      );
    }
    return BackupEncryptionConfig(
      enabled: true,
      passphrase: passphrase,
      updatedAtMs: updatedAtMs,
      knownEncryptedFiles: knownEncrypted,
    );
  }
}

/// Validates a user-configured backup [passphrase].
///
/// Enforces `>= 6` Unicode runes, `<= 1024` UTF-8 bytes, non-blank content,
/// no accidental leading/trailing spaces, and no embedded newlines/NUL/lone
/// surrogates (`docs/modules/backup-webdav.md` R7).
void validateBackupPassphrase(String passphrase) {
  if (passphrase.isEmpty) {
    throw const Failure(FailureCode.validation, '口令长度需不少于 6 位');
  }
  if (_forbiddenControlChars.hasMatch(passphrase)) {
    throw const Failure(FailureCode.validation, '口令不能包含换行或控制字符');
  }
  if (passphrase.trim().isEmpty) {
    throw const Failure(FailureCode.validation, '口令不能全为空白字符');
  }
  if (passphrase != passphrase.trim()) {
    throw const Failure(FailureCode.validation, '口令首尾请勿包含空格');
  }
  var runeCount = 0;
  for (final rune in passphrase.runes) {
    if (rune >= 0xD800 && rune <= 0xDFFF) {
      throw const Failure(FailureCode.validation, '口令包含无效的字符编码');
    }
    runeCount++;
  }
  if (runeCount < minBackupPassphraseRunes) {
    throw const Failure(FailureCode.validation, '口令长度需不少于 6 位');
  }
  final utf8Bytes = utf8.encode(passphrase);
  if (utf8Bytes.length > maxBackupPassphraseUtf8Bytes) {
    throw const Failure(FailureCode.validation, '口令长度超出上限');
  }
}

/// Constant-time byte slice comparison without early-exit timing leaks.
bool constantTimeBytesEqual(List<int> a, List<int> b) {
  var diff = a.length ^ b.length;
  final maxLen = a.length > b.length ? a.length : b.length;
  for (var i = 0; i < maxLen; i++) {
    final byteA = i < a.length ? (a[i] & 0xff) : 0;
    final byteB = i < b.length ? (b[i] & 0xff) : 0;
    diff |= byteA ^ byteB;
  }
  return diff == 0;
}

String _encodeLowerHex(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write((b & 0xff).toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

Uint8List _decodeFixedHex(
  Object? raw, {
  required int expectedBytes,
  required Failure onInvalid,
}) {
  if (raw is! String ||
      raw.length != expectedBytes * 2 ||
      !_hexPattern.hasMatch(raw)) {
    throw onInvalid;
  }
  final out = Uint8List(expectedBytes);
  for (var i = 0; i < expectedBytes; i++) {
    out[i] = int.parse(raw.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

Uint8List _secureRandomBytes(int length, [Random? random]) {
  final rng = random ?? Random.secure();
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

// ---------------------------------------------------------------------------
// Zero-allocation SHA-256 block compression & PBKDF2-HMAC-SHA256 (RFC 2898)
// ---------------------------------------------------------------------------

const List<int> _sha256Iv = <int>[
  0x6a09e667,
  0xbb67ae85,
  0x3c6ef372,
  0xa54ff53a,
  0x510e527f,
  0x9b05688c,
  0x1f83d9ab,
  0x5be0cd19,
];

const List<int> _sha256K = <int>[
  0x428a2f98,
  0x71374491,
  0xb5c0fbcf,
  0xe9b5dba5,
  0x3956c25b,
  0x59f111f1,
  0x923f82a4,
  0xab1c5ed5,
  0xd807aa98,
  0x12835b01,
  0x243185be,
  0x550c7dc3,
  0x72be5d74,
  0x80deb1fe,
  0x9bdc06a7,
  0xc19bf174,
  0xe49b69c1,
  0xefbe4786,
  0x0fc19dc6,
  0x240ca1cc,
  0x2de92c6f,
  0x4a7484aa,
  0x5cb0a9dc,
  0x76f988da,
  0x983e5152,
  0xa831c66d,
  0xb00327c8,
  0xbf597fc7,
  0xc6e00bf3,
  0xd5a79147,
  0x06ca6351,
  0x14292967,
  0x27b70a85,
  0x2e1b2138,
  0x4d2c6dfc,
  0x53380d13,
  0x650a7354,
  0x766a0abb,
  0x81c2c92e,
  0x92722c85,
  0xa2bfe8a1,
  0xa81a664b,
  0xc24b8b70,
  0xc76c51a3,
  0xd192e819,
  0xd6990624,
  0xf40e3585,
  0x106aa070,
  0x19a4c116,
  0x1e376c08,
  0x2748774c,
  0x34b0bcb5,
  0x391c0cb3,
  0x4ed8aa4a,
  0x5b9cca4f,
  0x682e6ff3,
  0x748f82ee,
  0x78a5636f,
  0x84c87814,
  0x8cc70208,
  0x90befffa,
  0xa4506ceb,
  0xbef9a3f7,
  0xc67178f2,
];

@pragma('vm:prefer-inline')
int _rotr32(int x, int n) =>
    ((x & 0xFFFFFFFF) >>> n) | ((x << (32 - n)) & 0xFFFFFFFF);

void _sha256CompressBlock(
  Uint32List state,
  Uint8List block,
  int offset,
  Uint32List w,
) {
  for (var i = 0; i < 16; i++) {
    final j = offset + i * 4;
    w[i] =
        ((block[j] << 24) |
            (block[j + 1] << 16) |
            (block[j + 2] << 8) |
            block[j + 3]) &
        0xFFFFFFFF;
  }
  for (var i = 16; i < 64; i++) {
    final w15 = w[i - 15];
    final w2 = w[i - 2];
    final s0 = _rotr32(w15, 7) ^ _rotr32(w15, 18) ^ (w15 >>> 3);
    final s1 = _rotr32(w2, 17) ^ _rotr32(w2, 19) ^ (w2 >>> 10);
    w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
  }

  var a = state[0];
  var b = state[1];
  var c = state[2];
  var d = state[3];
  var e = state[4];
  var f = state[5];
  var g = state[6];
  var h = state[7];

  for (var i = 0; i < 64; i++) {
    final s1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
    final ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
    final temp1 = (h + s1 + ch + _sha256K[i] + w[i]) & 0xFFFFFFFF;
    final s0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
    final maj = (a & b) ^ (a & c) ^ (b & c);
    final temp2 = (s0 + maj) & 0xFFFFFFFF;

    h = g;
    g = f;
    f = e;
    e = (d + temp1) & 0xFFFFFFFF;
    d = c;
    c = b;
    b = a;
    a = (temp1 + temp2) & 0xFFFFFFFF;
  }

  state[0] = (state[0] + a) & 0xFFFFFFFF;
  state[1] = (state[1] + b) & 0xFFFFFFFF;
  state[2] = (state[2] + c) & 0xFFFFFFFF;
  state[3] = (state[3] + d) & 0xFFFFFFFF;
  state[4] = (state[4] + e) & 0xFFFFFFFF;
  state[5] = (state[5] + f) & 0xFFFFFFFF;
  state[6] = (state[6] + g) & 0xFFFFFFFF;
  state[7] = (state[7] + h) & 0xFFFFFFFF;
}

void _writeStateBe32(Uint32List state, Uint8List out32) {
  for (var i = 0; i < 8; i++) {
    final v = state[i];
    final j = i * 4;
    out32[j] = (v >>> 24) & 0xff;
    out32[j + 1] = (v >>> 16) & 0xff;
    out32[j + 2] = (v >>> 8) & 0xff;
    out32[j + 3] = v & 0xff;
  }
}

void _hmacFromPrecomputedPads({
  required Uint32List ipadState,
  required Uint32List opadState,
  required Uint8List message,
  required Uint32List workState,
  required Uint32List w64,
  required Uint8List padBlock64,
  required Uint8List out32,
}) {
  workState.setRange(0, 8, ipadState);
  final len = message.length;
  var pos = 0;
  while (pos + 64 <= len) {
    _sha256CompressBlock(workState, message, pos, w64);
    pos += 64;
  }
  final rem = len - pos;
  padBlock64.fillRange(0, 64, 0);
  if (rem > 0) {
    padBlock64.setRange(0, rem, message, pos);
  }
  padBlock64[rem] = 0x80;
  if (rem >= 56) {
    _sha256CompressBlock(workState, padBlock64, 0, w64);
    padBlock64.fillRange(0, 64, 0);
  }
  final totalBits = (64 + len) * 8;
  final hi = (totalBits ~/ 0x100000000) & 0xFFFFFFFF;
  final lo = totalBits & 0xFFFFFFFF;
  padBlock64[56] = (hi >>> 24) & 0xff;
  padBlock64[57] = (hi >>> 16) & 0xff;
  padBlock64[58] = (hi >>> 8) & 0xff;
  padBlock64[59] = hi & 0xff;
  padBlock64[60] = (lo >>> 24) & 0xff;
  padBlock64[61] = (lo >>> 16) & 0xff;
  padBlock64[62] = (lo >>> 8) & 0xff;
  padBlock64[63] = lo & 0xff;
  _sha256CompressBlock(workState, padBlock64, 0, w64);

  padBlock64.fillRange(0, 64, 0);
  _writeStateBe32(workState, padBlock64);
  padBlock64[32] = 0x80;
  // (64 + 32) * 8 = 768 = 0x0300
  padBlock64[62] = 0x03;
  padBlock64[63] = 0x00;

  workState.setRange(0, 8, opadState);
  _sha256CompressBlock(workState, padBlock64, 0, w64);
  _writeStateBe32(workState, out32);
}

Uint8List _hmacSha256(List<int> keyBytes, List<int> messageBytes) =>
    Uint8List.fromList(Hmac(sha256, keyBytes).convert(messageBytes).bytes);

/// Derives a [dkLen]-byte key using RFC 2898 §5.2 `PBKDF2-HMAC-SHA256` with
/// precomputed `ipad`/`opad` SHA-256 states and zero per-round heap allocations.
Uint8List pbkdf2HmacSha256({
  required List<int> passwordBytes,
  required List<int> saltBytes,
  required int iterations,
  int dkLen = 32,
}) {
  if (iterations < 1) {
    throw const Failure(FailureCode.validation, '密钥派生迭代次数无效');
  }
  if (dkLen < 1 || dkLen > 1024) {
    throw const Failure(FailureCode.validation, '派生密钥长度超出允许范围');
  }

  final keyBlock = Uint8List(64);
  final padBlock = Uint8List(64);
  final ipadState = Uint32List(8);
  final opadState = Uint32List(8);
  final workState = Uint32List(8);
  final w64 = Uint32List(64);
  final uBytes = Uint8List(32);
  final tBlock = Uint8List(32);
  final firstMessage = Uint8List(saltBytes.length + 4);

  try {
    if (passwordBytes.length > 64) {
      final hashedKey = sha256.convert(passwordBytes).bytes;
      keyBlock.setRange(0, 32, hashedKey);
    } else if (passwordBytes.isNotEmpty) {
      keyBlock.setRange(0, passwordBytes.length, passwordBytes);
    }

    for (var i = 0; i < 64; i++) {
      padBlock[i] = keyBlock[i] ^ 0x36;
    }
    ipadState.setRange(0, 8, _sha256Iv);
    _sha256CompressBlock(ipadState, padBlock, 0, w64);

    for (var i = 0; i < 64; i++) {
      padBlock[i] = keyBlock[i] ^ 0x5c;
    }
    opadState.setRange(0, 8, _sha256Iv);
    _sha256CompressBlock(opadState, padBlock, 0, w64);

    if (saltBytes.isNotEmpty) {
      firstMessage.setRange(0, saltBytes.length, saltBytes);
    }

    final numBlocks = (dkLen + 31) ~/ 32;
    final derived = Uint8List(dkLen);
    final saltLen = saltBytes.length;

    for (var blockIndex = 1; blockIndex <= numBlocks; blockIndex++) {
      firstMessage[saltLen] = (blockIndex >>> 24) & 0xff;
      firstMessage[saltLen + 1] = (blockIndex >>> 16) & 0xff;
      firstMessage[saltLen + 2] = (blockIndex >>> 8) & 0xff;
      firstMessage[saltLen + 3] = blockIndex & 0xff;

      // Round 1: U_1 = PRF(P, S || INT_32_BE(blockIndex))
      _hmacFromPrecomputedPads(
        ipadState: ipadState,
        opadState: opadState,
        message: firstMessage,
        workState: workState,
        w64: w64,
        padBlock64: padBlock,
        out32: uBytes,
      );
      tBlock.setRange(0, 32, uBytes);

      // Rounds 2..c: U_r = PRF(P, U_{r-1}) with fixed 32-byte input
      for (var round = 1; round < iterations; round++) {
        // Inner SHA-256(ipad || U_{r-1})
        padBlock.setRange(0, 32, uBytes);
        padBlock[32] = 0x80;
        padBlock.fillRange(33, 62, 0);
        padBlock[62] = 0x03;
        padBlock[63] = 0x00;

        workState.setRange(0, 8, ipadState);
        _sha256CompressBlock(workState, padBlock, 0, w64);
        _writeStateBe32(workState, padBlock);

        // Outer SHA-256(opad || innerDigest)
        workState.setRange(0, 8, opadState);
        _sha256CompressBlock(workState, padBlock, 0, w64);

        for (var i = 0; i < 8; i++) {
          final v = workState[i];
          final j = i * 4;
          final b0 = (v >>> 24) & 0xff;
          final b1 = (v >>> 16) & 0xff;
          final b2 = (v >>> 8) & 0xff;
          final b3 = v & 0xff;
          uBytes[j] = b0;
          uBytes[j + 1] = b1;
          uBytes[j + 2] = b2;
          uBytes[j + 3] = b3;
          tBlock[j] ^= b0;
          tBlock[j + 1] ^= b1;
          tBlock[j + 2] ^= b2;
          tBlock[j + 3] ^= b3;
        }
      }

      final destStart = (blockIndex - 1) * 32;
      final copyLen = min(32, dkLen - destStart);
      derived.setRange(destStart, destStart + copyLen, tBlock);
    }

    return derived;
  } finally {
    keyBlock.fillRange(0, keyBlock.length, 0);
    padBlock.fillRange(0, padBlock.length, 0);
    ipadState.fillRange(0, ipadState.length, 0);
    opadState.fillRange(0, opadState.length, 0);
    workState.fillRange(0, workState.length, 0);
    w64.fillRange(0, w64.length, 0);
    uBytes.fillRange(0, uBytes.length, 0);
    tBlock.fillRange(0, tBlock.length, 0);
    firstMessage.fillRange(0, firstMessage.length, 0);
  }
}

// ---------------------------------------------------------------------------
// ChaCha20 (RFC 8439 §2.1 - §2.4)
// ---------------------------------------------------------------------------

@pragma('vm:prefer-inline')
int _rotl32(int x, int n) =>
    ((x << n) & 0xFFFFFFFF) | ((x & 0xFFFFFFFF) >>> (32 - n));

@pragma('vm:prefer-inline')
int _readLe32(Uint8List bytes, int offset) =>
    (bytes[offset] |
        (bytes[offset + 1] << 8) |
        (bytes[offset + 2] << 16) |
        (bytes[offset + 3] << 24)) &
    0xFFFFFFFF;

void _quarterRound(Uint32List s, int a, int b, int c, int d) {
  var sa = s[a];
  var sb = s[b];
  var sc = s[c];
  var sd = s[d];

  sa = (sa + sb) & 0xFFFFFFFF;
  sd = _rotl32(sd ^ sa, 16);
  sc = (sc + sd) & 0xFFFFFFFF;
  sb = _rotl32(sb ^ sc, 12);
  sa = (sa + sb) & 0xFFFFFFFF;
  sd = _rotl32(sd ^ sa, 8);
  sc = (sc + sd) & 0xFFFFFFFF;
  sb = _rotl32(sb ^ sc, 7);

  s[a] = sa;
  s[b] = sb;
  s[c] = sc;
  s[d] = sd;
}

void _chacha20CoreInto({
  required Uint32List baseState,
  required int counter,
  required Uint32List workState,
  required Uint8List outBlock64,
}) {
  workState.setRange(0, 16, baseState);
  workState[12] = counter & 0xFFFFFFFF;

  for (var i = 0; i < 10; i++) {
    // Column rounds
    _quarterRound(workState, 0, 4, 8, 12);
    _quarterRound(workState, 1, 5, 9, 13);
    _quarterRound(workState, 2, 6, 10, 14);
    _quarterRound(workState, 3, 7, 11, 15);
    // Diagonal rounds
    _quarterRound(workState, 0, 5, 10, 15);
    _quarterRound(workState, 1, 6, 11, 12);
    _quarterRound(workState, 2, 7, 8, 13);
    _quarterRound(workState, 3, 4, 9, 14);
  }

  for (var i = 0; i < 16; i++) {
    final initWord = i == 12 ? (counter & 0xFFFFFFFF) : baseState[i];
    final word = (workState[i] + initWord) & 0xFFFFFFFF;
    final j = i * 4;
    outBlock64[j] = word & 0xff;
    outBlock64[j + 1] = (word >>> 8) & 0xff;
    outBlock64[j + 2] = (word >>> 16) & 0xff;
    outBlock64[j + 3] = (word >>> 24) & 0xff;
  }
}

void _initChaChaBaseState(
  Uint32List baseState,
  Uint8List key32,
  Uint8List nonce12,
) {
  if (key32.length != 32) {
    throw const Failure(FailureCode.validation, '对称密钥长度须为 32 字节');
  }
  if (nonce12.length != 12) {
    throw const Failure(FailureCode.validation, '随机数长度须为 12 字节');
  }
  // "expand 32-byte k"
  baseState[0] = 0x61707865;
  baseState[1] = 0x3320646e;
  baseState[2] = 0x79622d32;
  baseState[3] = 0x6b206574;
  for (var i = 0; i < 8; i++) {
    baseState[4 + i] = _readLe32(key32, i * 4);
  }
  baseState[12] = 0;
  baseState[13] = _readLe32(nonce12, 0);
  baseState[14] = _readLe32(nonce12, 4);
  baseState[15] = _readLe32(nonce12, 8);
}

/// Computes a single 64-byte RFC 8439 §2.3 ChaCha20 keystream block.
Uint8List chacha20Block({
  required Uint8List key32,
  required int counter,
  required Uint8List nonce12,
}) {
  if (counter < 0 || counter > 0xFFFFFFFF) {
    throw const Failure(FailureCode.validation, '分组计数器超出 32 位无符号范围');
  }
  final baseState = Uint32List(16);
  final workState = Uint32List(16);
  final out = Uint8List(64);
  try {
    _initChaChaBaseState(baseState, key32, nonce12);
    _chacha20CoreInto(
      baseState: baseState,
      counter: counter,
      workState: workState,
      outBlock64: out,
    );
    return out;
  } finally {
    baseState.fillRange(0, 16, 0);
    workState.fillRange(0, 16, 0);
  }
}

/// Encrypts or decrypts [input] using RFC 8439 §2.4 ChaCha20 stream cipher.
Uint8List chacha20Xor({
  required Uint8List key32,
  required int initialCounter,
  required Uint8List nonce12,
  required Uint8List input,
}) {
  if (initialCounter < 0 || initialCounter > 0xFFFFFFFF) {
    throw const Failure(FailureCode.validation, '初始分组计数器超出 32 位无符号范围');
  }
  final numBlocks = (input.length + 63) ~/ 64;
  if (numBlocks > 0 && initialCounter + numBlocks - 1 > 0xFFFFFFFF) {
    throw const Failure(FailureCode.validation, '数据长度超出单密钥流计数器上限');
  }

  final baseState = Uint32List(16);
  final workState = Uint32List(16);
  final keystream = Uint8List(64);
  try {
    _initChaChaBaseState(baseState, key32, nonce12);
    final out = Uint8List(input.length);
    var offset = 0;
    var blockIndex = 0;
    while (offset < input.length) {
      _chacha20CoreInto(
        baseState: baseState,
        counter: initialCounter + blockIndex,
        workState: workState,
        outBlock64: keystream,
      );
      final chunkLen = min(64, input.length - offset);
      for (var i = 0; i < chunkLen; i++) {
        out[offset + i] = input[offset + i] ^ keystream[i];
      }
      offset += chunkLen;
      blockIndex++;
    }
    return out;
  } finally {
    baseState.fillRange(0, 16, 0);
    workState.fillRange(0, 16, 0);
    keystream.fillRange(0, 64, 0);
  }
}

// ---------------------------------------------------------------------------
// Poly1305 (RFC 8439 §2.5) — 10 × 13-bit limb streaming authenticator
// ---------------------------------------------------------------------------

final class _Poly1305State {
  _Poly1305State(Uint8List oneTimeKey32) {
    if (oneTimeKey32.length != 32) {
      throw const Failure(FailureCode.validation, '一次性认证密钥长度须为 32 字节');
    }
    final t0 = oneTimeKey32[0] | (oneTimeKey32[1] << 8);
    final t1 = oneTimeKey32[2] | ((oneTimeKey32[3] & 15) << 8);
    final t2 = (oneTimeKey32[4] & 252) | (oneTimeKey32[5] << 8);
    final t3 = oneTimeKey32[6] | ((oneTimeKey32[7] & 15) << 8);
    final t4 = (oneTimeKey32[8] & 252) | (oneTimeKey32[9] << 8);
    final t5 = oneTimeKey32[10] | ((oneTimeKey32[11] & 15) << 8);
    final t6 = (oneTimeKey32[12] & 252) | (oneTimeKey32[13] << 8);
    final t7 = oneTimeKey32[14] | ((oneTimeKey32[15] & 15) << 8);

    _r0 = t0 & 0x1fff;
    _r1 = ((t0 >>> 13) | (t1 << 3)) & 0x1fff;
    _r2 = ((t1 >>> 10) | (t2 << 6)) & 0x1fff;
    _r3 = ((t2 >>> 7) | (t3 << 9)) & 0x1fff;
    _r4 = ((t3 >>> 4) | (t4 << 12)) & 0x1fff;
    _r5 = (t4 >>> 1) & 0x1fff;
    _r6 = ((t4 >>> 14) | (t5 << 2)) & 0x1fff;
    _r7 = ((t5 >>> 11) | (t6 << 5)) & 0x1fff;
    _r8 = ((t6 >>> 8) | (t7 << 8)) & 0x1fff;
    _r9 = (t7 >>> 5) & 0x1fff;

    for (var i = 0; i < 8; i++) {
      _pad[i] = oneTimeKey32[16 + i * 2] | (oneTimeKey32[16 + i * 2 + 1] << 8);
    }
  }

  late int _r0;
  late int _r1;
  late int _r2;
  late int _r3;
  late int _r4;
  late int _r5;
  late int _r6;
  late int _r7;
  late int _r8;
  late int _r9;

  int _h0 = 0;
  int _h1 = 0;
  int _h2 = 0;
  int _h3 = 0;
  int _h4 = 0;
  int _h5 = 0;
  int _h6 = 0;
  int _h7 = 0;
  int _h8 = 0;
  int _h9 = 0;

  final Uint16List _pad = Uint16List(8);
  final Uint8List _buffer = Uint8List(16);
  final Uint8List _block17 = Uint8List(17);
  int _buffered = 0;

  void add(Uint8List chunk, [int start = 0, int? end]) {
    final limit = end ?? chunk.length;
    var pos = start;
    if (_buffered > 0) {
      final needed = 16 - _buffered;
      final take = min(needed, limit - pos);
      if (take > 0) {
        _buffer.setRange(_buffered, _buffered + take, chunk, pos);
        _buffered += take;
        pos += take;
      }
      if (_buffered == 16) {
        _processBlock(_buffer, 0, 16);
        _buffered = 0;
      }
    }
    while (pos + 16 <= limit) {
      _processBlock(chunk, pos, 16);
      pos += 16;
    }
    if (pos < limit) {
      final rem = limit - pos;
      _buffer.setRange(0, rem, chunk, pos);
      _buffered = rem;
    }
  }

  void _processBlock(Uint8List src, int offset, int blockLen) {
    if (blockLen == 16) {
      final u0 = src[offset] | (src[offset + 1] << 8);
      final u1 = src[offset + 2] | (src[offset + 3] << 8);
      final u2 = src[offset + 4] | (src[offset + 5] << 8);
      final u3 = src[offset + 6] | (src[offset + 7] << 8);
      final u4 = src[offset + 8] | (src[offset + 9] << 8);
      final u5 = src[offset + 10] | (src[offset + 11] << 8);
      final u6 = src[offset + 12] | (src[offset + 13] << 8);
      final u7 = src[offset + 14] | (src[offset + 15] << 8);

      _h0 += u0 & 0x1fff;
      _h1 += ((u0 >>> 13) | (u1 << 3)) & 0x1fff;
      _h2 += ((u1 >>> 10) | (u2 << 6)) & 0x1fff;
      _h3 += ((u2 >>> 7) | (u3 << 9)) & 0x1fff;
      _h4 += ((u3 >>> 4) | (u4 << 12)) & 0x1fff;
      _h5 += (u4 >>> 1) & 0x1fff;
      _h6 += ((u4 >>> 14) | (u5 << 2)) & 0x1fff;
      _h7 += ((u5 >>> 11) | (u6 << 5)) & 0x1fff;
      _h8 += ((u6 >>> 8) | (u7 << 8)) & 0x1fff;
      _h9 += (u7 >>> 5) | (1 << 11);
    } else {
      _block17.fillRange(0, 17, 0);
      _block17.setRange(0, blockLen, src, offset);
      _block17[blockLen] = 1;

      final u0 = _block17[0] | (_block17[1] << 8);
      final u1 = _block17[2] | (_block17[3] << 8);
      final u2 = _block17[4] | (_block17[5] << 8);
      final u3 = _block17[6] | (_block17[7] << 8);
      final u4 = _block17[8] | (_block17[9] << 8);
      final u5 = _block17[10] | (_block17[11] << 8);
      final u6 = _block17[12] | (_block17[13] << 8);
      final u7 = _block17[14] | (_block17[15] << 8);
      final u8 = _block17[16];

      _h0 += u0 & 0x1fff;
      _h1 += ((u0 >>> 13) | (u1 << 3)) & 0x1fff;
      _h2 += ((u1 >>> 10) | (u2 << 6)) & 0x1fff;
      _h3 += ((u2 >>> 7) | (u3 << 9)) & 0x1fff;
      _h4 += ((u3 >>> 4) | (u4 << 12)) & 0x1fff;
      _h5 += (u4 >>> 1) & 0x1fff;
      _h6 += ((u4 >>> 14) | (u5 << 2)) & 0x1fff;
      _h7 += ((u5 >>> 11) | (u6 << 5)) & 0x1fff;
      _h8 += ((u6 >>> 8) | (u7 << 8)) & 0x1fff;
      _h9 += (u7 >>> 5) | (u8 << 11);
    }

    final r0 = _r0;
    final r1 = _r1;
    final r2 = _r2;
    final r3 = _r3;
    final r4 = _r4;
    final r5 = _r5;
    final r6 = _r6;
    final r7 = _r7;
    final r8 = _r8;
    final r9 = _r9;

    final s1 = r1 * 5;
    final s2 = r2 * 5;
    final s3 = r3 * 5;
    final s4 = r4 * 5;
    final s5 = r5 * 5;
    final s6 = r6 * 5;
    final s7 = r7 * 5;
    final s8 = r8 * 5;
    final s9 = r9 * 5;

    final h0 = _h0;
    final h1 = _h1;
    final h2 = _h2;
    final h3 = _h3;
    final h4 = _h4;
    final h5 = _h5;
    final h6 = _h6;
    final h7 = _h7;
    final h8 = _h8;
    final h9 = _h9;

    var d0 =
        h0 * r0 +
        h1 * s9 +
        h2 * s8 +
        h3 * s7 +
        h4 * s6 +
        h5 * s5 +
        h6 * s4 +
        h7 * s3 +
        h8 * s2 +
        h9 * s1;
    var d1 =
        h0 * r1 +
        h1 * r0 +
        h2 * s9 +
        h3 * s8 +
        h4 * s7 +
        h5 * s6 +
        h6 * s5 +
        h7 * s4 +
        h8 * s3 +
        h9 * s2;
    var d2 =
        h0 * r2 +
        h1 * r1 +
        h2 * r0 +
        h3 * s9 +
        h4 * s8 +
        h5 * s7 +
        h6 * s6 +
        h7 * s5 +
        h8 * s4 +
        h9 * s3;
    var d3 =
        h0 * r3 +
        h1 * r2 +
        h2 * r1 +
        h3 * r0 +
        h4 * s9 +
        h5 * s8 +
        h6 * s7 +
        h7 * s6 +
        h8 * s5 +
        h9 * s4;
    var d4 =
        h0 * r4 +
        h1 * r3 +
        h2 * r2 +
        h3 * r1 +
        h4 * r0 +
        h5 * s9 +
        h6 * s8 +
        h7 * s7 +
        h8 * s6 +
        h9 * s5;
    var d5 =
        h0 * r5 +
        h1 * r4 +
        h2 * r3 +
        h3 * r2 +
        h4 * r1 +
        h5 * r0 +
        h6 * s9 +
        h7 * s8 +
        h8 * s7 +
        h9 * s6;
    var d6 =
        h0 * r6 +
        h1 * r5 +
        h2 * r4 +
        h3 * r3 +
        h4 * r2 +
        h5 * r1 +
        h6 * r0 +
        h7 * s9 +
        h8 * s8 +
        h9 * s7;
    var d7 =
        h0 * r7 +
        h1 * r6 +
        h2 * r5 +
        h3 * r4 +
        h4 * r3 +
        h5 * r2 +
        h6 * r1 +
        h7 * r0 +
        h8 * s9 +
        h9 * s8;
    var d8 =
        h0 * r8 +
        h1 * r7 +
        h2 * r6 +
        h3 * r5 +
        h4 * r4 +
        h5 * r3 +
        h6 * r2 +
        h7 * r1 +
        h8 * r0 +
        h9 * s9;
    var d9 =
        h0 * r9 +
        h1 * r8 +
        h2 * r7 +
        h3 * r6 +
        h4 * r5 +
        h5 * r4 +
        h6 * r3 +
        h7 * r2 +
        h8 * r1 +
        h9 * r0;

    var c = d0 >>> 13;
    var n0 = d0 & 0x1fff;
    d1 += c;
    c = d1 >>> 13;
    var n1 = d1 & 0x1fff;
    d2 += c;
    c = d2 >>> 13;
    final n2 = d2 & 0x1fff;
    d3 += c;
    c = d3 >>> 13;
    final n3 = d3 & 0x1fff;
    d4 += c;
    c = d4 >>> 13;
    final n4 = d4 & 0x1fff;
    d5 += c;
    c = d5 >>> 13;
    final n5 = d5 & 0x1fff;
    d6 += c;
    c = d6 >>> 13;
    final n6 = d6 & 0x1fff;
    d7 += c;
    c = d7 >>> 13;
    final n7 = d7 & 0x1fff;
    d8 += c;
    c = d8 >>> 13;
    final n8 = d8 & 0x1fff;
    d9 += c;
    c = d9 >>> 13;
    final n9 = d9 & 0x1fff;
    n0 += c * 5;
    c = n0 >>> 13;
    n0 &= 0x1fff;
    n1 += c;

    _h0 = n0;
    _h1 = n1;
    _h2 = n2;
    _h3 = n3;
    _h4 = n4;
    _h5 = n5;
    _h6 = n6;
    _h7 = n7;
    _h8 = n8;
    _h9 = n9;
  }

  Uint8List finish() {
    try {
      if (_buffered > 0) {
        _processBlock(_buffer, 0, _buffered);
        _buffered = 0;
      }

      // Full carry pass normalizing every limb into [0, 8191]
      var c = _h1 >>> 13;
      _h1 &= 0x1fff;
      _h2 += c;
      c = _h2 >>> 13;
      _h2 &= 0x1fff;
      _h3 += c;
      c = _h3 >>> 13;
      _h3 &= 0x1fff;
      _h4 += c;
      c = _h4 >>> 13;
      _h4 &= 0x1fff;
      _h5 += c;
      c = _h5 >>> 13;
      _h5 &= 0x1fff;
      _h6 += c;
      c = _h6 >>> 13;
      _h6 &= 0x1fff;
      _h7 += c;
      c = _h7 >>> 13;
      _h7 &= 0x1fff;
      _h8 += c;
      c = _h8 >>> 13;
      _h8 &= 0x1fff;
      _h9 += c;
      c = _h9 >>> 13;
      _h9 &= 0x1fff;
      _h0 += c * 5;
      c = _h0 >>> 13;
      _h0 &= 0x1fff;
      _h1 += c;
      c = _h1 >>> 13;
      _h1 &= 0x1fff;
      _h2 += c;

      // Constant-time reduction: compute g = h + 5 - 2^130
      var g0 = _h0 + 5;
      c = g0 >>> 13;
      g0 &= 0x1fff;
      var g1 = _h1 + c;
      c = g1 >>> 13;
      g1 &= 0x1fff;
      var g2 = _h2 + c;
      c = g2 >>> 13;
      g2 &= 0x1fff;
      var g3 = _h3 + c;
      c = g3 >>> 13;
      g3 &= 0x1fff;
      var g4 = _h4 + c;
      c = g4 >>> 13;
      g4 &= 0x1fff;
      var g5 = _h5 + c;
      c = g5 >>> 13;
      g5 &= 0x1fff;
      var g6 = _h6 + c;
      c = g6 >>> 13;
      g6 &= 0x1fff;
      var g7 = _h7 + c;
      c = g7 >>> 13;
      g7 &= 0x1fff;
      var g8 = _h8 + c;
      c = g8 >>> 13;
      g8 &= 0x1fff;
      final rawG9 = _h9 + c;
      final g9 = rawG9 & 0x1fff;

      final maskG = (rawG9 >>> 13) * 0x1fff;
      final maskH = maskG ^ 0x1fff;

      final f0 = (_h0 & maskH) | (g0 & maskG);
      final f1 = (_h1 & maskH) | (g1 & maskG);
      final f2 = (_h2 & maskH) | (g2 & maskG);
      final f3 = (_h3 & maskH) | (g3 & maskG);
      final f4 = (_h4 & maskH) | (g4 & maskG);
      final f5 = (_h5 & maskH) | (g5 & maskG);
      final f6 = (_h6 & maskH) | (g6 & maskG);
      final f7 = (_h7 & maskH) | (g7 & maskG);
      final f8 = (_h8 & maskH) | (g8 & maskG);
      final f9 = (_h9 & maskH) | (g9 & maskG);

      // Reassemble 128-bit accumulator into 8 × 16-bit words and add s mod 2^128
      var w0 = ((f0 | (f1 << 13)) & 0xffff) + _pad[0];
      c = w0 >>> 16;
      w0 &= 0xffff;
      var w1 = (((f1 >>> 3) | (f2 << 10)) & 0xffff) + _pad[1] + c;
      c = w1 >>> 16;
      w1 &= 0xffff;
      var w2 = (((f2 >>> 6) | (f3 << 7)) & 0xffff) + _pad[2] + c;
      c = w2 >>> 16;
      w2 &= 0xffff;
      var w3 = (((f3 >>> 9) | (f4 << 4)) & 0xffff) + _pad[3] + c;
      c = w3 >>> 16;
      w3 &= 0xffff;
      var w4 = (((f4 >>> 12) | (f5 << 1) | (f6 << 14)) & 0xffff) + _pad[4] + c;
      c = w4 >>> 16;
      w4 &= 0xffff;
      var w5 = (((f6 >>> 2) | (f7 << 11)) & 0xffff) + _pad[5] + c;
      c = w5 >>> 16;
      w5 &= 0xffff;
      var w6 = (((f7 >>> 5) | (f8 << 8)) & 0xffff) + _pad[6] + c;
      c = w6 >>> 16;
      w6 &= 0xffff;
      final w7 = ((((f8 >>> 8) | (f9 << 5)) & 0xffff) + _pad[7] + c) & 0xffff;

      return Uint8List(16)
        ..[0] = w0 & 0xff
        ..[1] = (w0 >>> 8) & 0xff
        ..[2] = w1 & 0xff
        ..[3] = (w1 >>> 8) & 0xff
        ..[4] = w2 & 0xff
        ..[5] = (w2 >>> 8) & 0xff
        ..[6] = w3 & 0xff
        ..[7] = (w3 >>> 8) & 0xff
        ..[8] = w4 & 0xff
        ..[9] = (w4 >>> 8) & 0xff
        ..[10] = w5 & 0xff
        ..[11] = (w5 >>> 8) & 0xff
        ..[12] = w6 & 0xff
        ..[13] = (w6 >>> 8) & 0xff
        ..[14] = w7 & 0xff
        ..[15] = (w7 >>> 8) & 0xff;
    } finally {
      _r0 = _r1 = _r2 = _r3 = _r4 = _r5 = _r6 = _r7 = _r8 = _r9 = 0;
      _h0 = _h1 = _h2 = _h3 = _h4 = _h5 = _h6 = _h7 = _h8 = _h9 = 0;
      _pad.fillRange(0, _pad.length, 0);
      _buffer.fillRange(0, _buffer.length, 0);
      _block17.fillRange(0, _block17.length, 0);
    }
  }
}

/// Computes a 16-byte RFC 8439 §2.5 Poly1305 one-time authenticator tag.
Uint8List poly1305Mac({
  required Uint8List oneTimeKey32,
  required Uint8List message,
}) {
  final state = _Poly1305State(oneTimeKey32)..add(message);
  return state.finish();
}

// ---------------------------------------------------------------------------
// ChaCha20-Poly1305 AEAD (RFC 8439 §2.8)
// ---------------------------------------------------------------------------

final Uint8List _zeroPad16 = Uint8List(16);

void _writeLe64(Uint8List out, int offset, int lengthValue) {
  final lo = lengthValue & 0xFFFFFFFF;
  final hi = (lengthValue ~/ 0x100000000) & 0xFFFFFFFF;
  out[offset] = lo & 0xff;
  out[offset + 1] = (lo >>> 8) & 0xff;
  out[offset + 2] = (lo >>> 16) & 0xff;
  out[offset + 3] = (lo >>> 24) & 0xff;
  out[offset + 4] = hi & 0xff;
  out[offset + 5] = (hi >>> 8) & 0xff;
  out[offset + 6] = (hi >>> 16) & 0xff;
  out[offset + 7] = (hi >>> 24) & 0xff;
}

Uint8List _computeAeadPoly1305Tag({
  required Uint8List key32,
  required Uint8List nonce12,
  required Uint8List aad,
  required Uint8List ciphertext,
}) {
  final block0 = chacha20Block(key32: key32, counter: 0, nonce12: nonce12);
  final otk = Uint8List.sublistView(block0, 0, 32);
  final lengths16 = Uint8List(16);
  try {
    final mac = _Poly1305State(otk);
    if (aad.isNotEmpty) {
      mac.add(aad);
      final padAad = (16 - (aad.length % 16)) % 16;
      if (padAad > 0) {
        mac.add(_zeroPad16, 0, padAad);
      }
    }
    if (ciphertext.isNotEmpty) {
      mac.add(ciphertext);
      final padCt = (16 - (ciphertext.length % 16)) % 16;
      if (padCt > 0) {
        mac.add(_zeroPad16, 0, padCt);
      }
    }
    _writeLe64(lengths16, 0, aad.length);
    _writeLe64(lengths16, 8, ciphertext.length);
    mac.add(lengths16);
    return mac.finish();
  } finally {
    block0.fillRange(0, block0.length, 0);
  }
}

/// Encrypts and authenticates [plaintext] with associated data [aad] using
/// RFC 8439 §2.8 `ChaCha20-Poly1305`, returning `ciphertext || 16-byte tag`.
Uint8List chacha20Poly1305Seal({
  required Uint8List key32,
  required Uint8List nonce12,
  required Uint8List plaintext,
  required Uint8List aad,
}) {
  final ciphertext = chacha20Xor(
    key32: key32,
    initialCounter: 1,
    nonce12: nonce12,
    input: plaintext,
  );
  final tag = _computeAeadPoly1305Tag(
    key32: key32,
    nonce12: nonce12,
    aad: aad,
    ciphertext: ciphertext,
  );
  final sealed = Uint8List(ciphertext.length + backupPoly1305TagByteLength)
    ..setRange(0, ciphertext.length, ciphertext)
    ..setRange(
      ciphertext.length,
      ciphertext.length + backupPoly1305TagByteLength,
      tag,
    );
  return sealed;
}

/// Verifies and decrypts `ciphertext || 16-byte tag` with associated data [aad]
/// using RFC 8439 §2.8 `ChaCha20-Poly1305`.
///
/// Rejects any tampered/corrupted ciphertext, tag, or AAD in constant time
/// before decrypting.
Uint8List chacha20Poly1305Open({
  required Uint8List key32,
  required Uint8List nonce12,
  required Uint8List ciphertextWithTag,
  required Uint8List aad,
}) {
  if (ciphertextWithTag.length < backupPoly1305TagByteLength) {
    throw _corruptEncryptedBackupFailure;
  }
  final ctLen = ciphertextWithTag.length - backupPoly1305TagByteLength;
  final ciphertext = Uint8List.sublistView(ciphertextWithTag, 0, ctLen);
  final actualTag = Uint8List.sublistView(
    ciphertextWithTag,
    ctLen,
    ciphertextWithTag.length,
  );
  final expectedTag = _computeAeadPoly1305Tag(
    key32: key32,
    nonce12: nonce12,
    aad: aad,
    ciphertext: ciphertext,
  );
  try {
    if (!constantTimeBytesEqual(expectedTag, actualTag)) {
      throw _corruptEncryptedBackupFailure;
    }
  } finally {
    expectedTag.fillRange(0, expectedTag.length, 0);
  }
  return chacha20Xor(
    key32: key32,
    initialCounter: 1,
    nonce12: nonce12,
    input: ciphertext,
  );
}

// ---------------------------------------------------------------------------
// TALLYENC Binary Envelope Detection, Sealing, and Unsealing (§3.1, §3.2)
// ---------------------------------------------------------------------------

/// Returns `true` iff [bytes] starts with the 8-byte ASCII `"TALLYENC"` magic.
bool isEncryptedTallyBytes(List<int> bytes) {
  if (bytes.length < _magicBytes.length) return false;
  for (var i = 0; i < _magicBytes.length; i++) {
    if ((bytes[i] & 0xff) != _magicBytes[i]) return false;
  }
  return true;
}

/// Parsed, validated unencrypted header of a `TALLYENC` `.tally` archive.
final class TallyEncryptedEnvelopeHeader {
  TallyEncryptedEnvelopeHeader({
    required this.envelopeVersion,
    required this.flags,
    required this.headerByteLength,
    required this.appName,
    required this.appVersion,
    required this.createdAtMs,
    required this.cipher,
    required this.kdf,
    required this.iterations,
    required Uint8List saltBytes,
    required Uint8List nonceBytes,
    required Uint8List keyCheckBytes,
  }) : saltBytes = Uint8List.fromList(saltBytes),
       nonceBytes = Uint8List.fromList(nonceBytes),
       keyCheckBytes = Uint8List.fromList(keyCheckBytes);

  final int envelopeVersion;
  final int flags;

  /// Exact byte length `N` of `header_json` (payload starts at `16 + N`).
  final int headerByteLength;
  final String appName;
  final String appVersion;
  final int createdAtMs;
  final String cipher;
  final String kdf;
  final int iterations;
  final Uint8List saltBytes;
  final Uint8List nonceBytes;
  final Uint8List keyCheckBytes;

  int get payloadOffset => encryptedEnvelopePrefixBytes + headerByteLength;
  String get saltHex => _encodeLowerHex(saltBytes);
  String get nonceHex => _encodeLowerHex(nonceBytes);
  String get keyCheckHex => _encodeLowerHex(keyCheckBytes);
}

/// Parses and validates the `TALLYENC` binary envelope header without requiring
/// the user passphrase.
///
/// When [requirePayloadPresent] is `true` (default), also verifies that [bytes]
/// contains at least the minimum inner `.tally` ciphertext (`22` bytes) plus
/// the `16`-byte Poly1305 tag. Pass `requirePayloadPresent: false` when
/// inspecting only the leading `16 + N` header slice via `RandomAccessFile`.
TallyEncryptedEnvelopeHeader inspectEncryptedTallyEnvelope(
  Uint8List bytes, {
  bool requirePayloadPresent = true,
}) {
  if (bytes.length < encryptedEnvelopePrefixBytes ||
      !isEncryptedTallyBytes(bytes)) {
    throw const Failure(FailureCode.corruptData, '不是有效的加密备份文件');
  }

  final envelopeVersion = bytes[8];
  if (envelopeVersion > currentEncryptedEnvelopeVersion) {
    throw const Failure(FailureCode.upgradeRequired, '加密备份格式版本较新，请升级帐屿后再恢复');
  }
  if (envelopeVersion < 1) {
    throw const Failure(FailureCode.corruptData, '加密备份格式版本无效');
  }

  final flags = bytes[9];
  if (flags != 0) {
    throw const Failure(
      FailureCode.upgradeRequired,
      '加密备份包含当前版本不支持的特性，请升级帐屿后再恢复',
    );
  }

  final reserved = (bytes[10] << 8) | bytes[11];
  if (reserved != 0) {
    throw _corruptEncryptedBackupFailure;
  }

  final headerLength = ByteData.sublistView(
    bytes,
    12,
    16,
  ).getUint32(0, Endian.big);
  if (headerLength < 2 || headerLength > maxEncryptedEnvelopeHeaderBytes) {
    throw _corruptEncryptedBackupFailure;
  }

  final headerEnd = encryptedEnvelopePrefixBytes + headerLength;
  if (bytes.length < headerEnd) {
    throw _corruptEncryptedBackupFailure;
  }
  if (requirePayloadPresent &&
      bytes.length <
          headerEnd + minInnerTallyZipBytes + backupPoly1305TagByteLength) {
    throw _corruptEncryptedBackupFailure;
  }

  final Object? decoded;
  try {
    final jsonText = utf8.decode(
      Uint8List.sublistView(bytes, encryptedEnvelopePrefixBytes, headerEnd),
    );
    decoded = jsonDecode(jsonText);
  } catch (_) {
    throw _corruptEncryptedBackupFailure;
  }
  if (decoded is! Map<String, Object?>) {
    throw _corruptEncryptedBackupFailure;
  }
  if (decoded.containsKey('table_counts') ||
      decoded.containsKey('files_checksum') ||
      decoded.containsKey('database_sha256') ||
      decoded.containsKey('passphrase')) {
    throw _corruptEncryptedBackupFailure;
  }

  final appName = decoded['app_name'];
  if (appName is! String || appName != tallyAppName) {
    throw const Failure(FailureCode.corruptData, '不是有效的帐屿（TallyIsle）备份文件');
  }

  final appVersion = decoded['app_version'];
  if (appVersion is! String || appVersion.trim().isEmpty) {
    throw _corruptEncryptedBackupFailure;
  }

  final createdAtMs = decoded['created_at_ms'];
  if (createdAtMs is! int || createdAtMs < 0) {
    throw _corruptEncryptedBackupFailure;
  }

  final cipher = decoded['cipher'];
  if (cipher is! String) {
    throw _corruptEncryptedBackupFailure;
  }
  if (cipher != tallyBackupCipherId) {
    throw const Failure(FailureCode.upgradeRequired, '加密备份算法版本较新，请升级帐屿后再恢复');
  }

  final kdf = decoded['kdf'];
  if (kdf is! String) {
    throw _corruptEncryptedBackupFailure;
  }
  if (kdf != tallyBackupKdfId) {
    throw const Failure(FailureCode.upgradeRequired, '加密备份密钥格式版本较新，请升级帐屿后再恢复');
  }

  final iterations = decoded['iterations'];
  if (iterations is! int ||
      iterations < minBackupKdfIterations ||
      iterations > maxBackupKdfIterations) {
    throw _corruptEncryptedBackupFailure;
  }

  final saltBytes = _decodeFixedHex(
    decoded['salt_hex'],
    expectedBytes: backupSaltByteLength,
    onInvalid: _corruptEncryptedBackupFailure,
  );
  final nonceBytes = _decodeFixedHex(
    decoded['nonce_hex'],
    expectedBytes: backupNonceByteLength,
    onInvalid: _corruptEncryptedBackupFailure,
  );
  final keyCheckBytes = _decodeFixedHex(
    decoded['key_check_hex'],
    expectedBytes: backupKeyCheckByteLength,
    onInvalid: _corruptEncryptedBackupFailure,
  );

  return TallyEncryptedEnvelopeHeader(
    envelopeVersion: envelopeVersion,
    flags: flags,
    headerByteLength: headerLength,
    appName: appName,
    appVersion: appVersion,
    createdAtMs: createdAtMs,
    cipher: cipher,
    kdf: kdf,
    iterations: iterations,
    saltBytes: saltBytes,
    nonceBytes: nonceBytes,
    keyCheckBytes: keyCheckBytes,
  );
}

void _deriveBackupSubkeys({
  required Uint8List masterKey32,
  required Uint8List salt16,
  required Uint8List nonce12,
  required Uint8List outAeadKey32,
  required Uint8List outKeyCheck16,
}) {
  final aeadDigest = _hmacSha256(masterKey32, _domainAeadInfo);
  final chkInput =
      Uint8List(
          _domainKeyCheckPrefix.length + salt16.length + nonce12.length + 1,
        )
        ..setRange(0, _domainKeyCheckPrefix.length, _domainKeyCheckPrefix)
        ..setRange(
          _domainKeyCheckPrefix.length,
          _domainKeyCheckPrefix.length + salt16.length,
          salt16,
        )
        ..setRange(
          _domainKeyCheckPrefix.length + salt16.length,
          _domainKeyCheckPrefix.length + salt16.length + nonce12.length,
          nonce12,
        )
        ..[_domainKeyCheckPrefix.length + salt16.length + nonce12.length] =
            0x01;
  final chkDigest = _hmacSha256(masterKey32, chkInput);
  try {
    outAeadKey32.setRange(0, 32, aeadDigest);
    outKeyCheck16.setRange(0, backupKeyCheckByteLength, chkDigest);
  } finally {
    aeadDigest.fillRange(0, aeadDigest.length, 0);
    chkDigest.fillRange(0, chkDigest.length, 0);
    chkInput.fillRange(0, chkInput.length, 0);
  }
}

/// Seals a standard v1 `.tally` ZIP archive ([plainZipBytes]) into a `TALLYENC`
/// (`envelope_version = 1`) authenticated binary container (`docs/modules/backup-webdav.md` R7).
Uint8List encryptTallyArchiveBytes({
  required Uint8List plainZipBytes,
  required String passphrase,
  required int createdAtMs,
  String appVersion = tallyDefaultAppVersion,
  int iterations = defaultBackupKdfIterations,
  Uint8List? saltOverride,
  Uint8List? nonceOverride,
}) {
  validateBackupPassphrase(passphrase);
  if (plainZipBytes.length < minInnerTallyZipBytes) {
    throw const Failure(FailureCode.validation, '待加密的内部备份归档无效');
  }
  if (createdAtMs < 0) {
    throw const Failure(FailureCode.validation, '备份创建时间戳无效');
  }
  if (iterations < minBackupKdfIterations ||
      iterations > maxBackupKdfIterations) {
    throw const Failure(FailureCode.validation, '密钥派生迭代次数超出安全范围');
  }
  if (saltOverride != null && saltOverride.length != backupSaltByteLength) {
    throw const Failure(FailureCode.validation, '自定义盐值长度须为 16 字节');
  }
  if (nonceOverride != null && nonceOverride.length != backupNonceByteLength) {
    throw const Failure(FailureCode.validation, '自定义随机数长度须为 12 字节');
  }

  final salt = saltOverride != null
      ? Uint8List.fromList(saltOverride)
      : _secureRandomBytes(backupSaltByteLength);
  final nonce = nonceOverride != null
      ? Uint8List.fromList(nonceOverride)
      : _secureRandomBytes(backupNonceByteLength);
  final passwordBytes = Uint8List.fromList(utf8.encode(passphrase));
  Uint8List? masterKey;
  final aeadKey = Uint8List(32);
  final keyCheck = Uint8List(backupKeyCheckByteLength);

  try {
    masterKey = pbkdf2HmacSha256(
      passwordBytes: passwordBytes,
      saltBytes: salt,
      iterations: iterations,
      dkLen: 32,
    );
    _deriveBackupSubkeys(
      masterKey32: masterKey,
      salt16: salt,
      nonce12: nonce,
      outAeadKey32: aeadKey,
      outKeyCheck16: keyCheck,
    );

    final headerMap = <String, Object>{
      'app_name': tallyAppName,
      'app_version': appVersion.trim().isEmpty
          ? tallyDefaultAppVersion
          : appVersion.trim(),
      'created_at_ms': createdAtMs,
      'cipher': tallyBackupCipherId,
      'kdf': tallyBackupKdfId,
      'iterations': iterations,
      'salt_hex': _encodeLowerHex(salt),
      'nonce_hex': _encodeLowerHex(nonce),
      'key_check_hex': _encodeLowerHex(keyCheck),
    };
    final headerBytes = Uint8List.fromList(utf8.encode(jsonEncode(headerMap)));
    if (headerBytes.length < 2 ||
        headerBytes.length > maxEncryptedEnvelopeHeaderBytes) {
      throw const Failure(FailureCode.validation, '加密头部元数据长度超出上限');
    }

    final aadLen = encryptedEnvelopePrefixBytes + headerBytes.length;
    final aad = Uint8List(aadLen)
      ..setRange(0, _magicBytes.length, _magicBytes)
      ..[8] = currentEncryptedEnvelopeVersion
      ..[9] = 0x00
      ..[10] = 0x00
      ..[11] = 0x00;
    ByteData.sublistView(
      aad,
      12,
      16,
    ).setUint32(0, headerBytes.length, Endian.big);
    aad.setRange(encryptedEnvelopePrefixBytes, aadLen, headerBytes);

    final sealedPayload = chacha20Poly1305Seal(
      key32: aeadKey,
      nonce12: nonce,
      plaintext: plainZipBytes,
      aad: aad,
    );

    final output = Uint8List(aad.length + sealedPayload.length)
      ..setRange(0, aad.length, aad)
      ..setRange(aad.length, aad.length + sealedPayload.length, sealedPayload);
    return output;
  } finally {
    passwordBytes.fillRange(0, passwordBytes.length, 0);
    masterKey?.fillRange(0, masterKey.length, 0);
    aeadKey.fillRange(0, aeadKey.length, 0);
    keyCheck.fillRange(0, keyCheck.length, 0);
  }
}

/// Verifies and decrypts a `TALLYENC` `.tally` archive ([encryptedBytes]) using
/// [passphrase], returning the inner standard v1 `.tally` ZIP bytes.
///
/// Distinguishes wrong passphrases (`FailureCode.authRequired`) from file
/// corruption or tampering (`FailureCode.corruptData`) and newer format
/// versions (`FailureCode.upgradeRequired`).
Uint8List decryptTallyArchiveBytes({
  required Uint8List encryptedBytes,
  required String passphrase,
}) {
  final header = inspectEncryptedTallyEnvelope(encryptedBytes);
  if (passphrase.isEmpty) {
    throw const Failure(FailureCode.authRequired, '请输入备份口令');
  }

  final passwordBytes = Uint8List.fromList(utf8.encode(passphrase));
  Uint8List? masterKey;
  final aeadKey = Uint8List(32);
  final computedKeyCheck = Uint8List(backupKeyCheckByteLength);

  try {
    masterKey = pbkdf2HmacSha256(
      passwordBytes: passwordBytes,
      saltBytes: header.saltBytes,
      iterations: header.iterations,
      dkLen: 32,
    );
    _deriveBackupSubkeys(
      masterKey32: masterKey,
      salt16: header.saltBytes,
      nonce12: header.nonceBytes,
      outAeadKey32: aeadKey,
      outKeyCheck16: computedKeyCheck,
    );

    // Tier 1: O(1) constant-time passphrase verification before streaming AEAD.
    if (!constantTimeBytesEqual(computedKeyCheck, header.keyCheckBytes)) {
      throw _wrongPassphraseFailure;
    }

    // Tier 2: Full-header AAD + ChaCha20-Poly1305 AEAD verification & decryption.
    final aad = Uint8List.sublistView(encryptedBytes, 0, header.payloadOffset);
    final ciphertextWithTag = Uint8List.sublistView(
      encryptedBytes,
      header.payloadOffset,
      encryptedBytes.length,
    );
    return chacha20Poly1305Open(
      key32: aeadKey,
      nonce12: header.nonceBytes,
      ciphertextWithTag: ciphertextWithTag,
      aad: aad,
    );
  } finally {
    passwordBytes.fillRange(0, passwordBytes.length, 0);
    masterKey?.fillRange(0, masterKey.length, 0);
    aeadKey.fillRange(0, aeadKey.length, 0);
    computedKeyCheck.fillRange(0, computedKeyCheck.length, 0);
  }
}
