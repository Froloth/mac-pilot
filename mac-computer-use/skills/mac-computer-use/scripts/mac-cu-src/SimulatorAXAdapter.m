#import "SimulatorAXAdapter.h"
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#import <math.h>
#ifdef SAX_ADAPTER_TESTING
#define T "SAXFakeTranslator"
#define O "SAXFakeTranslation"
#define E "SAXFakeElement"
#define BASE "SAXFakeBase"
#else
#define T "AXPTranslator"
#define O "AXPTranslationObject"
#define E "AXPMacPlatformElement"
#define BASE "NSAccessibilityElement"
#endif
#define ACT "NSAccessibilityCustomAction"
#define SELN(s) sel_registerName(s)
#define G(r, s, o, k) {r, s, o, "@16@0:8", k}
#define B0(r, s, o) {r, s, o, "B16@0:8", NULL}
#define V0(r, s) {r, s, r, "v16@0:8", NULL}
#define V1(r, s) {r, s, r, "v24@0:8@16", NULL}
typedef id (*Obj0)(id, SEL); typedef id (*Obj1)(id, SEL, id); typedef BOOL (*Bool0)(id, SEL);
typedef BOOL (*Bool1)(id, SEL, id); typedef void (*Void0)(id, SEL); typedef void (*Void1)(id, SEL, id);
typedef struct { const char *root, *sel, *owner, *enc, *kind; } Spec;
// Entries 0..17 mirror SAXChildren..SAXTranslation in SAXField order.
static const Spec specs[] = {
    G(E, "accessibilityChildren", BASE, "elements"), G(E, "accessibilityParent", E, E), G(E, "accessibilityRole", E, "string"),
    G(E, "accessibilitySubrole", BASE, "string"), G(E, "accessibilityRoleDescription", BASE, "string"),
    G(E, "accessibilityTitle", BASE, "string"), G(E, "accessibilityLabel", E, "string"),
    G(E, "accessibilityIdentifier", BASE, "string"), G(E, "accessibilityValue", BASE, "value"), G(E, "accessibilityHelp", BASE, "string"),
    B0(E, "isAccessibilityEnabled", E), {E, "accessibilityFrame", E, "{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8", NULL},
    {E, "accessibilityActivationPoint", E, "{CGPoint=dd}16@0:8", NULL}, G(E, "accessibilityActionNames", E, "strings"),
    G(E, "accessibilityCustomActions", E, "actions"), B0(E, "isAccessibilityProtectedContent", BASE),
    G(E, "accessibilityAttributeNames", E, "strings"), G(E, "translation", E, O),
    {T, "frontmostApplicationWithDisplayId:bridgeDelegateToken:", T, "@28@0:8I16@20", O},
    {T, "macPlatformElementFromTranslation:", T, "@24@0:8@16", E},
    {T, "objectAtPoint:displayId:bridgeDelegateToken:", T, "@44@0:8{CGPoint=dd}16I32@36", O}, V1(T, "setBridgeTokenDelegate:"),
    G(O, "bridgeDelegateToken", O, "string"), V1(O, "setBridgeDelegateToken:"),
    {O, "pid", O, "i16@0:8", NULL}, {O, "objectID", O, "Q16@0:8", NULL},
    B0(E, "accessibilityPerformPress", E), V0(E, "performIncrementAction"), V0(E, "performDecrementAction"), V0(E, "performEscapeAction"),
    V1(E, "accessibilityPerformAction:"), {E, "accessibilityIsAttributeSettable:", E, "B24@0:8@16", NULL},
    {E, "accessibilitySetValue:forAttribute:", E, "v32@0:8@16@24", NULL}, {E, "accessibilityAttributeValue:", E, "@24@0:8@16", NULL},
    G(ACT, "name", ACT, "string"), G(ACT, "target", ACT, NULL),
    {ACT, "selector", ACT, ":16@0:8", NULL}, {ACT, "handler", ACT, "@?16@0:8", NULL},
};
_Static_assert(SAXTranslation == 17, "SAXField prefix must match specs[]");
@interface SAXResult ()
@property(nonatomic) SAXStatus status;
@property(nonatomic, nullable, strong) id objectValue;
@property(nonatomic) SAXMutationOutcome mutationOutcome;
@property(nonatomic) BOOL setterEntered;
@property(nonatomic, copy) NSString *diagnostic;
@end
@implementation SAXResult
@end
static SAXResult *res(SAXStatus st, id val, NSString *diag, SAXMutationOutcome out, BOOL setter) {
    SAXResult *r = [SAXResult new];
    r.status = st; r.objectValue = val; r.diagnostic = diag ?: @""; r.mutationOutcome = out; r.setterEntered = setter; return r;
}
static SAXResult *R(SAXStatus st, id val, NSString *diag) { return res(st, val, diag, SAXNotEntered, NO); }
static SAXResult *OKM(id val, SAXMutationOutcome out) { return res(SAXOK, val, nil, out, NO); }
#define GUARD(...) @try { __VA_ARGS__ } @catch (NSException *ex) { \
    return res(SAXException, nil, [NSString stringWithFormat:@"NSException %@; invalidate session", ex.name], SAXNotEntered, NO); }
