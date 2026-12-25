#import <Foundation/Foundation.h>

@interface ASHTTPResponse : NSObject
@property (nonatomic, assign) NSInteger statusCode;
@property (nonatomic, strong) NSDictionary *headers;
@property (nonatomic, strong) NSData *body;
@end

/// Low-level TCP / mbedTLS 1.2 stream with SNI and bundled Mozilla CA verification.
@interface ASTLSStream : NSObject

@property (nonatomic, readonly) BOOL isConnected;
@property (nonatomic, readonly) BOOL usesTLS;

- (BOOL)connectToHost:(NSString *)host
                 port:(uint16_t)port
               useTLS:(BOOL)useTLS
              timeout:(NSTimeInterval)timeout
                error:(NSError **)error;

- (NSInteger)writeBytes:(const void *)bytes length:(NSUInteger)length error:(NSError **)error;
- (BOOL)writeAllData:(NSData *)data error:(NSError **)error;
// Wait for input without consuming it: 1 readable, 0 timeout, -1 failure.
- (NSInteger)waitForInput:(NSTimeInterval)timeout;
- (NSInteger)readBytes:(void *)buffer maxLength:(NSUInteger)maxLength timeout:(NSTimeInterval)timeout error:(NSError **)error;
- (void)close;

@end

/// HTTP/1.1 client built on ASTLSStream (supports both plain HTTP and modern TLS 1.2 HTTPS on iOS 6).
@interface ASTLSHTTPClient : NSObject

+ (ASHTTPResponse *)sendMethod:(NSString *)method
                           url:(NSString *)urlString
                       headers:(NSDictionary *)headers
                          body:(NSData *)body
                       timeout:(NSTimeInterval)timeout
                         error:(NSError **)error;

+ (ASHTTPResponse *)sendMethod:(NSString *)method
                          host:(NSString *)host
                          port:(uint16_t)port
                        useTLS:(BOOL)useTLS
                          path:(NSString *)path
                       headers:(NSDictionary *)headers
                          body:(NSData *)body
                       timeout:(NSTimeInterval)timeout
                         error:(NSError **)error;

@end

@class ASWebSocketClient;
@protocol ASWebSocketClientDelegate <NSObject>
@optional
- (void)webSocketDidOpen:(ASWebSocketClient *)client;
- (void)webSocket:(ASWebSocketClient *)client didReceiveText:(NSString *)text;
- (void)webSocket:(ASWebSocketClient *)client didReceiveBinary:(NSData *)data;
- (void)webSocket:(ASWebSocketClient *)client didCloseWithError:(NSError *)error;
@end

/// RFC 6455 WebSocket client over ASTLSStream (supports wss:// on iOS 6 via mbedTLS).
@interface ASWebSocketClient : NSObject

@property (nonatomic, weak) id<ASWebSocketClientDelegate> delegate;
@property (nonatomic, readonly) BOOL isConnected;

- (BOOL)connectToURL:(NSString *)urlString timeout:(NSTimeInterval)timeout error:(NSError **)error;
- (BOOL)sendText:(NSString *)text;
- (BOOL)sendBinary:(NSData *)data;
- (void)close;

@end
