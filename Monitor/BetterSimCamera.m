// BetterSim loads this into a simulator app through DYLD_INSERT_LIBRARIES when you turn on the simulator camera. The
// Simulator has no camera, so AVFoundation is given a pretend one. Capture sessions that use it receive the frames
// BetterSim streams from the Mac to 127.0.0.1:$BETTERSIM_CAMERA_PORT, each a 4-byte big-endian length and a JPEG.
// Preview layers, video data outputs, movie file outputs, photo outputs, metadata outputs that scan codes and VisionKit's
// DataScannerViewController work. Without that variable the library does nothing.

#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import "BetterSimSwizzle.h"
#import "BetterSimCameraMovie.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>
#import <stdatomic.h>

static long BetterSimCameraPort;
static const int32_t BetterSimWidth = 1280;
static const int32_t BetterSimHeight = 720;
static const int32_t BetterSimFrameRate = 30;

#pragma mark - Fakes

static void BetterSimDispose(__unsafe_unretained id self, SEL _cmd) {
    static void (*dispose)(void *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dispose = (void (*)(void *))dlsym(RTLD_DEFAULT, "object_dispose"); });
    dispose((__bridge void *)self);
}

/// Makes an AVFoundation object without AVFoundation's private state. Its own dealloc would trip over that missing
/// state, so these are freed the way NSObject frees objects, which still releases their instance variables.
static id BetterSimMake(Class cls) {
    static NSMutableSet<NSString *> *prepared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ prepared = [NSMutableSet set]; });
    @synchronized (prepared) {
        if (![prepared containsObject:NSStringFromClass(cls)]) {
            class_addMethod(cls, sel_registerName("dealloc"), (IMP)BetterSimDispose, "v@:");
            [prepared addObject:NSStringFromClass(cls)];
        }
    }
    return class_createInstance(cls, 0);
}

@interface BetterSimWeakBox : NSObject
@property (nonatomic, weak) id value;
@end
@implementation BetterSimWeakBox
@end

static void BetterSimSetWeak(id object, const void *key, id value) {
    BetterSimWeakBox *box = [BetterSimWeakBox new];
    box.value = value;
    objc_setAssociatedObject(object, key, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static id BetterSimWeak(id object, const void *key) {
    return [(BetterSimWeakBox *)objc_getAssociatedObject(object, key) value];
}

@interface BetterSimFrameRateRange : AVFrameRateRange
@end

@implementation BetterSimFrameRateRange
- (Float64)minFrameRate { return 1; }
- (Float64)maxFrameRate { return BetterSimFrameRate; }
- (CMTime)minFrameDuration { return CMTimeMake(1, BetterSimFrameRate); }
- (CMTime)maxFrameDuration { return CMTimeMake(1, 1); }
- (NSString *)description { return @"<BetterSimFrameRateRange 1-30 fps>"; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

@interface BetterSimDeviceFormat : AVCaptureDeviceFormat
@end

@implementation BetterSimDeviceFormat
- (AVMediaType)mediaType { return AVMediaTypeVideo; }
- (CMFormatDescriptionRef)formatDescription {
    static CMVideoFormatDescriptionRef description;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, BetterSimWidth, BetterSimHeight, NULL, &description);
    });
    return description;
}
- (NSArray<AVFrameRateRange *> *)videoSupportedFrameRateRanges {
    static NSArray *ranges;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ranges = @[BetterSimMake(BetterSimFrameRateRange.class)]; });
    return ranges;
}
- (float)videoFieldOfView { return 70; }
- (float)geometricDistortionCorrectedVideoFieldOfView { return 70; }
- (BOOL)isVideoBinned { return NO; }
- (BOOL)isVideoStabilizationModeSupported:(AVCaptureVideoStabilizationMode)mode { return mode == AVCaptureVideoStabilizationModeOff; }
- (CGFloat)videoMaxZoomFactor { return 5; }
- (CGFloat)videoZoomFactorUpscaleThreshold { return 1; }
- (CMTime)minExposureDuration { return CMTimeMake(1, 8000); }
- (CMTime)maxExposureDuration { return CMTimeMake(1, 3); }
- (float)minISO { return 50; }
- (float)maxISO { return 1600; }
- (BOOL)isVideoHDRSupported { return NO; }
- (BOOL)isGlobalToneMappingSupported { return NO; }
- (BOOL)isMultiCamSupported { return NO; }
- (BOOL)isHighestPhotoQualitySupported { return YES; }
- (BOOL)isHighPhotoQualitySupported { return YES; }
- (CMVideoDimensions)highResolutionStillImageDimensions { return (CMVideoDimensions){BetterSimWidth, BetterSimHeight}; }
- (NSArray<NSValue *> *)supportedMaxPhotoDimensions {
    return @[[NSValue valueWithCMVideoDimensions:(CMVideoDimensions){BetterSimWidth, BetterSimHeight}]];
}
- (NSArray<NSNumber *> *)supportedColorSpaces { return @[@(AVCaptureColorSpace_sRGB)]; }
- (AVCaptureAutoFocusSystem)autoFocusSystem { return AVCaptureAutoFocusSystemContrastDetection; }
- (NSArray<AVCaptureDeviceFormat *> *)supportedDepthDataFormats { return @[]; }
- (NSArray<NSValue *> *)videoMinZoomFactorsForDepthDataDelivery { return @[]; }
- (NSArray<NSValue *> *)systemRecommendedVideoZoomRange { return nil; }
// AVFoundation asks the default camera's format for its capture details while setting up a photo output. With
// none, it falls back to its defaults as it would without a camera.
- (id)figCaptureSourceVideoFormat { return nil; }
- (NSString *)description { return @"<BetterSimDeviceFormat 1280x720 30 fps>"; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

@interface BetterSimCaptureDevice : AVCaptureDevice
@property (nonatomic) AVCaptureDevicePosition cameraPosition;
@property (nonatomic, strong) AVCaptureDeviceFormat *cameraFormat;
@property (nonatomic) CGFloat zoom;
@property (nonatomic) AVCaptureFocusMode cameraFocusMode;
@property (nonatomic) AVCaptureExposureMode cameraExposureMode;
@property (nonatomic) AVCaptureWhiteBalanceMode cameraWhiteBalanceMode;
@property (nonatomic) CGPoint focusPoint;
@property (nonatomic) CGPoint exposurePoint;
@property (nonatomic) float exposureBias;
@property (nonatomic) BOOL monitorsSubjectArea;
@property (nonatomic) BOOL lowLightBoost;
@property (nonatomic) CMTime minFrameDuration;
@property (nonatomic) CMTime maxFrameDuration;
@end

@implementation BetterSimCaptureDevice
- (NSString *)uniqueID { return self.cameraPosition == AVCaptureDevicePositionFront ? @"BetterSimCamera.front" : @"BetterSimCamera.back"; }
- (NSString *)modelID { return @"BetterSimCamera"; }
- (NSString *)localizedName { return self.cameraPosition == AVCaptureDevicePositionFront ? @"Front Camera" : @"Back Camera"; }
- (NSString *)manufacturer { return @"BetterSim"; }
- (AVCaptureDeviceType)deviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (AVCaptureDevicePosition)position { return self.cameraPosition; }
- (BOOL)hasMediaType:(AVMediaType)mediaType { return [mediaType isEqualToString:AVMediaTypeVideo]; }
- (BOOL)supportsAVCaptureSessionPreset:(AVCaptureSessionPreset)preset { return YES; }
- (BOOL)isConnected { return YES; }
- (BOOL)isSuspended { return NO; }
- (NSArray<AVCaptureDevice *> *)linkedDevices { return @[]; }
- (NSArray<AVCaptureDeviceFormat *> *)formats { return @[self.activeFormat]; }
- (AVCaptureDeviceFormat *)activeFormat {
    if (!self.cameraFormat) self.cameraFormat = BetterSimMake(BetterSimDeviceFormat.class);
    return self.cameraFormat;
}
- (void)setActiveFormat:(AVCaptureDeviceFormat *)format {}
- (CMTime)activeVideoMinFrameDuration { return CMTIME_IS_VALID(self.minFrameDuration) ? self.minFrameDuration : CMTimeMake(1, BetterSimFrameRate); }
- (void)setActiveVideoMinFrameDuration:(CMTime)duration { self.minFrameDuration = duration; }
- (CMTime)activeVideoMaxFrameDuration { return CMTIME_IS_VALID(self.maxFrameDuration) ? self.maxFrameDuration : CMTimeMake(1, BetterSimFrameRate); }
- (void)setActiveVideoMaxFrameDuration:(CMTime)duration { self.maxFrameDuration = duration; }
- (BOOL)lockForConfiguration:(NSError **)error { return YES; }
- (void)unlockForConfiguration {}
- (BOOL)isFocusModeSupported:(AVCaptureFocusMode)mode { return YES; }
- (AVCaptureFocusMode)focusMode { return self.cameraFocusMode; }
- (void)setFocusMode:(AVCaptureFocusMode)mode { self.cameraFocusMode = mode; }
- (BOOL)isFocusPointOfInterestSupported { return YES; }
- (CGPoint)focusPointOfInterest { return self.focusPoint; }
- (void)setFocusPointOfInterest:(CGPoint)point { self.focusPoint = point; }
- (BOOL)isAdjustingFocus { return NO; }
- (BOOL)isAutoFocusRangeRestrictionSupported { return NO; }
- (BOOL)isSmoothAutoFocusSupported { return NO; }
- (BOOL)isLockingFocusWithCustomLensPositionSupported { return YES; }
- (float)lensPosition { return 0.5; }
- (void)setFocusModeLockedWithLensPosition:(float)lensPosition completionHandler:(void (^)(CMTime))handler {
    if (handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(CMClockGetTime(CMClockGetHostTimeClock())); });
}
- (BOOL)isExposureModeSupported:(AVCaptureExposureMode)mode { return YES; }
- (AVCaptureExposureMode)exposureMode { return self.cameraExposureMode; }
- (void)setExposureMode:(AVCaptureExposureMode)mode { self.cameraExposureMode = mode; }
- (BOOL)isExposurePointOfInterestSupported { return YES; }
- (CGPoint)exposurePointOfInterest { return self.exposurePoint; }
- (void)setExposurePointOfInterest:(CGPoint)point { self.exposurePoint = point; }
- (BOOL)isAdjustingExposure { return NO; }
- (CMTime)exposureDuration { return CMTimeMake(1, BetterSimFrameRate); }
- (float)ISO { return 100; }
- (float)exposureTargetBias { return self.exposureBias; }
- (float)minExposureTargetBias { return -8; }
- (float)maxExposureTargetBias { return 8; }
- (float)exposureTargetOffset { return 0; }
- (float)lensAperture { return 1.8; }
- (void)setExposureTargetBias:(float)bias completionHandler:(void (^)(CMTime))handler {
    self.exposureBias = bias;
    if (handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(CMClockGetTime(CMClockGetHostTimeClock())); });
}
- (BOOL)isWhiteBalanceModeSupported:(AVCaptureWhiteBalanceMode)mode { return YES; }
- (AVCaptureWhiteBalanceMode)whiteBalanceMode { return self.cameraWhiteBalanceMode; }
- (void)setWhiteBalanceMode:(AVCaptureWhiteBalanceMode)mode { self.cameraWhiteBalanceMode = mode; }
- (BOOL)isAdjustingWhiteBalance { return NO; }
- (BOOL)hasFlash { return NO; }
- (BOOL)isFlashAvailable { return NO; }
- (BOOL)hasTorch { return NO; }
- (BOOL)isTorchAvailable { return NO; }
- (BOOL)isTorchActive { return NO; }
- (float)torchLevel { return 0; }
- (BOOL)isTorchModeSupported:(AVCaptureTorchMode)mode { return mode == AVCaptureTorchModeOff; }
- (AVCaptureTorchMode)torchMode { return AVCaptureTorchModeOff; }
- (void)setTorchMode:(AVCaptureTorchMode)mode {}
- (CGFloat)videoZoomFactor { return MAX(self.zoom, 1); }
- (void)setVideoZoomFactor:(CGFloat)factor { self.zoom = MIN(MAX(factor, 1), 5); }
- (void)rampToVideoZoomFactor:(CGFloat)factor withRate:(float)rate { self.videoZoomFactor = factor; }
- (void)cancelVideoZoomRamp {}
- (BOOL)isRampingVideoZoom { return NO; }
- (CGFloat)minAvailableVideoZoomFactor { return 1; }
- (CGFloat)maxAvailableVideoZoomFactor { return 5; }
- (CGFloat)displayVideoZoomFactorMultiplier { return 1; }
- (NSArray<NSNumber *> *)virtualDeviceSwitchOverVideoZoomFactors { return @[]; }
- (BOOL)isSubjectAreaChangeMonitoringEnabled { return self.monitorsSubjectArea; }
- (void)setSubjectAreaChangeMonitoringEnabled:(BOOL)enabled { self.monitorsSubjectArea = enabled; }
- (BOOL)isLowLightBoostSupported { return NO; }
- (BOOL)isLowLightBoostEnabled { return NO; }
- (BOOL)automaticallyEnablesLowLightBoostWhenAvailable { return self.lowLightBoost; }
- (void)setAutomaticallyEnablesLowLightBoostWhenAvailable:(BOOL)enabled { self.lowLightBoost = enabled; }
- (BOOL)isVirtualDevice { return NO; }
- (NSArray<AVCaptureDevice *> *)constituentDevices { return @[]; }
- (AVCaptureDevice *)activePrimaryConstituentDevice { return nil; }
- (AVCaptureColorSpace)activeColorSpace { return AVCaptureColorSpace_sRGB; }
- (void)setActiveColorSpace:(AVCaptureColorSpace)space {}
- (BOOL)isVideoHDREnabled { return NO; }
- (BOOL)automaticallyAdjustsVideoHDREnabled { return NO; }
- (void)setAutomaticallyAdjustsVideoHDREnabled:(BOOL)enabled {}
- (BOOL)isGlobalToneMappingEnabled { return NO; }
- (AVCaptureDeviceFormat *)activeDepthDataFormat { return nil; }
- (NSString *)description { return [NSString stringWithFormat:@"<BetterSimCaptureDevice %@>", self.localizedName]; }
- (NSString *)debugDescription { return self.description; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

static BetterSimCaptureDevice *BetterSimCamera(AVCaptureDevicePosition position) {
    static BetterSimCaptureDevice *back, *front;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        back = BetterSimMake(BetterSimCaptureDevice.class);
        back.cameraPosition = AVCaptureDevicePositionBack;
        back.cameraFocusMode = AVCaptureFocusModeContinuousAutoFocus;
        back.cameraExposureMode = AVCaptureExposureModeContinuousAutoExposure;
        back.focusPoint = back.exposurePoint = CGPointMake(0.5, 0.5);
        back.minFrameDuration = back.maxFrameDuration = kCMTimeInvalid;
        front = BetterSimMake(BetterSimCaptureDevice.class);
        front.cameraPosition = AVCaptureDevicePositionFront;
        front.cameraFocusMode = AVCaptureFocusModeContinuousAutoFocus;
        front.cameraExposureMode = AVCaptureExposureModeContinuousAutoExposure;
        front.focusPoint = front.exposurePoint = CGPointMake(0.5, 0.5);
        front.minFrameDuration = front.maxFrameDuration = kCMTimeInvalid;
    });
    return position == AVCaptureDevicePositionFront ? front : back;
}

