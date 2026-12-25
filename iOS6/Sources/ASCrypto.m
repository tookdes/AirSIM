#import "ASCrypto.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>

#import "mbedtls/ecdh.h"
#import "mbedtls/ecp.h"
#import "mbedtls/ctr_drbg.h"
#import "mbedtls/entropy.h"
#import "mbedtls/gcm.h"
#import "mbedtls/hkdf.h"
#import "mbedtls/md.h"
#import "mbedtls/base64.h"

static int as_mbedtls_secrandom_rng(void *ctx, unsigned char *output, size_t len) {
    (void)ctx;
    if (len == 0) return 0;
    if (SecRandomCopyBytes(kSecRandomDefault, len, output) == errSecSuccess) {
        return 0;
    }
    // Fallback to arc4random_buf on broken jailbreak environments
    arc4random_buf(output, len);
    return 0;
}

@implementation ASCrypto

+ (NSData *)randomBytes:(NSUInteger)length {
    if (length == 0) return [NSData data];
    NSMutableData *data = [NSMutableData dataWithLength:length];
    if (SecRandomCopyBytes(kSecRandomDefault, length, data.mutableBytes) != errSecSuccess) {
        arc4random_buf(data.mutableBytes, length);
    }
    return data;
}

+ (NSString *)randomUUIDString {
    CFUUIDRef uuid = CFUUIDCreate(NULL);
    NSString *str = CFBridgingRelease(CFUUIDCreateString(NULL, uuid));
    CFRelease(uuid);
    return [str lowercaseString];
}

+ (NSData *)sha256:(NSData *)data {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:CC_SHA256_DIGEST_LENGTH];
}

+ (NSString *)sha256Hex:(NSData *)data {
    return [self hexEncode:[self sha256:data]];
}

+ (NSData *)hmacSHA256:(NSData *)data key:(NSData *)key {
    unsigned char mac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, data.bytes, data.length, mac);
    return [NSData dataWithBytes:mac length:CC_SHA256_DIGEST_LENGTH];
}

+ (BOOL)constantTimeEqual:(NSData *)a to:(NSData *)b {
    if (!a || !b || a.length != b.length) return NO;
    const uint8_t *pa = (const uint8_t *)a.bytes;
    const uint8_t *pb = (const uint8_t *)b.bytes;
    uint8_t diff = 0;
    for (NSUInteger i = 0; i < a.length; i++) {
        diff |= (uint8_t)(pa[i] ^ pb[i]);
    }
    return diff == 0;
}

+ (NSData *)hkdfSHA256WithIKM:(NSData *)ikm
                         salt:(NSData *)salt
                         info:(NSData *)info
                       length:(NSUInteger)length {
    if (!ikm || length == 0) return nil;
    const mbedtls_md_info_t *md = mbedtls_md_info_from_type(MBEDTLS_MD_SHA256);
    if (!md) return nil;
    NSMutableData *outData = [NSMutableData dataWithLength:length];
    int ret = mbedtls_hkdf(md,
                           salt.length > 0 ? (const unsigned char *)salt.bytes : NULL,
                           salt.length,
                           (const unsigned char *)ikm.bytes,
                           ikm.length,
                           info.length > 0 ? (const unsigned char *)info.bytes : NULL,
                           info.length,
                           (unsigned char *)outData.mutableBytes,
                           length);
    if (ret != 0) return nil;
    return outData;
}

+ (BOOL)generateX25519KeyPairPublicKey:(NSData **)outPublicKey
                            privateKey:(NSData **)outPrivateKey {
    mbedtls_ecp_group grp;
    mbedtls_mpi d;
    mbedtls_ecp_point Q;

    mbedtls_ecp_group_init(&grp);
    mbedtls_mpi_init(&d);
    mbedtls_ecp_point_init(&Q);

    BOOL ok = NO;
    if (mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_CURVE25519) == 0 &&
        mbedtls_ecdh_gen_public(&grp, &d, &Q, as_mbedtls_secrandom_rng, NULL) == 0) {
        unsigned char pub[32];
        unsigned char priv[32];
        if (mbedtls_mpi_write_binary_le(&Q.X, pub, 32) == 0 &&
            mbedtls_mpi_write_binary_le(&d, priv, 32) == 0) {
            if (outPublicKey) *outPublicKey = [NSData dataWithBytes:pub length:32];
            if (outPrivateKey) *outPrivateKey = [NSData dataWithBytes:priv length:32];
            ok = YES;
        }
        memset(priv, 0, sizeof(priv));
    }

    mbedtls_ecp_point_free(&Q);
    mbedtls_mpi_free(&d);
    mbedtls_ecp_group_free(&grp);
    return ok;
}

+ (NSData *)x25519SharedSecretWithPrivateKey:(NSData *)privateKey
                               peerPublicKey:(NSData *)peerPublicKey {
    if (privateKey.length != 32 || peerPublicKey.length != 32) return nil;

    mbedtls_ecp_group grp;
    mbedtls_mpi d;
    mbedtls_mpi z;
    mbedtls_ecp_point Qp;

    mbedtls_ecp_group_init(&grp);
    mbedtls_mpi_init(&d);
    mbedtls_mpi_init(&z);
    mbedtls_ecp_point_init(&Qp);

    NSData *shared = nil;
    if (mbedtls_ecp_group_load(&grp, MBEDTLS_ECP_DP_CURVE25519) == 0 &&
        mbedtls_mpi_read_binary_le(&d, (const unsigned char *)privateKey.bytes, 32) == 0 &&
        mbedtls_mpi_read_binary_le(&Qp.X, (const unsigned char *)peerPublicKey.bytes, 32) == 0 &&
        mbedtls_mpi_lset(&Qp.Z, 1) == 0 &&
        mbedtls_ecdh_compute_shared(&grp, &z, &Qp, &d, as_mbedtls_secrandom_rng, NULL) == 0) {
        unsigned char out[32];
        if (mbedtls_mpi_write_binary_le(&z, out, 32) == 0) {
            // Reject all-zero shared secret per RFC 7748
            uint8_t acc = 0;
            for (int i = 0; i < 32; i++) acc |= out[i];
            if (acc != 0) {
                shared = [NSData dataWithBytes:out length:32];
            }
        }
        memset(out, 0, sizeof(out));
    }

    mbedtls_ecp_point_free(&Qp);
    mbedtls_mpi_free(&z);
    mbedtls_mpi_free(&d);
    mbedtls_ecp_group_free(&grp);
    return shared;
}

