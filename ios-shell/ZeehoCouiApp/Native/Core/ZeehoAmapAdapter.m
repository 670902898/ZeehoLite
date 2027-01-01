#import "ZeehoAmapAdapter.h"
#import <CoreLocation/CoreLocation.h>

#if __has_include(<AMapFoundationKit/AMapFoundationKit.h>) && \
    __has_include(<AMapNaviKit/MAMapKit.h>) && \
    __has_include(<AMapNaviKit/AMapNaviKit.h>) && \
    __has_include(<AMapSearchKit/AMapSearchKit.h>)
#define ZEEHO_HAS_AMAP_SDK 1
#import <AMapFoundationKit/AMapFoundationKit.h>
#import <AMapNaviKit/MAMapKit.h>
#import <AMapNaviKit/AMapNaviKit.h>
#import <AMapSearchKit/AMapSearchKit.h>
#else
#define ZEEHO_HAS_AMAP_SDK 0
#endif

static BOOL gZeehoAmapPrivacyApplied = NO;
static NSString *gZeehoAmapLastApiKey = nil;

@implementation ZeehoAmapAdapter

+ (BOOL)isSdkCompiled {
#if ZEEHO_HAS_AMAP_SDK
    return YES;
#else
    return NO;
#endif
}

+ (BOOL)configureWithApiKey:(NSString *)apiKey {
    NSString *trimmed = [apiKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) {
        return NO;
    }
#if ZEEHO_HAS_AMAP_SDK
    if (!gZeehoAmapPrivacyApplied) {
        [MAMapView updatePrivacyShow:AMapPrivacyShowStatusDidShow privacyInfo:AMapPrivacyInfoStatusDidContain];
        [MAMapView updatePrivacyAgree:AMapPrivacyAgreeStatusDidAgree];
        [AMapSearchAPI updatePrivacyShow:AMapPrivacyShowStatusDidShow privacyInfo:AMapPrivacyInfoStatusDidContain];
        [AMapSearchAPI updatePrivacyAgree:AMapPrivacyAgreeStatusDidAgree];
        [[AMapNaviManagerConfig sharedConfig] updatePrivacyShow:AMapPrivacyShowStatusDidShow privacyInfo:AMapPrivacyInfoStatusDidContain];
        [[AMapNaviManagerConfig sharedConfig] updatePrivacyAgree:AMapPrivacyAgreeStatusDidAgree];
        [AMapServices sharedServices].enableHTTPS = YES;
        gZeehoAmapPrivacyApplied = YES;
    }
    if (![gZeehoAmapLastApiKey isEqualToString:trimmed]) {
        [AMapServices sharedServices].apiKey = trimmed;
        gZeehoAmapLastApiKey = [trimmed copy];
    }
    return YES;
#else
    return NO;
#endif
}

@end

// MARK: - 1. 原生高德 3D 地图宿主视图

#if ZEEHO_HAS_AMAP_SDK
@interface _ZeehoTaggedAnnotation : MAPointAnnotation
@property(nonatomic, assign) BOOL isVehicle;
@end

@implementation _ZeehoTaggedAnnotation
@end

@interface ZeehoAmapMapHostView () <MAMapViewDelegate>
@property(nonatomic, strong, nullable) MAMapView *mapView;
@end
#endif

@implementation ZeehoAmapMapHostView

- (instancetype)initWithApiKey:(NSString *)apiKey
                     darkStyle:(BOOL)darkStyle
                   showTraffic:(BOOL)showTraffic
                  isNavigating:(BOOL)isNavigating
                 hasInitialPos:(BOOL)hasInitialPos
                    initialLat:(double)initialLat
                    initialLon:(double)initialLon {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.backgroundColor = [UIColor systemBackgroundColor];
#if ZEEHO_HAS_AMAP_SDK
    if ([ZeehoAmapAdapter configureWithApiKey:apiKey]) {
        MAMapView *mv = [[MAMapView alloc] initWithFrame:self.bounds];
        mv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        mv.delegate = self;
        mv.showsBuildings = YES;
        mv.showsLabels = YES;
        mv.showsCompass = NO;
        mv.showsScale = YES;
        mv.showTraffic = showTraffic;
        mv.mapType = darkStyle ? MAMapTypeNaviNight : MAMapTypeStandard;
        mv.showsUserLocation = YES;
        [mv setUserTrackingMode:(isNavigating ? MAUserTrackingModeFollowWithHeading : MAUserTrackingModeFollow) animated:NO];
        [mv setZoomLevel:16.0 animated:NO];
        if (hasInitialPos) {
            [mv setCenterCoordinate:CLLocationCoordinate2DMake(initialLat, initialLon) animated:NO];
        }
        [self addSubview:mv];
        self.mapView = mv;
    }
#endif
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
#if ZEEHO_HAS_AMAP_SDK
    self.mapView.frame = self.bounds;
#endif
}

