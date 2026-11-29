//
//  SLIconCache.mm - 英雄/召唤师图标缓存（改为纯本地，随包打包）
//
//  原来是按需从 game.gtimg.cn 现拉（heroimg / summonero），
//  首帧没有网络权限就整片空白，还会弹「无限局域网」授权。
//  现在图标全部在 App 内 icons/hero/<id>.png 与 icons/summoner/<id>.png，
//  纯本地解码，一个网络请求都不发。
//

#import "SLIconCache.h"
#import <objc/objc-sync.h>

static SLIconCache* SLIconCache共用实例 = nil;

// 召唤师图标 ID 重映射（老 ID → 新图 ID）
static unsigned 召唤师ID重映射(unsigned id) {
    switch (id) {
        case 80106: return 80107;
        case 80111: return 80110;
        case 80113: return 80115;
        case 80122: return 80115;
        case 80114: return 80103;
        case 80116: return 80104;
        case 80117: return 80118;
        case 80120: return 80118;
        case 80123: return 80104;
        default:    return id;
    }
}

// NSData → MTLTexture（缩到 ≤96，BGRA8Unorm）
static id 建纹理(NSData* 数据) {
    if ([数据 length] < 0x40) return nil;
    UIImage* 图 = [UIImage imageWithData:数据];
    if (!图) return nil;
    CGImageRef cg = 图.CGImage;
    if (!cg) return nil;
    size_t 宽 = CGImageGetWidth(cg);
    size_t 高 = CGImageGetHeight(cg);
    if (!宽 || !高 || 宽 > 0x400 || 高 > 0x400) return nil;

    // 超过 96 缩到 96
    if (宽 > 0x60 || 高 > 0x60) {
        float 大边 = 宽 > 高 ? (float)宽 : (float)高;
        float 比例 = 96.0f / 大边;
        宽 = (size_t)((float)宽 * 比例);
        高 = (size_t)((float)高 * 比例);
        if (!宽) 宽 = 1;
        if (!高) 高 = 1;
    }

    void* 像素 = calloc(4 * 宽 * 高, 1);
    if (!像素) return nil;
    CGColorSpaceRef 色域 = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(像素, 宽, 高, 8, 4 * 宽, 色域, 0x4001);
    CGColorSpaceRelease(色域);
    if (!ctx) { free(像素); return nil; }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 宽, 高), cg);

    id 纹理 = nil;
    id<MTLDevice> 设备 = MTLCreateSystemDefaultDevice();
    if (设备) {
        MTLTextureDescriptor* 描述 = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:(MTLPixelFormat)70   // BGRA8Unorm
            width:宽 height:高 mipmapped:NO];
        描述.usage = MTLTextureUsageShaderRead;   // 1
        描述.storageMode = MTLStorageModeShared;  // 0
        id<MTLTexture> tex = [设备 newTextureWithDescriptor:描述];
        if (tex) {
            MTLRegion 区域 = MTLRegionMake2D(0, 0, 宽, 高);
            [tex replaceRegion:区域 mipmapLevel:0 withBytes:像素 bytesPerRow:4 * 宽];
            纹理 = tex;
        }
    }
    CGContextRelease(ctx);
    free(像素);
    return 纹理;
}

// 从主 bundle 的 icons/<子目录>/<名字>.png 读一张纹理。
// 注意：CDN 上很多图其实是 PNG 但挂在 .jpg 路径下，所以我们统一存成 .png，
// UIImage 只按内容解码，不看扩展名。
static id 读本地图标(NSString* 子目录, NSString* 名字) {
    if (!子目录.length || !名字.length) return nil;
    NSBundle* 包 = [NSBundle mainBundle];
    NSString* 目录 = [@"icons" stringByAppendingPathComponent:子目录];
    NSString* 路径 = [包 pathForResource:名字 ofType:@"png" inDirectory:目录];
    if (!路径) 路径 = [包 pathForResource:名字 ofType:nil inDirectory:目录];
    if (!路径) return nil;
    NSData* 数据 = [NSData dataWithContentsOfFile:路径];
    if (!数据) return nil;
    return 建纹理(数据);
}

