# Standalone, offline iOS 6 device tests. No installation or package target needed.
TARGET := iphone:clang:10.3:6.0
ARCHS := armv7
FINALPACKAGE := 1
DEBUG := 0
include $(THEOS)/makefiles/common.mk

TOOL_NAME = KeypadTest CompatTest

KeypadTest_FILES = InCallKeypad.m ../Sources/ASInCallViewController.m
KeypadTest_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore
KeypadTest_CFLAGS = -fobjc-arc -fblocks -Wno-deprecated-declarations -I../Sources
KeypadTest_LDFLAGS = -Wl,-U,_objc_msgSend_stret -Wl,-U,___floatundidf
KeypadTest_USE_MODULES = 0

CompatTest_FILES = CompatProtocol.m OfflineRegression.m \
	../Sources/ASPrivateFile.m \
	../Sources/ASLocalHistoryStore.m \
	../Sources/ASVoWLANClient.m \
	../Sources/ASCrypto.m \
	../Sources/ASVoWLANAuth.m \
	../Sources/ASKeychainStore.m \
	../Sources/ASModels.m \
	../Sources/ASVoBLEProtocol.m \
	../Sources/ASVoWLANRoute.m \
	../Sources/ASTLSTransport.m \
	../Sources/ASSamsungPairingClient.m
CompatTest_FRAMEWORKS = Foundation Security CFNetwork
CompatTest_CFLAGS = -fobjc-arc -fblocks -Wno-deprecated-declarations -I../Vendor/mbedtls/include -I../Sources
CompatTest_LDFLAGS = -Wl,-U,_objc_msgSend_stret -Wl,-U,__Unwind_SjLj_Register -Wl,-U,__Unwind_SjLj_Resume -Wl,-U,__Unwind_SjLj_Unregister -Wl,-U,___fixdfdi -Wl,-U,___fixunsdfdi -Wl,-U,___floatundidf -Wl,-U,___udivdi3 -Wl,-U,___udivsi3 -Wl,-U,___umodsi3 -L../Vendor/mbedtls/lib -lmbedtls -lmbedx509 -lmbedcrypto
CompatTest_USE_MODULES = 0

include $(THEOS_MAKE_PATH)/tool.mk

after-all::
	@mkdir -p .theos/KeypadTest.app
	@cp "$(THEOS_OBJ_DIR)/KeypadTest" ../Resources/InCall*.png .theos/KeypadTest.app/
	@plutil -create binary1 .theos/KeypadTest.app/Info.plist
	@plutil -insert CFBundleExecutable -string KeypadTest .theos/KeypadTest.app/Info.plist
	@plutil -insert CFBundleIdentifier -string local.offline.keypadtest .theos/KeypadTest.app/Info.plist
	@plutil -insert CFBundlePackageType -string APPL .theos/KeypadTest.app/Info.plist
	@cp "$(THEOS_OBJ_DIR)/CompatTest" .theos/CompatTest
