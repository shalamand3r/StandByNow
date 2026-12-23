#import <CoreMotion/CoreMotion.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <substrate.h>

static NSString *const kPrefsSuite = @"com.shalamand3r.standbynow";
static CFStringRef const kPrefsNotify = CFSTR("com.shalamand3r.standbynow/ReloadPrefs");

static NSUserDefaults *gPrefs = nil;

static BOOL gEnabled = YES;
static BOOL gOpenOnSidewaysLock = NO;

static BOOL gUseVolume = NO;
static BOOL gUseDoubleLock = NO;
static BOOL gUseTripleLock = YES;
static BOOL gUseHoldLock = NO;
static BOOL gUseDoubleHome = NO;
static BOOL gUseTripleHome = NO;
static BOOL gUseHoldHome = NO;

// With the volume combo on, the first press waits this long for the other button before changing the volume.
static const NSTimeInterval kVolumeHoldTime = 0.25;
// The combo still counts until this long after the first press, as long as that button is still down.
static const NSTimeInterval kVolumeComboWindow = 0.5;

typedef NS_ENUM(NSInteger, VolumeButton) {
	VolumeButtonNone = -1,
	VolumeButtonDown = 0,
	VolumeButtonUp = 1,
};

static VolumeButton gHeldButton = VolumeButtonNone;
static long long gHeldModifiers = 0;
static id gHeldActions = nil;
static NSUInteger gHeldPressID = 0;
static NSTimeInterval gHeldPressTime = 0;
// The button whose press already reached the volume but can still become a late combo.
static VolumeButton gSentButton = VolumeButtonNone;
static BOOL gIgnoreRelease[2] = {NO, NO};

static NSTimeInterval gAutoOpenTime = 0;

static NSArray *AmbientControllers(void) {
	NSMutableArray *controllers = [NSMutableArray array];
	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if (![scene isKindOfClass:NSClassFromString(@"SBWindowScene")]) continue;

		id controller =
			((id (*)(id, SEL))objc_msgSend)(
				scene,
				NSSelectorFromString(@"ambientPresentationController")
			);
		if (controller) [controllers addObject:controller];
	}
	return controllers;
}

