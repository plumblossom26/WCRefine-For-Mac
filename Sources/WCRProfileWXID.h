#import <Foundation/Foundation.h>

#import "WCRPatchProfiles.h"

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString *const kWCRProfileWXIDEnabledDefaultsKey;

/// 非好友资料页显示 wxid，并与私密好友资料页伪装共享同一个
/// ProfileViewModelBase::NotifyDataUpdated Hook。
/// - 点击群内非好友头像打开资料页时，在其资料页原生「微信号」行展示对方的 wxid，
///   支持直接选中/复制；对已被私密好友隐藏的联系人绝不泄露 wxid。
/// - 同时在内存中记录最近查看过的资料页（跳过私密好友），供群成员屏蔽选择器快速勾选。

BOOL WCRProfileWXIDSupportsProfile(const WCRPatchProfile * _Nullable profile);

/// 用户偏好：是否在非好友资料页显示 wxid。默认开启。
BOOL WCRProfileWXIDEnabled(void);
void WCRProfileWXIDSetEnabled(BOOL enabled);

/// 安装/卸载非好友资料页 wxid 消费者（与私密好友消费者共享底层 Hook）。
BOOL WCRProfileWXIDInstall(const WCRPatchProfile * _Nullable profile, NSError **error);
BOOL WCRProfileWXIDUninstall(NSError **error);
BOOL WCRProfileWXIDIsInstalled(void);

/// 最近查看过的联系人资料（新→旧），每项含 wxid、nickName、lastSeen。
/// 自动过滤私密好友。
NSArray<NSDictionary<NSString *, NSString *> *> *WCRProfileWXIDRecentProfiles(void);
void WCRProfileWXIDClearRecentProfiles(void);

#ifdef __cplusplus
extern "C" {
#endif

/// 私密好友资料页伪装回调：enter 返回 YES 表示该资料页属于私密好友并已完成伪装；
/// leave 在原函数返回后恢复原始字段。
typedef BOOL (*WCRProfileDisguiseEnterFn)(void * _Nullable vm, void * _Nullable * _Nullable stateOut);
typedef void (*WCRProfileDisguiseLeaveFn)(void * _Nullable state);

void WCRProfileWXIDSetPrivateDisguiseCallbacks(WCRProfileDisguiseEnterFn _Nullable enterFn,
                                               WCRProfileDisguiseLeaveFn _Nullable leaveFn);
BOOL WCRProfileWXIDAcquirePrivateDisguise(const WCRPatchProfile * _Nullable profile,
                                          NSError **error);
void WCRProfileWXIDReleasePrivateDisguise(void);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
