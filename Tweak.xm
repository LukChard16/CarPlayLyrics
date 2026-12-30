/*
 * CarPlayLyrics — CarPlay 歌词显示插件
 *
 * 功能：首页 widget 显示两行歌词；全屏"正在播放"页显示三行歌词
 *       （当前句放大高亮、前后句弱化，逐行染色自绘），自动适配深色模式。
 * 依赖：需搭配 NeteaseLyricsSource 歌词源插件，用不可见分隔符传递两行歌词。
 *
 * 架构（自上而下）：
 *   ① 配置常量 —— 双端协议分隔符表、字号倍率、ghost 标记
 *   ② 状态     —— 首页 / 全屏 / 拍序判据 / 约束 patch（按职责分组）
 *   ③ 工具     —— 文本读取、宽度测量、排版决策
 *   ④ 渲染     —— NPBuildAttr 富文本、NPSetDye/NPDyeDraw 染色自绘、ghost 动画
 *   ⑤ 处理     —— NPProcessTitle：归一化→提token→分句→判拍→渲染→写入
 *   ⑥ Hook     —— 5 个 hook 仅做转发，业务逻辑在 ④/⑤
 *
 * 双端协议（改动需两端同步）：
 *   - kTokenSEPs：8 个不可见 Cf 字符按歌词行号轮换当 token；接收端据此区分
 *     "同拍重写"（切深色模式，token 同→静默不滚 ghost）与"新拍推进"（token 变→滚）。
 *   - 034F：末句占位，接收端据此把末句滚成当前句、第三行渲染空白。
 *   - 真实 \n：让系统自带播放器按单行读取时只显示当前句。
 *
 * 关键约束（真机验证，勿动）：歌词框恒定 60pt / top -10 / 左右对称归零 /
 *   粗体 semibold / 当前句 1.2× / 固定三分区第一帧生效 /
 *   切深色模式同拍重写静默写回富文本（保字号层级、不滚 ghost）。
 */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdarg.h>
#include <time.h>

#pragma mark - ① 配置常量

/* 双端协议：不可见分隔符（已验证穿透 MediaRemote）
 * - kTokenSEPs：8 个行号牌，发送端按歌词行号轮换；接收端提取它判断同拍/新拍。
 * - kNormSEPs ：归一化识别表 = 8 个行号牌 + 00AD（旧发送端可能用），统一还原成 \n。
 * - NP_END_MARK：末句占位 034F，不参与 token 轮换，接收端据此渲染第三行空白。 */
static const unichar kTokenSEPs[] = {
    0x200B, 0x200C, 0x200D, 0xFEFF,
    0x200E, 0x200F, 0x2060, 0x2063
};
static const NSInteger kTokenCount = 8;
static const unichar kNormSEPs[] = {
    0x200B, 0x200C, 0x200D, 0xFEFF, 0x200E,
    0x200F, 0x2060, 0x2063, 0x00AD
};
static const NSInteger kNormCount = 9;
#define NP_END_MARK 0x034F

static const NSInteger kGhostTag = 0x4C59525;   // ghost 视图标记（"LYR"）
static const float kNPSmallScale = 0.8f;        // 前/下句字号倍率
static const float kNPCurScale   = 1.2f;        // 当前句倍率（见文件头约束）
static const float kNPDimAlpha   = 0.6f;        // 前/下句弱化透明度
/* v3.1.13-probe 收尾贴齐：稳态用 CoreText(CTFrameDraw) 绘制，动画临时行用 UILabel 绘制，
 * 同一 drawH 块下两者基线差约 3~4 屏幕px，切回稳态瞬间整块上跳。以当前句(1.2×)为基准、
 * 按字号倍率缩放，让动画终点墨迹贴合稳态，收尾零位移。校准自 120fps 录屏逐帧测量。 */
static const CGFloat kNPTailLift = 2.0;         // 当前句倍率下向上贴齐量(pt)；3.0 过冲2px，回调到2.0

#pragma mark - ② 状态：首页 widget

static NSString *sLastDisplay = nil;            // 上次显示文本（去重/防滚雪球/ghost复刻）
static UIFont   *sLastFont   = nil;             // 上次实际字号
static NSInteger sLastLines  = 2;               // 上次行数
static NSTimeInterval sLastAnimTime = 0;        // 动画防抖
static NSInteger sHomeLastSepToken = -1;        // 上次呈现拍的 SEP token（重复歌词不吞）
static NSString *sHomeLastCurRaw = nil;         // 上次归一化 raw（token 提取失败时兜底）
static NSString *sPrevLyric = nil;              // 单行模式缓存：上一句
static NSString *sCurLyric  = nil;              // 单行模式缓存：当前句
static NSString *sSongKey   = nil;              // 切歌键（artist）

#pragma mark - ② 状态：全屏"正在播放页"

static char kNPLabelMark = 0;                   // assoc key：titleLabel 标记
static char kNPDyeMark   = 0;                   // assoc key：三行产物染色标记（自绘开关）
static char kNPCurIdxMark = 0;                  // assoc key：当前句行索引
static BOOL sNPWriting = NO;                    // 防递归写入标志
static BOOL sNPWriteEnabled = YES;              // 写入开关
static NSString *sNPLastCur  = nil;             // 上次当前句（前一句缓存）
static NSString *sNPLastNext = nil;             // 上次下一句（连续性校验）
static NSAttributedString *sNPLastAttr = nil;   // 上次产物（ghost 源 + 系统重写顶住源）
static NSString *sNPLastRaw = nil;              // 上次处理器输入（防循环）
static BOOL sNPLastRawTaken = NO;               // 上次输入是否被接管
static UIFont *sNPBaseFont = nil;               // 字号基准锁（首次锁定，防滚雪球）
static NSString *sNPSourceTitleCur  = nil;      // 拍平重组源①：首页原始两行（当前拍）
static NSString *sNPSourceTitlePrev = nil;      // 同上（上一拍，防时序差）
static NSString *sNPPrevRaw = nil;              // 拍平重组源②：全屏上一拍 raw（重叠切分）
static NSString *sNPCurRaw  = nil;              // 全屏当前拍 raw

#pragma mark - ② 状态：拍序判据（ghost / 深色模式）

static NSInteger sNPLastSepToken = -1;          // 上次滚动画的 SEP token（-1=无）
static NSString *sNPLastAnimatedCur = nil;      // 上次滚动画的当前句（token 缺失时兜底）
static BOOL sNPEnterFirstFrame = NO;            // 进页首帧静默标记
static BOOL sNPKeepThree = NO;                  // 最近真实呈现是否三行（同拍重写保三行）
static NSTimeInterval sNPLastAnimTime = 0;      // 全屏动画防抖

#pragma mark - ② 状态：约束 patch（幂等标记 + 约束引用）

static char kNPHeightPatched = 0;               // songDetails height 下限 patch 幂等
static char kNPTopPatched = 0;                  // top 偏移 patch 幂等
static char kNPLeftPatched = 0;                 // 左边距 patch 幂等
static char kNPRightPatched = 0;                // 右边距 patch 幂等
static char kNPW4WidthC = 0;                    // titleView 锁宽约束引用
static char kNPW4HeightC = 0;                   // titleView 锁高约束引用
static char kNPW4LabelWC = 0;                   // titleLabel 锁宽约束引用
static CGFloat sNPLyricBoxH = 0;                // 歌词容器高（恒定 60pt）

#pragma mark - 工具

static NSString *CPReadText(id view, NSString *key) {
    if (!view) return nil;
    id label = nil;
    @try { label = [(id)view valueForKey:key]; } @catch (...) { return nil; }
    if (!label) return nil;
    id text = nil;
    @try { text = [label performSelector:@selector(text)]; } @catch (...) { return nil; }
    if ([text isKindOfClass:[NSString class]]) return (NSString *)text;
    if ([text isKindOfClass:[NSAttributedString class]]) return [(NSAttributedString *)text string];
    return nil;
}

static id CPGetLabel(id view, NSString *key) {
    if (!view) return nil;
    @try { return [(id)view valueForKey:key]; } @catch (...) { return nil; }
}

static CGFloat CPTextWidth(NSString *text, UIFont *font) {
    if (text.length == 0 || !font) return 0;
    CGRect r = [text boundingRectWithSize:CGSizeMake(CGFLOAT_MAX, font.lineHeight * 1.1)
                                  options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName: font}
                                  context:nil];
    return ceil(r.size.width);
}

static BOOL CPFits(NSString *text, UIFont *font, CGFloat wVis, CGFloat hBox) {
    if (text.length == 0 || !font) return YES;
    CGRect r = [text boundingRectWithSize:CGSizeMake(wVis, CGFLOAT_MAX)
                                  options:NSStringDrawingUsesLineFragmentOrigin
                               attributes:@{NSFontAttributeName: font}
                                  context:nil];
    return r.size.height <= hBox + 0.5;
}

#pragma mark - 排版决策（16A，逻辑不变）

static void CPLayoutDecide(NSString *display, NSArray *segs, NSInteger priorityIdx,
                           UIFont *origFont, CGFloat wVis, CGFloat hBox,
                           NSInteger *outLines, CGFloat *outScale) {
    *outLines = 2; *outScale = 1.0;
    NSUInteger n = segs.count;
    if (n == 0 || !origFont || wVis <= 0 || hBox <= 0) return;

    CGFloat origSize = origFont.pointSize;
    CGFloat lineH0   = origFont.lineHeight;

    CGFloat w0 = CPTextWidth(segs[0], origFont);
    CGFloat w1 = (n > 1) ? CPTextWidth(segs[1], origFont) : 0;
    if (w0 <= wVis && w1 <= wVis) return;                 // ① 全塞得下

    CGFloat wPri = (priorityIdx == 0) ? w0 : w1;
    CGFloat wSec = (priorityIdx == 0) ? w1 : w0;
    BOOL priOver = (wPri > wVis);
    BOOL secOver = (wSec > wVis);
    if (!priOver && !secOver) return;

    if (priOver && secOver) {                             // ④ 都超宽：优先句完整
        CGFloat s3 = MIN(hBox / (3.0 * lineH0), (2.0 * wVis) / wPri);
        if (s3 >= 0.7) { *outLines = 3; *outScale = s3; return; }
        *outScale = MAX(0.7, MIN(1.0, wVis / MAX(wPri, wSec)));
        return;
    }

    CGFloat wOver = priOver ? wPri : wSec;                // ②③ 一句超宽：折 3 行
    CGFloat s3 = MIN(hBox / (3.0 * lineH0), (2.0 * wVis) / wOver);
    if (s3 >= 0.7) {
        UIFont *f3 = [origFont fontWithSize:origSize * s3];
        if (CPFits(display, f3, wVis, hBox)) { *outLines = 3; *outScale = s3; return; }
    }
    *outScale = MAX(0.7, MIN(1.0, wVis / wOver));         // 降级：2 行缩字
}

#pragma mark - ghost 双层过渡动画（#17）

// 清残留 ghost + label 归位
static void CPCleanupGhosts(id sup, UILabel *lb) {
    if (sup) {
        for (UIView *v in [sup subviews]) {
            if (v.tag == kGhostTag) [v removeFromSuperview];
        }
    }
    if (lb) {
        lb.layer.transform = CATransform3DIdentity;
        lb.alpha = 1;
    }
}

