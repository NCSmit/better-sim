import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import BetterSim

@MainActor
struct AppInjectorTests {
    @Test func readsTheProcessSimctlLaunched() {
        #expect(AppInjector.processIdentifier(launchOutput: "com.example.trails: 66929\n") == 66929)
        #expect(AppInjector.processIdentifier(launchOutput: "") == nil)
    }

    @Test func loadsNothingUntilItRelaunchesAnApp() {
        let injector = AppInjector(network: NetworkMonitor(), camera: SimulatorCamera(defaults: SimulatorCameraTests.scratchDefaults()))
        #expect(injector.features(of: "com.example.trails", on: "ABC").isEmpty)
    }

    @Test func onlyCountsProcessesInThatSimulator() {
        #expect(!AppInjector.isRunning(getpid(), on: "ABC"))
    }
}

@MainActor
struct SimulatorCameraTests {
    static func scratchDefaults() -> UserDefaults {
        UserDefaults(suiteName: "local.bettersim.tests.camera.\(UUID().uuidString)")!
    }

    static func size(of jpeg: Data) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        return (image.width, image.height)
    }

    @Test func drawsAMovingTestPattern() throws {
        let first = try #require(TestPatternProducer.draw(frame: 0, note: nil))
        let later = try #require(TestPatternProducer.draw(frame: 30, note: "Waiting for camera access"))
        #expect(first != later)
        #expect(Self.size(of: first).map { [$0.0, $0.1] } == [1280, 720])
    }

    static func codes(in jpeg: Data) -> [String] {
        guard let image = CIImage(data: jpeg),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return [] }
        return detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    static func qrCode(saying message: String) throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(message.utf8)
        let output = try #require(filter.outputImage)
        return try #require(CIContext().createCGImage(output, from: output.extent))
    }

    static func code128(saying message: String) throws -> CGImage {
        let filter = CIFilter.code128BarcodeGenerator()
        filter.message = Data(message.utf8)
        filter.quietSpace = 10
        filter.barcodeHeight = 60
        let output = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 4, y: 4))
        return try #require(CIContext().createCGImage(output, from: output.extent))
    }

    static func writePNG(_ image: CGImage, to file: URL) throws {
        let destination = try #require(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
    }

    @Test func testPatternHasAQRCodeToScan() throws {
        let frame = try #require(TestPatternProducer.draw(frame: 0, note: "Waiting for camera access"))
        #expect(Self.codes(in: frame) == [SimulatorCamera.testCode])
    }

    @Test func showsAnImageTheCodeInItStillScans() throws {
        let frame = try #require(StillImageProducer.draw(try Self.qrCode(saying: "hello from an image")))
        #expect(Self.size(of: frame).map { [$0.0, $0.1] } == [1280, 720])
        #expect(Self.codes(in: frame) == ["hello from an image"])
    }

    @Test func remembersAChosenImageWhileItExists() throws {
        let defaults = Self.scratchDefaults()
        let file = FileManager.default.temporaryDirectory.appending(path: "bettersim-\(UUID().uuidString).png")
        try Self.writePNG(try Self.qrCode(saying: "saved"), to: file)
        let camera = SimulatorCamera(defaults: defaults)
        camera.source = .image(file)
        #expect(SimulatorCamera(defaults: defaults).source == .image(file))
        try FileManager.default.removeItem(at: file)
        #expect(SimulatorCamera(defaults: defaults).source != .image(file), "a deleted image falls back to a camera or the test pattern")
    }

    @Test func fillsAnyCameraFrameTo720p() {
        let square = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 480, height: 480))
        #expect(MacCameraProducer.fill(square, to: SimulatorCamera.frameSize).extent == CGRect(x: 0, y: 0, width: 1280, height: 720))
    }

    @Test func remembersTheChosenCamera() {
        let defaults = Self.scratchDefaults()
        let camera = SimulatorCamera(defaults: defaults)
        camera.source = .testPattern
        #expect(defaults.string(forKey: "simulatorCamera") == SimulatorCamera.Source.testPatternID)
        #expect(SimulatorCamera(defaults: defaults).source == .testPattern)
    }

    @Test(.timeLimit(.minutes(1))) func streamsFramesOnlyWhileAnAppReads() async throws {
        let camera = SimulatorCamera(defaults: Self.scratchDefaults())
        camera.source = .testPattern
        let port = try await camera.start()
        defer { camera.stop() }
        #expect(camera.viewers == 0)
        let frames = try await Task.detached { try Self.readFrames(3, from: port) }.value
        #expect(frames.count == 3)
        #expect(frames.allSatisfy { Self.size(of: $0).map { [$0.0, $0.1] } == [1280, 720] })
        var attempts = 0
        while camera.viewers != 0, attempts < 100 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(camera.viewers == 0, "the camera stops once the last app hangs up")
    }

    /// Reads frames the way the library in the app does: a 4-byte big-endian length, then that many bytes of JPEG.
    nonisolated static func readFrames(_ count: Int, from port: UInt16) throws -> [Data] {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(descriptor) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(connected == 0)
        func read(_ length: Int) throws -> Data {
            var data = Data(count: length)
            var done = 0
            while done < length {
                let count = data.withUnsafeMutableBytes { recv(descriptor, $0.baseAddress! + done, length - done, 0) }
                try #require(count > 0, "the stream ended early")
                done += count
            }
            return data
        }
        return try (0..<count).map { _ in
            let header = try read(4)
            let length = header.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self)) }
            return try read(Int(length))
        }
    }
}

