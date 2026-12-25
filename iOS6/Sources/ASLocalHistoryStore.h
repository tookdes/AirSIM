#import <Foundation/Foundation.h>
#import "ASModels.h"

@interface ASLocalHistoryStore : NSObject

+ (instancetype)sharedStore;

// Connection mode & settings
@property (nonatomic, assign) ASConnectionMode connectionMode;
@property (nonatomic, copy) NSString *selectedAgentID;
@property (nonatomic, copy) NSString *relayURL;
@property (nonatomic, assign) BOOL backgroundVoIPKeepAlive;

// Paired devices
- (NSArray *)pairedDevices;
- (ASPairedDevice *)deviceForAgentID:(NSString *)agentID;
- (void)upsertPairedDevice:(ASPairedDevice *)device;
- (void)removePairedDevice:(NSString *)agentID;

// SMS messages
- (NSArray *)allSMSMessages;
- (NSArray *)smsThreads; // Array of NSDictionary: @{@"sender":..., @"messages":..., @"latest":...}
- (NSArray *)messagesForSender:(NSString *)sender;
- (void)mergeIncomingSMSMessages:(NSArray *)messages;
- (NSArray *)commitInbox:(NSArray *)messages;
- (void)appendOutgoingSMSTo:(NSString *)recipient content:(NSString *)content agentID:(NSString *)agentID simSlot:(NSString *)simSlot;
- (void)deleteSMSMessage:(ASSMSMessage *)message;
- (void)deleteSMSThreadForSender:(NSString *)sender;

// Call records
- (NSArray *)callHistory;
- (void)mergeCallRecords:(NSArray *)records;
- (void)appendCallRecord:(ASCallRecord *)record;
- (void)deleteCallRecordAtIndex:(NSUInteger)index;

@end
