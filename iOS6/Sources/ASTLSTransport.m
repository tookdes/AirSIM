#import "ASTLSTransport.h"
#import "ASCrypto.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/socket.h>
#import <sys/types.h>
#import <sys/select.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <netdb.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

#import "mbedtls/ssl.h"
#import "mbedtls/net_sockets.h"
#import "mbedtls/x509_crt.h"
#import "mbedtls/ctr_drbg.h"
#import "mbedtls/entropy.h"
#import "mbedtls/error.h"

static NSString *const ASTLSErrorDomain = @"com.airsim.ios6.tls";

static NSError *ASMakeError(NSInteger code, NSString *desc) {
    return [NSError errorWithDomain:ASTLSErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: desc ?: @"网络错误"}];
}

static int as_tls_rng(void *ctx, unsigned char *output, size_t len) {
    (void)ctx;
    if (len == 0) return 0;
    if (SecRandomCopyBytes(kSecRandomDefault, len, output) != errSecSuccess) {
        arc4random_buf(output, len);
    }
    return 0;
}

static mbedtls_x509_crt gSharedCAChain;
static BOOL gSharedCALoaded = NO;

static mbedtls_x509_crt *ASSharedCAChain(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mbedtls_x509_crt_init(&gSharedCAChain);
        NSString *caPath = [[NSBundle mainBundle] pathForResource:@"cacert" ofType:@"pem"];
        if (caPath.length > 0) {
            int ret = mbedtls_x509_crt_parse_file(&gSharedCAChain, [caPath fileSystemRepresentation]);
            gSharedCALoaded = (ret >= 0);
        }
    });
    return gSharedCALoaded ? &gSharedCAChain : NULL;
}

@implementation ASHTTPResponse
@end

#pragma mark - ASTLSStream

@interface ASTLSStream () {
    int _fd;
    BOOL _usesTLS;
    BOOL _connected;
    mbedtls_ssl_context _ssl;
    mbedtls_ssl_config _conf;
    BOOL _sslInitialized;
}
- (void)interrupt;
@end

static int as_bio_send(void *ctx, const unsigned char *buf, size_t len) {
    int fd = *(int *)ctx;
    if (fd < 0) return MBEDTLS_ERR_NET_INVALID_CONTEXT;
    ssize_t ret = send(fd, buf, len, 0);
    if (ret < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            return MBEDTLS_ERR_SSL_WANT_WRITE;
        }
        return MBEDTLS_ERR_NET_SEND_FAILED;
    }
    return (int)ret;
}

static int as_bio_recv(void *ctx, unsigned char *buf, size_t len) {
    int fd = *(int *)ctx;
    if (fd < 0) return MBEDTLS_ERR_NET_INVALID_CONTEXT;
    ssize_t ret = recv(fd, buf, len, 0);
    if (ret < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            return MBEDTLS_ERR_SSL_WANT_READ;
        }
        return MBEDTLS_ERR_NET_RECV_FAILED;
    }
    return (int)ret;
}

static int as_bio_recv_timeout(void *ctx, unsigned char *buf, size_t len, uint32_t timeout_ms) {
    int fd = *(int *)ctx;
    if (fd < 0) return MBEDTLS_ERR_NET_INVALID_CONTEXT;
    if (timeout_ms > 0) {
        fd_set readfds;
        FD_ZERO(&readfds);
        FD_SET(fd, &readfds);
        struct timeval tv;
        tv.tv_sec = timeout_ms / 1000;
        tv.tv_usec = (timeout_ms % 1000) * 1000;
        int sel = select(fd + 1, &readfds, NULL, NULL, &tv);
        if (sel == 0) return MBEDTLS_ERR_SSL_TIMEOUT;
        if (sel < 0) {
            if (errno == EINTR) return MBEDTLS_ERR_SSL_WANT_READ;
            return MBEDTLS_ERR_NET_RECV_FAILED;
        }
    }
    return as_bio_recv(ctx, buf, len);
}

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

@implementation ASTLSStream

- (instancetype)init {
    self = [super init];
    if (self) {
        _fd = -1;
    }
    return self;
}

- (void)dealloc {
    [self close];
}

- (BOOL)isConnected {
    return _connected && _fd >= 0;
}

- (BOOL)usesTLS {
    return _usesTLS;
}

