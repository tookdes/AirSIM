#import "ASKeychainStore.h"
#import <Security/Security.h>
#import "ASPrivateFile.h"

static NSString *ASFallbackStorePath(void) {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
    NSString *dir = paths.count > 0 ? paths[0] : NSTemporaryDirectory();
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@".airsim_credentials.plist"];
}

static NSMutableDictionary *ASLoadFallbackDict(void) {
    NSString *path = ASFallbackStorePath();
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (!raw) return [[NSFileManager defaultManager] fileExistsAtPath:path] ? nil : [NSMutableDictionary dictionary];
    id obj = [NSPropertyListSerialization propertyListWithData:raw
                                                       options:NSPropertyListMutableContainersAndLeaves
                                                        format:NULL
                                                         error:NULL];
    if ([obj isKindOfClass:[NSMutableDictionary class]]) return (NSMutableDictionary *)obj;
    return nil;
}

static BOOL ASSaveFallbackDict(NSDictionary *dict) {
    if (!dict) return NO;
    NSString *path = ASFallbackStorePath();
    NSData *raw = [NSPropertyListSerialization dataWithPropertyList:dict
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                            options:0
                                                              error:NULL];
    return ASWritePrivateFile(raw, path);
}

@implementation ASKeychainStore

+ (NSString *)fallbackKeyForService:(NSString *)service account:(NSString *)account {
    return [NSString stringWithFormat:@"%@::%@", service ?: @"", account ?: @""];
}

+ (BOOL)saveData:(NSData *)data service:(NSString *)service account:(NSString *)account {
    if (!data || service.length == 0 || account.length == 0) return NO;

    NSDictionary *baseQuery = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account
    };
    NSMutableDictionary *addQuery = [baseQuery mutableCopy];
    addQuery[(__bridge id)kSecValueData] = data;
    addQuery[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;

    @synchronized(self) {
        OSStatus status = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
        if (status == errSecDuplicateItem) {
            NSDictionary *attributes = @{(__bridge id)kSecValueData:data};
            status = SecItemUpdate((__bridge CFDictionaryRef)baseQuery, (__bridge CFDictionaryRef)attributes);
        }
        // Keep the jailbreak fallback, but never overwrite an unreadable store.
        NSMutableDictionary *dict = ASLoadFallbackDict();
        dict[[self fallbackKeyForService:service account:account]] = data;
        BOOL fallbackOK = ASSaveFallbackDict(dict);
        if (status != errSecSuccess && !fallbackOK) return NO;
        return [[self loadDataForService:service account:account] isEqual:data];
    }
}

+ (NSData *)loadDataForService:(NSString *)service account:(NSString *)account {
    if (service.length == 0 || account.length == 0) return nil;

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: (id)kCFBooleanTrue,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecSuccess && result != NULL) {
        NSData *data = CFBridgingRelease(result);
        if ([data isKindOfClass:[NSData class]]) return data;
    }

    @synchronized(self) {
        NSDictionary *dict = ASLoadFallbackDict();
        id val = dict[[self fallbackKeyForService:service account:account]];
        return [val isKindOfClass:[NSData class]] ? (NSData *)val : nil;
    }
}

+ (void)deleteForService:(NSString *)service account:(NSString *)account {
    if (service.length == 0 || account.length == 0) return;

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecAttrAccount: account
    };
    SecItemDelete((__bridge CFDictionaryRef)query);

    @synchronized(self) {
        NSMutableDictionary *dict = ASLoadFallbackDict();
        [dict removeObjectForKey:[self fallbackKeyForService:service account:account]];
        ASSaveFallbackDict(dict);
    }
}

+ (NSArray *)allAccountsForService:(NSString *)service {
    if (service.length == 0) return @[];
    NSMutableSet *accounts = [NSMutableSet set];

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: service,
        (__bridge id)kSecReturnAttributes: (id)kCFBooleanTrue,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll
    };
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) == errSecSuccess && result != NULL) {
        NSArray *items = CFBridgingRelease(result);
        if ([items isKindOfClass:[NSArray class]]) {
            for (NSDictionary *item in items) {
                NSString *acct = item[(__bridge id)kSecAttrAccount];
                if ([acct isKindOfClass:[NSString class]] && acct.length > 0) {
                    [accounts addObject:acct];
                }
            }
        }
    }

    @synchronized(self) {
        NSDictionary *dict = ASLoadFallbackDict();
        NSString *prefix = [service stringByAppendingString:@"::"];
        for (NSString *key in dict.allKeys) {
            if ([key hasPrefix:prefix]) {
                [accounts addObject:[key substringFromIndex:prefix.length]];
            }
        }
    }
    return [accounts allObjects];
}

@end
