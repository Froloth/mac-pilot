// Shared schema-2 implementation: included by the compiled resident and headless shim.
using MDict = NSMutableDictionary; using MArr = NSMutableArray; using Dict = NSDictionary; using Str = NSString;
#define MD(...) [MDict dictionaryWithDictionary:(__VA_ARGS__)]
Str *kind = q[@"kind"], *op = q[@"operationID"], *digest = q[@"requestDigest"];
id nilV = [NSNull null], anchor = (id)objc_getClass("NSObject");
const void *key = (const void *)sel_registerName("org.oozoofrog.macCu.viewInspection.registry.v1");
MDict *out = MD((@{@"schemaVersion": @2, @"operationID": op, @"requestDigest": digest, @"ownerID": q[@"ownerID"],
    @"inspectionID": q[@"inspectionID"], @"targetEpoch": q[@"targetEpoch"],
    @"captureID": [kind isEqual:@"capture"] ? q[@"newCaptureID"] : q[@"captureID"], @"status": @"rejected",
    @"reasonCode": @"notAdmitted", @"phase": @"admission", @"mutationOutcome": @"notEntered", @"setterEntered": @NO,
    @"needsRefresh": @YES, @"postcondition": @"unavailable", @"before": nilV, @"requested": q[@"value"] ?: nilV,
    @"observed": nilV, @"undoToken": nilV}));