@interface BetterSimDeviceInput : AVCaptureDeviceInput
@property (nonatomic, strong) AVCaptureDevice *camera;
@property (nonatomic) BOOL unifiedExposure;
@end

@implementation BetterSimDeviceInput
- (AVCaptureDevice *)device { return self.camera; }
- (NSArray<AVCaptureInputPort *> *)ports { return @[]; }
- (BOOL)unifiedAutoExposureDefaultsEnabled { return self.unifiedExposure; }
- (void)setUnifiedAutoExposureDefaultsEnabled:(BOOL)enabled { self.unifiedExposure = enabled; }
- (CMTime)videoMinFrameDurationOverride { return kCMTimeInvalid; }
- (void)setVideoMinFrameDurationOverride:(CMTime)duration {}
- (NSString *)description { return [NSString stringWithFormat:@"<BetterSimDeviceInput %@>", self.camera.localizedName]; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

static id BetterSimMakeInput(AVCaptureDevice *device) {
    BetterSimDeviceInput *input = BetterSimMake(BetterSimDeviceInput.class);
    input.camera = device;
    return input;
}

@interface BetterSimConnection : AVCaptureConnection
@property (nonatomic, weak) AVCaptureOutput *owner;
@property (nonatomic, weak) AVCaptureVideoPreviewLayer *layer;
@property (nonatomic) CGFloat rotation;
@property (nonatomic) BOOL mirrored;
@property (nonatomic) BOOL adjustsMirroring;
@property (nonatomic) BOOL off;
@property (nonatomic) AVCaptureVideoStabilizationMode stabilization;
@end

@implementation BetterSimConnection
- (NSArray<AVCaptureInputPort *> *)inputPorts { return @[]; }
- (AVCaptureOutput *)output { return self.owner; }
- (AVCaptureVideoPreviewLayer *)videoPreviewLayer { return self.layer; }
- (BOOL)isEnabled { return !self.off; }
- (void)setEnabled:(BOOL)enabled { self.off = !enabled; }
- (BOOL)isActive { return YES; }
- (NSArray *)audioChannels { return @[]; }
- (BOOL)isVideoMirroringSupported { return YES; }
- (BOOL)isVideoMirrored { return self.mirrored; }
- (void)setVideoMirrored:(BOOL)mirrored { self.mirrored = mirrored; }
- (BOOL)automaticallyAdjustsVideoMirroring { return self.adjustsMirroring; }
- (void)setAutomaticallyAdjustsVideoMirroring:(BOOL)adjusts { self.adjustsMirroring = adjusts; }
- (BOOL)isVideoOrientationSupported { return YES; }
- (AVCaptureVideoOrientation)videoOrientation {
    long angle = lround(self.rotation) % 360;
    if (angle == 90) return AVCaptureVideoOrientationPortrait;
    if (angle == 180) return AVCaptureVideoOrientationLandscapeLeft;
    if (angle == 270) return AVCaptureVideoOrientationPortraitUpsideDown;
    return AVCaptureVideoOrientationLandscapeRight;
}
- (void)setVideoOrientation:(AVCaptureVideoOrientation)orientation {
    switch (orientation) {
        case AVCaptureVideoOrientationPortrait: self.rotation = 90; break;
        case AVCaptureVideoOrientationLandscapeLeft: self.rotation = 180; break;
        case AVCaptureVideoOrientationPortraitUpsideDown: self.rotation = 270; break;
        default: self.rotation = 0; break;
    }
}
- (BOOL)isVideoRotationAngleSupported:(CGFloat)angle { return YES; }
- (CGFloat)videoRotationAngle { return self.rotation; }
- (void)setVideoRotationAngle:(CGFloat)angle { self.rotation = angle; }
- (BOOL)isVideoStabilizationSupported { return NO; }
- (AVCaptureVideoStabilizationMode)preferredVideoStabilizationMode { return self.stabilization; }
- (void)setPreferredVideoStabilizationMode:(AVCaptureVideoStabilizationMode)mode { self.stabilization = mode; }
- (AVCaptureVideoStabilizationMode)activeVideoStabilizationMode { return AVCaptureVideoStabilizationModeOff; }
- (BOOL)isCameraIntrinsicMatrixDeliverySupported { return NO; }
- (BOOL)isCameraIntrinsicMatrixDeliveryEnabled { return NO; }
- (void)setCameraIntrinsicMatrixDeliveryEnabled:(BOOL)enabled {}
- (NSString *)description { return [NSString stringWithFormat:@"<BetterSimConnection rotation %.0f>", self.rotation]; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

static const void *BetterSimConnectionKey = &BetterSimConnectionKey;

/// One connection per output or preview layer. Previews start in portrait like the real thing, and data outputs in
/// the sensor's landscape orientation.
static BetterSimConnection *BetterSimConnectionFor(id owner, BOOL preview) {
    @synchronized (owner) {
        BetterSimConnection *connection = objc_getAssociatedObject(owner, BetterSimConnectionKey);
        if (!connection) {
            connection = BetterSimMake(BetterSimConnection.class);
            connection.rotation = preview ? 90 : 0;
            connection.adjustsMirroring = YES;
            if (preview) connection.layer = owner; else connection.owner = owner;
            objc_setAssociatedObject(owner, BetterSimConnectionKey, connection, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return connection;
    }
}

@interface BetterSimResolvedSettings : AVCaptureResolvedPhotoSettings
@property (nonatomic) int64_t identifier;
@property (nonatomic) CMVideoDimensions dimensions;
@end

@implementation BetterSimResolvedSettings
- (int64_t)uniqueID { return self.identifier; }
- (CMVideoDimensions)photoDimensions { return self.dimensions; }
- (CMVideoDimensions)rawPhotoDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)previewDimensions { return self.dimensions; }
- (CMVideoDimensions)embeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)rawEmbeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)livePhotoMovieDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)portraitEffectsMatteDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)deferredPhotoProxyDimensions { return (CMVideoDimensions){0, 0}; }
- (BOOL)isFlashEnabled { return NO; }
- (BOOL)isRedEyeReductionEnabled { return NO; }
- (BOOL)isStillImageStabilizationEnabled { return NO; }
- (BOOL)isDualCameraFusionEnabled { return NO; }
- (BOOL)isVirtualDeviceFusionEnabled { return NO; }
- (BOOL)isContentAwareDistortionCorrectionEnabled { return NO; }
- (BOOL)isFastCapturePrioritizationEnabled { return NO; }
- (NSUInteger)expectedPhotoCount { return 1; }
- (CMTimeRange)photoProcessingTimeRange { return CMTimeRangeMake(kCMTimeZero, CMTimeMake(1, 10)); }
- (NSString *)description { return [NSString stringWithFormat:@"<BetterSimResolvedSettings %lld>", self.identifier]; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

/// What a camera would say about its exposure. Apps work out how bright the scene is from these, and VisionKit's
/// scanner crashes without them.
static NSDictionary *BetterSimExif(void) {
    return @{
        (id)kCGImagePropertyExifFNumber: @1.8,
        (id)kCGImagePropertyExifExposureTime: @(1.0 / BetterSimFrameRate),
        (id)kCGImagePropertyExifISOSpeedRatings: @[@100],
        (id)kCGImagePropertyExifBrightnessValue: @3,
        (id)kCGImagePropertyExifExposureBiasValue: @0,
    };
}

@interface BetterSimPhoto : AVCapturePhoto
@property (nonatomic, strong) NSData *data;
@property (nonatomic) CGImageRef image;
@property (nonatomic, strong) AVCaptureResolvedPhotoSettings *settings;
@property (nonatomic) CMTime time;
@property (nonatomic) CVPixelBufferRef buffer;
@end

@implementation BetterSimPhoto
- (NSData *)fileDataRepresentation { return self.data; }
- (NSData *)fileDataRepresentationWithCustomizer:(id<AVCapturePhotoFileDataRepresentationCustomizer>)customizer { return self.data; }
- (NSData *)fileDataRepresentationWithReplacementMetadata:(NSDictionary *)metadata replacementEmbeddedThumbnailPhotoFormat:(NSDictionary *)format replacementEmbeddedThumbnailPixelBuffer:(CVPixelBufferRef)buffer replacementDepthData:(AVDepthData *)depthData {
    return self.data;
}
- (CGImageRef)CGImageRepresentation { return self.image; }
- (CGImageRef)previewCGImageRepresentation { return self.image; }
- (CVPixelBufferRef)pixelBuffer { return self.buffer; }
- (CVPixelBufferRef)previewPixelBuffer { return self.buffer; }
- (NSDictionary<NSString *, id> *)metadata { return @{(NSString *)kCGImagePropertyOrientation: @1, (NSString *)kCGImagePropertyExifDictionary: BetterSimExif()}; }
- (CMTime)timestamp { return self.time; }
- (AVCaptureResolvedPhotoSettings *)resolvedSettings { return self.settings; }
- (NSInteger)photoCount { return 1; }
- (BOOL)isRawPhoto { return NO; }
- (AVDepthData *)depthData { return nil; }
- (AVPortraitEffectsMatte *)portraitEffectsMatte { return nil; }
- (AVCameraCalibrationData *)cameraCalibrationData { return nil; }
- (AVCaptureDeviceType)sourceDeviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (NSDictionary *)embeddedThumbnailPhotoFormat { return nil; }
- (AVCaptureBracketedStillImageSettings *)bracketSettings { return nil; }
- (NSInteger)sequenceCount { return 1; }
- (AVCaptureLensStabilizationStatus)lensStabilizationStatus { return AVCaptureLensStabilizationStatusUnsupported; }
- (BOOL)isConstantColorFallbackPhoto { return NO; }
- (AVSemanticSegmentationMatte *)semanticSegmentationMatteForType:(AVSemanticSegmentationMatteType)type { return nil; }
- (NSString *)description { return [NSString stringWithFormat:@"<BetterSimPhoto %lu bytes>", (unsigned long)self.data.length]; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
- (void)setImage:(CGImageRef)image {
    if (image) CGImageRetain(image);
    if (_image) CGImageRelease(_image);
    _image = image;
}
- (void)setBuffer:(CVPixelBufferRef)buffer {
    if (buffer) CVPixelBufferRetain(buffer);
    if (_buffer) CVPixelBufferRelease(_buffer);
    _buffer = buffer;
}
@end

@interface BetterSimCodeObject : AVMetadataMachineReadableCodeObject
@property (nonatomic, copy) AVMetadataObjectType codeType;
@property (nonatomic, copy) NSString *code;
@property (nonatomic) CGRect box;
@property (nonatomic, copy) NSArray<NSDictionary *> *points;
@property (nonatomic) CMTime when;
@end

@implementation BetterSimCodeObject
- (AVMetadataObjectType)type { return self.codeType; }
- (NSString *)stringValue { return self.code; }
- (CGRect)bounds { return self.box; }
- (NSArray<NSDictionary *> *)corners { return self.points; }
- (CMTime)time { return self.when; }
- (CMTime)duration { return kCMTimeInvalid; }
- (CIBarcodeDescriptor *)descriptor { return nil; }
- (NSInteger)groupID { return 0; }
- (NSInteger)objectID { return 0; }
- (BOOL)isFixedFocus { return NO; }
- (NSString *)description { return [NSString stringWithFormat:@"<BetterSimCodeObject %@ %@>", self.codeType, self.code]; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)(__bridge void *)self; }
@end

static NSArray<NSDictionary *> *BetterSimPoints(NSArray<NSValue *> *corners) {
    NSMutableArray *points = [NSMutableArray array];
    for (NSValue *corner in corners) {
        CFDictionaryRef point = CGPointCreateDictionaryRepresentation(corner.CGPointValue);
        [points addObject:(__bridge_transfer NSDictionary *)point];
    }
    return points;
}

static NSArray<NSValue *> *BetterSimCorners(CGRect rect) {
    return @[[NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(rect), CGRectGetMinY(rect))], [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(rect), CGRectGetMinY(rect))],
             [NSValue valueWithCGPoint:CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect))], [NSValue valueWithCGPoint:CGPointMake(CGRectGetMinX(rect), CGRectGetMaxY(rect))]];
}

