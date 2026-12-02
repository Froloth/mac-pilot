#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
@class NSAccessibilityCustomAction;
NS_ASSUME_NONNULL_BEGIN
typedef NS_ENUM(NSInteger, SAXStatus) {
    SAXOK, SAXNil, SAXUnsupportedSelector, SAXUnsupportedABI, SAXUnsupportedCapability,
    SAXInvalidResult, SAXException, SAXRedacted, SAXInvalidInput, SAXLimitExceeded
};
typedef NS_ENUM(NSInteger, SAXMutationOutcome) { SAXNotEntered, SAXDispatched, SAXRejected, SAXUncertain };
typedef NS_ENUM(NSInteger, SAXProtection) { SAXProtectionUnknown, SAXProtectionClear, SAXProtectionProtected };
typedef NS_ENUM(NSInteger, SAXField) {
    SAXChildren, SAXParent, SAXRole, SAXSubrole, SAXRoleDescription, SAXTitle, SAXLabel, SAXIdentifier,
    SAXValue, SAXHelp, SAXEnabled, SAXFrame, SAXActivationPoint, SAXActions, SAXCustomActions,
    SAXProtectedContent, SAXAttributes, SAXTranslation, SAXFocused, SAXSelectedTextRange
};
typedef NS_ENUM(NSInteger, SAXAction) { SAXPress, SAXIncrement, SAXDecrement, SAXEscape };
@interface SAXResult : NSObject
@property(nonatomic, readonly) SAXStatus status;
@property(nonatomic, readonly, nullable, strong) id objectValue;
@property(nonatomic, readonly) SAXMutationOutcome mutationOutcome;
@property(nonatomic, readonly) BOOL setterEntered;
@property(nonatomic, readonly, copy) NSString *diagnostic;
@end
@interface SimulatorAXAdapter : NSObject
+ (SAXResult *)sharedTranslator;
+ (SAXResult *)customActionName:(NSAccessibilityCustomAction *)action;
+ (SAXResult *)sendRequest:(id)request device:(id)device queue:(dispatch_queue_t)queue completion:(void (^)(id _Nullable))completion;
+ (SAXResult *)frontApplication:(id)translator display:(uint32_t)display token:(NSString *)token;
+ (SAXResult *)platformElement:(id)translator translation:(id)translation;
+ (SAXResult *)elementAtPoint:(CGPoint)point translator:(id)translator display:(uint32_t)display token:(NSString *)token;
+ (SAXResult *)installBridgeDelegate:(id)delegate translator:(id)translator;
+ (SAXResult *)setToken:(NSString *)token translation:(id)translation;
+ (SAXResult *)token:(id)translation;
+ (SAXResult *)pid:(id)translation;
+ (SAXResult *)objectID:(id)translation;
+ (SAXResult *)read:(SAXField)field element:(id)element protection:(SAXProtection)protection;
+ (SAXResult *)valueSettable:(id)element protection:(SAXProtection)protection;
+ (SAXResult *)dispatch:(SAXAction)action element:(id)element qualified:(BOOL)qualified;
+ (SAXResult *)setValue:(id)value element:(id)element protection:(SAXProtection)protection qualified:(BOOL)qualified;
+ (SAXResult *)invokeCustomAction:(NSAccessibilityCustomAction *)action element:(id)element qualified:(BOOL)qualified;
@end
NS_ASSUME_NONNULL_END
