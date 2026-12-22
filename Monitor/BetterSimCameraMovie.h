// Writes the pretend camera's frames to a QuickTime movie, for AVCaptureMovieFileOutput.

#import <AVFoundation/AVFoundation.h>

/// Silent mono sound, for apps that record with a microphone. The Simulator offers apps one that never delivers any.
CMSampleBufferRef BetterSimCopySilence(CMTime start, CMItemCount frames) CF_RETURNS_RETAINED;
extern const int32_t BetterSimSampleRate;

@interface BetterSimMovieRecorder : NSObject
@property (nonatomic, readonly) NSURL *url;
@property (nonatomic, readonly) CMVideoDimensions size;
@property (nonatomic, readonly) CMTime duration;
@property (nonatomic, readonly) int64_t fileSize;
/// Both limits end the recording with the error AVFoundation gives. Invalid and 0 mean no limit.
@property (nonatomic) CMTime maxDuration;
@property (nonatomic) int64_t maxFileSize;
@property (atomic, readonly) BOOL paused;
/// Called on the main queue: once with the first frame's time, and once when the file is complete or has failed.
/// All three are let go of after that.
@property (nonatomic, copy) void (^started)(CMTime time);
@property (nonatomic, copy) void (^finished)(NSError *error);
@property (nonatomic, copy) void (^pauseChanged)(BOOL paused);

- (instancetype)initWithURL:(NSURL *)url size:(CMVideoDimensions)size settings:(NSDictionary *)settings sound:(BOOL)sound metadata:(NSArray<AVMetadataItem *> *)metadata;
- (void)append:(CVPixelBufferRef)buffer time:(CMTime)time;
/// Tells the app through `pauseChanged` when this changes anything.
- (void)setPausedAndReport:(BOOL)paused;
- (void)finish;
@end