- (void)applyStyleDark:(BOOL)darkStyle showTraffic:(BOOL)showTraffic {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    MAMapType desired = darkStyle ? MAMapTypeNaviNight : MAMapTypeStandard;
    if (self.mapView.mapType != desired) {
        self.mapView.mapType = desired;
    }
    if (self.mapView.isShowTraffic != showTraffic) {
        self.mapView.showTraffic = showTraffic;
    }
#endif
}

- (void)updateRouteLatitudes:(NSArray<NSNumber *> *)latitudes
                  longitudes:(NSArray<NSNumber *> *)longitudes
                 fitOverview:(BOOL)fitOverview {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    NSArray *existing = self.mapView.overlays;
    if (existing.count > 0) {
        [self.mapView removeOverlays:existing];
    }
    NSUInteger count = MIN(latitudes.count, longitudes.count);
    if (count < 2) return;
    CLLocationCoordinate2D *coords = (CLLocationCoordinate2D *)malloc(sizeof(CLLocationCoordinate2D) * count);
    if (!coords) return;
    for (NSUInteger i = 0; i < count; i++) {
        coords[i] = CLLocationCoordinate2DMake(latitudes[i].doubleValue, longitudes[i].doubleValue);
    }
    MAPolyline *poly = [MAPolyline polylineWithCoordinates:coords count:count];
    free(coords);
    if (poly) {
        [self.mapView addOverlay:poly];
        if (fitOverview) {
            [self.mapView showOverlays:@[poly] edgePadding:UIEdgeInsetsMake(90, 44, 130, 44) animated:YES];
        }
    }
#endif
}

- (void)updateVehicleHasCoord:(BOOL)hasVehicle
                   vehicleLat:(double)vLat
                   vehicleLon:(double)vLon
                 vehicleTitle:(NSString *)vTitle
               hasDestination:(BOOL)hasDestination
                      destLat:(double)dLat
                      destLon:(double)dLon
                    destTitle:(NSString *)dTitle {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    NSMutableArray *toRemove = [NSMutableArray array];
    for (id ann in self.mapView.annotations) {
        if (![ann isKindOfClass:[MAUserLocation class]]) {
            [toRemove addObject:ann];
        }
    }
    if (toRemove.count > 0) {
        [self.mapView removeAnnotations:toRemove];
    }
    if (hasVehicle) {
        _ZeehoTaggedAnnotation *ann = [[_ZeehoTaggedAnnotation alloc] init];
        ann.coordinate = CLLocationCoordinate2DMake(vLat, vLon);
        ann.title = vTitle.length > 0 ? vTitle : @"爱车";
        ann.isVehicle = YES;
        [self.mapView addAnnotation:ann];
    }
    if (hasDestination) {
        _ZeehoTaggedAnnotation *ann = [[_ZeehoTaggedAnnotation alloc] init];
        ann.coordinate = CLLocationCoordinate2DMake(dLat, dLon);
        ann.title = dTitle.length > 0 ? dTitle : @"目的地";
        ann.isVehicle = NO;
        [self.mapView addAnnotation:ann];
    }
#endif
}

- (void)focusOnLat:(double)lat lon:(double)lon zoom:(double)zoom overview:(BOOL)overview {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    if (overview && self.mapView.overlays.count > 0) {
        [self.mapView showOverlays:self.mapView.overlays edgePadding:UIEdgeInsetsMake(90, 44, 130, 44) animated:YES];
        return;
    }
    [self.mapView setCenterCoordinate:CLLocationCoordinate2DMake(lat, lon) animated:YES];
    if (zoom > 0) {
        [self.mapView setZoomLevel:zoom animated:YES];
    }
#endif
}

- (void)updateNavigationCameraActive:(BOOL)isNavigating overview:(BOOL)overview heading:(double)heading {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    if (isNavigating && !overview) {
        if (self.mapView.userTrackingMode != MAUserTrackingModeFollowWithHeading) {
            [self.mapView setUserTrackingMode:MAUserTrackingModeFollowWithHeading animated:YES];
        }
        if (self.mapView.cameraDegree < 35.0) {
            [self.mapView setCameraDegree:42.0 animated:YES duration:0.35];
        }
        if (isfinite(heading) && fabs((double)self.mapView.rotationDegree - heading) > 4.0) {
            [self.mapView setRotationDegree:(CGFloat)heading animated:YES duration:0.25];
        }
    } else if (!isNavigating && self.mapView.cameraDegree > 5.0) {
        [self.mapView setCameraDegree:0.0 animated:YES duration:0.3];
    }
#endif
}

- (void)recenterAndToggleTracking {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    MAUserTrackingMode nextMode = (self.mapView.userTrackingMode == MAUserTrackingModeFollow)
        ? MAUserTrackingModeFollowWithHeading
        : MAUserTrackingModeFollow;
    [self.mapView setUserTrackingMode:nextMode animated:YES];
    CLLocation *userLoc = self.mapView.userLocation.location;
    if (userLoc && CLLocationCoordinate2DIsValid(userLoc.coordinate) &&
        (fabs(userLoc.coordinate.latitude) > 0.001 || fabs(userLoc.coordinate.longitude) > 0.001)) {
        [self.mapView setCenterCoordinate:userLoc.coordinate animated:YES];
    }
    if (self.mapView.zoomLevel < 15.5) {
        [self.mapView setZoomLevel:16.5 animated:YES];
    }
    if (nextMode == MAUserTrackingModeFollow) {
        [self.mapView setRotationDegree:0.0 animated:YES duration:0.25];
        [self.mapView setCameraDegree:0.0 animated:YES duration:0.25];
    }
    [self notifyCameraState];
#endif
}

