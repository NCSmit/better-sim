// Lets apps use UIImagePickerController's camera in the Simulator, which has none. When an app picks the camera
// source, the picker stays on its default source, and BetterSim's own camera screen is shown in its place. That screen
// uses the pretend camera from BetterSimCamera.m the way any app would, and hands the photo or video to the picker's
// delegate as UIKit's camera does. Like the rest of the camera, this only happens when BETTERSIM_CAMERA_PORT is set.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "BetterSimSwizzle.h"

static const void *BetterSimUsesCameraKey = &BetterSimUsesCameraKey;
static const void *BetterSimCameraDeviceKey = &BetterSimCameraDeviceKey;
static const void *BetterSimCaptureModeKey = &BetterSimCaptureModeKey;
static const void *BetterSimFlashModeKey = &BetterSimFlashModeKey;
static const void *BetterSimShowsControlsKey = &BetterSimShowsControlsKey;
static const void *BetterSimOverlayKey = &BetterSimOverlayKey;
static const void *BetterSimTransformKey = &BetterSimTransformKey;
static const void *BetterSimScreenKey = &BetterSimScreenKey;

static BOOL BetterSimPickerUsesCamera(UIImagePickerController *picker) {
    return [objc_getAssociatedObject(picker, BetterSimUsesCameraKey) boolValue];
}

/// UIKit asks some of the same questions inside itself, and keeps getting the Simulator's real answers.
static BOOL BetterSimFromUIKit(const void *caller) {
    static const char *const frameworks[] = {"/UIKitCore.framework/", "/UIKit.framework/", "/PhotosUI.framework/", "/PhotoLibrary", NULL};
    return BetterSimCalledFrom(caller, frameworks);
}

static UIImagePickerControllerCameraCaptureMode BetterSimCaptureMode(UIImagePickerController *picker) {
    NSNumber *chosen = objc_getAssociatedObject(picker, BetterSimCaptureModeKey);
    if (chosen) return chosen.integerValue;
    // A picker that only wants videos starts out recording them.
    return [picker.mediaTypes containsObject:UTTypeImage.identifier] ? UIImagePickerControllerCameraCaptureModePhoto : UIImagePickerControllerCameraCaptureModeVideo;
}

@interface BetterSimCameraScreen : UIViewController <AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate>
/// Held strongly, because a picker presented on its own isn't kept by anything else once the screen takes its place.
/// Let go of when the screen closes.
@property (nonatomic, strong) UIImagePickerController *picker;
- (instancetype)initWithPicker:(UIImagePickerController *)picker;
- (void)shoot;
- (BOOL)startVideo;
- (void)stopVideo;
/// Picks up what the app changed on the picker: its mode, camera, overlay, controls and transform.
- (void)update;
@end

@implementation BetterSimCameraScreen {
    AVCaptureSession *_session;
    AVCapturePhotoOutput *_output;
    AVCaptureDeviceInput *_input;
    AVCaptureVideoPreviewLayer *_previewLayer;
    dispatch_queue_t _queue;
    UIView *_preview;
    UIImageView *_review;
    UIButton *_shutter;
    UIButton *_cancel;
    UIButton *_flip;
    UIButton *_retake;
    UIButton *_use;
    UIImage *_photo;
    UIImagePickerControllerCameraDevice _device;
    AVCaptureMovieFileOutput *_movieOutput;
    UISegmentedControl *_modes;
    UILabel *_clock;
    CALayer *_dot;
    UIView *_overlay;
    NSURL *_movie;
    AVPlayerLayer *_player;
    NSTimer *_timer;
    BOOL _reviewing;
}

- (instancetype)initWithPicker:(UIImagePickerController *)picker {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _picker = picker;
        _device = [objc_getAssociatedObject(picker, BetterSimCameraDeviceKey) integerValue];
        _session = [AVCaptureSession new];
        _output = [AVCapturePhotoOutput new];
        _movieOutput = [AVCaptureMovieFileOutput new];
        _queue = dispatch_queue_create("local.bettersim.camera.picker", DISPATCH_QUEUE_SERIAL);
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskPortrait; }

