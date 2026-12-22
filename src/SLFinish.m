// ShortLimiter : onglet « Finir » dans la barre du bas de YouTube, juste avant « Abonnements ».
// Il montre, comme l'accueil (grande miniature, titre, chaîne), les vidéos commencées et pas finies, gardées par la
// reprise des vidéos (SLResume.m). Toucher une vidéo l'ouvre dans YouTube, qui repart là où on s'était arrêté.
#import "SL.h"
#import <objc/runtime.h>
#import <objc/message.h>

static const NSInteger SLFinishTag = 0x51F1;
static char SLBarTapKey;

@class SLFinishItem;
static __weak SLFinishItem *gItem;
static UIView *gOverlay;
static UITableView *gTable;
static UILabel *gCount;
static NSArray<NSDictionary *> *gItems;
static NSCache *gThumbs;
static NSMutableSet *gAsked;

#pragma mark - Couleurs (thème clair ou sombre de YouTube)

static UIColor *SLDyn(uint32_t dark, uint32_t light) {
    return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *t) {
        uint32_t c = t.userInterfaceStyle == UIUserInterfaceStyleDark ? dark : light;
        return [UIColor colorWithRed:((c >> 16) & 0xFF) / 255.0 green:((c >> 8) & 0xFF) / 255.0 blue:(c & 0xFF) / 255.0 alpha:1];
    }];
}
#define SL_BG    SLDyn(0x0F0F0F, 0xFFFFFF)
#define SL_TEXT  SLDyn(0xF1F1F1, 0x0F0F0F)
#define SL_SUB   SLDyn(0xAAAAAA, 0x606060)
#define SL_TRACK SLDyn(0x717171, 0xCCCCCC)

static NSString *SLClockF(double t) {
    long s = lround(t);
    return s >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", s / 3600, (s / 60) % 60, s % 60]
                     : [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
}

static NSString *SLAgo(double at) {
    double d = NSDate.date.timeIntervalSince1970 - at;
    if (d < 3600) return [NSString stringWithFormat:@"il y a %ld min", MAX(1L, lround(d / 60))];
    if (d < 86400) return [NSString stringWithFormat:@"il y a %ld h", lround(d / 3600)];
    long days = lround(d / 86400);
    return days == 1 ? @"hier" : [NSString stringWithFormat:@"il y a %ld jours", days];
}

#pragma mark - Bouton de l'onglet

@interface SLFinishItem : UIControl
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic) BOOL on;
@property (nonatomic) CGRect refIcon, refLabel; // positions copiées sur un vrai onglet
@end

@implementation SLFinishItem
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.tag = SLFinishTag;
        _icon = [UIImageView new];
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        _label = [UILabel new];
        _label.text = @"Finir";
        _label.textAlignment = NSTextAlignmentCenter;
        _label.font = [UIFont systemFontOfSize:10 weight:UIFontWeightRegular];
        _icon.userInteractionEnabled = _label.userInteractionEnabled = NO;
        [self addSubview:_icon];
        [self addSubview:_label];
        self.on = NO;
        self.accessibilityLabel = @"Finir";
    }
    return self;
}

- (void)setOn:(BOOL)on {
    _on = on;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:21 weight:UIImageSymbolWeightRegular];
    _icon.image = [UIImage systemImageNamed:on ? @"play.circle.fill" : @"play.circle" withConfiguration:cfg];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    if (!CGRectIsEmpty(self.refIcon)) {
        CGRect r = self.refIcon;
        self.icon.frame = CGRectMake((w - r.size.width) / 2, r.origin.y, r.size.width, r.size.height);
    } else {
        self.icon.frame = CGRectMake((w - 26) / 2, h / 2 - 20, 26, 26);
    }
    if (!CGRectIsEmpty(self.refLabel)) {
        CGRect r = self.refLabel;
        self.label.frame = CGRectMake(0, r.origin.y, w, r.size.height);
    } else {
        self.label.frame = CGRectMake(0, CGRectGetMaxY(self.icon.frame) + 2, w, 14);
    }
}
@end

