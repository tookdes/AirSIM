#import <Foundation/Foundation.h>

/// Keychain wrapper with automatic 0600 sandbox file fallback for jailbroken iOS 6
/// devices where securityd may return errSecParam / -25300 / -34018.
@interface ASKeychainStore : NSObject

+ (BOOL)saveData:(NSData *)data service:(NSString *)service account:(NSString *)account;
+ (NSData *)loadDataForService:(NSString *)service account:(NSString *)account;
+ (void)deleteForService:(NSString *)service account:(NSString *)account;
+ (NSArray *)allAccountsForService:(NSString *)service;

@end
