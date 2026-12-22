// ShortLimiter : anciennes vidéos commencées, reprises du fil « Abonnements » de YouTube.
// L'app YouTube envoie son jeton de connexion avec ses requêtes : on le relève (en mémoire seulement) pour lire, avec
// le même compte, le fil Abonnements. YouTube y indique pour chaque vidéo la part déjà regardée (barre rouge) : les
// vidéos entamées et pas finies sont ajoutées à « Finir ». Les suivantes, elles, sont relevées pendant la lecture.
#import "SL.h"
#import <objc/runtime.h>

static NSString *gYTToken;
static BOOL gImporting;
static NSString *const SLImportDoneKey = @"ShortLimiter.importSubsDone";

#pragma mark - Jeton de connexion de l'app

static void SLSeeAuth(NSURLRequest *r, NSString *field, NSString *value) {
    if (![field isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) return;
    if ([field caseInsensitiveCompare:@"Authorization"] != NSOrderedSame || ![value hasPrefix:@"Bearer "]) return;
    NSString *host = r.URL.host.lowercaseString ?: @"";
    if (host.length && ![host containsString:@"youtube"] && ![host containsString:@"googleapis"]) return;
    NSString *tok = [value substringFromIndex:7];
    if (tok.length < 20 || [tok isEqualToString:gYTToken]) return;
    BOOL first = gYTToken == nil;
    gYTToken = tok;
    if (first) {
        [SLCore.shared log:[NSString stringWithFormat:@"Finir : connexion YouTube trouvée (%@)", host.length ? host : @"?"]];
        // Première fois : on reprend tout de suite les anciennes vidéos des abonnements
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SLImportSubscriptions(NO, nil);
        });
    }
}

void SLImportInstall(void) {
    static BOOL done;
    if (done) return;
    done = YES;
    Class c = NSMutableURLRequest.class;
    SEL sels[] = {@selector(setValue:forHTTPHeaderField:), @selector(addValue:forHTTPHeaderField:)};
    for (int i = 0; i < 2; i++) {
        SEL sel = sels[i];
        Method m = class_getInstanceMethod(c, sel);
        if (!m) continue;
        void (*orig)(id, SEL, NSString *, NSString *) = (void *)method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(NSMutableURLRequest *self, NSString *value, NSString *field) {
            orig(self, sel, value, field);
            SLSeeAuth(self, field, value);
        }));
    }
    Method m = class_getInstanceMethod(c, @selector(setAllHTTPHeaderFields:));
    if (m) {
        void (*orig)(id, SEL, NSDictionary *) = (void *)method_getImplementation(m);
        method_setImplementation(m, imp_implementationWithBlock(^(NSMutableURLRequest *self, NSDictionary *all) {
            orig(self, @selector(setAllHTTPHeaderFields:), all);
            for (id k in all) SLSeeAuth(self, k, all[k]);
        }));
    }
    Method cm = class_getInstanceMethod(NSURLSessionConfiguration.class, @selector(setHTTPAdditionalHeaders:));
    if (cm) {
        void (*orig)(id, SEL, NSDictionary *) = (void *)method_getImplementation(cm);
        method_setImplementation(cm, imp_implementationWithBlock(^(id self, NSDictionary *all) {
            orig(self, @selector(setHTTPAdditionalHeaders:), all);
            for (id k in all) SLSeeAuth(nil, k, all[k]);
        }));
    }
}

#pragma mark - Lecture du fil Abonnements

