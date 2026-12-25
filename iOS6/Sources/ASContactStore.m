#import "ASContactStore.h"
#import <AddressBook/AddressBook.h>

@interface ASContactStore () {
    NSMutableDictionary *_phoneToName;
}
@end

@implementation ASContactStore

+ (instancetype)sharedStore {
    static ASContactStore *s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s = [[ASContactStore alloc] init];
    });
    return s;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _phoneToName = [NSMutableDictionary dictionary];
    }
    return self;
}

+ (NSString *)normalizeNumber:(NSString *)raw {
    if (raw.length == 0) return @"";
    NSMutableString *digits = [NSMutableString stringWithCapacity:raw.length];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar c = [raw characterAtIndex:i];
        if (c >= '0' && c <= '9') {
            [digits appendFormat:@"%C", c];
        }
    }
    if (digits.length > 11) {
        return [digits substringFromIndex:digits.length - 11];
    }
    return digits;
}

- (void)refreshContactsWithCompletion:(void (^)(BOOL granted))completion {
    CFErrorRef err = NULL;
    ABAddressBookRef ab = ABAddressBookCreateWithOptions(NULL, &err);
    if (!ab) {
        if (err) CFRelease(err);
        if (completion) completion(NO);
        return;
    }

    ABAuthorizationStatus status = ABAddressBookGetAuthorizationStatus();
    if (status == kABAuthorizationStatusNotDetermined) {
        ABAddressBookRequestAccessWithCompletion(ab, ^(bool granted, CFErrorRef error) {
            if (granted) {
                [self loadAllFromAddressBook:ab];
            }
            CFRelease(ab);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(granted ? YES : NO);
            });
        });
    } else if (status == kABAuthorizationStatusAuthorized) {
        [self loadAllFromAddressBook:ab];
        CFRelease(ab);
        if (completion) completion(YES);
    } else {
        CFRelease(ab);
        if (completion) completion(NO);
    }
}

- (void)loadAllFromAddressBook:(ABAddressBookRef)ab {
    CFArrayRef people = ABAddressBookCopyArrayOfAllPeople(ab);
    if (!people) return;

    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    CFIndex count = CFArrayGetCount(people);
    for (CFIndex i = 0; i < count; i++) {
        ABRecordRef person = CFArrayGetValueAtIndex(people, i);
        NSString *name = CFBridgingRelease(ABRecordCopyCompositeName(person));
        if (name.length == 0) continue;

        ABMultiValueRef phones = ABRecordCopyValue(person, kABPersonPhoneProperty);
        if (!phones) continue;
        CFIndex phoneCount = ABMultiValueGetCount(phones);
        for (CFIndex j = 0; j < phoneCount; j++) {
            NSString *phone = CFBridgingRelease(ABMultiValueCopyValueAtIndex(phones, j));
            NSString *norm = [ASContactStore normalizeNumber:phone];
            if (norm.length >= 4) {
                map[norm] = name;
            }
        }
        CFRelease(phones);
    }
    CFRelease(people);

    @synchronized(_phoneToName) {
        [_phoneToName setDictionary:map];
    }
}

- (NSString *)displayNameForNumber:(NSString *)phoneNumber {
    if (phoneNumber.length == 0) return @"未知号码";
    NSString *norm = [ASContactStore normalizeNumber:phoneNumber];
    if (norm.length == 0) return phoneNumber;
    @synchronized(_phoneToName) {
        NSString *name = _phoneToName[norm];
        if (name.length > 0) return name;
    }
    return phoneNumber;
}

@end
