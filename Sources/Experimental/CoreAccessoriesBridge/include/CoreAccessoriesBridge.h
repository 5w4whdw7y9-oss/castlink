#pragma once

// 只在苹果平台声明：别的平台没有 Foundation 的 ObjC 头，也没有谁引用这个类（Swift 侧在 canImport 门控里）。
#if __APPLE__

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 这一层报错用的域。
extern NSErrorDomain const CLKCoreAccessoriesErrorDomain;

/// 这一层的错误码。2–4 是「系统接口不在」，5 是「系统不给连接」，6 是「系统不给端点」——真机上要分得开这三种。
typedef NS_ENUM(NSInteger, CLKCoreAccessoriesErrorCode) {
    CLKCoreAccessoriesErrorAlreadyStarted = 1,
    /// 系统里没有 ACCTransportClient 这个类。
    CLKCoreAccessoriesErrorClassMissing = 2,
    /// 取不到 sharedClient。
    CLKCoreAccessoriesErrorClientMissing = 3,
    /// 要用的方法不在或签名变了。
    CLKCoreAccessoriesErrorSelectorsMissing = 4,
    /// 接口都在，系统没给连接。
    CLKCoreAccessoriesErrorConnectionRefused = 5,
    /// 连接建上了，系统没给 iAP2 端点。
    CLKCoreAccessoriesErrorEndpointRefused = 6,
    /// 调系统接口时它抛了异常。
    CLKCoreAccessoriesErrorException = 7,
    CLKCoreAccessoriesErrorNotStarted = 8,
    CLKCoreAccessoriesErrorWriteException = 9,
};

/// 系统交来的一段数据没有往上交时的原因。
typedef NS_ENUM(NSInteger, CLKCoreAccessoriesDropReason) {
    /// 数据那个位置上的东西不是数据对象。
    CLKCoreAccessoriesDropReasonNotData = 1,
    /// 一段超过 64 KB（iAP2 的链路帧到不了这么长）。
    CLKCoreAccessoriesDropReasonOversize = 2,
    /// 往上交的时候抛了异常。
    CLKCoreAccessoriesDropReasonException = 3,
};

/// 系统把手机那一侧发来的数据交给我们时调的回调：**三个参数——两个字符串，然后才是数据**。
///
/// 依据：这个回调的类型串是 `v32@?0@"NSString"8@"NSString"16@"NSData"24`，CarWithin 的
/// `DirectAccessoryTransport.m` 按它声明，在真机上能用；另有参数相同、返回 BOOL 的声明。
/// 这里声明成返回 BOOL：对方当它没有返回值时，多回一个值无害；反过来对方等一个 BOOL 而我们什么都不回，
/// 它读到的是随机值。三个参数都按「不知道是什么」收，用之前现验类型——若错误声明为
/// 只收单个数据对象，系统交来的第一个字符串被当成数据用会导致崩溃。
///
/// 为什么用例当时没撞到：CoreAccessories 只在手机上有，开发机上的用例碰不到它，回调是谁、按什么参数调，
/// 用例里从没出现过；签名写错了照样编得过、测得过。现在的用例照这里写的调法调这个回调，能守住「以后别
/// 改坏」，但守不住「系统换了调法」——那要靠回调里现验类型，对不上时记一笔而不是退出。
typedef BOOL (^CLKCoreAccessoriesDataOutHandler)(id _Nullable first, id _Nullable second, id _Nullable data);

/// 本机 iAP2 原始字节通道，对接系统私有框架 CoreAccessories 的 `ACCTransportClient`。
///
/// 这一层只做「把字节送进去 / 把字节取出来」，不懂 iAP2 协议、不碰证书、不做认证——那些在上面的纯 Swift
/// 状态机（`IAP2AccessorySession`）和签名端口（`CarPlayAuthSigner`）里。CoreAccessories 没有公开头文件，
/// 这里全用运行期查找（`NSClassFromString` + 动态 selector），类和方法在不在由 `+isAvailable` 回答。
/// 做法参考 CarWithin 的 `DirectAccessoryTransport.m`；实现文件里有几段改写自它，出处写在 `CoreAccessoriesBridge.m` 开头。
/// 每一处对着系统接口写的签名，实现文件里都在旁边注了出处；没有理由的地方一律和它一样。
///
/// 只在苹果平台有实现；别的平台这个类的方法都返回「不可用」。
@interface CLKCoreAccessoriesTransport : NSObject