/// A scanned code, with its bounds and corners in the frame's own coordinates, from 0 to 1 with the origin at the top
/// left of the picture as it's shown.
static BetterSimCodeObject *BetterSimMakeCode(AVMetadataObjectType type, NSString *code, CGRect box, NSArray<NSValue *> *corners) {
    BetterSimCodeObject *object = BetterSimMake(BetterSimCodeObject.class);
    object.codeType = type;
    object.code = code;
    object.box = box;
    object.points = BetterSimPoints(corners);
    object.when = CMClockGetTime(CMClockGetHostTimeClock());
    return object;
}

#pragma mark - Sessions

static const void *BetterSimInputsKey = &BetterSimInputsKey;
static const void *BetterSimRunningKey = &BetterSimRunningKey;
static const void *BetterSimLayersKey = &BetterSimLayersKey;
static const void *BetterSimSessionKey = &BetterSimSessionKey;
static const void *BetterSimSettingsKey = &BetterSimSettingsKey;
static const void *BetterSimPresetKey = &BetterSimPresetKey;
static const void *BetterSimBusyKey = &BetterSimBusyKey;
static const void *BetterSimContentKey = &BetterSimContentKey;
static const void *BetterSimTypesKey = &BetterSimTypesKey;
static const void *BetterSimInterestKey = &BetterSimInterestKey;
static const void *BetterSimScanTimeKey = &BetterSimScanTimeKey;
static const void *BetterSimScanBusyKey = &BetterSimScanBusyKey;
static const void *BetterSimRecorderKey = &BetterSimRecorderKey;
static const void *BetterSimMovieSettingsKey = &BetterSimMovieSettingsKey;
static const void *BetterSimSoundTimeKey = &BetterSimSoundTimeKey;

static NSLock *BetterSimLock;
static NSHashTable<AVCaptureSession *> *BetterSimRunningSessions;
static NSCondition *BetterSimWake;

static NSMutableArray<AVCaptureInput *> *BetterSimInputs(AVCaptureSession *session) {
    @synchronized (session) {
        NSMutableArray *inputs = objc_getAssociatedObject(session, BetterSimInputsKey);
        if (!inputs) {
            inputs = [NSMutableArray array];
            objc_setAssociatedObject(session, BetterSimInputsKey, inputs, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return inputs;
    }
}

static BOOL BetterSimUsesCamera(AVCaptureSession *session) {
    if (!session) return NO;
    @synchronized (session) {
        return [objc_getAssociatedObject(session, BetterSimInputsKey) count] > 0;
    }
}

static AVCaptureSession *BetterSimSessionOf(id outputOrLayer) {
    return BetterSimWeak(outputOrLayer, BetterSimSessionKey);
}

static BetterSimCaptureDevice *BetterSimDeviceOf(AVCaptureSession *session) {
    @synchronized (session) {
        for (AVCaptureInput *input in objc_getAssociatedObject(session, BetterSimInputsKey)) {
            if ([input isKindOfClass:BetterSimDeviceInput.class]) return (BetterSimCaptureDevice *)[(BetterSimDeviceInput *)input camera];
        }
    }
    return nil;
}

static NSArray<AVCaptureVideoPreviewLayer *> *BetterSimLayers(AVCaptureSession *session) {
    NSHashTable *layers = objc_getAssociatedObject(session, BetterSimLayersKey);
    @synchronized (layers) {
        return layers.allObjects ?: @[];
    }
}

static void BetterSimRegisterLayer(AVCaptureVideoPreviewLayer *layer, AVCaptureSession *session) {
    BetterSimSetWeak(layer, BetterSimSessionKey, session);
    if (!session) return;
    NSHashTable *layers;
    @synchronized (session) {
        layers = objc_getAssociatedObject(session, BetterSimLayersKey);
        if (!layers) {
            layers = [NSHashTable weakObjectsHashTable];
            objc_setAssociatedObject(session, BetterSimLayersKey, layers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    @synchronized (layers) {
        [layers addObject:layer];
    }
}

static BetterSimMovieRecorder *BetterSimRecorderOf(AVCaptureOutput *output) {
    @synchronized (output) {
        return objc_getAssociatedObject(output, BetterSimRecorderKey);
    }
}

/// A recording ends when its session stops, or when the camera or the output is taken out of it.
static void BetterSimFinishRecordings(AVCaptureSession *session) {
    for (AVCaptureOutput *output in session.outputs) [BetterSimRecorderOf(output) finish];
}

static BOOL BetterSimIsRunning(AVCaptureSession *session) {
    return [objc_getAssociatedObject(session, BetterSimRunningKey) boolValue];
}

static void BetterSimSetRunning(AVCaptureSession *session, BOOL running) {
    if (BetterSimIsRunning(session) == running) return;
    if (!running) BetterSimFinishRecordings(session);
    [session willChangeValueForKey:@"running"];
    objc_setAssociatedObject(session, BetterSimRunningKey, @(running), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [session didChangeValueForKey:@"running"];
    [BetterSimLock lock];
    if (running) [BetterSimRunningSessions addObject:session]; else [BetterSimRunningSessions removeObject:session];
    [BetterSimLock unlock];
    [BetterSimWake lock];
    [BetterSimWake broadcast];
    [BetterSimWake unlock];
    NSString *name = running ? AVCaptureSessionDidStartRunningNotification : AVCaptureSessionDidStopRunningNotification;
    [NSNotificationCenter.defaultCenter postNotificationName:name object:session];
}

static NSArray<AVCaptureSession *> *BetterSimSessions(void) {
    [BetterSimLock lock];
    NSArray *sessions = BetterSimRunningSessions.allObjects;
    [BetterSimLock unlock];
    return sessions;
}

#pragma mark - Frames

static CGImageRef BetterSimLatest;

static void BetterSimStore(CGImageRef image) {
    [BetterSimLock lock];
    if (image) CGImageRetain(image);
    if (BetterSimLatest) CGImageRelease(BetterSimLatest);
    BetterSimLatest = image;
    [BetterSimLock unlock];
}

/// The newest frame, retained for the caller.
static CGImageRef BetterSimCopyLatest(void) {
    [BetterSimLock lock];
    CGImageRef image = BetterSimLatest;
    if (image) CGImageRetain(image);
    [BetterSimLock unlock];
    return image;
}

/// Crops the middle of the frame for digital zoom, and to portrait when the connection is turned to portrait, so the
/// picture stays upright the way it would on a phone held that way.
static CGImageRef BetterSimCopyShaped(CGImageRef image, CGFloat zoom, BOOL portrait) {
    CGFloat width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    CGFloat cropWidth = width, cropHeight = height;
    if (portrait && width > height) cropWidth = height * height / width;
    zoom = MAX(zoom, 1);
    cropWidth /= zoom;
    cropHeight /= zoom;
    if (cropWidth >= width - 0.5 && cropHeight >= height - 0.5) return CGImageRetain(image);
    CGRect crop = CGRectIntegral(CGRectMake((width - cropWidth) / 2, (height - cropHeight) / 2, cropWidth, cropHeight));
    return CGImageCreateWithImageInRect(image, crop);
}

static CGColorSpaceRef BetterSimColorSpace(void) {
    static CGColorSpaceRef space;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    return space;
}

static BOOL BetterSimIsPortrait(BetterSimConnection *connection) {
    long angle = lround(connection.rotation) % 360;
    return angle == 90 || angle == 270;
}

/// Frames keep the camera's full size when they're zoomed or turned to portrait, as a phone's do.
static CMVideoDimensions BetterSimSize(BOOL portrait) {
    return portrait ? (CMVideoDimensions){BetterSimHeight, BetterSimWidth} : (CMVideoDimensions){BetterSimWidth, BetterSimHeight};
}

static CVPixelBufferRef BetterSimCopyPixelBuffer(CGImageRef image, CMVideoDimensions size, OSType format, BOOL mirrored) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:@{kCIContextWorkingColorSpace: (__bridge id)BetterSimColorSpace()}]; });
    size_t width = (size_t)size.width, height = (size_t)size.height;
    NSDictionary *attributes = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}, (id)kCVPixelBufferCGImageCompatibilityKey: @YES, (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES};
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, (__bridge CFDictionaryRef)attributes, &buffer) != kCVReturnSuccess) return NULL;
    CIImage *source = [CIImage imageWithCGImage:image];
    CGFloat scaleX = (CGFloat)width / CGImageGetWidth(image), scaleY = (CGFloat)height / CGImageGetHeight(image);
    if (scaleX != 1 || scaleY != 1) source = [source.imageByClampingToExtent imageByApplyingTransform:CGAffineTransformMakeScale(scaleX, scaleY)];
    if (mirrored) source = [source imageByApplyingTransform:CGAffineTransformMake(-1, 0, 0, 1, width, 0)];
    [context render:source toCVPixelBuffer:buffer bounds:CGRectMake(0, 0, width, height) colorSpace:BetterSimColorSpace()];
    return buffer;
}

/// The same for photos, which are images.
static CGImageRef BetterSimCopyResized(CGImageRef image, CMVideoDimensions size, BOOL mirrored) {
    if (!mirrored && CGImageGetWidth(image) == (size_t)size.width && CGImageGetHeight(image) == (size_t)size.height) return CGImageRetain(image);
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)size.width, (size_t)size.height, 8, 0, BetterSimColorSpace(), (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    if (!context) return CGImageRetain(image);
    if (mirrored) CGContextConcatCTM(context, CGAffineTransformMake(-1, 0, 0, 1, size.width, 0));
    CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
    CGContextDrawImage(context, CGRectMake(0, 0, size.width, size.height), image);
    CGImageRef resized = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return resized;
}

static CMSampleBufferRef BetterSimCopySampleBuffer(CVPixelBufferRef buffer) {
    CMVideoFormatDescriptionRef description = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, buffer, &description) != noErr) return NULL;
    CMSampleTimingInfo timing = {CMTimeMake(1, BetterSimFrameRate), CMClockGetTime(CMClockGetHostTimeClock()), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, buffer, description, &timing, &sample);
    CFRelease(description);
    if (!sample) return NULL;
    CMSetAttachment(sample, kCGImagePropertyExifDictionary, (__bridge CFDictionaryRef)BetterSimExif(), kCMAttachmentMode_ShouldPropagate);
    // The picture never shakes, and VisionKit's scanner only reads steady ones.
    CMSetAttachment(sample, CFSTR("SceneStabilityMetric"), (__bridge CFNumberRef)@1.0, kCMAttachmentMode_ShouldPropagate);
    return sample;
}

static OSType BetterSimPixelFormat(NSDictionary *settings) {
    NSNumber *format = settings[(id)kCVPixelBufferPixelFormatTypeKey];
    return format ? format.unsignedIntValue : kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
}

/// The size of a video data output's frames: its own, if the app asked for one, or the camera's.
static CMVideoDimensions BetterSimFrameSize(AVCaptureVideoDataOutput *output) {
    NSDictionary *settings = objc_getAssociatedObject(output, BetterSimSettingsKey);
    int32_t width = [settings[(id)kCVPixelBufferWidthKey] intValue], height = [settings[(id)kCVPixelBufferHeightKey] intValue];
    BOOL standard = (width == BetterSimWidth && height == BetterSimHeight) || (width == BetterSimHeight && height == BetterSimWidth);
    if (width > 0 && height > 0 && !standard) return (CMVideoDimensions){width, height};
    return BetterSimSize(BetterSimIsPortrait(BetterSimConnectionFor(output, NO)));
}