- (void)resetNorth {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView) return;
    if (self.mapView.userTrackingMode == MAUserTrackingModeFollowWithHeading) {
        [self.mapView setUserTrackingMode:MAUserTrackingModeFollow animated:YES];
    }
    [self.mapView setRotationDegree:0.0 animated:YES duration:0.25];
    [self.mapView setCameraDegree:0.0 animated:YES duration:0.25];
    [self notifyCameraState];
#endif
}

- (void)notifyCameraState {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView || !self.onCameraStateChanged) return;
    double rot = (double)self.mapView.rotationDegree;
    BOOL followHeading = (self.mapView.userTrackingMode == MAUserTrackingModeFollowWithHeading);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onCameraStateChanged) {
            self.onCameraStateChanged(rot, followHeading);
        }
    });
#endif
}

- (void)captureSnapshotWithCompletion:(void (^)(UIImage * _Nullable image))completion {
#if ZEEHO_HAS_AMAP_SDK
    if (!self.mapView || !self.window || self.mapView.bounds.size.width < 32 || self.mapView.bounds.size.height < 32) {
        if (completion) completion(nil);
        return;
    }
    [self.mapView takeSnapshotInRect:self.mapView.bounds withCompletionBlock:^(UIImage *resultImage, NSInteger state) {
        if (completion) completion(resultImage);
    }];
#else
    if (completion) completion(nil);
#endif
}

- (void)cleanup {
#if ZEEHO_HAS_AMAP_SDK
    self.mapView.delegate = nil;
    [self.mapView removeFromSuperview];
    self.mapView = nil;
#endif
}

#if ZEEHO_HAS_AMAP_SDK
- (MAOverlayRenderer *)mapView:(MAMapView *)mapView rendererForOverlay:(id<MAOverlay>)overlay {
    if ([overlay isKindOfClass:[MAPolyline class]]) {
        MAPolylineRenderer *renderer = [[MAPolylineRenderer alloc] initWithPolyline:(MAPolyline *)overlay];
        renderer.strokeColor = [UIColor colorWithRed:0.14 green:0.78 blue:1.0 alpha:0.95];
        renderer.lineWidth = 7.0;
        renderer.lineJoinType = kMALineJoinRound;
        renderer.lineCapType = kMALineCapRound;
        return renderer;
    }
    return nil;
}

- (MAAnnotationView *)mapView:(MAMapView *)mapView viewForAnnotation:(id<MAAnnotation>)annotation {
    if ([annotation isKindOfClass:[MAUserLocation class]]) {
        return nil;
    }
    if (![annotation isKindOfClass:[MAPointAnnotation class]]) {
        return nil;
    }
    BOOL isVehicle = NO;
    if ([annotation isKindOfClass:[_ZeehoTaggedAnnotation class]]) {
        isVehicle = ((_ZeehoTaggedAnnotation *)annotation).isVehicle;
    }
    MAPointAnnotation *point = (MAPointAnnotation *)annotation;
    NSString *reuseId = isVehicle ? @"zeeho.amap.vehicle" : @"zeeho.amap.dest";
    MAAnnotationView *view = [mapView dequeueReusableAnnotationViewWithIdentifier:reuseId];
    if (!view) {
        view = [[MAAnnotationView alloc] initWithAnnotation:point reuseIdentifier:reuseId];
    }
    view.annotation = point;
    view.canShowCallout = YES;
    view.image = [ZeehoAmapMapHostView markerBadgeIsVehicle:isVehicle];
    view.centerOffset = CGPointMake(0, -14);
    return view;
}

- (void)mapViewRegionChanged:(MAMapView *)mapView {
    [self notifyCameraState];
}

- (void)mapView:(MAMapView *)mapView didChangeUserTrackingMode:(MAUserTrackingMode)mode animated:(BOOL)animated {
    [self notifyCameraState];
}

- (void)mapViewDidFailLoadingMap:(MAMapView *)mapView withError:(NSError *)error {
    NSString *msg = error.localizedDescription ?: @"高德底图加载失败，请核对 iOS SDK Key 与当前 Bundle ID";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onAuthError) self.onAuthError(msg);
    });
}