- (BOOL)connectToHost:(NSString *)host
                 port:(uint16_t)port
               useTLS:(BOOL)useTLS
              timeout:(NSTimeInterval)timeout
                error:(NSError **)error {
    [self close];
    if (host.length == 0 || port == 0) {
        if (error) *error = ASMakeError(-1, @"无效的主机地址或端口");
        return NO;
    }

    struct addrinfo hints, *res = NULL, *p = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%u", (unsigned)port);

    int gai = getaddrinfo([host UTF8String], portStr, &hints, &res);
    if (gai != 0 || !res) {
        if (error) *error = ASMakeError(gai, [NSString stringWithFormat:@"DNS 解析失败: %s", gai_strerror(gai)]);
        return NO;
    }

    int sock = -1;
    int lastErr = 0;
    for (p = res; p != NULL; p = p->ai_next) {
        sock = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (sock < 0) {
            lastErr = errno;
            continue;
        }
        if (sock >= FD_SETSIZE) {
            close(sock);
            sock = -1;
            lastErr = EMFILE;
            continue;
        }
        int one = 1;
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        setsockopt(sock, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));

        // Non-blocking connect with timeout
        int flags = fcntl(sock, F_GETFL, 0);
        fcntl(sock, F_SETFL, flags | O_NONBLOCK);

        int c = connect(sock, p->ai_addr, p->ai_addrlen);
        if (c < 0 && errno != EINPROGRESS) {
            lastErr = errno;
            close(sock);
            sock = -1;
            continue;
        }
        if (c < 0) {
            fd_set wfds;
            FD_ZERO(&wfds);
            FD_SET(sock, &wfds);
            struct timeval tv;
            NSTimeInterval t = timeout > 0 ? timeout : 8.0;
            tv.tv_sec = (long)t;
            tv.tv_usec = (int)((t - (long)t) * 1000000.0);
            int sel = select(sock + 1, NULL, &wfds, NULL, &tv);
            if (sel <= 0) {
                lastErr = (sel == 0) ? ETIMEDOUT : errno;
                close(sock);
                sock = -1;
                continue;
            }
            int so_err = 0;
            socklen_t len = sizeof(so_err);
            getsockopt(sock, SOL_SOCKET, SO_ERROR, &so_err, &len);
            if (so_err != 0) {
                lastErr = so_err;
                close(sock);
                sock = -1;
                continue;
            }
        }
        // Restore blocking mode with send/recv timeout
        fcntl(sock, F_SETFL, flags);
        struct timeval iotv;
        NSTimeInterval t = timeout > 0 ? timeout : 8.0;
        iotv.tv_sec = (long)t;
        iotv.tv_usec = (int)((t - (long)t) * 1000000.0);
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &iotv, sizeof(iotv));
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &iotv, sizeof(iotv));
        break;
    }
    freeaddrinfo(res);

    if (sock < 0) {
        if (error) *error = ASMakeError(lastErr, [NSString stringWithFormat:@"TCP 连接失败 (%s)", strerror(lastErr ?: ETIMEDOUT)]);
        return NO;
    }

    _fd = sock;
    _usesTLS = useTLS;

    if (useTLS) {
        mbedtls_ssl_init(&_ssl);
        mbedtls_ssl_config_init(&_conf);
        _sslInitialized = YES;

        int ret = mbedtls_ssl_config_defaults(&_conf,
                                              MBEDTLS_SSL_IS_CLIENT,
                                              MBEDTLS_SSL_TRANSPORT_STREAM,
                                              MBEDTLS_SSL_PRESET_DEFAULT);
        if (ret != 0) {
            [self close];
            if (error) *error = ASMakeError(ret, @"TLS 配置初始化失败");
            return NO;
        }

        mbedtls_x509_crt *ca = ASSharedCAChain();
        if (ca) {
            mbedtls_ssl_conf_ca_chain(&_conf, ca, NULL);
            mbedtls_ssl_conf_authmode(&_conf, MBEDTLS_SSL_VERIFY_REQUIRED);
        } else {
            [self close];
            if (error) *error = ASMakeError(-3, @"缺少 TLS 信任证书");
            return NO;
        }
        mbedtls_ssl_conf_min_version(&_conf, MBEDTLS_SSL_MAJOR_VERSION_3, MBEDTLS_SSL_MINOR_VERSION_3);
        mbedtls_ssl_conf_rng(&_conf, as_tls_rng, NULL);
        mbedtls_ssl_conf_read_timeout(&_conf, (uint32_t)((timeout > 0 ? timeout : 10.0) * 1000.0));

        ret = mbedtls_ssl_setup(&_ssl, &_conf);
        if (ret != 0) {
            [self close];
            if (error) *error = ASMakeError(ret, @"TLS 上下文创建失败");
            return NO;
        }
        ret = mbedtls_ssl_set_hostname(&_ssl, [host UTF8String]);
        if (ret != 0) {
            [self close];
            if (error) *error = ASMakeError(ret, @"TLS 主机名设置失败");
            return NO;
        }
        mbedtls_ssl_set_bio(&_ssl, &_fd, as_bio_send, as_bio_recv, as_bio_recv_timeout);

        NSTimeInterval deadline = [NSProcessInfo processInfo].systemUptime + (timeout > 0 ? timeout : 10.0);
        while ((ret = mbedtls_ssl_handshake(&_ssl)) != 0) {
            if ([NSProcessInfo processInfo].systemUptime >= deadline) ret = MBEDTLS_ERR_SSL_TIMEOUT;
            if (ret != MBEDTLS_ERR_SSL_WANT_READ && ret != MBEDTLS_ERR_SSL_WANT_WRITE) {
                char errBuf[128];
                mbedtls_strerror(ret, errBuf, sizeof(errBuf));
                [self close];
                if (error) *error = ASMakeError(ret, [NSString stringWithFormat:@"TLS 握手失败: %s", errBuf]);
                return NO;
            }
        }
    }

    _connected = YES;
    return YES;
}

