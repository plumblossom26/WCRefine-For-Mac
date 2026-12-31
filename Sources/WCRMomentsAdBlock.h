#import <Foundation/Foundation.h>

#import "WCRPatchProfiles.h"

NS_ASSUME_NONNULL_BEGIN

/// 朋友圈时间线共享过滤 Hook（服务于「禁用朋友圈广告」「朋友圈关键词屏蔽」与「私密好友」的隐藏密友朋友圈）。
/// 三个功能共用 snsBuildFeedVMs / snsAddSingleItem 两个入口，按活跃状态管理底层 inline hook，
/// 互不冲突且均只在视图模型构建/插入阶段过滤，绝不修改微信本地数据库。

typedef BOOL (*WCRMomentsTimelineFilterPredicate)(const void *itemSharedPtr);

/// 当前构建是否支持禁用朋友圈广告（需要 snsBuildFeedVMs 或 snsAddSingleItem 入口）。
BOOL WCRMomentsAdBlockSupportsProfile(const WCRPatchProfile * _Nullable profile);

/// 当前「禁用朋友圈广告」是否处于生效状态。
BOOL WCRMomentsAdBlockIsInstalled(void);

/// 开启禁用朋友圈广告；若 wechat.dylib 尚未映射或构建未适配，返回 NO 并填充 error。
BOOL WCRMomentsAdBlockInstall(const WCRPatchProfile * _Nullable profile,
                              NSError * _Nullable * _Nullable error);

/// 关闭禁用朋友圈广告；仅当私密好友与关键词屏蔽也均未占用朋友圈时间线 Hook 时才卸载底层 inline hook。
BOOL WCRMomentsAdBlockUninstall(NSError * _Nullable * _Nullable error);

/// 当前构建是否支持朋友圈关键词屏蔽（与禁用朋友圈广告共用时间线入口）。
BOOL WCRMomentsKeywordBlockSupportsProfile(const WCRPatchProfile * _Nullable profile);

/// 当前「朋友圈关键词屏蔽」是否处于生效状态。
BOOL WCRMomentsKeywordBlockIsInstalled(void);

/// 开启朋友圈关键词屏蔽；若 wechat.dylib 尚未映射或构建未适配，返回 NO 并填充 error。
BOOL WCRMomentsKeywordBlockInstall(const WCRPatchProfile * _Nullable profile,
                                   NSError * _Nullable * _Nullable error);

/// 关闭朋友圈关键词屏蔽；仅当其他功能也均未占用朋友圈时间线 Hook 时才卸载底层 inline hook。
BOOL WCRMomentsKeywordBlockUninstall(NSError * _Nullable * _Nullable error);

/// 解析用户输入的关键词文本（支持换行、中英文逗号、中英文分号分隔；去空白、大小写不敏感去重）。
NSArray<NSString *> *WCRMomentsKeywordParseInput(NSString * _Nullable rawText);

/// 读取 / 更新已保存的屏蔽关键词列表（同步刷新内存匹配表）。
NSArray<NSString *> *WCRMomentsKeywordList(void);
void WCRMomentsKeywordSetList(NSArray<NSString *> * _Nullable keywords);
void WCRMomentsKeywordReloadFromDefaults(void);

/// 纯文本匹配辅助（不区分大小写子串匹配，供测试与过滤共用）。
BOOL WCRMomentsTextMatchesKeywords(NSString * _Nullable text,
                                   NSArray<NSString *> * _Nullable keywords);

/// 私密好友模块注册/注销朋友圈动态过滤谓词（共享同一组底层 inline hook）。
/// outBuildOk / outAddOk 返回对应入口是否已成功挂载，供状态检查展示。
void WCRMomentsTimelineAcquirePrivateFilter(const WCRPatchProfile * _Nullable profile,
                                            WCRMomentsTimelineFilterPredicate _Nullable predicate,
                                            BOOL * _Nullable outBuildOk,
                                            BOOL * _Nullable outAddOk);
void WCRMomentsTimelineReleasePrivateFilter(void);

/// 纯内存判定辅助：判断一个 SnsDataItem 指针是否为朋友圈广告（供单元测试直接验证）。
BOOL WCRMomentsItemPointerIsAd(const void * _Nullable item, size_t itemBytes);

NS_ASSUME_NONNULL_END