static NSString *SLText(id o) {
    if ([o isKindOfClass:NSString.class]) return o;
    if (![o isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *d = o;
    if ([d[@"simpleText"] isKindOfClass:NSString.class]) return d[@"simpleText"];
    if ([d[@"content"] isKindOfClass:NSString.class]) return d[@"content"];
    if ([d[@"text"] isKindOfClass:NSString.class]) return d[@"text"];
    if ([d[@"runs"] isKindOfClass:NSArray.class]) {
        NSMutableString *s = [NSMutableString string];
        for (NSDictionary *r in d[@"runs"]) if ([r isKindOfClass:NSDictionary.class] && [r[@"text"] isKindOfClass:NSString.class]) [s appendString:r[@"text"]];
        return s.length ? s : nil;
    }
    return nil;
}

/// « 12:34 » ou « 1:02:03 » → secondes
static double SLParseClock(NSString *s) {
    NSArray *p = [s componentsSeparatedByString:@":"];
    if (p.count < 2 || p.count > 3) return 0;
    double t = 0;
    for (NSString *x in p) {
        NSString *y = [x stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (!y.length || [y rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) return 0;
        t = t * 60 + y.doubleValue;
    }
    return t;
}

/// Cherche dans une vidéo du fil : la part regardée, la durée, le titre et la chaîne (formats variés de YouTube).
static void SLScanVideo(id o, double *percent, double *duration, NSString **title, NSString **channel, int depth) {
    if (depth > 14) return;
    if ([o isKindOfClass:NSArray.class]) {
        for (id x in o) SLScanVideo(x, percent, duration, title, channel, depth + 1);
        return;
    }
    if (![o isKindOfClass:NSDictionary.class]) return;
    NSDictionary *d = o;
    for (NSString *k in @[@"percentDurationWatched", @"startPercent", @"percentWatched"]) {
        if ([d[k] isKindOfClass:NSNumber.class] && *percent < 0) *percent = [d[k] doubleValue];
    }
    if (*duration <= 0 && [d[@"lengthSeconds"] respondsToSelector:@selector(doubleValue)]) *duration = [d[@"lengthSeconds"] doubleValue];
    if (*duration <= 0) {
        for (NSString *k in @[@"lengthText", @"text", @"simpleText", @"content"]) {
            NSString *s = SLText(d[k]);
            double c = s ? SLParseClock(s) : 0;
            if (c > 0) { *duration = c; break; }
        }
    }
    if (!*title) {
        NSString *t = SLText(d[@"title"]) ?: SLText(d[@"headline"]);
        if (t.length > 1) *title = t;
    }
    if (!*channel) {
        NSString *c = SLText(d[@"shortBylineText"]) ?: SLText(d[@"ownerText"]) ?: SLText(d[@"longBylineText"]);
        if (c.length) *channel = c;
    }
    for (id k in d) {
        id v = d[k];
        if ([v isKindOfClass:NSDictionary.class] || [v isKindOfClass:NSArray.class]) SLScanVideo(v, percent, duration, title, channel, depth + 1);
    }
}

/// Parcourt la réponse : chaque bloc qui a un identifiant de vidéo est une vidéo du fil.
static void SLWalk(id o, NSMutableArray *videos, NSMutableArray *conts, int depth) {
    if (depth > 40) return;
    if ([o isKindOfClass:NSArray.class]) {
        for (id x in o) SLWalk(x, videos, conts, depth + 1);
        return;
    }
    if (![o isKindOfClass:NSDictionary.class]) return;
    NSDictionary *d = o;
    NSString *vid = [d[@"videoId"] isKindOfClass:NSString.class] ? d[@"videoId"] :
                    ([d[@"contentId"] isKindOfClass:NSString.class] && [d[@"contentId"] length] == 11 ? d[@"contentId"] : nil);
    if (vid.length == 11 && (d[@"thumbnailOverlays"] || d[@"title"] || d[@"contentImage"] || d[@"metadata"])) {
        double percent = -1, duration = 0;
        NSString *title = nil, *channel = nil;
        SLScanVideo(d, &percent, &duration, &title, &channel, 0);
        [videos addObject:@{@"id": vid, @"p": @(percent), @"d": @(duration), @"ti": title ?: @"", @"ch": channel ?: @""}];
        return;
    }
    NSDictionary *cc = d[@"continuationCommand"];
    if ([cc isKindOfClass:NSDictionary.class] && [cc[@"token"] isKindOfClass:NSString.class]) [conts addObject:cc[@"token"]];
    NSDictionary *nc = d[@"nextContinuationData"];
    if ([nc isKindOfClass:NSDictionary.class] && [nc[@"continuation"] isKindOfClass:NSString.class]) [conts addObject:nc[@"continuation"]];
    for (id k in d) {
        id v = d[k];
        if ([v isKindOfClass:NSDictionary.class] || [v isKindOfClass:NSArray.class]) SLWalk(v, videos, conts, depth + 1);
    }
}

static NSString *SLAppVersion(void) {
    NSString *v = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    return v.length ? v : @"19.49.7";
}

static void SLBrowse(NSDictionary *extra, void (^done)(NSDictionary *json, NSInteger status)) {
    NSString *ver = SLAppVersion();
    NSMutableDictionary *body = [@{@"context": @{@"client": @{
        @"clientName": @"IOS", @"clientVersion": ver, @"deviceMake": @"Apple", @"deviceModel": @"iPhone16,2",
        @"osName": @"iPhone", @"osVersion": UIDevice.currentDevice.systemVersion ?: @"18.0", @"hl": @"fr", @"gl": @"FR"}}} mutableCopy];
    [body addEntriesFromDictionary:extra];
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://youtubei.googleapis.com/youtubei/v1/browse?prettyPrint=false"]];
    r.HTTPMethod = @"POST";
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [r setValue:[@"Bearer " stringByAppendingString:gYTToken] forHTTPHeaderField:@"Authorization"];
    [r setValue:@"5" forHTTPHeaderField:@"X-Youtube-Client-Name"];
    [r setValue:ver forHTTPHeaderField:@"X-Youtube-Client-Version"];
    [r setValue:[NSString stringWithFormat:@"com.google.ios.youtube/%@ (iPhone16,2; U; CPU iOS 18_0 like Mac OS X)", ver] forHTTPHeaderField:@"User-Agent"];
    r.timeoutInterval = 25;
    [[NSURLSession.sharedSession dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        NSInteger st = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : -1;
        id json = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (st != 200 && d.length) {
            NSString *txt = [[NSString alloc] initWithData:[d subdataWithRange:NSMakeRange(0, MIN(300, d.length))] encoding:NSUTF8StringEncoding];
            [SLCore.shared log:[NSString stringWithFormat:@"Finir : réponse de YouTube %ld : %@", (long)st, txt ?: @"?"]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ done([json isKindOfClass:NSDictionary.class] ? json : nil, st); });
    }] resume];
}

void SLImportSubscriptions(BOOL force, void (^done)(NSUInteger added, NSString *status)) {
    NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
    if (gImporting) { if (done) done(0, @"Récupération déjà en cours…"); return; }
    if (!force && [u boolForKey:SLImportDoneKey]) { if (done) done(0, nil); return; }
    if (!gYTToken) {
        if (done) done(0, @"Connexion YouTube pas encore trouvée : ouvre l'accueil ou les abonnements, puis réessaie.");
        return;
    }
    gImporting = YES;
    __block NSUInteger added = 0, seen = 0, started = 0;
    __block int pages = 0;
    __block void (^page)(NSDictionary *) = nil;
    double now = NSDate.date.timeIntervalSince1970;
    page = ^(NSDictionary *extra) {
        SLBrowse(extra, ^(NSDictionary *json, NSInteger st) {
            if (!json) {
                gImporting = NO;
                NSString *msg = [NSString stringWithFormat:@"YouTube a refusé la lecture du fil Abonnements (code %ld).", (long)st];
                [SLCore.shared log:[@"Finir : " stringByAppendingString:msg]];
                if (done) done(added, msg);
                page = nil;
                return;
            }
            NSMutableArray *videos = [NSMutableArray array], *conts = [NSMutableArray array];
            SLWalk(json, videos, conts, 0);
            if (pages == 0 && !videos.count) {
                // Format inconnu : réponse gardée pour l'analyser
                NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
                [[NSJSONSerialization dataWithJSONObject:json options:0 error:nil] writeToFile:[docs stringByAppendingPathComponent:@"ShortLimiter-abonnements.json"] atomically:YES];
            }
            for (NSDictionary *v in videos) {
                seen++;
                double p = [v[@"p"] doubleValue], dur = [v[@"d"] doubleValue];
                if (p <= 0) continue;
                started++;
                // Plus le fil descend, plus la vidéo est ancienne : on garde l'ordre du fil
                if (SLResumeAddOld(v[@"id"], dur * p / 100.0, dur, v[@"ti"], v[@"ch"], now - 3600 - (double)seen * 60)) added++;
            }
            pages++;
            if (conts.count && pages < 8) {
                page(@{@"continuation": conts.lastObject});
                return;
            }
            gImporting = NO;
            [u setBool:YES forKey:SLImportDoneKey];
            SLResumeFlush();
            NSString *msg = [NSString stringWithFormat:@"%lu vidéo(s) des abonnements lues, %lu commencée(s), %lu ajoutée(s) à Finir",
                             (unsigned long)seen, (unsigned long)started, (unsigned long)added];
            [SLCore.shared log:[@"Finir : " stringByAppendingString:msg]];
            if (done) done(added, msg);
            page = nil;
        });
    };
    page(@{@"browseId": @"FEsubscriptions"});
}
