#import <Foundation/Foundation.h>

@interface ASCrypto : NSObject

+ (NSData *)randomBytes:(NSUInteger)length;
+ (NSString *)randomUUIDString;

+ (NSData *)sha256:(NSData *)data;
+ (NSString *)sha256Hex:(NSData *)data;
+ (NSData *)hmacSHA256:(NSData *)data key:(NSData *)key;
+ (BOOL)constantTimeEqual:(NSData *)a to:(NSData *)b;

+ (NSData *)hkdfSHA256WithIKM:(NSData *)ikm
                         salt:(NSData *)salt
                         info:(NSData *)info
                       length:(NSUInteger)length;

+ (BOOL)generateX25519KeyPairPublicKey:(NSData **)outPublicKey
                            privateKey:(NSData **)outPrivateKey;

+ (NSData *)x25519SharedSecretWithPrivateKey:(NSData *)privateKey
                               peerPublicKey:(NSData *)peerPublicKey;

+ (NSData *)aes256GCMSealPlaintext:(NSData *)plaintext
                               key:(NSData *)key
                             nonce:(NSData *)nonce
                               aad:(NSData *)aad
                            outTag:(NSData **)outTag;

+ (NSData *)aes256GCMOpenCiphertext:(NSData *)ciphertext
                                key:(NSData *)key
                              nonce:(NSData *)nonce
                                aad:(NSData *)aad
                                tag:(NSData *)tag;

+ (NSString *)base64Encode:(NSData *)data;
+ (NSData *)base64Decode:(NSString *)string;
+ (NSString *)base64URLEncode:(NSData *)data;
+ (NSData *)base64URLDecode:(NSString *)string;

+ (NSString *)hexEncode:(NSData *)data;

@end
