#!/usr/bin/env python3
"""Compile and run the isolated iOS guide harness; never installs the game."""
import json
import pathlib
import plistlib
import shutil
import subprocess
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
OUT = ROOT / ".build/ios-1.130/guide-harness"
APP = OUT / "GuideHarness.app"
DEVICE = "54D31122-F80B-41D3-8A99-C8F0E5954531"
BUNDLE = "io.porttoios.GuideHarness"

HOST_SOURCE = (ROOT / "RuntimeSource/SimsCompat.m").read_text()
HOST_METHOD = HOST_SOURCE.split("- (void)showInitialContentGuide {", 1)[1].split("\n}\n", 1)[0]
assert "sc_all_windows()" in HOST_METHOD and "native.uiwindow" in HOST_METHOD
assert "window.isKeyWindow" in HOST_METHOD and "nativeWindows.count == 0" in HOST_METHOD


def run(*args, capture=False):
    result = subprocess.run(args, check=True, text=True, capture_output=capture)
    return result.stdout.strip() if capture else ""


SOURCE = r'''
#import <UIKit/UIKit.h>
#import "PortContentGuide.h"
@interface GuideScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UIWindow *hostWindow;
@end
@implementation GuideScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    UIViewController *host = [UIViewController new];
    self.hostWindow = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.hostWindow.rootViewController = host;
    [self.hostWindow makeKeyAndVisible];
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = SCPortGuideBackground();
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];
    NSString *key = SCPortGuideSeenKey();
    [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    UIViewController *detached = [UIViewController new];
    PortContentGuidePresentIfNeeded(detached, YES);
    BOOL failedPresentNoMark = ![NSUserDefaults.standardUserDefaults boolForKey:key];
    BOOL embedded = ![NSProcessInfo.processInfo.arguments containsObject:@"--runtime-only"];
    PortContentGuidePresentIfNeeded(host, embedded);
    BOOL backgroundHostRejected = ![NSUserDefaults.standardUserDefaults boolForKey:key] &&
                                  host.presentedViewController == nil;
    PortContentGuidePresentIfNeeded(root, embedded);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        BOOL first = root.presentedViewController != nil &&
                     [NSUserDefaults.standardUserDefaults boolForKey:key];
        NSString *next = SCPortGuideSeenKeyForVersions(@"future-build", @"future-version");
        BOOL versionChange = ![key isEqualToString:next] &&
                             ![NSUserDefaults.standardUserDefaults boolForKey:next];
        [root dismissViewControllerAnimated:NO completion:^{
            PortContentGuidePresentIfNeeded(root, embedded);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                BOOL seen = root.presentedViewController == nil;
                PortContentGuidePresent(root, embedded);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    BOOL manual = root.presentedViewController != nil;
                    NSDictionary *result = @{ @"failed_present_no_mark": @(failedPresentNoMark),
                                             @"background_host_rejected": @(backgroundHostRejected),
                                             @"first_present_marks_seen": @(first),
                                             @"same_version_skipped": @(seen),
                                             @"version_change_unseen": @(versionChange),
                                             @"manual_still_available": @(manual) };
                    NSData *bytes = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
                    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/guide-results.json"];
                    [bytes writeToFile:path atomically:YES];
                });
            });
        }];
    });
}
@end
@interface GuideApp : UIResponder <UIApplicationDelegate>
@end
@implementation GuideApp
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)application; (void)session; (void)options;
    UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:UIWindowSceneSessionRoleApplication];
    configuration.delegateClass = GuideScene.class;
    return configuration;
}
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(GuideApp.class)); }
}
'''


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    APP.mkdir(exist_ok=True)
    source = OUT / "main.m"
    source.write_text(SOURCE)
    shutil.copytree(ROOT / "ResourceAssets/Brand", APP / "Brand", dirs_exist_ok=True)
    info = {
        "CFBundleIdentifier": BUNDLE, "CFBundleExecutable": "GuideHarness",
        "CFBundleName": "GuideHarness", "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0",
        "UIAppFonts": ["Brand/BobaBaloo2.ttf"],
        "UILaunchScreen": {},
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": False,
            "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [{
                "UISceneConfigurationName": "Default", "UISceneDelegateClassName": "GuideScene"}]}},
        "UISupportedInterfaceOrientations": ["UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"],
    }
    (APP / "Info.plist").write_bytes(plistlib.dumps(info))
    sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path", capture=True)
    run("xcrun", "--sdk", "iphonesimulator", "clang", "-fobjc-arc", "-Werror", "-target",
        "arm64-apple-ios14.0-simulator", "-isysroot", sdk, "-I", str(ROOT / "RuntimeSource"),
        "-framework", "UIKit", "-framework", "Foundation", "-framework", "CoreGraphics",
        str(source), "-o", str(APP / "GuideHarness"))
    was_booted = "Booted" in run("xcrun", "simctl", "list", "devices", DEVICE, capture=True)
    if not was_booted:
        run("xcrun", "simctl", "boot", DEVICE)
    try:
        run("xcrun", "simctl", "bootstatus", DEVICE, "-b")
        run("xcrun", "simctl", "ui", DEVICE, "appearance", "light")
        run("xcrun", "simctl", "install", DEVICE, str(APP))
        run("xcrun", "simctl", "launch", DEVICE, BUNDLE)
        time.sleep(1.0)
        run("xcrun", "simctl", "io", DEVICE, "screenshot", str(OUT / "screenshot.png"))
        time.sleep(3.0)
        container = pathlib.Path(run("xcrun", "simctl", "get_app_container", DEVICE, BUNDLE, "data", capture=True))
        results = json.loads((container / "Documents/guide-results.json").read_text())
        assert all(results.values()), results
        (OUT / "results.json").write_text(json.dumps(results, indent=2) + "\n")
        run("xcrun", "simctl", "terminate", DEVICE, BUNDLE)
        run("xcrun", "simctl", "ui", DEVICE, "appearance", "dark")
        run("xcrun", "simctl", "launch", DEVICE, BUNDLE, "--runtime-only")
        time.sleep(1.0)
        run("xcrun", "simctl", "io", DEVICE, "screenshot", str(OUT / "runtime-dark.png"))
        print(json.dumps({"results": results, "screenshot": str(OUT / "screenshot.png")}, indent=2))
    finally:
        subprocess.run(["xcrun", "simctl", "uninstall", DEVICE, BUNDLE], check=False)
        if not was_booted:
            subprocess.run(["xcrun", "simctl", "shutdown", DEVICE], check=False)


if __name__ == "__main__":
    main()