static void BetterSimFeed(AVCaptureVideoDataOutput *output, CGImageRef frame, BetterSimCaptureDevice *device) {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate = output.sampleBufferDelegate;
    dispatch_queue_t queue = output.sampleBufferCallbackQueue;
    if (!delegate || !queue || ![delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) return;
    @synchronized (output) {
        if ([objc_getAssociatedObject(output, BetterSimBusyKey) boolValue] && output.alwaysDiscardsLateVideoFrames) return;
        objc_setAssociatedObject(output, BetterSimBusyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BetterSimConnection *connection = BetterSimConnectionFor(output, NO);
    if (!connection.isEnabled) {
        @synchronized (output) { objc_setAssociatedObject(output, BetterSimBusyKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        return;
    }
    CGImageRef shaped = BetterSimCopyShaped(frame, device.videoZoomFactor, BetterSimIsPortrait(connection));
    CVPixelBufferRef buffer = BetterSimCopyPixelBuffer(shaped, BetterSimFrameSize(output), BetterSimPixelFormat(output.videoSettings), connection.isVideoMirrored);
    CGImageRelease(shaped);
    CMSampleBufferRef sample = buffer ? BetterSimCopySampleBuffer(buffer) : NULL;
    if (buffer) CVPixelBufferRelease(buffer);
    if (!sample) {
        @synchronized (output) { objc_setAssociatedObject(output, BetterSimBusyKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        return;
    }
    dispatch_async(queue, ^{
        [delegate captureOutput:output didOutputSampleBuffer:sample fromConnection:connection];
        CFRelease(sample);
        @synchronized (output) { objc_setAssociatedObject(output, BetterSimBusyKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    });
}

static CALayerContentsGravity BetterSimGravity(AVLayerVideoGravity gravity) {
    if ([gravity isEqualToString:AVLayerVideoGravityResizeAspectFill]) return kCAGravityResizeAspectFill;
    if ([gravity isEqualToString:AVLayerVideoGravityResize]) return kCAGravityResize;
    return kCAGravityResizeAspect;
}

static void BetterSimShow(CGImageRef frame, AVCaptureVideoPreviewLayer *layer, BetterSimCaptureDevice *device) {
    CALayer *content = objc_getAssociatedObject(layer, BetterSimContentKey);
    if (!content) {
        content = [CALayer layer];
        content.name = @"BetterSimCamera";
        content.masksToBounds = YES;
        [layer insertSublayer:content atIndex:0];
        objc_setAssociatedObject(layer, BetterSimContentKey, content, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    BetterSimConnection *connection = BetterSimConnectionFor(layer, YES);
    BOOL mirrored = connection.automaticallyAdjustsVideoMirroring ? device.position == AVCaptureDevicePositionFront : connection.isVideoMirrored;
    CGImageRef shaped = BetterSimCopyShaped(frame, device.videoZoomFactor, NO);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    content.frame = layer.bounds;
    content.contentsGravity = BetterSimGravity(layer.videoGravity);
    content.contents = (__bridge id)shaped;
    content.transform = mirrored ? CATransform3DMakeScale(-1, 1, 1) : CATransform3DIdentity;
    [CATransaction commit];
    CGImageRelease(shaped);
}

#pragma mark - Codes

static NSDictionary<VNBarcodeSymbology, AVMetadataObjectType> *BetterSimSymbologies(void) {
    static NSDictionary *symbologies;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        symbologies = @{
            VNBarcodeSymbologyQR: AVMetadataObjectTypeQRCode,
            VNBarcodeSymbologyAztec: AVMetadataObjectTypeAztecCode,
            VNBarcodeSymbologyDataMatrix: AVMetadataObjectTypeDataMatrixCode,
            VNBarcodeSymbologyPDF417: AVMetadataObjectTypePDF417Code,
            VNBarcodeSymbologyEAN13: AVMetadataObjectTypeEAN13Code,
            VNBarcodeSymbologyEAN8: AVMetadataObjectTypeEAN8Code,
            VNBarcodeSymbologyUPCE: AVMetadataObjectTypeUPCECode,
            VNBarcodeSymbologyCode128: AVMetadataObjectTypeCode128Code,
            VNBarcodeSymbologyCode39: AVMetadataObjectTypeCode39Code,
            VNBarcodeSymbologyCode39Checksum: AVMetadataObjectTypeCode39Mod43Code,
            VNBarcodeSymbologyCode39FullASCII: AVMetadataObjectTypeCode39Code,
            VNBarcodeSymbologyCode39FullASCIIChecksum: AVMetadataObjectTypeCode39Mod43Code,
            VNBarcodeSymbologyCode93: AVMetadataObjectTypeCode93Code,
            VNBarcodeSymbologyCode93i: AVMetadataObjectTypeCode93Code,
            VNBarcodeSymbologyITF14: AVMetadataObjectTypeITF14Code,
            VNBarcodeSymbologyI2of5: AVMetadataObjectTypeInterleaved2of5Code,
            VNBarcodeSymbologyI2of5Checksum: AVMetadataObjectTypeInterleaved2of5Code,
        }.mutableCopy;
        if (@available(iOS 15.4, *)) {
            [(NSMutableDictionary *)symbologies addEntriesFromDictionary:@{
                VNBarcodeSymbologyCodabar: AVMetadataObjectTypeCodabarCode,
                VNBarcodeSymbologyGS1DataBar: AVMetadataObjectTypeGS1DataBarCode,
                VNBarcodeSymbologyGS1DataBarExpanded: AVMetadataObjectTypeGS1DataBarExpandedCode,
                VNBarcodeSymbologyGS1DataBarLimited: AVMetadataObjectTypeGS1DataBarLimitedCode,
                VNBarcodeSymbologyMicroQR: AVMetadataObjectTypeMicroQRCode,
                VNBarcodeSymbologyMicroPDF417: AVMetadataObjectTypeMicroPDF417Code,
            }];
        }
    });
    return symbologies;
}

static NSArray<AVMetadataObjectType> *BetterSimCodeTypes(void) {
    return [[NSSet setWithArray:BetterSimSymbologies().allValues].allObjects sortedArrayUsingSelector:@selector(compare:)];
}

/// Vision's barcode detectors expect the Neural Engine, which the Simulator doesn't have. Revisions 3 and 4 find
/// nothing there, revision 2 works when it's told to use the CPU, and revision 1 just works. Nil means neither ran.
static NSArray<VNBarcodeObservation *> *BetterSimDetectBarcodes(CGImageRef frame) {
    static _Atomic NSUInteger working;
    for (NSNumber *revision in @[@2, @1]) {
        NSUInteger number = revision.unsignedIntegerValue;
        if ((working && working != number) || ![VNDetectBarcodesRequest.supportedRevisions containsIndex:number]) continue;
        VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
        request.revision = number;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        request.usesCPUOnly = YES;
#pragma clang diagnostic pop
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:frame options:@{}];
        if ([handler performRequests:@[request] error:nil]) {
            working = number;
            return request.results ?: @[];
        }
    }
    return nil;
}

static NSValue *BetterSimFlipped(CGPoint point) {
    return [NSValue valueWithCGPoint:CGPointMake(point.x, 1 - point.y)];
}

/// Finds codes with Vision. Should Vision fail to run at all, QR codes are still found with Core Image.
static NSArray<BetterSimCodeObject *> *BetterSimFindCodes(CGImageRef frame, NSSet<AVMetadataObjectType> *wanted, CGRect interest) {
    NSMutableArray<BetterSimCodeObject *> *found = [NSMutableArray array];
    NSArray<VNBarcodeObservation *> *observations = BetterSimDetectBarcodes(frame);
    // A barcode comes back once for every line Vision read it on, and the camera reports it once.
    NSMutableDictionary<NSArray *, BetterSimCodeObject *> *seen = [NSMutableDictionary dictionary];
    for (VNBarcodeObservation *observation in observations) {
        AVMetadataObjectType type = BetterSimSymbologies()[observation.symbology];
        NSString *code = observation.payloadStringValue;
        if (!type || !code || ![wanted containsObject:type]) continue;
        CGRect box = observation.boundingBox;
        box.origin.y = 1 - box.origin.y - box.size.height;
        BetterSimCodeObject *earlier = seen[@[type, code]];
        if (earlier) {
            earlier.box = CGRectUnion(earlier.box, box);
            earlier.points = BetterSimPoints(BetterSimCorners(earlier.box));
            continue;
        }
        NSArray *corners = @[BetterSimFlipped(observation.topLeft), BetterSimFlipped(observation.topRight), BetterSimFlipped(observation.bottomRight), BetterSimFlipped(observation.bottomLeft)];
        BetterSimCodeObject *object = BetterSimMakeCode(type, code, box, corners);
        seen[@[type, code]] = object;
        [found addObject:object];
    }
    if (!observations && [wanted containsObject:AVMetadataObjectTypeQRCode]) {
        CGFloat width = CGImageGetWidth(frame), height = CGImageGetHeight(frame);
        CIDetector *detector = [CIDetector detectorOfType:CIDetectorTypeQRCode context:nil options:@{CIDetectorAccuracy: CIDetectorAccuracyHigh}];
        for (CIQRCodeFeature *feature in [detector featuresInImage:[CIImage imageWithCGImage:frame]]) {
            if (!feature.messageString) continue;
            CGPoint (^normal)(CGPoint) = ^CGPoint(CGPoint point) { return CGPointMake(point.x / width, 1 - point.y / height); };
            CGRect box = CGRectMake(feature.bounds.origin.x / width, 1 - CGRectGetMaxY(feature.bounds) / height, feature.bounds.size.width / width, feature.bounds.size.height / height);
            NSArray *corners = @[[NSValue valueWithCGPoint:normal(feature.topLeft)], [NSValue valueWithCGPoint:normal(feature.topRight)],
                                 [NSValue valueWithCGPoint:normal(feature.bottomRight)], [NSValue valueWithCGPoint:normal(feature.bottomLeft)]];
            [found addObject:BetterSimMakeCode(AVMetadataObjectTypeQRCode, feature.messageString, box, corners)];
        }
    }
    NSIndexSet *outside = [found indexesOfObjectsPassingTest:^BOOL(BetterSimCodeObject *object, NSUInteger index, BOOL *stop) {
        return !CGRectContainsPoint(interest, CGPointMake(CGRectGetMidX(object.box), CGRectGetMidY(object.box)));
    }];
    [found removeObjectsAtIndexes:outside];
    return found;
}

/// Scans about ten times a second, one scan at a time, and only tells the app when there's a code to report.
static void BetterSimScan(AVCaptureMetadataOutput *output, CGImageRef frame, BetterSimCaptureDevice *device) {
    id<AVCaptureMetadataOutputObjectsDelegate> delegate = output.metadataObjectsDelegate;
    dispatch_queue_t queue = output.metadataObjectsCallbackQueue;
    NSArray<AVMetadataObjectType> *types = objc_getAssociatedObject(output, BetterSimTypesKey);
    if (!delegate || !queue || types.count == 0 || ![delegate respondsToSelector:@selector(captureOutput:didOutputMetadataObjects:fromConnection:)]) return;
    @synchronized (output) {
        NSDate *last = objc_getAssociatedObject(output, BetterSimScanTimeKey);
        if ([objc_getAssociatedObject(output, BetterSimScanBusyKey) boolValue] || (last && -last.timeIntervalSinceNow < 0.1)) return;
        objc_setAssociatedObject(output, BetterSimScanTimeKey, [NSDate date], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(output, BetterSimScanBusyKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    static dispatch_queue_t scanning;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ scanning = dispatch_queue_create("local.bettersim.camera.codes", DISPATCH_QUEUE_SERIAL); });
    CGImageRef shaped = BetterSimCopyShaped(frame, device.videoZoomFactor, NO);
    NSValue *interest = objc_getAssociatedObject(output, BetterSimInterestKey);
    NSSet *wanted = [NSSet setWithArray:types];
    BetterSimConnection *connection = BetterSimConnectionFor(output, NO);
    dispatch_async(scanning, ^{
        NSArray *codes = BetterSimFindCodes(shaped, wanted, interest ? interest.CGRectValue : CGRectMake(0, 0, 1, 1));
        CGImageRelease(shaped);
        @synchronized (output) { objc_setAssociatedObject(output, BetterSimScanBusyKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
        if (codes.count == 0) return;
        dispatch_async(queue, ^{ [delegate captureOutput:output didOutputMetadataObjects:codes fromConnection:connection]; });
    });
}

#pragma mark - Movies

static BOOL BetterSimHasMicrophone(AVCaptureSession *session) {
    for (AVCaptureInput *input in session.inputs) {
        if ([input isKindOfClass:AVCaptureDeviceInput.class] && ![input isKindOfClass:BetterSimDeviceInput.class]
            && [[(AVCaptureDeviceInput *)input device] hasMediaType:AVMediaTypeAudio]) return YES;
    }
    return NO;
}

static void BetterSimRecord(AVCaptureMovieFileOutput *output, CGImageRef frame, BetterSimCaptureDevice *device) {
    BetterSimMovieRecorder *recorder = BetterSimRecorderOf(output);
    if (!recorder) return;
    BetterSimConnection *connection = BetterSimConnectionFor(output, NO);
    // A movie keeps the shape it started with, even if the app turns the connection meanwhile.
    CMVideoDimensions size = recorder.size;
    CGImageRef shaped = BetterSimCopyShaped(frame, device.videoZoomFactor, size.height > size.width);
    CVPixelBufferRef buffer = BetterSimCopyPixelBuffer(shaped, size, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, connection.isVideoMirrored);
    CGImageRelease(shaped);
    if (!buffer) return;
    [recorder append:buffer time:CMClockGetTime(CMClockGetHostTimeClock())];
    CVPixelBufferRelease(buffer);
}

static void BetterSimStartRecording(AVCaptureMovieFileOutput *output, NSURL *url, id<AVCaptureFileOutputRecordingDelegate> delegate) {
    if (!url.isFileURL) [NSException raise:NSInvalidArgumentException format:@"The output file URL has to be a file URL."];
    AVCaptureSession *session = BetterSimSessionOf(output);
    // Starting a new file ends the one before it.
    [BetterSimRecorderOf(output) finish];
    BetterSimConnection *connection = BetterSimConnectionFor(output, NO);
    BetterSimMovieRecorder *recorder = [[BetterSimMovieRecorder alloc] initWithURL:url size:BetterSimSize(BetterSimIsPortrait(connection))
                                                                          settings:objc_getAssociatedObject(output, BetterSimMovieSettingsKey)
                                                                             sound:BetterSimHasMicrophone(session) metadata:output.metadata];
    recorder.maxDuration = output.maxRecordedDuration;
    recorder.maxFileSize = output.maxRecordedFileSize;
    NSArray<AVCaptureConnection *> *connections = @[connection];
    recorder.started = ^(CMTime time) {
        if (@available(iOS 18.2, *)) {
            if ([delegate respondsToSelector:@selector(captureOutput:didStartRecordingToOutputFileAtURL:startPTS:fromConnections:)]) {
                return [delegate captureOutput:output didStartRecordingToOutputFileAtURL:url startPTS:time fromConnections:connections];
            }
        }
        if ([delegate respondsToSelector:@selector(captureOutput:didStartRecordingToOutputFileAtURL:fromConnections:)]) {
            [delegate captureOutput:output didStartRecordingToOutputFileAtURL:url fromConnections:connections];
        }
    };
    recorder.pauseChanged = ^(BOOL paused) {
        if (@available(iOS 18.0, *)) {
            if (paused && [delegate respondsToSelector:@selector(captureOutput:didPauseRecordingToOutputFileAtURL:fromConnections:)]) {
                [delegate captureOutput:output didPauseRecordingToOutputFileAtURL:url fromConnections:connections];
            } else if (!paused && [delegate respondsToSelector:@selector(captureOutput:didResumeRecordingToOutputFileAtURL:fromConnections:)]) {
                [delegate captureOutput:output didResumeRecordingToOutputFileAtURL:url fromConnections:connections];
            }
        }
    };
    __weak BetterSimMovieRecorder *weakRecorder = recorder;
    recorder.finished = ^(NSError *error) {
        @synchronized (output) {
            if (objc_getAssociatedObject(output, BetterSimRecorderKey) == weakRecorder) objc_setAssociatedObject(output, BetterSimRecorderKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [delegate captureOutput:output didFinishRecordingToOutputFileAtURL:url fromConnections:connections error:error];
    };
    @synchronized (output) { objc_setAssociatedObject(output, BetterSimRecorderKey, recorder, OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
    if (!BetterSimIsRunning(session)) [recorder finish];
}

/// Apps that write movies themselves often wait for sound before they start, so a microphone they added is silent
/// rather than missing.
static void BetterSimFeedSilence(AVCaptureAudioDataOutput *output) {
    id<AVCaptureAudioDataOutputSampleBufferDelegate> delegate = output.sampleBufferDelegate;
    dispatch_queue_t queue = output.sampleBufferCallbackQueue;
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeAudio];
    if (!delegate || !queue || !connection || ![delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) return;
    CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
    NSValue *last = objc_getAssociatedObject(output, BetterSimSoundTimeKey);
    CMTime start = last ? last.CMTimeValue : now;
    // After a pause, sound picks up from now instead of catching up.
    if (CMTimeGetSeconds(CMTimeSubtract(now, start)) > 1) start = now;
    CMItemCount frames = (CMItemCount)(CMTimeGetSeconds(CMTimeSubtract(now, start)) * BetterSimSampleRate);
    objc_setAssociatedObject(output, BetterSimSoundTimeKey, [NSValue valueWithCMTime:CMTimeAdd(start, CMTimeMake(frames, BetterSimSampleRate))], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CMSampleBufferRef silence = BetterSimCopySilence(start, frames);
    if (!silence) return;
    dispatch_async(queue, ^{
        [delegate captureOutput:output didOutputSampleBuffer:silence fromConnection:connection];
        CFRelease(silence);
    });
}

static void BetterSimDeliver(CGImageRef frame) {
    static atomic_bool previewPending;
    for (AVCaptureSession *session in BetterSimSessions()) {
        BetterSimCaptureDevice *device = BetterSimDeviceOf(session);
        if (!device) continue;
        for (AVCaptureOutput *output in session.outputs) {
            if ([output isKindOfClass:AVCaptureVideoDataOutput.class]) BetterSimFeed((AVCaptureVideoDataOutput *)output, frame, device);
            if ([output isKindOfClass:AVCaptureMetadataOutput.class]) BetterSimScan((AVCaptureMetadataOutput *)output, frame, device);
            if ([output isKindOfClass:AVCaptureMovieFileOutput.class]) BetterSimRecord((AVCaptureMovieFileOutput *)output, frame, device);
            if ([output isKindOfClass:AVCaptureAudioDataOutput.class]) BetterSimFeedSilence((AVCaptureAudioDataOutput *)output);
        }
    }
    // Previews are drawn on the main thread, and skip a frame rather than queue up behind a busy one.
    if (atomic_exchange(&previewPending, true)) return;
    CGImageRetain(frame);
    dispatch_async(dispatch_get_main_queue(), ^{
        for (AVCaptureSession *session in BetterSimSessions()) {
            BetterSimCaptureDevice *device = BetterSimDeviceOf(session);
            if (!device) continue;
            for (AVCaptureVideoPreviewLayer *layer in BetterSimLayers(session)) BetterSimShow(frame, layer, device);
        }
        CGImageRelease(frame);
        atomic_store(&previewPending, false);
    });
}

#pragma mark - Stream

static BOOL BetterSimReadFully(int socket, void *buffer, size_t length) {
    size_t done = 0;
    while (done < length) {
        ssize_t count = recv(socket, (uint8_t *)buffer + done, length - done, 0);
        if (count > 0) { done += (size_t)count; continue; }
        if (count < 0 && errno == EINTR) continue;
        // A timeout lets the loop notice when every session has stopped, so the Mac camera can turn off.
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) && BetterSimSessions().count > 0) continue;
        return NO;
    }
    return YES;
}

static int BetterSimConnect(void) {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return -1;
    struct sockaddr_in address = {0};
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)BetterSimCameraPort);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    struct timeval timeout = {0, 500000};
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    int on = 1;
    setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on));
    if (connect(sock, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(sock);
        return -1;
    }
    return sock;
}

/// Connects while any session runs, and reads one frame after another. It hangs up when the last session stops.
static void BetterSimStream(void) {
    while (YES) {
        @autoreleasepool {
            [BetterSimWake lock];
            while (BetterSimSessions().count == 0) [BetterSimWake wait];
            [BetterSimWake unlock];
            int sock = BetterSimConnect();
            if (sock < 0) {
                [NSThread sleepForTimeInterval:0.5];
                continue;
            }
            while (BetterSimSessions().count > 0) {
                @autoreleasepool {
                    uint32_t header = 0;
                    if (!BetterSimReadFully(sock, &header, sizeof(header))) break;
                    uint32_t length = ntohl(header);
                    if (length == 0 || length > 32 * 1024 * 1024) break;
                    NSMutableData *jpeg = [NSMutableData dataWithLength:length];
                    if (!BetterSimReadFully(sock, jpeg.mutableBytes, length)) break;
                    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)jpeg, NULL);
                    if (!source) continue;
                    CGImageRef frame = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)@{(id)kCGImageSourceShouldCacheImmediately: @YES});
                    CFRelease(source);
                    if (!frame) continue;
                    BetterSimStore(frame);
                    BetterSimDeliver(frame);
                    CGImageRelease(frame);
                }
            }
            close(sock);
        }
    }
}

#pragma mark - Photos

static NSData *BetterSimEncode(CGImageRef image, AVCapturePhotoSettings *settings) {
    NSString *codec = settings.format[AVVideoCodecKey];
    BOOL heic = [codec isEqualToString:AVVideoCodecTypeHEVC] || [settings.processedFileType isEqualToString:AVFileTypeHEIC];
    NSNumber *quality = settings.format[AVVideoCompressionPropertiesKey][AVVideoQualityKey] ?: @0.9;
    for (UTType *type in heic ? @[UTTypeHEIC, UTTypeJPEG] : @[UTTypeJPEG]) {
        NSMutableData *data = [NSMutableData data];
        CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type.identifier, 1, NULL);
        if (!destination) continue;
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: quality, (id)kCGImagePropertyOrientation: @1, (id)kCGImagePropertyExifDictionary: BetterSimExif()});
        BOOL written = CGImageDestinationFinalize(destination);
        CFRelease(destination);
        if (written) return data;
    }
    return nil;
}

static void BetterSimCapturePhoto(AVCapturePhotoOutput *output, AVCapturePhotoSettings *settings, id<AVCapturePhotoCaptureDelegate> delegate) {
    AVCaptureSession *session = BetterSimSessionOf(output);
    BetterSimCaptureDevice *device = BetterSimDeviceOf(session);
    CGImageRef latest = BetterSimCopyLatest();
    BetterSimConnection *connection = BetterSimConnectionFor(output, NO);
    BOOL portrait = BetterSimIsPortrait(connection);
    CGImageRef shaped = latest ? BetterSimCopyShaped(latest, device.videoZoomFactor, portrait) : NULL;
    CGImageRef image = shaped ? BetterSimCopyResized(shaped, BetterSimSize(portrait), connection.isVideoMirrored) : NULL;
    if (shaped) CGImageRelease(shaped);
    if (latest) CGImageRelease(latest);
    BetterSimResolvedSettings *resolved = BetterSimMake(BetterSimResolvedSettings.class);
    resolved.identifier = settings.uniqueID;
    resolved.dimensions = image ? (CMVideoDimensions){(int32_t)CGImageGetWidth(image), (int32_t)CGImageGetHeight(image)} : (CMVideoDimensions){0, 0};
    BetterSimPhoto *photo = BetterSimMake(BetterSimPhoto.class);
    photo.settings = resolved;
    photo.time = CMClockGetTime(CMClockGetHostTimeClock());
    NSError *error = nil;
    if (image) {
        photo.image = image;
        if (settings.format[(id)kCVPixelBufferPixelFormatTypeKey]) {
            CVPixelBufferRef buffer = BetterSimCopyPixelBuffer(image, resolved.dimensions, [settings.format[(id)kCVPixelBufferPixelFormatTypeKey] unsignedIntValue], NO);
            photo.buffer = buffer;
            if (buffer) CVPixelBufferRelease(buffer);
        } else {
            photo.data = BetterSimEncode(image, settings);
        }
        CGImageRelease(image);
    } else {
        error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorUnknown userInfo:@{NSLocalizedDescriptionKey: @"BetterSim hasn't received a camera frame yet."}];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([delegate respondsToSelector:@selector(captureOutput:willBeginCaptureForResolvedSettings:)]) [delegate captureOutput:output willBeginCaptureForResolvedSettings:resolved];
        if ([delegate respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)]) [delegate captureOutput:output willCapturePhotoForResolvedSettings:resolved];
        if ([delegate respondsToSelector:@selector(captureOutput:didCapturePhotoForResolvedSettings:)]) [delegate captureOutput:output didCapturePhotoForResolvedSettings:resolved];
        if ([delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)]) [delegate captureOutput:output didFinishProcessingPhoto:photo error:error];
        if ([delegate respondsToSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)]) [delegate captureOutput:output didFinishCaptureForResolvedSettings:resolved error:error];
    });
}

