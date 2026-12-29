#import "CaptureGuard.h"

static void Say(NSError **error, NSString *what) {
  if (error) *error = [NSError errorWithDomain:@"Camera" code:1 userInfo:@{NSLocalizedDescriptionKey : what}];
}

static BOOL Try(NSError **error, void (^NS_NOESCAPE work)(void)) {
  @try {
    work();
    return YES;
  } @catch (NSException *exception) {
    Say(error, [NSString stringWithFormat:@"%@: %@", exception.name, exception.reason]);
    return NO;
  }
}

@implementation CaptureGuard

+ (AVCaptureSession *)sessionWithOutput:(AVCaptureVideoDataOutput *)output error:(NSError **)error {
  AVCaptureSession *session = [[AVCaptureSession alloc] init];
  __block BOOL added = NO;
  BOOL done = Try(error, ^{
    // The call has its own sound.
    session.usesApplicationAudioSession = NO;
    session.automaticallyConfiguresApplicationAudioSession = NO;
    session.automaticallyConfiguresCaptureDeviceForWideColor = NO;
    // The format of the camera counts, not a preset.
    session.sessionPreset = AVCaptureSessionPresetInputPriority;
    if (![session canAddOutput:output]) return;
    [session addOutput:output];
    added = YES;
  });
  if (done && !added) Say(error, @"The session does not take the output");
  return added ? session : nil;
}

+ (BOOL)useDevice:(AVCaptureDevice *)device
           format:(AVCaptureDeviceFormat *)format
          fastest:(CMTime)fastest
          slowest:(CMTime)slowest
          session:(AVCaptureSession *)session
            error:(NSError **)error {
  __block NSError *problem = nil;
  __block BOOL configuring = NO, locked = NO;
  NSError *thrown = nil;
  BOOL done = Try(&thrown, ^{
    BOOL there = NO;
    for (AVCaptureInput *input in session.inputs) {
      there = there || ([input isKindOfClass:AVCaptureDeviceInput.class] && [((AVCaptureDeviceInput *)input).device isEqual:device]);
    }
    [session beginConfiguration];
    configuring = YES;
    if (!there) {
      for (AVCaptureInput *input in [session.inputs copy]) [session removeInput:input];
      NSError *refused = nil;
      AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&refused];
      if (!input || ![session canAddInput:input]) {
        problem = refused ?: [NSError errorWithDomain:@"Camera" code:2 userInfo:@{NSLocalizedDescriptionKey : @"The session does not take the camera"}];
        return;
      }
      [session addInput:input];
      if (@available(iOS 16.0, *)) {
        // My picture goes on beside another app, where iOS allows it.
        if (session.isMultitaskingCameraAccessSupported) session.multitaskingCameraAccessEnabled = YES;
      }
    }
    NSError *busy = nil;
    if (![device lockForConfiguration:&busy]) {
      problem = busy;
      return;
    }
    locked = YES;
    device.activeFormat = format;
    // Center Stage and the like narrow what is allowed. Then the format's own rates have to do.
    NSError *rates = nil;
    if (!Try(&rates, ^{
          device.activeVideoMinFrameDuration = fastest;
          device.activeVideoMaxFrameDuration = slowest;
        })) {
      NSLog(@"Camera rates: %@", rates.localizedDescription);
    }
    if (device.isLowLightBoostSupported) device.automaticallyEnablesLowLightBoostWhenAvailable = YES;
  });
  if (locked) [device unlockForConfiguration];
  if (configuring && !Try(done ? &thrown : NULL, ^{ [session commitConfiguration]; })) done = NO;
  if (done && !problem) return YES;
  if (error) *error = problem ?: thrown;
  return NO;
}

+ (BOOL)start:(AVCaptureSession *)session error:(NSError **)error {
  return Try(error, ^{ [session startRunning]; });
}

+ (BOOL)stop:(AVCaptureSession *)session error:(NSError **)error {
  return Try(error, ^{
    [session stopRunning];
    for (AVCaptureInput *input in [session.inputs copy]) [session removeInput:input];
  });
}

@end