static BOOL IsPresented(id controller) {
	return ((BOOL (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"isPresented"));
}

static void SetPresented(id controller, BOOL presented) {
	((void (*)(id, SEL, BOOL))objc_msgSend)(controller, NSSelectorFromString(@"_setPresented:"), presented);
}

static BOOL ToggleStandBy(void) {
	NSArray *controllers = AmbientControllers();
	for (id controller in controllers) SetPresented(controller, !IsPresented(controller));
	return controllers.count > 0;
}

// The "Open StandBy" button in Settings plays its own haptic, so only hardware buttons use this.
static void ToggleStandByFromButton(void) {
	// The first click of a lock button shortcut also locks the phone, which can open StandBy
	// by itself. Leave it open instead of closing it again when the shortcut finishes.
	BOOL justOpened = gAutoOpenTime > 0 && NSProcessInfo.processInfo.systemUptime - gAutoOpenTime < 1.5;
	gAutoOpenTime = 0;
	if (!justOpened && !ToggleStandBy()) return;

	static UIImpactFeedbackGenerator *haptic = nil;
	if (!haptic) haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
	[haptic impactOccurred];
}

static void UpdatePrefs(void) {
	if (!gPrefs) {
		gPrefs = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
		[gPrefs registerDefaults:@{
			@"kEnabled": @YES,
			@"kActivation": @"tripleLock",
			@"kSidewaysLock": @NO,
		}];
	}

	[gPrefs synchronize];
	gEnabled = [gPrefs boolForKey:@"kEnabled"];
	gOpenOnSidewaysLock = [gPrefs boolForKey:@"kSidewaysLock"];

	NSString *activation = [gPrefs stringForKey:@"kActivation"];
	gUseVolume = [activation isEqualToString:@"volume"];
	gUseDoubleLock = [activation isEqualToString:@"doubleLock"];
	gUseTripleLock = [activation isEqualToString:@"tripleLock"];
	gUseHoldLock = [activation isEqualToString:@"holdLock"];
	gUseDoubleHome = [activation isEqualToString:@"doubleHome"];
	gUseTripleHome = [activation isEqualToString:@"tripleHome"];
	gUseHoldHome = [activation isEqualToString:@"holdHome"];
}

static void PrefsChangeCallback(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
	UpdatePrefs();
}

static void TriggerStandByCallback(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
	ToggleStandBy();
}

static id SharedInstance(NSString *className) {
	Class cls = NSClassFromString(className);
	SEL shared = NSSelectorFromString(@"sharedInstance");
	return [cls respondsToSelector:shared] ? ((id (*)(id, SEL))objc_msgSend)(cls, shared) : nil;
}

// Returns NO if it can't be read, so a missing method never opens StandBy by surprise.
static BOOL CallBool(id object, NSString *name) {
	SEL sel = NSSelectorFromString(name);
	return [object respondsToSelector:sel] && ((BOOL (*)(id, SEL))objc_msgSend)(object, sel);
}

static BOOL CanOpenAfterLock(void) {
	id uiController = SharedInstance(@"SBUIController");
	if (!gEnabled || !gOpenOnSidewaysLock) return NO;
	if (![uiController respondsToSelector:NSSelectorFromString(@"isOnAC")] || CallBool(uiController, @"isOnAC")) return NO;
	return CallBool(SharedInstance(@"SBLockScreenManager"), @"isUILocked");
}

static void OpenAfterLock(void) {
	if (!CanOpenAfterLock()) return;

	BOOL opened = NO;
	for (id controller in AmbientControllers()) {
		if (IsPresented(controller)) continue;
		SetPresented(controller, YES);
		opened = YES;
	}
	if (!opened) return;
	gAutoOpenTime = NSProcessInfo.processInfo.systemUptime;

	// Locking turned the screen off, so wake it the same way a tap would.
	id lockScreen = SharedInstance(@"SBLockScreenManager");
	SEL wake = NSSelectorFromString(@"_wakeScreenForTapToWake");
	if ([lockScreen respondsToSelector:wake]) ((void (*)(id, SEL))objc_msgSend)(lockScreen, wake);
}

// Reads the accelerometer for about 0.2 seconds after each lock, then turns it off again.
static void LockCallback(CFNotificationCenterRef center, void *observer, CFNotificationName name, const void *object, CFDictionaryRef userInfo) {
	if (!CanOpenAfterLock()) return;

	static CMMotionManager *motion = nil;
	if (!motion) motion = [CMMotionManager new];
	if (!motion.accelerometerAvailable || motion.accelerometerActive) return;

	static NSUInteger checkID = 0;
	NSUInteger thisCheck = ++checkID;
	__block double x = 0, y = 0;
	__block int samples = 0;

	motion.accelerometerUpdateInterval = 0.02;
	[motion startAccelerometerUpdatesToQueue:NSOperationQueue.mainQueue withHandler:^(CMAccelerometerData *data, NSError *error) {
		if (thisCheck != checkID || samples >= 10) return;
		if (data) {
			x += data.acceleration.x;
			y += data.acceleration.y;
		}
		if (!error && ++samples < 10) return;

		samples = 10;
		[motion stopAccelerometerUpdates];
		x = fabs(x / 10);
		y = fabs(y / 10);
		if (error || x < 0.6 || x < y * 1.5) return;

		// Let the lock animation finish first.
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			OpenAfterLock();
		});
	}];

	// Never leave the sensor running if no readings arrive.
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
		if (thisCheck != checkID) return;
		checkID++;
		[motion stopAccelerometerUpdates];
	});
}

static void (*orig_performTriplePressActions)(id, SEL);
static void (*orig_performDoublePressActions)(id, SEL);
static void (*orig_performLongPressActions_lock)(id, SEL);
static BOOL (*orig_shouldWaitForDoublePress)(id, SEL);

static void (*orig_volumeIncreasePressDown)(id, SEL, long long);
static void (*orig_volumeDecreasePressDown)(id, SEL, long long);
static void (*orig_volumeIncreasePressUp)(id, SEL);
static void (*orig_volumeDecreasePressUp)(id, SEL);
static void (*orig_cancelVolumePress)(id, SEL);

static void (*orig_performLongPressActions_home)(id, SEL);
static void (*orig_performDoublePressDownActions_home)(id, SEL);
static void (*orig_performTriplePressUpActions_home)(id, SEL);

static void custom_performTriplePressActions(id self, SEL _cmd) {
	if (gEnabled && gUseTripleLock) {
		ToggleStandByFromButton();
		return;
	}
	if (orig_performTriplePressActions) orig_performTriplePressActions(self, _cmd);
}

static void custom_performDoublePressActions(id self, SEL _cmd) {
	if (gEnabled && gUseDoubleLock) {
		ToggleStandByFromButton();
		return;
	}
	if (orig_performDoublePressActions) orig_performDoublePressActions(self, _cmd);
}

static void custom_performLongPressActions_lock(id self, SEL _cmd) {
	if (gEnabled && gUseHoldLock) {
		ToggleStandByFromButton();
		return;
	}
	if (orig_performLongPressActions_lock) orig_performLongPressActions_lock(self, _cmd);
}

