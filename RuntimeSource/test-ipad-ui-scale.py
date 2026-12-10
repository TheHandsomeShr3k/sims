#!/usr/bin/env python3
"""Exercise the runtime's UI-scale startup code with real iPad Simulator metrics.

This runs a small UIKit probe, not the native game. Each simulator is temporary;
existing devices and the Simulator GUI are left alone. Requires an installed
compatible simulator runtime, supplied explicitly with --runtime.
"""
import argparse
import json
import pathlib
import plistlib
import subprocess
import tempfile
import time
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUNDLE_ID = "dev.sims.ipad-ui-scale-probe"
CASES = (
    ("iPad Pro 11", "iPad-Pro-11-inch-M5-12GB", 1210, 834, 93),
    ("iPad Air 11", "iPad-Air-11-inch-M4", 1180, 820, 94),
    ("iPad Pro 13", "iPad-Pro-13-inch-M5-12GB", 1376, 1032, 75),
    ("iPad Air 13", "iPad-Air-13-inch-M4", 1366, 1024, 75),
)
HARNESS = r'''
#import <UIKit/UIKit.h>
#include "PortUIScale.h"
static CGSize initialPoints;
static SCUIScaleResult migrationResult;
static void recordResult(UIWindow *window) {
    CGSize windowSize = window.bounds.size;
    // The production helper is deliberately independent of the launch
    // orientation. Check the game's landscape canvas against these measured
    // dimensions; this probe does not draw the native game's dialogs.
    CGSize size = CGSizeMake(MAX(windowSize.width, windowSize.height), MIN(windowSize.width, windowSize.height));
    NSString *game = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Electronic Arts/The Sims 4"];
    NSString *options = [NSString stringWithContentsOfFile:[game stringByAppendingPathComponent:@"Options.ini"]
                                                encoding:NSUTF8StringEncoding error:nil];
    unsigned scale = 0;
    for (NSString *line in [options componentsSeparatedByString:@"\n"])
        if ([line hasPrefix:@"uiscale = "]) scale = [[line substringFromIndex:10] intValue];
    double canvasWidth = scale ? 102400.0 / scale : 0;
    double canvasHeight = scale ? 76800.0 / scale : 0;
    SCUIScaleResult again = sc_port_ui_scale_prepare(NSHomeDirectory().fileSystemRepresentation,
                                                     (unsigned)size.width, (unsigned)size.height);
    CGSize native = UIScreen.mainScreen.nativeBounds.size;
    NSDictionary *report = @{
        @"initial_points": @[@(initialPoints.width), @(initialPoints.height)],
        @"window_points": @[@(windowSize.width), @(windowSize.height)],
        @"landscape_points": @[@(size.width), @(size.height)],
        @"native_pixels": @[@(native.width), @(native.height)],
        @"retina_scale": @(UIScreen.mainScreen.scale),
        @"ui_scale": @(scale), @"migration_result": @(migrationResult),
        @"second_migration_result": @(again),
        @"reference_canvas_points": @[@(canvasWidth), @(canvasHeight)],
        @"reference_canvas_fits": @(scale && canvasWidth <= size.width && canvasHeight <= size.height),
        @"game_launched": @NO
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/result.json"] atomically:YES];
}
@interface ProbeView : UIViewController
@end
@implementation ProbeView
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

@interface ProbeScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation ProbeScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [ProbeView new];
    [self.window makeKeyAndVisible];
    NSString *game = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/Electronic Arts/The Sims 4"];
    [NSFileManager.defaultManager createDirectoryAtPath:game withIntermediateDirectories:YES attributes:nil error:nil];
    CGSize native = UIScreen.mainScreen.nativeBounds.size;
    NSString *seed = [NSString stringWithFormat:@"[options]\nuseosdpi = 1\nuiscale = 100\nresolutionwidth = %u\nresolutionheight = %u\nusehidpi = 1\n",
                     (unsigned)native.width, (unsigned)native.height];
    [seed writeToFile:[game stringByAppendingPathComponent:@"Options.ini"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    __RUNTIME_STARTUP__
    initialPoints = uiPoints;
    migrationResult = uiScale;
    recordResult(self.window);
}
@end
@interface ProbeApp : UIResponder <UIApplicationDelegate>
@end
@implementation ProbeApp
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)application; (void)options;
    UISceneConfiguration *configuration = [[UISceneConfiguration alloc] initWithName:@"Probe" sessionRole:session.role];
    configuration.delegateClass = ProbeScene.class;
    return configuration;
}
@end
int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeApp.class)); }
}
'''