+ (UIImage *)markerBadgeIsVehicle:(BOOL)isVehicle {
    CGSize size = CGSizeMake(34, 34);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGRect rect = CGRectMake(2, 2, 30, 30);
        UIColor *fill = isVehicle ? [UIColor systemBlueColor] : [UIColor systemRedColor];
        CGContextSetFillColorWithColor(cg, fill.CGColor);
        CGContextFillEllipseInRect(cg, rect);
        CGContextSetStrokeColorWithColor(cg, [UIColor whiteColor].CGColor);
        CGContextSetLineWidth(cg, 2.5);
        CGContextStrokeEllipseInRect(cg, rect);

        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightBold];
        UIImage *sym = [[UIImage systemImageNamed:(isVehicle ? @"scooter" : @"flag.fill") withConfiguration:cfg]
            imageWithTintColor:[UIColor whiteColor] renderingMode:UIImageRenderingModeAlwaysOriginal];
        if (sym) {
            CGSize s = sym.size;
            [sym drawInRect:CGRectMake((size.width - s.width) * 0.5, (size.height - s.height) * 0.5, s.width, s.height)];
        }
    }];
}
#endif

@end

// MARK: - 2. 原生高德搜索适配器

#if ZEEHO_HAS_AMAP_SDK
@interface ZeehoAmapSearchAdapter () <AMapSearchDelegate>
@property(nonatomic, strong, nullable) AMapSearchAPI *searchAPI;
@property(nonatomic, copy, nullable) void (^poiCompletion)(NSArray<NSDictionary<NSString *, id> *> * _Nullable, NSString * _Nullable);
@property(nonatomic, copy, nullable) void (^routeCompletion)(NSDictionary<NSString *, id> * _Nullable, NSString * _Nullable);
@property(nonatomic, assign) NSUInteger poiToken;
@property(nonatomic, assign) NSUInteger routeToken;
@end
#endif

@implementation ZeehoAmapSearchAdapter

- (void)searchPOIWithKeyword:(NSString *)keyword
                      apiKey:(NSString *)apiKey
                   hasOrigin:(BOOL)hasOrigin
                   originLat:(double)originLat
                   originLon:(double)originLon
                  completion:(void (^)(NSArray<NSDictionary<NSString *, id> *> * _Nullable items, NSString * _Nullable errorMessage))completion {
#if ZEEHO_HAS_AMAP_SDK
    if (![ZeehoAmapAdapter configureWithApiKey:apiKey]) {
        if (completion) completion(nil, @"未配置高德 iOS SDK Key");
        return;
    }
    if (self.poiCompletion) {
        void (^prev)(NSArray<NSDictionary<NSString *, id> *> *, NSString *) = self.poiCompletion;
        self.poiCompletion = nil;
        prev(nil, @"搜索已取消");
    }
    if (!self.searchAPI) {
        self.searchAPI = [[AMapSearchAPI alloc] init];
        self.searchAPI.delegate = self;
    }
    if (!self.searchAPI) {
        if (completion) completion(nil, @"AMapSearchAPI 初始化失败（请检查隐私与 Key）");
        return;
    }
    self.poiToken += 1;
    NSUInteger token = self.poiToken;
    self.poiCompletion = completion;

    AMapPOIKeywordsSearchRequest *req = [[AMapPOIKeywordsSearchRequest alloc] init];
    req.keywords = keyword;
    req.offset = 15;
    req.page = 1;
    req.sortrule = 0;
    if (hasOrigin) {
        req.location = [AMapGeoPoint locationWithLatitude:(CGFloat)originLat longitude:(CGFloat)originLon];
    }
    [self.searchAPI AMapPOIKeywordsSearch:req];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.poiToken == token && self.poiCompletion) {
            void (^cb)(NSArray<NSDictionary<NSString *, id> *> *, NSString *) = self.poiCompletion;
            self.poiCompletion = nil;
            cb(nil, @"高德原生 POI 搜索超时");
        }
    });
#else
    if (completion) completion(nil, @"当前构建未链接高德原生 SDK");
#endif
}

- (void)searchRouteWithMode:(NSInteger)mode
                     apiKey:(NSString *)apiKey
                  originLat:(double)originLat
                  originLon:(double)originLon
                    destLat:(double)destLat
                    destLon:(double)destLon
                 completion:(void (^)(NSDictionary<NSString *, id> * _Nullable routeDict, NSString * _Nullable errorMessage))completion {
#if ZEEHO_HAS_AMAP_SDK
    if (![ZeehoAmapAdapter configureWithApiKey:apiKey]) {
        if (completion) completion(nil, @"未配置高德 iOS SDK Key");
        return;
    }
    if (self.routeCompletion) {
        void (^prev)(NSDictionary<NSString *, id> *, NSString *) = self.routeCompletion;
        self.routeCompletion = nil;
        prev(nil, @"算路已取消");
    }
    if (!self.searchAPI) {
        self.searchAPI = [[AMapSearchAPI alloc] init];
        self.searchAPI.delegate = self;
    }
    if (!self.searchAPI) {
        if (completion) completion(nil, @"AMapSearchAPI 初始化失败");
        return;
    }
    self.routeToken += 1;
    NSUInteger token = self.routeToken;
    self.routeCompletion = completion;

    AMapGeoPoint *origPt = [AMapGeoPoint locationWithLatitude:(CGFloat)originLat longitude:(CGFloat)originLon];
    AMapGeoPoint *destPt = [AMapGeoPoint locationWithLatitude:(CGFloat)destLat longitude:(CGFloat)destLon];
    if (mode == 1) {
        // 摩托车模式：走普通机动车道，严格避开高速公路
        AMapDrivingRouteSearchRequest *req = [[AMapDrivingRouteSearchRequest alloc] init];
        req.origin = origPt;
        req.destination = destPt;
        req.strategy = 6; // 不走高速
        [self.searchAPI AMapDrivingRouteSearch:req];
    } else if (mode == 2) {
        // 汽车模式：默认高德最快路线，允许高速公路与城市快速路
        AMapDrivingRouteSearchRequest *req = [[AMapDrivingRouteSearchRequest alloc] init];
        req.origin = origPt;
        req.destination = destPt;
        req.strategy = 0; // 速度优先
        [self.searchAPI AMapDrivingRouteSearch:req];
    } else {
        // 电动自行车模式：非机动车道 / 骑行路网
        AMapRidingRouteSearchRequest *req = [[AMapRidingRouteSearchRequest alloc] init];
        req.origin = origPt;
        req.destination = destPt;
        req.showFieldsType = AMapRidingRouteShowFieldsTypeAll;
        [self.searchAPI AMapRidingRouteSearch:req];
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.routeToken == token && self.routeCompletion) {
            void (^cb)(NSDictionary<NSString *, id> *, NSString *) = self.routeCompletion;
            self.routeCompletion = nil;
            cb(nil, @"高德原生路径搜索超时");
        }
    });
