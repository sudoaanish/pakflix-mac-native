#import <Foundation/Foundation.h>
// Shared by the actual view and headless security tests; never sets credentials.
FOUNDATION_EXPORT BOOL PFConfigureSecureMedia(void *handle);
FOUNDATION_EXPORT BOOL PFResetSecureMedia(void *handle, NSString *demuxer);
FOUNDATION_EXPORT BOOL PFIsGatewayURL(NSString *address);
