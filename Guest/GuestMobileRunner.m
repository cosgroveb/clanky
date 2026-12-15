#import "GuestMobileRunner.h"

@implementation GuestMobileRunner

- (void)launch:(int64_t)commandID requestJSON:(NSString *)requestJSON
    completion:(id<MobileGuestCompletion>)completion {
    [self launchCommand:commandID requestJSON:requestJSON ?: @"" completion:^(int64_t replyID, NSString *reply) {
        [completion complete:replyID resultJSON:reply];
    }];
}

- (void)cancel:(int64_t)commandID {
    [self cancelCommand:commandID];
}

@end