#else
    if (completion) completion(nil, @"当前构建未链接高德原生 SDK");
#endif
}

#if ZEEHO_HAS_AMAP_SDK
- (void)AMapSearchRequest:(id)request didFailWithError:(NSError *)error {
    NSString *msg = error.localizedDescription ?: @"高德原生 SDK 请求失败（请核对 iOS Key 与 Bundle ID）";
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([request isKindOfClass:[AMapPOISearchBaseRequest class]] && self.poiCompletion) {
            void (^cb)(NSArray<NSDictionary<NSString *, id> *> *, NSString *) = self.poiCompletion;
            self.poiCompletion = nil;
            cb(nil, msg);
        } else if ([request isKindOfClass:[AMapRouteSearchBaseRequest class]] && self.routeCompletion) {
            void (^cb)(NSDictionary<NSString *, id> *, NSString *) = self.routeCompletion;
            self.routeCompletion = nil;
            cb(nil, msg);
        }
    });
}

- (void)onPOISearchDone:(AMapPOISearchBaseRequest *)request response:(AMapPOISearchResponse *)response {
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    for (AMapPOI *p in response.pois ?: @[]) {
        if (!p.location) continue;
        double lat = (double)p.location.latitude;
        double lon = (double)p.location.longitude;
        if (!isfinite(lat) || !isfinite(lon) || (fabs(lat) <= 0.001 && fabs(lon) <= 0.001)) continue;
        [out addObject:@{
            @"uid": p.uid ?: NSUUID.UUID.UUIDString,
            @"name": p.name ?: @"",
            @"address": p.address ?: @"",
            @"district": (p.district.length > 0 ? p.district : (p.city ?: @"")),
            @"lat": @(lat),
            @"lon": @(lon),
        }];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.poiCompletion) {
            void (^cb)(NSArray<NSDictionary<NSString *, id> *> *, NSString *) = self.poiCompletion;
            self.poiCompletion = nil;
            cb(out, nil);
        }
    });
}

- (void)onRouteSearchDone:(AMapRouteSearchBaseRequest *)request response:(AMapRouteSearchResponse *)response {
    AMapPath *path = response.route.paths.firstObject;
    NSMutableArray<NSDictionary<NSString *, id> *> *stepsOut = [NSMutableArray array];
    for (AMapStep *s in path.steps ?: @[]) {
        [stepsOut addObject:@{
            @"instruction": s.instruction ?: @"沿当前道路行驶",
            @"road": s.road ?: @"",
            @"action": s.action ?: @"",
            @"distance": @(MAX((NSInteger)0, s.distance)),
            @"duration": @(MAX((NSInteger)10, s.duration)),
            @"polyline": s.polyline ?: @"",
        }];
    }
    NSDictionary<NSString *, id> *payload = path ? @{
        @"distance": @(MAX((NSInteger)0, path.distance)),
        @"duration": @(MAX((NSInteger)60, path.duration)),
        @"steps": stepsOut,
    } : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.routeCompletion) {
            void (^cb)(NSDictionary<NSString *, id> *, NSString *) = self.routeCompletion;
            self.routeCompletion = nil;
            if (payload && stepsOut.count > 0) {
                cb(payload, nil);
            } else {
                cb(nil, @"高德原生搜索未返回可用路径");
            }
        }
    });
}
#endif

@end

// MARK: - 3. 原生高德导航引擎适配器（三个独立内部 Proxy 避免 EleBike/Ride 同名 selector 冲突）