#pragma mark - Fil des vidéos à finir

@interface SLFinishCell : UITableViewCell
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UIView *track, *fill;
@property (nonatomic, strong) UILabel *badge, *title, *meta;
@property (nonatomic) double progress;
@property (nonatomic, copy) NSString *vid;
@end

@implementation SLFinishCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if ((self = [super initWithStyle:style reuseIdentifier:rid])) {
        self.backgroundColor = SL_BG;
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _thumb = [UIImageView new];
        _thumb.contentMode = UIViewContentModeScaleAspectFill;
        _thumb.clipsToBounds = YES;
        _thumb.backgroundColor = SL_TRACK;
        _track = [UIView new];
        _track.backgroundColor = [UIColor colorWithWhite:0.6 alpha:0.6];
        _fill = [UIView new];
        _fill.backgroundColor = [UIColor colorWithRed:1 green:0 blue:0 alpha:1];
        _badge = [UILabel new];
        _badge.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _badge.textColor = UIColor.whiteColor;
        _badge.backgroundColor = [UIColor colorWithWhite:0 alpha:0.8];
        _badge.textAlignment = NSTextAlignmentCenter;
        _badge.layer.cornerRadius = 4;
        _badge.clipsToBounds = YES;
        _title = [UILabel new];
        _title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        _title.textColor = SL_TEXT;
        _title.numberOfLines = 2;
        _meta = [UILabel new];
        _meta.font = [UIFont systemFontOfSize:12];
        _meta.textColor = SL_SUB;
        _meta.numberOfLines = 1;
        for (UIView *v in @[_thumb, _track, _fill, _badge, _title, _meta]) [self.contentView addSubview:v];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    CGFloat th = floor(w * 9 / 16);
    _thumb.frame = CGRectMake(0, 0, w, th);
    _track.frame = CGRectMake(0, th - 4, w, 4);
    _fill.frame = CGRectMake(0, th - 4, w * MAX(0.02, MIN(1, _progress)), 4);
    [_badge sizeToFit];
    CGSize b = _badge.bounds.size;
    _badge.frame = CGRectMake(w - b.width - 18, th - b.height - 14, b.width + 8, b.height + 2);
    _title.frame = CGRectMake(12, th + 10, w - 24, 40);
    [_title sizeToFit];
    CGRect tf = _title.frame;
    tf.size.width = MIN(tf.size.width, w - 24);
    _title.frame = tf;
    _meta.frame = CGRectMake(12, CGRectGetMaxY(tf) + 3, w - 24, 16);
}
@end

static void SLLoadThumb(SLFinishCell *cell, NSString *vid) {
    if (!gThumbs) gThumbs = [NSCache new];
    UIImage *img = [gThumbs objectForKey:vid];
    cell.thumb.image = img;
    if (img) return;
    NSArray *urls = @[[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hq720.jpg", vid],
                      [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", vid]];
    __block void (^next)(NSUInteger) = nil;
    next = ^(NSUInteger i) {
        if (i >= urls.count) { next = nil; return; }
        [[NSURLSession.sharedSession dataTaskWithURL:[NSURL URLWithString:urls[i]] completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            NSInteger st = [r isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)r).statusCode : 0;
            UIImage *im = (st == 200 && d) ? [UIImage imageWithData:d] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!im) { if (next) next(i + 1); return; }
                [gThumbs setObject:im forKey:vid];
                if ([cell.vid isEqualToString:vid]) cell.thumb.image = im;
                next = nil;
            });
        }] resume];
    };
    next(0);
}