MDict *reg = nil; BOOL reserved = NO, entered __attribute__((unused)) = NO;
auto keep = [](id x) -> id { return [[x retain] autorelease]; };
auto eq = [](id a, id b) -> BOOL { return (BOOL)[a isEqual:b]; };
auto isKind = [](id x, Class c) -> BOOL { return (BOOL)[x isKindOfClass:c]; };
auto len = [](id x) -> NSUInteger { return (NSUInteger)[x count]; };
auto bounded = [&](id x, Class c, NSUInteger cap) -> BOOL { return isKind(x, c) && len(x) <= cap; };
auto isBool = [](id x) -> BOOL { return [x isKindOfClass:[NSNumber class]] && CFGetTypeID((CFTypeRef)x) == CFBooleanGetTypeID(); };
auto isUInt = [](id x, unsigned long long lo, unsigned long long hi) -> BOOL {
    if (![x isKindOfClass:[NSNumber class]] || CFGetTypeID((CFTypeRef)x) == CFBooleanGetTypeID()) return NO;
    unsigned long long v = [x unsignedLongLongValue]; return (double)[x doubleValue] == v && v >= lo && v <= hi;
};
auto reject = [&](Str *s, Str *r) { out[@"status"] = s; out[@"reasonCode"] = r; };
auto assoc = [&]() -> id { return objc_getAssociatedObject(anchor, key); };
auto uptime = []() -> double { return [[NSProcessInfo processInfo] systemUptime]; };
auto unixNow = []() -> double { return [[NSDate date] timeIntervalSince1970]; };
auto ptrStr = [](void *p) -> Str * { return [Str stringWithFormat:@"%p", p]; };
auto sceneIDFor = [](UIWindow *w) -> Str * { return [[w windowScene] session].persistentIdentifier ?: @"legacy"; };
auto evict = [&](MDict *d, MArr *o, NSUInteger cap) { while (len(o) > cap) { [d removeObjectForKey:o[0]]; [o removeObjectAtIndex:0]; } };
auto same = [&](Dict *a, Dict *b, NSArray *ks) -> BOOL { for (Str *k in ks) if (!eq(a[k], b[k])) return NO; return YES; };
auto graph = [&]() -> NSArray * {
    MArr *wins = [MArr array]; NSSet *scenes = [[UIApplication sharedApplication] connectedScenes];
    if (len(scenes) > 64) return nil;
    auto addWins = [&](NSArray *items) -> BOOL {
        if (len(items) > 64) return NO;
        for (UIWindow *w in items) if ([wins indexOfObjectIdenticalTo:w] == NSNotFound) [wins addObject:w];
        return len(wins) <= 64;
    };
    for (UIScene *s in scenes) if (isKind(s, [UIWindowScene class])) {
        NSArray *it = [(UIWindowScene *)s windows]; if (len(it) > 64 || len(wins) + len(it) > 64 || !addWins(it)) return nil;
    }
    if (!addWins([[UIApplication sharedApplication] windows])) return nil;
    MArr *pending = [MArr array], *rows = [MArr array];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality];
    for (UIWindow *w in wins) [pending addObject:@{@"view": w, @"parent": nilV, @"window": w, @"depth": @0, @"order": @(len(pending))}];
    while (len(pending)) {
        if (operationCancelled()) return nil;
        Dict *row = keep([pending lastObject]); [pending removeLastObject]; UIView *v = row[@"view"];
        NSUInteger d = [row[@"depth"] unsignedIntegerValue];
        if ([seen containsObject:v] || len(rows) >= 20000 || d > 512) return nil;
        [seen addObject:v]; [rows addObject:row];
        UIView *p = row[@"parent"] == nilV ? nil : row[@"parent"];
        if ([v superview] != p || (v != row[@"window"] && [v window] != row[@"window"])) return nil;
        NSArray *kids = [v subviews];
        if (len(kids) > 20000 || len(pending) + len(kids) + len(rows) > 20000) return nil;
        NSUInteger idx = 0;
        for (UIView *c in kids) [pending addObject:@{@"view": c, @"parent": v, @"window": row[@"window"], @"depth": @(d + 1), @"order": @(idx++)}];
    }
    return rows;
};
auto body = [&]() {
    if (operationCancelled()) return reject(@"failed", @"cancelledBeforeEntry");
    if (![NSThread isMainThread] || sizeof(CGFloat) != 8) return reject(@"unsupported", @"mainThreadOrCGFloat");
    auto uuidStr = [&](id v) -> BOOL {
        return isKind(v, [Str class]) && (NSUInteger)[v length] == 36 && eq([[[[NSUUID alloc] initWithUUIDString:v] autorelease] UUIDString], v);
    };
    auto allUUIDs = [&](Dict *d, NSArray *ks) -> BOOL { for (Str *k in ks) if (!uuidStr(d[k])) return NO; return YES; };
    NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    auto proofValid = [&](id pr) -> BOOL {
        if (!isKind(pr, [Dict class]) || len(pr) != 8 || !allUUIDs(pr, @[@"ownerID", @"inspectionID", @"targetEpoch", @"captureID", @"operationID"])) return NO;
        if (!eq(pr[@"entryTransitionID"], nilV) && !uuidStr(pr[@"entryTransitionID"])) return NO;
        Str *h = pr[@"requestDigest"];
        return isKind(h, [Str class]) && (NSUInteger)[h length] == 64 && [h rangeOfCharacterFromSet:nonHex].location == NSNotFound && isUInt(pr[@"sequence"], 1, 4096);
    };
    auto historyValid = [&](id hist) -> BOOL {
        if (!bounded(hist, [NSArray class], 64)) return NO;
        NSMutableSet *ep = [NSMutableSet set], *ins = [NSMutableSet set], *tr = [NSMutableSet set];
        for (Dict *p in hist) {
            if (!proofValid(p) || [ep containsObject:p[@"targetEpoch"]] || [ins containsObject:p[@"inspectionID"]]) return NO;
            if (p[@"entryTransitionID"] != nilV) { if ([tr containsObject:p[@"entryTransitionID"]]) return NO; [tr addObject:p[@"entryTransitionID"]]; }
            [ep addObject:p[@"targetEpoch"]]; [ins addObject:p[@"inspectionID"]];
        }
        return YES;
    };
    auto transValid = [&](id t) -> BOOL { return isKind(t, [Dict class]) && len(t) == 3 && uuidStr(t[@"transitionID"]) && proofValid(t[@"predecessor"]) && historyValid(t[@"retired"]); };
    auto proofMatches = [&](Dict *p, Dict *r) -> BOOL {
        return proofValid(p) && same(p, r, @[@"ownerID", @"inspectionID", @"captureID"]) && eq(p[@"targetEpoch"], r[@"epoch"]) && eq(p[@"sequence"], r[@"highWater"]);
    };
    auto makeState = [&](NSArray *hist) -> MDict * {
        return MD((@{@"magic": @"mac-cu.weak-registry", @"schema": @2, @"lifecycleVersion": @1, @"retired": hist,
            @"ownerID": q[@"ownerID"], @"inspectionID": q[@"inspectionID"], @"epoch": q[@"targetEpoch"], @"highWater": @0, @"busy": @NO,
            @"expiresAt": @0, @"expiresUptime": @0, @"registryState": @"reserved",
            @"operations": [MDict dictionary], @"results": [MDict dictionary], @"resultOrder": [MArr array]}));
    };
    BOOL isCap = eq(kind, @"capture"), isRel = eq(kind, @"release"), isRev = eq(kind, @"revert");
    MDict *prior = keep(assoc()); Dict *transition = q[@"transition"]; BOOL rollover = NO;
    if (prior) {
        BOOL bad = !isKind(prior, [MDict class]) || !eq(prior[@"magic"], @"mac-cu.weak-registry") || !eq(prior[@"schema"], @2)
            || !eq(prior[@"lifecycleVersion"], @1) || isBool(prior[@"lifecycleVersion"]) || !historyValid(prior[@"retired"])
            || !bounded(prior[@"operations"], [MDict class], 4096) || !allUUIDs(prior, @[@"ownerID", @"inspectionID", @"epoch"])
            || !bounded(prior[@"results"], [MDict class], 256) || !bounded(prior[@"resultOrder"], [MArr class], 256)
            || !isBool(prior[@"busy"]) || !isUInt(prior[@"highWater"], 0, 4096) || !isKind(prior[@"expiresAt"], [NSNumber class])
            || !isKind(prior[@"expiresUptime"], [NSNumber class])
            || ![@[@"reserved", @"capturing", @"active", @"quarantined", @"released"] containsObject:prior[@"registryState"] ?: @""];
        if (bad) return reject(@"keyCollision", @"foreignRegistryShape");
        reg = prior; Dict *entry = reg[@"transition"], *released = reg[@"releaseProof"]; NSArray *ret = reg[@"retired"];
        if ((len(ret) != 0) != (entry != nil)) bad = YES;
        if (entry && (!transValid(entry) || !eq([entry[@"retired"] arrayByAddingObject:entry[@"predecessor"]], ret))) bad = YES;
        if (entry) for (Dict *it in ret) if (eq(it[@"entryTransitionID"], entry[@"transitionID"])) bad = YES;
        for (Dict *o in (NSArray *)[reg[@"operations"] allValues])
            if (!isKind(o, [Dict class]) || !isKind(o[@"digest"], [Str class])
                || ![@[@"reserved", @"setterEntering", @"finished"] containsObject:o[@"phase"] ?: @""]) bad = YES;
        if (released && !proofMatches(released, reg)) bad = YES;
        BOOL retired = NO;
        for (Dict *p in ret) {
            if (eq(p[@"targetEpoch"], reg[@"epoch"]) || eq(p[@"inspectionID"], reg[@"inspectionID"])) bad = YES;
            if (eq(p[@"targetEpoch"], q[@"targetEpoch"]) || eq(p[@"inspectionID"], q[@"inspectionID"])) retired = YES;
        }
        if (bad) return reject(@"keyCollision", @"foreignRegistryShape");
        if (retired) return reject(@"expired", @"retiredInspectionOrEpoch");
        if (!same(reg, q, @[@"ownerID", @"inspectionID"]) || !eq(reg[@"epoch"], q[@"targetEpoch"])) {
            if (!isCap || !eq(q[@"replaceCaptureID"], nilV) || !eq(q[@"sequence"], @1) || eq(q[@"inspectionID"], reg[@"inspectionID"]) || eq(q[@"targetEpoch"], reg[@"epoch"]))
                return reject(@"ownershipConflict", @"foreignOwnerOrEpoch");
            if (!transValid(transition)) return reject(@"ownershipConflict", @"transitionRequired");
            if ([reg[@"busy"] boolValue]) return reject(@"busy", @"interruptedOrReentrant");
            Dict *proof = reg[@"releaseProof"]; BOOL finished = YES;
            for (Dict *o in (NSArray *)[reg[@"operations"] allValues]) if (!isKind(o, [Dict class]) || !eq(o[@"phase"], @"finished")) finished = NO;
            if (!eq(reg[@"registryState"], @"released") || !proofMatches(proof, reg) || !finished
                || reg[@"map"] || reg[@"nodes"] || reg[@"undo"] || reg[@"undoOrder"] || reg[@"revisions"]
                || !eq(proof[@"entryTransitionID"], entry[@"transitionID"] ?: nilV)
                || !eq(((Dict *)((Dict *)reg[@"operations"])[proof[@"operationID"]])[@"digest"], proof[@"requestDigest"])
                || !eq(transition[@"predecessor"], proof) || !eq(transition[@"retired"], ret))
                return reject(@"ownershipConflict", @"predecessorNotVerifiedReleased");
            if (len(ret) >= 64) return reject(@"capacityExceeded", @"retiredEpochCapacity");
            MArr *hist = [[ret mutableCopy] autorelease]; [hist addObject:proof];
            for (Dict *it in hist) if (eq(it[@"entryTransitionID"], transition[@"transitionID"])) return reject(@"conflict", @"transitionIdentityReused");
            reg = makeState(hist); reg[@"transition"] = transition; rollover = YES;
        } else if (transition && !eq(transition, entry)) return reject(@"conflict", @"transitionConflict");
    } else {
        if (!isCap || !eq(q[@"replaceCaptureID"], nilV) || !eq(q[@"sequence"], @1) || transition) return reject(@"expired", @"registryMissing");
        reg = makeState(@[]);
    }
    MDict *ops = reg[@"operations"], *results = reg[@"results"];
    if (Dict *old = ops[op]) {
        if (!eq(old[@"digest"], digest)) return reject(@"conflict", @"digestConflict");
        if (results[op]) { [out addEntriesFromDictionary:results[op]]; return; }
        reject(@"resultUnavailable", @"reservedOrEvicted"); out[@"mutationOutcome"] = @"uncertain"; return;
    }
    if ([q[@"sequence"] unsignedLongLongValue] <= [reg[@"highWater"] unsignedLongLongValue]) return reject(@"resultUnavailable", @"highWater");
    if ([reg[@"busy"] boolValue]) { reject(@"busy", @"interruptedOrReentrant"); out[@"mutationOutcome"] = @"uncertain"; return; }
    if (len(ops) >= 4096) return reject(@"capacityExceeded", @"operationCapacity");
    if (isCap) {
        if (reg[@"captureID"] && !eq(reg[@"captureID"], q[@"replaceCaptureID"]) && !eq(reg[@"captureID"], q[@"replaceAttemptedCaptureID"]))
            return reject(@"conflict", @"replacementCapture");
    } else if (!eq(reg[@"captureID"], q[@"captureID"]) && !(isRel && [q[@"releaseCaptureIDs"] containsObject:reg[@"captureID"]]))
        return reject(@"expired", @"captureChanged");
    [reg removeObjectForKey:@"releaseProof"]; reg[@"highWater"] = q[@"sequence"];
    ops[op] = MD((@{@"digest": digest, @"phase": @"reserved"})); reg[@"busy"] = @YES;
    if (!prior || rollover) { objc_setAssociatedObject(anchor, key, reg, OBJC_ASSOCIATION_RETAIN); if (assoc() != reg) return reject(@"ownershipConflict", @"associationNotOwned"); }
    reserved = YES;
    if (isRel) {
        [reg removeObjectsForKeys:@[@"map", @"nodes", @"undo", @"undoOrder", @"revisions"]]; reg[@"registryState"] = @"released";
        Dict *proof = @{@"ownerID": reg[@"ownerID"], @"inspectionID": reg[@"inspectionID"], @"targetEpoch": reg[@"epoch"], @"captureID": reg[@"captureID"],
            @"operationID": op, @"requestDigest": digest, @"sequence": q[@"sequence"], @"entryTransitionID": ((Dict *)reg[@"transition"])[@"transitionID"] ?: nilV};
        reg[@"releaseProof"] = proof;
        [out addEntriesFromDictionary:@{@"releaseProof": proof, @"status": @"success", @"reasonCode": @"released", @"mutationOutcome": @"notApplicable",
            @"authorityRevoked": @YES, @"registryReleased": @YES, @"remainingOwnedEntries": @0, @"residualState": @"tombstone"}];
        return;
    }
    if (!isCap && ([reg[@"expiresAt"] doubleValue] <= unixNow() || [reg[@"expiresUptime"] doubleValue] <= uptime() || !eq(reg[@"registryState"], @"active")))
        return reject(@"expired", @"expiredOrQuarantined");
    if (isCap) {
        [reg removeObjectsForKeys:@[@"map", @"nodes"]];
        [reg addEntriesFromDictionary:@{@"registryState": @"capturing", @"captureID": q[@"newCaptureID"],
            @"undo": [MDict dictionary], @"undoOrder": [MArr array], @"revisions": [MDict dictionary]}];
        NSArray *rows = graph(); if (!rows || !len(rows)) return reject(@"conflict", @"graphBoundsOrOwnership");
        NSMapTable *map = [NSMapTable strongToWeakObjectsMapTable];
        NSMapTable *tokens = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsStrongMemory | NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory];
        for (Dict *r in rows) { Str *t = [[NSUUID UUID] UUIDString]; [map setObject:r[@"view"] forKey:t]; [tokens setObject:t forKey:r[@"view"]]; }
        MArr *nodes = [MArr array]; MDict *records = [MDict dictionary], *snaps = [MDict dictionary], *joins = [MDict dictionary];
        BOOL texOK = len(rows) <= 64; unsigned long long estBytes = 0; double started = unixNow(); NSUInteger bytes = 0;
        for (Dict *row in rows) {
            if (operationCancelled()) { nodes = nil; break; }
            UIView *v = row[@"view"]; UIWindow *w = row[@"window"]; Str *tok = [tokens objectForKey:v], *cls = NSStringFromClass([v class]);
            if ([cls lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 512) { nodes = nil; break; }
            id pTok = row[@"parent"] == nilV ? nilV : [tokens objectForKey:row[@"parent"]];
            Dict *rec = @{@"parentToken": pTok, @"windowToken": [tokens objectForKey:w], @"className": cls, @"sceneID": sceneIDFor(w)};
            records[tok] = rec; CGRect fr = [v frame], bd = [v bounds]; CGFloat alpha = [v alpha]; BOOL hidden = [v isHidden];
            if (!__builtin_isfinite(alpha) || alpha < 0 || alpha > 1) { nodes = nil; break; }
            CGPoint pts[4] = {bd.origin, {CGRectGetMaxX(bd), CGRectGetMinY(bd)}, {CGRectGetMaxX(bd), CGRectGetMaxY(bd)}, {CGRectGetMinX(bd), CGRectGetMaxY(bd)}};
            MArr *corners = [MArr array]; UIScreen *scr = [w screen];
            double sc = scr ? [scr scale] : 0, pw = ceil(fabs(bd.size.width) * sc), ph = ceil(fabs(bd.size.height) * sc);
            if (!__builtin_isfinite(sc) || sc <= 0 || !__builtin_isfinite(pw) || !__builtin_isfinite(ph) || pw > 4096 || ph > 4096) texOK = NO;
            else { unsigned long long b = (unsigned long long)pw * (unsigned long long)ph * 4; if (b > 134217728ULL - estBytes) texOK = NO; else estBytes += b; }
            if (scr) for (unsigned i = 0; i < 4; i++) {
                CGPoint sp = [w convertPoint:[v convertPoint:pts[i] toView:w] toCoordinateSpace:[scr fixedCoordinateSpace]];
                if (!__builtin_isfinite(sp.x) || !__builtin_isfinite(sp.y)) { corners = nil; break; }
                [corners addObject:@[@(sp.x), @(sp.y)]];
            }
            Dict *node = @{@"id": tok, @"editToken": tok, @"parentToken": pTok, @"sceneID": rec[@"sceneID"], @"windowToken": rec[@"windowToken"],
                @"className": cls, @"siblingIndex": row[@"order"], @"hidden": @(hidden), @"alpha": @(alpha),
                @"frame": @[@(fr.origin.x), @(fr.origin.y), @(fr.size.width), @(fr.size.height)],
                @"geometry": @{@"corners": corners ?: (id)@[], @"windowID": rec[@"windowToken"],
                    @"coordinateSpace": @"UIScreen.fixedCoordinateSpace points", @"verified": @NO, @"overlayEnabled": @NO}};
            NSData *enc = [NSJSONSerialization dataWithJSONObject:node options:0 error:NULL];
            if (!enc || (NSUInteger)[enc length] > 16777216 - bytes) { nodes = nil; break; }
            bytes += (NSUInteger)[enc length]; [nodes addObject:node]; snaps[tok] = node;
            joins[ptrStr((void *)v)] = @{@"nodeToken": tok, @"className": cls, @"parentAddress": row[@"parent"] == nilV ? nilV : ptrStr((void *)row[@"parent"])};
        }
        if (!nodes) return reject(@"capacityExceeded", @"captureBytesOrTypedValues");
        Dict *hierarchy = nil; Str *texReason = texOK ? @"Runtime texture collector unavailable" : @"Target texture estimate exceeds the fixed budget";
        static void *texLib = NULL;
        if (texOK && (texLib || (texLib = dlopen("/usr/lib/libViewDebuggerSupport.dylib", 2)))) {
            id hubCls = NSClassFromString(@"DBGTargetHub"), hub = hubCls ? (id)[hubCls sharedHub] : nil;
            NSData *raw = hub ? (NSData *)[hub performRequestWithRequestInBase64:q[@"textureRequestBase64"]] : nil;
            if (raw && (NSUInteger)[raw length] <= 16777216) {
                Dict *dec = [NSJSONSerialization JSONObjectWithData:raw options:0 error:NULL];
                if (isKind(dec, [Dict class]) && isKind(dec[@"topLevelGroups"], [Dict class])) hierarchy = dec;
            }
            if (!hierarchy) texReason = @"Texture collector returned no bounded hierarchy";
        }
#if MAC_CU_SWIFTUI_BRIDGE
        MArr *swiftHosts = [MArr array]; __block NSUInteger swiftBytes = 0, graphBytes = 0;
#include "swiftui-scheduling.h"
        MacCUSwiftUICaptureSchedule swiftSchedule{uptime()};
        if (q[@"inspectionScope"]) for (Dict *row in rows) {
            UIView *v = row[@"view"]; if (![MacCUSwiftUIBridge accepts:v]) continue;
            Str *tok = [tokens objectForKey:v];
            MDict *host = MD((@{@"hostingNodeID": tok, @"sceneID": records[tok][@"sceneID"], @"captureID": q[@"newCaptureID"], @"graphStatus": @"notCalled",
                @"rendering": MD((@{@"status": @"unavailable", @"drawHierarchyReturned": nilV, @"reason": @"notCalled"}))}));
            if (swiftHosts.count >= 64) { swiftHosts = nil; break; }
            [swiftHosts addObject:host]; __block CGRect b = CGRectZero; __block CGFloat sc = 0;
            swiftSchedule.capture(host, ^double { return uptime(); }, ^BOOL { return operationCancelled(); },
                ^Str * {
                    b = v.bounds; sc = v.window.screen.scale; double w = ceil(b.size.width * sc), h = ceil(b.size.height * sc);
                    return (!texOK || !isfinite(w) || !isfinite(h) || w <= 0 || h <= 0 || w > 4096 || h > 4096) ? @"image preflight budget" : nil;
                }, ^{
                    MDict *r = host[@"rendering"]; UIGraphicsBeginImageContextWithOptions(b.size, NO, sc);
                    @try {
                        BOOL drawn = [v drawViewHierarchyInRect:(CGRect){CGPointZero, b.size} afterScreenUpdates:NO]; r[@"drawHierarchyReturned"] = @(drawn);
                        NSData *png = drawn ? UIImagePNGRepresentation(UIGraphicsGetImageFromCurrentImageContext()) : nil;
                        if (png && png.length <= 2097152 && swiftBytes + ((png.length + 2) / 3) * 4 <= 8388608) {
                            Str *enc = [png base64EncodedStringWithOptions:0]; swiftBytes += enc.length;
                            [r addEntriesFromDictionary:@{@"status": @"available", @"reason": nilV, @"data": enc, @"pointWidth": @(b.size.width), @"pointHeight": @(b.size.height)}];
                        } else { r[@"status"] = png ? @"overbudget" : @"error"; r[@"reason"] = @"draw/PNG unavailable or budget exceeded"; }
                    } @finally { UIGraphicsEndImageContext(); }
                }, ^{
                    NSData *raw = [MacCUSwiftUIBridge graph:v]; host[@"graphStatus"] = raw ? @"returned" : @"nil";
                    if (raw) {
                        NSUInteger encLen = ((raw.length + 2) / 3) * 4;
                        if (graphBytes >= 4194304 || raw.length > (4194304 - graphBytes) * 3 / 4 || encLen > 4194304 - graphBytes || encLen > 8388608 - swiftBytes)
                            host[@"graphStatus"] = @"overbudget";
                        else { Str *enc = [raw base64EncodedStringWithOptions:0]; graphBytes += enc.length; swiftBytes += enc.length; host[@"graphBase64"] = enc; }
                    }
                });
        }
        if (q[@"inspectionScope"]) {
            if (!swiftHosts) return reject(@"capacityExceeded", @"swiftUIHostListBudget");
            out[@"inspectionScope"] = q[@"inspectionScope"]; out[@"swiftUIRaw"] = swiftHosts;
            NSData *combined = [NSJSONSerialization dataWithJSONObject:@[hierarchy ?: @{}, swiftHosts] options:0 error:NULL];
            if (!combined || combined.length > 12582912) { hierarchy = nil; texReason = @"Combined capture response budget"; }
        }
#endif
        NSArray *fresh = graph(); BOOL stable = fresh && len(fresh) == len(rows);
        for (Dict *row in fresh) {
            UIView *v = row[@"view"]; Str *tok = [tokens objectForKey:v]; Dict *rec = tok ? records[tok] : nil, *sn = tok ? snaps[tok] : nil;
            id par = row[@"parent"] == nilV ? nilV : [tokens objectForKey:row[@"parent"]];
            if (!rec || !eq(rec[@"parentToken"], par) || [map objectForKey:rec[@"windowToken"]] != row[@"window"]
                || !eq(rec[@"sceneID"], sceneIDFor(row[@"window"])) || !eq(rec[@"className"], NSStringFromClass([v class]))
                || !eq(sn[@"hidden"], @([v isHidden])) || !eq(sn[@"alpha"], @([v alpha]))) stable = NO;
        }
        if (!stable || assoc() != reg) return reject(@"conflict", @"captureGraphChanged");
        [reg addEntriesFromDictionary:@{@"map": map, @"nodes": records, @"expiresAt": q[@"expiresAt"], @"expiresUptime": @(uptime() + 120), @"registryState": @"active"}];
        if (hierarchy) { out[@"hierarchy"] = hierarchy; out[@"textureJoins"] = joins; }
        [out addEntriesFromDictionary:@{@"editableNodes": nodes, @"status": @"success", @"reasonCode": @"captured", @"mutationOutcome": @"notApplicable", @"needsRefresh": @NO,
            @"captureTime": [[[[NSISO8601DateFormatter alloc] init] autorelease] stringFromDate:[NSDate date]], @"captureIntervalUnixSeconds": @[@(started), @(unixNow())],
            @"textureCapture": @{@"status": hierarchy ? @"collected" : @"unavailable", @"reason": hierarchy ? nilV : texReason,
                @"sameOperationIdentity": @YES, @"estimatedImageBytes": @(estBytes), @"viewCount": @(len(rows))},
            @"editing": @{@"inspectionID": q[@"inspectionID"], @"ownerID": q[@"ownerID"], @"targetEpoch": q[@"targetEpoch"], @"expiresAt": q[@"expiresAt"], @"registryState": @"active"}}];
        return;
    }
    NSMapTable *map = keep(reg[@"map"]);
    if (!isKind(map, [NSMapTable class]) || !isKind(reg[@"nodes"], [Dict class]) || !isKind(reg[@"undo"], [MDict class]) || !isKind(reg[@"revisions"], [MDict class]))
        return reject(@"keyCollision", @"invalidCapturePayload");
    MDict *undoMap = reg[@"undo"], *revs = reg[@"revisions"]; MArr *undoOrder = reg[@"undoOrder"];
    if (isRev) {
        Dict *u = keep(undoMap[q[@"undoToken"]]); if (!u || !eq(u, q[@"undoReceipt"])) return reject(@"undoConflict", @"missingUndoReceipt");
        for (Str *f in @[@"nodeToken", @"property", @"expectedParentToken", @"expectedWindowToken", @"expectedClass"]) q[f] = u[f];
        q[@"expectedValue"] = u[@"applied"]; q[@"value"] = u[@"before"];
        if (!eq(revs[[q[@"nodeToken"] stringByAppendingString:q[@"property"]]], u[@"revision"])) return reject(@"undoConflict", @"supersededRevision");
    }
    Str *tok = q[@"nodeToken"], *prop = q[@"property"]; id expPar = q[@"expectedParentToken"], expWin = q[@"expectedWindowToken"], expCls = q[@"expectedClass"];
    Dict *rec = ((Dict *)reg[@"nodes"])[tok];
    if (!rec || !eq(rec[@"parentToken"], expPar) || !eq(rec[@"windowToken"], expWin) || !eq(rec[@"className"], expCls)) return reject(@"conflict", @"captureIdentityMismatch");
    UIView *v = keep([map objectForKey:tok]); UIWindow *win = keep([map objectForKey:expWin]);
    UIView *par = expPar == nilV ? nil : keep([map objectForKey:expPar]);
    if (!v || !win || (expPar != nilV && !par)) return reject(@"conflict", @"weakNil");
    auto stillBound = [&]() -> BOOL {
        return assoc() == reg && [map objectForKey:tok] == v && [v superview] == par && (v == win || [v window] == win) && eq(NSStringFromClass([v class]), expCls);
    };
    auto identity = [&]() -> BOOL {
        if (!stillBound() || !eq(reg[@"registryState"], @"active") || !eq(reg[@"captureID"], q[@"captureID"]) || !eq(reg[@"epoch"], q[@"targetEpoch"])
            || [map objectForKey:expWin] != win || (par && [map objectForKey:expPar] != par)) return NO;
        NSArray *rows = graph(); if (!rows) return NO;
        NSUInteger found = 0;
        for (Dict *r in rows) if (r[@"view"] == v && r[@"window"] == win && (par ? r[@"parent"] == par : r[@"parent"] == nilV)) found++;
        return found == 1 && stillBound();
    };
    if (!identity()) return reject(@"conflict", @"staleGraph");
    BOOL isHidden = eq(prop, @"hidden"); auto readVal = [&]() -> NSNumber * { return isHidden ? @([v isHidden]) : @([v alpha]); };
    NSNumber *before = readVal(); [out addEntriesFromDictionary:@{@"nodeToken": tok, @"property": prop, @"before": before, @"requested": q[@"value"]}];
    if (!eq(before, q[@"expectedValue"])) { reject(@"conflict", @"expectedValueChanged"); out[@"observed"] = before; return; }
    if (!identity()) return reject(@"conflict", @"getterChangedIdentity");
    if (eq(before, q[@"value"])) {
        [out addEntriesFromDictionary:@{@"status": @"noChange", @"reasonCode": @"alreadyEqual", @"observed": before, @"needsRefresh": @NO, @"postcondition": @"matched"}];
        return;
    }
    if (operationCancelled()) return reject(@"failed", @"cancelledBeforeEntry");
    ops[op][@"phase"] = @"setterEntering"; [out addEntriesFromDictionary:@{@"phase": @"setterEntering", @"setterEntered": @YES, @"mutationOutcome": @"uncertain"}];
    entered = YES; operationEntering();
    if (isHidden) [v setHidden:[q[@"value"] boolValue]]; else [v setAlpha:[q[@"value"] doubleValue]];
    if (operationCancelled()) { reject(@"outcomeUncertain", @"cancelledAfterEntry"); out[@"mutationOutcome"] = @"enteredUnverified"; return; }
    NSNumber *observed = readVal(); out[@"observed"] = observed;
    if (!identity() || !eq(observed, q[@"value"])) { reject(@"outcomeUncertain", @"readbackOrIdentityMismatch"); out[@"postcondition"] = @"mismatched"; return; }
    observed = readVal(); out[@"observed"] = observed;
    if (!eq(observed, q[@"value"]) || [v superview] != par || (v != win && [v window] != win) || assoc() != reg)
        return reject(@"outcomeUncertain", @"finalReadbackOrIdentityMismatch");
    revs[[tok stringByAppendingString:prop]] = q[@"sequence"];
    for (Str *oldTok in (NSArray *)[[[undoMap allKeys] copy] autorelease]) {
        Dict *u = undoMap[oldTok];
        if (eq(u[@"nodeToken"], tok) && eq(u[@"property"], prop)) { [undoMap removeObjectForKey:oldTok]; [undoOrder removeObject:oldTok]; }
    }
    if (!isRev) {
        Str *uTok = [[NSUUID UUID] UUIDString];
        Dict *u = @{@"nodeToken": tok, @"property": prop, @"before": before, @"applied": observed, @"revision": q[@"sequence"],
            @"expectedParentToken": expPar, @"expectedWindowToken": expWin, @"expectedClass": expCls};
        undoMap[uTok] = u; [undoOrder addObject:uTok]; evict(undoMap, undoOrder, 256); out[@"undoToken"] = uTok; out[@"undoReceipt"] = u;
    }
    [out addEntriesFromDictionary:@{@"propertyRevision": q[@"sequence"], @"status": @"success", @"reasonCode": @"readbackMatched",
        @"mutationOutcome": @"appliedObserved", @"phase": @"readback", @"needsRefresh": @NO, @"postcondition": @"matched"}];
};
#if defined(OBJC_ZEROCOST_EXCEPTIONS)
@try { body(); } @catch (NSException *exception) {
    reject(entered ? @"outcomeUncertain" : @"failed", @"objectiveCException"); out[@"mutationOutcome"] = entered ? @"uncertain" : @"notEntered";
    out[@"exceptionName"] = [[exception name] substringToIndex:MIN((NSUInteger)256, (NSUInteger)[[exception name] length])];
}
#else
body();
#endif
if (reserved && assoc() == reg) {
    if ([out[@"needsRefresh"] boolValue] && !eq(kind, @"release")) { reg[@"registryState"] = @"quarantined"; [reg removeObjectsForKeys:@[@"undo", @"undoOrder"]]; }
    ((MDict *)reg[@"operations"])[op][@"phase"] = @"finished";
    MDict *cached = [[out mutableCopy] autorelease]; [cached removeObjectsForKeys:@[@"editableNodes", @"hierarchy", @"textureJoins", @"editing"]];
    if (eq(kind, @"capture") && eq(out[@"status"], @"success"))
        [cached addEntriesFromDictionary:@{@"status": @"resultUnavailable", @"reasonCode": @"capturePayloadNotCached", @"needsRefresh": @YES}];
    ((MDict *)reg[@"results"])[op] = cached; [(MArr *)reg[@"resultOrder"] addObject:op]; evict(reg[@"results"], reg[@"resultOrder"], 256); reg[@"busy"] = @NO;
}
#undef MD