+ (NSData *)aes256GCMSealPlaintext:(NSData *)plaintext
                               key:(NSData *)key
                             nonce:(NSData *)nonce
                               aad:(NSData *)aad
                            outTag:(NSData **)outTag {
    if (key.length != 32 || nonce.length == 0 || !plaintext) return nil;

    mbedtls_gcm_context gcm;
    mbedtls_gcm_init(&gcm);

    NSData *ciphertext = nil;
    if (mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, (const unsigned char *)key.bytes, 256) == 0) {
        NSMutableData *outBuf = [NSMutableData dataWithLength:plaintext.length];
        unsigned char tag[16];
        int ret = mbedtls_gcm_crypt_and_tag(&gcm,
                                            MBEDTLS_GCM_ENCRYPT,
                                            plaintext.length,
                                            (const unsigned char *)nonce.bytes,
                                            nonce.length,
                                            aad.length > 0 ? (const unsigned char *)aad.bytes : NULL,
                                            aad.length,
                                            plaintext.length > 0 ? (const unsigned char *)plaintext.bytes : NULL,
                                            plaintext.length > 0 ? (unsigned char *)outBuf.mutableBytes : NULL,
                                            16,
                                            tag);
        if (ret == 0) {
            ciphertext = outBuf;
            if (outTag) *outTag = [NSData dataWithBytes:tag length:16];
        }
    }

    mbedtls_gcm_free(&gcm);
    return ciphertext;
}

+ (NSData *)aes256GCMOpenCiphertext:(NSData *)ciphertext
                                key:(NSData *)key
                              nonce:(NSData *)nonce
                                aad:(NSData *)aad
                                tag:(NSData *)tag {
    if (key.length != 32 || nonce.length == 0 || tag.length != 16 || !ciphertext) return nil;

    mbedtls_gcm_context gcm;
    mbedtls_gcm_init(&gcm);

    NSData *plaintext = nil;
    if (mbedtls_gcm_setkey(&gcm, MBEDTLS_CIPHER_ID_AES, (const unsigned char *)key.bytes, 256) == 0) {
        NSMutableData *outBuf = [NSMutableData dataWithLength:ciphertext.length];
        int ret = mbedtls_gcm_auth_decrypt(&gcm,
                                           ciphertext.length,
                                           (const unsigned char *)nonce.bytes,
                                           nonce.length,
                                           aad.length > 0 ? (const unsigned char *)aad.bytes : NULL,
                                           aad.length,
                                           (const unsigned char *)tag.bytes,
                                           16,
                                           ciphertext.length > 0 ? (const unsigned char *)ciphertext.bytes : NULL,
                                           ciphertext.length > 0 ? (unsigned char *)outBuf.mutableBytes : NULL);
        if (ret == 0) {
            plaintext = outBuf;
        }
    }

    mbedtls_gcm_free(&gcm);
    return plaintext;
}

+ (NSString *)base64Encode:(NSData *)data {
    if (data.length == 0) return @"";
    size_t olen = 0;
    mbedtls_base64_encode(NULL, 0, &olen, (const unsigned char *)data.bytes, data.length);
    NSMutableData *buf = [NSMutableData dataWithLength:olen + 1];
    if (mbedtls_base64_encode((unsigned char *)buf.mutableBytes, buf.length, &olen,
                              (const unsigned char *)data.bytes, data.length) != 0) {
        return @"";
    }
    return [[NSString alloc] initWithBytes:buf.bytes length:olen encoding:NSUTF8StringEncoding];
}

+ (NSData *)base64Decode:(NSString *)string {
    if (string.length == 0) return [NSData data];
    NSData *raw = [string dataUsingEncoding:NSUTF8StringEncoding];
    size_t olen = 0;
    int ret = mbedtls_base64_decode(NULL, 0, &olen, (const unsigned char *)raw.bytes, raw.length);
    if (ret != MBEDTLS_ERR_BASE64_BUFFER_TOO_SMALL && ret != 0) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:olen];
    if (mbedtls_base64_decode((unsigned char *)out.mutableBytes, out.length, &olen,
                              (const unsigned char *)raw.bytes, raw.length) != 0) {
        return nil;
    }
    [out setLength:olen];
    return out;
}

+ (NSString *)base64URLEncode:(NSData *)data {
    NSString *b64 = [self base64Encode:data];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    b64 = [b64 stringByReplacingOccurrencesOfString:@"=" withString:@""];
    return b64;
}

+ (NSData *)base64URLDecode:(NSString *)string {
    if (!string) return nil;
    NSMutableString *s = [string mutableCopy];
    [s replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, s.length)];
    NSUInteger rem = s.length % 4;
    if (rem > 0) {
        for (NSUInteger i = 0; i < (4 - rem); i++) [s appendString:@"="];
    }
    return [self base64Decode:s];
}

+ (NSString *)hexEncode:(NSData *)data {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

@end
