#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^GuestResultHandler)(int64_t commandID, NSString *resultJSON);
typedef void (^GuestSetupHandler)(NSString *_Nullable stateJSON, NSError *_Nullable error);

@interface GuestRunner : NSObject

// The root must be writable and contain data/ and meta.db.
- (int)bootWithRootPath:(NSString *)rootPath;
- (void)prepareAllowingInstallation:(BOOL)allowInstallation completion:(GuestSetupHandler)completion;
- (void)launchCommand:(int64_t)commandID requestJSON:(NSString *)requestJSON
           completion:(GuestResultHandler)completion;
- (void)cancelCommand:(int64_t)commandID;

@end

NS_ASSUME_NONNULL_END
