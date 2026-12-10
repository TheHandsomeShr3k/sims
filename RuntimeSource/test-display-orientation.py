#!/usr/bin/env python3
"""Exercise the exact CoreGraphics display block in an isolated iOS simulator app."""
import json
from pathlib import Path
import plistlib
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / ".build/ios-1.130/display-orientation-harness"
APP = OUT / "DisplayOrientation.app"
DEVICE = "54D31122-F80B-41D3-8A99-C8F0E5954531"
BUNDLE = "io.porttoios.DisplayOrientationTest"
source = (ROOT / "RuntimeSource/SimsCompat.m").read_text()
block = source.split("typedef uint32_t CGDirectDisplayID;", 1)[1].split("typedef uint32_t CGDisplayFadeReservationToken;", 1)[0]
assert "sc_display_oriented_pixels" in block
assert "display-diag" not in block


def run(*args, capture=False):
    result = subprocess.run(args, check=True, text=True, capture_output=capture)
    return result.stdout.strip() if capture else ""


PROGRAM = r'''
#import <UIKit/UIKit.h>
#include <math.h>
#define SC_DISPLAY_MODE_METRICS_PROVIDER test_display_metrics
typedef uint32_t CGDirectDisplayID;
''' + block + r'''
static SCDisplayModeMetrics test_values;
static bool test_display_metrics(SCDisplayModeMetrics *m) { *m = test_values; return true; }
static BOOL same(CGSize a, CGSize b) { return CGSizeEqualToSize(a,b); }
static NSDictionary *test(void) {
    BOOL portrait = same(sc_display_oriented_pixels(CGSizeMake(430,932),CGSizeMake(1290,2796)),CGSizeMake(1290,2796));
    BOOL landscape = same(sc_display_oriented_pixels(CGSizeMake(932,430),CGSizeMake(1290,2796)),CGSizeMake(2796,1290));
    BOOL alreadyRotated = same(sc_display_oriented_pixels(CGSizeMake(932,430),CGSizeMake(2796,1290)),CGSizeMake(2796,1290));
    BOOL square = same(sc_display_oriented_pixels(CGSizeMake(500,500),CGSizeMake(1000,1000)),CGSizeMake(1000,1000));
    test_values = (SCDisplayModeMetrics){932,430,2796,1290,60};
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(1);
    BOOL getters = mode && CGDisplayModeGetWidth(mode)==932 && CGDisplayModeGetHeight(mode)==430 &&
        CGDisplayModeGetPixelWidth(mode)==2796 && CGDisplayModeGetPixelHeight(mode)==1290;
    BOOL roundTrip = mode && CGDisplaySetDisplayMode(1,mode,NULL)==0;
    test_values.pixelWidth = 1290; test_values.pixelHeight = 2796;
    BOOL changedModeRejected = mode && CGDisplaySetDisplayMode(1,mode,NULL)==1006;
    if(mode) CGDisplayModeRelease(mode);
    test_values.width = 0;
    BOOL zeroRejected = CGDisplayCopyDisplayMode(1)==NULL;
    test_values.width = NAN;
    BOOL nanRejected = CGDisplayCopyDisplayMode(1)==NULL;
    BOOL invalidDisplay = CGDisplayCopyDisplayMode(2)==NULL;
    UIScreen *screen=UIScreen.mainScreen;
    CGSize oriented=sc_display_oriented_pixels(screen.bounds.size,screen.nativeBounds.size);
    BOOL livePixels = CGDisplayPixelsWide(1)==(size_t)oriented.width &&
        CGDisplayPixelsHigh(1)==(size_t)oriented.height &&
        (screen.bounds.size.width>screen.bounds.size.height)==(oriented.width>oriented.height);
    return @{ @"portrait":@(portrait), @"landscape":@(landscape),
              @"already_rotated":@(alreadyRotated), @"square":@(square),
              @"mode_getters":@(getters), @"set_mode_round_trip":@(roundTrip),
              @"changed_mode_rejected":@(changedModeRejected),
              @"zero_rejected":@(zeroRejected), @"nan_rejected":@(nanRejected),
              @"invalid_display_rejected":@(invalidDisplay), @"live_pixels":@(livePixels) };
}
@interface TestScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic,strong) UIWindow *window;
@end
@implementation TestScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    self.window=[[UIWindow alloc]initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController=[UIViewController new];
    [self.window makeKeyAndVisible];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(0.5*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
        NSData *bytes=[NSJSONSerialization dataWithJSONObject:test() options:0 error:nil];
        [bytes writeToFile:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/display-results.json"] atomically:YES];
    });
}
@end
@interface TestApp : UIResponder <UIApplicationDelegate>
@end
@implementation TestApp
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)application; (void)session; (void)options;
    UISceneConfiguration *configuration=[[UISceneConfiguration alloc]initWithName:@"Default" sessionRole:UIWindowSceneSessionRoleApplication];
    configuration.delegateClass=TestScene.class;return configuration;
}
@end
int main(int argc,char **argv){@autoreleasepool{return UIApplicationMain(argc,argv,nil,NSStringFromClass(TestApp.class));}}
'''


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    APP.mkdir(exist_ok=True)
    (OUT / "main.m").write_text(PROGRAM)
    info = {"CFBundleIdentifier": BUNDLE, "CFBundleExecutable": "DisplayOrientation",
            "CFBundleName": "DisplayOrientation", "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0", "UILaunchScreen": {},
            "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False,
                "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [{
                    "UISceneConfigurationName": "Default", "UISceneDelegateClassName": "TestScene"}]}},
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"]}
    (APP / "Info.plist").write_bytes(plistlib.dumps(info))
    sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path", capture=True)
    run("xcrun", "--sdk", "iphonesimulator", "clang", "-fobjc-arc", "-Werror", "-target",
        "arm64-apple-ios14.0-simulator", "-isysroot", sdk, "-framework", "UIKit",
        "-framework", "Foundation", "-framework", "CoreGraphics", str(OUT / "main.m"),
        "-o", str(APP / "DisplayOrientation"))
    was_booted = "Booted" in run("xcrun", "simctl", "list", "devices", DEVICE, capture=True)
    if not was_booted:
        run("xcrun", "simctl", "boot", DEVICE)
    try:
        run("xcrun", "simctl", "bootstatus", DEVICE, "-b")
        run("xcrun", "simctl", "install", DEVICE, str(APP))
        run("xcrun", "simctl", "launch", DEVICE, BUNDLE)
        container = Path(run("xcrun", "simctl", "get_app_container", DEVICE, BUNDLE, "data", capture=True))
        result_file = container / "Documents/display-results.json"
        for _ in range(40):
            if result_file.exists():
                break
            time.sleep(0.25)
        results = json.loads(result_file.read_text())
        assert all(results.values()), results
        (OUT / "results.json").write_text(json.dumps(results, indent=2) + "\n")
        print(json.dumps(results, sort_keys=True))
    finally:
        subprocess.run(["xcrun", "simctl", "uninstall", DEVICE, BUNDLE], check=False)
        if not was_booted:
            subprocess.run(["xcrun", "simctl", "shutdown", DEVICE], check=False)


if __name__ == "__main__":
    main()
