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
- (BOOL)upsertPairedDevice:(ASPairedDevice *)device;
- (BOOL)removePairedDevice:(NSString *)agentID;

// SMS messages
- (NSArray *)allSMSMessages;
- (NSArray *)smsThreads; // Array of NSDictionary: @{@"sender":..., @"messages":..., @"latest":...}
- (NSArray *)messagesForSender:(NSString *)sender;
- (void)mergeIncomingSMSMessages:(NSArray *)messages;
- (NSArray *)commitInbox:(NSArray *)messages;
- (NSArray *)commitInbox:(NSArray *)messages acknowledgedIDs:(NSArray **)ids;
- (BOOL)appendOutgoingSMSTo:(NSString *)recipient content:(NSString *)content agentID:(NSString *)agentID simSlot:(NSString *)simSlot;
- (BOOL)appendOutgoingSMSTo:(NSString *)recipient content:(NSString *)content agentID:(NSString *)agentID slot:(ASSIMSlot *)slot;
- (ASSIMSlot *)suggestedSIMSlotForSender:(NSString *)sender agentID:(NSString *)agentID candidates:(NSArray *)slots;
- (BOOL)deleteSMSMessage:(ASSMSMessage *)message;
- (BOOL)deleteSMSThreadForSender:(NSString *)sender;

// Call records
- (NSArray *)callHistory;
- (void)mergeCallRecords:(NSArray *)records;
- (void)appendCallRecord:(ASCallRecord *)record;
- (void)deleteCallRecordAtIndex:(NSUInteger)index;

@end
