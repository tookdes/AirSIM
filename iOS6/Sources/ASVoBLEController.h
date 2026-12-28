#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import "ASModels.h"

@interface ASVoBLEPeripheralItem : NSObject
@property (nonatomic, strong) CBPeripheral *peripheral;
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) NSInteger rssi;
@end

@class ASVoBLEController;
@protocol ASVoBLEControllerDelegate <NSObject>
@optional
- (void)vobleController:(ASVoBLEController *)controller didUpdateBluetoothPoweredOn:(BOOL)poweredOn;
- (void)vobleController:(ASVoBLEController *)controller didUpdatePeripherals:(NSArray *)peripherals;
- (void)vobleController:(ASVoBLEController *)controller didUpdateStatusText:(NSString *)statusText ready:(BOOL)ready;
- (void)vobleController:(ASVoBLEController *)controller didPresentSASCode:(NSString *)sasCode;
- (void)vobleController:(ASVoBLEController *)controller didReceiveCallStatus:(ASCallRecord *)call;
- (void)vobleController:(ASVoBLEController *)controller didReceiveSMS:(ASSMSMessage *)sms;
- (void)vobleController:(ASVoBLEController *)controller didUpdateSIMSlots:(NSArray *)slots forAgentID:(NSString *)agentID;
@end

/// Full CoreBluetooth Central controller for iOS 6 (ARMv7) with Q5/Q6 runtime guards.
@interface ASVoBLEController : NSObject

+ (instancetype)sharedController;

@property (nonatomic, weak) id<ASVoBLEControllerDelegate> delegate;
@property (nonatomic, weak) id<ASVoBLEControllerDelegate> pairingDelegate;
@property (nonatomic, readonly) NSString *authenticatedIdentity;
@property (nonatomic, readonly) BOOL bluetoothPoweredOn;
@property (nonatomic, readonly) BOOL isReady;
@property (nonatomic, readonly) BOOL isAudioActive;
@property (nonatomic, readonly) NSString *statusText;
@property (nonatomic, readonly) NSString *pendingSASCode;
@property (nonatomic, readonly) NSString *connectedPeripheralID;
@property (nonatomic, readonly) NSArray *discoveredPeripherals;

- (void)startScanning;
- (void)stopScanning;
- (void)connectToPeripheral:(CBPeripheral *)peripheral;
- (void)disconnect;
- (void)confirmPairingSAS;
// Pass the original code object delivered to the alert, not a later pendingSASCode.
- (void)confirmPairingSASCode:(NSString *)code;
- (void)unpairCurrentDevice;

// Call & SMS controls over VoBLE ControlRX
- (void)dialNumber:(NSString *)number completion:(void (^)(NSError *error))completion;
- (void)dialNumber:(NSString *)number localID:(NSString *)localID simAccount:(NSString *)account completion:(void (^)(NSError *error))completion;
- (void)answerCall:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)rejectCall:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)hangupCall:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)sendDTMF:(NSString *)digit callID:(NSString *)callID completion:(void (^)(NSError *error))completion;
- (void)sendSMSTo:(NSString *)number text:(NSString *)text completion:(void (^)(NSError *error))completion;

- (void)sendSMSTo:(NSString *)number text:(NSString *)text simAccount:(NSString *)account completion:(void (^)(NSError *error))completion;

// Full-duplex G.711 u-law + AES-256-GCM audio bridge
- (void)startAudioForCallID:(NSString *)callID;
- (void)stopAudio;

@end