#if ZEEHO_HAS_AMAP_SDK
@interface ZeehoAmapNaviAdapter ()
- (void)handleRouteSuccess:(nullable AMapNaviRoute *)route;
- (void)handleRouteFailure:(nullable NSError *)error;
- (void)handleLiveInfo:(nullable AMapNaviInfo *)info;
- (void)handleSpeak:(nullable NSString *)text;
- (void)handleArrived;
@end

@interface _ZeehoEleBikeProxy : NSObject <AMapNaviEleBikeManagerDelegate, AMapNaviEleBikeDataRepresentable>
@property(nonatomic, weak) ZeehoAmapNaviAdapter *owner;
@end

@implementation _ZeehoEleBikeProxy
- (void)rideManagerOnCalculateRouteSuccess:(AMapNaviEleBikeManager *)eleBikeManager {
    [self.owner handleRouteSuccess:eleBikeManager.naviRoute];
}
- (void)rideManager:(AMapNaviEleBikeManager *)eleBikeManager onCalculateRouteFailure:(NSError *)error {
    [self.owner handleRouteFailure:error];
}
- (void)rideManager:(AMapNaviEleBikeManager *)eleBikeManager playNaviSoundString:(NSString *)soundString soundStringType:(AMapNaviSoundType)soundStringType {
    [self.owner handleSpeak:soundString];
}
- (void)rideManagerOnArrivedDestination:(AMapNaviEleBikeManager *)eleBikeManager {
    [self.owner handleArrived];
}
- (void)rideManager:(AMapNaviEleBikeManager *)eleBikeManager updateNaviInfo:(nullable AMapNaviInfo *)naviInfo {
    [self.owner handleLiveInfo:naviInfo];
}
@end

@interface _ZeehoRideProxy : NSObject <AMapNaviRideManagerDelegate, AMapNaviRideDataRepresentable>
@property(nonatomic, weak) ZeehoAmapNaviAdapter *owner;
@end

@implementation _ZeehoRideProxy
- (void)rideManagerOnCalculateRouteSuccess:(AMapNaviRideManager *)rideManager {
    [self.owner handleRouteSuccess:rideManager.naviRoute];
}
- (void)rideManager:(AMapNaviRideManager *)rideManager onCalculateRouteFailure:(NSError *)error {
    [self.owner handleRouteFailure:error];
}
- (void)rideManager:(AMapNaviRideManager *)rideManager playNaviSoundString:(NSString *)soundString soundStringType:(AMapNaviSoundType)soundStringType {
    [self.owner handleSpeak:soundString];
}
- (void)rideManagerOnArrivedDestination:(AMapNaviRideManager *)rideManager {
    [self.owner handleArrived];
}
- (void)rideManager:(AMapNaviRideManager *)rideManager updateNaviInfo:(nullable AMapNaviInfo *)naviInfo {
    [self.owner handleLiveInfo:naviInfo];
}
@end

@interface _ZeehoDriveProxy : NSObject <AMapNaviDriveManagerDelegate, AMapNaviDriveDataRepresentable>
@property(nonatomic, weak) ZeehoAmapNaviAdapter *owner;
@end

@implementation _ZeehoDriveProxy
- (void)driveManagerOnCalculateRouteSuccess:(AMapNaviDriveManager *)driveManager {
    [self.owner handleRouteSuccess:driveManager.naviRoute];
}
- (void)driveManager:(AMapNaviDriveManager *)driveManager onCalculateRouteFailure:(NSError *)error {
    [self.owner handleRouteFailure:error];
}
- (void)driveManager:(AMapNaviDriveManager *)driveManager playNaviSoundString:(NSString *)soundString soundStringType:(AMapNaviSoundType)soundStringType {
    [self.owner handleSpeak:soundString];
}
- (void)driveManagerOnArrivedDestination:(AMapNaviDriveManager *)driveManager {
    [self.owner handleArrived];
}
- (void)driveManager:(AMapNaviDriveManager *)driveManager updateNaviInfo:(nullable AMapNaviInfo *)naviInfo {
    [self.owner handleLiveInfo:naviInfo];
}
@end
#endif

@interface ZeehoAmapNaviAdapter ()
@property(nonatomic, assign) NSInteger activeMode; // -1=none, 0=eleBike, 1=motorcycle(avoidHighway), 2=car(default), 3=rideFallback
@property(nonatomic, assign) NSUInteger calcToken;
@property(nonatomic, copy, nullable) void (^calcCompletion)(NSDictionary<NSString *, id> * _Nullable, NSString * _Nullable);
#if ZEEHO_HAS_AMAP_SDK
@property(nonatomic, strong, nullable) _ZeehoEleBikeProxy *eleProxy;
@property(nonatomic, strong, nullable) _ZeehoRideProxy *rideProxy;
@property(nonatomic, strong, nullable) _ZeehoDriveProxy *driveProxy;
#endif
@end

@implementation ZeehoAmapNaviAdapter

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeMode = -1;
    }
    return self;
}