- (NSInteger)writeBytes:(const void *)bytes length:(NSUInteger)length error:(NSError **)error {
    if (!self.isConnected || length == 0) return 0;
    if (_usesTLS) {
        int ret = mbedtls_ssl_write(&_ssl, (const unsigned char *)bytes, length);
        if (ret < 0) {
            if (error) *error = ASMakeError(ret, @"TLS 写入失败");
            return -1;
        }
        return ret;
    } else {
        ssize_t ret = send(_fd, bytes, length, 0);
        if (ret < 0) {
            if (error) *error = ASMakeError(errno, [NSString stringWithFormat:@"TCP 写入失败 (%s)", strerror(errno)]);
            return -1;
        }
        return ret;
    }
}

- (BOOL)writeAllData:(NSData *)data error:(NSError **)error {
    const uint8_t *ptr = (const uint8_t *)data.bytes;
    NSUInteger remaining = data.length;
    while (remaining > 0) {
        NSInteger written = [self writeBytes:ptr length:remaining error:error];
        if (written <= 0) return NO;
        ptr += written;
        remaining -= (NSUInteger)written;
    }
    return YES;
}

- (NSInteger)waitForInput:(NSTimeInterval)timeout {
    if (!self.isConnected || _fd >= FD_SETSIZE || timeout < 0) return -1;
    if (_usesTLS) {
        @synchronized (self) {
            if (mbedtls_ssl_check_pending(&_ssl)) return 1;
        }
    }
    fd_set readable;
    FD_ZERO(&readable);
    FD_SET(_fd, &readable);
    struct timeval tv;
    tv.tv_sec = (long)timeout;
    tv.tv_usec = (int)((timeout - tv.tv_sec) * 1000000.0);
    int ready = select(_fd + 1, &readable, NULL, NULL, &tv);
    return (ready < 0 && errno == EINTR) ? 0 : ready;
}

- (NSInteger)readBytes:(void *)buffer maxLength:(NSUInteger)maxLength timeout:(NSTimeInterval)timeout error:(NSError **)error {
    if (!self.isConnected || maxLength == 0) return -1;
    if (_usesTLS) {
        if (timeout > 0) {
            mbedtls_ssl_conf_read_timeout(&_conf, MAX(1U, (uint32_t)(timeout * 1000.0)));
        }
        int ret = mbedtls_ssl_read(&_ssl, (unsigned char *)buffer, maxLength);
        if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) return 0;
        if (ret < 0) {
            if (error) *error = ASMakeError(ret, ret == MBEDTLS_ERR_SSL_TIMEOUT ? @"TLS 读取超时" : @"TLS 读取失败");
            return -1;
        }
        return ret;
    } else {
        if (timeout > 0) {
            fd_set rfds;
            FD_ZERO(&rfds);
            FD_SET(_fd, &rfds);
            struct timeval tv;
            tv.tv_sec = (long)timeout;
            tv.tv_usec = (int)((timeout - (long)timeout) * 1000000.0);
            int sel = select(_fd + 1, &rfds, NULL, NULL, &tv);
            if (sel == 0) {
                if (error) *error = ASMakeError(ETIMEDOUT, @"TCP 读取超时");
                return -1;
            }
            if (sel < 0) {
                if (error) *error = ASMakeError(errno, @"TCP 读取中断");
                return -1;
            }
        }
        ssize_t ret = recv(_fd, buffer, maxLength, 0);
        if (ret < 0) {
            if (error) *error = ASMakeError(errno, [NSString stringWithFormat:@"TCP 读取失败 (%s)", strerror(errno)]);
            return -1;
        }
        return ret;
    }
}

