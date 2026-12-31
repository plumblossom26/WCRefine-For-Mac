#import <Foundation/Foundation.h>

#import "WCRPatchProfiles.h"

NS_ASSUME_NONNULL_BEGIN

/// 普通微信群（@chatroom）别人主动退群时，微信服务端不下发 10000/10002 系统消息，
/// 仅通过 ModContact 同步更新本地群成员表。本模块挂钩 ChatroomStorage::batchUpdateChatrooms，
/// 在写库前通过 getChatroomsByNames 读取旧成员表做差量对比，检出退群成员后经
/// WCRGroupLeaveConsumeMemberDeparture 渲染与去重，再调用 MessageMgr::addLocalMsg
/// 写入本地 10000 灰字提示（支持蓝字资料链接）。
/// 仅在已登记并经序言校验的微信构建上启用，绝不猜测地址。

BOOL WCRGroupLeaveMemberHookSupportsProfile(const WCRPatchProfile * _Nullable profile);
BOOL WCRGroupLeaveMemberHookInstall(const WCRPatchProfile * _Nullable profile,
                                    NSError * _Nullable * _Nullable error);
BOOL WCRGroupLeaveMemberHookUninstall(NSError * _Nullable * _Nullable error);
BOOL WCRGroupLeaveMemberHookIsInstalled(void);

/// 查询指定群的成员列表（每项含 wxid、displayName）。
/// 仅在退群监控 Hook 捕获到群存储或群快照后可用，不可用时返回空数组。
NSArray<NSDictionary<NSString *, NSString *> *> *WCRGroupLeaveQueryRoomMembers(NSString * _Nullable groupID);

NS_ASSUME_NONNULL_END
