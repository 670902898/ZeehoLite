#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 高德原生 iOS SDK（AMapFoundationKit + AMapNaviKit[含 3D MAMapKit] + AMapSearchKit）统一 Objective-C 适配层。
/// 所有底层 ObjC 选择器收敛在 `.m` 中，并全部声明显式 `NS_SWIFT_NAME`，彻底消除跨语言桥接重命名歧义。
@interface ZeehoAmapAdapter : NSObject

/// 当前构建产物是否已链接官方高德原生 iOS SDK 静态库
+ (BOOL)isSdkCompiled NS_SWIFT_NAME(isSdkCompiled());

/// 完成隐私合规声明并绑定高德 iOS SDK Key（须在主线程首次使用前调用）
+ (BOOL)configureWithApiKey:(NSString *)apiKey NS_SWIFT_NAME(configure(apiKey:));

@end

/// 原生高德 3D 矢量地图宿主视图（封装 MAMapView + 路线折线 + 车辆/终点标记 + 实时路况 + 前台抓图）
@interface ZeehoAmapMapHostView : UIView

@property(nonatomic, copy, nullable) void (^onAuthError)(NSString *message);
@property(nonatomic, copy, nullable) void (^onCameraStateChanged)(double rotationDegree, BOOL isFollowHeading);

- (instancetype)initWithApiKey:(NSString *)apiKey
                     darkStyle:(BOOL)darkStyle
                   showTraffic:(BOOL)showTraffic
                  isNavigating:(BOOL)isNavigating
                 hasInitialPos:(BOOL)hasInitialPos
                    initialLat:(double)initialLat
                    initialLon:(double)initialLon
    NS_SWIFT_NAME(init(apiKey:darkStyle:showTraffic:isNavigating:hasInitialPos:initialLat:initialLon:));

- (void)applyStyleDark:(BOOL)darkStyle showTraffic:(BOOL)showTraffic
    NS_SWIFT_NAME(applyStyle(dark:showTraffic:));

- (void)updateRouteLatitudes:(NSArray<NSNumber *> *)latitudes
                  longitudes:(NSArray<NSNumber *> *)longitudes
                 fitOverview:(BOOL)fitOverview
    NS_SWIFT_NAME(updateRoute(latitudes:longitudes:fitOverview:));

- (void)updateVehicleHasCoord:(BOOL)hasVehicle
                   vehicleLat:(double)vLat
                   vehicleLon:(double)vLon
                 vehicleTitle:(NSString *)vTitle
               hasDestination:(BOOL)hasDestination
                      destLat:(double)dLat
                      destLon:(double)dLon
                    destTitle:(NSString *)dTitle
    NS_SWIFT_NAME(updateMarkers(hasVehicle:vehicleLat:vehicleLon:vehicleTitle:hasDestination:destLat:destLon:destTitle:));

- (void)focusOnLat:(double)lat lon:(double)lon zoom:(double)zoom overview:(BOOL)overview
    NS_SWIFT_NAME(focus(lat:lon:zoom:overview:));

- (void)updateNavigationCameraActive:(BOOL)isNavigating
                            overview:(BOOL)overview
                             heading:(double)heading
    NS_SWIFT_NAME(updateNavigationCamera(active:overview:heading:));

- (void)recenterAndToggleTracking NS_SWIFT_NAME(recenterAndToggleTracking());

- (void)resetNorth NS_SWIFT_NAME(resetNorth());

- (void)captureSnapshotWithCompletion:(void (^)(UIImage * _Nullable image))completion
    NS_SWIFT_NAME(captureSnapshot(completion:));

- (void)cleanup NS_SWIFT_NAME(cleanup());

@end

/// 原生高德搜索适配器（AMapSearchAPI：POI 关键词检索 + 骑行/驾车原生算路兜底）
@interface ZeehoAmapSearchAdapter : NSObject

- (void)searchPOIWithKeyword:(NSString *)keyword
                      apiKey:(NSString *)apiKey
                   hasOrigin:(BOOL)hasOrigin
                   originLat:(double)originLat
                   originLon:(double)originLon
                  completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> * _Nullable items, NSString * _Nullable errorMessage))completion
    NS_SWIFT_NAME(searchPOI(keyword:apiKey:hasOrigin:originLat:originLon:completion:));

/// mode: 0 = 电动车(骑行兜底), 1 = 骑行, 2 = 驾车(规避高速)
- (void)searchRouteWithMode:(NSInteger)mode
                     apiKey:(NSString *)apiKey
                  originLat:(double)originLat
                  originLon:(double)originLon
                    destLat:(double)destLat
                    destLon:(double)destLon
                 completion:(void (^)(NSDictionary<NSString *, id> * _Nullable routeDict, NSString * _Nullable errorMessage))completion
    NS_SWIFT_NAME(searchRoute(mode:apiKey:originLat:originLon:destLat:destLon:completion:));

@end

/// 原生高德导航引擎适配器（AMapNaviEleBikeManager / AMapNaviRideManager / AMapNaviDriveManager）
@interface ZeehoAmapNaviAdapter : NSObject

@property(nonatomic, copy, nullable) void (^onLiveGuidance)(NSInteger iconType, NSString *nextRoadName, NSInteger segmentRemainMeters, NSInteger routeRemainMeters, NSInteger routeRemainSeconds);
@property(nonatomic, copy, nullable) void (^onSpeak)(NSString *text);
@property(nonatomic, copy, nullable) void (^onArrived)(void);

/// mode: 0 = 电动车 (EleBike), 1 = 骑行 (Ride), 2 = 驾车 (Drive 规避高速)
- (void)calculateRouteWithMode:(NSInteger)mode
                        apiKey:(NSString *)apiKey
                     originLat:(double)originLat
                     originLon:(double)originLon
                       destLat:(double)destLat
                       destLon:(double)destLon
                    completion:(void (^)(NSDictionary<NSString *, id> * _Nullable routeDict, NSString * _Nullable errorMessage))completion
    NS_SWIFT_NAME(calculateRoute(mode:apiKey:originLat:originLon:destLat:destLon:completion:));

- (void)startGPSNaviWithBackgroundLocation:(BOOL)allowsBackground
    NS_SWIFT_NAME(startGPSNavi(allowsBackground:));

- (void)stopNavi NS_SWIFT_NAME(stopNavi());

@end

NS_ASSUME_NONNULL_END