/// Builds the camera library and a small tool that uses the camera the way an app would, and runs the tool on the
/// throwaway device named in BETTERSIM_CAMERA_SCRATCH_UDID with the library loaded and the test pattern streaming.
@MainActor
@Suite(.serialized)
struct ScratchCameraTests {
    let udid = ProcessInfo.processInfo.environment["BETTERSIM_CAMERA_SCRATCH_UDID"]

    static let tool = #"""
    #import <AVFoundation/AVFoundation.h>
    #import <ImageIO/ImageIO.h>
    #import <QuartzCore/QuartzCore.h>

    @interface Receiver : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate, AVCapturePhotoCaptureDelegate, AVCaptureMetadataOutputObjectsDelegate, AVCaptureFileOutputRecordingDelegate>
    @property (atomic) NSInteger frames;
    @property (atomic) NSInteger started, paused, resumed, finished;
    @property (atomic) NSError *movieError;
    @property (atomic) double brightness;
    @property (atomic) AVMetadataMachineReadableCodeObject *code;
    @property (atomic) size_t width, height;
    @property (atomic) BOOL lit;
    @property (atomic) NSData *photo;
    @property (atomic) BOOL photoDone;
    @end

    @implementation Receiver
    - (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
        CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        size_t width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer);
        uint8_t *pixel = (uint8_t *)CVPixelBufferGetBaseAddress(buffer) + (height / 16) * row + (width / 8) * 4;
        self.lit = pixel[0] + pixel[1] + pixel[2] > 60;
        CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
        self.width = width;
        self.height = height;
        NSDictionary *exif = (__bridge NSDictionary *)CMGetAttachment(sampleBuffer, kCGImagePropertyExifDictionary, NULL);
        self.brightness = [exif[(id)kCGImagePropertyExifBrightnessValue] doubleValue];
        self.frames += 1;
    }
    - (void)captureOutput:(AVCaptureOutput *)output didOutputMetadataObjects:(NSArray<__kindof AVMetadataObject *> *)objects fromConnection:(AVCaptureConnection *)connection {
        if ([objects.firstObject isKindOfClass:AVMetadataMachineReadableCodeObject.class]) self.code = objects.firstObject;
    }
    - (void)captureOutput:(AVCapturePhotoOutput *)output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:(NSError *)error {
        self.photo = photo.fileDataRepresentation;
    }
    - (void)captureOutput:(AVCapturePhotoOutput *)output didFinishCaptureForResolvedSettings:(AVCaptureResolvedPhotoSettings *)settings error:(NSError *)error {
        self.photoDone = YES;
    }
    - (void)captureOutput:(AVCaptureFileOutput *)output didStartRecordingToOutputFileAtURL:(NSURL *)url fromConnections:(NSArray *)connections { self.started += 1; }
    - (void)captureOutput:(AVCaptureFileOutput *)output didPauseRecordingToOutputFileAtURL:(NSURL *)url fromConnections:(NSArray *)connections { self.paused += 1; }
    - (void)captureOutput:(AVCaptureFileOutput *)output didResumeRecordingToOutputFileAtURL:(NSURL *)url fromConnections:(NSArray *)connections { self.resumed += 1; }
    - (void)captureOutput:(AVCaptureFileOutput *)output didFinishRecordingToOutputFileAtURL:(NSURL *)url fromConnections:(NSArray *)connections error:(NSError *)error {
        self.movieError = error;
        self.finished += 1;
    }
    @end

    static void Spin(double seconds, BOOL (^until)(void)) {
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
        while ([end timeIntervalSinceNow] > 0 && !(until && until())) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
    }

    /// Only scans, for the one kind of code named on the command line.
    static void ScanFor(AVMetadataObjectType type) {
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:nil];
        AVCaptureSession *session = [AVCaptureSession new];
        if ([session canAddInput:input]) [session addInput:input];
        AVCaptureMetadataOutput *metadata = [AVCaptureMetadataOutput new];
        if ([session canAddOutput:metadata]) [session addOutput:metadata];
        Receiver *receiver = [Receiver new];
        [metadata setMetadataObjectsDelegate:receiver queue:dispatch_get_main_queue()];
        metadata.metadataObjectTypes = @[type];
        [session startRunning];
        Spin(5, ^BOOL { return receiver.code != nil; });
        printf("scanned %s %s\n", receiver.code.type.UTF8String ?: "none", receiver.code.stringValue.UTF8String ?: "none");
        [session stopRunning];
    }

    static NSURL *Movie(NSString *name) {
        NSURL *url = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.mov", name, NSUUID.UUID.UUIDString]];
        return url;
    }

    static void Describe(const char *name, NSURL *url, Receiver *receiver) {
    #pragma clang diagnostic push
    #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        AVURLAsset *asset = [AVURLAsset assetWithURL:url];
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        printf("%s %.0fx%.0f seconds %.1f error %ld playable %d\n", name, track.naturalSize.width, track.naturalSize.height, CMTimeGetSeconds(asset.duration), (long)receiver.movieError.code,
               receiver.movieError ? [receiver.movieError.userInfo[AVErrorRecordingSuccessfullyFinishedKey] boolValue] : asset.playable);
    #pragma clang diagnostic pop
    }

    /// Records movies the ways apps do.
    static void Record(void) {
        AVCaptureSession *session = [AVCaptureSession new];
        AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
        AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:nil];
        [session addInput:input];
        AVCaptureMovieFileOutput *output = [AVCaptureMovieFileOutput new];
        printf("movie can add %d\n", [session canAddOutput:output]);
        [session addOutput:output];
        printf("movie codecs %d\n", [output.availableVideoCodecTypes containsObject:AVVideoCodecTypeH264]);
        AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
        [output setOutputSettings:@{AVVideoCodecKey: AVVideoCodecTypeH264} forConnection:connection];
        Receiver *early = [Receiver new];
        [output startRecordingToOutputFileURL:Movie(@"early") recordingDelegate:early];
        Spin(3, ^BOOL { return early.finished > 0; });
        printf("movie before running error %ld\n", (long)early.movieError.code);
        [session startRunning];

        connection.videoOrientation = AVCaptureVideoOrientationPortrait;
        Receiver *receiver = [Receiver new];
        NSURL *portrait = Movie(@"portrait");
        [output startRecordingToOutputFileURL:portrait recordingDelegate:receiver];
        printf("movie recording %d\n", output.isRecording);
        Spin(10, ^BOOL { return CMTimeGetSeconds(output.recordedDuration) >= 1; });
        printf("movie started %ld size %d\n", (long)receiver.started, output.recordedFileSize >= 0);
        if (@available(iOS 18.0, *)) {
            [output pauseRecording];
            Spin(1.5, nil);
            printf("movie paused %d\n", output.isRecordingPaused);
            [output resumeRecording];
            Spin(0.5, nil);
            printf("movie pauses %ld resumes %ld\n", (long)receiver.paused, (long)receiver.resumed);
        }
        [output stopRecording];
        Spin(10, ^BOOL { return receiver.finished > 0; });
        printf("movie stopped %d finished %ld\n", !output.isRecording, (long)receiver.finished);
        Describe("movie portrait", portrait, receiver);

        Receiver *again = [Receiver new];
        [output startRecordingToOutputFileURL:portrait recordingDelegate:again];
        Spin(10, ^BOOL { return again.finished > 0; });
        printf("movie over another error %ld\n", (long)again.movieError.code);

        connection.videoOrientation = AVCaptureVideoOrientationLandscapeRight;
        output.maxRecordedDuration = CMTimeMake(1, 1);
        Receiver *limited = [Receiver new];
        NSURL *landscape = Movie(@"landscape");
        [output startRecordingToOutputFileURL:landscape recordingDelegate:limited];
        Spin(10, ^BOOL { return limited.finished > 0; });
        Describe("movie limited", landscape, limited);

        output.maxRecordedDuration = kCMTimeInvalid;
        Receiver *cut = [Receiver new];
        NSURL *short_ = Movie(@"cut");
        [output startRecordingToOutputFileURL:short_ recordingDelegate:cut];
        Spin(10, ^BOOL { return cut.started > 0; });
        connection.videoOrientation = AVCaptureVideoOrientationPortrait;
        Spin(0.3, nil);
        [session removeInput:input];
        [session stopRunning];
        Spin(10, ^BOOL { return cut.finished > 0; });
        printf("movie cut short finished %ld error %ld running %d\n", (long)cut.finished, (long)cut.movieError.code, session.isRunning);
        Describe("movie turned", short_, cut);
        [session addInput:input];
        [session startRunning];
        Receiver *removed = [Receiver new];
        NSURL *gone = Movie(@"gone");
        [output startRecordingToOutputFileURL:gone recordingDelegate:removed];
        Spin(10, ^BOOL { return removed.started > 0; });
        [session removeOutput:output];
        if (@available(iOS 18.0, *)) {
            [output pauseRecording];
        }
        Spin(10, ^BOOL { return removed.finished > 0; });
        printf("movie output removed finished %ld error %ld connection %d\n", (long)removed.finished, (long)removed.movieError.code, [output connectionWithMediaType:AVMediaTypeVideo] != nil);
        [session stopRunning];
        [NSFileManager.defaultManager removeItemAtURL:gone error:nil];
        for (NSURL *url in @[portrait, landscape, short_]) [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    }

    int main(int argc, char **argv) {
        setvbuf(stdout, NULL, _IONBF, 0);
        @autoreleasepool {
            if (argc > 1 && strcmp(argv[1], "movie") == 0) {
                Record();
                return 0;
            }
            if (argc > 1) {
                ScanFor(@(argv[1]));
                return 0;
            }
            AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionBack];
            printf("device %s\n", device.localizedName.UTF8String ?: "none");
            AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:nil];
            AVCaptureSession *session = [AVCaptureSession new];
            [session beginConfiguration];
            session.sessionPreset = AVCaptureSessionPresetPhoto;
            if ([session canAddInput:input]) [session addInput:input];
            AVCaptureVideoDataOutput *video = [AVCaptureVideoDataOutput new];
            video.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
            Receiver *receiver = [Receiver new];
            [video setSampleBufferDelegate:receiver queue:dispatch_queue_create("frames", DISPATCH_QUEUE_SERIAL)];
            if ([session canAddOutput:video]) [session addOutput:video];
            AVCapturePhotoOutput *photo = [AVCapturePhotoOutput new];
            if ([session canAddOutput:photo]) [session addOutput:photo];
            photo.highResolutionCaptureEnabled = YES;
            AVCaptureMetadataOutput *metadata = [AVCaptureMetadataOutput new];
            if ([session canAddOutput:metadata]) [session addOutput:metadata];
            [metadata setMetadataObjectsDelegate:receiver queue:dispatch_get_main_queue()];
            printf("qr available %d\n", [metadata.availableMetadataObjectTypes containsObject:AVMetadataObjectTypeQRCode]);
            metadata.metadataObjectTypes = @[AVMetadataObjectTypeQRCode];
            [session commitConfiguration];
            AVCaptureVideoPreviewLayer *preview = [AVCaptureVideoPreviewLayer layerWithSession:session];
            preview.frame = CGRectMake(0, 0, 390, 844);
            preview.videoGravity = AVLayerVideoGravityResizeAspectFill;
            [session startRunning];
            printf("running %d\n", session.isRunning);
            Spin(10, ^BOOL { return receiver.frames >= 20; });
            printf("frames %s %zux%zu lit %d\n", receiver.frames >= 20 ? "yes" : "no", receiver.width, receiver.height, receiver.lit);
            CALayer *content = preview.sublayers.firstObject;
            printf("preview %s\n", content.contents ? "yes" : "no");
            [video connectionWithMediaType:AVMediaTypeVideo].videoOrientation = AVCaptureVideoOrientationPortrait;
            NSInteger before = receiver.frames;
            Spin(5, ^BOOL { return receiver.frames >= before + 10; });
            printf("portrait %zux%zu\n", receiver.width, receiver.height);
            printf("settings say %dx%d\n", [video.videoSettings[(id)kCVPixelBufferWidthKey] intValue], [video.videoSettings[(id)kCVPixelBufferHeightKey] intValue]);
            device.videoZoomFactor = 2;
            before = receiver.frames;
            Spin(5, ^BOOL { return receiver.frames >= before + 10; });
            printf("zoomed %zux%zu brightness %.0f\n", receiver.width, receiver.height, receiver.brightness);
            device.videoZoomFactor = 1;
            [photo capturePhotoWithSettings:[AVCapturePhotoSettings photoSettingsWithFormat:@{AVVideoCodecKey: AVVideoCodecTypeJPEG}] delegate:receiver];
            Spin(5, ^BOOL { return receiver.photoDone; });
            CGImageSourceRef source = receiver.photo ? CGImageSourceCreateWithData((__bridge CFDataRef)receiver.photo, NULL) : NULL;
            CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
            printf("photo %zux%zu\n", image ? CGImageGetWidth(image) : 0, image ? CGImageGetHeight(image) : 0);
            if (image) CGImageRelease(image);
            if (source) CFRelease(source);
            Spin(5, ^BOOL { return receiver.code != nil; });
            printf("qr %s %s\n", receiver.code.type.UTF8String ?: "none", receiver.code.stringValue.UTF8String ?: "none");
            AVMetadataMachineReadableCodeObject *shown = receiver.code ? (id)[preview transformedMetadataObjectForMetadataObject:receiver.code] : nil;
            printf("qr on screen %s\n", shown && CGRectContainsPoint(shown.bounds, CGPointMake(195, 422)) && shown.corners.count == 4 ? "middle" : "elsewhere");
            metadata.rectOfInterest = CGRectMake(0, 0, 0.2, 0.2);
            Spin(0.5, nil);
            receiver.code = nil;
            Spin(1.5, nil);
            printf("qr outside interest %s\n", receiver.code ? "seen" : "none");
            metadata.rectOfInterest = [preview metadataOutputRectOfInterestForRect:CGRectMake(95, 322, 200, 200)];
            Spin(5, ^BOOL { return receiver.code != nil; });
            printf("qr inside interest %s\n", receiver.code ? "seen" : "none");
            [session stopRunning];
            printf("stopped %d\n", !session.isRunning);
        }
        return 0;
    }
    """#

    static let otherSources = ["BetterSimCameraMovie.m", "BetterSimCameraPicker.m"]
    static let frameworks = ["AVFoundation", "CoreGraphics", "CoreImage", "CoreMedia", "CoreVideo", "ImageIO", "QuartzCore", "UIKit", "UniformTypeIdentifiers", "Vision"]
        .flatMap { ["-framework", $0] }

    static func buildLibrary(in folder: URL) throws -> URL {
        let packageRoot = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let library = folder.appending(path: "\(SimulatorCamera.libraryName).dylib")
        try ScratchNetworkTests.buildForSimulator(
            packageRoot.appending(path: "Monitor/\(SimulatorCamera.libraryName).m"), to: library,
            extraArguments: ["-dynamiclib"] + otherSources.map { packageRoot.appending(path: "Monitor/\($0)").path(percentEncoded: false) } + frameworks
        )
        return library
    }

    /// An app that uses the parts of the camera that need a screen: VisionKit's scanner and UIImagePickerController.
    static let app = #"""
    import AVFoundation
    import UIKit
    import VisionKit

    @main
    final class AppDelegate: UIResponder, UIApplicationDelegate {
        var window: UIWindow?

        func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
            setvbuf(stdout, nil, _IONBF, 0)
            window = UIWindow(frame: UIScreen.main.bounds)
            window?.rootViewController = Root()
            window?.makeKeyAndVisible()
            return true
        }
    }

    final class Root: UIViewController, DataScannerViewControllerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private var started = false
        private var found: [String: CGPoint] = [:]
        private var picked: [UIImagePickerController.InfoKey: Any]?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !started else { return }
            started = true
            Task {
                await scan()
                await pick()
                print("done")
                exit(0)
            }
        }

        private func wait(_ seconds: Double, until done: () -> Bool = { false }) async {
            let end = Date.now.addingTimeInterval(seconds)
            while Date.now < end, !done() { try? await Task.sleep(for: .milliseconds(50)) }
        }

        private func scan() async {
            print("scanner supported \(DataScannerViewController.isSupported) available \(DataScannerViewController.isAvailable)")
            let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(), .text()], recognizesMultipleItems: true, isHighlightingEnabled: true)
            scanner.delegate = self
            scanner.modalPresentationStyle = .fullScreen
            await withCheckedContinuation { done in present(scanner, animated: false) { done.resume() } }
            do { try scanner.startScanning() } catch { print("scanner failed \(error)") }
            await wait(20) { found["code"] != nil && found["text"] != nil }
            let middle = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            if let code = found["code"] { print("scanner code \(hypot(code.x - middle.x, code.y - middle.y) < 30 ? "in the middle" : "at \(code)")") }
            print("scanner text \(found["text"] != nil)")
            let photo = try? await scanner.capturePhoto()
            print("scanner photo \(photo != nil)")
            scanner.stopScanning()
            await withCheckedContinuation { done in scanner.dismiss(animated: false) { done.resume() } }
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in added {
                let corners = item.bounds
                let middle = CGPoint(x: (corners.topLeft.x + corners.bottomRight.x) / 2, y: (corners.topLeft.y + corners.bottomRight.y) / 2)
                switch item {
                case .barcode(let code):
                    print("scanned \(code.payloadStringValue ?? "nothing")")
                    found["code"] = middle
                // Read as "Better Sim" on some versions.
                case .text(let text) where text.transcript.contains("Better"): found["text"] = middle
                default: break
                }
            }
        }

        private func pick() async {
            print("picker types \(UIImagePickerController.availableMediaTypes(for: .camera) ?? [])")
            let picker = UIImagePickerController()
            picker.sourceType = .camera
            picker.mediaTypes = ["public.movie", "public.image"]
            picker.cameraCaptureMode = .video
            picker.showsCameraControls = false
            let overlay = UIView(frame: CGRect(x: 0, y: 0, width: 50, height: 50))
            picker.cameraOverlayView = overlay
            picker.delegate = self
            await withCheckedContinuation { done in present(picker, animated: false) { done.resume() } }
            print("picker overlay \(overlay.window != nil)")
            await wait(5) { picker.startVideoCapture() }
            await wait(1.5)
            picker.stopVideoCapture()
            await wait(10) { picked != nil }
            if let url = picked?[.mediaURL] as? URL, let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first, let size = try? await track.load(.naturalSize) {
                print("picker video \(Int(size.width))x\(Int(size.height)) \(picked?[.mediaType] ?? "")")
            }
            picked = nil
            picker.cameraCaptureMode = .photo
            picker.takePicture()
            await wait(10) { picked != nil }
            if let image = picked?[.originalImage] as? UIImage { print("picker photo \(Int(image.size.width))x\(Int(image.size.height))") }
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) { picked = info }
    }
    """#

    static let appID = "local.bettersim.tests.camera"

    static func buildApp(in folder: URL) throws -> URL {
        let bundle = folder.appending(path: "CameraTest.app")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": appID, "CFBundleExecutable": "CameraTest", "CFBundlePackageType": "APPL", "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0", "MinimumOSVersion": "17.0", "NSCameraUsageDescription": "Tests the camera.", "UILaunchScreen": [String: Any](),
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: bundle.appending(path: "Info.plist"))
        let source = folder.appending(path: "CameraTest.swift")
        try app.write(to: source, atomically: true, encoding: .utf8)
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        try ScratchNetworkTests.run("/usr/bin/xcrun", [
            "-sdk", "iphonesimulator", "swiftc", "-parse-as-library", "-target", "\(architecture)-apple-ios17.0-simulator",
            source.path(percentEncoded: false), "-o", bundle.appending(path: "CameraTest").path(percentEncoded: false),
        ])
        try ScratchNetworkTests.run("/usr/bin/codesign", ["--force", "--sign", "-", bundle.path(percentEncoded: false)])
        return bundle
    }

    @Test(.timeLimit(.minutes(3))) func givesAnAppAScannerAndAPicker() async throws {
        guard let udid else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "bettersim-camera-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = try Self.buildLibrary(in: folder)
        let app = try Self.buildApp(in: folder)
        let camera = SimulatorCamera(defaults: SimulatorCameraTests.scratchDefaults())
        camera.source = .testPattern
        let port = try await camera.start()
        defer { camera.stop() }
        try await Simctl.run(["install", udid, app.path(percentEncoded: false)])
        let output = String(decoding: try await Simctl.run(["launch", "--console", "--terminate-running-process", udid, Self.appID], environment: [
            "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": library.path(percentEncoded: false),
            "SIMCTL_CHILD_BETTERSIM_CAMERA_PORT": String(port),
        ]), as: UTF8.self)
        try await Simctl.run(["uninstall", udid, Self.appID])
        #expect(output.contains("scanner supported true available true"), "\(output)")
        #expect(output.contains("scanned \(SimulatorCamera.testCode)"))
        #expect(output.contains("scanner code in the middle"))
        #expect(output.contains("scanner text true"))
        #expect(output.contains("scanner photo true"))
        #expect(output.contains(#"picker types ["public.image", "public.movie"]"#))
        #expect(output.contains("picker overlay true"))
        #expect(output.contains("picker video 720x1280 public.movie"))
        #expect(output.contains("picker photo 540x720"))
        #expect(output.contains("done"))
    }

    @Test(.timeLimit(.minutes(2))) func givesAToolOnTheSimulatorACamera() async throws {
        guard let udid else { return }
        let folder = FileManager.default.temporaryDirectory.appending(path: "bettersim-camera-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = try Self.buildLibrary(in: folder)
        let toolSource = folder.appending(path: "camera.m")
        try Self.tool.write(to: toolSource, atomically: true, encoding: .utf8)
        let tool = folder.appending(path: "camera")
        try ScratchNetworkTests.buildForSimulator(toolSource, to: tool, extraArguments: Self.frameworks)

        let camera = SimulatorCamera(defaults: SimulatorCameraTests.scratchDefaults())
        camera.source = .testPattern
        let port = try await camera.start()
        defer { camera.stop() }
        let environment = [
            "SIMCTL_CHILD_DYLD_INSERT_LIBRARIES": library.path(percentEncoded: false),
            "SIMCTL_CHILD_BETTERSIM_CAMERA_PORT": String(port),
        ]
        let output = String(decoding: try await Simctl.run(["spawn", udid, tool.path(percentEncoded: false)], environment: environment), as: UTF8.self)
        #expect(output.contains("device Back Camera"), "\(output)")
        #expect(output.contains("running 1"))
        #expect(output.contains("frames yes 1280x720 lit 1"))
        #expect(output.contains("preview yes"))
        #expect(output.contains("portrait 720x1280"))
        #expect(output.contains("settings say 720x1280"))
        #expect(output.contains("zoomed 720x1280 brightness 3"))
        #expect(output.contains("photo 1280x720"))
        #expect(output.contains("qr available 1"))
        #expect(output.contains("qr org.iso.QRCode \(SimulatorCamera.testCode)"))
        #expect(output.contains("qr on screen middle"))
        #expect(output.contains("qr outside interest none"))
        #expect(output.contains("qr inside interest seen"))
        #expect(output.contains("stopped 1"))

        let movies = String(decoding: try await Simctl.run(["spawn", udid, tool.path(percentEncoded: false), "movie"], environment: environment), as: UTF8.self)
        #expect(movies.contains("movie can add 1"), "\(movies)")
        #expect(movies.contains("movie codecs 1"))
        #expect(movies.contains("movie before running error -11805"))
        #expect(movies.contains("movie recording 1"))
        #expect(movies.contains("movie started 1 size 1"))
        #expect(movies.contains("movie stopped 1 finished 1"))
        #expect(movies.contains("movie over another error -11823"))
        #expect(movies.contains("movie limited 1280x720 seconds 1.0 error -11810 playable 1"))
        #expect(movies.contains("movie cut short finished 1 error 0 running 0"))
        #expect(movies.contains("movie turned 1280x720"))
        #expect(movies.contains("movie output removed finished 1 error 0 connection 0"))
        let portrait = try #require(movies.split(separator: "\n").first { $0.hasPrefix("movie portrait 720x1280") }?.split(separator: " "))
        #expect(portrait.suffix(4) == ["error", "0", "playable", "1"])
        let seconds = try #require(Double(portrait[4]))
        if movies.contains("movie paused 1") {
            #expect(movies.contains("movie pauses 1 resumes 1"))
            #expect((1.2...2.2).contains(seconds), "the time spent paused isn't in the movie")
        }

        let barcode = folder.appending(path: "barcode.png")
        try SimulatorCameraTests.writePNG(try SimulatorCameraTests.code128(saying: "BETTERSIM-128"), to: barcode)
        camera.source = .image(barcode)
        let scanned = String(decoding: try await Simctl.run(["spawn", udid, tool.path(percentEncoded: false), "org.iso.Code128"], environment: environment), as: UTF8.self)
        #expect(scanned.contains("scanned org.iso.Code128 BETTERSIM-128"), "\(scanned)")
    }
}