// 换文本 + ghost 双层过渡（旧显示上移淡出 / 新内容自下方淡入上滑）
static void CPTransitionTo(id label, NSString *newText, UIFont *newFont, NSInteger newLines,
                           NSString *oldText, UIFont *oldFont, NSInteger oldLines) {
    if (![label isKindOfClass:[UILabel class]]) {
        @try { [label performSelector:@selector(setText:) withObject:newText]; } @catch (...) {}
        return;
    }
    UILabel *lb = (UILabel *)label;
    UIView *sup = lb.superview;

    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    BOOL canAnimate = (now - sLastAnimTime >= 0.3)
                      && oldText.length > 0 && oldFont && sup
                      && ![oldText isEqualToString:newText];
    sLastAnimTime = now;

    if (!canAnimate) {
        CPCleanupGhosts(sup, lb);                         // 防抖窗口：清残留直接换
        lb.numberOfLines = newLines;
        if (newFont) lb.font = newFont;
        lb.text = newText;
        return;
    }

    // ghost 复刻旧显示（旧文本/旧字号/旧行数），叠在 superview
    UILabel *ghost = [[UILabel alloc] initWithFrame:lb.frame];
    ghost.text            = oldText;
    ghost.font            = oldFont;
    ghost.numberOfLines   = oldLines;
    ghost.textColor       = lb.textColor;
    ghost.textAlignment   = lb.textAlignment;
    ghost.tag             = kGhostTag;
    ghost.userInteractionEnabled = NO;
    [sup addSubview:ghost];

    CGFloat dy = (oldFont.lineHeight > 0) ? oldFont.lineHeight
                                          : MAX(1.0, lb.bounds.size.height / 2.0);

    // label 立即装新内容，预备在下方一行 + 透明
    lb.numberOfLines = newLines;
    if (newFont) lb.font = newFont;
    lb.text = newText;
    lb.layer.transform = CATransform3DMakeTranslation(0, dy, 0);
    lb.alpha = 0;

    [UIView animateWithDuration:0.25
                          delay:0
                        options:(UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        ghost.layer.transform = CATransform3DMakeTranslation(0, -dy, 0);
        ghost.alpha = 0;
        lb.layer.transform = CATransform3DIdentity;
        lb.alpha = 1;
    } completion:^(BOOL finished) {
        [ghost removeFromSuperview];
        lb.layer.transform = CATransform3DIdentity;
        lb.alpha = 1;
    }];
}

#pragma mark - hook：CarPlay 首页 widget

/* v3.1.8 #139-A：NPNormalizeSEP 定义在下方，首页 hook 在它之前调用，需前置声明 */
static NSString *NPNormalizeSEP(NSString *s);
/* v3.1.8-probe #148-#2：SEP token 提取同样前置声明（首页去重也要用） */
static NSInteger NPExtractSepToken(NSString *s);
/* v3.1.8-probe3 #末句：末句占位(034F)识别前置声明 */
static BOOL NPIsEndMark(NSString *s);

%hook DBNowPlayingWidgetViewController

- (void)_processLabelsForCurrentlyPlayingSong {
    %orig;  // 系统先填原生 title

    @autoreleasepool {
        NSString *raw = CPReadText(self, @"titleLabel");
        if (!raw || raw.length == 0) return;
        /* v3.1.8-probe #148-#2：归一化前先抓 SEP token（首页也要靠它区分相邻重复歌词）。
         * 切深色模式同拍重写：raw 同 + token 同 → 去重跳过；
         * 相邻重复歌词（同文字不同拍）：token 变 → 不跳过，照常刷新。 */
        NSInteger sepToken = NPExtractSepToken(raw);
        /* v3.1.8 #139-A+B：首页也走 SEP→\n 归一化，与全屏页同一规则。
         * 发送端 0.5.2 发 cur+SEP+\n+next；经 MediaRemote 后无论 \n 是否被 trim，
         * 先把 SEP 还原成 \n（且连续 \n 已折叠），下面两行判断/切分/缓存即一致。
         * 归一化在去重之前，保证 raw 与 sLastDisplay、sCurLyric 同源，不会再抖。 */
        raw = NPNormalizeSEP(raw);

        // 去重：同显示内容 + 同 token 才跳过（#148-#2 token 不同=新拍，尤其相邻重复歌词）
        BOOL sameToken = (sepToken < 0)
            ? [raw isEqualToString:sHomeLastCurRaw]      // token 缺失时靠 raw 兜底
            : (sepToken == sHomeLastSepToken);
        if ([raw isEqualToString:sLastDisplay] && sameToken) return;

        // 切歌清单行缓存
        NSString *artist = nil;
        id snap = nil;
        @try { snap = [(id)self valueForKey:@"lastSnapshot"]; } @catch (...) {}
        if (snap) {
            @try {
                id a = [snap performSelector:@selector(artist)];
                if ([a isKindOfClass:[NSString class]]) artist = (NSString *)a;
            } @catch (...) {}
            /* v1.1 重组源①：原始 title（含 \n 两行）——全屏页 trackTitle 被系统
             * 拍平（1.0 诊断实锤），此处拿未拍平原文供全屏重组比对 */
            @try {
                id st = [snap performSelector:@selector(title)];
                /* v3.1.8 #139-A：snapshot 原始 title 可能带 SEP，先归一化再判断/存源，
                 * 否则全屏页 NPRecoverLines 的源匹配（L948 判断 \n）永远拿不到带
                 * SEP 的源，重组链断。存进去的也统一是干净的 \n 串。 */
                if ([st isKindOfClass:[NSString class]]) {
                    NSString *normSrc = NPNormalizeSEP((NSString *)st);
                    if ([normSrc rangeOfString:@"\n"].location != NSNotFound) {
                        sNPSourceTitlePrev = sNPSourceTitleCur;
                        sNPSourceTitleCur = [normSrc copy];
                    }
                }
            } @catch (...) {}
        }
        NSString *songKey = (artist && artist.length) ? artist : @"";
        if (![songKey isEqualToString:sSongKey]) {
            sSongKey = [songKey copy];
            sPrevLyric = nil;
            sCurLyric = nil;
            sHomeLastSepToken = -1;              // #148-#2 切歌重置 token 基准
            sHomeLastCurRaw = nil;
        }

        id titleLabel = CPGetLabel(self, @"titleLabel");
        if (!titleLabel) return;

        NSString *display = nil;
        NSInteger priorityIdx = 0;

        if ([raw rangeOfString:@"\n"].location != NSNotFound) {
            display = raw;                    // 网易云两行：当前句\n下一句，原样
            /* v3.1.8-probe3 #末句：raw 形如 "末句\n034F"，把末句占位的下一行换成空白，
             * 显示成 "末句\n"（上行当前句=末句、下行空白），不把 034F 不可见符显示/缓存。 */
            NSArray *hp = [raw componentsSeparatedByString:@"\n"];
            if (hp.count >= 2 && NPIsEndMark(hp[1])) {
                display = [NSString stringWithFormat:@"%@\n", hp[0]];
            }
            priorityIdx = 0;                  // 上行 = 当前句
            sPrevLyric = nil;
            sCurLyric = nil;
        } else {
            if (![raw isEqualToString:sCurLyric]) {   // 单行模式：上一句+当前句
                sPrevLyric = sCurLyric;
                sCurLyric = [raw copy];
            }
            display = (sPrevLyric && sPrevLyric.length > 0)
                ? [NSString stringWithFormat:@"%@\n%@", sPrevLyric, sCurLyric]
                : sCurLyric;
            priorityIdx = 1;                  // 下行 = 当前句
        }

        // 排版基准（系统布局后实测）
        UIFont *origFont = nil;
        CGFloat wVis = 0, hBox = 0;
        @try { origFont = (UIFont *)[(id)titleLabel performSelector:@selector(font)]; } @catch (...) {}
        @try {
            wVis = [[(id)titleLabel valueForKeyPath:@"frame.size.width"] doubleValue];
            hBox = [[(id)titleLabel valueForKeyPath:@"frame.size.height"] doubleValue];
        } @catch (...) {}

        NSInteger lines = 2;
        CGFloat scale = 1.0;
        UIFont *newFont = origFont;
        if (origFont && wVis > 0 && hBox > 0) {
            NSArray *segs = [display componentsSeparatedByString:@"\n"];
            CPLayoutDecide(display, segs, priorityIdx, origFont, wVis, hBox, &lines, &scale);
            if (scale < 0.999) newFont = [origFont fontWithSize:origFont.pointSize * scale];
        }

        // ghost 双层过渡写入
        CPTransitionTo(titleLabel, display, newFont, lines,
                       sLastDisplay, sLastFont, sLastLines);

        sLastDisplay = [display copy];
        sLastFont    = newFont;
        sLastLines   = lines;
        /* #148-#2：记录首页本拍 token/raw，供下一拍去重比对。 */
        sHomeLastCurRaw = [raw copy];
        if (sepToken >= 0) sHomeLastSepToken = sepToken;

    }
}

%end

#pragma mark - [NP] 全屏"正在播放页"（v0.6 #24）



/* 父级真约束 patch：一次性改 constant + assocObject 幂等，详见 NPPatchSongConstraints。 */

static BOOL NPAttrOf(id c, NSString *key, NSInteger expect) {
    @try { return [[c valueForKey:key] integerValue] == expect; } @catch (...) { return NO; }
}
static id NPItemOf(id c, NSString *key) {
    @try { return [c valueForKey:key]; } @catch (...) { return nil; }
}
static CGFloat NPConstOf(id c) {
    @try { return [[c valueForKey:@"constant"] doubleValue]; } @catch (...) { return CGFLOAT_MIN; }
}
static void NPSetConst(id c, CGFloat v) {
    @try { [c setValue:@(v) forKey:@"constant"]; } @catch (...) {}
}

/* 在 sdv 及其 superview 的约束里找目标并改 constant。
 * NSLayoutAttribute: Height=8, Top=1, NotAnAttribute=0
 * NSLayoutRelation:  GreaterThanOrEqual=1, Equal=0 */