- (UIButton *)button:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:17];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:button];
    return button;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    _preview = [UIView new];
    _preview.clipsToBounds = YES;
    _previewLayer = [AVCaptureVideoPreviewLayer layerWithSession:_session];
    _previewLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    [_preview.layer addSublayer:_previewLayer];
    [self.view addSubview:_preview];
    _review = [UIImageView new];
    _review.contentMode = UIViewContentModeScaleAspectFill;
    _review.clipsToBounds = YES;
    _review.hidden = YES;
    [self.view addSubview:_review];
    _player = [AVPlayerLayer new];
    _player.videoGravity = AVLayerVideoGravityResizeAspectFill;
    _player.hidden = YES;
    [self.view.layer addSublayer:_player];

    _shutter = [UIButton buttonWithType:UIButtonTypeCustom];
    _shutter.accessibilityLabel = @"Take Picture";
    CALayer *ring = [CALayer layer];
    ring.frame = CGRectMake(0, 0, 74, 74);
    ring.cornerRadius = 37;
    ring.borderWidth = 4;
    ring.borderColor = UIColor.whiteColor.CGColor;
    CALayer *dot = [CALayer layer];
    dot.frame = CGRectMake(8, 8, 58, 58);
    dot.cornerRadius = 29;
    dot.backgroundColor = UIColor.whiteColor.CGColor;
    _dot = dot;
    [_shutter.layer addSublayer:ring];
    [_shutter.layer addSublayer:dot];
    [_shutter addTarget:self action:@selector(pressShutter) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_shutter];

    _cancel = [self button:@"Cancel" action:@selector(cancel)];
    _retake = [self button:@"Retake" action:@selector(retake)];
    _use = [self button:@"Use Photo" action:@selector(useMedia)];
    _flip = [UIButton buttonWithType:UIButtonTypeSystem];
    [_flip setImage:[UIImage systemImageNamed:@"arrow.triangle.2.circlepath.camera"] forState:UIControlStateNormal];
    _flip.tintColor = UIColor.whiteColor;
    _flip.accessibilityLabel = @"Switch Camera";
    [_flip addTarget:self action:@selector(flip) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_flip];

    _modes = [[UISegmentedControl alloc] initWithItems:@[@"Photo", @"Video"]];
    _modes.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [_modes addTarget:self action:@selector(changeMode) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:_modes];
    _clock = [UILabel new];
    _clock.textColor = UIColor.whiteColor;
    _clock.textAlignment = NSTextAlignmentCenter;
    _clock.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightMedium];
    [self.view addSubview:_clock];
    [self update];
    [self configure];
}

- (BOOL)recordsVideo {
    return BetterSimCaptureMode(self.picker) == UIImagePickerControllerCameraCaptureModeVideo;
}

- (BOOL)offersBothModes {
    NSArray *types = self.picker.mediaTypes;
    return [types containsObject:UTTypeImage.identifier] && [types containsObject:UTTypeMovie.identifier];
}

- (BOOL)showsControls {
    return self.picker ? self.picker.showsCameraControls : YES;
}

- (void)update {
    if (!self.isViewLoaded || !self.picker) return;
    UIImagePickerControllerCameraDevice device = [objc_getAssociatedObject(self.picker, BetterSimCameraDeviceKey) integerValue];
    if (device != _device) {
        _device = device;
        [self configure];
    }
    UIView *overlay = self.picker.cameraOverlayView;
    if (overlay != _overlay) {
        [_overlay removeFromSuperview];
        _overlay = overlay;
        // UIKit's own controls sit under the app's overlay.
        if (overlay) [self.view addSubview:overlay];
    }
    _previewLayer.affineTransform = self.picker.cameraViewTransform;
    _modes.selectedSegmentIndex = self.recordsVideo ? 1 : 0;
    [_use setTitle:self.recordsVideo ? @"Use Video" : @"Use Photo" forState:UIControlStateNormal];
    [self showReview:_reviewing];
    [self updateShutter];
    [self.view setNeedsLayout];
}