#define GUARD_MUT(isSet, ...) BOOL entered = NO; @try { __VA_ARGS__ } @catch (NSException *ex) { \
    return res(SAXException, nil, [NSString stringWithFormat:@"NSException %@; invalidate session", ex.name], \
               entered ? SAXUncertain : SAXNotEntered, (isSet) && entered); }
#define REQ(imp, obj, root, name) IMP imp = NULL; { SAXResult *e_ = nil; imp = checked(obj, root, name, &e_); if (!imp) return e_; }
static BOOL lineage(id obj, const char *name) {
    for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) if (!strcmp(class_getName(c), name)) return YES;
    return NO;
}
static Method defining(Class cls, SEL sel, Class *owner) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        unsigned n = 0; Method *ms = class_copyMethodList(c, &n), found = NULL;
        for (unsigned i = 0; i < n && !found; ++i) if (method_getName(ms[i]) == sel) found = ms[i];
        free(ms); if (found) { *owner = c; return found; }
    }
    return NULL; // Never resolve a forwarding IMP.
}
static BOOL compatible(Method m, const char *enc) {
    NSMethodSignature *exp = [NSMethodSignature signatureWithObjCTypes:enc];
    if (method_getNumberOfArguments(m) != exp.numberOfArguments) return NO;
    char *ret = method_copyReturnType(m); BOOL ok = !strcmp(ret, exp.methodReturnType); free(ret);
    for (unsigned i = 0; ok && i < exp.numberOfArguments; ++i) {
        char *arg = method_copyArgumentType(m, i); ok = !strcmp(arg, [exp getArgumentTypeAtIndex:i]); free(arg);
    }
    return ok;
}
#ifdef SAX_ADAPTER_TESTING
BOOL SAXTestCompatible(Method m, const char *enc) { return compatible(m, enc); }
#endif
static IMP checked(id obj, const char *root, const char *name, SAXResult **err) {
#if !defined(__arm64__)
    *err = R(SAXUnsupportedABI, nil, @"Installed profile qualified only for arm64"); return NULL;
#endif
    const Spec *s = NULL;
    for (size_t i = 0; i < sizeof(specs) / sizeof(specs[0]) && !s; ++i)
        if (!strcmp(specs[i].root, root) && !strcmp(specs[i].sel, name)) s = &specs[i];
    if (!s || !lineage(obj, root)) { *err = R(SAXUnsupportedABI, nil, @"Unqualified receiver lineage"); return NULL; }
    Class ow = Nil; Method m = defining(object_getClass(obj), SELN(name), &ow);
    if (!m) { *err = R(SAXUnsupportedSelector, nil, @(name)); return NULL; }
    if (strcmp(class_getName(ow), s->owner) || !compatible(m, s->enc)) {
        *err = R(SAXUnsupportedABI, nil, [NSString stringWithFormat:@"%s owner=%s encoding=%s expected=%s",
                  name, class_getName(ow), method_getTypeEncoding(m), s->enc]); return NULL;
    }
    return method_getImplementation(m);
}
static BOOL validToken(NSString *t) { return [t isKindOfClass:NSString.class] && t.length && t.length <= 65536; }
static SAXResult *validated(id val, const char *kind) {
    if (!val) return R(SAXNil, nil, nil);
    if (!strcmp(kind, "value") || !strcmp(kind, "string")) {
        if ([val isKindOfClass:NSString.class])
            return [val length] > 65536 ? R(SAXLimitExceeded, nil, @"String exceeds bound") : R(SAXOK, [val copy], nil);
        if (!strcmp(kind, "value") && [val isKindOfClass:NSNumber.class] && isfinite([val doubleValue])) return R(SAXOK, [val copy], nil);
        return R(SAXInvalidResult, nil, !strcmp(kind, "string") ? @"Expected string" : @"Expected finite typed scalar");
    }
    if (!strcmp(kind, "strings") || !strcmp(kind, "elements") || !strcmp(kind, "actions")) {
        if (![val isKindOfClass:NSArray.class]) return R(SAXInvalidResult, nil, @"Expected array");
        if ([val count] > 1024) return R(SAXLimitExceeded, nil, @"Collection exceeds bound");
        const char *el = !strcmp(kind, "strings") ? "string" : (!strcmp(kind, "elements") ? E : ACT);
        NSMutableArray *out = [NSMutableArray arrayWithCapacity:[val count]];
        for (id x in val) { SAXResult *r = validated(x, el); if (r.status != SAXOK) return r; [out addObject:r.objectValue]; }
        return R(SAXOK, [out copy], nil);
    }
    return lineage(val, kind) ? R(SAXOK, val, nil) : R(SAXInvalidResult, nil, @"Invalid returned class lineage");
}
static SAXResult *obj0(id o, const char *r, const char *s, const char *k) { REQ(f, o, r, s) return validated(((Obj0)f)(o, SELN(s)), k); }
static SAXResult *void1(id o, const char *r, const char *s, id a, BOOL *ent) { REQ(f, o, r, s) *ent = YES; ((Void1)f)(o, SELN(s), a); return OKM(nil, SAXDispatched); }
static SAXResult *bool0(id el, const char *s, BOOL *out) { REQ(f, el, E, s) *out = ((Bool0)f)(el, SELN(s)); return nil; }
static SAXResult *protCheck(id el, SAXProtection p) {
    BOOL prot = NO; SAXResult *r = bool0(el, "isAccessibilityProtectedContent", &prot);
    if (r) return r;
    if (prot || p != SAXProtectionClear) return R(SAXRedacted, nil, @"Protected or unknown guest protection");
    SAXResult *sub = obj0(el, E, "accessibilitySubrole", "string");
    if (sub.status != SAXOK && sub.status != SAXNil) return sub;
    return [sub.objectValue isEqualToString:@"AXSecureTextField"] ? R(SAXRedacted, nil, @"Secure subrole") : nil;
}
static SAXResult *enCheck(id el) { BOOL on = NO; return bool0(el, "isAccessibilityEnabled", &on) ?: (on ? nil : R(SAXUnsupportedCapability, nil, @"Disabled element")); }
static SAXResult *adCheck(id el, const char *s, NSString *n) {
    SAXResult *r = obj0(el, E, s, "strings");
    return r.status != SAXOK ? r : ([r.objectValue containsObject:n] ? nil : R(SAXUnsupportedCapability, nil, @"Not currently advertised"));
}
static SAXResult *settable(id el, SAXProtection p) {
    SAXResult *r = protCheck(el, p) ?: enCheck(el) ?: adCheck(el, "accessibilityAttributeNames", @"AXValue");
    if (r) return r;
    REQ(f, el, E, "accessibilityIsAttributeSettable:")
    BOOL yes = ((Bool1)f)(el, SELN("accessibilityIsAttributeSettable:"), @"AXValue");
    return R(yes ? SAXOK : SAXUnsupportedCapability, @(yes), nil);
}
@implementation SimulatorAXAdapter
+ (SAXResult *)customActionName:(NSAccessibilityCustomAction *)a { GUARD(return obj0(a, ACT, "name", "string");) }
+ (SAXResult *)token:(id)o { GUARD(return obj0(o, O, "bridgeDelegateToken", "string");) }
+ (SAXResult *)valueSettable:(id)e protection:(SAXProtection)p { GUARD(return settable(e, p);) }
+ (SAXResult *)installBridgeDelegate:(id)d translator:(id)t { GUARD_MUT(NO, return void1(t, T, "setBridgeTokenDelegate:", d, &entered);) }
+ (SAXResult *)pid:(id)o { GUARD(REQ(f, o, O, "pid") return R(SAXOK, @(((int32_t (*)(id, SEL))f)(o, @selector(pid))), nil);) }
+ (SAXResult *)objectID:(id)o { GUARD(REQ(f, o, O, "objectID") return R(SAXOK, @(((uint64_t (*)(id, SEL))f)(o, @selector(objectID))), nil);) }
+ (SAXResult *)setToken:(NSString *)tok translation:(id)o { GUARD_MUT(NO, return validToken(tok) ? void1(o, O, "setBridgeDelegateToken:", tok, &entered) : R(SAXInvalidInput, nil, @"Invalid token");) }
+ (SAXResult *)sharedTranslator {
    GUARD(Class cls = NSClassFromString(@(T)), ow = Nil; Method m = defining(object_getClass(cls), SELN("sharedInstance"), &ow);
          if (!m || ow != object_getClass(cls) || !compatible(m, "@16@0:8")) return R(SAXUnsupportedABI, nil, @"Unqualified singleton ABI");
          return validated(((Obj0)method_getImplementation(m))(cls, SELN("sharedInstance")), T);)
}
+ (SAXResult *)sendRequest:(id)req device:(id)dev queue:(dispatch_queue_t)q completion:(void (^)(id))cb {
    GUARD_MUT(NO, entered = YES; Class ow = Nil; SEL sel = SELN("sendAccessibilityRequestAsync:completionQueue:completionHandler:");
          Method m = defining(object_getClass(dev), sel, &ow);
          if (!lineage(dev, "SimDevice") || !m || strcmp(class_getName(ow), "SimDevice") || !compatible(m, "v40@0:8@16@24@?32"))
              return R(SAXUnsupportedABI, nil, @"Unqualified SimDevice bridge ABI");
          ((void (*)(id, SEL, id, dispatch_queue_t, void (^)(id)))method_getImplementation(m))(dev, sel, req, q, cb); return R(SAXOK, nil, nil);)
}
+ (SAXResult *)frontApplication:(id)t display:(uint32_t)d token:(NSString *)tok {
    GUARD(if (!validToken(tok)) return R(SAXInvalidInput, nil, @"Invalid token");
          const char *n = "frontmostApplicationWithDisplayId:bridgeDelegateToken:"; REQ(f, t, T, n)
          return validated(((id (*)(id, SEL, uint32_t, id))f)(t, SELN(n), d, tok), O);)
}
+ (SAXResult *)platformElement:(id)t translation:(id)o {
    GUARD(if (!lineage(o, O)) return R(SAXInvalidInput, nil, @"Invalid translation");
          const char *n = "macPlatformElementFromTranslation:"; REQ(f, t, T, n) return validated(((Obj1)f)(t, SELN(n), o), E);)
}
+ (SAXResult *)elementAtPoint:(CGPoint)p translator:(id)t display:(uint32_t)d token:(NSString *)tok {
    GUARD(if (!isfinite(p.x) || !isfinite(p.y) || !validToken(tok)) return R(SAXInvalidInput, nil, @"Invalid point/token");
          const char *n = "objectAtPoint:displayId:bridgeDelegateToken:"; REQ(f, t, T, n)
          return validated(((id (*)(id, SEL, CGPoint, uint32_t, id))f)(t, SELN(n), p, d, tok), O);)
}
+ (SAXResult *)read:(SAXField)fld element:(id)el protection:(SAXProtection)prot {
    GUARD(if (fld < SAXChildren || fld > SAXSelectedTextRange) return R(SAXInvalidInput, nil, @"Invalid field");
          if (fld == SAXFocused || fld == SAXSelectedTextRange) {
              REQ(f, el, E, "accessibilityAttributeValue:")
              id v = ((Obj1)f)(el, SELN("accessibilityAttributeValue:"), fld == SAXFocused ? @"AXFocused" : @"AXSelectedTextRange");
              if (!v) return R(SAXNil, nil, nil);
              if (fld == SAXFocused) return [v isKindOfClass:NSNumber.class] ? R(SAXOK, @([v boolValue]), nil) : R(SAXInvalidResult, nil, nil);
              return ([v isKindOfClass:NSValue.class] && !strcmp([v objCType], @encode(NSRange)))
                  ? R(SAXOK, [v copy], nil) : R(SAXInvalidResult, nil, @"Expected NSRange");
          }
          if (fld == SAXValue) { SAXResult *r = protCheck(el, prot); if (r) return r; }
          const Spec *s = &specs[fld];
          if (fld == SAXEnabled || fld == SAXProtectedContent) { BOOL v = NO; return bool0(el, s->sel, &v) ?: R(SAXOK, @(v), nil); }
          if (fld == SAXFrame) {
              REQ(f, el, E, s->sel) CGRect r = ((CGRect (*)(id, SEL))f)(el, SELN(s->sel));
              return (isfinite(r.origin.x) && isfinite(r.origin.y) && isfinite(r.size.width) && isfinite(r.size.height))
                  ? R(SAXOK, [NSValue valueWithRect:r], nil) : R(SAXInvalidResult, nil, @"Nonfinite frame");
          }
          if (fld == SAXActivationPoint) {
              REQ(f, el, E, s->sel) CGPoint p = ((CGPoint (*)(id, SEL))f)(el, SELN(s->sel));
              return (isfinite(p.x) && isfinite(p.y)) ? R(SAXOK, [NSValue valueWithPoint:p], nil) : R(SAXInvalidResult, nil, @"Nonfinite point");
          }
          return obj0(el, E, s->sel, s->kind);)
}
+ (SAXResult *)dispatch:(SAXAction)act element:(id)el qualified:(BOOL)q {
    GUARD_MUT(NO, static const char *ns[] = {"accessibilityPerformPress", "performIncrementAction", "performDecrementAction", "performEscapeAction"};
          static NSString *const ads[] = {@"AXPress", @"AXIncrement", @"AXDecrement", @"AXCancel"};
          if (!q) return R(SAXUnsupportedCapability, nil, @"Guest behavior unqualified");
          if (act < SAXPress || act > SAXEscape) return R(SAXInvalidInput, nil, @"Invalid action");
          SAXResult *r = enCheck(el) ?: adCheck(el, "accessibilityActionNames", ads[act]); if (r) return r;
          REQ(f, el, E, ns[act]) entered = YES;
          BOOL ok = act == SAXPress ? ((Bool0)f)(el, SELN(ns[act])) : (((Void0)f)(el, SELN(ns[act])), YES);
          return OKM(act == SAXPress ? @(ok) : nil, ok ? SAXDispatched : SAXRejected);)
}
+ (SAXResult *)setValue:(id)val element:(id)el protection:(SAXProtection)p qualified:(BOOL)q {
    GUARD_MUT(YES, if (!q) return R(SAXUnsupportedCapability, nil, @"Guest setter unqualified");
          SAXResult *v = validated(val, "value"); if (v.status != SAXOK) return R(SAXInvalidInput, nil, @"Unsupported value");
          SAXResult *r = settable(el, p); if (r.status != SAXOK) return r;
          REQ(f, el, E, "accessibilitySetValue:forAttribute:") entered = YES;
          ((void (*)(id, SEL, id, id))f)(el, SELN("accessibilitySetValue:forAttribute:"), v.objectValue, @"AXValue");
          return res(SAXOK, nil, nil, SAXDispatched, YES);)
}
+ (SAXResult *)invokeCustomAction:(NSAccessibilityCustomAction *)sup element:(id)el qualified:(BOOL)q {
    __attribute__((objc_precise_lifetime)) NSAccessibilityCustomAction *act = sup;
    GUARD_MUT(NO, if (!q || !lineage(act, ACT)) return R(SAXUnsupportedCapability, nil, @"Unqualified custom action");
          SAXResult *r = enCheck(el); if (r) return r;
          r = obj0(el, E, "accessibilityCustomActions", "actions"); if (r.status != SAXOK) return r;
          if ([r.objectValue indexOfObjectIdenticalTo:act] == NSNotFound) return R(SAXUnsupportedCapability, nil, @"Action absent from current element");
          static const char *acc[] = {"name", "handler", "target", "selector"};
          for (unsigned i = 0; i < 4; ++i) { SAXResult *e = nil; if (!checked(act, ACT, acc[i], &e)) return e; }
          if (validated(act.name, "string").status != SAXOK) return R(SAXInvalidResult, nil, @"Invalid action name");
          BOOL (^cb)(void) = [act.handler copy]; BOOL ok = NO;
          if (cb) { entered = YES; ok = cb(); }
          else {
              __attribute__((objc_precise_lifetime)) id tgt = act.target; SEL sel = act.selector; Class ow = Nil;
              if (!tgt || !sel) return R(SAXUnsupportedCapability, nil, @"Expired target");
              Method m = defining(object_getClass(tgt), sel, &ow); if (!m) return R(SAXUnsupportedSelector, nil, @"Forwarding target rejected");
              BOOL z = compatible(m, "B16@0:8"), o = compatible(m, "B24@0:8@16");
              if (!z && !o) return R(SAXUnsupportedABI, nil, @(method_getTypeEncoding(m)));
              IMP f = method_getImplementation(m); entered = YES;
              ok = z ? ((Bool0)f)(tgt, sel) : ((Bool1)f)(tgt, sel, act);
          }
          return OKM(@(ok), ok ? SAXDispatched : SAXRejected);)
}
@end
