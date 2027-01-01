#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <substrate.h>

// standby only triggers when charging + sideways while locked, so fake
// charging just for standby's trigger check and let ios handle the rest

typedef NS_ENUM(long long, AmbientState) {
	AmbientStateNotSideways = 0,
	AmbientStateMounted = 1,
	AmbientStateMaybeSideways = 2,
	AmbientStateSideways = 3,
};

// ignore slight movement right after opening
static const NSTimeInterval kSettleTime = 3;

static __weak id gTriggerManager = nil;
static BOOL gOpenedEarly = NO;
static NSTimeInterval gSettleUntil = 0;

static BOOL (*orig_isDeviceBatteryCharging)(id, SEL);
static void (*orig_updateAmbientState)(id, SEL, long long, BOOL, id);

static BOOL custom_isDeviceBatteryCharging(id self, SEL _cmd) {
	gTriggerManager = self;
	// save battery in low power mode, unless it's really charging
	return !NSProcessInfo.processInfo.lowPowerModeEnabled || orig_isDeviceBatteryCharging(self, _cmd);
}

static BOOL IsReallyCharging(void) {
	id manager = gTriggerManager;
	return manager && orig_isDeviceBatteryCharging(manager, NSSelectorFromString(@"_isDeviceBatteryCharging"));
}

// promote sideways -> mounted once per tilt so it opens without a dock,
// without fighting ios if it closes standby later
static void custom_updateAmbientState(id self, SEL _cmd, long long state, BOOL chargerJustConnected, id reason) {
	NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

	if (state == AmbientStateNotSideways || IsReallyCharging()) {
		gOpenedEarly = NO;
		gSettleUntil = 0;
	} else if (state == AmbientStateSideways && !gOpenedEarly) {
		gOpenedEarly = YES;
		gSettleUntil = now + kSettleTime;
		state = AmbientStateMounted;
	} else if (now < gSettleUntil) {
		state = AmbientStateMounted;
	}

	orig_updateAmbientState(self, _cmd, state, chargerJustConnected, reason);
}

__attribute__((constructor)) static void init(void) {
	@autoreleasepool {
		Class triggerCls = NSClassFromString(@"AMAmbientPresentationTriggerManager");
		SEL isCharging = NSSelectorFromString(@"_isDeviceBatteryCharging");
		Class ambientCls = NSClassFromString(@"SBAmbientPresentationController");
		SEL updateState = NSSelectorFromString(@"_updateAmbientPresentationState:analogousTriggerEvents:withReason:");
		if (![triggerCls instancesRespondToSelector:isCharging] || ![ambientCls instancesRespondToSelector:updateState]) return;

		MSHookMessageEx(triggerCls, isCharging, (IMP)&custom_isDeviceBatteryCharging, (IMP *)&orig_isDeviceBatteryCharging);
		MSHookMessageEx(ambientCls, updateState, (IMP)&custom_updateAmbientState, (IMP *)&orig_updateAmbientState);
	}
}