@implementation SLIconCache

+ (instancetype)共用 {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SLIconCache共用实例 = [SLIconCache new];
        SLIconCache共用实例.纹理表 = [NSMutableDictionary dictionary];
        SLIconCache共用实例.下载中 = [NSMutableSet set];
        SLIconCache共用实例.失败次数 = [NSMutableDictionary dictionary];
        SLIconCache共用实例.下次试 = [NSMutableDictionary dictionary];
    });
    return SLIconCache共用实例;
}

// 后台把 icons/ 下所有图预先解码成纹理，整批合并进纹理表。
// 绘制线程只做字典读，不会再在帧里同步解码，避免"敌方头像一出现就卡一下"。
+ (void)预载全部图标 {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSBundle* 包 = [NSBundle mainBundle];
                NSMutableDictionary* 新表 = [NSMutableDictionary dictionary];
                NSArray* 目录s = @[@"icons/hero", @"icons/summoner"];
                for (NSString* 子目录 in 目录s) {
                    BOOL 是英雄 = [子目录 hasSuffix:@"hero"];
                    for (NSString* 路径 in [包 pathsForResourcesOfType:@"png" inDirectory:子目录]) {
                        NSString* 名 = [[路径 lastPathComponent] stringByDeletingPathExtension];
                        if (!名.length) continue;
                        NSString* 键 = [NSString stringWithFormat:@"%@%@", 是英雄 ? @"h" : @"s", 名];
                        NSData* 数据 = [NSData dataWithContentsOfFile:路径];
                        if (!数据) continue;
                        id 纹理 = 建纹理(数据);
                        if (纹理) 新表[键] = 纹理;
                    }
                }
                NSMutableDictionary* 表 = [SLIconCache 共用].纹理表;
                @synchronized (表) {
                    [表 addEntriesFromDictionary:新表];
                }
                NSLog(@"[SLIconCache] 预载完成：%lu 个图标", (unsigned long)新表.count);
            }
        });
    });
}

// 保留旧接口签名（调用方不变），URL 参数直接忽略：只按 key 在本地找。
// key 形如 "h105"（英雄 105）、"s80107"（召唤师 80107）。
- (id)纹理:(NSString*)键 URL:(NSString*)URL {
    (void)URL;
    if (!键.length) return nil;

    // 纹理表会被后台预载线程写入，读也要加锁（NSMutableDictionary 不是线程安全的）
    @synchronized (self.纹理表) {
        id 已有 = self.纹理表[键];
        if (已有) return 已有;
    }

    // 本地也没有 → 记一次缺失，之后同 key 不再重复查磁盘
    @synchronized (self.失败次数) {
        if (self.失败次数[键]) return nil;
    }

    NSString* 子目录 = nil;
    NSString* 名字 = nil;
    if ([键 hasPrefix:@"h"]) {
        子目录 = @"hero";
        名字 = [键 substringFromIndex:1];
    } else if ([键 hasPrefix:@"s"]) {
        子目录 = @"summoner";
        名字 = [键 substringFromIndex:1];
    }
    if (!子目录 || !名字.length) return nil;

    id 纹理 = 读本地图标(子目录, 名字);
    if (纹理) {
        @synchronized (self.纹理表) {
            self.纹理表[键] = 纹理;
        }
    } else {
        @synchronized (self.失败次数) {
            self.失败次数[键] = @1;
        }
    }
    return 纹理;
}

- (id)英雄:(int)英雄ID {
    if (英雄ID <= 0) return nil;
    return [self 纹理:[NSString stringWithFormat:@"h%d", 英雄ID] URL:nil];
}

- (id)召唤师:(int)召唤ID {
    if (召唤ID <= 0) return nil;
    unsigned 映射后 = 召唤师ID重映射((unsigned)召唤ID);
    return [self 纹理:[NSString stringWithFormat:@"s%u", 映射后] URL:nil];
}

@end
