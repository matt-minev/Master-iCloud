//
//  MCICommon.h
//  MasteriCloud
//
//  Shared helpers: logging, on-disk locations, runtime helpers.
//  Everything MasteriCloud persists lives under  <app>/Documents/MasteriCloud/ .
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Switches / logging

/// NO when the host opted out (env MASTERICLOUD_DISABLE=1 or Info.plist MasteriCloudDisabled = YES).
FOUNDATION_EXPORT BOOL MCIIsEnabled(void);
/// Always-on (unless MASTERICLOUD_QUIET=1) lifecycle logging.
FOUNDATION_EXPORT void MCILog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
/// YES when per-call tracing is on (see MCILogVerbose); lets callers skip work that only feeds the trace.
FOUNDATION_EXPORT BOOL MCIIsVerbose(void);
/// Per-call tracing, only when MASTERICLOUD_VERBOSE=1 (env) or Info.plist MasteriCloudVerbose = YES.
FOUNDATION_EXPORT void MCILogVerbose(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

#pragma mark - Locations

/// <Documents>/MasteriCloud  (override with env MASTERICLOUD_ROOT). Created on first use.
FOUNDATION_EXPORT NSURL *MCIRootDirectoryURL(void);
/// Child of the root, e.g. MCISubdirectoryURL(@"CloudKit", YES).
FOUNDATION_EXPORT NSURL *MCISubdirectoryURL(NSString *name, BOOL create);
/// Percent-escapes everything that is not safe in a single path component (also "." prefix).
FOUNDATION_EXPORT NSString *MCIEscapedPathComponent(NSString *string);
FOUNDATION_EXPORT NSString *MCIUnescapedPathComponent(NSString *string);
/// "iCloud.<bundle id>" - what Xcode names the default container of an app.
FOUNDATION_EXPORT NSString *MCIDefaultContainerIdentifier(void);
/// Fixed fake identity that all emulated iCloud services report as the signed-in user.
FOUNDATION_EXPORT NSString *const MCILocalUserName;

#pragma mark - Runtime helpers

/// Replaces (or adds) an instance method. Returns the previous IMP, or NULL if there was none.
FOUNDATION_EXPORT IMP _Nullable MCIReplaceInstanceMethod(Class cls, SEL sel, IMP imp, const char * _Nullable typesIfMissing);
/// Replaces (or adds) a class method. Returns the previous IMP, or NULL if there was none.
FOUNDATION_EXPORT IMP _Nullable MCIReplaceClassMethod(Class cls, SEL sel, IMP imp, const char * _Nullable typesIfMissing);
/// Creates `name` as a runtime subclass of `superclass` (or returns it if it exists). The class is
/// registered immediately; add methods with class_addMethod afterwards (allowed on registered classes).
FOUNDATION_EXPORT Class _Nullable MCIEnsureSubclass(Class superclass, const char *name);
/// Allocates an instance WITHOUT calling +alloc/-init (some CloudKit classes override both).
FOUNDATION_EXPORT id MCIAllocRaw(Class cls) NS_RETURNS_RETAINED;

NS_ASSUME_NONNULL_END
