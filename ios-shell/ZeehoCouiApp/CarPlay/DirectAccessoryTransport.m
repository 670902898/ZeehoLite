#import "DirectAccessoryTransport.h"
#import <TargetConditionals.h>
#import <objc/message.h>
#import <dlfcn.h>

// CoreAccessories 私有选择器在不同 iOS 大版本（含 iOS 26/27）可能改名或参数数量微调；
// 启动时按优先级探测第一个可用选择器，并输出环境摘要方便定位签名或系统权限问题。
static NSString *const ZC_CreatePrimary = @"createConnectionWithType:andIdentifier:";
static NSString *const ZC_CreateAlternate = @"createConnectionWithType:identifier:";
static NSString *const ZC_EndpointPrimary = @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:publishConnection:";
static NSString *const ZC_EndpointShort = @"createEndpointWithTransportType:andProtocol:andIdentifier:andDataOutHandler:forConnectionWithUUID:";
static NSString *const ZC_ProcessPrimary = @"processIncomingData:forEndpointWithUUID:";
static NSString *const ZC_ProcessShort = @"processIncomingData:forEndpoint:";
static NSString *const ZC_DestroyEndpointPrimary = @"destroyEndpointWithUUID:";
static NSString *const ZC_DestroyEndpointShort = @"destroyEndpoint:";
static NSString *const ZC_DestroyConnectionPrimary = @"destroyConnectionWithUUID:";
static NSString *const ZC_DestroyConnectionShort = @"destroyConnection:";

static NSString *const ZC_PrivateFrameworkPath = @"/System/Library/PrivateFrameworks/CoreAccessories.framework";

@interface DirectAccessoryTransport ()
@property(nonatomic, strong) id client;
@property(nonatomic, copy) NSString *connection;
@property(nonatomic, copy) NSString *endpoint;
@property(nonatomic, strong) NSUUID *generation;
@property(nonatomic, copy) NSString *createSelector;
@property(nonatomic, copy) NSString *endpointSelector;
@property(nonatomic, copy) NSString *processSelector;
@property(nonatomic, copy) NSString *destroyEndpointSelector;
@property(nonatomic, copy) NSString *destroyConnectionSelector;
@end

@implementation DirectAccessoryTransport

static BOOL Failed(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"TDSCarKit.DirectTransport" code:1
                                      userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}

static BOOL HasMethod(id object, NSString *name, NSUInteger arguments) {
    SEL selector = NSSelectorFromString(name);
    return [object respondsToSelector:selector] &&
           [object methodSignatureForSelector:selector].numberOfArguments == arguments + 2;
}

static NSString *FirstAvailable(id object, NSArray<NSString *> *names, NSUInteger arguments) {
    for (NSString *name in names) {
        if (HasMethod(object, name, arguments)) return name;
    }
    return nil;
}

+ (Class)transportClientClass {
    Class cls = NSClassFromString(@"ACCTransportClient");
    if (cls) return cls;
    NSBundle *bundle = [NSBundle bundleWithPath:ZC_PrivateFrameworkPath];
    if (bundle && [bundle load]) {
        cls = NSClassFromString(@"ACCTransportClient");
        if (cls) return cls;
    }
    NSString *binary = [ZC_PrivateFrameworkPath stringByAppendingPathComponent:@"CoreAccessories"];
    void *handle = dlopen(binary.fileSystemRepresentation, RTLD_NOW);
    if (handle) {
        cls = NSClassFromString(@"ACCTransportClient");
        if (cls) return cls;
    }
    return Nil;
}

+ (NSString *)environmentSummary {
    NSString *os = NSProcessInfo.processInfo.operatingSystemVersionString ?: @"unknown";
    Class cls = [self transportClientClass];
    id client = nil;
    if (cls && HasMethod(cls, @"sharedClient", 0)) {
        @try {
            client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
        } @catch (NSException *exception) {
            return [NSString stringWithFormat:@"iOS=%@ 类=有 客户端异常=%@", os, exception.name ?: @"unknown"];
        }
    }
    NSMutableArray *avail = [NSMutableArray array];
    if (client) {
        if (HasMethod(client, ZC_CreatePrimary, 2)) [avail addObject:@"create(2)"];
        else if (HasMethod(client, ZC_CreateAlternate, 2)) [avail addObject:@"createAlt(2)"];
        if (HasMethod(client, ZC_EndpointPrimary, 6)) [avail addObject:@"endpoint(6)"];
        else if (HasMethod(client, ZC_EndpointShort, 5)) [avail addObject:@"endpoint(5)"];
        if (HasMethod(client, ZC_ProcessPrimary, 2) || HasMethod(client, ZC_ProcessShort, 2)) [avail addObject:@"process"];
    }
    return [NSString stringWithFormat:@"iOS=%@ 类=%@ 客户端=%@ 选择器=[%@]",
            os,
            cls ? @"有" : @"无",
            client ? @"有" : @"无",
            avail.count ? [avail componentsJoinedByString:@","] : @"无"];
}

