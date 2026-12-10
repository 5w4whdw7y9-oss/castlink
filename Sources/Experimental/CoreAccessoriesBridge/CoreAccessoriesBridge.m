// 本文件的一部分——运行期查找 `ACCTransportClient`、建连接和收尾的骨架——改写自开源项目 CarWithin
// （https://github.com/xmz28/CarWithin，对照的提交 cffbf58）的 `App/DirectAccessoryTransport.m`。
// 那个文件没有文件头；CarWithin 仓库根目录的 `LICENSE` 是 GNU Affero General Public License 第 3 版。
// 改写自上游的文件一览见仓库根目录的 `THIRD_PARTY_NOTICES.md`。

#import "CoreAccessoriesBridge.h"

#if __APPLE__

#import <objc/message.h>
#import <objc/runtime.h>

NSErrorDomain const CLKCoreAccessoriesErrorDomain = @"CastLink.CoreAccessoriesBridge";
static NSString *const kSharedClientSelector = @"sharedClient";
static NSString *const kConnectSelector = @"createConnectionWithType:andIdentifier:";
static NSString *const kEndpointSelector =
    @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:"
    @"publishConnection:";
static NSString *const kIncomingSelector = @"processIncomingData:forEndpointWithUUID:";
static NSString *const kDestroyEndpointSelector = @"destroyEndpointWithUUID:";
static NSString *const kDestroyConnectionSelector = @"destroyConnectionWithUUID:";

/// iAP2 的协议号（CarPlay 走 4）。transportType 同机 Wi-Fi 为 2。
static const NSUInteger kProtocolIAP2 = 4;
/// 系统一次交来的数据最多收这么长；iAP2 的链路帧长度是 16 位的，到不了这里。和参考实现同一个数。
static const NSUInteger kMaxInboundChunk = 65536;

