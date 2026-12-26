#import <Foundation/Foundation.h>

// Publish only complete files. The temporary file must be private from the
// moment it is created, including outside a sandbox on jailbroken devices.
BOOL ASWritePrivateFile(NSData *data, NSString *path);