- (BOOL)startWithIdentifier:(NSString *)identifier transportType:(NSUInteger)transportType error:(NSError **)error {
    [self stop];
    if (transportType != 2 && transportType != 8) return Failed(error, @"不支持的本机传输类型。");
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return Failed(error, @"本机 CarPlay 配件传输仅支持真机运行。");
#else
    @try {
        Class cls = [DirectAccessoryTransport transportClientClass];
        if (!cls || !HasMethod(cls, @"sharedClient", 0)) {
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories ACCTransportClient 在当前 iOS 不可用（%@）。", [DirectAccessoryTransport environmentSummary]]);
        }
        self.client = ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedClient"));
        if (!self.client) {
            return Failed(error, [NSString stringWithFormat:@"ACCTransportClient.sharedClient 返回空（%@）。", [DirectAccessoryTransport environmentSummary]]);
        }
        self.createSelector = FirstAvailable(self.client, @[ZC_CreatePrimary, ZC_CreateAlternate], 2);
        self.endpointSelector = FirstAvailable(self.client, @[ZC_EndpointPrimary], 6)
            ?: FirstAvailable(self.client, @[ZC_EndpointShort], 5);
        self.processSelector = FirstAvailable(self.client, @[ZC_ProcessPrimary, ZC_ProcessShort], 2);
        self.destroyEndpointSelector = FirstAvailable(self.client, @[ZC_DestroyEndpointPrimary, ZC_DestroyEndpointShort], 1);
        self.destroyConnectionSelector = FirstAvailable(self.client, @[ZC_DestroyConnectionPrimary, ZC_DestroyConnectionShort], 1);
        if (!self.createSelector || !self.endpointSelector || !self.processSelector ||
            !self.destroyEndpointSelector || !self.destroyConnectionSelector) {
            [self stop];
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories 传输方法缺失或签名已变更（%@）。", [DirectAccessoryTransport environmentSummary]]);
        }
        // 先尝试连接类型 2（Wi-Fi），失败回退连接类型 1
        id connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(self.client, NSSelectorFromString(self.createSelector), 2, identifier);
        if (!connection) connection = ((id (*)(id, SEL, NSUInteger, id))objc_msgSend)(self.client, NSSelectorFromString(self.createSelector), 1, identifier);
        if (![connection isKindOfClass:NSString.class]) {
            [self stop];
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories 拒绝建立本机配件连接：当前签名证书可能不具备私有传输权限（常见于普通个人免费自签，巨魔/特权签名可用）。%@", [DirectAccessoryTransport environmentSummary]]);
        }
        self.connection = connection;
        self.generation = NSUUID.UUID;
        NSUUID *generation = self.generation;
        __weak DirectAccessoryTransport *weakSelf = self;
        void (^handler)(NSString *, NSString *, NSData *) = ^(NSString *a, NSString *b, NSData *data) {
            if (![data isKindOfClass:NSData.class] || data.length > 65536) return;
            NSData *copy = [data copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                DirectAccessoryTransport *strongSelf = weakSelf;
                if ([strongSelf.generation isEqual:generation] && strongSelf.onData) {
                    strongSelf.onData(copy);
                }
            });
        };
        id result = nil;
        if (HasMethod(self.client, self.endpointSelector, 6)) {
            result = ((id (*)(id, SEL, NSUInteger, NSUInteger, id, id, id, BOOL))objc_msgSend)(
                self.client, NSSelectorFromString(self.endpointSelector), transportType, 4, nil, handler, self.connection, YES);
        } else {
            result = ((id (*)(id, SEL, NSUInteger, NSUInteger, id, id, id))objc_msgSend)(
                self.client, NSSelectorFromString(self.endpointSelector), transportType, 4, nil, handler, self.connection);
        }
        if (![result isKindOfClass:NSString.class]) {
            [self stop];
            return Failed(error, [NSString stringWithFormat:@"CoreAccessories 拒绝发布 iAP2 端点（%@）。", [DirectAccessoryTransport environmentSummary]]);
        }
        self.endpoint = result;
        return YES;
    } @catch (NSException *exception) {
        [self stop];
        return Failed(error, [NSString stringWithFormat:@"CoreAccessories 异常: %@ (%@)", exception.name, exception.reason ?: @""]);
    }
#endif
}

- (BOOL)sendData:(NSData *)data error:(NSError **)error {
    if (!self.endpoint || !self.client || !self.processSelector) return Failed(error, @"本机配件传输未打开。");
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(self.client,
            NSSelectorFromString(self.processSelector), data, self.endpoint);
        return YES;
    } @catch (NSException *exception) {
        return Failed(error, [NSString stringWithFormat:@"CoreAccessories 写入异常: %@", exception.name]);
    }
}

- (void)stop {
    self.generation = nil;
    @try {
        if (self.endpoint && self.destroyEndpointSelector)
            ((void (*)(id, SEL, id))objc_msgSend)(self.client, NSSelectorFromString(self.destroyEndpointSelector), self.endpoint);
    } @catch (NSException *exception) {}
    @try {
        if (self.connection && self.destroyConnectionSelector)
            ((void (*)(id, SEL, id))objc_msgSend)(self.client, NSSelectorFromString(self.destroyConnectionSelector), self.connection);
    } @catch (NSException *exception) {}
    self.endpoint = nil; self.connection = nil; self.client = nil;
    self.createSelector = nil; self.endpointSelector = nil; self.processSelector = nil;
    self.destroyEndpointSelector = nil; self.destroyConnectionSelector = nil;
}

- (void)dealloc { [self stop]; }

@end
