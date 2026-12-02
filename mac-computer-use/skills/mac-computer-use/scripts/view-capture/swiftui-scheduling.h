// Included at capture scope by operation.inc and by the Foundation-only policy test.
struct MacCUSwiftUICaptureSchedule {
    double started; unsigned hosts = 0;
    void capture(NSMutableDictionary *host, double (^clock)(void), BOOL (^cancelled)(void),
                 NSString *(^renderPreflight)(void), void (^render)(void), void (^graph)(void)) {
        NSMutableDictionary *rendering = host[@"rendering"];
        auto refusal = [&]() -> NSString * {
            return cancelled() ? @"cancelled" : (clock() - started >= 2 ? @"shared start budget expired" : nil);
        };
        if (NSString *d = ++hosts > 8 ? @"aggregate host budget" : refusal()) {
            host[@"graphStatus"] = rendering[@"status"] = @"overbudget";
            host[@"reason"] = rendering[@"reason"] = d; return;
        }
        auto run = [&](NSMutableDictionary *d, NSString *sk, NSString *bk, NSString *ik, NSString *dk,
                       NSString *err, NSString *(^pre)(void), void (^work)(void)) {
            NSString *reason = refusal();
            if (!reason && pre) {
                @try { reason = pre(); }
                @catch (NSException *) { d[sk] = @"error"; d[@"reason"] = @"SwiftUI rendering preflight exception"; return; }
                if (!reason) reason = refusal();
            }
            if (reason) { d[sk] = @"overbudget"; d[@"reason"] = reason; return; }
            double begin = clock(); d[bk] = @YES;
            @try { work(); }
            @catch (NSException *) { d[sk] = @"error"; d[@"reason"] = err; [d removeObjectForKey:dk]; }
            @finally { d[ik] = @[@(begin), @(clock())]; }
        };
        run(rendering, @"status", @"callBegan", @"interval", @"data", @"SwiftUI rendering exception", renderPreflight, render);
        run(host, @"graphStatus", @"graphCallBegan", @"graphInterval", @"graphBase64", @"SwiftUI graph exception", nil, graph);
    }
};