static Class TransportClientClass(void) {
    Class cls = NSClassFromString(@"ACCTransportClient");
    if (!cls) {
        [[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/CoreAccessories.framework"] load];
        cls = NSClassFromString(@"ACCTransportClient");
    }
    return cls;
}

/// 这个对象认不认这个方法，并且参数个数对得上。个数不对说明系统换了签名，照旧的调法调下去会出事。
static BOOL Answers(id object, NSString *selectorName, NSUInteger argumentCount) {
    SEL selector = NSSelectorFromString(selectorName);
    if (!object || ![object respondsToSelector:selector]) return NO;
    NSMethodSignature *signature = [object methodSignatureForSelector:selector];
    // 前两个是 self 和 _cmd。
    return signature != nil && signature.numberOfArguments == argumentCount + 2;
}

/// 我们要用的五个实例方法是不是都在、参数个数都对（CarWithin 调之前也这么核，
/// DirectAccessoryTransport.m:40-46）。
static BOOL ClientIsUsable(id client) {
    return Answers(client, kConnectSelector, 2) && Answers(client, kEndpointSelector, 6) &&
           Answers(client, kIncomingSelector, 2) && Answers(client, kDestroyEndpointSelector, 1) &&
           Answers(client, kDestroyConnectionSelector, 1);
}

static id SharedClient(Class cls) {
    if (!Answers(cls, kSharedClientSelector, 0)) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(kSharedClientSelector));
}

/// 写进诊断的名字只留字母、数字和 `_ . $`，最长 48 个字符。类名本来就是这样的，这一道是保险。
static NSString *SafeName(NSString *name) {
    if (![name isKindOfClass:[NSString class]]) return @"?";
    NSMutableString *kept = [NSMutableString string];
    for (NSUInteger index = 0; index < name.length && kept.length < 48; index++) {
        unichar character = [name characterAtIndex:index];
        BOOL plain = (character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z') ||
                     (character >= '0' && character <= '9') || character == '_' || character == '.' ||
                     character == '$';
        if (plain) [kept appendFormat:@"%C", character];
    }
    return kept.length > 0 ? kept : @"?";
}

/// 一个对象的类名；没给就是 `nil`。只取类名，不碰对象本身的内容。
static NSString *ClassNameOf(id object) {
    return object ? SafeName(NSStringFromClass([object class])) : @"nil";
}

static BOOL Fail(NSError **error, CLKCoreAccessoriesErrorCode code, NSString *message) {
    if (error) {
        *error = [NSError errorWithDomain:CLKCoreAccessoriesErrorDomain
                                     code:code
                                 userInfo:@{NSLocalizedDescriptionKey : message}];
    }
    return NO;
}

@interface CLKCoreAccessoriesTransport () {
    // 下面四项只在 @synchronized(self) 里读写：send 和 stop 可能从不同的线程来。
    id _client;
    NSString *_connectionUUID;
    NSString *_endpointUUID;
    uint8_t _connectionTransportType;
}
/// 当前这一次 start 的记号。系统的回调里拿它核对「还是不是这一次」：stop 之后清掉，迟到的回调就不往上交了。
@property(atomic, strong, nullable) NSObject *liveToken;
@end

@implementation CLKCoreAccessoriesTransport

+ (BOOL)isAvailable {
    @try {
        Class cls = TransportClientClass();
        if (!cls) return NO;
        return ClientIsUsable(SharedClient(cls));
    } @catch (NSException *exception) {
        return NO;
    }
}

+ (CLKCoreAccessoriesDataOutHandler)dataOutHandlerWithOnData:(void (^)(NSData *))onData
                                                   onDropped:
                                                       (void (^)(CLKCoreAccessoriesDropReason, NSString *))onDropped {
    // 参数表的出处：CarWithin DirectAccessoryTransport.m:58-59（注释里的类型串和回调的声明）。
    // 回调体里做的几件事（验第三个参数是数据、不超过 65536、复制一份）对的是同一个文件的 :60-61。
    // 和它不一样的一处：它把往上交这一步切到主队列，这里在系统的回调线上直接交——上面是一条有次序的流，
    // 系统那条线本身也是串行的，直接交不会乱序，少一次排队。
    return [^BOOL(id first, id second, id data) {
        CLKCoreAccessoriesDropReason dropped = 0;
        NSString *detail = @"";
        @try {
            if (![data isKindOfClass:[NSData class]]) {
                dropped = CLKCoreAccessoriesDropReasonNotData;
                // 前两个是系统给的字符串标识：只报它们是什么类，值不看、不往任何地方写。
                detail = [NSString
                    stringWithFormat:@"%@,%@,%@", ClassNameOf(first), ClassNameOf(second), ClassNameOf(data)];
            } else if ([(NSData *)data length] > kMaxInboundChunk) {
                dropped = CLKCoreAccessoriesDropReasonOversize;
                detail = [NSString stringWithFormat:@"%lu", (unsigned long)[(NSData *)data length]];
            } else if ([(NSData *)data length] > 0) {
                // 复制一份：系统那边的缓冲区回调返回之后归它处置。
                onData([(NSData *)data copy]);
            }
        } @catch (NSException *exception) {
            dropped = CLKCoreAccessoriesDropReasonException;
            // 只要名字。说明文字（reason）里常带着对象的描述，不能进诊断。
            detail = SafeName(exception.name);
        }
        if (dropped != 0 && onDropped) {
            @try {
                onDropped(dropped, detail);
            } @catch (NSException *exception) {
                // 连报一声都抛异常的话就只能算了；不能让它回到系统的调用线里。
            }
        }
        return YES;
    } copy];
}

- (BOOL)startWithIdentifier:(NSString *)identifier
             transportType:(uint8_t)transportType
                    onData:(void (^)(NSData *))onData
                 onDropped:(void (^)(CLKCoreAccessoriesDropReason, NSString *))onDropped
                     error:(NSError **)error {
    return [self startWithIdentifier:identifier
                       transportType:transportType
             preferredConnectionType:-1
                              onData:onData
                           onDropped:onDropped
                               error:error];
}

- (BOOL)startWithIdentifier:(NSString *)identifier
             transportType:(uint8_t)transportType
   preferredConnectionType:(NSInteger)preferredConnectionType
                    onData:(void (^)(NSData *))onData
                 onDropped:(void (^)(CLKCoreAccessoriesDropReason, NSString *))onDropped
                     error:(NSError **)error {
    @synchronized(self) {
        if (_client) return Fail(error, CLKCoreAccessoriesErrorAlreadyStarted, @"已经 start 过了");
        @try {
            Class cls = TransportClientClass();
            if (!cls) {
                return Fail(
                    error, CLKCoreAccessoriesErrorClassMissing, @"这个系统上没有 CoreAccessories ACCTransportClient");
            }
            id client = SharedClient(cls);
            if (!client) {
                return Fail(error, CLKCoreAccessoriesErrorClientMissing, @"取不到 ACCTransportClient 的 sharedClient");
            }
            if (!ClientIsUsable(client)) {
                return Fail(error, CLKCoreAccessoriesErrorSelectorsMissing, @"CoreAccessories 的方法不在或签名变了");
            }
            // 从这里起先记下 client：后面哪一步没成，stop 才撤得掉已经建上的连接
            // （CarWithin 也是先记再建，DirectAccessoryTransport.m:37）。
            _client = client;

            // 建连接：未显式指定时先按 2，不成再退到 1（DirectAccessoryTransport.m:47-49）；
            // 显式指定（preferredConnectionType >= 0）时只尝试指定类型，供真机核对各编号。
            uint8_t usedType = 2;
            id connection = nil;
            if (preferredConnectionType >= 0 && preferredConnectionType <= 255) {
                usedType = (uint8_t)preferredConnectionType;
                connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(
                    client, NSSelectorFromString(kConnectSelector), (NSUInteger)usedType, identifier);
            } else {
                connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(
                    client, NSSelectorFromString(kConnectSelector), (NSUInteger)2, identifier);
                if (!connection) {
                    usedType = 1;
                    connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(
                        client, NSSelectorFromString(kConnectSelector), (NSUInteger)1, identifier);
                }
            }
            if (![connection isKindOfClass:[NSString class]]) {
                [self stop];
                return Fail(error, CLKCoreAccessoriesErrorConnectionRefused,
                            @"CoreAccessories 拒绝建立连接（这个签名的 App 可能没有连私有传输服务的权限）");
            }
            _connectionUUID = connection;
            _connectionTransportType = usedType;

            NSObject *token = [NSObject new];
            self.liveToken = token;
            __weak CLKCoreAccessoriesTransport *weakSelf = self;
            CLKCoreAccessoriesDataOutHandler dataOut = [CLKCoreAccessoriesTransport
                dataOutHandlerWithOnData:^(NSData *data) {
                    if (weakSelf.liveToken == token) onData(data);
                }
                onDropped:^(CLKCoreAccessoriesDropReason reason, NSString *detail) {
                    if (onDropped && weakSelf.liveToken == token) onDropped(reason, detail);
                }];
            // createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:
            //   publishConnection:
            // 调法 (传输类型, 协议号 4, 标识, 数据回调, 连接标识, YES) → 端点的字符串标识，
            // 出处 DirectAccessoryTransport.m:39、:67-68。
            // andIdentifier 给 nil：与 CarWithin 一致，没有理由偏离。
            id endpoint = ((id (*)(id, SEL, NSUInteger, NSUInteger, id, id, id, BOOL))objc_msgSend)(
                client, NSSelectorFromString(kEndpointSelector), (NSUInteger)transportType, kProtocolIAP2, nil,
                dataOut, connection, YES);
            if (![endpoint isKindOfClass:[NSString class]]) {
                [self stop];
                return Fail(error, CLKCoreAccessoriesErrorEndpointRefused, @"CoreAccessories 拒绝发布 iAP2 端点");
            }
            _endpointUUID = endpoint;
            return YES;
        } @catch (NSException *exception) {
            [self stop];
            return Fail(error, CLKCoreAccessoriesErrorException,
                        [NSString stringWithFormat:@"CoreAccessories 抛异常：%@", exception.name]);
        }
    }
}

- (BOOL)send:(NSData *)data error:(NSError **)error {
    id client;
    NSString *endpoint;
    @synchronized(self) {
        client = _client;
        endpoint = _endpointUUID;
    }
    if (!client || !endpoint) return Fail(error, CLKCoreAccessoriesErrorNotStarted, @"还没 start 或已 stop");
    // processIncomingData:forEndpointWithUUID: 调法 (数据, 端点标识)，没有返回值；
    // 出处 DirectAccessoryTransport.m:84-85。
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(client, NSSelectorFromString(kIncomingSelector), data, endpoint);
        return YES;
    } @catch (NSException *exception) {
        return Fail(error, CLKCoreAccessoriesErrorWriteException,
                    [NSString stringWithFormat:@"CoreAccessories 写异常：%@", exception.name]);
    }
}

- (void)stop {
    // 先让迟到的回调不再往上交，再去撤。
    self.liveToken = nil;
    id client;
    NSString *endpoint;
    NSString *connection;
    @synchronized(self) {
        client = _client;
        endpoint = _endpointUUID;
        connection = _connectionUUID;
        _client = nil;
        _endpointUUID = nil;
        _connectionUUID = nil;
        _connectionTransportType = 0;
    }
    // 两步各管各的：撤端点时系统抛了异常，连接照样要撤。两个方法都是 (标识)，没有返回值；
    // 出处 DirectAccessoryTransport.m:93-100。
    @try {
        if (client && endpoint) {
            ((void (*)(id, SEL, id))objc_msgSend)(client, NSSelectorFromString(kDestroyEndpointSelector), endpoint);
        }
    } @catch (NSException *exception) {
        // 收尾尽力而为。
    }
    @try {
        if (client && connection) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                client, NSSelectorFromString(kDestroyConnectionSelector), connection);
        }
    } @catch (NSException *exception) {
        // 收尾尽力而为。
    }
}

- (uint8_t)connectionTransportType {
    @synchronized(self) {
        return _connectionTransportType;
    }
}

@end

#endif
