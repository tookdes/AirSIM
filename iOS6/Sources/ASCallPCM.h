#import "ASVoWLANRoute.h"

// Single-use. The owning client retains even a failed session until the call
// changes, so duplicate event snapshots cannot reset the retry budget.
@interface ASCallPCM : NSObject
@property (atomic, readonly) BOOL connected;
@property (atomic, readonly) BOOL finished;
- (instancetype)initWithRoute:(ASVoWLANRoute *)route call:(ASCallRecord *)call;
- (BOOL)matchesCall:(ASCallRecord *)call;
- (void)run;
- (void)cancel;
@end