/// Titre et chaîne d'une vidéo (aperçu public de YouTube), gardés avec la position.
static void SLAskMeta(NSString *vid) {
    if (!gAsked) gAsked = [NSMutableSet set];
    if ([gAsked containsObject:vid]) return;
    [gAsked addObject:vid];
    NSString *u = [NSString stringWithFormat:@"https://www.youtube.com/oembed?format=json&url=https%%3A%%2F%%2Fwww.youtube.com%%2Fwatch%%3Fv%%3D%@", vid];
    [[NSURLSession.sharedSession dataTaskWithURL:[NSURL URLWithString:u] completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSDictionary *j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (![j isKindOfClass:NSDictionary.class]) return;
        NSString *title = [j[@"title"] isKindOfClass:NSString.class] ? j[@"title"] : nil;
        NSString *ch = [j[@"author_name"] isKindOfClass:NSString.class] ? j[@"author_name"] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            SLResumeSetMeta(vid, title, ch);
            gItems = SLResumeEntries();
            [gTable reloadData];
        });
    }] resume];
}

#pragma mark - Ouvrir une vidéo dans YouTube

static void SLOpenVideo(NSString *vid) {
    UIApplication *app = UIApplication.sharedApplication;
    id<UIApplicationDelegate> d = app.delegate;
    BOOL ok = NO;
    NSString *how = @"aucun moyen";
    NSURL *scheme = [NSURL URLWithString:[NSString stringWithFormat:@"youtube://www.youtube.com/watch?v=%@", vid]];
    if ([d respondsToSelector:@selector(application:openURL:options:)]) {
        ok = [d application:app openURL:scheme options:@{}];
        how = @"lien youtube://";
    }
    if (!ok) {
        NSUserActivity *ua = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
        ua.webpageURL = [NSURL URLWithString:[@"https://www.youtube.com/watch?v=" stringByAppendingString:vid]];
        if ([d respondsToSelector:@selector(application:continueUserActivity:restorationHandler:)]) {
            ok = [d application:app continueUserActivity:ua restorationHandler:^(NSArray *objs) {}];
            how = @"lien universel (app)";
        }
        if (!ok) {
            for (UIScene *scene in app.connectedScenes) {
                id sd = scene.delegate;
                if ([sd respondsToSelector:@selector(scene:continueUserActivity:)]) {
                    [sd scene:scene continueUserActivity:ua];
                    ok = YES;
                    how = @"lien universel (scène)";
                    break;
                }
            }
        }
    }
    [SLCore.shared log:[NSString stringWithFormat:@"Finir : ouverture de %@ par %@ → %@", vid, how, ok ? @"ok" : @"refusée"]];
}

#pragma mark - Écran « Finir »

@interface SLFinishSource : NSObject <UITableViewDataSource, UITableViewDelegate, UIGestureRecognizerDelegate>
@end

static SLFinishSource *gSource;

@implementation SLFinishSource
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return MAX(1, (NSInteger)gItems.count); }

- (CGFloat)tableView:(UITableView *)t heightForRowAtIndexPath:(NSIndexPath *)ip {
    if (!gItems.count) return 200;
    return floor(t.bounds.size.width * 9 / 16) + 86;
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    if (!gItems.count) {
        UITableViewCell *c = [t dequeueReusableCellWithIdentifier:@"empty"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"empty"];
        c.backgroundColor = SL_BG;
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        c.textLabel.text = @"Aucune vidéo à finir";
        c.textLabel.textColor = SL_TEXT;
        c.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        c.detailTextLabel.text = @"Les vidéos commencées et pas finies apparaissent ici (pas les Shorts).";
        c.detailTextLabel.textColor = SL_SUB;
        c.detailTextLabel.numberOfLines = 0;
        return c;
    }
    SLFinishCell *c = [t dequeueReusableCellWithIdentifier:@"v"] ?: [[SLFinishCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"v"];
    NSDictionary *e = gItems[ip.row];
    NSString *vid = e[@"id"];
    double pos = [e[@"t"] doubleValue], dur = [e[@"d"] doubleValue];
    c.vid = vid;
    c.progress = dur > 0 ? pos / dur : 0;
    c.badge.text = dur > 0 ? SLClockF(dur) : @"";
    c.badge.hidden = dur <= 0;
    c.title.text = [e[@"ti"] length] ? e[@"ti"] : @"Chargement…";
    NSMutableArray *parts = [NSMutableArray array];
    if ([e[@"ch"] length]) [parts addObject:e[@"ch"]];
    [parts addObject:[NSString stringWithFormat:@"reprendre à %@", SLClockF(pos)]];
    if (dur > pos) [parts addObject:[NSString stringWithFormat:@"%@ restantes", SLClockF(dur - pos)]];
    [parts addObject:SLAgo([e[@"at"] doubleValue])];
    c.meta.text = [parts componentsJoinedByString:@" · "];
    SLLoadThumb(c, vid);
    if (![e[@"ti"] length]) SLAskMeta(vid);
    [c setNeedsLayout];
    return c;
}

- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (!gItems.count) return;
    NSString *vid = gItems[ip.row][@"id"];
    SLFinishHide();
    SLOpenVideo(vid);
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)t trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    if (!gItems.count) return nil;
    NSString *vid = gItems[ip.row][@"id"];
    UIContextualAction *del = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleDestructive title:@"Retirer"
        handler:^(UIContextualAction *a, UIView *v, void (^done)(BOOL)) {
            SLResumeRemove(vid);
            gItems = SLResumeEntries();
            gCount.text = [NSString stringWithFormat:@"%lu", (unsigned long)gItems.count];
            [t reloadData];
            done(YES);
        }];
    return [UISwipeActionsConfiguration configurationWithActions:@[del]];
}