#pragma mark - Swizzling

/// AVFoundation calls some of the same methods inside itself, and would trip over the fakes' missing private state.
/// So only calls from the app itself see the pretend camera, and AVFoundation sees the Simulator as it is.
static BOOL BetterSimInternal(const void *caller) {
    static const char *const frameworks[] = {
        "/AVFCapture.framework/", "/AVFCore.framework/", "/AVFoundation.framework/AVFoundation", "/CoreMedia.framework/",
        "/MediaToolbox.framework/", "/Celestial.framework/", NULL,
    };
    return BetterSimCalledFrom(caller, frameworks);
}

#define BETTERSIM_INTERNAL BetterSimInternal(__builtin_return_address(0))

static BOOL BetterSimIsCameraType(AVCaptureDeviceType type) {
    return ![type containsString:@"Microphone"] && ![type containsString:@"External"];
}

static NSArray<AVCaptureDevice *> *BetterSimCameras(AVCaptureDevicePosition position) {
    if (position == AVCaptureDevicePositionBack) return @[BetterSimCamera(AVCaptureDevicePositionBack)];
    if (position == AVCaptureDevicePositionFront) return @[BetterSimCamera(AVCaptureDevicePositionFront)];
    return @[BetterSimCamera(AVCaptureDevicePositionBack), BetterSimCamera(AVCaptureDevicePositionFront)];
}

static const void *BetterSimDiscoveryKey = &BetterSimDiscoveryKey;

typedef id __attribute__((ns_returns_retained)) (*BetterSimInputInitIMP)(__unsafe_unretained id, SEL, AVCaptureDevice *, NSError * __autoreleasing *);
static BetterSimInputInitIMP BetterSimOriginalInputInit;

/// For the pretend camera, `self` is an allocation AVFoundation never set up, so it's left alone, not released.
static id BetterSimInputInit(__unsafe_unretained id self, SEL _cmd, AVCaptureDevice *device, NSError * __autoreleasing *error) __attribute__((ns_returns_retained)) {
    if ([device isKindOfClass:BetterSimCaptureDevice.class]) return BetterSimMakeInput(device);
    return BetterSimOriginalInputInit(self, _cmd, device, error);
}