- (void)interrupt {
    // Wake up a blocked reader without freeing its TLS context underneath it.
    if (_fd >= 0) shutdown(_fd, SHUT_RDWR);
}

- (void)close {
    _connected = NO;
    if (_sslInitialized) {
        if (_fd >= 0) {
            mbedtls_ssl_close_notify(&_ssl);
        }
        mbedtls_ssl_free(&_ssl);
        mbedtls_ssl_config_free(&_conf);
        _sslInitialized = NO;
    }
    if (_fd >= 0) {
        shutdown(_fd, SHUT_RDWR);
        close(_fd);
        _fd = -1;
    }
}

@end

#pragma mark - ASTLSHTTPClient

@implementation ASTLSHTTPClient

+ (ASHTTPResponse *)sendMethod:(NSString *)method
                           url:(NSString *)urlString
                       headers:(NSDictionary *)headers
                          body:(NSData *)body
                       timeout:(NSTimeInterval)timeout
                         error:(NSError **)error {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !url.host) {
        if (error) *error = ASMakeError(-2, @"无效的 URL");
        return nil;
    }
    BOOL useTLS = [[url.scheme lowercaseString] isEqualToString:@"https"];
    if (!useTLS || url.user || url.password || url.fragment || (url.port && (url.port.integerValue < 1 || url.port.integerValue > 65535))) {
        if (error) *error = ASMakeError(-2, @"云中继需要有效的 HTTPS 地址");
        return nil;
    }
    uint16_t port = url.port ? (uint16_t)[url.port unsignedIntValue] : 443;
    NSString *path = url.path.length > 0 ? url.path : @"/";
    if (url.query.length > 0) {
        path = [NSString stringWithFormat:@"%@?%@", path, url.query];
    }
    return [self sendMethod:method host:url.host port:port useTLS:useTLS path:path headers:headers body:body timeout:timeout error:error];
}