/// Relit le fil Abonnements pour y reprendre les vidéos commencées
- (void)syncTapped:(UIButton *)b {
    b.enabled = NO;
    SLImportSubscriptions(YES, ^(NSUInteger added, NSString *status) {
        b.enabled = YES;
        gItems = SLResumeEntries();
        gCount.text = [NSString stringWithFormat:@"%lu", (unsigned long)gItems.count];
        [gTable reloadData];
        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Abonnements" message:status ?: @"Terminé"
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
        UIViewController *top = gOverlay.window.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        [top presentViewController:a animated:YES completion:nil];
    });
}

- (void)otherTab {
    SLFinishHide();
}

/// Toucher un autre onglet ferme « Finir »
- (void)barTapped:(UITapGestureRecognizer *)g {
    SLFinishItem *item = gItem;
    if (item && CGRectContainsPoint(item.bounds, [g locationInView:item])) return;
    SLFinishHide();
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { return YES; }
@end

static UIWindow *SLAppWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (w.isKeyWindow && ![NSStringFromClass(w.class) hasPrefix:@"SL"]) return w;
        for (UIWindow *w in ((UIWindowScene *)scene).windows)
            if (!w.hidden && ![NSStringFromClass(w.class) hasPrefix:@"SL"]) return w;
    }
    return nil;
}