def run(*args, check=True, timeout=60):
    return subprocess.run(args, check=check, capture_output=True, text=True, timeout=timeout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runtime", required=True, help="Installed simctl runtime identifier")
    parser.add_argument("--output", type=pathlib.Path, required=True)
    args = parser.parse_args()
    source = (ROOT / "RuntimeSource/SimsCompat.m").read_text()
    start = source.index("    CGSize uiPoints =")
    end = source.index('    SHIMLOG("ui-scale migration', start)
    startup = source[start:end]
    results = []
    with tempfile.TemporaryDirectory(prefix="sims-ipad-layout-") as temp:
        temp = pathlib.Path(temp)
        app = temp / "LayoutProbe.app"
        app.mkdir()
        with zipfile.ZipFile(ROOT / "ProfileAssets/Sims4/runtime.zip") as archive:
            runtime_info = plistlib.loads(archive.read("Payload/TheSims4.app/Info.plist"))
        info = {key: value for key, value in runtime_info.items()
                if key.startswith("UISupportedInterfaceOrientations") or key in (
                    "UIDeviceFamily", "UIRequiresFullScreen", "UILaunchScreen", "UIStatusBarHidden",
                    "UIViewControllerBasedStatusBarAppearance")}
        info.update(CFBundleIdentifier=BUNDLE_ID, CFBundleExecutable="LayoutProbe",
                    CFBundlePackageType="APPL", CFBundleVersion="1", MinimumOSVersion="14.0",
                    UIApplicationSceneManifest={
                        "UIApplicationSupportsMultipleScenes": False,
                        "UISceneConfigurations": {"UIWindowSceneSessionRoleApplication": [{
                            "UISceneConfigurationName": "Probe", "UISceneDelegateClassName": "ProbeScene"
                        }]}
                    })
        (app / "Info.plist").write_bytes(plistlib.dumps(info))
        probe = temp / "main.m"
        probe.write_text(HARNESS.replace("__RUNTIME_STARTUP__", startup))
        sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path").stdout.strip()
        run("xcrun", "clang", "-target", "arm64-apple-ios14.0-simulator", "-isysroot", sdk,
            "-fobjc-arc", "-Werror", "-framework", "UIKit", "-framework", "Foundation",
            "-I", str(ROOT / "RuntimeSource"), str(probe), "-o", str(app / "LayoutProbe"))
        run("codesign", "--force", "--sign", "-", str(app))
        for name, kind, width, height, expected in CASES:
            device = run("xcrun", "simctl", "create", "sims layout test " + name,
                         "com.apple.CoreSimulator.SimDeviceType." + kind, args.runtime).stdout.strip()
            try:
                print("Testing " + name, flush=True)
                run("xcrun", "simctl", "boot", device)
                run("xcrun", "simctl", "bootstatus", device, "-b")
                run("xcrun", "simctl", "install", device, str(app))
                run("xcrun", "simctl", "launch", device, BUNDLE_ID)
                container = pathlib.Path(run("xcrun", "simctl", "get_app_container", device, BUNDLE_ID, "data").stdout.strip())
                report_path = container / "Documents/result.json"
                deadline = time.monotonic() + 30
                while not report_path.exists() and time.monotonic() < deadline:
                    time.sleep(0.1)
                if not report_path.exists():
                    log = run("xcrun", "simctl", "spawn", device, "log", "show", "--last", "1m",
                              "--style", "compact", "--predicate", "process == 'LayoutProbe'", check=False)
                    raise RuntimeError("UIKit probe did not finish: " + log.stdout[-5000:])
                report = json.loads(report_path.read_text())
                report["case"] = name
                assert sorted(report["initial_points"]) == [height, width], report
                assert report["landscape_points"] == [width, height], report
                assert report["ui_scale"] == expected, report
                assert report["migration_result"] == 1, report
                assert report["second_migration_result"] == 0, report
                assert report["reference_canvas_fits"], report
                results.append(report)
                print(f"PASS {name}: {width}x{height} points, UI scale {expected}", flush=True)
            finally:
                run("xcrun", "simctl", "shutdown", device, check=False)
                run("xcrun", "simctl", "delete", device)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps({"runtime": args.runtime, "passed": True, "cases": results,
                                       "native_game_tested": False}, indent=2) + "\n")


if __name__ == "__main__":
    main()
