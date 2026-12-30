#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// AVFoundation answers what it does not like with an exception, and Swift cannot catch one: the app would end, and the call with it.
/// So everything that may throw is done here and comes back as an error.
@interface CaptureGuard : NSObject

+ (nullable AVCaptureSession *)sessionWithOutput:(AVCaptureVideoDataOutput *)output error:(NSError **)error NS_SWIFT_NAME(session(output:));

/// The only camera of the session from now on. The one before is taken out first: a video output has room for one connection.
+ (BOOL)useDevice:(AVCaptureDevice *)device
           format:(AVCaptureDeviceFormat *)format
          fastest:(CMTime)fastest
          slowest:(CMTime)slowest
          session:(AVCaptureSession *)session
            error:(NSError **)error NS_SWIFT_NAME(use(_:format:fastest:slowest:session:));

+ (BOOL)start:(AVCaptureSession *)session error:(NSError **)error NS_SWIFT_NAME(start(_:));
/// Has stopped, and holds no camera, when it returns.
+ (BOOL)stop:(AVCaptureSession *)session error:(NSError **)error NS_SWIFT_NAME(stop(_:));

@end

NS_ASSUME_NONNULL_END