- (void)updateShutter {
    BOOL recording = _movieOutput.isRecording;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _dot.backgroundColor = (self.recordsVideo ? UIColor.systemRedColor : UIColor.whiteColor).CGColor;
    _dot.frame = recording ? CGRectMake(22, 22, 30, 30) : CGRectMake(8, 8, 58, 58);
    _dot.cornerRadius = recording ? 6 : 29;
    [CATransaction commit];
    _shutter.accessibilityLabel = !self.recordsVideo ? @"Take Picture" : recording ? @"Stop Recording" : @"Record Video";
    int seconds = recording ? (int)CMTimeGetSeconds(_movieOutput.recordedDuration) : 0;
    _clock.text = [NSString stringWithFormat:@"%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60];
}

- (void)changeMode {
    self.picker.cameraCaptureMode = _modes.selectedSegmentIndex == 1 ? UIImagePickerControllerCameraCaptureModeVideo : UIImagePickerControllerCameraCaptureModePhoto;
}

- (void)pressShutter {
    if (!self.recordsVideo) return [self shoot];
    if (_movieOutput.isRecording) [self stopVideo]; else [self startVideo];
}

- (BOOL)startVideo {
    if (!self.recordsVideo || _movieOutput.isRecording || !_session.isRunning) return NO;
    NSURL *url = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.MOV", NSUUID.UUID.UUIDString]];
    [_movieOutput connectionWithMediaType:AVMediaTypeVideo].videoOrientation = AVCaptureVideoOrientationPortrait;
    NSTimeInterval limit = self.picker.videoMaximumDuration;
    _movieOutput.maxRecordedDuration = limit > 0 ? CMTimeMakeWithSeconds(limit, 600) : kCMTimeInvalid;
    [_movieOutput startRecordingToOutputFileURL:url recordingDelegate:self];
    __weak BetterSimCameraScreen *weakSelf = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) { [weakSelf updateShutter]; }];
    [self showReview:NO];
    [self updateShutter];
    return YES;
}

- (void)stopVideo {
    [_movieOutput stopRecording];
}

- (void)captureOutput:(AVCaptureFileOutput *)output didFinishRecordingToOutputFileAtURL:(NSURL *)url fromConnections:(NSArray<AVCaptureConnection *> *)connections error:(NSError *)error {
    [_timer invalidate];
    _timer = nil;
    BOOL playable = !error || [error.userInfo[AVErrorRecordingSuccessfullyFinishedKey] boolValue];
    [self updateShutter];
    [self showReview:NO];
    if (!playable || !self.picker || !self.viewIfLoaded.window) {
        [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        return;
    }
    _movie = url;
    if (!self.showsControls) return [self useMedia];
    _player.player = [AVPlayer playerWithURL:url];
    [_player.player play];
    [self showReview:YES];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat width = bounds.size.width;
    CGFloat top = safe.top + 44;
    // Photos are 3:4 and videos 9:16, and the preview shows exactly what they'll have in them.
    CGFloat shape = self.recordsVideo ? 16.0 / 9 : 4.0 / 3;
    CGFloat height = MIN(width * shape, bounds.size.height - top - safe.bottom - 120);
    CGFloat across = self.recordsVideo ? height / shape : width;
    _preview.frame = CGRectMake((width - across) / 2, top, across, height);
    // Bounds and position, because a frame means nothing on a layer the app has given a transform.
    _previewLayer.bounds = _preview.bounds;
    _previewLayer.position = CGPointMake(CGRectGetMidX(_preview.bounds), CGRectGetMidY(_preview.bounds));
    _review.frame = _preview.frame;
    _player.frame = _preview.frame;
    _clock.frame = CGRectMake(0, safe.top, width, 44);
    CGFloat bar = top + height;
    CGFloat middle = bar + (bounds.size.height - safe.bottom - bar) / 2;
    _modes.frame = CGRectMake(width / 2 - 70, bar - 44, 140, 32);
    _shutter.frame = CGRectMake(width / 2 - 37, middle - 37, 74, 74);
    _cancel.frame = CGRectMake(16, middle - 22, 90, 44);
    _retake.frame = CGRectMake(16, middle - 22, 90, 44);
    _use.frame = CGRectMake(width - 116, middle - 22, 100, 44);
    _flip.frame = CGRectMake(width - 66, middle - 22, 44, 44);
}

/// Runs the camera again after something the app showed on top of this screen closes.
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    AVCaptureSession *session = _session;
    dispatch_async(_queue, ^{ if (!session.isRunning) [session startRunning]; });
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_timer invalidate];
    _timer = nil;
    [_player.player pause];
    AVCaptureSession *session = _session;
    dispatch_async(_queue, ^{ [session stopRunning]; });
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!self.isBeingDismissed && self.presentingViewController) return;
    UIImagePickerController *picker = self.picker;
    if (picker && objc_getAssociatedObject(picker, BetterSimScreenKey) == self) {
        objc_setAssociatedObject(picker, BetterSimScreenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    self.picker = nil;
}

- (void)configure {
    AVCaptureDevicePosition position = _device == UIImagePickerControllerCameraDeviceFront ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    dispatch_async(_queue, ^{
        AVCaptureDevice *camera = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera mediaType:AVMediaTypeVideo position:position];
        AVCaptureDeviceInput *input = camera ? [AVCaptureDeviceInput deviceInputWithDevice:camera error:nil] : nil;
        [self->_session beginConfiguration];
        if (self->_input) [self->_session removeInput:self->_input];
        if (input && [self->_session canAddInput:input]) {
            [self->_session addInput:input];
            self->_input = input;
        }
        if (![self->_session.outputs containsObject:self->_output] && [self->_session canAddOutput:self->_output]) [self->_session addOutput:self->_output];
        if (![self->_session.outputs containsObject:self->_movieOutput] && [self->_session canAddOutput:self->_movieOutput]) [self->_session addOutput:self->_movieOutput];
        [self->_session commitConfiguration];
    });
}