static void SLBuildOverlay(void) {
    gSource = [SLFinishSource new];
    gOverlay = [UIView new];
    gOverlay.backgroundColor = SL_BG;

    UIView *header = [UIView new];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    header.backgroundColor = SL_BG;
    [gOverlay addSubview:header];
    UILabel *title = [UILabel new];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"Finir";
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    title.textColor = SL_TEXT;
    [header addSubview:title];
    gCount = [UILabel new];
    gCount.translatesAutoresizingMaskIntoConstraints = NO;
    gCount.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    gCount.textColor = SL_SUB;
    [header addSubview:gCount];
    UIButton *sync = [UIButton buttonWithType:UIButtonTypeSystem];
    sync.translatesAutoresizingMaskIntoConstraints = NO;
    [sync setImage:[UIImage systemImageNamed:@"arrow.clockwise" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    sync.tintColor = SL_TEXT;
    sync.accessibilityLabel = @"Reprendre les vidéos commencées des abonnements";
    [sync addTarget:gSource action:@selector(syncTapped:) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:sync];
    [NSLayoutConstraint activateConstraints:@[
        [sync.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-8],
        [sync.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [sync.widthAnchor constraintEqualToConstant:44],
        [sync.heightAnchor constraintEqualToConstant:44],
    ]];

    gTable = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    gTable.translatesAutoresizingMaskIntoConstraints = NO;
    gTable.backgroundColor = SL_BG;
    gTable.separatorStyle = UITableViewCellSeparatorStyleNone;
    gTable.dataSource = gSource;
    gTable.delegate = gSource;
    [gTable registerClass:SLFinishCell.class forCellReuseIdentifier:@"v"];
    [gOverlay addSubview:gTable];

    UILayoutGuide *safe = gOverlay.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:gOverlay.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:gOverlay.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:52],
        [title.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:14],
        [title.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [gCount.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:8],
        [gCount.lastBaselineAnchor constraintEqualToAnchor:title.lastBaselineAnchor],
        [gTable.topAnchor constraintEqualToAnchor:header.bottomAnchor],
        [gTable.leadingAnchor constraintEqualToAnchor:gOverlay.leadingAnchor],
        [gTable.trailingAnchor constraintEqualToAnchor:gOverlay.trailingAnchor],
        [gTable.bottomAnchor constraintEqualToAnchor:gOverlay.bottomAnchor],
    ]];
}

static void SLFinishShow(void) {
    UIWindow *w = SLAppWindow();
    if (!w) return;
    SLResumeFlush();
    if (!gOverlay) SLBuildOverlay();
    // Au-dessus de l'app, mais la barre d'onglets du bas reste visible et utilisable
    CGFloat bottom = [SLCore.shared tabBarInset];
    gOverlay.frame = CGRectMake(0, 0, w.bounds.size.width, w.bounds.size.height - bottom);
    gOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    if (gOverlay.superview != w) [w addSubview:gOverlay];
    [w bringSubviewToFront:gOverlay];
    gOverlay.hidden = NO;
    gItems = SLResumeEntries();
    gCount.text = [NSString stringWithFormat:@"%lu", (unsigned long)gItems.count];
    [gTable reloadData];
    [gTable setContentOffset:CGPointZero animated:NO];
    gItem.on = YES;
    [SLCore.shared logOnce:@"finish-open" text:@"Finir : onglet ouvert"];
}

void SLFinishHide(void) {
    if (!gOverlay || gOverlay.hidden) return;
    gOverlay.hidden = YES;
    [gOverlay removeFromSuperview];
    gItem.on = NO;
}

#pragma mark - Ajout dans la barre du bas

static NSString *SLPivotId(UIView *item) {
    NSString *ident = nil;
    @try { ident = [[item valueForKey:@"renderer"] valueForKey:@"pivotIdentifier"]; } @catch (NSException *e) {}
    return [ident isKindOfClass:NSString.class] ? ident : nil;
}

static void SLFindItems(UIView *v, Class cls, NSMutableArray *out, int depth) {
    if (depth > 4) return;
    for (UIView *s in v.subviews) {
        if ([s isKindOfClass:cls]) [out addObject:s];
        else SLFindItems(s, cls, out, depth + 1);
    }
}

static void SLStyleFrom(SLFinishItem *mine, UIView *ref) {
    UILabel *label = nil;
    UIImageView *image = nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:ref];
    while (stack.count) {
        UIView *v = stack.lastObject; [stack removeLastObject];
        if (!label && [v isKindOfClass:UILabel.class] && [(UILabel *)v text].length) label = (UILabel *)v;
        if (!image && [v isKindOfClass:UIImageView.class] && v.bounds.size.width >= 14) image = (UIImageView *)v;
        [stack addObjectsFromArray:v.subviews];
    }
    if (label) {
        mine.label.font = label.font;
        mine.label.textColor = label.textColor;
        mine.refLabel = [label convertRect:label.bounds toView:ref];
    }
    if (image) {
        mine.icon.tintColor = image.tintColor ?: label.textColor;
        mine.refIcon = [image convertRect:image.bounds toView:ref];
    } else if (label) {
        mine.icon.tintColor = label.textColor;
    }
}

static __weak UIView *gBar;

