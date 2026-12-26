#import "ASPrivateFile.h"
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <stdio.h>

BOOL ASWritePrivateFile(NSData *data, NSString *path) {
    if (!data || !path.length) return NO;
    NSString *temp = [path stringByAppendingFormat:@".%@.tmp", [[NSUUID UUID] UUIDString]];
    int fd = open(temp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return NO;
    const uint8_t *bytes = data.bytes;
    NSUInteger offset = 0;
    while (offset < data.length) {
        ssize_t n = write(fd, bytes + offset, data.length - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        offset += (NSUInteger)n;
    }
    BOOL ok = offset == data.length && fsync(fd) == 0;
    if (close(fd) != 0) ok = NO;
    if (ok && rename(temp.fileSystemRepresentation, path.fileSystemRepresentation) == 0) return YES;
    unlink(temp.fileSystemRepresentation);
    return NO;
}
