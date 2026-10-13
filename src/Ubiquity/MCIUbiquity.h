//
//  MCIUbiquity.h
//  MasteriCloud
//
//  Replacement for iCloud Drive / ubiquity containers (NSFileManager ubiquity APIs, NSURL ubiquity
//  resource values, NSMetadataQuery ubiquitous scopes). Files live in
//  <Documents>/MasteriCloud/Ubiquity/<container identifier>/ .
//

#import <Foundation/Foundation.h>

/// Installs the ubiquity-container replacement (idempotent).
FOUNDATION_EXPORT void MCIInstallUbiquityHooks(void);

/// Root directory of a ubiquity container, created on demand (the app's "iCloud Drive" folder).
/// `identifier` nil/empty means the app's default container.
FOUNDATION_EXPORT NSURL *MCIUbiquityContainerURL(NSString *identifier);

/// Test support: number of NSMetadataQuery objects currently watched for live updates.
FOUNDATION_EXPORT NSUInteger MCIUbiquityWatchedQueryCount(void);