static void SLLayoutBar(UIView *bar) {
    gBar = bar;
    if (!SLResumeEnabled()) { [[bar viewWithTag:SLFinishTag] removeFromSuperview]; return; }
    Class cls = NSClassFromString(@"YTPivotBarItemView");
    if (!cls) return;
    NSMutableArray<UIView *> *all = [NSMutableArray array];
    SLFindItems(bar, cls, all, 0);
    // Onglets réellement affichés seulement (YouTube garde parfois un onglet caché, comme « Créer »)
    NSMutableArray<UIView *> *items = [NSMutableArray array];
    for (UIView *v in all) if (!v.hidden && v.alpha > 0.01 && v.bounds.size.width > 4) [items addObject:v];
    if (items.count < 2) return;
    [items sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGFloat xa = [a convertRect:a.bounds toView:bar].origin.x, xb = [b convertRect:b.bounds toView:bar].origin.x;
        return xa < xb ? NSOrderedAscending : xa > xb ? NSOrderedDescending : NSOrderedSame;
    }];
    // Place : juste avant « Abonnements » (sinon après « Accueil »)
    NSUInteger at = 1;
    UIView *ref = items.lastObject;
    for (NSUInteger i = 0; i < items.count; i++) {
        NSString *ident = SLPivotId(items[i]);
        if ([ident isEqualToString:@"FEsubscriptions"]) { at = i; ref = items[i]; break; }
    }
    UIView *container = items.firstObject.superview;
    SLFinishItem *mine = (SLFinishItem *)[container viewWithTag:SLFinishTag];
    if (![mine isKindOfClass:SLFinishItem.class]) {
        mine = [SLFinishItem new];
        [mine addTarget:mine action:@selector(sl_tap) forControlEvents:UIControlEventTouchUpInside];
        gItem = mine;
        [SLCore.shared logOnce:@"finish-tab" text:[NSString stringWithFormat:@"Finir : onglet ajouté (%lu onglets, dans %@)",
                                                   (unsigned long)items.count, NSStringFromClass(container.class)]];
    }
    SLStyleFrom(mine, ref);
    // Toucher n'importe quel autre onglet ferme « Finir » (sur leurs propres boutons, plus sûr qu'un geste)
    if (!gSource) gSource = [SLFinishSource new];
    for (UIView *it in all) {
        NSMutableArray *stack = [NSMutableArray arrayWithObject:it];
        while (stack.count) {
            UIView *v = stack.lastObject; [stack removeLastObject];
            if ([v isKindOfClass:UIControl.class]) {
                UIControl *c = (UIControl *)v;
                if (![[c actionsForTarget:gSource forControlEvent:UIControlEventTouchDown] containsObject:@"otherTab"]) {
                    [c addTarget:gSource action:@selector(otherTab) forControlEvents:UIControlEventTouchDown];
                }
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    if ([container isKindOfClass:UIStackView.class]) {
        UIStackView *st = (UIStackView *)container;
        if (mine.superview != st) [st insertArrangedSubview:mine atIndex:MIN(at, st.arrangedSubviews.count)];
    } else {
        if (mine.superview != container) [container addSubview:mine];
        // Partage égal de la largeur entre les onglets affichés, « Finir » compris, sur la zone qu'ils occupaient
        CGFloat left = CGFLOAT_MAX, right = 0;
        for (UIView *v in items) { left = MIN(left, CGRectGetMinX(v.frame)); right = MAX(right, CGRectGetMaxX(v.frame)); }
        if (mine.superview == container && mine.frame.size.width > 0) {
            left = MIN(left, CGRectGetMinX(mine.frame));
            right = MAX(right, CGRectGetMaxX(mine.frame));
        }
        CGFloat W = right - left;
        if (W < container.bounds.size.width * 0.6) { left = 0; W = container.bounds.size.width; }
        NSUInteger n = items.count + 1;
        CGFloat slot = W / n;
        CGRect f0 = ref.frame; // même hauteur et même position verticale que l'onglet de référence
        NSMutableArray *ordered = [items mutableCopy];
        [ordered insertObject:mine atIndex:MIN(at, ordered.count)];
        for (NSUInteger i = 0; i < ordered.count; i++) {
            UIView *v = ordered[i];
            CGRect f = v == mine ? f0 : v.frame;
            v.frame = CGRectMake(round(left + slot * i), f.origin.y, round(slot), f.size.height);
        }
    }
    [mine setNeedsLayout];
    // Toucher un autre onglet referme « Finir »
    if (!objc_getAssociatedObject(bar, &SLBarTapKey)) {
        if (!gSource) gSource = [SLFinishSource new];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gSource action:@selector(barTapped:)];
        tap.cancelsTouchesInView = NO;
        tap.delegate = gSource;
        [bar addGestureRecognizer:tap];
        objc_setAssociatedObject(bar, &SLBarTapKey, tap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

@implementation SLFinishItem (Tap)
- (void)sl_tap {
    if (gOverlay && !gOverlay.hidden) SLFinishHide();
    else SLFinishShow();
}
@end

void SLFinishInstall(void) {
    static BOOL done;
    if (done) return;
    Class bar = NSClassFromString(@"YTPivotBarView");
    if (!bar) return;
    Method m = class_getInstanceMethod(bar, @selector(layoutSubviews));
    if (!m) return;
    done = YES;
    void (*orig)(id, SEL) = (void *)method_getImplementation(m);
    IMP imp = imp_implementationWithBlock(^(UIView *self) {
        orig(self, @selector(layoutSubviews));
        @try { SLLayoutBar(self); } @catch (NSException *e) {}
        // Les onglets de YouTube finissent souvent leur mise en place juste après : on repasse au tour suivant
        static BOOL scheduled;
        if (!scheduled) {
            scheduled = YES;
            __weak UIView *weakBar = self;
            dispatch_async(dispatch_get_main_queue(), ^{
                scheduled = NO;
                UIView *b = weakBar;
                if (b) @try { SLLayoutBar(b); } @catch (NSException *e) {}
            });
        }
    });
    if (!class_addMethod(bar, @selector(layoutSubviews), imp, method_getTypeEncoding(m))) method_setImplementation(m, imp);

    // Toucher la barre du bas ailleurs que sur « Finir » ferme « Finir », quoi que fasse YouTube de ce toucher
    Method se = class_getInstanceMethod(UIWindow.class, @selector(sendEvent:));
    if (se) {
        void (*origSend)(id, SEL, UIEvent *) = (void *)method_getImplementation(se);
        method_setImplementation(se, imp_implementationWithBlock(^(UIWindow *w, UIEvent *e) {
            if (gOverlay && !gOverlay.hidden && gOverlay.window == w && e.type == UIEventTypeTouches) {
                UIView *b = gBar;
                for (UITouch *t in e.allTouches) {
                    if (t.phase != UITouchPhaseBegan || !b.window) continue;
                    CGPoint inBar = [t locationInView:b];
                    if (!CGRectContainsPoint(b.bounds, inBar)) continue;
                    SLFinishItem *mine = gItem;
                    if (mine && CGRectContainsPoint(mine.bounds, [t locationInView:mine])) continue;
                    SLFinishHide();
                }
            }
            origSend(w, @selector(sendEvent:), e);
        }));
    }
}

/// Appelé chaque seconde : remet la barre en place tant qu'elle n'est pas stable (lancement, rotation…).
void SLFinishTick(void) {
    UIView *b = gBar;
    if (!b) {
        Class cls = NSClassFromString(@"YTPivotBarView");
        if (!cls) return;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                NSMutableArray *stack = [NSMutableArray arrayWithObject:w];
                int seen = 0;
                while (stack.count && seen < 4000 && !b) {
                    UIView *v = stack.lastObject; [stack removeLastObject]; seen++;
                    if ([v isKindOfClass:cls]) b = v;
                    [stack addObjectsFromArray:v.subviews];
                }
            }
        }
    }
    if (b.window) @try { SLLayoutBar(b); } @catch (NSException *e) {}
}
