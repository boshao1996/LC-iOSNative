// LCNPPet.h
// LC原生插件（LC-iOSNative）宠物商店：悬浮球可换宠物形象。
// 两个免费源：Codex Pets（codex-pets.net，精灵图包）与
// Clawd 官方（clawd-themes，主题包）。不选宠物就是原圆球，
// 选中后只换球的外观动画，手势/吸附/闲置逻辑全走原悬浮球。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 宠物选择变化（选中/切回圆球/删除当前）后发出，悬浮球据此换外观。
extern NSString *const LCNPPetSelectionDidChangeNotification;

@interface LCNPPet : NSObject

/// 当前选中宠物名；nil 表示默认圆球。
+ (nullable NSString *)selectedPetName;

/// 当前选中宠物的待机动画帧与每帧时长（秒）。无选中/文件损坏
/// 返回 NO，调用方回落圆球。结果进程内缓存，选择变化自动失效。
+ (BOOL)selectedPetFrames:(NSArray<UIImage *> *_Nullable *_Nullable)frames
                   delays:(NSArray<NSNumber *> *_Nullable *_Nullable)delays;

@end

/// 宠物商店页（悬浮球设置页进入）。
@interface LCNPPetStoreViewController : UITableViewController
@end

NS_ASSUME_NONNULL_END