- (void)showReview:(BOOL)review {
    _reviewing = review;
    BOOL controls = self.showsControls, recording = _movieOutput.isRecording;
    _review.hidden = !review || !_photo;
    _player.hidden = !review || !_movie;
    _shutter.hidden = review || !controls;
    _cancel.hidden = review || recording || !controls;
    _flip.hidden = review || recording || !controls;
    _modes.hidden = review || recording || !controls || !self.offersBothModes;
    _clock.hidden = review || !controls || !self.recordsVideo;
    _retake.hidden = !review;
    _use.hidden = !review;
}

- (void)shoot {
    _shutter.enabled = NO;
    [_output capturePhotoWithSettings:[AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey: AVVideoCodecTypeJPEG}] delegate:self];
}

- (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:(NSError *)error {
    NSData *data = photo.fileDataRepresentation;
    UIImage *image = data ? [UIImage imageWithData:data] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_shutter.enabled = YES;
        if (!image) return;
        self->_photo = [self portrait:image];
        // An app with controls of its own gets the photo straight away, without a review.
        if (!self.showsControls) return [self useMedia];
        self->_review.image = self->_photo;
        [self showReview:YES];
    });
}

/// The middle of the frame in the 3:4 shape of a phone photo, which is also what the preview shows.
- (UIImage *)portrait:(UIImage *)image {
    CGImageRef full = image.CGImage;
    CGFloat width = CGImageGetWidth(full), height = CGImageGetHeight(full);
    CGFloat cropWidth = MIN(width, height * 3 / 4);
    CGImageRef cropped = CGImageCreateWithImageInRect(full, CGRectIntegral(CGRectMake((width - cropWidth) / 2, 0, cropWidth, height)));
    UIImage *result = [UIImage imageWithCGImage:cropped scale:1 orientation:UIImageOrientationUp];
    CGImageRelease(cropped);
    return result;
}

- (void)discardMovie {
    [_player.player pause];
    _player.player = nil;
    if (_movie) [NSFileManager.defaultManager removeItemAtURL:_movie error:nil];
    _movie = nil;
}

- (void)retake {
    _photo = nil;
    [self discardMovie];
    [self showReview:NO];
}

- (void)flip {
    _device = _device == UIImagePickerControllerCameraDeviceFront ? UIImagePickerControllerCameraDeviceRear : UIImagePickerControllerCameraDeviceFront;
    UIImagePickerController *picker = self.picker;
    if (picker) objc_setAssociatedObject(picker, BetterSimCameraDeviceKey, @(_device), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self configure];
}

- (NSDictionary *)photoInfo:(UIImage *)photo editable:(BOOL)editable {
    NSMutableDictionary *info = [@{
        UIImagePickerControllerMediaType: UTTypeImage.identifier,
        UIImagePickerControllerOriginalImage: photo,
        UIImagePickerControllerMediaMetadata: @{
            (NSString *)kCGImagePropertyOrientation: @1,
            (NSString *)kCGImagePropertyPixelWidth: @(photo.size.width),
            (NSString *)kCGImagePropertyPixelHeight: @(photo.size.height),
        },
    } mutableCopy];
    // UIKit lets people crop to a square first. The middle square stands in for that step.
    if (editable) {
        CGFloat side = MIN(photo.size.width, photo.size.height);
        CGRect crop = CGRectMake((photo.size.width - side) / 2, (photo.size.height - side) / 2, side, side);
        CGImageRef square = CGImageCreateWithImageInRect(photo.CGImage, crop);
        info[UIImagePickerControllerEditedImage] = [UIImage imageWithCGImage:square];
        info[UIImagePickerControllerCropRect] = [NSValue valueWithCGRect:crop];
        CGImageRelease(square);
    }
    return info;
}

