import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:pointycastle/export.dart';

import '../models/session_models.dart';

/// Generates volatile in-memory ECDSA P-256 self-signed X.509 certificates,
/// CSPRNG session codes, and short verification fingerprints (SEC-07).
class EphemeralCrypto {
  EphemeralCrypto._();

  static final Random _secureRandom = Random.secure();

  /// Generates a 6-digit numeric session code (`000000`–`999999`).
  static String generateSixDigitCode() {
    final value = _secureRandom.nextInt(1000000);
    return value.toString().padLeft(6, '0');
  }

  /// Generates a hex-encoded random token (default 128 bits = 16 bytes).
  static String generateTokenHex([int numBytes = 16]) {
    final bytes = Uint8List(numBytes);
    for (var i = 0; i < numBytes; i++) {
      bytes[i] = _secureRandom.nextInt(256);
    }
    return bytesToHex(bytes);
  }

  /// Generates an ephemeral WPA2 passphrase for Windows SoftAP (16 chars).
  static String generateHotspotPassphrase() {
    const alphabet =
        'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#%';
    final buf = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buf.write(alphabet[_secureRandom.nextInt(alphabet.length)]);
    }
    return buf.toString();
  }

  /// Generates a fresh ECDSA P-256 keypair and self-signed X.509 v3 certificate
  /// entirely in memory (zero disk writes).
  static EphemeralCertResult generateSelfSignedP256({
    String commonName = 'OffShare Ephemeral Peer',
  }) {
    final fortuna = _createSeededFortuna();
    final domainParams = ECDomainParameters('prime256v1');
    final keyGen = ECKeyGenerator()
      ..init(
        ParametersWithRandom(
          ECKeyGeneratorParameters(domainParams),
          fortuna,
        ),
      );
    final keyPair = keyGen.generateKeyPair();
    final privateKey = keyPair.privateKey;
    final publicKey = keyPair.publicKey;

    final dBytes = _bigIntToFixedBytes(privateKey.d!, 32);
    final qx = _bigIntToFixedBytes(publicKey.Q!.x!.toBigInteger()!, 32);
    final qy = _bigIntToFixedBytes(publicKey.Q!.y!.toBigInteger()!, 32);
    final uncompressedPub = Uint8List(65)
      ..[0] = 0x04
      ..setRange(1, 33, qx)
      ..setRange(33, 65, qy);

    // Encode PKCS#8 PrivateKeyInfo
    final pkcs8Der = _encodePkcs8EcPrivateKey(dBytes, uncompressedPub);
    final privateKeyPem = _toPem('PRIVATE KEY', pkcs8Der);

    // Encode X.509 v3 TBSCertificate
    final now = DateTime.now().toUtc();
    final notBefore = now.subtract(const Duration(minutes: 5));
    final notAfter = now.add(const Duration(hours: 24));
    final serialBytes = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      serialBytes[i] = _secureRandom.nextInt(256);
    }
    serialBytes[0] &= 0x7F; // positive ASN.1 integer
    if (serialBytes[0] == 0) serialBytes[0] = 0x01;

    final tbsDer = _encodeTbsCertificate(
      serialBytes: serialBytes,
      commonName: commonName,
      notBefore: notBefore,
      notAfter: notAfter,
      uncompressedPub: uncompressedPub,
    );

    // Sign TBSCertificate with ECDSA-SHA256
    final signer = ECDSASigner(SHA256Digest())
      ..init(
        true,
        ParametersWithRandom(PrivateKeyParameter<ECPrivateKey>(privateKey), fortuna),
      );
    final ecSig = signer.generateSignature(tbsDer) as ECSignature;
    final sigDer = _encodeEcdsaSignature(ecSig.r, ecSig.s, domainParams.n);

    // Outer Certificate SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
    final certDer = _derSequence([
      tbsDer,
      _ecdsaWithSha256AlgId(),
      _derBitString(sigDer),
    ]);
    final certPem = _toPem('CERTIFICATE', certDer);
    final certSha256Hex = crypto.sha256.convert(certDer).toString();

    return EphemeralCertResult(
      certDer: certDer,
      certPem: certPem,
      privateKeyDer: pkcs8Der,
      privateKeyPem: privateKeyPem,
      certSha256Hex: certSha256Hex,
    );
  }

  static FortunaRandom _createSeededFortuna() {
    final seed = Uint8List(32);
    for (var i = 0; i < 32; i++) {
      seed[i] = _secureRandom.nextInt(256);
    }
    return FortunaRandom()..seed(KeyParameter(seed));
  }

  static Uint8List _encodePkcs8EcPrivateKey(
    Uint8List dBytes,
    Uint8List uncompressedPub,
  ) {
    final ecPriv = _derSequence([
      _derIntegerBytes(Uint8List.fromList([1])), // version 1
      _derOctetString(dBytes),
      _derExplicitTag(0xA1, _derBitString(uncompressedPub)),
    ]);

    return _derSequence([
      _derIntegerBytes(Uint8List.fromList([0])), // PKCS#8 v0
      _ecPublicKeyAlgId(),
      _derOctetString(ecPriv),
    ]);
  }

  static Uint8List _encodeTbsCertificate({
    required Uint8List serialBytes,
    required String commonName,
    required DateTime notBefore,
    required DateTime notAfter,
    required Uint8List uncompressedPub,
  }) {
    final name = _encodeX509Name(commonName);
    final spki = _derSequence([
      _ecPublicKeyAlgId(),
      _derBitString(uncompressedPub),
    ]);
    final validity = _derSequence([
      _derUtcTime(notBefore),
      _derUtcTime(notAfter),
    ]);

    // Extensions: BasicConstraints (CA:FALSE) + KeyUsage (digitalSignature)
    final basicConstraints = _derSequence([
      Uint8List.fromList([0x06, 0x03, 0x55, 0x1D, 0x13]), // OID 2.5.29.19
      Uint8List.fromList([0x01, 0x01, 0xFF]), // critical = TRUE
      _derOctetString(_derSequence(const [])), // CA: FALSE default
    ]);
    final keyUsage = _derSequence([
      Uint8List.fromList([0x06, 0x03, 0x55, 0x1D, 0x0F]), // OID 2.5.29.15
      Uint8List.fromList([0x01, 0x01, 0xFF]), // critical = TRUE
      _derOctetString(Uint8List.fromList([0x03, 0x02, 0x07, 0x80])),
    ]);
    final extensions = _derExplicitTag(
      0xA3,
      _derSequence([basicConstraints, keyUsage]),
    );

    return _derSequence([
      _derExplicitTag(0xA0, _derIntegerBytes(Uint8List.fromList([2]))), // v3
      _derIntegerBytes(serialBytes),
      _ecdsaWithSha256AlgId(),
      name,
      validity,
      name,
      spki,
      extensions,
    ]);
  }

  static Uint8List _encodeX509Name(String commonName) {
    final cnOid = Uint8List.fromList([0x06, 0x03, 0x55, 0x04, 0x03]);
    final cnVal = _derUtf8String(commonName);
    final atv = _derSequence([cnOid, cnVal]);
    final rdn = _derWrap(0x31, atv); // SET
    return _derSequence([rdn]);
  }

  static Uint8List _ecPublicKeyAlgId() {
    // 1.2.840.10045.2.1 (id-ecPublicKey) + 1.2.840.10045.3.1.7 (prime256v1)
    return _derSequence([
      Uint8List.fromList([0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]),
      Uint8List.fromList(
        [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07],
      ),
    ]);
  }

  static Uint8List _ecdsaWithSha256AlgId() {
    // 1.2.840.10045.4.3.2 (ecdsa-with-SHA256)
    return _derSequence([
      Uint8List.fromList(
        [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02],
      ),
    ]);
  }

  static Uint8List _encodeEcdsaSignature(BigInt r, BigInt s, BigInt n) {
    final halfN = n >> 1;
    final canonicalS = s > halfN ? n - s : s;
    return _derSequence([
      _derIntegerBigInt(r),
      _derIntegerBigInt(canonicalS),
    ]);
  }

  static Uint8List _derIntegerBigInt(BigInt value) {
    var bytes = _bigIntToMinimalBytes(value);
    if (bytes.isEmpty || (bytes[0] & 0x80) != 0) {
      bytes = Uint8List.fromList([0x00, ...bytes]);
    }
    return _derWrap(0x02, bytes);
  }

  static Uint8List _derIntegerBytes(Uint8List unsignedBytes) {
    var bytes = unsignedBytes;
    if (bytes.isEmpty) {
      bytes = Uint8List.fromList([0x00]);
    } else if ((bytes[0] & 0x80) != 0) {
      bytes = Uint8List.fromList([0x00, ...bytes]);
    }
    return _derWrap(0x02, bytes);
  }

  static Uint8List _derBitString(Uint8List content) {
    return _derWrap(0x03, Uint8List.fromList([0x00, ...content]));
  }

  static Uint8List _derOctetString(Uint8List content) => _derWrap(0x04, content);

  static Uint8List _derUtf8String(String value) =>
      _derWrap(0x0C, Uint8List.fromList(utf8.encode(value)));

  static Uint8List _derUtcTime(DateTime dt) {
    final u = dt.toUtc();
    final yy = (u.year % 100).toString().padLeft(2, '0');
    final mm = u.month.toString().padLeft(2, '0');
    final dd = u.day.toString().padLeft(2, '0');
    final hh = u.hour.toString().padLeft(2, '0');
    final mi = u.minute.toString().padLeft(2, '0');
    final ss = u.second.toString().padLeft(2, '0');
    return _derWrap(0x17, Uint8List.fromList(ascii.encode('$yy$mm$dd$hh$mi${ss}Z')));
  }

  static Uint8List _derExplicitTag(int tag, Uint8List content) =>
      _derWrap(tag, content);

  static Uint8List _derSequence(List<Uint8List> items) {
    final total = items.fold<int>(0, (sum, e) => sum + e.length);
    final combined = Uint8List(total);
    var offset = 0;
    for (final item in items) {
      combined.setRange(offset, offset + item.length, item);
      offset += item.length;
    }
    return _derWrap(0x30, combined);
  }

  static Uint8List _derWrap(int tag, Uint8List content) {
    final lenBytes = _derLength(content.length);
    final out = Uint8List(1 + lenBytes.length + content.length);
    out[0] = tag;
    out.setRange(1, 1 + lenBytes.length, lenBytes);
    out.setRange(1 + lenBytes.length, out.length, content);
    return out;
  }

  static Uint8List _derLength(int length) {
    if (length < 0x80) return Uint8List.fromList([length]);
    final bytes = <int>[];
    var rem = length;
    while (rem > 0) {
      bytes.insert(0, rem & 0xFF);
      rem >>= 8;
    }
    return Uint8List.fromList([0x80 | bytes.length, ...bytes]);
  }

  static Uint8List _bigIntToFixedBytes(BigInt value, int size) {
    final minimal = _bigIntToMinimalBytes(value);
    if (minimal.length == size) return minimal;
    if (minimal.length > size) {
      return minimal.sublist(minimal.length - size);
    }
    final out = Uint8List(size);
    out.setRange(size - minimal.length, size, minimal);
    return out;
  }

  static Uint8List _bigIntToMinimalBytes(BigInt value) {
    if (value == BigInt.zero) return Uint8List.fromList([0]);
    var v = value;
    final bytes = <int>[];
    while (v > BigInt.zero) {
      bytes.insert(0, (v & BigInt.from(0xFF)).toInt());
      v = v >> 8;
    }
    return Uint8List.fromList(bytes);
  }

  static String _toPem(String label, Uint8List der) {
    final b64 = base64Encode(der);
    final lines = <String>['-----BEGIN $label-----'];
    for (var i = 0; i < b64.length; i += 64) {
      final end = (i + 64 < b64.length) ? i + 64 : b64.length;
      lines.add(b64.substring(i, end));
    }
    lines.add('-----END $label-----');
    return '${lines.join('\n')}\n';
  }

  static String bytesToHex(Uint8List bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}

class EphemeralCertResult {
  EphemeralCertResult({
    required this.certDer,
    required this.certPem,
    required this.privateKeyDer,
    required this.privateKeyPem,
    required this.certSha256Hex,
  });

  final Uint8List certDer;
  final String certPem;
  final Uint8List privateKeyDer;
  final String privateKeyPem;
  final String certSha256Hex;

  String get shortVerificationFingerprint =>
      EphemeralSessionSecrets.formatShortFingerprint(certSha256Hex);
}
