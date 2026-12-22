#import "BetterSimCameraMovie.h"

const int32_t BetterSimSampleRate = 44100;
static const int32_t BetterSimMovieFrameRate = 30;

CMSampleBufferRef BetterSimCopySilence(CMTime start, CMItemCount frames) {
    if (frames <= 0) return NULL;
    AudioStreamBasicDescription format = {
        .mSampleRate = BetterSimSampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2, .mFramesPerPacket = 1, .mBytesPerFrame = 2, .mChannelsPerFrame = 1, .mBitsPerChannel = 16,
    };
    CMAudioFormatDescriptionRef description = NULL;
    if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &format, 0, NULL, 0, NULL, NULL, &description) != noErr) return NULL;
    CMBlockBufferRef block = NULL;
    CMSampleBufferRef sample = NULL;
    size_t length = (size_t)frames * 2;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, length, kCFAllocatorDefault, NULL, 0, length, kCMBlockBufferAssureMemoryNowFlag, &block) == noErr
        && CMBlockBufferFillDataBytes(0, block, 0, length) == noErr) {
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, block, description, frames, start, NULL, &sample);
    }
    if (block) CFRelease(block);
    CFRelease(description);
    return sample;
}

@interface BetterSimMovieRecorder ()
@property (atomic) BOOL paused;
@end

@implementation BetterSimMovieRecorder {
    dispatch_queue_t _queue;
    AVAssetWriter *_writer;
    AVAssetWriterInput *_video;
    AVAssetWriterInput *_audio;
    AVAssetWriterInputPixelBufferAdaptor *_adaptor;
    NSError *_failure;
    BOOL _running;
    BOOL _done;
    BOOL _skipped;
    CMTime _start;
    CMTime _last;
    CMTime _end;
    CMTime _offset;
    int64_t _soundFrames;
}

- (instancetype)initWithURL:(NSURL *)url size:(CMVideoDimensions)size settings:(NSDictionary *)settings sound:(BOOL)sound metadata:(NSArray<AVMetadataItem *> *)metadata {
    if ((self = [super init])) {
        _url = url;
        _size = size;
        _queue = dispatch_queue_create("local.bettersim.camera.movie", DISPATCH_QUEUE_SERIAL);
        _maxDuration = kCMTimeInvalid;
        _start = _last = _end = kCMTimeInvalid;
        _offset = kCMTimeZero;
        if ([NSFileManager.defaultManager fileExistsAtPath:url.path]) {
            _failure = [self error:AVErrorFileAlreadyExists playable:NO];
            return self;
        }
        NSError *error = nil;
        // Movie file outputs always write QuickTime movies, whatever the file is called.
        _writer = [AVAssetWriter assetWriterWithURL:url fileType:AVFileTypeQuickTimeMovie error:&error];
        if (!_writer) {
            _failure = error ?: [self error:AVErrorUnknown playable:NO];
            return self;
        }
        if (metadata.count) _writer.metadata = metadata;
        NSDictionary *plain = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(size.width), AVVideoHeightKey: @(size.height)};
        NSMutableDictionary *wanted = [plain mutableCopy];
        [wanted addEntriesFromDictionary:settings ?: @{}];
        wanted[AVVideoWidthKey] = @(size.width);
        wanted[AVVideoHeightKey] = @(size.height);
        BOOL usable = NO;
        @try { usable = [_writer canApplyOutputSettings:wanted forMediaType:AVMediaTypeVideo]; } @catch (NSException *exception) {}
        _video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:usable ? wanted : plain];
        _video.expectsMediaDataInRealTime = YES;
        _adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:_video sourcePixelBufferAttributes:nil];
        [_writer addInput:_video];
        if (sound) {
            _audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC), AVSampleRateKey: @(BetterSimSampleRate), AVNumberOfChannelsKey: @1, AVEncoderBitRateKey: @64000,
            }];
            _audio.expectsMediaDataInRealTime = YES;
            [_writer addInput:_audio];
        }
    }
    return self;
}

- (NSError *)error:(AVError)code playable:(BOOL)playable {
    return [NSError errorWithDomain:AVFoundationErrorDomain code:code userInfo:@{AVErrorRecordingSuccessfullyFinishedKey: @(playable)}];
}

- (CMTime)durationSoFar {
    if (CMTIME_IS_INVALID(_start)) return kCMTimeZero;
    return CMTimeSubtract(_end, _start);
}

- (CMTime)duration {
    __block CMTime duration;
    dispatch_sync(_queue, ^{ duration = [self durationSoFar]; });
    return duration;
}

