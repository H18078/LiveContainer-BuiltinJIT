#import <Foundation/Foundation.h>

@interface LCShareExtensionLauncher : NSObject
+ (BOOL)openURLFromShareExtension:(NSURL *)url;
+ (void)openURLFromShareExtension:(NSURL *)url completionHandler:(void (^ _Nonnull)(BOOL success))completionHandler;
+ (BOOL)openURLFromShareExtensionWithOptions:(NSDictionary *)options;
+ (void)openURLFromShareExtensionWithOptions:(NSDictionary *)options completionHandler:(void (^ _Nonnull)(BOOL success))completionHandler;
+ (BOOL)canOpenURLFromShareExtension:(NSURL *)url;
@end