static BOOL custom_shouldWaitForDoublePress(id self, SEL _cmd) {
	if (gEnabled && gUseDoubleLock) {
		return YES;
	}
	return orig_shouldWaitForDoublePress ? orig_shouldWaitForDoublePress(self, _cmd) : NO;
}

static void SendVolumePressDown(id self, VolumeButton button, long long modifiers) {
	if (button == VolumeButtonUp) {
		if (orig_volumeIncreasePressDown) orig_volumeIncreasePressDown(self, @selector(volumeIncreasePressDownWithModifiers:), modifiers);
	} else {
		if (orig_volumeDecreasePressDown) orig_volumeDecreasePressDown(self, @selector(volumeDecreasePressDownWithModifiers:), modifiers);
	}
}

static void SendVolumePressUp(id self, VolumeButton button) {
	if (button == VolumeButtonUp) {
		if (orig_volumeIncreasePressUp) orig_volumeIncreasePressUp(self, @selector(volumeIncreasePressUp));
	} else {
		if (orig_volumeDecreasePressUp) orig_volumeDecreasePressUp(self, @selector(volumeDecreasePressUp));
	}
}

static void DropHeldPress(void) {
	gHeldButton = VolumeButtonNone;
	gHeldActions = nil;
	gHeldPressID++;
}

// It wasn't a combo, so let the held press change the volume as usual.
static void SendHeldPress(void) {
	if (gHeldButton == VolumeButtonNone) return;

	id actions = gHeldActions;
	VolumeButton button = gHeldButton;
	DropHeldPress();
	SendVolumePressDown(actions, button, gHeldModifiers);
	gSentButton = button;
}

static void FinishVolumeCombo(void) {
	DropHeldPress();
	gSentButton = VolumeButtonNone;
	gIgnoreRelease[VolumeButtonUp] = YES;
	gIgnoreRelease[VolumeButtonDown] = YES;
	ToggleStandByFromButton();
}

static void HandleVolumePressDown(id self, VolumeButton button, long long modifiers) {
	gIgnoreRelease[button] = NO;

	if (!gEnabled || !gUseVolume) {
		SendHeldPress();
		gSentButton = VolumeButtonNone;
		SendVolumePressDown(self, button, modifiers);
		return;
	}

	if (gHeldButton != VolumeButtonNone && gHeldButton != button) {
		// Neither press reached the volume, so their releases shouldn't either.
		FinishVolumeCombo();
		return;
	}

	NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
	if (gSentButton != VolumeButtonNone && gSentButton != button && now - gHeldPressTime < kVolumeComboWindow) {
		// The first press already moved the volume one step. Release it, then step back the other way.
		SendVolumePressUp(self, gSentButton);
		SendVolumePressDown(self, button, modifiers);
		SendVolumePressUp(self, button);
		FinishVolumeCombo();
		return;
	}

	SendHeldPress();
	gSentButton = VolumeButtonNone;
	gHeldPressTime = now;
	gHeldButton = button;
	gHeldModifiers = modifiers;
	gHeldActions = self;

	NSUInteger pressID = ++gHeldPressID;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kVolumeHoldTime * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (pressID == gHeldPressID) SendHeldPress();
	});
}

// Returns NO if the release belongs to a combo.
static BOOL ShouldSendVolumePressUp(VolumeButton button) {
	if (gIgnoreRelease[button]) {
		gIgnoreRelease[button] = NO;
		return NO;
	}

	// A quick tap ends before the wait does, so send its press first.
	if (gHeldButton == button) SendHeldPress();
	if (gSentButton == button) gSentButton = VolumeButtonNone;
	return YES;
}

static void custom_volumeIncreasePressDown(id self, SEL _cmd, long long modifiers) {
	HandleVolumePressDown(self, VolumeButtonUp, modifiers);
}

static void custom_volumeDecreasePressDown(id self, SEL _cmd, long long modifiers) {
	HandleVolumePressDown(self, VolumeButtonDown, modifiers);
}

static void custom_volumeIncreasePressUp(id self, SEL _cmd) {
	if (!ShouldSendVolumePressUp(VolumeButtonUp)) return;
	if (orig_volumeIncreasePressUp) orig_volumeIncreasePressUp(self, _cmd);
}

static void custom_volumeDecreasePressUp(id self, SEL _cmd) {
	if (!ShouldSendVolumePressUp(VolumeButtonDown)) return;
	if (orig_volumeDecreasePressUp) orig_volumeDecreasePressUp(self, _cmd);
}