- (int64_t)fileSize {
    return (int64_t)[[NSFileManager.defaultManager attributesOfItemAtPath:_url.path error:nil] fileSize];
}

- (void)append:(CVPixelBufferRef)buffer time:(CMTime)time {
    CVPixelBufferRetain(buffer);
    dispatch_async(_queue, ^{
        [self write:buffer time:time];
        CVPixelBufferRelease(buffer);
    });
}

- (void)write:(CVPixelBufferRef)buffer time:(CMTime)time {
    if (_done) return;
    if (_failure) return [self finishWithError:_failure];
    if (!_running) {
        if (![_writer startWriting]) return [self finishWithError:_writer.error ?: [self error:AVErrorUnknown playable:NO]];
        _running = YES;
    }
    if (self.paused) {
        _skipped = YES;
        return;
    }
    // What was skipped while paused leaves no gap: the next frame follows the last one written.
    if (_skipped && CMTIME_IS_VALID(_end)) _offset = CMTimeSubtract(time, _end);
    _skipped = NO;
    time = CMTimeSubtract(time, _offset);
    BOOL first = CMTIME_IS_INVALID(_start);
    if (first) [_writer startSessionAtSourceTime:time];
    else if (CMTimeCompare(time, _last) <= 0) return;
    // A movie never runs over its limit. When a frame comes too late for it, the one before stays up until the end.
    CMTime limit = CMTIME_IS_NUMERIC(self.maxDuration) ? CMTimeAdd(first ? time : _start, self.maxDuration) : kCMTimePositiveInfinity;
    if (!first && CMTimeCompare(time, limit) >= 0) {
        _end = limit;
        [self writeSilence];
        return [self finishWithError:[self error:AVErrorMaximumDurationReached playable:YES]];
    }
    if (!_video.isReadyForMoreMediaData) return;
    if (![_adaptor appendPixelBuffer:buffer withPresentationTime:time]) return [self finishWithError:_writer.error ?: [self error:AVErrorUnknown playable:NO]];
    if (first) _start = time;
    _last = time;
    _end = CMTimeMinimum(CMTimeAdd(time, CMTimeMake(1, BetterSimMovieFrameRate)), limit);
    [self writeSilence];
    if (first) {
        void (^started)(CMTime) = self.started;
        if (started) dispatch_async(dispatch_get_main_queue(), ^{ started(time); });
    }
    if (CMTimeCompare(_end, limit) >= 0) {
        [self finishWithError:[self error:AVErrorMaximumDurationReached playable:YES]];
    } else if (self.maxFileSize > 0 && self.fileSize >= self.maxFileSize) {
        [self finishWithError:[self error:AVErrorMaximumFileSizeReached playable:YES]];
    }
}

/// Keeps the silent track as long as the picture.
- (void)writeSilence {
    if (!_audio.isReadyForMoreMediaData) return;
    int64_t wanted = (int64_t)(CMTimeGetSeconds([self durationSoFar]) * BetterSimSampleRate);
    CMSampleBufferRef silence = BetterSimCopySilence(CMTimeAdd(_start, CMTimeMake(_soundFrames, BetterSimSampleRate)), wanted - _soundFrames);
    if (!silence) return;
    if ([_audio appendSampleBuffer:silence]) _soundFrames = wanted;
    CFRelease(silence);
}

- (void)setPausedAndReport:(BOOL)paused {
    if (self.paused == paused) return;
    self.paused = paused;
    dispatch_async(dispatch_get_main_queue(), ^{
        // Gone once the recording has finished.
        void (^changed)(BOOL) = self.pauseChanged;
        if (changed) changed(paused);
    });
}

- (void)finish {
    dispatch_async(_queue, ^{ [self finishWithError:nil]; });
}

- (void)finishWithError:(NSError *)error {
    if (_done) return;
    _done = YES;
    void (^report)(NSError *) = ^(NSError *result) {
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^finished)(NSError *) = self.finished;
            self.finished = nil;
            self.started = nil;
            self.pauseChanged = nil;
            if (finished) finished(result);
        });
    };
    if (_failure || CMTIME_IS_INVALID(_start) || _writer.status != AVAssetWriterStatusWriting) {
        NSError *reason = error ?: _failure ?: _writer.error ?: [self error:AVErrorNoDataCaptured playable:NO];
        if (_writer.status == AVAssetWriterStatusWriting) [_writer cancelWriting];
        return report(reason);
    }
    [_video markAsFinished];
    [_audio markAsFinished];
    [_writer endSessionAtSourceTime:_end];
    [_writer finishWritingWithCompletionHandler:^{
        report(self->_writer.status == AVAssetWriterStatusCompleted ? error : self->_writer.error);
    }];
}

@end