static void BetterSimInstallDevices(void) {
    __block IMP authorization = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(authorizationStatusForMediaType:), ^AVAuthorizationStatus(id cls, AVMediaType type) {
        if (!BETTERSIM_INTERNAL && [type isEqualToString:AVMediaTypeVideo]) return AVAuthorizationStatusAuthorized;
        return ((AVAuthorizationStatus (*)(id, SEL, AVMediaType))authorization)(cls, @selector(authorizationStatusForMediaType:), type);
    });
    __block IMP request = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(requestAccessForMediaType:completionHandler:), ^(id cls, AVMediaType type, void (^handler)(BOOL)) {
        if (![type isEqualToString:AVMediaTypeVideo]) return ((void (*)(id, SEL, AVMediaType, id))request)(cls, @selector(requestAccessForMediaType:completionHandler:), type, handler);
        if (handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(YES); });
    });
    __block IMP defaultForType = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(defaultDeviceWithMediaType:), ^AVCaptureDevice *(id cls, AVMediaType type) {
        if (!BETTERSIM_INTERNAL && [type isEqualToString:AVMediaTypeVideo]) return BetterSimCamera(AVCaptureDevicePositionBack);
        return ((AVCaptureDevice *(*)(id, SEL, AVMediaType))defaultForType)(cls, @selector(defaultDeviceWithMediaType:), type);
    });
    __block IMP defaultForPosition = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(defaultDeviceWithDeviceType:mediaType:position:), ^AVCaptureDevice *(id cls, AVCaptureDeviceType deviceType, AVMediaType type, AVCaptureDevicePosition position) {
        if (!BETTERSIM_INTERNAL && (!type || [type isEqualToString:AVMediaTypeVideo]) && BetterSimIsCameraType(deviceType)) {
            return BetterSimCamera(position == AVCaptureDevicePositionFront ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack);
        }
        return ((AVCaptureDevice *(*)(id, SEL, AVCaptureDeviceType, AVMediaType, AVCaptureDevicePosition))defaultForPosition)(cls, @selector(defaultDeviceWithDeviceType:mediaType:position:), deviceType, type, position);
    });
    __block IMP devicesForType = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(devicesWithMediaType:), ^NSArray *(id cls, AVMediaType type) {
        if (!BETTERSIM_INTERNAL && [type isEqualToString:AVMediaTypeVideo]) return BetterSimCameras(AVCaptureDevicePositionUnspecified);
        return ((NSArray *(*)(id, SEL, AVMediaType))devicesForType)(cls, @selector(devicesWithMediaType:), type);
    });
    __block IMP allDevices = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(devices), ^NSArray *(id cls) {
        NSArray *devices = ((NSArray *(*)(id, SEL))allDevices)(cls, @selector(devices)) ?: @[];
        if (BETTERSIM_INTERNAL) return devices;
        return [devices arrayByAddingObjectsFromArray:BetterSimCameras(AVCaptureDevicePositionUnspecified)];
    });
    __block IMP systemPreferred = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(systemPreferredCamera), ^AVCaptureDevice *(id cls) {
        if (BETTERSIM_INTERNAL) return ((id (*)(id, SEL))systemPreferred)(cls, @selector(systemPreferredCamera));
        return BetterSimCamera(AVCaptureDevicePositionBack);
    });
    __block IMP userPreferred = BetterSimReplaceClassMethod(AVCaptureDevice.class, @selector(userPreferredCamera), ^AVCaptureDevice *(id cls) {
        if (BETTERSIM_INTERNAL) return ((id (*)(id, SEL))userPreferred)(cls, @selector(userPreferredCamera));
        return BetterSimCamera(AVCaptureDevicePositionBack);
    });

    __block IMP discovery = BetterSimReplaceClassMethod(AVCaptureDeviceDiscoverySession.class, @selector(discoverySessionWithDeviceTypes:mediaType:position:), ^AVCaptureDeviceDiscoverySession *(id cls, NSArray *types, AVMediaType type, AVCaptureDevicePosition position) {
        AVCaptureDeviceDiscoverySession *session = ((id (*)(id, SEL, NSArray *, AVMediaType, AVCaptureDevicePosition))discovery)(cls, @selector(discoverySessionWithDeviceTypes:mediaType:position:), types, type, position);
        BOOL wantsCamera = (!type || [type isEqualToString:AVMediaTypeVideo]) && [types indexOfObjectPassingTest:^BOOL(AVCaptureDeviceType deviceType, NSUInteger index, BOOL *stop) { return BetterSimIsCameraType(deviceType); }] != NSNotFound;
        if (session && wantsCamera) objc_setAssociatedObject(session, BetterSimDiscoveryKey, @(position), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return session;
    });
    __block IMP discovered = BetterSimReplace(AVCaptureDeviceDiscoverySession.class, @selector(devices), ^NSArray *(AVCaptureDeviceDiscoverySession *session) {
        NSNumber *position = objc_getAssociatedObject(session, BetterSimDiscoveryKey);
        NSArray *devices = ((NSArray *(*)(id, SEL))discovered)(session, @selector(devices)) ?: @[];
        if (!position || BETTERSIM_INTERNAL) return devices;
        return [devices arrayByAddingObjectsFromArray:BetterSimCameras((AVCaptureDevicePosition)position.integerValue)];
    });
    BetterSimReplace(AVCaptureDeviceDiscoverySession.class, @selector(supportedMultiCamDeviceSets), ^NSArray *(id session) { return @[]; });

    Method init = class_getInstanceMethod(AVCaptureDeviceInput.class, @selector(initWithDevice:error:));
    BetterSimOriginalInputInit = (BetterSimInputInitIMP)method_getImplementation(init);
    method_setImplementation(init, (IMP)BetterSimInputInit);
    __block IMP factory = BetterSimReplaceClassMethod(AVCaptureDeviceInput.class, @selector(deviceInputWithDevice:error:), ^id(id cls, AVCaptureDevice *device, NSError * __autoreleasing *error) {
        if ([device isKindOfClass:BetterSimCaptureDevice.class]) return BetterSimMakeInput(device);
        return ((id (*)(id, SEL, AVCaptureDevice *, NSError **))factory)(cls, @selector(deviceInputWithDevice:error:), device, error);
    });
}

static void BetterSimInstallSession(void) {
    Class session = AVCaptureSession.class;
    __block IMP canAddInput = BetterSimReplace(session, @selector(canAddInput:), ^BOOL(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:BetterSimDeviceInput.class]) return ![BetterSimInputs(self) containsObject:input];
        return ((BOOL (*)(id, SEL, id))canAddInput)(self, @selector(canAddInput:), input);
    });
    __block IMP addInput = BetterSimReplace(session, @selector(addInput:), ^(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:BetterSimDeviceInput.class]) {
            @synchronized (self) { if (![BetterSimInputs(self) containsObject:input]) [BetterSimInputs(self) addObject:input]; }
            return;
        }
        ((void (*)(id, SEL, id))addInput)(self, @selector(addInput:), input);
    });
    __block IMP addInputWithNoConnections = BetterSimReplace(session, @selector(addInputWithNoConnections:), ^(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:BetterSimDeviceInput.class]) {
            @synchronized (self) { if (![BetterSimInputs(self) containsObject:input]) [BetterSimInputs(self) addObject:input]; }
            return;
        }
        ((void (*)(id, SEL, id))addInputWithNoConnections)(self, @selector(addInputWithNoConnections:), input);
    });
    __block IMP removeInput = BetterSimReplace(session, @selector(removeInput:), ^(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:BetterSimDeviceInput.class]) {
            BetterSimFinishRecordings(self);
            @synchronized (self) { [BetterSimInputs(self) removeObject:input]; }
            return;
        }
        ((void (*)(id, SEL, id))removeInput)(self, @selector(removeInput:), input);
    });
    __block IMP inputs = BetterSimReplace(session, @selector(inputs), ^NSArray *(AVCaptureSession *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))inputs)(self, @selector(inputs)) ?: @[];
        if (BETTERSIM_INTERNAL) return real;
        @synchronized (self) {
            NSArray *fake = objc_getAssociatedObject(self, BetterSimInputsKey);
            return fake.count ? [real arrayByAddingObjectsFromArray:fake] : real;
        }
    });
    __block IMP addOutput = BetterSimReplace(session, @selector(addOutput:), ^(AVCaptureSession *self, AVCaptureOutput *output) {
        BetterSimSetWeak(output, BetterSimSessionKey, self);
        ((void (*)(id, SEL, id))addOutput)(self, @selector(addOutput:), output);
    });
    __block IMP addOutputWithNoConnections = BetterSimReplace(session, @selector(addOutputWithNoConnections:), ^(AVCaptureSession *self, AVCaptureOutput *output) {
        BetterSimSetWeak(output, BetterSimSessionKey, self);
        ((void (*)(id, SEL, id))addOutputWithNoConnections)(self, @selector(addOutputWithNoConnections:), output);
    });
    __block IMP removeOutput = BetterSimReplace(session, @selector(removeOutput:), ^(AVCaptureSession *self, AVCaptureOutput *output) {
        [BetterSimRecorderOf(output) finish];
        ((void (*)(id, SEL, id))removeOutput)(self, @selector(removeOutput:), output);
        if (BetterSimSessionOf(output) == self) BetterSimSetWeak(output, BetterSimSessionKey, nil);
    });
    __block IMP canAddOutput = BetterSimReplace(session, @selector(canAddOutput:), ^BOOL(AVCaptureSession *self, AVCaptureOutput *output) {
        if (BetterSimUsesCamera(self) && ![self.outputs containsObject:output]) return YES;
        return ((BOOL (*)(id, SEL, id))canAddOutput)(self, @selector(canAddOutput:), output);
    });
    __block IMP start = BetterSimReplace(session, @selector(startRunning), ^(AVCaptureSession *self) {
        if (BetterSimUsesCamera(self)) return BetterSimSetRunning(self, YES);
        ((void (*)(id, SEL))start)(self, @selector(startRunning));
    });
    __block IMP stop = BetterSimReplace(session, @selector(stopRunning), ^(AVCaptureSession *self) {
        // An app may take its camera out first. The session still has to stop, or the Mac's camera would stay on.
        if (BetterSimUsesCamera(self) || BetterSimIsRunning(self)) return BetterSimSetRunning(self, NO);
        ((void (*)(id, SEL))stop)(self, @selector(stopRunning));
    });
    __block IMP running = BetterSimReplace(session, @selector(isRunning), ^BOOL(AVCaptureSession *self) {
        if (BetterSimUsesCamera(self) && !BETTERSIM_INTERNAL) return BetterSimIsRunning(self);
        return ((BOOL (*)(id, SEL))running)(self, @selector(isRunning));
    });
    __block IMP interrupted = BetterSimReplace(session, @selector(isInterrupted), ^BOOL(AVCaptureSession *self) {
        if (BetterSimUsesCamera(self)) return NO;
        return ((BOOL (*)(id, SEL))interrupted)(self, @selector(isInterrupted));
    });
    __block IMP canSetPreset = BetterSimReplace(session, @selector(canSetSessionPreset:), ^BOOL(AVCaptureSession *self, AVCaptureSessionPreset preset) {
        if (BetterSimUsesCamera(self)) return YES;
        return ((BOOL (*)(id, SEL, id))canSetPreset)(self, @selector(canSetSessionPreset:), preset);
    });
    __block IMP setPreset = BetterSimReplace(session, @selector(setSessionPreset:), ^(AVCaptureSession *self, AVCaptureSessionPreset preset) {
        objc_setAssociatedObject(self, BetterSimPresetKey, preset, OBJC_ASSOCIATION_COPY_NONATOMIC);
        @try { ((void (*)(id, SEL, id))setPreset)(self, @selector(setSessionPreset:), preset); } @catch (NSException *exception) {}
    });
    __block IMP preset = BetterSimReplace(session, @selector(sessionPreset), ^AVCaptureSessionPreset(AVCaptureSession *self) {
        if (BetterSimUsesCamera(self)) return objc_getAssociatedObject(self, BetterSimPresetKey) ?: AVCaptureSessionPresetHigh;
        return ((id (*)(id, SEL))preset)(self, @selector(sessionPreset));
    });
}

/// Whether an output gets the pretend camera's frames. Those for sound keep the connection they have.
static BOOL BetterSimShowsPictures(AVCaptureOutput *output) {
    return ![output isKindOfClass:AVCaptureAudioDataOutput.class] && BetterSimUsesCamera(BetterSimSessionOf(output));
}

