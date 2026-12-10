import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tallyisle/core/failure.dart';
import 'package:tallyisle/core/zip_archive.dart';
import 'package:tallyisle/domain/rules/tally_backup.dart';
import 'package:tallyisle/domain/rules/tally_backup_crypto.dart';

Uint8List _hex(String raw) {
  final clean = raw.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
  expect(clean.length.isEven, isTrue);
  final out = Uint8List(clean.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(clean.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => (b & 0xff).toRadixString(16).padLeft(2, '0')).join();

/// Independent mathematical reference implementation of RFC 8439 §2.5 Poly1305
/// using arbitrary-precision [BigInt] arithmetic over GF(2^130 - 5).
Uint8List _poly1305BigIntOracle(Uint8List otk32, Uint8List msg) {
  final rBytes = Uint8List.fromList(otk32.sublist(0, 16));
  rBytes[3] &= 15;
  rBytes[7] &= 15;
  rBytes[11] &= 15;
  rBytes[15] &= 15;
  rBytes[4] &= 252;
  rBytes[8] &= 252;
  rBytes[12] &= 252;

  BigInt leToBigInt(List<int> b) {
    var acc = BigInt.zero;
    for (var i = b.length - 1; i >= 0; i--) {
      acc = (acc << 8) | BigInt.from(b[i] & 0xff);
    }
    return acc;
  }

  final r = leToBigInt(rBytes);
  final s = leToBigInt(otk32.sublist(16, 32));
  final p = (BigInt.one << 130) - BigInt.from(5);

  var acc = BigInt.zero;
  for (var off = 0; off < msg.length; off += 16) {
    final end = min(off + 16, msg.length);
    final chunk = <int>[...msg.sublist(off, end), 0x01];
    final n = leToBigInt(chunk);
    acc = ((acc + n) * r) % p;
  }
  var tagInt = acc + s;
  final out = Uint8List(16);
  for (var i = 0; i < 16; i++) {
    out[i] = (tagInt & BigInt.from(0xff)).toInt();
    tagInt = tagInt >> 8;
  }
  return out;
}

/// Independent reference PBKDF2-HMAC-SHA256 built directly atop `package:crypto`
/// `Hmac(sha256, ...)` for differential cross-verification.
Uint8List _pbkdf2Reference({
  required List<int> password,
  required List<int> salt,
  required int iterations,
  required int dkLen,
}) {
  final hmac = Hmac(sha256, password);
  final blocks = (dkLen + 31) ~/ 32;
  final out = <int>[];
  for (var b = 1; b <= blocks; b++) {
    final first = <int>[
      ...salt,
      (b >>> 24) & 0xff,
      (b >>> 16) & 0xff,
      (b >>> 8) & 0xff,
      b & 0xff,
    ];
    var u = hmac.convert(first).bytes;
    final t = List<int>.from(u);
    for (var i = 1; i < iterations; i++) {
      u = hmac.convert(u).bytes;
      for (var j = 0; j < 32; j++) {
        t[j] ^= u[j];
      }
    }
    out.addAll(t);
  }
  return Uint8List.fromList(out.sublist(0, dkLen));
}

void main() {
  group('RFC 8439 ChaCha20, Poly1305 & AEAD official standard vectors', () {
    test('RFC 8439 §2.3.2 ChaCha20 block function vector', () {
      final key = _hex(
        '000102030405060708090a0b0c0d0e0f'
        '101112131415161718191a1b1c1d1e1f',
      );
      final nonce = _hex('000000090000004a00000000');
      final block = chacha20Block(key32: key, counter: 1, nonce12: nonce);
      expect(
        _toHex(block),
        equals(
          '10f1e7e4d13b5915500fdd1fa32071c4'
          'c7d1f4c733c068030422aa9ac3d46c4e'
          'd2826446079faa0914c2d705d98b02a2'
          'b5129cd1de164eb9cbd083e8a2503c4e',
        ),
      );
    });

    test('RFC 8439 §2.4.2 ChaCha20 stream encryption & decryption vector', () {
      final key = _hex(
        '000102030405060708090a0b0c0d0e0f'
        '101112131415161718191a1b1c1d1e1f',
      );
      final nonce = _hex('000000000000004a00000000');
      final plaintext = Uint8List.fromList(
        utf8.encode(
          "Ladies and Gentlemen of the class of '99: "
          'If I could offer you only one tip for the future, '
          'sunscreen would be it.',
        ),
      );

      final ciphertext = chacha20Xor(
        key32: key,
        initialCounter: 1,
        nonce12: nonce,
        input: plaintext,
      );
      expect(
        _toHex(ciphertext),
        equals(
          '6e2e359a2568f98041ba0728dd0d6981'
          'e97e7aec1d4360c20a27afccfd9fae0b'
          'f91b65c5524733ab8f593dabcd62b357'
          '1639d624e65152ab8f530c359f0861d8'
          '07ca0dbf500d6a6156a38e088a22b65e'
          '52bc514d16ccf806818ce91ab7793736'
          '5af90bbf74a35be6b40b8eedf2785e42'
          '874d',
        ),
      );

      final decrypted = chacha20Xor(
        key32: key,
        initialCounter: 1,
        nonce12: nonce,
        input: ciphertext,
      );
      expect(decrypted, equals(plaintext));
    });

    test(
      'RFC 8439 §2.5.2 Poly1305 vector & BigInt GF(2^130-5) differential oracle',
      () {
        final otk = _hex(
          '85d6be7857556d337f4452fe42d506a8'
          '0103808afb0db2fd4abff6af4149f51b',
        );
        final msg = Uint8List.fromList(
          utf8.encode('Cryptographic Forum Research Group'),
        );
        final tag = poly1305Mac(oneTimeKey32: otk, message: msg);
        expect(_toHex(tag), equals('a8061dc1305136c6c22b8baf0c0127a9'));

        // RFC 8439 Appendix A.3 Test Vector #2 (all-FF message / limb carry stress)
        final otk2 = _hex(
          '00000000000000000000000000000000'
          '36e5f6b5c5e06070f0efca96227a863e',
        );
        final msg2 = Uint8List.fromList(
          utf8.encode('Any submission to the IETF intended by the Contributor'),
        );
        expect(
          _toHex(poly1305Mac(oneTimeKey32: otk2, message: msg2)),
          equals('36e5f6b5c5e06070f0efca96227a863e'),
        );

        // Differential fuzzing across 0..257 byte boundaries & max-clamped keys
        final rng = Random(20261210);
        for (final len in <int>[
          0,
          1,
          15,
          16,
          17,
          31,
          32,
          33,
          63,
          64,
          65,
          257,
        ]) {
          final key = Uint8List.fromList(
            List<int>.generate(32, (i) => i < 16 ? 0xff : rng.nextInt(256)),
          );
          final payload = Uint8List.fromList(
            List<int>.generate(len, (_) => 0xff),
          );
          expect(
            _toHex(poly1305Mac(oneTimeKey32: key, message: payload)),
            equals(_toHex(_poly1305BigIntOracle(key, payload))),
            reason: 'All-0xFF stress failed at len=$len',
          );
        }
        for (var trial = 0; trial < 80; trial++) {
          final key = Uint8List.fromList(
            List<int>.generate(32, (_) => rng.nextInt(256)),
          );
          final payload = Uint8List.fromList(
            List<int>.generate(rng.nextInt(300), (_) => rng.nextInt(256)),
          );
          expect(
            _toHex(poly1305Mac(oneTimeKey32: key, message: payload)),
            equals(_toHex(_poly1305BigIntOracle(key, payload))),
            reason: 'Random differential trial $trial failed',
          );
        }
      },
    );

    test('RFC 8439 §2.8.2 ChaCha20-Poly1305 AEAD seal & open vector', () {
      final plaintext = Uint8List.fromList(
        utf8.encode(
          "Ladies and Gentlemen of the class of '99: "
          'If I could offer you only one tip for the future, '
          'sunscreen would be it.',
        ),
      );
      final aad = _hex('50515253c0c1c2c3c4c5c6c7');
      final key = _hex(
        '808182838485868788898a8b8c8d8e8f'
        '909192939495969798999a9b9c9d9e9f',
      );
      final nonce = _hex('070000004041424344454647');

      final sealed = chacha20Poly1305Seal(
        key32: key,
        nonce12: nonce,
        plaintext: plaintext,
        aad: aad,
      );
      final ct = sealed.sublist(0, plaintext.length);
      final tag = sealed.sublist(plaintext.length);

      expect(
        _toHex(ct),
        equals(
          'd31a8d34648e60db7b86afbc53ef7ec2'
          'a4aded51296e08fea9e2b5a736ee62d6'
          '3dbea45e8ca9671282fafb69da92728b'
          '1a71de0a9e060b2905d6a5b67ecd3b36'
          '92ddbd7f2d778b8c9803aee328091b58'
          'fab324e4fad675945585808b4831d7bc'
          '3ff4def08e4b7a9de576d26586cec64b'
          '6116',
        ),
      );
      expect(_toHex(tag), equals('1ae10b594f09e26a7e902ecbd0600691'));

      final opened = chacha20Poly1305Open(
        key32: key,
        nonce12: nonce,
        ciphertextWithTag: sealed,
        aad: aad,
      );
      expect(opened, equals(plaintext));

      // Empty plaintext & empty AAD boundary round-trip
      final emptySealed = chacha20Poly1305Seal(
        key32: key,
        nonce12: nonce,
        plaintext: Uint8List(0),
        aad: Uint8List(0),
      );
      expect(emptySealed.length, 16);
      expect(
        chacha20Poly1305Open(
          key32: key,
          nonce12: nonce,
          ciphertextWithTag: emptySealed,
          aad: Uint8List(0),
        ),
        isEmpty,
      );
    });
  });

  group('RFC 7914 §11 / RFC 6070 PBKDF2-HMAC-SHA256 standard vectors', () {
    test('matches official RFC 7914 §11 & SHA-256 test vectors', () {
      // RFC 7914 §11 Vector 1: P="passwd", S="salt", c=1, dkLen=64
      expect(
        _toHex(
          pbkdf2HmacSha256(
            passwordBytes: utf8.encode('passwd'),
            saltBytes: utf8.encode('salt'),
            iterations: 1,
            dkLen: 64,
          ),
        ),
        equals(
          '55ac046e56e3089fec1691c22544b605'
          'f94185216dde0465e68b9d57c20dacbc'
          '49ca9cccf179b645991664b39d77ef31'
          '7c71b845b1e30bd509112041d3a19783',
        ),
      );

      // RFC 7914 §11 Vector 2: P="Password", S="NaCl", c=80000, dkLen=64
      expect(
        _toHex(
          pbkdf2HmacSha256(
            passwordBytes: utf8.encode('Password'),
            saltBytes: utf8.encode('NaCl'),
            iterations: 80000,
            dkLen: 64,
          ),
        ),
        equals(
          '4ddcd8f60b98be21830cee5ef22701f9'
          '641a4418d04c0414aeff08876b34ab56'
          'a1d425a1225833549adb841b51c9b317'
          '6a272bdebba1d078478f62b397f33c8d',
        ),
      );

      // Standard PBKDF2-HMAC-SHA256 vectors (P="password", S="salt", dkLen=32)
      expect(
        _toHex(
          pbkdf2HmacSha256(
            passwordBytes: utf8.encode('password'),
            saltBytes: utf8.encode('salt'),
            iterations: 1,
            dkLen: 32,
          ),
        ),
        equals(
          '120fb6cffcf8b32c43e7225256c4f837'
          'a86548c92ccc35480805987cb70be17b',
        ),
      );
      expect(
        _toHex(
          pbkdf2HmacSha256(
            passwordBytes: utf8.encode('password'),
            saltBytes: utf8.encode('salt'),
            iterations: 2,
            dkLen: 32,
          ),
        ),
        equals(
          'ae4d0c95af6b46d32d0adff928f06dd0'
          '2a303f8ef3c251dfd6e2d85a95474c43',
        ),
      );
      expect(
        _toHex(
          pbkdf2HmacSha256(
            passwordBytes: utf8.encode('password'),
            saltBytes: utf8.encode('salt'),
            iterations: 4096,
            dkLen: 32,
          ),
        ),
        equals(
          'c5e478d59288c841aa530db6845c4c8d'
          '962893a001ce4e11a4963873aa98134a',
        ),
      );
    });

    test(
      'cross-matches package:crypto Hmac(sha256) across all SHA-256 block boundaries',
      () {
        final rng = Random(8439);
        // Cover salt lengths hitting 51, 52 (56 with 4B index), 55, 56, 60 (64 with 4B index), 64, 128
        // and password lengths <= 64 and > 64 (hashed HMAC key path).
        for (final saltLen in <int>[
          0,
          1,
          16,
          51,
          52,
          55,
          56,
          60,
          64,
          127,
          128,
        ]) {
          for (final pwLen in <int>[0, 6, 32, 64, 65, 130]) {
            final pw = List<int>.generate(pwLen, (_) => rng.nextInt(256));
            final salt = List<int>.generate(saltLen, (_) => rng.nextInt(256));
            final dkLen = 1 + rng.nextInt(80);
            final rounds = 1 + rng.nextInt(7);
            final actual = pbkdf2HmacSha256(
              passwordBytes: pw,
              saltBytes: salt,
              iterations: rounds,
              dkLen: dkLen,
            );
            final expected = _pbkdf2Reference(
              password: pw,
              salt: salt,
              iterations: rounds,
              dkLen: dkLen,
            );
            expect(
              _toHex(actual),
              equals(_toHex(expected)),
              reason:
                  'Mismatch at saltLen=$saltLen, pwLen=$pwLen, dkLen=$dkLen',
            );
          }
        }
      },
    );
  });

  group('TALLYENC envelope privacy, round-trip & bit-flip tampering matrix', () {
    PackedTallyBackup buildSampleInnerArchive() {
      final hugeMinor = encodeMinorJson(BigInt.parse('90071992547409999'));
      final tables = <String, List<Map<String, Object?>>>{
        for (final name in tallyBusinessTables) name: <Map<String, Object?>>[],
      };
      tables['account_book'] = <Map<String, Object?>>[
        <String, Object?>{'id': 1, 'name': '核心私密家庭账本', 'sort': 0},
      ];
      tables['record'] = <Map<String, Object?>>[
        <String, Object?>{
          'record_id': 'rec_secret_001',
          'money_minor': 10050,
          'remark': '绝密年终奖明细备注',
          'images': 'secret_receipt_2026.jpg',
        },
        <String, Object?>{
          'record_id': 'rec_secret_002',
          'money_minor': hugeMinor,
          'remark': '超大int64金额测试',
          'images': '',
        },
      ];
      return packTallyArchive(
        tables: tables,
        attachments: <String, Uint8List>{
          'attachments/secret_receipt_2026.jpg': Uint8List.fromList(<int>[
            0xFF,
            0xD8,
            0xFF,
            0xE0,
            1,
            2,
            3,
            4,
            5,
            6,
            7,
            8,
          ]),
        },
        createdAtMs: 1796900000123,
        appVersion: '1.2.2',
      );
    }

    test(
      'seals non-ZIP binary envelope with zero metadata leakage & lossless int64/attachment round-trip',
      () {
        final inner = buildSampleInnerArchive();
        expect(isEncryptedTallyBytes(inner.bytes), isFalse);

        const passphrase = '帐屿备份🔒口令-2026';
        // Pin deterministic OpenSSL PBKDF2 + HKDF-style domain separation vector
        final pinnedEnc = encryptTallyArchiveBytes(
          plainZipBytes: inner.bytes,
          passphrase: passphrase,
          createdAtMs: 1796900000123,
          appVersion: '1.2.2',
          iterations: 10000,
          saltOverride: Uint8List.fromList(List<int>.generate(16, (i) => i)),
          nonceOverride: Uint8List.fromList(
            List<int>.generate(12, (i) => 16 + i),
          ),
        );
        expect(
          inspectEncryptedTallyEnvelope(pinnedEnc).keyCheckHex,
          equals('78f9d516da398b07ca1edb280e92b615'),
        );

        final encDefault100k = encryptTallyArchiveBytes(
          plainZipBytes: inner.bytes,
          passphrase: passphrase,
          createdAtMs: 1796900000123,
          appVersion: '1.2.2',
        );
        expect(
          inspectEncryptedTallyEnvelope(encDefault100k).iterations,
          defaultBackupKdfIterations,
        );
        expect(
          decryptTallyArchiveBytes(
            encryptedBytes: encDefault100k,
            passphrase: passphrase,
          ),
          equals(inner.bytes),
        );

        final enc1 = encryptTallyArchiveBytes(
          plainZipBytes: inner.bytes,
          passphrase: passphrase,
          createdAtMs: 1796900000123,
          appVersion: '1.2.2',
          iterations: 10000,
        );
        final enc2 = encryptTallyArchiveBytes(
          plainZipBytes: inner.bytes,
          passphrase: passphrase,
          createdAtMs: 1796900000123,
          appVersion: '1.2.2',
          iterations: 10000,
        );

        // 1. Magic header is TALLYENC and standard ZIP tools cannot decode it
        expect(isEncryptedTallyBytes(enc1), isTrue);
        expect(ascii.decode(enc1.sublist(0, 8)), equals(tallyEncryptedMagic));
        expect(() => ZipArchive.decode(enc1), throwsA(isA<Failure>()));

        // 2. Repeated encryptions with identical passphrase produce fresh salt, nonce & ciphertext
        final h1 = inspectEncryptedTallyEnvelope(enc1);
        final h2 = inspectEncryptedTallyEnvelope(enc2);
        expect(h1.createdAtMs, 1796900000123);
        expect(h1.appVersion, '1.2.2');
        expect(h1.saltHex, isNot(equals(h2.saltHex)));
        expect(h1.nonceHex, isNot(equals(h2.nonceHex)));
        expect(_toHex(enc1), isNot(equals(_toHex(enc2))));

        // 3. Zero business metadata, table names, remarks, filenames, or passphrase in raw output
        final rawLatin1 = latin1.decode(enc1);
        final rawUtf8Lossy = utf8.decode(enc1, allowMalformed: true);
        for (final secret in <String>[
          'account_book',
          'table_counts',
          'files_checksum',
          'database_sha256',
          'manifest.json',
          'database.json',
          '核心私密家庭账本',
          '绝密年终奖明细备注',
          'secret_receipt_2026.jpg',
          passphrase,
        ]) {
          expect(rawLatin1.contains(secret), isFalse, reason: 'Leaked $secret');
          expect(
            rawUtf8Lossy.contains(secret),
            isFalse,
            reason: 'Leaked UTF-8 $secret',
          );
        }

        // 4. Lossless decryption of all 22 tables, >2^53 int64 minor values & binary attachment
        for (final candidate in <Uint8List>[enc1, enc2]) {
          final decBytes = decryptTallyArchiveBytes(
            encryptedBytes: candidate,
            passphrase: passphrase,
          );
          expect(decBytes, equals(inner.bytes));
          final verified = unpackAndVerifyTallyArchive(decBytes);
          expect(verified.manifest.recordCount, 2);
          expect(
            decodeMinorJson(
              verified.tables['record']![0]['money_minor'],
              field: 'money_minor',
            ),
            BigInt.from(10050),
          );
          expect(
            decodeMinorJson(
              verified.tables['record']![1]['money_minor'],
              field: 'money_minor',
            ),
            BigInt.parse('90071992547409999'),
          );
          expect(
            verified.attachments['attachments/secret_receipt_2026.jpg'],
            equals(
              Uint8List.fromList(<int>[
                0xFF,
                0xD8,
                0xFF,
                0xE0,
                1,
                2,
                3,
                4,
                5,
                6,
                7,
                8,
              ]),
            ),
          );
        }
      },
    );

    test(
      'distinguishes wrong passphrase (authRequired), tampering (corruptData), and future versions (upgradeRequired)',
      () {
        final inner = buildSampleInnerArchive();
        const rightPass = 'CorrectHorse88!';
        const wrongPass = 'WrongHorse99?';
        final validEnc = encryptTallyArchiveBytes(
          plainZipBytes: inner.bytes,
          passphrase: rightPass,
          createdAtMs: 1796900000000,
          iterations: 10000,
        );
        final header = inspectEncryptedTallyEnvelope(validEnc);

        void expectFailureCode(
          Uint8List mutated,
          FailureCode expectedCode, {
          String pass = rightPass,
        }) {
          expect(
            () => decryptTallyArchiveBytes(
              encryptedBytes: mutated,
              passphrase: pass,
            ),
            throwsA(isA<Failure>().having((e) => e.code, 'code', expectedCode)),
          );
        }

        // 1. Wrong or empty passphrase -> FailureCode.authRequired
        expectFailureCode(validEnc, FailureCode.authRequired, pass: wrongPass);
        expectFailureCode(validEnc, FailureCode.authRequired, pass: '');

        // 2. Tamper magic -> corruptData
        final badMagic = Uint8List.fromList(validEnc)..[0] ^= 0x01;
        expectFailureCode(badMagic, FailureCode.corruptData);

        // 3. Envelope version > 1 -> upgradeRequired; version 0 -> corruptData
        final futureVer = Uint8List.fromList(validEnc)..[8] = 2;
        expectFailureCode(futureVer, FailureCode.upgradeRequired);
        final zeroVer = Uint8List.fromList(validEnc)..[8] = 0;
        expectFailureCode(zeroVer, FailureCode.corruptData);

        // 4. Non-zero flags -> upgradeRequired
        final unknownFlag = Uint8List.fromList(validEnc)..[9] = 1;
        expectFailureCode(unknownFlag, FailureCode.upgradeRequired);

        // 5. Non-zero reserved bytes -> corruptData
        final badReserved = Uint8List.fromList(validEnc)..[11] = 1;
        expectFailureCode(badReserved, FailureCode.corruptData);

        // 6. Invalid header_length (0, >16384, or beyond file length) -> corruptData
        final zeroHeaderLen = Uint8List.fromList(validEnc);
        ByteData.sublistView(zeroHeaderLen, 12, 16).setUint32(0, 0, Endian.big);
        expectFailureCode(zeroHeaderLen, FailureCode.corruptData);

        final hugeHeaderLen = Uint8List.fromList(validEnc);
        ByteData.sublistView(
          hugeHeaderLen,
          12,
          16,
        ).setUint32(0, 16385, Endian.big);
        expectFailureCode(hugeHeaderLen, FailureCode.corruptData);

        // 7. Modify 1 digit of `created_at_ms` inside header_json (same length, valid JSON)
        //    -> passes Tier 1 keyCheck with rightPass, caught by Tier 2 Poly1305 AAD -> corruptData!
        final rawHeaderStr = utf8.decode(
          validEnc.sublist(16, header.payloadOffset),
        );
        final tamperedHeaderStr = rawHeaderStr.replaceFirst(
          '1796900000000',
          '1796900000001',
        );
        expect(tamperedHeaderStr.length, rawHeaderStr.length);
        final tamperedAadEnc = Uint8List.fromList(validEnc)
          ..setRange(16, header.payloadOffset, utf8.encode(tamperedHeaderStr));
        expectFailureCode(tamperedAadEnc, FailureCode.corruptData);

        // 8. Forged `key_check_hex`: attacker replaces `key_check_hex` with one derived
        //    from `wrongPass` to bypass Tier 1 -> caught by Tier 2 Poly1305 AAD -> corruptData!
        final attackerEnc = encryptTallyArchiveBytes(
          plainZipBytes: inner.bytes,
          passphrase: wrongPass,
          createdAtMs: 1796900000000,
          iterations: 10000,
          saltOverride: header.saltBytes,
          nonceOverride: header.nonceBytes,
        );
        final attackerHeader = inspectEncryptedTallyEnvelope(attackerEnc);
        final forgedHeaderStr = rawHeaderStr.replaceFirst(
          header.keyCheckHex,
          attackerHeader.keyCheckHex,
        );
        final forgedEnc = Uint8List.fromList(validEnc)
          ..setRange(16, header.payloadOffset, utf8.encode(forgedHeaderStr));
        expectFailureCode(forgedEnc, FailureCode.corruptData, pass: wrongPass);

        // 9. Out-of-range iterations (<10000 or >2000000) in header_json -> corruptData
        Uint8List rebuildWithHeaderJson(Map<String, Object?> map) {
          final hb = Uint8List.fromList(utf8.encode(jsonEncode(map)));
          final out =
              Uint8List(
                  16 + hb.length + (validEnc.length - header.payloadOffset),
                )
                ..setRange(0, 12, validEnc)
                ..setRange(16, 16 + hb.length, hb)
                ..setRange(
                  16 + hb.length,
                  16 + hb.length + (validEnc.length - header.payloadOffset),
                  validEnc,
                  header.payloadOffset,
                );
          ByteData.sublistView(out, 12, 16).setUint32(0, hb.length, Endian.big);
          return out;
        }

        final baseJson = jsonDecode(rawHeaderStr) as Map<String, Object?>;
        expectFailureCode(
          rebuildWithHeaderJson(<String, Object?>{
            ...baseJson,
            'iterations': 9999,
          }),
          FailureCode.corruptData,
        );
        expectFailureCode(
          rebuildWithHeaderJson(<String, Object?>{
            ...baseJson,
            'iterations': 2000001,
          }),
          FailureCode.corruptData,
        );

        // 10. Flip 1 bit in ciphertext -> corruptData
        final badCt = Uint8List.fromList(validEnc)
          ..[header.payloadOffset + 5] ^= 0x80;
        expectFailureCode(badCt, FailureCode.corruptData);

        // 11. Flip 1 bit in Poly1305 tag -> corruptData
        final badTag = Uint8List.fromList(validEnc)
          ..[validEnc.length - 1] ^= 0x01;
        expectFailureCode(badTag, FailureCode.corruptData);

        // 12. Truncated 1 byte & appended 1 trailing byte -> corruptData
        final truncated = validEnc.sublist(0, validEnc.length - 1);
        expectFailureCode(truncated, FailureCode.corruptData);
        final appended = Uint8List.fromList(<int>[...validEnc, 0x00]);
        expectFailureCode(appended, FailureCode.corruptData);

        // 13. Forbidden business metadata / secret keys in outer header_json -> corruptData
        for (final forbiddenKey in const <String>[
          'table_counts',
          'files_checksum',
          'database_sha256',
          'passphrase',
        ]) {
          expectFailureCode(
            rebuildWithHeaderJson(<String, Object?>{
              ...baseJson,
              forbiddenKey: 'leaked',
            }),
            FailureCode.corruptData,
          );
        }
      },
    );
  });

  group('Passphrase validation & BackupEncryptionConfig serialization', () {
    test(
      'rejects <6 runes, blank, leading/trailing whitespace, control chars, and >1024 UTF-8 bytes',
      () {
        void expectInvalid(String input, [String? messageContains]) {
          expect(
            () => validateBackupPassphrase(input),
            throwsA(
              isA<Failure>()
                  .having((e) => e.code, 'code', FailureCode.validation)
                  .having(
                    (e) => e.message,
                    'message',
                    messageContains == null
                        ? isNotEmpty
                        : contains(messageContains),
                  ),
            ),
          );
        }

        expectInvalid('', '不少于 6 位');
        expectInvalid('12345', '不少于 6 位');
        expectInvalid(
          '🔒🔒🔒🔒🔒',
          '不少于 6 位',
        ); // 5 emoji runes (20 UTF-8 bytes)
        expectInvalid('      ', '空白');
        expectInvalid(' 123456', '空格');
        expectInvalid('123456 ', '空格');
        expectInvalid('\u3000123456', '空格');
        expectInvalid('123\n456');
        expectInvalid('123\x00456');
        expectInvalid('a' * 1025);

        // Valid cases: 6 ASCII digits, 6 emoji runes, CJK + internal space phrase
        expect(() => validateBackupPassphrase('123456'), returnsNormally);
        expect(() => validateBackupPassphrase('🔒🔒🔒🔒🔒🔒'), returnsNormally);
        expect(() => validateBackupPassphrase('我的 帐屿 备份口令'), returnsNormally);
        expect(() => validateBackupPassphrase('a' * 1024), returnsNormally);
      },
    );

    test(
      'BackupEncryptionConfig omits passphrase when disabled and fails closed on corrupt JSON',
      () {
        const disabledCfg = BackupEncryptionConfig(
          enabled: false,
          passphrase: 'should-never-serialize',
          updatedAtMs: 12345,
        );
        final disabledJson = disabledCfg.encode();
        expect(disabledJson.contains('passphrase'), isFalse);
        expect(disabledJson.contains('should-never-serialize'), isFalse);
        final parsedDisabled = BackupEncryptionConfig.parse(disabledJson);
        expect(parsedDisabled.isActive, isFalse);
        expect(parsedDisabled.passphrase, isEmpty);
        expect(parsedDisabled.status, BackupEncryptionStatus.disabled);

        const activeCfg = BackupEncryptionConfig(
          enabled: true,
          passphrase: 'MyBackupKey2026',
          updatedAtMs: 999000,
        );
        final parsedActive = BackupEncryptionConfig.parse(activeCfg.encode());
        expect(parsedActive.isActive, isTrue);
        expect(parsedActive.passphrase, 'MyBackupKey2026');
        expect(
          parsedActive.status,
          const BackupEncryptionStatus(enabled: true, updatedAtMs: 999000),
        );

        // Malformed / invalid passphrase in stored JSON falls back safely to disabled
        expect(BackupEncryptionConfig.parse(null).isActive, isFalse);
        expect(BackupEncryptionConfig.parse('{bad json').isActive, isFalse);
        expect(
          BackupEncryptionConfig.parse(
            '{"enabled":true,"passphrase":"123"}',
          ).isActive,
          isFalse,
        );

        // Bounded knownEncryptedFiles FIFO retention & passphrase omission when disabled
        var tracked = activeCfg;
        for (var i = 0; i < maxKnownEncryptedBackupEntries + 10; i++) {
          tracked = tracked.withRecordedEncryptedFile('local:backup_$i.tally');
        }
        expect(
          tracked.knownEncryptedFiles.length,
          maxKnownEncryptedBackupEntries,
        );
        expect(tracked.knownEncryptedFiles.first, 'local:backup_10.tally');
        expect(
          tracked.knownEncryptedFiles.last,
          'local:backup_${maxKnownEncryptedBackupEntries + 9}.tally',
        );
        final disabledWithKnown = BackupEncryptionConfig(
          enabled: false,
          passphrase: 'must-be-omitted',
          updatedAtMs: 555,
          knownEncryptedFiles: tracked.knownEncryptedFiles,
        );
        final encodedDisabledWithKnown = disabledWithKnown.encode();
        expect(encodedDisabledWithKnown.contains('passphrase'), isFalse);
        expect(encodedDisabledWithKnown.contains('must-be-omitted'), isFalse);
        final reparsedKnown = BackupEncryptionConfig.parse(
          encodedDisabledWithKnown,
        );
        expect(reparsedKnown.isActive, isFalse);
        expect(
          reparsedKnown.knownEncryptedFiles.length,
          maxKnownEncryptedBackupEntries,
        );
        final prunedKnown = reparsedKnown.withoutRecordedEncryptedFiles(
          const <String>['local:backup_10.tally'],
        );
        expect(
          prunedKnown.knownEncryptedFiles.contains('local:backup_10.tally'),
          isFalse,
        );
      },
    );
  });
}