- (void)teardownActiveManagers {
#if ZEEHO_HAS_AMAP_SDK
    if (self.activeMode == 0) {
        AMapNaviEleBikeManager *mgr = [AMapNaviEleBikeManager sharedInstance];
        [mgr stopNavi];
        if (self.eleProxy) [mgr removeDataRepresentative:self.eleProxy];
        mgr.delegate = nil;
        self.eleProxy = nil;
        [AMapNaviEleBikeManager destroyInstance];
    } else if (self.activeMode == 3) {
        AMapNaviRideManager *mgr = [AMapNaviRideManager sharedInstance];
        [mgr stopNavi];
        if (self.rideProxy) [mgr removeDataRepresentative:self.rideProxy];
        mgr.delegate = nil;
        self.rideProxy = nil;
        [AMapNaviRideManager destroyInstance];
    } else if (self.activeMode == 1 || self.activeMode == 2) {
        AMapNaviDriveManager *mgr = [AMapNaviDriveManager sharedInstance];
        [mgr stopNavi];
        if (self.driveProxy) [mgr removeDataRepresentative:self.driveProxy];
        mgr.delegate = nil;
        self.driveProxy = nil;
        [AMapNaviDriveManager destroyInstance];
    }
#endif
    self.activeMode = -1;
}

- (void)calculateRouteWithMode:(NSInteger)mode
                        apiKey:(NSString *)apiKey
                     originLat:(double)originLat
                     originLon:(double)originLon
                       destLat:(double)destLat
                       destLon:(double)destLon
                    completion:(void (^)(NSDictionary<NSString *, id> * _Nullable routeDict, NSString * _Nullable errorMessage))completion {
#if ZEEHO_HAS_AMAP_SDK
    if (![ZeehoAmapAdapter configureWithApiKey:apiKey]) {
        if (completion) completion(nil, @"未配置高德 iOS SDK Key");
        return;
    }
    if (self.calcCompletion) {
        void (^prev)(NSDictionary<NSString *, id> *, NSString *) = self.calcCompletion;
        self.calcCompletion = nil;
        prev(nil, @"算路已取消");
    }
    [self teardownActiveManagers];

    AMapNaviPoint *startPt = [AMapNaviPoint locationWithLatitude:(CGFloat)originLat longitude:(CGFloat)originLon];
    AMapNaviPoint *endPt = [AMapNaviPoint locationWithLatitude:(CGFloat)destLat longitude:(CGFloat)destLon];
    if (!startPt || !endPt) {
        if (completion) completion(nil, @"起终点坐标无效");
        return;
    }

    self.calcToken += 1;
    NSUInteger token = self.calcToken;
    self.calcCompletion = completion;
    self.activeMode = mode;

    BOOL started = NO;
    if (mode == 0) {
        // 电动自行车专属引擎
        _ZeehoEleBikeProxy *proxy = [[_ZeehoEleBikeProxy alloc] init];
        proxy.owner = self;
        self.eleProxy = proxy;
        AMapNaviEleBikeManager *mgr = [AMapNaviEleBikeManager sharedInstance];
        mgr.delegate = proxy;
        [mgr addDataRepresentative:proxy];
        started = [mgr calculateEleBikeRouteWithStartPoint:startPt endPoint:endPt];
    } else if (mode == 3) {
        // 电动自行车兜底骑行引擎
        _ZeehoRideProxy *proxy = [[_ZeehoRideProxy alloc] init];
        proxy.owner = self;
        self.rideProxy = proxy;
        AMapNaviRideManager *mgr = [AMapNaviRideManager sharedInstance];
        mgr.delegate = proxy;
        [mgr addDataRepresentative:proxy];
        started = [mgr calculateRideRouteWithStartPoint:startPt endPoint:endPt];
    } else if (mode == 1) {
        // 摩托车模式：走普通机动车道 + 严格避开高速
        _ZeehoDriveProxy *proxy = [[_ZeehoDriveProxy alloc] init];
        proxy.owner = self;
        self.driveProxy = proxy;
        AMapNaviDriveManager *mgr = [AMapNaviDriveManager sharedInstance];
        mgr.delegate = proxy;
        [mgr addDataRepresentative:proxy];
        started = [mgr calculateDriveRouteWithStartPoints:@[startPt]
                                                endPoints:@[endPt]
                                                wayPoints:nil
                                          drivingStrategy:AMapNaviDrivingStrategySingleAvoidHighway];
    } else {
        // 汽车模式：默认推荐最快路线（允许高速与快速路）
        _ZeehoDriveProxy *proxy = [[_ZeehoDriveProxy alloc] init];
        proxy.owner = self;
        self.driveProxy = proxy;
        AMapNaviDriveManager *mgr = [AMapNaviDriveManager sharedInstance];
        mgr.delegate = proxy;
        [mgr addDataRepresentative:proxy];
        started = [mgr calculateDriveRouteWithStartPoints:@[startPt]
                                                endPoints:@[endPt]
                                                wayPoints:nil
                                          drivingStrategy:AMapNaviDrivingStrategySingleDefault];
    }

    if (!started) {
        self.calcCompletion = nil;
        if (completion) completion(nil, @"高德原生导航算路参数校验未通过");
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.calcToken == token && self.calcCompletion) {
            void (^cb)(NSDictionary<NSString *, id> *, NSString *) = self.calcCompletion;
            self.calcCompletion = nil;
            cb(nil, @"高德原生导航算路超时");
        }
    });
