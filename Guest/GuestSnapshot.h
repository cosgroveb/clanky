#import <Foundation/Foundation.h>

extern const NSUInteger GuestSnapshotLimit;
extern const NSUInteger GuestOutputLimit;

NSData *GuestBashProgram(NSData *command);
NSDictionary *GuestDecodeSnapshot(NSData *snapshot);
NSData *GuestDecodeBytes(id value);
BOOL GuestValidName(NSData *bytes);
BOOL GuestNoNUL(NSData *bytes);