static void BetterSimInstallOutputs(void) {
    __block IMP connection = BetterSimReplace(AVCaptureOutput.class, @selector(connectionWithMediaType:), ^AVCaptureConnection *(AVCaptureOutput *self, AVMediaType type) {
        if (!BETTERSIM_INTERNAL && [type isEqualToString:AVMediaTypeVideo] && BetterSimShowsPictures(self)) return BetterSimConnectionFor(self, NO);
        return ((id (*)(id, SEL, id))connection)(self, @selector(connectionWithMediaType:), type);
    });
    __block IMP connections = BetterSimReplace(AVCaptureOutput.class, @selector(connections), ^NSArray *(AVCaptureOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))connections)(self, @selector(connections)) ?: @[];
        if (BETTERSIM_INTERNAL || !BetterSimShowsPictures(self)) return real;
        return [@[BetterSimConnectionFor(self, NO)] arrayByAddingObjectsFromArray:real];
    });

    Class video = AVCaptureVideoDataOutput.class;
    __block IMP setSettings = BetterSimReplace(video, @selector(setVideoSettings:), ^(AVCaptureVideoDataOutput *self, NSDictionary *settings) {
        objc_setAssociatedObject(self, BetterSimSettingsKey, settings, OBJC_ASSOCIATION_COPY_NONATOMIC);
        @try { ((void (*)(id, SEL, id))setSettings)(self, @selector(setVideoSettings:), settings); } @catch (NSException *exception) {}
    });
    __block IMP settings = BetterSimReplace(video, @selector(videoSettings), ^NSDictionary *(AVCaptureVideoDataOutput *self) {
        NSDictionary *chosen = objc_getAssociatedObject(self, BetterSimSettingsKey) ?: ((id (*)(id, SEL))settings)(self, @selector(videoSettings));
        if (BETTERSIM_INTERNAL || !BetterSimUsesCamera(BetterSimSessionOf(self))) return chosen;
        // A connected output also says how big its frames are.
        NSMutableDictionary *full = [NSMutableDictionary dictionaryWithDictionary:chosen ?: @{}];
        CMVideoDimensions size = BetterSimFrameSize(self);
        full[(id)kCVPixelBufferWidthKey] = @(size.width);
        full[(id)kCVPixelBufferHeightKey] = @(size.height);
        full[(id)kCVPixelBufferPixelFormatTypeKey] = @(BetterSimPixelFormat(chosen));
        return full;
    });
    __block IMP formats = BetterSimReplace(video, @selector(availableVideoCVPixelFormatTypes), ^NSArray *(AVCaptureVideoDataOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))formats)(self, @selector(availableVideoCVPixelFormatTypes));
        return real.count ? real : @[@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange), @(kCVPixelFormatType_32BGRA)];
    });
    __block IMP recommended = BetterSimReplace(video, @selector(recommendedVideoSettingsForAssetWriterWithOutputFileType:), ^NSDictionary *(AVCaptureVideoDataOutput *self, AVFileType type) {
        NSDictionary *real = ((NSDictionary *(*)(id, SEL, id))recommended)(self, @selector(recommendedVideoSettingsForAssetWriterWithOutputFileType:), type);
        CMVideoDimensions size = BetterSimFrameSize(self);
        return real ?: @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(size.width), AVVideoHeightKey: @(size.height)};
    });

    Class photo = AVCapturePhotoOutput.class;
    __block IMP capture = BetterSimReplace(photo, @selector(capturePhotoWithSettings:delegate:), ^(AVCapturePhotoOutput *self, AVCapturePhotoSettings *settings, id<AVCapturePhotoCaptureDelegate> delegate) {
        if (BetterSimUsesCamera(BetterSimSessionOf(self))) return BetterSimCapturePhoto(self, settings, delegate);
        ((void (*)(id, SEL, id, id))capture)(self, @selector(capturePhotoWithSettings:delegate:), settings, delegate);
    });
    __block IMP codecs = BetterSimReplace(photo, @selector(availablePhotoCodecTypes), ^NSArray *(AVCapturePhotoOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))codecs)(self, @selector(availablePhotoCodecTypes));
        return real.count ? real : @[AVVideoCodecTypeHEVC, AVVideoCodecTypeJPEG];
    });
    __block IMP pixelFormats = BetterSimReplace(photo, @selector(availablePhotoPixelFormatTypes), ^NSArray *(AVCapturePhotoOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))pixelFormats)(self, @selector(availablePhotoPixelFormatTypes));
        return real.count ? real : @[@(kCVPixelFormatType_32BGRA), @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)];
    });
    __block IMP fileTypes = BetterSimReplace(photo, @selector(availablePhotoFileTypes), ^NSArray *(AVCapturePhotoOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))fileTypes)(self, @selector(availablePhotoFileTypes));
        return real.count ? real : @[AVFileTypeHEIC, AVFileTypeJPEG];
    });
    __block IMP flashModes = BetterSimReplace(photo, @selector(supportedFlashModes), ^NSArray *(AVCapturePhotoOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))flashModes)(self, @selector(supportedFlashModes));
        return real.count ? real : @[@(AVCaptureFlashModeOff)];
    });
    // Asking for features the Simulator lacks would throw. The pretend camera has none of them either, so the
    // request is quietly dropped, as if it took.
    for (NSString *name in @[@"setHighResolutionCaptureEnabled:", @"setLivePhotoCaptureEnabled:", @"setDepthDataDeliveryEnabled:",
                             @"setPortraitEffectsMatteDeliveryEnabled:", @"setContentAwareDistortionCorrectionEnabled:",
                             @"setZeroShutterLagEnabled:", @"setResponsiveCaptureEnabled:", @"setFastCapturePrioritizationEnabled:"]) {
        SEL selector = NSSelectorFromString(name);
        __block IMP original = BetterSimReplace(photo, selector, ^(AVCapturePhotoOutput *self, BOOL enabled) {
            @try { ((void (*)(id, SEL, BOOL))original)(self, selector, enabled); } @catch (NSException *exception) {}
        });
    }
    __block IMP setQuality = BetterSimReplace(photo, @selector(setMaxPhotoQualityPrioritization:), ^(AVCapturePhotoOutput *self, AVCapturePhotoQualityPrioritization quality) {
        @try { ((void (*)(id, SEL, AVCapturePhotoQualityPrioritization))setQuality)(self, @selector(setMaxPhotoQualityPrioritization:), quality); } @catch (NSException *exception) {}
    });
    __block IMP setDimensions = BetterSimReplace(photo, @selector(setMaxPhotoDimensions:), ^(AVCapturePhotoOutput *self, CMVideoDimensions dimensions) {
        @try { ((void (*)(id, SEL, CMVideoDimensions))setDimensions)(self, @selector(setMaxPhotoDimensions:), dimensions); } @catch (NSException *exception) {}
    });
    __block IMP previewFormats = BetterSimReplace(AVCapturePhotoSettings.class, @selector(availablePreviewPhotoPixelFormatTypes), ^NSArray *(AVCapturePhotoSettings *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))previewFormats)(self, @selector(availablePreviewPhotoPixelFormatTypes));
        return real.count ? real : @[@(kCVPixelFormatType_32BGRA)];
    });
}

static void BetterSimInstallMovies(void) {
    Class movie = AVCaptureMovieFileOutput.class;
    __block IMP start = BetterSimReplace(movie, @selector(startRecordingToOutputFileURL:recordingDelegate:), ^(AVCaptureMovieFileOutput *self, NSURL *url, id<AVCaptureFileOutputRecordingDelegate> delegate) {
        if (BetterSimUsesCamera(BetterSimSessionOf(self))) return BetterSimStartRecording(self, url, delegate);
        ((void (*)(id, SEL, id, id))start)(self, @selector(startRecordingToOutputFileURL:recordingDelegate:), url, delegate);
    });
    __block IMP stop = BetterSimReplace(movie, @selector(stopRecording), ^(AVCaptureMovieFileOutput *self) {
        BetterSimMovieRecorder *recorder = BetterSimRecorderOf(self);
        if (recorder || BetterSimUsesCamera(BetterSimSessionOf(self))) return [recorder finish];
        ((void (*)(id, SEL))stop)(self, @selector(stopRecording));
    });
    __block IMP recording = BetterSimReplace(movie, @selector(isRecording), ^BOOL(AVCaptureMovieFileOutput *self) {
        return BetterSimRecorderOf(self) != nil || ((BOOL (*)(id, SEL))recording)(self, @selector(isRecording));
    });
    __block IMP url = BetterSimReplace(movie, @selector(outputFileURL), ^NSURL *(AVCaptureMovieFileOutput *self) {
        return BetterSimRecorderOf(self).url ?: ((id (*)(id, SEL))url)(self, @selector(outputFileURL));
    });
    __block IMP duration = BetterSimReplace(movie, @selector(recordedDuration), ^CMTime(AVCaptureMovieFileOutput *self) {
        BetterSimMovieRecorder *recorder = BetterSimRecorderOf(self);
        return recorder ? recorder.duration : ((CMTime (*)(id, SEL))duration)(self, @selector(recordedDuration));
    });
    __block IMP fileSize = BetterSimReplace(movie, @selector(recordedFileSize), ^int64_t(AVCaptureMovieFileOutput *self) {
        BetterSimMovieRecorder *recorder = BetterSimRecorderOf(self);
        return recorder ? recorder.fileSize : ((int64_t (*)(id, SEL))fileSize)(self, @selector(recordedFileSize));
    });
    if (@available(iOS 18.0, *)) {
        __block IMP isPaused = BetterSimReplace(movie, @selector(isRecordingPaused), ^BOOL(AVCaptureMovieFileOutput *self) {
            BetterSimMovieRecorder *recorder = BetterSimRecorderOf(self);
            return recorder ? recorder.paused : ((BOOL (*)(id, SEL))isPaused)(self, @selector(isRecordingPaused));
        });
        __block IMP pause = BetterSimReplace(movie, @selector(pauseRecording), ^(AVCaptureMovieFileOutput *self) {
            BetterSimMovieRecorder *recorder = BetterSimRecorderOf(self);
            if (!recorder) return ((void (*)(id, SEL))pause)(self, @selector(pauseRecording));
            [recorder setPausedAndReport:YES];
        });
        __block IMP resume = BetterSimReplace(movie, @selector(resumeRecording), ^(AVCaptureMovieFileOutput *self) {
            BetterSimMovieRecorder *recorder = BetterSimRecorderOf(self);
            if (!recorder) return ((void (*)(id, SEL))resume)(self, @selector(resumeRecording));
            [recorder setPausedAndReport:NO];
        });
    }

    __block IMP codecs = BetterSimReplace(movie, @selector(availableVideoCodecTypes), ^NSArray *(AVCaptureMovieFileOutput *self) {
        NSArray *real = ((NSArray *(*)(id, SEL))codecs)(self, @selector(availableVideoCodecTypes));
        return real.count ? real : @[AVVideoCodecTypeHEVC, AVVideoCodecTypeH264];
    });
    __block IMP setSettings = BetterSimReplace(movie, @selector(setOutputSettings:forConnection:), ^(AVCaptureMovieFileOutput *self, NSDictionary *settings, AVCaptureConnection *connection) {
        if (![connection isKindOfClass:BetterSimConnection.class]) return ((void (*)(id, SEL, id, id))setSettings)(self, @selector(setOutputSettings:forConnection:), settings, connection);
        objc_setAssociatedObject(self, BetterSimMovieSettingsKey, settings, OBJC_ASSOCIATION_COPY_NONATOMIC);
    });
    __block IMP settings = BetterSimReplace(movie, @selector(outputSettingsForConnection:), ^NSDictionary *(AVCaptureMovieFileOutput *self, AVCaptureConnection *connection) {
        if (![connection isKindOfClass:BetterSimConnection.class]) return ((id (*)(id, SEL, id))settings)(self, @selector(outputSettingsForConnection:), connection);
        return objc_getAssociatedObject(self, BetterSimMovieSettingsKey) ?: @{AVVideoCodecKey: AVVideoCodecTypeH264};
    });
    __block IMP keys = BetterSimReplace(movie, @selector(supportedOutputSettingsKeysForConnection:), ^NSArray *(AVCaptureMovieFileOutput *self, AVCaptureConnection *connection) {
        if (![connection isKindOfClass:BetterSimConnection.class]) return ((id (*)(id, SEL, id))keys)(self, @selector(supportedOutputSettingsKeysForConnection:), connection);
        return @[AVVideoCodecKey, AVVideoCompressionPropertiesKey];
    });
    __block IMP recordsChanges = BetterSimReplace(movie, @selector(recordsVideoOrientationAndMirroringChangesAsMetadataTrackForConnection:), ^BOOL(AVCaptureMovieFileOutput *self, AVCaptureConnection *connection) {
        if ([connection isKindOfClass:BetterSimConnection.class]) return NO;
        return ((BOOL (*)(id, SEL, id))recordsChanges)(self, @selector(recordsVideoOrientationAndMirroringChangesAsMetadataTrackForConnection:), connection);
    });
    __block IMP setRecordsChanges = BetterSimReplace(movie, @selector(setRecordsVideoOrientationAndMirroringChanges:asMetadataTrackForConnection:), ^(AVCaptureMovieFileOutput *self, BOOL records, AVCaptureConnection *connection) {
        if ([connection isKindOfClass:BetterSimConnection.class]) return;
        ((void (*)(id, SEL, BOOL, id))setRecordsChanges)(self, @selector(setRecordsVideoOrientationAndMirroringChanges:asMetadataTrackForConnection:), records, connection);
    });
}

/// The newest barcode detectors find nothing in the Simulator, so barcode requests from the app or VisionKit run with
/// the one that does. See BetterSimDetectBarcodes. Vision makes requests of its own while one is set up, so they're
/// only changed right before they run.
static void BetterSimPrepareBarcodes(NSArray<VNRequest *> *requests) {
    for (VNRequest *request in requests) {
        if (![request isKindOfClass:VNDetectBarcodesRequest.class] || request.revision <= 2) continue;
        request.revision = 2;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        request.usesCPUOnly = YES;
#pragma clang diagnostic pop
    }
}