#else
    if (completion) completion(nil, @"当前构建未链接高德原生 SDK");
#endif
}

- (void)startGPSNaviWithBackgroundLocation:(BOOL)allowsBackground {
#if ZEEHO_HAS_AMAP_SDK
    if (self.activeMode == 0) {
        AMapNaviEleBikeManager *mgr = [AMapNaviEleBikeManager sharedInstance];
        mgr.allowsBackgroundLocationUpdates = allowsBackground;
        mgr.pausesLocationUpdatesAutomatically = NO;
        mgr.isUseInternalTTS = NO;
        [mgr startGPSNavi];
    } else if (self.activeMode == 3) {
        AMapNaviRideManager *mgr = [AMapNaviRideManager sharedInstance];
        mgr.allowsBackgroundLocationUpdates = allowsBackground;
        mgr.pausesLocationUpdatesAutomatically = NO;
        mgr.isUseInternalTTS = NO;
        [mgr startGPSNavi];
    } else if (self.activeMode == 1 || self.activeMode == 2) {
        AMapNaviDriveManager *mgr = [AMapNaviDriveManager sharedInstance];
        mgr.allowsBackgroundLocationUpdates = allowsBackground;
        mgr.pausesLocationUpdatesAutomatically = NO;
        mgr.isUseInternalTTS = NO;
        [mgr startGPSNavi];
    }
#endif
}

- (void)stopNavi {
    [self teardownActiveManagers];
}

#if ZEEHO_HAS_AMAP_SDK
- (void)handleRouteSuccess:(nullable AMapNaviRoute *)route {
    NSMutableArray<NSNumber *> *allLats = [NSMutableArray array];
    NSMutableArray<NSNumber *> *allLons = [NSMutableArray array];
    for (AMapNaviPoint *pt in route.routeCoordinates ?: @[]) {
        [allLats addObject:@((double)pt.latitude)];
        [allLons addObject:@((double)pt.longitude)];
    }
    NSMutableArray<NSDictionary<NSString *, id> *> *segsOut = [NSMutableArray array];
    for (AMapNaviSegment *seg in route.routeSegments ?: @[]) {
        NSString *road = @"";
        for (AMapNaviLink *link in seg.links ?: @[]) {
            if (link.roadName.length > 0) {
                road = link.roadName;
                break;
            }
        }
        NSMutableArray<NSNumber *> *sLats = [NSMutableArray array];
        NSMutableArray<NSNumber *> *sLons = [NSMutableArray array];
        for (AMapNaviPoint *pt in seg.coordinates ?: @[]) {
            [sLats addObject:@((double)pt.latitude)];
            [sLons addObject:@((double)pt.longitude)];
        }
        [segsOut addObject:@{
            @"iconType": @((NSInteger)seg.iconType),
            @"roadName": road,
            @"length": @(MAX((NSInteger)0, seg.length)),
            @"time": @(MAX((NSInteger)5, seg.time)),
            @"lats": sLats,
            @"lons": sLons,
        }];
    }
    NSDictionary<NSString *, id> *payload = route ? @{
        @"length": @(MAX((NSInteger)0, route.routeLength)),
        @"time": @(MAX((NSInteger)60, route.routeTime)),
        @"lats": allLats,
        @"lons": allLons,
        @"segments": segsOut,
    } : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.calcCompletion) {
            void (^cb)(NSDictionary<NSString *, id> *, NSString *) = self.calcCompletion;
            self.calcCompletion = nil;
            if (payload) {
                cb(payload, nil);
            } else {
                cb(nil, @"高德原生导航未返回路线数据");
            }
        }
    });
}

- (void)handleRouteFailure:(nullable NSError *)error {
    NSString *msg = error.localizedDescription ?: @"高德原生导航算路失败";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.calcCompletion) {
            void (^cb)(NSDictionary<NSString *, id> *, NSString *) = self.calcCompletion;
            self.calcCompletion = nil;
            cb(nil, msg);
        }
    });
}

- (void)handleLiveInfo:(nullable AMapNaviInfo *)info {
    if (!info) return;
    NSInteger iconType = (NSInteger)info.iconType;
    NSString *road = info.nextRoadName.length > 0 ? info.nextRoadName : (info.currentRoadName ?: @"");
    NSInteger segRemain = MAX((NSInteger)0, info.segmentRemainDistance);
    NSInteger routeRemain = MAX((NSInteger)0, info.routeRemainDistance);
    NSInteger routeTime = MAX((NSInteger)0, info.routeRemainTime);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onLiveGuidance) {
            self.onLiveGuidance(iconType, road, segRemain, routeRemain, routeTime);
        }
    });
}

- (void)handleSpeak:(nullable NSString *)text {
    if (text.length == 0) return;
    NSString *copy = [text copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onSpeak) self.onSpeak(copy);
    });
}

- (void)handleArrived {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onArrived) self.onArrived();
    });
}
#endif

@end
