#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Install the bundled Alpine filesystem image (data/ and meta.db) into a writable app directory.
BOOL GuestInstallRootfs(NSURL *archive, NSURL *destination, NSError **error);

NS_ASSUME_NONNULL_END
