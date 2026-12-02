@import Foundation;
@import UIKit;
@import Darwin;
@interface NSObject (MacCUHierarchyRequest)
+ (id)sharedHub;
- (NSData *)performRequestWithRequestInBase64:(NSString *)request;
@end