static void NPPatchSongConstraints(UIView *sdv) {
    if (!sdv) return;
    @try {
        NSArray *pools = @[ [sdv constraints] ?: @[],
                            sdv.superview ? ([sdv.superview constraints] ?: @[]) : @[] ];
        for (NSArray *pool in pools) {
            for (id c in pool) {
                id first = NPItemOf(c, @"firstItem");
                if (first != sdv) continue;
                /* #122B + v3.0.7 #126③: height >= 55 → 109（歌词区保底80 + 歌手/专辑29），
                 * 原 85 比实际需求少 4pt 导致歌手区被压；109 时 sdv 底=y=143，距屏底还有 97pt */
                if (!objc_getAssociatedObject(c, &kNPHeightPatched)
                    && NPAttrOf(c, @"firstAttribute", 8)      /* Height=8 */
                    && NPAttrOf(c, @"relation", 1)) {          /* GreaterThanOrEqual=1 */
                    CGFloat cv = NPConstOf(c);
                    if (cv > 40.0 && cv < 70.0) {              /* 命中 55 */
                        NPSetConst(c, 109.0);
                        objc_setAssociatedObject(c, &kNPHeightPatched, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }
                /* #122B + v3.0.5: top == SafeArea.top + 25 → -10（借顶部空白再上探 10pt）
                 * songDetailsView 从 y=69 → y=34，歌词区整体再往上 */
                if (!objc_getAssociatedObject(c, &kNPTopPatched)
                    && NPAttrOf(c, @"firstAttribute", 3)      /* Top=3（SDK确认，原误写1=Left） */
                    && NPAttrOf(c, @"relation", 0)) {          /* Equal=0 */
                    CGFloat cv = NPConstOf(c);
                    id second = NPItemOf(c, @"secondItem");
                    if (second && cv > 20.0 && cv < 30.0) {    /* 命中 25 */
                        NPSetConst(c, -10.0);
                        objc_setAssociatedObject(c, &kNPTopPatched, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }
                /* v3.0.5 #124: 左右边距对称归零，扩大歌词区宽度且保持居中
                 * left == SafeArea.left + 24 → +0；right == 封面.left - 24 → -0
                 * 两处同改 24pt，中心 x=(0+428)/2=214 不变，宽度 380→428 */
                if (!objc_getAssociatedObject(c, &kNPLeftPatched)
                    && NPAttrOf(c, @"firstAttribute", 1)      /* Left=1 */
                    && NPAttrOf(c, @"relation", 0)) {          /* Equal=0 */
                    CGFloat cv = NPConstOf(c);
                    if (cv > 20.0 && cv < 30.0) {              /* 命中 +24 */
                        NPSetConst(c, 0.0);
                        objc_setAssociatedObject(c, &kNPLeftPatched, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }
                if (!objc_getAssociatedObject(c, &kNPRightPatched)
                    && NPAttrOf(c, @"firstAttribute", 2)      /* Right=2 */
                    && NPAttrOf(c, @"relation", 0)) {          /* Equal=0 */
                    CGFloat cv = NPConstOf(c);
                    if (cv < -20.0 && cv > -30.0) {            /* 命中 -24 */
                        NPSetConst(c, 0.0);
                        objc_setAssociatedObject(c, &kNPRightPatched, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    }
                }
            }
        }
        /* v3.0.6 #125③：歌词区抬到封面上层——长行右溢凌空压封面不被图挡住 */
        sdv.layer.zPosition = 100.0;
    } @catch (...) {}
}


static inline void NPMarkLabel(id lb) {
    if (lb && [lb isKindOfClass:[UILabel class]]
        && !objc_getAssociatedObject(lb, &kNPLabelMark)) {
        objc_setAssociatedObject(lb, &kNPLabelMark, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

/* v1.9 确定性弱化色：[labelColor colorWithAlphaComponent:] 产生 UIDynamicModifiedColor
 * （动态色+alpha 包装），实测 CarPlay 渲染环境 alpha 修饰被丢弃（1.8 行索引判定
 * 正确但前后句全黑）。改用 dynamicProvider 直接构造（dark=纯白 0.6 / light=纯黑 0.6），
 * alpha 是构造参数不存在解析丢失 */
static UIColor *NPDimColor(void) {
    static UIColor *c = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        c = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            return (tc.userInterfaceStyle == UIUserInterfaceStyleDark)
                ? [UIColor colorWithWhite:1.0 alpha:kNPDimAlpha]
                : [UIColor colorWithWhite:0.0 alpha:kNPDimAlpha];
        }];
    });
    return c;
}

/* ===== v2.4 叠加包（仅显示层，其余与 1.9 完全一致） =====
 * 依据：titleLabel 渲染颜色取 label.textColor、attr 前景色被无视
 * （1.6 灰/1.7~2.2 黑历史 + [W3] 三代存色正确视觉不认）。
 * drawTextInRect 拦截三行产物，Core Text 按行染色重绘，绕开系统管线。
 * 2.0~2.2 的 [W3]诊断/字重/纠回条件/dim色改动全部回退（走字回归排查） */
static UIColor *NPDyeColorForStyle(UIUserInterfaceStyle style) {
    return (style == UIUserInterfaceStyleDark)
        ? [UIColor colorWithWhite:0.62 alpha:1.0]
        : [UIColor colorWithWhite:0.40 alpha:1.0];
}

static void NPSetDye(UILabel *tl, NSUInteger curIdx) {
    objc_setAssociatedObject(tl, &kNPDyeMark, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(tl, &kNPCurIdxMark, @(curIdx), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

/* 切歌旧缓存原子清空：清 A 歌全屏缓存 + 清临时行，但**放行**系统
 * 单行歌名写入（%orig 正常上屏，恢复"切歌先看到歌名、再到歌词"的原有表现）。
 * 判据由"系统写入与 A 歌产物不一致的单行文本"触发；
 * 不动首页缓存(sSongKey/sNPSourceTitleCur/Prev)，不动封面/三分区/几何参数。 */
static void NPCutStaleClear(UILabel *tl) {
    sNPLastAttr = nil;
    sNPLastCur = nil;
    sNPLastNext = nil;
    sNPLastRaw = nil;
    sNPLastRawTaken = NO;
    sNPPrevRaw = nil;
    sNPCurRaw = nil;
    sNPLastSepToken = -1;
    sNPLastAnimatedCur = nil;
    sNPKeepThree = NO;
    if (tl) CPCleanupGhosts([tl superview], tl);
}

static BOOL NPDyeDraw(UILabel *tl, CGRect rect) {
    /* v3.1.16-probe #深色模式字号窗口：绘制源锁定稳态缓存 sNPLastAttr。
     * 守卫：drawTextInRect 仅对 kNPDyeMark label 调本函数（1806 行）→ 首页 widget 从不打该标记，
     * 根本不进本函数，零影响。稳态下 sNPLastAttr 与 tl.attributedText 同源（NPCommitFrame 同时提交两者）；
     * 唯切深色模式时系统把 tl.attributedText 拍平成默认字号，此刻改取缓存源 = 正确的三行字号富文本，
     * 从绘制侧消除 0.3s 默认字号闪回，且不依赖时序、不 hook 任何系统方法。
     * v3.1.22-probe ①：只在系统文本与缓存同源时才取缓存，切歌内容不一致立即作废。 */
    NSAttributedString *sysAt = tl.attributedText;
    NSString *sysStr = [sysAt string];
    NSAttributedString *at = sysAt;
    if (sNPLastAttr && sNPLastAttr.length > 0) {
        NSString *cacheStr = [sNPLastAttr string];
        /* 深色模式拍平只抹格式、字符串不变 → 仍用缓存保字号；系统文本已换成新歌名/元信息
         * 或被清空 → 旧歌缓存立即作废并交还系统，禁止把 A 歌画进被压矮的单行框（11:52:14
         * 实测旧歌被画进矮框造成拦腰斩断）。绘制期不同步改 tl.attributedText 避开 UIKit 重入。 */
        if (sysStr && [sysStr isEqualToString:cacheStr]) {
            at = sNPLastAttr;
        } else {
            sNPLastAttr = nil;
            sNPLastCur = nil;
            sNPLastNext = nil;
            sNPLastRaw = nil;
            sNPLastRawTaken = NO;
            sNPPrevRaw = nil;
            sNPCurRaw = nil;
            sNPLastSepToken = -1;
            sNPLastAnimatedCur = nil;
            sNPKeepThree = NO;
            return NO;
        }
    }
    if (!at || at.length == 0 || ![at.string containsString:@"\n"]) return NO;
    NSNumber *idxN = objc_getAssociatedObject(tl, &kNPCurIdxMark);
    NSUInteger curIdx = idxN ? [idxN unsignedIntegerValue] : 0;
    NSString *s = at.string;
    NSArray *lines = [s componentsSeparatedByString:@"\n"];

    NSMutableAttributedString *dye = [at mutableCopy];
    NSUInteger loc = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSUInteger ll = [(NSString *)lines[i] length];
        NSRange lr = NSMakeRange(loc, ll);
        if (lr.length > 0 && NSMaxRange(lr) <= dye.length) {
            UIColor *c = (i == curIdx)
                ? [UIColor labelColor]
                : NPDyeColorForStyle(tl.traitCollection.userInterfaceStyle);
            [dye removeAttribute:NSForegroundColorAttributeName range:lr];
            [dye addAttribute:NSForegroundColorAttributeName value:c range:lr];
        }
        loc += ll + 1;
    }

    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return NO;
    CGContextSaveGState(ctx);
    CGContextTranslateCTM(ctx, 0, rect.size.height);
    CGContextScaleCTM(ctx, 1.0, -1.0);

    /* v3.0.7 #126② 逐行折行绘制：删掉 3.0.6 的"长行左对齐右溢 2000pt"——
     * 实证 drawRect 上下文被 UIKit 预裁剪到 label bounds，溢出部分必被裁（"爱"消失根因）。
     * 改为每句在可视宽内正常折行：放不下折到下一视觉行，所有字都画出来，
     * 折行出的视觉行同样居中；行高按各行自身字体（当前句 1.1×/前后句 0.8×）。 */
    CGFloat visW = rect.size.width;
    UIFont *baseF = tl.font;
    CGFloat yTop = rect.size.height;              /* 翻转坐标系：首行顶部 y=rect.height */
    loc = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSUInteger ll = [(NSString *)lines[i] length];
        NSRange lr = NSMakeRange(loc, ll);
        loc += ll + 1;
        UIFont *f = baseF;
        NSAttributedString *lineAttr = nil;
        if (ll > 0 && NSMaxRange(lr) <= dye.length) {
            lineAttr = [dye attributedSubstringFromRange:lr];
            UIFont *lf = [lineAttr attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
            if ([lf isKindOfClass:[UIFont class]]) f = lf;
        }
        CGFloat lineH = (f.lineHeight > 1.0) ? f.lineHeight : 17.5;
        if (ll == 0) { yTop -= lineH; continue; } /* 空行占一行高、不绘制 */
        NSMutableParagraphStyle *ps2 = [NSMutableParagraphStyle new];
        ps2.alignment     = NSTextAlignmentCenter;
        ps2.lineBreakMode = NSLineBreakByWordWrapping;
        NSMutableAttributedString *la = [lineAttr mutableCopy];
        [la addAttribute:NSParagraphStyleAttributeName value:ps2 range:NSMakeRange(0, la.length)];
        /* 先测该句在可视宽内折行后的实际总高（CTFramesetter 自动折行） */
        CTFramesetterRef fs0 = CTFramesetterCreateWithAttributedString(
            (__bridge CFAttributedStringRef)la);
        CGSize fit = CTFramesetterSuggestFrameSizeWithConstraints(
            fs0, CFRangeMake(0, (CFIndex)la.length), NULL, CGSizeMake(visW, 10000.0), NULL);
        CFRelease(fs0);
        CGFloat drawH = MAX(lineH, MIN(ceil(fit.height), 400.0));
        CGFloat yBase = yTop - drawH;             /* 该折行块 path 底 y（翻转坐标） */
        yTop = yBase;                             /* 下一句顶部 = 本句折行块底部 */
        CTFramesetterRef fs = CTFramesetterCreateWithAttributedString(
            (__bridge CFAttributedStringRef)la);
        CGPathRef path = CGPathCreateWithRect(
            CGRectMake(0, yBase, visW, drawH + 1.0), NULL);
        CTFrameRef frame = CTFramesetterCreateFrame(
            fs, CFRangeMake(0, (CFIndex)la.length), path, NULL);
        CTFrameDraw(frame, ctx);
        CGPathRelease(path);
        CFRelease(frame);
        CFRelease(fs);
    }
    CGContextRestoreGState(ctx);
    return YES;
}

static NSAttributedString *NPBuildAttr(NSArray *lines3, NSArray *scales, UIFont *base,
                                       UIColor *fullColor, NSUInteger curIdx) {
    if (!base || lines3.count == 0 || lines3.count != scales.count) return nil;
    NSMutableParagraphStyle *ps = [NSMutableParagraphStyle new];
    ps.alignment     = NSTextAlignmentCenter;
    ps.lineBreakMode = NSLineBreakByWordWrapping;
    NSMutableAttributedString *as = [NSMutableAttributedString new];
    /* v3.0.8 #127③ 显式semibold：实测系统 label.font 本身是 regular（瘦），
     * 3.0.7 的"保留字重"=保留瘦，修错方向。这里复制字族后强制注入
     * UIFontWeightSemibold——三行全粗体，仅字号差异（当前1.2×/前后0.8×）
     * v3.1.5 #132-A 父子同源：基准字号显式取首次锁定的 sNPBaseFont，
     * 不接受调用方传入的 base（可能被 UIKit 回填放大而漂移），从构造端杜绝滚雪球。 */
    UIFont *anchorBase = sNPBaseFont ?: base;
    UIFontDescriptor *baseD = anchorBase.fontDescriptor;
    NSDictionary *baseTraits = [baseD objectForKey:UIFontDescriptorTraitsAttribute] ?: @{};
    NSMutableDictionary *boldTraits = [baseTraits mutableCopy];
    boldTraits[UIFontWeightTrait] = @(UIFontWeightSemibold);
    UIFontDescriptor *boldDesc = [baseD fontDescriptorByAddingAttributes:
                                  @{UIFontDescriptorTraitsAttribute: boldTraits}];
    UIFont *boldBase = [UIFont fontWithDescriptor:boldDesc size:anchorBase.pointSize] ?: anchorBase;
    for (NSUInteger i = 0; i < lines3.count; i++) {
        CGFloat sc  = [scales[i] floatValue];
        UIFont  *f  = boldBase;
        /* v3.1.3：放大缩小都重建字体。旧版只有 sc<0.999(缩小)才重建，当前句 1.1≥1 被跳过
         * → 当前句一直是基准 1.0×（只比 0.8× 的前后句显大），1.1 从未真正生效。
         * 放开 sc>1.001 后放大分支才真正生效。
         * v3.1.4 #131-A：倍率从 1.4 收到 1.2（1.4 长句折行的巨大字压住歌手/专辑区）。 */
        if (sc < 0.999 || sc > 1.001) {
            UIFontDescriptor *d = [boldBase.fontDescriptor fontDescriptorWithSize:boldBase.pointSize * sc];
            UIFont *nf = d ? [UIFont fontWithDescriptor:d size:boldBase.pointSize * sc] : nil;
            if ([nf isKindOfClass:[UIFont class]]) f = nf;
        }
        NSString *s = lines3[i];
        /* v1.6 弱化：非当前句（scale<1.0）用带透明度版本，不抢当前句视线 */
        NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      f, NSFontAttributeName, ps, NSParagraphStyleAttributeName, nil];
        if (fullColor) {
            /* v1.8 弱化判定改行索引：1.5 长句缩放会把当前句 scale 压到 <0.999，
             * v1.6 的 (sc<0.999) 判定曾把长句当前句误染灰（"黑→灰→黑"循环根因，
             * 日志 scales 中间值 0.64~0.94 实锤）。行索引：三行=1/两行降级=0，
             * scale 只管字号不再决定颜色 */
            UIColor *c = (i == curIdx) ? fullColor : NPDimColor();
            attrs[NSForegroundColorAttributeName] = c;
        }
        if (s.length > 0) {
            [as appendAttributedString:
                [[NSAttributedString alloc] initWithString:s attributes:attrs]];
        }
        if (i + 1 < lines3.count) {
            [as appendAttributedString:
                [[NSAttributedString alloc] initWithString:@"\n"
                                                attributes:@{NSParagraphStyleAttributeName: ps}]];
        }
    }
    return as;
}

/* v3.1.11-probe D+逐行：按倍率造 semibold 字体（与 NPBuildAttr 父子同源同构），
 * 供临时行 label 使用，保证动画期字号与稳态三行一致。 */
static UIFont *NPFontForScale(float sc) {
    UIFont *base = (sNPBaseFont && [sNPBaseFont isKindOfClass:[UIFont class]])
                   ? sNPBaseFont : [UIFont systemFontOfSize:17.0];
    UIFontDescriptor *bd = base.fontDescriptor;
    NSDictionary *tr = [bd objectForKey:UIFontDescriptorTraitsAttribute] ?: @{};
    NSMutableDictionary *mt = [tr mutableCopy];
    mt[UIFontWeightTrait] = @(UIFontWeightSemibold);
    UIFontDescriptor *sd = [bd fontDescriptorByAddingAttributes:
                            @{UIFontDescriptorTraitsAttribute: mt}];
    UIFont *bold = [UIFont fontWithDescriptor:sd size:base.pointSize] ?: base;
    if (sc < 0.999 || sc > 1.001) {
        UIFontDescriptor *d = [bold.fontDescriptor fontDescriptorWithSize:bold.pointSize * sc];
        UIFont *f = [UIFont fontWithDescriptor:d size:bold.pointSize * sc];
        if ([f isKindOfClass:[UIFont class]]) return f;
    }
    return bold;
}

/* v3.1.11-probe D+逐行：造一个不打任何标记的临时行 label。
 * 不打 kNPLabelMark/kNPDyeMark → setText/drawTextInRect 全部走系统原生，不被本插件 hook 接管。
 * 打 kGhostTag → 防抖 CPCleanupGhosts 会统一清掉，动画中断也有保护。 */
static UILabel *NPTempLine(UIView *sup, CGRect r, NSString *text, UIFont *font, UIColor *color) {
    UILabel *l = [[UILabel alloc] initWithFrame:r];
    l.text = text;
    l.font = font;
    l.textColor = color;
    l.textAlignment = NSTextAlignmentCenter;
    l.lineBreakMode = NSLineBreakByWordWrapping;
    l.numberOfLines = 2;
    l.backgroundColor = [UIColor clearColor];
    l.userInteractionEnabled = NO;
    l.tag = kGhostTag;
    [sup addSubview:l];
    return l;
}

/* v3.1.12-probe：复刻 NPDyeDraw 的逐行折行布局，算出每行在 label 内的真实 UIKit rect。
 * 稳态从底往上按 drawH(=MAX(lineH,折行实测)) 累加，翻回 UIKit 后 = 各行 drawH 从上往下依次堆叠。
 * 动画落点改用这里的真实 rect，切回稳态富文本时逐像素对齐，消除收尾抖动。 */
static NSArray *NPLineRects(UILabel *tl, NSAttributedString *at) {
    NSMutableArray *out = [NSMutableArray array];
    if (!at || at.length == 0) return out;
    NSArray *lines = [at.string componentsSeparatedByString:@"\n"];
    CGFloat visW = tl.bounds.size.width;
    UIFont *baseF = tl.font;
    CGFloat accH = 0.0;              /* UIKit 顶部累计 = 前面各行 drawH 之和 */
    NSUInteger loc = 0;
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSUInteger ll = [(NSString *)lines[i] length];
        NSRange lr = NSMakeRange(loc, ll);
        loc += ll + 1;
        UIFont *f = baseF;
        NSAttributedString *lineAttr = nil;
        if (ll > 0 && NSMaxRange(lr) <= at.length) {
            lineAttr = [at attributedSubstringFromRange:lr];
            UIFont *lf = [lineAttr attribute:NSFontAttributeName atIndex:0 effectiveRange:NULL];
            if ([lf isKindOfClass:[UIFont class]]) f = lf;
        }
        CGFloat lineH = (f.lineHeight > 1.0) ? f.lineHeight : 17.5;
        if (ll == 0) { accH += lineH; [out addObject:[NSValue valueWithCGRect:CGRectMake(0, accH-lineH, visW, lineH)]]; continue; }
        NSMutableParagraphStyle *ps2 = [NSMutableParagraphStyle new];
        ps2.alignment     = NSTextAlignmentCenter;
        ps2.lineBreakMode = NSLineBreakByWordWrapping;
        NSMutableAttributedString *la = [lineAttr mutableCopy];
        [la addAttribute:NSParagraphStyleAttributeName value:ps2 range:NSMakeRange(0, la.length)];
        CTFramesetterRef fs0 = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)la);
        CGSize fit = CTFramesetterSuggestFrameSizeWithConstraints(
            fs0, CFRangeMake(0, (CFIndex)la.length), NULL, CGSizeMake(visW, 10000.0), NULL);
        CFRelease(fs0);
        CGFloat drawH = MAX(lineH, MIN(ceil(fit.height), 400.0));
        [out addObject:[NSValue valueWithCGRect:CGRectMake(0, accH, visW, drawH)]];
        accH += drawH;
    }
    return out;
}

/* ③ 节流修复 v1.1（ivar 直改）：0.7 的方法 hook（isThrottled→NO）被证实不够——
 *    用户实测"跳B出现A歌词"（滞后一拍）：节流判断点直读 throttleDate/unthrottleDate
 *    ivar（与 label 写入同为 C 层直调模式），方法 hook 拦不到。
 *    对策：init 后直接把 ivar 改成"永不节流"状态 + 每次方法调用顺手再改（双保险） */
static void NPUnthrottleIvars(id throttle) {
    @try {
        [(id)throttle setValue:[NSDate distantPast] forKey:@"unthrottleDate"];
        [(id)throttle setValue:[NSDate distantPast] forKey:@"throttleDate"];
        [(id)throttle setValue:@0 forKey:@"attempts"];
    } @catch (...) {}
}

%hook CPUIThrottle

- (id)initWithBase:(double)base {
    id o = %orig;
    NPUnthrottleIvars(o);
    return o;
}

- (id)initWithBase:(double)base factor:(double)factor max:(double)max {
    id o = %orig;
    NPUnthrottleIvars(o);
    return o;
}

- (_Bool)isThrottled {
    NPUnthrottleIvars(self);
    return NO;
}

- (_Bool)throttled {
    NPUnthrottleIvars(self);
    return NO;
}

- (_Bool)incrementAttempts {
    NPUnthrottleIvars(self);
    return NO;   // 不累积退避 attempts，节流器永远不进入节流态
}

%end

/* v1.1 三级重组：系统把"句1\n句2"拍平成"句1句2"连接写入（1.0 诊断实锤：
 * trackTitle 层已无 \n）。三级策略把两行原文找回来：
 *   ① 首页 lastSnapshot.title 源匹配（cur/prev 两拍候选，去空白相等 → 直接拿回
 *      含 \n 原文；数据最准，正常时序下必中）
 *   ② 后缀-前缀重叠切分：歌词推进 raw_i=句i+句i+1、raw_i+1=句i+1+句i+2（无分隔
 *      连接）→ 上一拍全文与本拍全文必有重叠段（=共同句）。去空白域找最长重叠
 *      （≥3 字），映射回原文切分出"句1\n句2"；时序差一拍也必中
 *   ③ 都失败 → nil（透传原样） */
static NSString *NPStripWS(NSString *s) {
    return [[s componentsSeparatedByCharactersInSet:
             [NSCharacterSet whitespaceAndNewlineCharacterSet]] componentsJoinedByString:@""];
}

/* v3.1.8-probe #148-#2：从原始 title 中提取 SEP 行号牌 token。
 * 发送端 v0.6-probe 按歌词行号把 SEP 轮换成 8 个不可见 Cf 字符之一（索引 0..7）。
 * 同一拍重写（切深色模式重绘）→ SEP 字符不变 → token 相同 → 吞掉不滚 ghost；
 * 歌词真推进 / 相邻重复歌词 → idx 变 → SEP 换字符 → token 不同 → 照常滚。
 * 必须在 NPNormalizeSEP（会抹掉 SEP）之前调用。找不到返回 -1（旧发送端固定 U+200B
 * 仍映射为 0，走下面的 cur 文本兜底判据）。 */
static NSInteger NPExtractSepToken(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return -1;
    for (NSInteger i = 0; i < kTokenCount; i++) {
        unichar ch = kTokenSEPs[i];
        for (NSUInteger p = 0; p < s.length; p++) {
            if ([s characterAtIndex:p] == ch) return i;
        }
    }
    return -1;
}

/* v3.1.7 #138-A：把发送端 NeteaseLyricsSource 用不可见 SEP 代替的 \n 还原成真 \n。
 * 依据 #137 实测：MediaRemote 只 trim \n 控制符，放行了这 10 种 Cf 类格式字符
 * （两端日志码点逐一对应、零丢字）。接收端认识全部 10 种，向后兼容轮换版 0.5-probe；
 * 正式发送端固定用 U+200B。这些字符人类不可见，但还原后歌词能直接按 \n 干净切开，
 * 不再依赖重叠切分/首页缓存（"两句挤一行"根治）。 */
static BOOL NPIsEndMark(NSString *s) {
    return [s isKindOfClass:[NSString class]]
        && s.length == 1
        && [s characterAtIndex:0] == NP_END_MARK;
}
static NSString *NPNormalizeSEP(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return s;
    NSMutableString *m = nil;
    for (int i = 0; i < kNormCount; i++) {
        NSString *sep = [NSString stringWithCharacters:&kNormSEPs[i] length:1];
        if ([s rangeOfString:sep].location != NSNotFound) {
            if (!m) m = [s mutableCopy];
            [m replaceOccurrencesOfString:sep withString:@"\n"
                                  options:0 range:NSMakeRange(0, m.length)];
        }
    }
    if (!m) return s;
    /* v3.1.8 #139-D：发送端若已带 \n（cur+SEP+\n+next），SEP 还原后会出现 \n\n。
     * 连续换行会让 componentsSeparatedByString:@"\n" 切出空段 → 段数>2 被误判
     * "已是本插件三行产物"而跳过。这里把连续 \n 折叠成单个，使归一化幂等：
     * 无论 MediaRemote 是否 trim 掉发送端的 \n，结果恒为干净的两行 cur\nnext。 */
    while ([m rangeOfString:@"\n\n"].location != NSNotFound) {
        [m replaceOccurrencesOfString:@"\n\n" withString:@"\n"
                              options:0 range:NSMakeRange(0, m.length)];
    }
    return [m copy];
}

static NSString *NPRecoverLines(NSString *raw) {
    NSString *tr = NPStripWS(raw);
    if (tr.length == 0) return nil;

    /* ① 源匹配 */
    for (NSString *src in [NSArray arrayWithObjects:sNPSourceTitleCur, sNPSourceTitlePrev, nil]) {
        if (![src isKindOfClass:[NSString class]] || src.length == 0) continue;
        if ([NPStripWS(src) isEqualToString:tr]
            && [src rangeOfString:@"\n"].location != NSNotFound)
            return src;
    }

    /* ② 后缀-前缀重叠切分（去空白域匹配） */
    if (sNPPrevRaw.length == 0) return nil;
    NSString *tp = NPStripWS(sNPPrevRaw);
    NSUInteger maxK = MIN(tp.length, tr.length);
    NSUInteger bestK = 0;
    for (NSUInteger k = maxK; k >= 3; k--) {
        if ([tp hasSuffix:[tr substringToIndex:k]]) { bestK = k; break; }
    }
    if (bestK < 3) return nil;
    /* 映射回原文：raw 中第 bestK 个非空白字符处切分 */
    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSUInteger wsIdx = 0, cutRaw = NSNotFound;
    for (NSUInteger i = 0; i < raw.length; i++) {
        if (![ws characterIsMember:[raw characterAtIndex:i]]) {
            wsIdx++;
            if (wsIdx == bestK) { cutRaw = i + 1; break; }
        }
    }
    if (cutRaw == NSNotFound || cutRaw >= raw.length) return nil;
    return [NSString stringWithFormat:@"%@\n%@",
            [raw substringToIndex:cutRaw], [raw substringFromIndex:cutRaw]];
}

/* ② 写入拦截核心：标记 label 收到两行歌词 → 三行富文本 + ghost（返回 YES=已接管）
 * v1.0 诊断期：sNPWriteEnabled=NO 挂起全部写入，纯观察 */
static BOOL NPProcessTitle(UILabel *tl, NSString *title, BOOL skipDedup);

/* 外层入口（hook 调用）：写开关 + 参数检查 + 同拍/同输入防抖 + 拍序滚动（只滚系统原文） */
static BOOL NPHandleLabelText(UILabel *tl, NSString *title) {
    @autoreleasepool {
        if (!sNPWriteEnabled) return NO;

        if (!tl || ![title isKindOfClass:[NSString class]] || title.length == 0) return NO;

        /* v1.2 同拍重复识别：系统同拍会多次写同一 plain 文本（layout 周期重写）——
         * 与当前拍相同 → 按上次结果放行（接管过=丢弃系统重写保住产物；透传过=照常透传）。
         * 1.1 的覆盖 bug：同拍重写绕过防抖 → 重叠切分算出"全文重叠"失败 →
         * 清缓存 + 系统 plain 覆盖我们的产物 → 显示回单行粘连 */
        /* v3.0.8 #127② 上次未接管的同文本不再直接短路：重试重组（首页源可能晚一拍就位）。
         * 关键：重试不滚拍序（保持 prev/cur，避免 prev==cur 导致重叠切分"全文重叠"失败），
         * 直接调 NPProcessTitle；上次接管过（Taken=YES）才照旧短路丢弃系统重写 */
        if ((sNPCurRaw && [title isEqualToString:sNPCurRaw])
            || (sNPLastRaw && [title isEqualToString:sNPLastRaw])) {
            if (sNPLastRawTaken) {
                return YES;
            }
            return NPProcessTitle(tl, title, YES);   // #127② 重试：跳过同输入防抖，不滚拍序
        }
        /* 拍序滚动：只滚系统原文（递归走 NPProcessTitle 不滚，产物不入拍序） */
        sNPPrevRaw = sNPCurRaw;
        sNPCurRaw  = [title copy];
        return NPProcessTitle(tl, title, NO);
    }
}

/* 提交一拍的基准状态：产物缓存 + 原始输入 + 拍序判据基准 + 三行标记。
 * 静默写入分支与动画分支共用，保证两条路径的基准更新完全一致（避免改一处漏一处）。
 * sepToken<0（系统重写抹掉 SEP）时不覆盖 token 基准，靠 cur 文本兜底。 */
static void NPCommitFrame(NSAttributedString *attr, NSString *title, NSString *cur,
                          NSInteger sepToken, BOOL keepThree) {
    sNPLastAttr = attr;
    sNPLastRaw = [title copy];
    sNPLastRawTaken = YES;
    sNPLastAnimatedCur = [cur copy];
    if (sepToken >= 0) sNPLastSepToken = sepToken;
    sNPKeepThree = keepThree;
}

/* 主体（外层与递归共用，无写开关/无拍序滚动） */
static BOOL NPProcessTitle(UILabel *tl, NSString *title, BOOL skipDedup) {
    @autoreleasepool {
        if (!tl || ![title isKindOfClass:[NSString class]] || title.length == 0) return NO;
        /* v3.1.8-probe #148-#2：归一化前先抓取 SEP 行号牌 token（归一化会抹掉 SEP）。
         * -1 表示原始串里没有已知 SEP（系统重写已抹掉/旧发送端），此时靠 cur 文本兜底。 */
        NSInteger sepToken = NPExtractSepToken(title);
        /* v3.1.7 #138-A：先把发送端用不可见 SEP 代替的 \n 还原，再走全部下游逻辑。
         * 放在去重之前，保证切分/NPCur/LastRaw/缓存一律用干净的 \n 串，彼此一致。 */
        title = NPNormalizeSEP(title);
        if (!skipDedup && sNPLastRaw && [title isEqualToString:sNPLastRaw]) {
            return sNPLastRawTaken;
        }

        UIFont *base = tl.font;
        if (!base) return NO;
        /* v3.1.5 #132-A 字号基准锁（滚雪球根治，父子同源）：
         * 旧逻辑 base.pointSize > sNPBaseFont.pointSize 时"升级"基准——本是为防系统
         * 缩字滚雪球；但 v3.1.3 放开 sc>1 放大后，当前句 1.2× 写进 attributedText，
         * UIKit 把放大字号回填 tl.font，下一拍读到放大的 base 就升级 sNPBaseFont，
         * 再放大 → 正反馈"越来越大"。改为首次锁定后永不更新，此后一律回退到锁定值。
         * 子级 NPBuildAttr 亦显式锚定 sNPBaseFont，父子同源，杜绝任何二次漂移。 */
        if (!sNPBaseFont) sNPBaseFont = base;
        else base = sNPBaseFont;

        NSArray *segs = [title componentsSeparatedByString:@"\n"];
        if (segs.count > 2) {                       // 已是本插件三行产物，勿二次加工
            sNPLastRaw = [title copy]; sNPLastRawTaken = YES;
            return YES;
        }
        if (segs.count < 2 || [(NSString *)segs[0] length] == 0) {   // 单行：真单行或被系统拍平
            NSString *rec = NPRecoverLines(title);   // v1.1 三级重组（源匹配+重叠切分）
            if (rec && ![rec isEqualToString:title]) {
                return NPProcessTitle(tl, rec, NO);    // 递归走两行标准流程（不滚拍序）
            }
            /* v1.2：重组失败不再清跨句缓存——连续性校验天然防串歌；清缓存曾被
             * "系统同拍重写→重组失败"路径反复触发，把 prev 链打断 → 永远降级两行 */
            sNPLastRaw = [title copy]; sNPLastRawTaken = NO;
            return NO;
        }
        NSString *cur  = segs[0];
        NSString *next = ([(NSString *)segs[1] length] > 0) ? segs[1] : nil;
        if (!next) {
            sNPLastRaw = [title copy]; sNPLastRawTaken = NO;
            return NO;
        }
        /* v3.1.8-probe3 #末句：next 是 034F 占位 = 这是末句拍。
         * 末句要滚上来当当前句(cur 已是末句文本)，第三行渲染空白。 */
        BOOL isEnd = NPIsEndMark(next);

        /* 方案 B：前一句缓存 + 连续性校验（上次下一句 == 本次当前句 → 连续）
         * v1.3：改去空白比较——歌词句首尾空白差异（"句B " vs "句B"）曾致链断
         * 永远降级两行 */
        NSString *prev = nil;
        if (sNPLastNext && [NPStripWS(sNPLastNext) isEqualToString:NPStripWS(cur)]) {
            prev = sNPLastCur;
        }
        sNPLastCur  = [cur copy];
        sNPLastNext = isEnd ? [cur copy] : [next copy];   /* #末句：不把 034F 占位写进缓存 */

        /* v1.9 字号策略（用户拍板）：删除 1.5 自适应测宽缩放——当前句 1.1×，
         * 前/下一句统一 0.8×。长句折行顶行风险回归，用户已知接受；
         * 若出现再单独对超长句做例外 */
        /* v3.1.8-probe3 #末句：末句时第三行渲染空白——倒数第二句(prev) / 末句(cur) / 空白。
         * NPBuildAttr 对空串安全（跳过内容、保留 \n 占位），故 @"": 即干净空白行。 */
        NSArray *linesArr;
        NSArray *scales;
        if (isEnd) {
            linesArr = (prev && prev.length > 0) ? @[prev, cur, @""] : @[cur, @""];
            scales   = (prev && prev.length > 0)
                ? @[@(kNPSmallScale), @(kNPCurScale), @(kNPSmallScale)]
                : @[@(kNPCurScale), @(kNPSmallScale)];
        } else {
            linesArr = (prev && prev.length > 0) ? @[prev, cur, next] : @[cur, next];
            scales   = (prev && prev.length > 0)
                ? @[@(kNPSmallScale), @(kNPCurScale), @(kNPSmallScale)]
                : @[@(kNPCurScale), @(kNPSmallScale)];
        }
        /* v1.7 当前句纯色：tl.textColor 是系统的次要灰（截图证实三行全灰）——
         * 同时 dump 系统色供诊断 */
        UIColor *fullColor = [UIColor labelColor];
        NSAttributedString *newAttr = NPBuildAttr(linesArr, scales, base, fullColor,
                                                  (prev && prev.length > 0) ? 1 : 0);
        if (!newAttr) return NO;

        sNPWriting = YES;                     // 写入窗口：挡住本插件的递归写入
        tl.numberOfLines = 3;
        tl.lineBreakMode = NSLineBreakByWordWrapping;
        /* v1.4：行数变更后主动触发高度重算——titleView 的 intrinsic 高度曾停在
         * 两行（44.5pt），第三行被 songDetails 高度约束裁剪 */
        [tl invalidateIntrinsicContentSize];
        {
            UIView *tvv = tl.superview;
            if (tvv) { [tvv invalidateIntrinsicContentSize]; [tvv setNeedsLayout]; }
        }

        /* 目标状态已达成 → 跳过（防 layout 重写循环刷动画） */
        if ([tl.attributedText isEqual:newAttr]) {
            NPSetDye(tl, (prev && prev.length > 0) ? 1 : 0);   /* v2.4 染色标记 */
            sNPLastRaw = [title copy]; sNPLastRawTaken = YES;
            sNPWriting = NO;
            return YES;
        }

        UIView *sup = tl.superview;
        NSTimeInterval now = CFAbsoluteTimeGetCurrent();
        /* v3.1.8-probe #148-#2：动画只在"真新拍"时滚。
         * curChanged：当前句文字变了（正常推进/切歌）。
         * tokenChanged：SEP 行号牌变了（相邻重复歌词，文字相同但 idx 不同）——解决"重复歌词被吞"。
         * 同一拍被系统重写（切深色模式重绘）：cur 同 + token 同 → 都不成立 → 静默写入不滚 ghost。
         * sepToken=-1（系统重写抹掉 SEP）时 tokenChanged 不成立，靠 curChanged 兜底。 */
        BOOL curChanged = (sNPLastAnimatedCur == nil) || ![cur isEqualToString:sNPLastAnimatedCur];
        BOOL tokenChanged = (sepToken >= 0 && sepToken != sNPLastSepToken);
        BOOL isNewVerse = curChanged || tokenChanged;
        BOOL firstSilent = sNPEnterFirstFrame;      // 进页首帧静默：只显示不滚
        BOOL canAnim = isNewVerse && !firstSilent
                       && (now - sNPLastAnimTime >= 0.3) && sNPLastAttr && sup;

        /* v3.1.8-probe2 #A：同拍重写保三行。
         * 系统在同一拍里反复重写 titleLabel（切深色模式/布局重算），传来的 title 常被拍平/错位，
         * 使 prev 链断裂 → 下面 !canAnim 分支会写"两行降级"，把刚画好的三行覆盖掉，
         * 这就是"进页经常两行、三行极少"的根因。
         * 判据：同拍(!isNewVerse) 且最近真实呈现是三行(sNPKeepThree) → 静默处理本次重写。
         *
         * v3.1.8-probe4 修正：切深色模式时系统会用默认字号把 label 重绘一遍（覆盖我们的富文本），
         * 上一版"整吞不写回"导致三行字号全变回系统默认。这里改为：若当前 attributedText 已被改
         * （isEqual 不成立）→ 静默写回 newAttr 恢复字号层级；不播动画、不更新任何持久状态
         * （prev 链/token/sNPKeepThree/动画时间基准/首帧标记全部保留），故既无 ghost 也不串拍。
         * 颜色用动态色 labelColor/NPDimColor，深色模式自动跟随，无需额外处理。 */
        if (!isNewVerse && sNPKeepThree) {
            /* v3.1.15-probe #两行退回三行：同拍重写必须用"上一拍已画好的三行富文本 sNPLastAttr"恢复，
             * 不能用当拍 newAttr。原因：同拍重写进来时 prev 链已被上一拍推进（sNPLastNext=上一拍next），
             * 而重写传来的 cur 仍是上一拍 cur，两者不等 → prev 判空 → newAttr 退化成两行。
             * 旧版写回 newAttr 就把刚画好的三行覆盖成两行 = 用户说的"进三行闪一下退回两行"。
             * sNPLastAttr 是上一拍 NPCommitFrame 提交的三行稳态富文本，恢复它即保持三行；
             * 染色标记按 sNPKeepThree(=YES) 固定为三行；不滚动画、不动任何持久状态。 */
            NSAttributedString *restoreAttr = sNPLastAttr;
            BOOL needRestore = restoreAttr && ![tl.attributedText isEqual:restoreAttr];
            if (needRestore) {
                sNPWriting = YES;                    // 写入窗口：挡住递归写入
                tl.attributedText = restoreAttr;     // 恢复上一拍三行富文本，不滚动画
                NPSetDye(tl, sNPKeepThree ? 1 : 0);  // 三行稳态的染色标记（sNPKeepThree 此时必为 YES）
                tl.textColor = fullColor;
                sNPWriting = NO;
            }
            return YES;
        }

        /* 走到这里才是真实处理（静默写入或动画）：此时才消费首帧标记、刷新动画时间基准。
         * 被整吞的同拍重写不触碰这两个状态，等同"没发生"。 */
        sNPEnterFirstFrame = NO;                    // 首帧标记一次性消费
        sNPLastAnimTime = now;

        if (!canAnim) {                       // 首帧/防抖窗口：清残留直接换
            CPCleanupGhosts(sup, tl);
            tl.attributedText = newAttr;
            NPSetDye(tl, (prev && prev.length > 0) ? 1 : 0);   /* v2.4 染色标记 */
            tl.textColor = fullColor;         /* v1.8 防 UIKit 同步污染（首字符色=灰0.6） */
            /* #148-#2：记录本拍为"已呈现"，供同拍重写比对（token 仅有效时更新）；
             * #A：静默写入也同步三行状态。 */
            NPCommitFrame(newAttr, title, cur, sepToken, (prev && prev.length > 0));
            sNPWriting = NO;
            return YES;
        }

        /* v3.1.12-probe D+逐行升降格·落点修复：三行各自独立动画，终点位置/字体/缩放
         * 与稳态 newAttr 逐行真实布局对齐(用 NPLineRects 复刻 NPDyeDraw 的 drawH 折行累加)，
         * 撤掉临时 label、显回稳态富文本时零位移，消除收尾抖动。
         * 旧cur(中,大白)→顶行小灰；旧next(底,小灰)→中行大白(核心渐变)；旧prev上移淡出；新next滑入。
         * 稳态富文本/字号锁定/染色/token/末句/深色模式/封面一律不碰。 */
        UIFont *smallF = NPFontForScale(kNPSmallScale);
        UIFont *curF   = NPFontForScale(kNPCurScale);

        /* 旧三行文本：从上一拍富文本按 \n 拆；空/不足则整块回退 */
        NSArray *oldLines = [[sNPLastAttr string] componentsSeparatedByString:@"\n"];
        NSString *oPrev = (oldLines.count > 0) ? oldLines[0] : nil;
        NSString *oCur  = (oldLines.count > 1) ? oldLines[1] : nil;
        NSString *oNext = (oldLines.count > 2) ? oldLines[2] : nil;

        UIColor *dimC  = NPDyeColorForStyle(tl.traitCollection.userInterfaceStyle);
        UIColor *fullC = [UIColor labelColor];
        CGRect tf = tl.frame;
        CGFloat dx = tf.origin.x, w = tf.size.width, ty = tf.origin.y;

        BOOL fullThree = (oPrev.length > 0 && oCur.length > 0 && oNext.length > 0
                          && prev.length > 0 && next.length > 0);  // 必须旧新都是完整三行

        /* 旧三行真实布局：必须在换 attributedText 前算（此刻 tl 仍是上一拍富文本，font/宽度一致）。
         * 复刻 NPDyeDraw 的 drawH 折行累加，得到与稳态逐行一致的 UIKit 块高度与位置。 */
        NSArray *oldRects = fullThree ? NPLineRects(tl, sNPLastAttr) : nil;

        /* 新富文本先装好但不显；动画期间交给临时 label 演出 */
        tl.attributedText = newAttr;
        NPSetDye(tl, (prev && prev.length > 0) ? 1 : 0);
        tl.textColor = fullColor;

        /* 新三行真实布局 = 动画终点基准（稳态显示时这三行的实际位置） */
        NSArray *newRects = fullThree ? NPLineRects(tl, newAttr) : nil;

        if (fullThree && oldRects.count >= 3 && newRects.count >= 3) {
            CPCleanupGhosts(sup, tl);  // 先清上一拍可能残留的临时行，避免叠加
            tl.alpha = 0.0;   // 稳态隐藏，交给临时 label；完成/中断都会显回

            CGRect oR0 = [oldRects[0] CGRectValue], oR1 = [oldRects[1] CGRectValue], oR2 = [oldRects[2] CGRectValue];
            CGRect nR0 = [newRects[0] CGRectValue], nR1 = [newRects[1] CGRectValue], nR2 = [newRects[2] CGRectValue];
            /* 终点=稳态真实块：旧cur→新顶(nR0,小灰)、旧next→新中(nR1,大白)、新next→新底(nR2,小灰)。
             * 用 center 定位 + 围绕中心 scale，位置与缩放解耦；收尾像素级对齐稳态，不再抖。
             * 字号靠 scale 模拟：smallF×1.5≈cur 视觉，curF×0.667≈small 视觉。 */
            CGFloat hO0 = oR0.size.height, hO1 = oR1.size.height, hO2 = oR2.size.height;
            CGFloat hN0 = nR0.size.height, hN1 = nR1.size.height, hN2 = nR2.size.height;
            CGFloat cx = dx + w / 2.0;
            CGFloat cO0 = ty + oR0.origin.y + hO0 / 2.0;   // 旧顶中心
            CGFloat cO1 = ty + oR1.origin.y + hO1 / 2.0;   // 旧中中心
            CGFloat cO2 = ty + oR2.origin.y + hO2 / 2.0;   // 旧底中心
            CGFloat cN0 = ty + nR0.origin.y + hN0 / 2.0;   // 新顶中心
            CGFloat cN1 = ty + nR1.origin.y + hN1 / 2.0;   // 新中中心
            CGFloat cN2 = ty + nR2.origin.y + hN2 / 2.0;   // 新底中心
            CGFloat sBig   = kNPCurScale  / kNPSmallScale; // 1.5
            CGFloat sSmall = kNPSmallScale / kNPCurScale;  // 0.667
            /* v3.1.13-probe 收尾贴齐：稳态 CoreText 绘制比临时 label 居中绘制高约 kNPTailLift，
             * 终点按各自字号上移对应量，切回稳态时墨迹重合、不再上抖。只调基准常量即可微调。 */
            CGFloat liftCur   = kNPTailLift;                              // 当前句(大字)终点
            CGFloat liftSmall = kNPTailLift * kNPSmallScale / kNPCurScale; // 前/下句(小字)终点

            // 旧 prev（顶·小灰）：淡出上移
            UILabel *lPrev = NPTempLine(sup, CGRectMake(dx, ty + oR0.origin.y, w, hO0), oPrev, smallF, dimC);
            // 旧 cur → 新顶行小灰：用 smallF 画，起点放大 1.5× 到「中行大白」视觉、中心在旧中；终点 scale 归 1、中心到新顶
            UILabel *lCur  = NPTempLine(sup, CGRectMake(dx, cO1 - hN0/2, w, hN0), oCur,  smallF, fullC);
            lCur.center = CGPointMake(cx, cO1);
            lCur.transform = CGAffineTransformMakeScale(sBig, sBig);
            // 旧 next → 新中行大白：用 curF 画，起点缩小 0.667× 到「底行小灰」视觉、中心在旧底；终点 scale 归 1、中心到新中（核心渐变）
            UILabel *lNext = NPTempLine(sup, CGRectMake(dx, cO2 - hN1/2, w, hN1), oNext, curF, dimC);
            lNext.center = CGPointMake(cx, cO2);
            lNext.transform = CGAffineTransformMakeScale(sSmall, sSmall);
            // 新 next → 新底行小灰：从旧底行下方滑入
            UILabel *nNext = NPTempLine(sup, CGRectMake(dx, ty + oR2.origin.y + hO2, w, hN2), next, smallF, dimC);
            nNext.center = CGPointMake(cx, cO2 + hO2 / 2.0 + hN2 / 2.0);

            [UIView animateWithDuration:0.35
                                  delay:0
                                options:(UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState)
                             animations:^{
                lPrev.center = CGPointMake(cx, cO0 - hO0);
                lPrev.alpha = 0.0;
                lCur.center = CGPointMake(cx, cN0 - liftSmall);   // 新顶=小字，上移贴齐稳态
                lCur.transform = CGAffineTransformIdentity;
                lCur.textColor = dimC;
                lNext.center = CGPointMake(cx, cN1 - liftCur);    // 新中=大字，上移贴齐稳态（核心）
                lNext.transform = CGAffineTransformIdentity;
                lNext.textColor = fullC;
                nNext.center = CGPointMake(cx, cN2 - liftSmall);  // 新底=小字，上移贴齐稳态
            } completion:^(BOOL finished) {
                [lPrev removeFromSuperview];
                [lCur  removeFromSuperview];
                [lNext removeFromSuperview];
                [nNext removeFromSuperview];
                tl.layer.transform = CATransform3DIdentity;
                tl.alpha = 1.0;
            }];
        } else {
            /* 非完整三行（降级两行/末句/旧文本缺失/布局取不到）：稳态富文本直接显示，不遗留临时 label。 */
            tl.alpha = 1.0;
            tl.layer.transform = CATransform3DIdentity;
        }
        /* #148-#2：滚过动画的这一拍记为新基准；#A：记录本拍是否真三行，供同拍重写保三行。 */
        NPCommitFrame(newAttr, title, cur, sepToken, (prev && prev.length > 0));
        sNPWriting = NO;
        return YES;
    }
}

/* ④ 进页时机（viewDidLoad/viewWillAppear 头文件确认存在）：标记兜底 + 延迟刷新 */
static void NPOnNowPlayingAppear(id vc) {
    @autoreleasepool {
        id npv = nil;
        @try { npv = [vc valueForKey:@"nowPlayingView"]; } @catch (...) {}
        id sdv = nil;
        @try { sdv = [npv valueForKey:@"songDetailsView"]; } @catch (...) {}
        id tv  = nil;
        @try { tv  = [sdv valueForKey:@"titleView"]; } @catch (...) {}
        if (tv) {
            id lb = nil;
            @try { lb = [tv valueForKey:@"titleLabel"]; } @catch (...) {}
            if (lb) {
                NPMarkLabel(lb);
                /* v3.0.9 #128③ 进页清歌词缓存：杜绝旧歌残留、歌词区先空白，
                 * 等系统写入当前句再重组（用户：宁可空白不显旧歌，有歌词必显当前句） */
                sNPLastAttr = nil;
                sNPLastCur  = nil;
                sNPLastNext = nil;
                sNPLastRaw  = nil;
                sNPLastRawTaken = NO;
                sNPPrevRaw  = nil;
                sNPCurRaw   = nil;
                /* v3.1.8-probe #148-#2：进页首帧静默 —— 第一拍只显示不滚动画（避免进页跳一下）。
                 * 同时清掉 token/动画基准，使进页后第一拍成为静默基准，后续同拍重写不滚。
                 * 注意：切深色模式是约束重设、不走本进页函数，故不影响 ghost 判据。 */
                sNPLastSepToken = -1;
                sNPLastAnimatedCur = nil;
                sNPEnterFirstFrame = YES;
                sNPKeepThree = NO;              /* #A：进页清空三行状态，首帧重新判定 */
                sNPWriting = YES;
                [(UILabel *)lb setAttributedText:nil];
                sNPWriting = NO;
            }
        }
        /* 延迟主动刷新（学 CarScrub 的 reloadData）：等 view 层级/布局建立。 */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                ((void(*)(id, SEL))objc_msgSend)(vc, @selector(reloadData));
            } @catch (...) {}

            /* v1.7 宽度放宽：系统 maximumTitleViewSize 约束了 titleView 宽度
             * （1.0 树 dump 实测 titleView 只用 327/385 宽）——改到 songDetails
             * 全宽，长句缩放可用宽度变大 */
            @try {
                UIView *nv = nil;
                @try { nv = [vc valueForKey:@"nowPlayingView"]; } @catch (...) {}
                id sdv = nil;
                @try { sdv = [nv valueForKey:@"songDetailsView"]; } @catch (...) {}
                if ([sdv isKindOfClass:[UIView class]]) {
                    NSValue *oldV = [(id)sdv valueForKey:@"maximumTitleViewSize"];
                    CGSize oldS = oldV ? [oldV CGSizeValue] : CGSizeZero;
                    CGFloat wNew = [(UIView *)sdv bounds].size.width;
                    if (wNew > oldS.width + 1) {
                        CGSize newS = CGSizeMake(wNew, MAX(oldS.height, 200));
                        [(id)sdv setValue:[NSValue valueWithCGSize:newS]
                                   forKey:@"maximumTitleViewSize"];
                        [(UIView *)sdv setNeedsUpdateConstraints];
                        [(UIView *)sdv setNeedsLayout];
                    }
                }
            } @catch (...) {}
        });
    }
}

/* ① 创建点标记：titleLabel 诞生地（头文件唯一创建点，实例化必中） */
%hook CPUITitleView

- (id)_createLabelWithTextAlignment:(long long)alignment {
    id lb = %orig;
    @try { NPMarkLabel(lb); } @catch (...) {}
    return lb;
}

/* v1.4 行数锁定②：约束重算时纠回 3（updateConstraints 头文件确认存在；
 * 系统曾把 numberOfLines 重置回 2，三行 attr 的第三行被裁）。nOL 只是上限，
 * 单行歌名场景显示一行不受影响 */
- (void)updateConstraints {
    %orig;
    @try {
        /* v3.1.1 #128 真固定(拆竞争者)：移除系统自动生成的 titleView 自身 height contentSize
         * 约束（日志实证 CPUITitleView.height==17.5 Hug:1000，required 级压过我方 999 锁高）。
         * 3.0.8 那版只把它 priority 降到 250，但系统每次 updateConstraints 会重建回 1000 → 无效。
         * 这里改成直接 removeConstraint 拆掉；配合 intrinsic 恒 59 + 锁高 required(1000)，
         * 让歌词区高度只由我方锁高约束决定，一句/三行/空句都恒 59，二三区 y 不再跑。 */
        NSMutableArray *toRemove = [NSMutableArray array];
        for (NSLayoutConstraint *c in [(UIView *)self constraints]) {
            @try {
                if ([NSStringFromClass([c class]) rangeOfString:@"ContentSize"].location == NSNotFound) continue;
                id first = [c valueForKey:@"firstItem"];
                id attr  = [c valueForKey:@"firstAttribute"];
                if (first == (UIView *)self && [attr isKindOfClass:[NSNumber class]]
                    && [(NSNumber *)attr integerValue] == 8 /* Height */) {
                    [toRemove addObject:c];
                }
            } @catch (...) {}
        }
        for (NSLayoutConstraint *c in toRemove) {
            [(UIView *)self removeConstraint:c];
        }
    } @catch (...) {}
    @try {
        id lb = nil;
        @try { lb = [(id)self valueForKey:@"titleLabel"]; } @catch (...) {}
        if ([lb isKindOfClass:[UILabel class]] && [(UILabel *)lb numberOfLines] != 3) {
            [(UILabel *)lb setNumberOfLines:3];
            [(UILabel *)lb invalidateIntrinsicContentSize];
            [(UIView *)self invalidateIntrinsicContentSize];
            [(UIView *)self setNeedsLayout];
        }
    } @catch (...) {}
}

/* v3.0.2 方案B：让 titleView 固有高度反映三行产物真实所需。
 * 根因(REA+日志实证)：系统 _updateNumberOfLines 只给 titleLabel 1/2 行，intrinsic 停在
 * 44.5pt；三行 Core Text 用 label.bounds.height 作 path，第三行画到 label 外压住下方
 * artistLabel(歌手名)。此处对 kNPDyeMark 标记的三行产物，按 attributedText 真实 bounding
 * 高度撑开 intrinsic，stackView 据此把歌手名那排往下推。仅标记产物生效，单行歌名不受影响。 */
- (CGSize)intrinsicContentSize {
    CGSize sz = %orig;
    @try {
        id lb = nil;
        @try { lb = [(id)self valueForKey:@"titleLabel"]; } @catch (...) {}
        if ([lb isKindOfClass:[UILabel class]]) {
            UILabel *tl = (UILabel *)lb;
            CGFloat w = (tl.bounds.size.width > 1.0) ? tl.bounds.size.width : sz.width;
            if (w < 1.0) w = 327.0;
            /* v3.1.1 #128 真固定(源头)：intrinsic 无条件恒返回三行满配 59。
             * 旧版带 marked && 含\n 条件——进页单行/切歌空句时不满足 → 返回系统 %orig(17.5)
             * → 系统据此生成 contentSize height==17.5 Hug:1000 → 歌词区塌成 17.5（用户实锤）。
             * 去掉条件恒 60：系统任何时刻重建 contentSize 约束，constant 都是 60，不再 17.5。
             * v3.1.4 #131-A：当前句倍率 1.4→1.2，三行满配回落约 49pt；框保持 60（不变，避免二三区 y 再动），留足余量。
             * 折行超长句需要更高时由锁高约束层处理，此处只保证下限恒定。 */
            sz.height = 60.0;
        }
    } @catch (...) {}
    return sz;
}

/* #122B: 日志实证 CPUITitleView.height 的 contentSize 约束 Hug:1000（抗拒被撑大），
 * 与 stackView 分配冲突导致 intrinsic 80 被压回 17.5~40.5pt。
 * 对三行标记产物降低 vertical content-hugging 到 250，让 stackView 愿意按 intrinsic 分配高度。 */
- (UILayoutPriority)contentHuggingPriorityForAxis:(UILayoutConstraintAxis)axis {
    UILayoutPriority p = %orig;
    @try {
        if (axis == UILayoutConstraintAxisVertical) {
            id lb = nil;
            @try { lb = [(id)self valueForKey:@"titleLabel"]; } @catch (...) {}
            if ([lb isKindOfClass:[UILabel class]]
                && objc_getAssociatedObject(lb, &kNPDyeMark)
                && [(UILabel *)lb attributedText].length > 0
                && [[(UILabel *)lb attributedText].string containsString:@"\n"]) {
                p = 250.0f;
            }
        }
    } @catch (...) {}
    return p;
}

/* v3.0.6 #125① 三分区锁定：titleView 锁宽（=stackView 实宽，随车机分辨率）+
 * 锁高（按当前字号历史最大内容需求=三行满配，非写死）+ 歌词框内垂直居中。
 * 1/2/3 行容器恒定 → 歌手/专辑 y 恒定。仅本插件三行产物（kNPDyeMark）生效。 */
- (void)layoutSubviews {
    %orig;
    @try {
        id lb = nil;
        @try { lb = [(id)self valueForKey:@"titleLabel"]; } @catch (...) {}
        if (![lb isKindOfClass:[UILabel class]]) return;
        UILabel *tl = (UILabel *)lb;
        /* v3.1.0 #129: 锁高/锁宽改用 kNPLabelMark（进页即打），不再等 kNPDyeMark（三行产物）。
         * 旧逻辑进页清缓存那帧无产物标记 → 整个 return → titleView 塌回系统 17.5 →
         * 二三区贴上来；唱出第一句标记才锁 → "伪固定"。改成进页第一帧就锁死。 */
        if (!objc_getAssociatedObject(tl, &kNPLabelMark)) return;
        UIView *sv = [(UIView *)self superview];
        CGFloat wFix = sv ? sv.bounds.size.width : 0;
        if (wFix < 100.0) return;

        /* 锁宽：幂等建约束，constant 跟随父级实宽 */
        NSLayoutConstraint *wc = objc_getAssociatedObject(self, &kNPW4WidthC);
        if (!wc) {
            wc = [NSLayoutConstraint constraintWithItem:(UIView *)self
                                              attribute:NSLayoutAttributeWidth
                                              relatedBy:NSLayoutRelationEqual
                                                 toItem:nil
                                              attribute:NSLayoutAttributeNotAnAttribute
                                             multiplier:1.0
                                               constant:wFix];
            ((NSLayoutConstraint *)wc).priority = 999;
            [(UIView *)self addConstraint:wc];
            objc_setAssociatedObject(self, &kNPW4WidthC, wc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (((NSLayoutConstraint *)wc).constant != wFix) ((NSLayoutConstraint *)wc).constant = wFix;

        /* 内容需求高（当前文本，宽基准=锁定宽）→ v3.0.7 #126③ 保底80、折行时长高、过后回80 */
        NSAttributedString *at = tl.attributedText;
        /* v3.1.18-probe #深色模式位置抖动：绘制源已锁 sNPLastAttr，但布局源还在读被系统拍平的
         * tl.attributedText——切模式瞬间字号回默认→needNow 62→57→off 0→1.5→三行整体弹动。
         * 这里把 needNow 源同样锁到稳态缓存，与绘制源同源：拍平那帧 needNow 不再变，off 恒 0。 */
        if (sNPLastAttr && sNPLastAttr.length > 0) at = sNPLastAttr;
        CGFloat needNow = 0;
        if (at.length > 0) {
            CGRect br = [at boundingRectWithSize:CGSizeMake(wFix, CGFLOAT_MAX)
                                         options:NSStringDrawingUsesLineFragmentOrigin
                                         context:nil];
            needNow = ceil(br.size.height);
        }
        /* v3.1.0 #129 真固定：歌词区恒定三行满配高度，不随当前行数/内容变。
         * 旧版 sNPLyricBoxH=needNow+6 随内容 37/53 伸缩→二三区跟着跑（用户："伪固定/到处跑"）。
         * 恒定 59（三行满配 contentH=53+余量）：1行/3行/空行都占 59，二三区 y 永远不变。
         * 折行超长句占更高被裁——用户已明确接受"极长句折行挡住下一句"。 */
        sNPLyricBoxH = 60.0;   /* v3.1.4 #131-A：当前句收到1.2×，框保持60（sdv 90 装得下 60+14.5+14.5=89）；1.4× 曾撑爆此框故收倍率而非缩框 */

        /* v3.0.7 #126④ titleLabel 锁宽：3.0.6 只锁了 titleView（428 生效），但真正绘制的
         * titleLabel 系统只给 318（D4 sysIntr 实锤）——锁到与 titleView 同宽，绘制画布随之变大 */
        NSLayoutConstraint *lc = objc_getAssociatedObject(tl, &kNPW4LabelWC);
        if (!lc) {
            lc = [NSLayoutConstraint constraintWithItem:tl
                                              attribute:NSLayoutAttributeWidth
                                              relatedBy:NSLayoutRelationEqual
                                                 toItem:nil
                                              attribute:NSLayoutAttributeNotAnAttribute
                                             multiplier:1.0
                                               constant:wFix];
            ((NSLayoutConstraint *)lc).priority = 999;
            [(UIView *)tl addConstraint:lc];
            objc_setAssociatedObject(tl, &kNPW4LabelWC, lc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (((NSLayoutConstraint *)lc).constant != wFix) ((NSLayoutConstraint *)lc).constant = wFix;
        /* x 兜底：锁宽后若系统把 tl 摆到 x≠0（右偏出容器），归左缘，保证 428 全部落在歌词区 */
        if (tl.superview == (UIView *)self
            && (tl.frame.origin.x > 0.5 || tl.frame.origin.x < -0.5)) {
            CGRect tf = tl.frame;
            tf.origin.x = 0;
            tl.frame = tf;
        }

        /* 锁高：幂等建约束，constant 跟随当前需求（保底80，非历史最大） */
        NSLayoutConstraint *hc = objc_getAssociatedObject(self, &kNPW4HeightC);
        if (!hc) {
            hc = [NSLayoutConstraint constraintWithItem:(UIView *)self
                                              attribute:NSLayoutAttributeHeight
                                              relatedBy:NSLayoutRelationEqual
                                                 toItem:nil
                                              attribute:NSLayoutAttributeNotAnAttribute
                                             multiplier:1.0
                                               constant:sNPLyricBoxH];
            ((NSLayoutConstraint *)hc).priority = 1000;   /* v3.1.1 #128 required：移除竞争者后成为唯一高度来源，1000 防再被顶 */
            [(UIView *)self addConstraint:hc];
            objc_setAssociatedObject(self, &kNPW4HeightC, hc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (((NSLayoutConstraint *)hc).priority != 1000) ((NSLayoutConstraint *)hc).priority = 1000;
        if (((NSLayoutConstraint *)hc).constant != sNPLyricBoxH) ((NSLayoutConstraint *)hc).constant = sNPLyricBoxH;

        /* v3.0.8 #127⑤ 把 titleView 自身 height 的 contentSize Hug 1000 → 250：
         * 日志实证 CPUITitleView.height==80 Hug:1000（required 级抗拒压缩）→
         * sdv=90 装不下 80+14.5+14.5 时 Auto Layout 优先压强度750的歌手/专辑行，
         * 歌手行被挤没只剩两分区。降到250后 stackView 可压 titleView 而非吞掉歌手行。 */
        for (NSLayoutConstraint *c in [(UIView *)self constraints]) {
            @try {
                NSString *cn = NSStringFromClass([c class]);
                id first = [c valueForKey:@"firstItem"];
                id attr = [c valueForKey:@"firstAttribute"];
                if (first == (UIView *)self && [cn rangeOfString:@"ContentSize"].location != NSNotFound
                    && [attr isKindOfClass:[NSNumber class]]
                    && [(NSNumber *)attr integerValue] == 8 /* Height */
                    && c.priority > 250.0) {
                    c.priority = 250.0;
                }
            } @catch (...) {}
        }

        /* v3.1.2 #130① 歌词框内垂直居中：off=(容器高-内容高)/2。
         * 3.1.0 之前顶部对齐 off=0 → 一行歌词时贴框顶(第一行)，用户要求居中(落到第二行)。
         * 容器恒 sNPLyricBoxH=59：单行 contentH≈18 → off≈20.5(中间行)；三行 contentH≈53 → off≈3(铺满)。
         * 外框 top 仍 -10 贴返回，此处只动框内 label 位置，二三区 y 不受影响。 */
        CGFloat off = (sNPLyricBoxH - needNow) / 2.0;
        if (off < 0.0) off = 0.0;
        for (NSLayoutConstraint *c in [(UIView *)self constraints]) {
            id first = nil; id attr = nil;
            @try { first = [c valueForKey:@"firstItem"]; } @catch (...) {}
            @try { attr = [c valueForKey:@"firstAttribute"]; } @catch (...) {}
            if (first == tl && [attr isKindOfClass:[NSNumber class]]
                && [(NSNumber *)attr integerValue] == 3 /* Top */) {
                if (c.constant != off) c.constant = off;
                break;
            }
        }

    } @catch (...) {}
}

%end

/* v1.4 行数锁定③：songDetails 行数重算后纠回 3（头文件确认存在；
 * 0.6 时零调用因整个写入流程是死的，现在流程已活） */
%hook CPUISongDetailsView

/* 方案A：抬高歌曲信息区高度硬闸（REA/Ghidra 实证硬值：
 *   maximumHeight: fontStyle==1→106pt / !=1→72pt
 *   minimumHeight: fontStyle==1→66pt / !=1→44pt
 * 落地公式 _constraintsForNowPlayingLayout:
 *   min(maximumHeightForTrackInfoFontStyle, maximumTitleViewSize.height) → constraintEqualToConstant
 * 现 maximumTitleViewSize.height 已撑到 200，但被 min() 取小值舍弃，三行仍被 106pt 卡住。
 * 这里直接抬高这道闸；用 MAX 只抬不降，两个 fontStyle 分支都抬，不依赖实际样式取值。 */
+ (CGFloat)maximumHeightForTrackInfoFontStyle:(NSInteger)style {
    CGFloat h = %orig;
    if (style == 1) return MAX(h, 150.0);
    return MAX(h, 110.0);
}

+ (CGFloat)minimumHeightForTrackInfoFontStyle:(NSInteger)style {
    CGFloat h = %orig;
    if (style == 1) return MAX(h, 100.0);
    return MAX(h, 80.0);
}

- (void)_updateNumberOfLines {
    %orig;
    @try {
        id tv = nil;
        @try { tv = [(id)self valueForKey:@"titleView"]; } @catch (...) {}
        id lb = nil;
        @try { lb = [tv valueForKey:@"titleLabel"]; } @catch (...) {}
        NSInteger sysNOL = [lb isKindOfClass:[UILabel class]] ? [(UILabel *)lb numberOfLines] : -1;
        if ([lb isKindOfClass:[UILabel class]] && sysNOL != 3) {
            [(UILabel *)lb setNumberOfLines:3];
            [(UILabel *)lb invalidateIntrinsicContentSize];
            @try { if (tv) { [(UIView *)tv invalidateIntrinsicContentSize]; [(UIView *)tv setNeedsLayout]; } } @catch (...) {}
        }
    } @catch (...) {}
}

/* v1.8 宽度钉死：1.7 进页一次性写入，系统 reloadData/布局重算会刷回 327×129
 * （日志实锤：三次进页读到的都是 {327,129}）。getter+setter 双 hook：
 * getter 每次被读都返回撑满值——系统 C 层绕 setter 直写 ivar 也拦得住；
 * setter 拦截系统刷回窄值改写。两路都不生效时进页写入仍是兜底 */
- (CGSize)maximumTitleViewSize {
    CGSize orig = %orig;
    @try {
        CGFloat w = [((UIView *)(id)self) bounds].size.width;
        if (w > orig.width + 1) {
            CGSize newS = CGSizeMake(w, MAX(orig.height, 200));
            return newS;
        }
    } @catch (...) {}
    return orig;
}

- (void)setMaximumTitleViewSize:(CGSize)size {
    @try {
        CGFloat w = [((UIView *)(id)self) bounds].size.width;
        if (w > size.width + 1) {
            size = CGSizeMake(w, MAX(size.height, 200));
        }
    } @catch (...) {}
    %orig(size);
}

/* #121: 父级真约束修正——height 下限抬高 + top 上移，每次布局确保落地（内部幂等，只改一次） */
- (void)layoutSubviews {
    %orig;
    @try { NPPatchSongConstraints((UIView *)self); } @catch (...) {}
}

%end

/* ② 写入终点拦截：全局 UILabel hook，仅带标记 label 生效（噪音≈0）
 *    不管系统内部怎么调度（snapshot→manager→songDetails→titleView→label），
 *    文本写进 UILabel 必走这两个 setter */
%hook UILabel

/* v2.4 绘制层按行染色：仅本插件三行产物（kNPDyeMark）接管——
 * 系统 render 对该 label 用 textColor、无视 attr 前景色（证据链见 NPDyeDraw），
 * Core Text 自绘按行给色：当前句 labelColor、前后句 40% 灰 */
- (void)drawTextInRect:(CGRect)rect {
    if (objc_getAssociatedObject(self, &kNPDyeMark)) {
        if (NPDyeDraw((UILabel *)self, rect)) return;      // 染色自绘接管
    }
    %orig;
}

/* v3.0.8 #127① 拦死关联判定：系统写入内容与"我们当前显示的歌词"相关才顶住（同拍重写）；
 * 无关（切歌歌名/新歌首拍/全新文本）放行——旧版无差别顶住导致切歌留旧歌、新歌等一句。 */
static BOOL NPBlockIsRelated(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return NO;
    /* v3.1.7 #138-B：系统写入文本可能带发送端的不可见 SEP，先归一化再去空白比对，
     * 否则 SEP 卡在句中让前缀/包含判定失败 → 误判"无关"放行、覆盖三行产物 */
    NSString *t = NPStripWS(NPNormalizeSEP(text));
    if (t.length < 2) return YES;              /* 极短文本（🅴/符号）视为同拍装饰，照旧顶住 */
    /* 与上次产物纯文本比对：产物含当前句+下一句，命中即同拍重写 */
    NSString *prod = NPStripWS(sNPLastAttr.string ?: @"");
    if (prod.length >= 2 && ([prod rangeOfString:t].location != NSNotFound
                             || [t rangeOfString:prod].location != NSNotFound)) return YES;
    /* 与当前句/下一句任一句高度重叠（≥4字前缀）也算相关 */
    for (NSString *ref in @[ sNPLastCur ?: @"", sNPLastNext ?: @"" ]) {
        NSString *r = NPStripWS(ref);
        NSUInteger k = MIN(6, MIN(r.length, t.length));
        if (k >= 4 && [[r substringToIndex:k] isEqualToString:[t substringToIndex:k]]) return YES;
    }
    return NO;                                 /* 无关：切歌/新拍，放行 */
}

- (void)setText:(NSString *)text {
    if (!sNPWriting && objc_getAssociatedObject(self, &kNPLabelMark)) {
        if (![NSThread isMainThread]) {       // UI 操作收敛主线程：先透传再异步接管
            %orig;
            NSString *t = [text copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([t isKindOfClass:[NSString class]])
                    NPHandleLabelText((UILabel *)self, t);
            });
            return;
        }
        if (NPHandleLabelText((UILabel *)self, text)) return;  // 已接管
        /* v3.0.8 #127① 只有"与当前歌词相关"的系统重写才顶住（保三行产物）；
         * 切歌歌名/新拍等无关文本放行——不再留旧歌、不再阻塞新歌词上屏 */
        if (sNPWriteEnabled && sNPLastAttr.length > 0 && NPBlockIsRelated(text)) {
            sNPWriting = YES;
            [(UILabel *)self setAttributedText:sNPLastAttr];
            sNPWriting = NO;
            return;
        }
        /* v3.1.23-probe ② 切歌旧缓存清空：与 A 歌产物无关的单行歌名 = 切歌窗口，
         * 清 A 歌缓存后放行 %orig → 歌词区正常先显示新歌歌名，再到第一拍歌词；
         * 旧歌不再残留、也不再被画进被压矮的单行框（① 缓存一致性门控兜底）。 */
        BOOL relatedCut = NPBlockIsRelated(text);
        if (sNPWriteEnabled && !relatedCut
            && [text isKindOfClass:[NSString class]]
            && [text rangeOfString:@"\n"].location == NSNotFound
            && sNPLastAttr.length > 0) {
            NPCutStaleClear((UILabel *)self);
        }
        %orig;
        return;
    }
    %orig;
}

- (void)setAttributedText:(NSAttributedString *)text {
    if (!sNPWriting && text && objc_getAssociatedObject(self, &kNPLabelMark)) {
        if (![NSThread isMainThread]) {
            %orig;
            NSString *s = [[text string] copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                if ([s isKindOfClass:[NSString class]])
                    NPHandleLabelText((UILabel *)self, s);
            });
            return;
        }
        if (NPHandleLabelText((UILabel *)self, [text string])) return;
        /* v3.0.8 #127① 同上：只有相关重写才顶住，无关（切歌/新拍）放行 */
        if (sNPWriteEnabled && sNPLastAttr.length > 0 && NPBlockIsRelated([text string])) {
            sNPWriting = YES;
            [(UILabel *)self setAttributedText:sNPLastAttr];
            sNPWriting = NO;
            return;
        }
        /* v3.1.23-probe ② 同上：切歌单行歌名清旧缓存后放行 %orig */
        NSString *cutStr = [text string];
        BOOL relatedCut = NPBlockIsRelated(cutStr);
        if (sNPWriteEnabled && !relatedCut
            && [cutStr isKindOfClass:[NSString class]]
            && [cutStr rangeOfString:@"\n"].location == NSNotFound
            && sNPLastAttr.length > 0) {
            NPCutStaleClear((UILabel *)self);
        }
        %orig;
        return;
    }
    %orig;
}

/* ⑤ layout：仅接管已标记歌词 label */
- (void)layoutSubviews {
    %orig;
    @try {
        UILabel *tl = (UILabel *)self;
        BOOL marked = objc_getAssociatedObject(self, &kNPLabelMark) != nil;

        NSString *raw = tl.text;
        if (raw.length == 0) {
            NSAttributedString *a = tl.attributedText;
            if ([a isKindOfClass:[NSAttributedString class]]) raw = [a string];
        }
        if (raw.length == 0) {
            return;
        }
        if (!marked) return;

        NPHandleLabelText(tl, raw);
    } @catch (...) {}
}

%end

/* ④ 进页时机 hook（头文件确认 viewDidLoad/viewWillAppear: 存在） */
%hook CPUINowPlayingViewController

- (void)viewDidLoad {
    %orig;
    NPOnNowPlayingAppear((id)self);
}

- (void)viewWillAppear:(_Bool)appear {
    %orig;
    NPOnNowPlayingAppear((id)self);
}

%end