// iOS cancels the press for things like screenshots, so a held one must not go through later.
static void custom_cancelVolumePress(id self, SEL _cmd) {
	DropHeldPress();
	gSentButton = VolumeButtonNone;
	if (orig_cancelVolumePress) orig_cancelVolumePress(self, _cmd);
}

static void custom_performLongPressActions_home(id self, SEL _cmd) {
	if (gEnabled && gUseHoldHome) {
		ToggleStandByFromButton();
		return;
	}
	if (orig_performLongPressActions_home) orig_performLongPressActions_home(self, _cmd);
}

static void custom_performDoublePressDownActions_home(id self, SEL _cmd) {
	if (gEnabled && gUseDoubleHome) {
		ToggleStandByFromButton();
		return;
	}
	if (orig_performDoublePressDownActions_home) orig_performDoublePressDownActions_home(self, _cmd);
}

static void custom_performTriplePressUpActions_home(id self, SEL _cmd) {
	if (gEnabled && gUseTripleHome) {
		ToggleStandByFromButton();
		return;
	}
	if (orig_performTriplePressUpActions_home) orig_performTriplePressUpActions_home(self, _cmd);
}

__attribute__((constructor)) static void init(void) {
	@autoreleasepool {
		UpdatePrefs();
		CFNotificationCenterAddObserver(
			CFNotificationCenterGetDarwinNotifyCenter(),
			NULL,
			PrefsChangeCallback,
			kPrefsNotify,
			NULL,
			CFNotificationSuspensionBehaviorDeliverImmediately
		);
		CFNotificationCenterAddObserver(
			CFNotificationCenterGetDarwinNotifyCenter(),
			NULL,
			TriggerStandByCallback,
			CFSTR("com.shalamand3r.standbynow/TriggerStandBy"),
			NULL,
			CFNotificationSuspensionBehaviorDeliverImmediately
		);

		CFNotificationCenterAddObserver(
			CFNotificationCenterGetDarwinNotifyCenter(),
			NULL,
			LockCallback,
			CFSTR("com.apple.springboard.lockcomplete"),
			NULL,
			CFNotificationSuspensionBehaviorDeliverImmediately
		);

		Class lockCls = NSClassFromString(@"SBLockHardwareButtonActions");
		if (lockCls) {
			MSHookMessageEx(lockCls, @selector(performTriplePressActions), (IMP)&custom_performTriplePressActions, (IMP *)&orig_performTriplePressActions);
			MSHookMessageEx(lockCls, @selector(performDoublePressActions), (IMP)&custom_performDoublePressActions, (IMP *)&orig_performDoublePressActions);
			MSHookMessageEx(lockCls, @selector(performLongPressActions), (IMP)&custom_performLongPressActions_lock, (IMP *)&orig_performLongPressActions_lock);
			MSHookMessageEx(lockCls, @selector(_shouldWaitForDoublePress), (IMP)&custom_shouldWaitForDoublePress, (IMP *)&orig_shouldWaitForDoublePress);
		}

		Class volCls = NSClassFromString(@"SBVolumeHardwareButtonActions");
		if (volCls) {
			MSHookMessageEx(volCls, @selector(volumeIncreasePressDownWithModifiers:), (IMP)&custom_volumeIncreasePressDown, (IMP *)&orig_volumeIncreasePressDown);
			MSHookMessageEx(volCls, @selector(volumeDecreasePressDownWithModifiers:), (IMP)&custom_volumeDecreasePressDown, (IMP *)&orig_volumeDecreasePressDown);
			MSHookMessageEx(volCls, @selector(volumeIncreasePressUp), (IMP)&custom_volumeIncreasePressUp, (IMP *)&orig_volumeIncreasePressUp);
			MSHookMessageEx(volCls, @selector(volumeDecreasePressUp), (IMP)&custom_volumeDecreasePressUp, (IMP *)&orig_volumeDecreasePressUp);
			MSHookMessageEx(volCls, @selector(cancelVolumePress), (IMP)&custom_cancelVolumePress, (IMP *)&orig_cancelVolumePress);
		}

		Class homeCls = NSClassFromString(@"SBHomeHardwareButtonActions");
		if (homeCls) {
			MSHookMessageEx(homeCls, @selector(performLongPressActions), (IMP)&custom_performLongPressActions_home, (IMP *)&orig_performLongPressActions_home);
			MSHookMessageEx(homeCls, @selector(performDoublePressDownActions), (IMP)&custom_performDoublePressDownActions_home, (IMP *)&orig_performDoublePressDownActions_home);
			MSHookMessageEx(homeCls, @selector(performTriplePressUpActions), (IMP)&custom_performTriplePressUpActions_home, (IMP *)&orig_performTriplePressUpActions_home);
		}
	}
}
