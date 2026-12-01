#import <WebRTC/WebRTC.h>
#import "RTCAudioDeviceCompatibility.h"

#import <WebRTC/RTCFieldTrials.h>

// The pinned SDK's Objective-C factory cannot accept per-factory trials.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static inline void ToupingInitializeWebRTCFieldTrials(NSDictionary<NSString *, NSString *> *trials) {
    RTCInitFieldTrialDictionary(trials);
}
#pragma clang diagnostic pop
