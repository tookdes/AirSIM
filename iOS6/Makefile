TARGET := iphone:clang:10.3:6.0
ARCHS := armv7
INSTALL_TARGET_PROCESSES = AirSIM

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = AirSIM

AirSIM_FILES = $(wildcard Sources/*.m)
AirSIM_FRAMEWORKS = UIKit Foundation CoreGraphics Security CFNetwork SystemConfiguration MobileCoreServices QuartzCore CoreBluetooth AudioToolbox AVFoundation AddressBook
AirSIM_LIBRARIES = sqlite3
AirSIM_CFLAGS = -fobjc-arc -fblocks -Wno-deprecated-declarations -IVendor/mbedtls/include -ISources
AirSIM_LDFLAGS = -Wl,-U,_objc_msgSend_stret -Wl,-U,__Unwind_SjLj_Register -Wl,-U,__Unwind_SjLj_Resume -Wl,-U,__Unwind_SjLj_Unregister -Wl,-U,___fixdfdi -Wl,-U,___fixunsdfdi -Wl,-U,___floatundidf -Wl,-U,___udivdi3 -Wl,-U,___udivsi3 -Wl,-U,___umodsi3 -LVendor/mbedtls/lib -lmbedtls -lmbedx509 -lmbedcrypto
AirSIM_USE_MODULES = 0
AirSIM_INSTALL_PATH = /Applications
AirSIM_RESOURCE_DIRS = Resources

include $(THEOS_MAKE_PATH)/application.mk
