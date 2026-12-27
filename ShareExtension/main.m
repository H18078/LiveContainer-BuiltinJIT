//
//  main.m
//  LiveContainer
//
//  Created by s s on 2026/2/17.
//
#import "LCShareExtensionLauncher.h"
#import "../LiveContainer/utils.h"
#import "../LiveContainer/UIKitPrivate.h"

static Class LSApplicationWorkspaceClass;
static Class _LSOpenConfigurationClass;

@implementation LCShareExtensionLauncher

+ (BOOL)openURLFromShareExtension:(NSURL *)url {
    __block BOOL result = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [self openURLFromShareExtension:url completionHandler:^(BOOL success) {
        result = success;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema, DISPATCH_TIME_FOREVER);
    return result;
}

+ (void)openURLFromShareExtension:(NSURL *)url completionHandler:(void (^ _Nonnull)(BOOL))completionHandler {
    [self openURLFromShareExtensionWithOptions:@{ @"url": url } completionHandler:completionHandler];
}

+ (BOOL)openURLFromShareExtensionWithOptions:(NSDictionary *)options {
    __block BOOL result = NO;
    dispatch_semaphore_t sema = dispatch_semaphore_create(0);
    [self openURLFromShareExtensionWithOptions:options completionHandler:^(BOOL success) {
        result = success;
        dispatch_semaphore_signal(sema);
    }];
    dispatch_semaphore_wait(sema, DISPATCH_TIME_FOREVER);
    return result;
}

+ (void)openURLFromShareExtensionWithOptions:(NSDictionary *)options completionHandler:(void (^ _Nonnull)(BOOL))completionHandler {
    // unfortunately SpringBoard blocks openURL for iOS 10+ new extension types, so we need to chain through this old extension type to open the URL
    NSURL *url = options[@"url"];
    if (![url isKindOfClass:NSURL.class]) {
        completionHandler(NO);
        return;
    }

    __block BOOL completed = NO;
    void (^finish)(BOOL) = ^(BOOL success) {
        if (completed) {
            return;
        }
        completed = YES;
        completionHandler(success);
    };

    LSApplicationWorkspace* workspace = [LSApplicationWorkspaceClass defaultWorkspace];

    NSString* bundleIdToLaunch = nil;
    NSString* scheme = url.scheme;
    if([scheme isEqualToString:@"livecontainer"] || [scheme isEqualToString:@"sidestore"]) {
        bundleIdToLaunch = NSBundle.mainBundle.bundleIdentifier.stringByDeletingPathExtension;
    } else {
        bundleIdToLaunch = [NSUserDefaults.lcSharedDefaults stringForKey:[NSString stringWithFormat:@"LCBundleID.%@", scheme]];
    }

    if (!scheme || !bundleIdToLaunch.length) {
        finish([workspace openURL:url]);
        return;
    }

    NSNumber *classicMode = options[@"classicMode"];
    if ([classicMode isKindOfClass:NSNumber.class] && classicMode.unsignedIntegerValue != 0) {
        _LSOpenConfiguration *classicConfig = [[_LSOpenConfigurationClass alloc] init];
        classicConfig.frontBoardOptions = @{
            FBSOpenApplicationOptionKeyActivateAsClassic: classicMode
        };
        [workspace openApplicationWithBundleIdentifier:bundleIdToLaunch configuration:classicConfig completionHandler:nil];
    }

    _LSOpenConfiguration *config = [[_LSOpenConfigurationClass alloc] init];
    config.frontBoardOptions = @{
        FBSOpenApplicationOptionKeyPayloadURL: url
    };

    [workspace openApplicationWithBundleIdentifier:bundleIdToLaunch usingConfiguration:config completionHandler:^(BOOL success, NSError * err) {
        BOOL opened = success;
        if (!opened) {
            opened = [workspace openURL:url];
        }
        finish(opened);
    }];
}

+ (BOOL)canOpenURLFromShareExtension:(NSURL *)url {
    id error = nil;
    return [[PrivClass(LSApplicationWorkspace) defaultWorkspace] isApplicationAvailableToOpenURL:url error:&error];
}

+ (void)load {
    _LSOpenConfigurationClass = PrivClass(_LSOpenConfiguration);
    LSApplicationWorkspaceClass = PrivClass(LSApplicationWorkspace);
}

@end

NSBundle* lcMainBundle = nil;
__attribute__((constructor))
static void init(void) {
    lcMainBundle = [NSBundle bundleWithURL:NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent];
    NSLog(@"%@", lcMainBundle);
}

@interface NSUserDefaults(ShareExtension)
+ (NSBundle*)lcMainBundle;
@end

@implementation NSUserDefaults(ShareExtension)

+ (NSBundle*)lcMainBundle {
    return lcMainBundle;
}

@end