- (void)useMedia {
    UIImagePickerController *picker = self.picker;
    if (!picker || (!_photo && !_movie)) return [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
    NSDictionary *info = _movie ? @{UIImagePickerControllerMediaType: UTTypeMovie.identifier, UIImagePickerControllerMediaURL: _movie}
                                : [self photoInfo:_photo editable:picker.allowsEditing];
    [_player.player pause];
    // The app owns the video now, and an app with its own controls may take more.
    _movie = nil;
    _photo = nil;
    id<UINavigationControllerDelegate, UIImagePickerControllerDelegate> delegate = picker.delegate;
    if ([delegate respondsToSelector:@selector(imagePickerController:didFinishPickingMediaWithInfo:)]) {
        [delegate imagePickerController:picker didFinishPickingMediaWithInfo:info];
    } else {
        [picker dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)cancel {
    [self discardMovie];
    UIImagePickerController *picker = self.picker;
    id<UINavigationControllerDelegate, UIImagePickerControllerDelegate> delegate = picker.delegate;
    if (picker && [delegate respondsToSelector:@selector(imagePickerControllerDidCancel:)]) {
        [delegate imagePickerControllerDidCancel:picker];
    } else if (picker) {
        [picker dismissViewControllerAnimated:YES completion:nil];
    } else {
        [self.presentingViewController dismissViewControllerAnimated:YES completion:nil];
    }
}

@end

static BetterSimCameraScreen *BetterSimScreenFor(UIImagePickerController *picker) {
    BetterSimCameraScreen *screen = [[BetterSimCameraScreen alloc] initWithPicker:picker];
    objc_setAssociatedObject(picker, BetterSimScreenKey, screen, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return screen;
}

/// Remembers a camera setting on the picker, and shows it if the camera screen is already up.
static void BetterSimRemember(UIImagePickerController *picker, const void *key, id value) {
    objc_setAssociatedObject(picker, key, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [(BetterSimCameraScreen *)objc_getAssociatedObject(picker, BetterSimScreenKey) update];
}

static void BetterSimInstallPicker(void) {
    Class picker = UIImagePickerController.class;
    __block IMP available = BetterSimReplaceClassMethod(picker, @selector(isSourceTypeAvailable:), ^BOOL(id cls, UIImagePickerControllerSourceType type) {
        if (type == UIImagePickerControllerSourceTypeCamera && !BetterSimFromUIKit(__builtin_return_address(0))) return YES;
        return ((BOOL (*)(id, SEL, UIImagePickerControllerSourceType))available)(cls, @selector(isSourceTypeAvailable:), type);
    });
    __block IMP mediaTypes = BetterSimReplaceClassMethod(picker, @selector(availableMediaTypesForSourceType:), ^NSArray *(id cls, UIImagePickerControllerSourceType type) {
        if (type == UIImagePickerControllerSourceTypeCamera && !BetterSimFromUIKit(__builtin_return_address(0))) return @[UTTypeImage.identifier, UTTypeMovie.identifier];
        return ((NSArray *(*)(id, SEL, UIImagePickerControllerSourceType))mediaTypes)(cls, @selector(availableMediaTypesForSourceType:), type);
    });
    BetterSimReplaceClassMethod(picker, @selector(isCameraDeviceAvailable:), ^BOOL(id cls, UIImagePickerControllerCameraDevice device) { return YES; });
    BetterSimReplaceClassMethod(picker, @selector(isFlashAvailableForCameraDevice:), ^BOOL(id cls, UIImagePickerControllerCameraDevice device) { return NO; });
    BetterSimReplaceClassMethod(picker, @selector(availableCaptureModesForCameraDevice:), ^NSArray *(id cls, UIImagePickerControllerCameraDevice device) {
        return @[@(UIImagePickerControllerCameraCaptureModePhoto), @(UIImagePickerControllerCameraCaptureModeVideo)];
    });

    // UIKit throws when the camera source is set in the Simulator, so the picker keeps its source and remembers instead.
    __block IMP setSource = BetterSimReplace(picker, @selector(setSourceType:), ^(UIImagePickerController *self, UIImagePickerControllerSourceType type) {
        BOOL camera = type == UIImagePickerControllerSourceTypeCamera;
        objc_setAssociatedObject(self, BetterSimUsesCameraKey, @(camera), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!camera) ((void (*)(id, SEL, UIImagePickerControllerSourceType))setSource)(self, @selector(setSourceType:), type);
    });
    __block IMP source = BetterSimReplace(picker, @selector(sourceType), ^UIImagePickerControllerSourceType(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self) && !BetterSimFromUIKit(__builtin_return_address(0))) return UIImagePickerControllerSourceTypeCamera;
        return ((UIImagePickerControllerSourceType (*)(id, SEL))source)(self, @selector(sourceType));
    });

    // The camera's own settings only exist with the camera source, so they're kept here for the camera screen.
    __block IMP setDevice = BetterSimReplace(picker, @selector(setCameraDevice:), ^(UIImagePickerController *self, UIImagePickerControllerCameraDevice device) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimRemember(self, BetterSimCameraDeviceKey, @(device));
        ((void (*)(id, SEL, UIImagePickerControllerCameraDevice))setDevice)(self, @selector(setCameraDevice:), device);
    });
    __block IMP device = BetterSimReplace(picker, @selector(cameraDevice), ^UIImagePickerControllerCameraDevice(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return [objc_getAssociatedObject(self, BetterSimCameraDeviceKey) integerValue];
        return ((UIImagePickerControllerCameraDevice (*)(id, SEL))device)(self, @selector(cameraDevice));
    });
    __block IMP setCaptureMode = BetterSimReplace(picker, @selector(setCameraCaptureMode:), ^(UIImagePickerController *self, UIImagePickerControllerCameraCaptureMode mode) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimRemember(self, BetterSimCaptureModeKey, @(mode));
        ((void (*)(id, SEL, UIImagePickerControllerCameraCaptureMode))setCaptureMode)(self, @selector(setCameraCaptureMode:), mode);
    });
    __block IMP captureMode = BetterSimReplace(picker, @selector(cameraCaptureMode), ^UIImagePickerControllerCameraCaptureMode(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimCaptureMode(self);
        return ((UIImagePickerControllerCameraCaptureMode (*)(id, SEL))captureMode)(self, @selector(cameraCaptureMode));
    });
    __block IMP setFlashMode = BetterSimReplace(picker, @selector(setCameraFlashMode:), ^(UIImagePickerController *self, UIImagePickerControllerCameraFlashMode mode) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimRemember(self, BetterSimFlashModeKey, @(mode));
        ((void (*)(id, SEL, UIImagePickerControllerCameraFlashMode))setFlashMode)(self, @selector(setCameraFlashMode:), mode);
    });
    __block IMP flashMode = BetterSimReplace(picker, @selector(cameraFlashMode), ^UIImagePickerControllerCameraFlashMode(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return [objc_getAssociatedObject(self, BetterSimFlashModeKey) integerValue];
        return ((UIImagePickerControllerCameraFlashMode (*)(id, SEL))flashMode)(self, @selector(cameraFlashMode));
    });
    __block IMP setShowsControls = BetterSimReplace(picker, @selector(setShowsCameraControls:), ^(UIImagePickerController *self, BOOL shows) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimRemember(self, BetterSimShowsControlsKey, @(shows));
        ((void (*)(id, SEL, BOOL))setShowsControls)(self, @selector(setShowsCameraControls:), shows);
    });
    __block IMP showsControls = BetterSimReplace(picker, @selector(showsCameraControls), ^BOOL(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return [objc_getAssociatedObject(self, BetterSimShowsControlsKey) ?: @YES boolValue];
        return ((BOOL (*)(id, SEL))showsControls)(self, @selector(showsCameraControls));
    });
    __block IMP setOverlay = BetterSimReplace(picker, @selector(setCameraOverlayView:), ^(UIImagePickerController *self, UIView *overlay) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimRemember(self, BetterSimOverlayKey, overlay);
        ((void (*)(id, SEL, id))setOverlay)(self, @selector(setCameraOverlayView:), overlay);
    });
    __block IMP overlay = BetterSimReplace(picker, @selector(cameraOverlayView), ^UIView *(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return objc_getAssociatedObject(self, BetterSimOverlayKey);
        return ((id (*)(id, SEL))overlay)(self, @selector(cameraOverlayView));
    });
    __block IMP setTransform = BetterSimReplace(picker, @selector(setCameraViewTransform:), ^(UIImagePickerController *self, CGAffineTransform transform) {
        if (BetterSimPickerUsesCamera(self)) return BetterSimRemember(self, BetterSimTransformKey, [NSValue valueWithCGAffineTransform:transform]);
        ((void (*)(id, SEL, CGAffineTransform))setTransform)(self, @selector(setCameraViewTransform:), transform);
    });
    __block IMP transform = BetterSimReplace(picker, @selector(cameraViewTransform), ^CGAffineTransform(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) {
            NSValue *value = objc_getAssociatedObject(self, BetterSimTransformKey);
            return value ? value.CGAffineTransformValue : CGAffineTransformIdentity;
        }
        return ((CGAffineTransform (*)(id, SEL))transform)(self, @selector(cameraViewTransform));
    });
    __block IMP takePicture = BetterSimReplace(picker, @selector(takePicture), ^(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return [(BetterSimCameraScreen *)objc_getAssociatedObject(self, BetterSimScreenKey) shoot];
        ((void (*)(id, SEL))takePicture)(self, @selector(takePicture));
    });
    __block IMP startVideo = BetterSimReplace(picker, @selector(startVideoCapture), ^BOOL(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return [(BetterSimCameraScreen *)objc_getAssociatedObject(self, BetterSimScreenKey) startVideo];
        return ((BOOL (*)(id, SEL))startVideo)(self, @selector(startVideoCapture));
    });
    __block IMP stopVideo = BetterSimReplace(picker, @selector(stopVideoCapture), ^(UIImagePickerController *self) {
        if (BetterSimPickerUsesCamera(self)) return [(BetterSimCameraScreen *)objc_getAssociatedObject(self, BetterSimScreenKey) stopVideo];
        ((void (*)(id, SEL))stopVideo)(self, @selector(stopVideoCapture));
    });

    // A picker presented on its own is swapped for the camera screen, and stays out of sight.
    __block IMP present = BetterSimReplace(UIViewController.class, @selector(presentViewController:animated:completion:), ^(UIViewController *self, UIViewController *presented, BOOL animated, void (^completion)(void)) {
        if ([presented isKindOfClass:UIImagePickerController.class] && BetterSimPickerUsesCamera((UIImagePickerController *)presented)) {
            presented = BetterSimScreenFor((UIImagePickerController *)presented);
        }
        ((void (*)(id, SEL, id, BOOL, id))present)(self, @selector(presentViewController:animated:completion:), presented, animated, completion);
    });
    // A picker shown inside something else, as SwiftUI does, gets the camera screen on top of it once it appears.
    __block IMP appear = BetterSimReplace(picker, @selector(viewDidAppear:), ^(UIImagePickerController *self, BOOL animated) {
        ((void (*)(id, SEL, BOOL))appear)(self, @selector(viewDidAppear:), animated);
        if (BetterSimPickerUsesCamera(self) && !objc_getAssociatedObject(self, BetterSimScreenKey)) {
            [self presentViewController:BetterSimScreenFor(self) animated:NO completion:nil];
        }
    });
    // Dismissing the picker dismisses the camera screen, and then the picker too when the screen sat on top of it.
    __block IMP dismiss = BetterSimReplace(picker, @selector(dismissViewControllerAnimated:completion:), ^(UIImagePickerController *self, BOOL animated, void (^completion)(void)) {
        void (^original)(BOOL, void (^)(void)) = ^(BOOL animate, void (^done)(void)) {
            ((void (*)(id, SEL, BOOL, id))dismiss)(self, @selector(dismissViewControllerAnimated:completion:), animate, done);
        };
        BetterSimCameraScreen *screen = objc_getAssociatedObject(self, BetterSimScreenKey);
        UIViewController *presenter = screen.presentingViewController;
        if (!screen || !presenter) return original(animated, completion);
        objc_setAssociatedObject(self, BetterSimScreenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (presenter == self) {
            original(NO, ^{ original(animated, completion); });
        } else {
            [presenter dismissViewControllerAnimated:animated completion:completion];
        }
    });
}

__attribute__((constructor))
static void BetterSimCameraPickerLoad(void) {
    const char *port = getenv("BETTERSIM_CAMERA_PORT");
    if (!port || strtol(port, NULL, 10) <= 0) return;
    @autoreleasepool {
        BetterSimInstallPicker();
    }
}