static void BetterSimInstallVision(void) {
    if (![VNDetectBarcodesRequest.supportedRevisions containsIndex:2]) return;
    __block IMP perform = BetterSimReplace(VNImageRequestHandler.class, @selector(performRequests:error:), ^BOOL(VNImageRequestHandler *self, NSArray<VNRequest *> *requests, NSError * __autoreleasing *error) {
        BetterSimPrepareBarcodes(requests);
        return ((BOOL (*)(id, SEL, id, NSError **))perform)(self, @selector(performRequests:error:), requests, error);
    });
    for (NSString *name in @[@"performRequests:onCVPixelBuffer:error:", @"performRequests:onCVPixelBuffer:orientation:error:", @"performRequests:onCMSampleBuffer:error:",
                             @"performRequests:onCMSampleBuffer:orientation:error:", @"performRequests:onCGImage:error:", @"performRequests:onCGImage:orientation:error:",
                             @"performRequests:onCIImage:error:", @"performRequests:onCIImage:orientation:error:"]) {
        SEL selector = NSSelectorFromString(name);
        if ([name containsString:@"orientation"]) {
            __block IMP original = BetterSimReplace(VNSequenceRequestHandler.class, selector, ^BOOL(id self, NSArray *requests, const void *image, uint32_t orientation, NSError * __autoreleasing *error) {
                BetterSimPrepareBarcodes(requests);
                return ((BOOL (*)(id, SEL, id, const void *, uint32_t, NSError **))original)(self, selector, requests, image, orientation, error);
            });
        } else {
            __block IMP original = BetterSimReplace(VNSequenceRequestHandler.class, selector, ^BOOL(id self, NSArray *requests, const void *image, NSError * __autoreleasing *error) {
                BetterSimPrepareBarcodes(requests);
                return ((BOOL (*)(id, SEL, id, const void *, NSError **))original)(self, selector, requests, image, error);
            });
        }
    }
}

static void BetterSimInstallScanning(void) {
    Class metadata = AVCaptureMetadataOutput.class;
    __block IMP availableTypes = BetterSimReplace(metadata, @selector(availableMetadataObjectTypes), ^NSArray *(AVCaptureMetadataOutput *self) {
        if (!BETTERSIM_INTERNAL && BetterSimUsesCamera(BetterSimSessionOf(self))) return BetterSimCodeTypes();
        return ((NSArray *(*)(id, SEL))availableTypes)(self, @selector(availableMetadataObjectTypes));
    });
    // AVFoundation refuses every type without a real camera, so the types the app asks for are kept here instead.
    __block IMP setTypes = BetterSimReplace(metadata, @selector(setMetadataObjectTypes:), ^(AVCaptureMetadataOutput *self, NSArray *types) {
        objc_setAssociatedObject(self, BetterSimTypesKey, types, OBJC_ASSOCIATION_COPY_NONATOMIC);
        if (BetterSimUsesCamera(BetterSimSessionOf(self))) return;
        @try { ((void (*)(id, SEL, id))setTypes)(self, @selector(setMetadataObjectTypes:), types); } @catch (NSException *exception) {}
    });
    __block IMP types = BetterSimReplace(metadata, @selector(metadataObjectTypes), ^NSArray *(AVCaptureMetadataOutput *self) {
        NSArray *wanted = objc_getAssociatedObject(self, BetterSimTypesKey);
        if (wanted && !BETTERSIM_INTERNAL) return wanted;
        return ((NSArray *(*)(id, SEL))types)(self, @selector(metadataObjectTypes));
    });
    __block IMP setInterest = BetterSimReplace(metadata, @selector(setRectOfInterest:), ^(AVCaptureMetadataOutput *self, CGRect rect) {
        objc_setAssociatedObject(self, BetterSimInterestKey, [NSValue valueWithCGRect:rect], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        @try { ((void (*)(id, SEL, CGRect))setInterest)(self, @selector(setRectOfInterest:), rect); } @catch (NSException *exception) {}
    });
    __block IMP interest = BetterSimReplace(metadata, @selector(rectOfInterest), ^CGRect(AVCaptureMetadataOutput *self) {
        NSValue *rect = objc_getAssociatedObject(self, BetterSimInterestKey);
        if (rect && !BETTERSIM_INTERNAL) return rect.CGRectValue;
        return ((CGRect (*)(id, SEL))interest)(self, @selector(rectOfInterest));
    });
}

/// Where the frame sits in a preview layer, given its gravity. Points from 0 to 1 in the frame map onto this rect.
static CGRect BetterSimFrameInLayer(AVCaptureVideoPreviewLayer *layer) {
    CGRect bounds = layer.bounds;
    CGImageRef latest = BetterSimCopyLatest();
    CGSize frame = latest ? CGSizeMake(CGImageGetWidth(latest), CGImageGetHeight(latest)) : CGSizeMake(BetterSimWidth, BetterSimHeight);
    if (latest) CGImageRelease(latest);
    if ([layer.videoGravity isEqualToString:AVLayerVideoGravityResize] || frame.width <= 0 || frame.height <= 0) return bounds;
    CGFloat scaleX = bounds.size.width / frame.width, scaleY = bounds.size.height / frame.height;
    CGFloat scale = [layer.videoGravity isEqualToString:AVLayerVideoGravityResizeAspectFill] ? MAX(scaleX, scaleY) : MIN(scaleX, scaleY);
    CGSize size = CGSizeMake(frame.width * scale, frame.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2, CGRectGetMidY(bounds) - size.height / 2, size.width, size.height);
}

static BOOL BetterSimMirrored(AVCaptureVideoPreviewLayer *layer) {
    BetterSimConnection *connection = BetterSimConnectionFor(layer, YES);
    BetterSimCaptureDevice *device = BetterSimDeviceOf(BetterSimSessionOf(layer));
    return connection.automaticallyAdjustsVideoMirroring ? device.position == AVCaptureDevicePositionFront : connection.isVideoMirrored;
}

static CGPoint BetterSimToLayer(AVCaptureVideoPreviewLayer *layer, CGPoint point) {
    CGRect frame = BetterSimFrameInLayer(layer);
    if (BetterSimMirrored(layer)) point.x = 1 - point.x;
    return CGPointMake(frame.origin.x + point.x * frame.size.width, frame.origin.y + point.y * frame.size.height);
}

static CGPoint BetterSimFromLayer(AVCaptureVideoPreviewLayer *layer, CGPoint point) {
    CGRect frame = BetterSimFrameInLayer(layer);
    if (frame.size.width <= 0 || frame.size.height <= 0) return CGPointMake(0.5, 0.5);
    CGPoint result = CGPointMake((point.x - frame.origin.x) / frame.size.width, (point.y - frame.origin.y) / frame.size.height);
    if (BetterSimMirrored(layer)) result.x = 1 - result.x;
    return result;
}

static CGRect BetterSimRect(CGPoint a, CGPoint b) {
    return CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(a.x - b.x), fabs(a.y - b.y));
}

static void BetterSimInstallPreview(void) {
    Class preview = AVCaptureVideoPreviewLayer.class;
    __block IMP initWithSession = BetterSimReplace(preview, @selector(initWithSession:), ^id(AVCaptureVideoPreviewLayer *self, AVCaptureSession *session) {
        AVCaptureVideoPreviewLayer *layer = ((id (*)(id, SEL, id))initWithSession)(self, @selector(initWithSession:), session);
        if (layer) BetterSimRegisterLayer(layer, session);
        return layer;
    });
    __block IMP initWithNoConnection = BetterSimReplace(preview, @selector(initWithSessionWithNoConnection:), ^id(AVCaptureVideoPreviewLayer *self, AVCaptureSession *session) {
        AVCaptureVideoPreviewLayer *layer = ((id (*)(id, SEL, id))initWithNoConnection)(self, @selector(initWithSessionWithNoConnection:), session);
        if (layer) BetterSimRegisterLayer(layer, session);
        return layer;
    });
    __block IMP setSession = BetterSimReplace(preview, @selector(setSession:), ^(AVCaptureVideoPreviewLayer *self, AVCaptureSession *session) {
        ((void (*)(id, SEL, id))setSession)(self, @selector(setSession:), session);
        BetterSimRegisterLayer(self, session);
    });
    __block IMP setSessionWithNoConnection = BetterSimReplace(preview, @selector(setSessionWithNoConnection:), ^(AVCaptureVideoPreviewLayer *self, AVCaptureSession *session) {
        ((void (*)(id, SEL, id))setSessionWithNoConnection)(self, @selector(setSessionWithNoConnection:), session);
        BetterSimRegisterLayer(self, session);
    });
    __block IMP layerConnection = BetterSimReplace(preview, @selector(connection), ^AVCaptureConnection *(AVCaptureVideoPreviewLayer *self) {
        if (!BETTERSIM_INTERNAL && BetterSimUsesCamera(BetterSimSessionOf(self))) return BetterSimConnectionFor(self, YES);
        return ((id (*)(id, SEL))layerConnection)(self, @selector(connection));
    });
    __block IMP toDevice = BetterSimReplace(preview, @selector(captureDevicePointOfInterestForPoint:), ^CGPoint(AVCaptureVideoPreviewLayer *self, CGPoint point) {
        if (!BetterSimUsesCamera(BetterSimSessionOf(self))) return ((CGPoint (*)(id, SEL, CGPoint))toDevice)(self, @selector(captureDevicePointOfInterestForPoint:), point);
        return BetterSimFromLayer(self, point);
    });
    __block IMP toLayer = BetterSimReplace(preview, @selector(pointForCaptureDevicePointOfInterest:), ^CGPoint(AVCaptureVideoPreviewLayer *self, CGPoint point) {
        if (!BetterSimUsesCamera(BetterSimSessionOf(self))) return ((CGPoint (*)(id, SEL, CGPoint))toLayer)(self, @selector(pointForCaptureDevicePointOfInterest:), point);
        return BetterSimToLayer(self, point);
    });
    __block IMP toRect = BetterSimReplace(preview, @selector(metadataOutputRectOfInterestForRect:), ^CGRect(AVCaptureVideoPreviewLayer *self, CGRect rect) {
        if (!BetterSimUsesCamera(BetterSimSessionOf(self))) return ((CGRect (*)(id, SEL, CGRect))toRect)(self, @selector(metadataOutputRectOfInterestForRect:), rect);
        return BetterSimRect(BetterSimFromLayer(self, rect.origin), BetterSimFromLayer(self, CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect))));
    });
    __block IMP fromRect = BetterSimReplace(preview, @selector(rectForMetadataOutputRectOfInterest:), ^CGRect(AVCaptureVideoPreviewLayer *self, CGRect rect) {
        if (!BetterSimUsesCamera(BetterSimSessionOf(self))) return ((CGRect (*)(id, SEL, CGRect))fromRect)(self, @selector(rectForMetadataOutputRectOfInterest:), rect);
        return BetterSimRect(BetterSimToLayer(self, rect.origin), BetterSimToLayer(self, CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect))));
    });
    __block IMP transformed = BetterSimReplace(preview, @selector(transformedMetadataObjectForMetadataObject:), ^AVMetadataObject *(AVCaptureVideoPreviewLayer *self, AVMetadataObject *object) {
        if (![object isKindOfClass:BetterSimCodeObject.class]) return ((id (*)(id, SEL, id))transformed)(self, @selector(transformedMetadataObjectForMetadataObject:), object);
        BetterSimCodeObject *code = (BetterSimCodeObject *)object;
        NSMutableArray *corners = [NSMutableArray array];
        for (NSDictionary *point in code.points) {
            CGPoint corner = CGPointZero;
            CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)point, &corner);
            [corners addObject:[NSValue valueWithCGPoint:BetterSimToLayer(self, corner)]];
        }
        CGRect box = code.box;
        CGRect bounds = BetterSimRect(BetterSimToLayer(self, box.origin), BetterSimToLayer(self, CGPointMake(CGRectGetMaxX(box), CGRectGetMaxY(box))));
        BetterSimCodeObject *shown = BetterSimMakeCode(code.codeType, code.code, bounds, corners);
        shown.when = code.when;
        return shown;
    });
}

/// VisionKit's DataScannerViewController runs on an ordinary capture session, so it works with the pretend camera once
/// it stops ruling out the Simulator. Apps that don't use VisionKit don't have the class.
static void BetterSimInstallDataScanner(void) {
    Class bridge = NSClassFromString(@"VKDataScannerViewControllerBridge");
    if (bridge) BetterSimReplaceClassMethod(bridge, NSSelectorFromString(@"isSupported"), ^BOOL(id cls) { return YES; });
}

__attribute__((constructor))
static void BetterSimCameraLoad(void) {
    const char *port = getenv("BETTERSIM_CAMERA_PORT");
    long number = port ? strtol(port, NULL, 10) : 0;
    if (number <= 0 || number > 65535) return;
    @autoreleasepool {
        BetterSimCameraPort = number;
        BetterSimLock = [NSLock new];
        BetterSimWake = [NSCondition new];
        BetterSimRunningSessions = [NSHashTable weakObjectsHashTable];
        BetterSimInstallDevices();
        BetterSimInstallSession();
        BetterSimInstallOutputs();
        BetterSimInstallMovies();
        BetterSimInstallScanning();
        BetterSimInstallVision();
        BetterSimInstallPreview();
        BetterSimInstallDataScanner();
        NSThread *thread = [[NSThread alloc] initWithBlock:^{ BetterSimStream(); }];
        thread.name = @"local.bettersim.camera";
        thread.qualityOfService = NSQualityOfServiceUserInitiated;
        [thread start];
    }
}