/// 这套系统接口在当前系统上还在不在（类与要用的方法都在）。
+ (BOOL)isAvailable;

/// 造一个交给系统的数据回调（见 `CLKCoreAccessoriesDataOutHandler`）。单独拿出来，是为了让用例能照系统的
/// 调法调它，不用真的连系统服务。
///
/// 回调里：第三个参数不是数据对象、或者超过 64 KB 的，不往上交，报给 `onDropped`；空的直接略过；其余复制
/// 一份交给 `onData`。往上交时抛的异常在这里接住（报成 `Exception`），不让它一路抛回系统的调用线里——
/// 那里没人接，接不住就是整个 App 退出。
///
/// `onDropped` 的 `detail` 说的是「实际给了什么」，只有类名和数字，没有任何内容：
/// - `NotData`：三个参数各自的类名，逗号隔开，没给的写 `nil`，例如 `__NSCFString,__NSCFString,__NSCFNumber`；
/// - `Oversize`：那一段的字节数；
/// - `Exception`：异常的名字（不带它的说明文字，那里面可能有对象的内容）。
+ (CLKCoreAccessoriesDataOutHandler)
    dataOutHandlerWithOnData:(void (^)(NSData *data))onData
                   onDropped:(nullable void (^)(CLKCoreAccessoriesDropReason reason, NSString *detail))onDropped
    NS_SWIFT_NAME(dataOutHandler(onData:onDropped:));

/// 建立并发布一个本机虚拟配件端点，入站字节经 `onData` 回调送出（可能在任意线程）。
/// `transportType` 同机 Wi-Fi 为 2。失败返回 NO 并填 `error`；连接已经建上而后面没成时，会把连接撤掉再返回。
/// `onDropped`：系统交来、但没有往上交的每一段各报一次原因和「实际给了什么」（同样可能在任意线程）。
/// `stop` 之后系统再交来的数据不再往上交，也不报。
- (BOOL)startWithIdentifier:(NSString *)identifier
             transportType:(uint8_t)transportType
                    onData:(void (^)(NSData *data))onData
                 onDropped:(nullable void (^)(CLKCoreAccessoriesDropReason reason, NSString *detail))onDropped
                     error:(NSError *_Nullable *_Nullable)error;

/// 同上，可显式指定 `createConnectionWithType:` 的连接类型（`preferredConnectionType >= 0` 时仅尝试该值，
/// 负值沿用默认 2→1 回退），供真机调试核对不同连接/端点类型组合。
- (BOOL)startWithIdentifier:(NSString *)identifier
             transportType:(uint8_t)transportType
   preferredConnectionType:(NSInteger)preferredConnectionType
                    onData:(void (^)(NSData *data))onData
                 onDropped:(nullable void (^)(CLKCoreAccessoriesDropReason reason, NSString *detail))onDropped
                     error:(NSError *_Nullable *_Nullable)error;

/// start 成功之后：建连接时实际用上的类型。连接先按 2 建，系统不给再退到 1（和参考实现一样）；没 start 时为 0。
@property(nonatomic, readonly) uint8_t connectionTransportType;

/// 向系统发一段 iAP2 链路帧字节。未 start 或已 stop 时返回 NO。
- (BOOL)send:(NSData *)data error:(NSError *_Nullable *_Nullable)error;

/// 撤销端点与连接。幂等，可重复调用。
- (void)stop;

@end

NS_ASSUME_NONNULL_END

#endif  // __APPLE__