+ (ASHTTPResponse *)sendMethod:(NSString *)method
                          host:(NSString *)host
                          port:(uint16_t)port
                        useTLS:(BOOL)useTLS
                          path:(NSString *)path
                       headers:(NSDictionary *)headers
                          body:(NSData *)body
                       timeout:(NSTimeInterval)timeout
                         error:(NSError **)error {
    NSCharacterSet *invalid = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    if (!host.length || [host rangeOfCharacterFromSet:invalid].location != NSNotFound ||
        !path.length || [path rangeOfCharacterFromSet:invalid].location != NSNotFound) {
        if (error) *error = ASMakeError(-2, @"HTTP 地址无效");
        return nil;
    }
    ASTLSStream *stream = [[ASTLSStream alloc] init];
    if (![stream connectToHost:host port:port useTLS:useTLS timeout:timeout error:error]) {
        return nil;
    }

    NSString *reqPath = path.length > 0 ? path : @"/";
    if (![reqPath hasPrefix:@"/"]) reqPath = [@"/" stringByAppendingString:reqPath];

    NSString *hostHeader = ((useTLS && port == 443) || (!useTLS && port == 80))
        ? host
        : [NSString stringWithFormat:@"%@:%u", host, (unsigned)port];

    NSMutableString *req = [NSMutableString stringWithFormat:@"%@ %@ HTTP/1.1\r\n", method ?: @"GET", reqPath];
    [req appendFormat:@"Host: %@\r\n", hostHeader];
    [req appendString:@"Connection: close\r\n"];
    [req appendString:@"User-Agent: AirSIM-iOS6/1.0\r\n"];

    BOOL hasContentLength = NO;
    for (NSString *k in headers) {
        if ([[k lowercaseString] isEqualToString:@"content-length"]) hasContentLength = YES;
        [req appendFormat:@"%@: %@\r\n", k, headers[k]];
    }
    if (!hasContentLength && body.length > 0) {
        [req appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
    }
    [req appendString:@"\r\n"];

    NSMutableData *wire = [[req dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    if (body.length > 0) [wire appendData:body];

    if (![stream writeAllData:wire error:error]) {
        [stream close];
        return nil;
    }

    NSMutableData *received = [NSMutableData data];
    uint8_t buf[4096];
    NSTimeInterval deadline = [NSProcessInfo processInfo].systemUptime + (timeout > 0 ? timeout : 10);
    NSError *failure = nil;
    while (YES) {
        NSTimeInterval left = deadline - [NSProcessInfo processInfo].systemUptime;
        if (left <= 0) { failure = ASMakeError(-3, @"HTTP 响应超时"); break; }
        NSInteger n = [stream readBytes:buf maxLength:sizeof(buf) timeout:left error:&failure];
        if (n <= 0) {
            if (n < 0 && !failure) failure = ASMakeError(-3, @"读取 HTTP 响应失败");
            break;
        }
        [received appendBytes:buf length:(NSUInteger)n];
        if (received.length > 8 * 1024 * 1024) {
            [stream close];
            if (error) *error = ASMakeError(-3, @"HTTP 响应过大");
            return nil;
        }
    }
    [stream close];
    return [self parseResponse:received readError:failure error:error];
}

+ (ASHTTPResponse *)parseResponse:(NSData *)received readError:(NSError *)failure error:(NSError **)error {

    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange sepRange = [received rangeOfData:sep options:0 range:NSMakeRange(0, received.length)];
    if (sepRange.location == NSNotFound || sepRange.location > 65536) {
        if (error) *error = failure ?: ASMakeError(-4, @"无效的 HTTP 响应头");
        return nil;
    }

    NSString *headerStr = [[NSString alloc] initWithData:[received subdataWithRange:NSMakeRange(0, sepRange.location)]
                                                encoding:NSUTF8StringEncoding];
    NSArray *lines = [headerStr componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) {
        if (error) *error = ASMakeError(-4, @"HTTP 状态行为空");
        return nil;
    }
    NSArray *statusParts = [lines[0] componentsSeparatedByString:@" "];
    NSInteger statusCode = statusParts.count >= 2 ? [statusParts[1] integerValue] : 0;

    if (statusCode < 100 || statusCode > 599 || ![statusParts[1] isEqual:@(statusCode).stringValue] ||
        !([statusParts[0] isEqual:@"HTTP/1.1"] || [statusParts[0] isEqual:@"HTTP/1.0"])) {
        if (error) *error = ASMakeError(-4, @"无效的 HTTP 状态");
        return nil;
    }
    NSMutableDictionary *respHeaders = [NSMutableDictionary dictionary];
    BOOL isChunked = NO;
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSRange colon = [lines[i] rangeOfString:@":"];
        if (colon.location != NSNotFound) {
            NSString *k = [[lines[i] substringToIndex:colon.location] lowercaseString];
            NSString *v = [[lines[i] substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (([k isEqual:@"content-length"] || [k isEqual:@"transfer-encoding"]) && respHeaders[k]) {
                if (error) *error = ASMakeError(-4, @"HTTP 长度标头重复");
                return nil;
            }
            respHeaders[k] = v;
            if ([k isEqual:@"transfer-encoding"]) isChunked = [[v lowercaseString] isEqual:@"chunked"];
        }
    }

    NSUInteger bodyStart = sepRange.location + sepRange.length;
    NSData *rawBody = [received subdataWithRange:NSMakeRange(bodyStart, received.length - bodyStart)];
    NSData *finalBody = isChunked ? [self decodeChunkedBody:rawBody] : rawBody;

    NSString *length = respHeaders[@"content-length"];
    if (!finalBody || (respHeaders[@"transfer-encoding"] && (!isChunked || length)) ||
        (length && ![length isEqual:@(rawBody.length).stringValue]) || (!length && !isChunked && failure)) {
        if (error) *error = failure ?: ASMakeError(-4, @"HTTP 响应不完整或长度无效");
        return nil;
    }
    ASHTTPResponse *resp = [[ASHTTPResponse alloc] init];
    resp.statusCode = statusCode;
    resp.headers = respHeaders;
    resp.body = finalBody ?: [NSData data];
    return resp;
}

+ (NSData *)decodeChunkedBody:(NSData *)raw {
    NSMutableData *out = [NSMutableData data];
    const uint8_t *bytes = (const uint8_t *)raw.bytes;
    NSUInteger len = raw.length;
    NSUInteger pos = 0;

    while (pos < len) {
        NSUInteger lineEnd = pos;
        while (lineEnd + 1 < len && !(bytes[lineEnd] == '\r' && bytes[lineEnd + 1] == '\n')) {
            lineEnd++;
        }
        if (lineEnd + 1 >= len || lineEnd - pos > 1024) return nil;
        NSUInteger chunkSize = 0, digits = 0;
        while (pos < lineEnd && bytes[pos] != ';') {
            uint8_t c = bytes[pos++];
            unsigned d = c >= '0' && c <= '9' ? c - '0' :
                (c >= 'a' && c <= 'f' ? c - 'a' + 10 : (c >= 'A' && c <= 'F' ? c - 'A' + 10 : 16));
            if (d >= 16 || chunkSize > (NSUIntegerMax - d) / 16) return nil;
            chunkSize = chunkSize * 16 + d;
            digits++;
        }
        if (!digits) return nil;
        pos = lineEnd + 2;
        if (chunkSize == 0) {
            // Skip optional trailers, requiring a final empty line.
            while (pos + 1 < len) {
                if (bytes[pos] == '\r' && bytes[pos + 1] == '\n') return pos + 2 == len ? out : nil;
                while (pos + 1 < len && !(bytes[pos] == '\r' && bytes[pos + 1] == '\n')) pos++;
                pos += 2;
            }
            return nil;
        }
        if (len - pos < 2 || chunkSize > len - pos - 2 || bytes[pos + chunkSize] != '\r' || bytes[pos + chunkSize + 1] != '\n') return nil;
        [out appendBytes:bytes + pos length:chunkSize];
        pos += chunkSize + 2;
    }
    return nil;
}

@end

#pragma mark - ASWebSocketClient

@interface ASWebSocketClient () {
    ASTLSStream *_stream;
    dispatch_queue_t _readQueue;
    BOOL _connected;
    BOOL _closed;
}
@end

@implementation ASWebSocketClient

- (instancetype)init {
    self = [super init];
    if (self) {
        _readQueue = dispatch_queue_create("com.airsim.ios6.ws.read", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc {
    [self close];
}

- (BOOL)isConnected {
    @synchronized (self) { return _connected && !_closed; }
}

+ (BOOL)validUpgrade:(NSString *)header key:(NSString *)key {
    NSArray *lines = [header componentsSeparatedByString:@"\r\n"];
    if (!lines.count || ![lines[0] hasPrefix:@"HTTP/1.1 101 "] || ![header hasSuffix:@"\r\n\r\n"]) return NO;
    NSString *magic = [key stringByAppendingString:@"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"];
    NSData *input = [magic dataUsingEncoding:NSASCIIStringEncoding];
    uint8_t digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(input.bytes, (CC_LONG)input.length, digest);
    NSString *expected = [ASCrypto base64Encode:[NSData dataWithBytes:digest length:sizeof(digest)]];
    BOOL websocket = NO, upgrade = NO, accepted = NO;
    for (NSString *line in lines) {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[line substringToIndex:colon.location] lowercaseString];
        NSString *value = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if ([name isEqual:@"upgrade"]) websocket = [value.lowercaseString isEqual:@"websocket"];
        if ([name isEqual:@"connection"]) {
            for (NSString *token in [value.lowercaseString componentsSeparatedByString:@","]) {
                if ([[token stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] isEqual:@"upgrade"]) upgrade = YES;
            }
        }
        if ([name isEqual:@"sec-websocket-accept"]) {
            if (accepted || ![value isEqual:expected]) return NO;
            accepted = YES;
        }
    }
    return websocket && upgrade && accepted;
}

- (BOOL)connectToURL:(NSString *)urlString timeout:(NSTimeInterval)timeout error:(NSError **)error {
    // A socket belongs to exactly one call. Never reuse its TLS context.
    @synchronized (self) {
        if (_stream || _closed) {
            if (error) *error = ASMakeError(-10, @"WebSocket 会话已使用");
            return NO;
        }
        _stream = [[ASTLSStream alloc] init];
    }
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url || !url.host) {
        if (error) *error = ASMakeError(-10, @"无效的 WebSocket URL");
        return NO;
    }
    NSString *scheme = [url.scheme lowercaseString];
    BOOL useTLS = [scheme isEqualToString:@"wss"] || [scheme isEqualToString:@"https"];
    if (!useTLS || url.user || url.password || url.fragment || (url.port && (url.port.integerValue <= 0 || url.port.integerValue > 65535))) {
        if (error) *error = ASMakeError(-10, @"无效的安全 WebSocket 地址");
        return NO;
    }
    uint16_t port = url.port ? (uint16_t)[url.port unsignedIntValue] : 443;
    NSString *path = url.path.length > 0 ? url.path : @"/";
    if (url.query.length > 0) path = [NSString stringWithFormat:@"%@?%@", path, url.query];
    if ([path rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound ||
        ![_stream connectToHost:url.host port:port useTLS:useTLS timeout:timeout error:error]) return NO;

    NSString *wsKey = [ASCrypto base64Encode:[ASCrypto randomBytes:16]];
    NSString *hostHeader = ((useTLS && port == 443) || (!useTLS && port == 80))
        ? url.host
        : [NSString stringWithFormat:@"%@:%u", url.host, (unsigned)port];

    NSString *handshake = [NSString stringWithFormat:
        @"GET %@ HTTP/1.1\r\n"
        @"Host: %@\r\n"
        @"Upgrade: websocket\r\n"
        @"Connection: Upgrade\r\n"
        @"Sec-WebSocket-Key: %@\r\n"
        @"Sec-WebSocket-Version: 13\r\n\r\n",
        path, hostHeader, wsKey];

    if (![_stream writeAllData:[handshake dataUsingEncoding:NSUTF8StringEncoding] error:error]) {
        [self close];
        return NO;
    }

    NSMutableData *resp = [NSMutableData data];
    NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t byte = 0;
    NSRange sepRange = NSMakeRange(NSNotFound, 0);
    NSTimeInterval deadline = [NSProcessInfo processInfo].systemUptime + (timeout > 0 ? timeout : 10);
    while (resp.length < 8192) {
        NSTimeInterval left = deadline - [NSProcessInfo processInfo].systemUptime;
        NSInteger n = left > 0 ? [_stream readBytes:&byte maxLength:1 timeout:left error:error] : -1;
        if (n <= 0) {
            [self close];
            if (error && !*error) *error = ASMakeError(-11, @"WebSocket 握手连接中断");
            return NO;
        }
        [resp appendBytes:&byte length:1];
        sepRange = [resp rangeOfData:sep options:0 range:NSMakeRange(0, resp.length)];
        if (sepRange.location != NSNotFound) break;
    }

    NSString *hdr = [[NSString alloc] initWithData:resp encoding:NSUTF8StringEncoding];
    if (![ASWebSocketClient validUpgrade:hdr key:wsKey]) {
        [self close];
        if (error) *error = ASMakeError(-12, @"WebSocket 升级被拒绝");
        return NO;
    }

    @synchronized (self) {
        if (_closed) return NO;
        _connected = YES;
    }
    if ([self.delegate respondsToSelector:@selector(webSocketDidOpen:)]) {
        [self.delegate webSocketDidOpen:self];
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(_readQueue, ^{
        [weakSelf readLoop];
    });
    return YES;
}

- (BOOL)sendFrameWithOpcode:(uint8_t)opcode payload:(NSData *)payload {
    if (!self.isConnected) return NO;
    NSMutableData *frame = [NSMutableData dataWithCapacity:payload.length + 14];
    uint8_t b0 = 0x80 | (opcode & 0x0F);
    [frame appendBytes:&b0 length:1];

    uint64_t len = payload.length;
    if (len < 126) {
        uint8_t b1 = 0x80 | (uint8_t)len;
        [frame appendBytes:&b1 length:1];
    } else if (len <= 65535) {
        uint8_t b1 = 0x80 | 126;
        uint8_t ext[2] = { (uint8_t)(len >> 8), (uint8_t)(len & 0xFF) };
        [frame appendBytes:&b1 length:1];
        [frame appendBytes:ext length:2];
    } else {
        uint8_t b1 = 0x80 | 127;
        uint8_t ext[8];
        for (int i = 0; i < 8; i++) ext[i] = (uint8_t)((len >> ((7 - i) * 8)) & 0xFF);
        [frame appendBytes:&b1 length:1];
        [frame appendBytes:ext length:8];
    }

    NSData *maskData = [ASCrypto randomBytes:4];
    const uint8_t *mask = (const uint8_t *)maskData.bytes;
    [frame appendBytes:mask length:4];

    if (payload.length > 0) {
        NSMutableData *masked = [NSMutableData dataWithLength:payload.length];
        const uint8_t *src = (const uint8_t *)payload.bytes;
        uint8_t *dst = (uint8_t *)masked.mutableBytes;
        for (NSUInteger i = 0; i < payload.length; i++) {
            dst[i] = src[i] ^ mask[i & 3];
        }
        [frame appendData:masked];
    }

    BOOL ok;
    @synchronized (_stream) {
        if (!self.isConnected) return NO;
        ok = [_stream writeAllData:frame error:nil];
    }
    if (!ok) [_stream interrupt];
    return ok;
}

- (BOOL)sendText:(NSString *)text {
    return [self sendFrameWithOpcode:0x1 payload:[text dataUsingEncoding:NSUTF8StringEncoding]];
}

- (BOOL)sendBinary:(NSData *)data {
    return [self sendFrameWithOpcode:0x2 payload:data ?: [NSData data]];
}

- (BOOL)readExact:(uint8_t *)buf length:(NSUInteger)length {
    NSUInteger got = 0;
    NSTimeInterval deadline = [NSProcessInfo processInfo].systemUptime + 30;
    while (got < length && self.isConnected) {
        if ([NSProcessInfo processInfo].systemUptime >= deadline) return NO;
        // Select on the socket without holding the TLS lock, so downlink
        // silence cannot starve writes. Only this reader consumes records.
        NSInteger ready = [_stream waitForInput:0.25];
        if (ready < 0) return NO;
        if (!ready) continue;
        @synchronized (_stream) {
            NSInteger n = [_stream readBytes:buf + got maxLength:length - got timeout:2 error:nil];
            if (n <= 0) return NO;
            got += (NSUInteger)n;
        }
    }
    return got == length;
}

- (void)readLoop {
    NSError *closeErr = nil;
    while (self.isConnected) @autoreleasepool {
        uint8_t hdr[2];
        if (![self readExact:hdr length:2]) {
            closeErr = ASMakeError(-13, @"WebSocket 连接已断开");
            break;
        }
        uint8_t opcode = hdr[0] & 0x0F;
        if ((hdr[0] & 0xf0) != 0x80 || (hdr[1] & 0x80) ||
            !(opcode == 1 || opcode == 2 || opcode == 8 || opcode == 9 || opcode == 10)) {
            closeErr = ASMakeError(-14, @"不支持的 WebSocket 帧");
            break;
        }
        uint64_t payloadLen = hdr[1] & 0x7F;
        if (opcode >= 8 && payloadLen > 125) break;
        if (payloadLen == 126) {
            uint8_t ext[2];
            if (![self readExact:ext length:2]) break;
            payloadLen = ((uint64_t)ext[0] << 8) | ext[1];
        } else if (payloadLen == 127) {
            uint8_t ext[8];
            if (![self readExact:ext length:8]) break;
            payloadLen = 0;
            for (int i = 0; i < 8; i++) payloadLen = (payloadLen << 8) | ext[i];
        }
        if (payloadLen > 4 * 1024 * 1024) break;
        NSMutableData *payload = [NSMutableData dataWithLength:(NSUInteger)payloadLen];
        if (payloadLen > 0 && ![self readExact:(uint8_t *)payload.mutableBytes length:(NSUInteger)payloadLen]) {
            break;
        }
        if (opcode == 0x1) {
            NSString *text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
            if (text && [self.delegate respondsToSelector:@selector(webSocket:didReceiveText:)]) {
                [self.delegate webSocket:self didReceiveText:text];
            }
        } else if (opcode == 0x2) {
            if ([self.delegate respondsToSelector:@selector(webSocket:didReceiveBinary:)]) {
                [self.delegate webSocket:self didReceiveBinary:payload];
            }
        } else if (opcode == 0x9) {
            // Ping -> Pong
            [self sendFrameWithOpcode:0xA payload:payload];
        } else if (opcode == 0x8) {
            break;
        }
    }

    BOOL wasClosed = !self.isConnected;
    [self close];
    if (!wasClosed && [self.delegate respondsToSelector:@selector(webSocket:didCloseWithError:)]) {
        [self.delegate webSocket:self didCloseWithError:closeErr];
    }
}

- (void)close {
    @synchronized (self) {
        _closed = YES;
        if (_connected) [_stream interrupt];
        _connected = NO;
    }
    // The last reader/writer releases the stream and frees mbedTLS in dealloc.
}

@end
