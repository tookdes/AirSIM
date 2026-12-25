#import <Foundation/Foundation.h>

@interface ASContactStore : NSObject

+ (instancetype)sharedStore;
- (void)refreshContactsWithCompletion:(void (^)(BOOL granted))completion;
- (NSString *)displayNameForNumber:(NSString *)phoneNumber;

@end
