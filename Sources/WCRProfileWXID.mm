#import "WCRProfileWXID.h"

#import "WCRCodePatch.h"
#import "WCRContactName.h"
#import "WCRLibcppString.h"
#import "WCRX86Hook.h"

#import <Foundation/Foundation.h>
#import <libkern/OSCacheControl.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <os/log.h>
#import <sys/mman.h>

#include <atomic>
#include <cctype>
#include <cstdint>
#include <cstring>
#include <ctime>
#include <mutex>
#include <string>
#include <vector>

NSString *const kWCRProfileWXIDEnabledDefaultsKey = @"WCRefineMacProfileStrangerWXIDEnabled";

@protocol WCRPrivateFriendBridgeProfileLookup <NSObject>
+ (BOOL)shouldConcealUsername:(NSString *)username;
@end

static BOOL WCRProfileConcealsUsername(NSString *username) {
    if (!username.length) return NO;
    static Class<WCRPrivateFriendBridgeProfileLookup> bridge = nil;
    static BOOL responds = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        bridge = NSClassFromString(@"WCRPrivateFriendBridge");
        responds = bridge != nil && [bridge respondsToSelector:@selector(shouldConcealUsername:)];
    });
    return responds ? [bridge shouldConcealUsername:username] : NO;
}

namespace {

// ProfileViewModelBase & ProfileData 布局（270692 / 270860 / 270861 arm64 & x86_64）。
constexpr size_t kDefaultProfileVMDataPtrOffset = 0x188;
constexpr size_t kProfileDataMinReadSize = 0x4c0;
constexpr size_t kProfileDataContactUsernameOffset = 0x38;
constexpr size_t kProfileDataContactTypeOffset = 0x80;
constexpr size_t kProfileDataDisplayNameOffset = 0x98;
constexpr size_t kProfileDataNickNameOffset = 0xb0;
constexpr size_t kProfileDataTargetUsernameOffset = 0x4a0;
constexpr uint32_t kContactTypeFriendMask = 0x01u;

// ProfileViewModelBase vtable[5] (+0x28) = BuildHeaderData(ProfileHeaderUi* sret, vm).
// ProfileHeaderUi 布局：+0x100 为微信号 std::string（24 字节），+0x118 为可复制/展示标志（1 字节）。
constexpr size_t kBuildHeaderVtableIndex = 5;
constexpr size_t kShadowVtableSlots = 32;
constexpr size_t kHeaderWeChatIDOffset = 0x100;
constexpr size_t kHeaderShowWeChatIDOffset = 0x118;
constexpr size_t kHeaderMinSize = 0x120;
constexpr size_t kMaxWXIDBytes = 128;
constexpr size_t kMaxRecentProfiles = 64;

using NotifyDataUpdatedFn = void (*)(void *vm);
using StringAssignFn = void (*)(void *destination, const void *source);

struct InlineHookSlot {
#if defined(__x86_64__)
    WCRX86Hook x86 = {};
#else
    uint8_t *entry = nullptr;
    uint8_t saved[16] = {};
    void *trampoline = nullptr;
    uintptr_t trampolineEntry = 0;
#endif
    std::atomic<bool> installed{false};

    template <typename Fn>
    Fn original() const {
#if defined(__x86_64__)
        return x86.original<Fn>();
#else
        return reinterpret_cast<Fn>(trampoline);
#endif
    }
};

struct RecentProfileRecord {
    std::string wxid;
    std::string nickName;
    time_t lastSeen;
};

struct ActiveBuildHeaderContext {
    void *vm = nullptr;
    void **origVtable = nullptr;
    void *origBuildHeader = nullptr;
    std::string wxid;
    bool active = false;
};

std::mutex gHookMutex;
InlineHookSlot gNotifyHook;
std::atomic<bool> gStrangerWXIDActive{false};
bool gPrivateDisguiseHeld = false;
std::atomic<size_t> gProfileVMDataPtrOffset{kDefaultProfileVMDataPtrOffset};
std::atomic<StringAssignFn> gStringAssign{nullptr};
std::atomic<WCRProfileDisguiseEnterFn> gDisguiseEnter{nullptr};
std::atomic<WCRProfileDisguiseLeaveFn> gDisguiseLeave{nullptr};

std::mutex gRecentMutex;
std::vector<RecentProfileRecord> gRecentProfiles;

thread_local void *tShadowVtable[kShadowVtableSlots] = {};
thread_local ActiveBuildHeaderContext tBuildHeaderCtx;

os_log_t ProfileLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.wcrefine.mac", "profile-wxid");
    });
    return log;
}

NSError *ProfileError(NSString *message) {
    return [NSError errorWithDomain:@"WCRefineMac.ProfileWXID"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"资料页 wxid 错误"}];
}

bool RangeHasProtection(const void *address, size_t length, vm_prot_t requiredProt) {
    if (!address || length == 0) return false;
    uintptr_t current = reinterpret_cast<uintptr_t>(address);
    uintptr_t end = current + length;
    if (end < current) return false;
    while (current < end) {
        mach_vm_address_t region = static_cast<mach_vm_address_t>(current);
        mach_vm_size_t regionSize = 0;
        vm_region_basic_info_data_64_t info = {};
        mach_msg_type_number_t infoCount = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t objectName = MACH_PORT_NULL;
        kern_return_t kr = mach_vm_region(mach_task_self(), &region, &regionSize,
                                          VM_REGION_BASIC_INFO_64,
                                          reinterpret_cast<vm_region_info_t>(&info),
                                          &infoCount, &objectName);
        if (objectName != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), objectName);
        if (kr != KERN_SUCCESS || regionSize == 0 || region > current ||
            (info.protection & requiredProt) != requiredProt) {
            return false;
        }
        uintptr_t next = static_cast<uintptr_t>(region + regionSize);
        if (next <= current) return false;
        current = next;
    }
    return true;
}

bool IsReadable(const void *address, size_t length) {
    return RangeHasProtection(address, length, VM_PROT_READ);
}

bool FindWeChatDylibSlide(uintptr_t *outSlide) {
    if (!outSlide) return false;
    for (uint32_t i = 0; i < _dyld_image_count(); ++i) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, "/Contents/Resources/wechat.dylib")) {
            *outSlide = static_cast<uintptr_t>(_dyld_get_image_vmaddr_slide(i));
            return true;
        }
    }
    return false;
}

bool ReadLibcppStringAt(const void *slot, size_t maxBytes, std::string &out) {
    if (!slot || !IsReadable(slot, 24)) return false;
    WCRLibcppStringView view = WCRInspectLibcppString(reinterpret_cast<const uint8_t *>(slot));
    if (!view.valid || !view.data || view.length == 0 || view.length > maxBytes) return false;
    if (view.isLong && !IsReadable(view.data, view.length)) return false;
    out.assign(view.data, view.length);
    return true;
}

bool EndsWith(const std::string &value, const char *suffix) {
    size_t n = strlen(suffix);
    return value.size() >= n && value.compare(value.size() - n, n, suffix) == 0;
}

bool IsValidUserWXID(const std::string &value) {
    if (value.size() < 4 || value.size() > kMaxWXIDBytes) return false;
    if (EndsWith(value, "@chatroom") || EndsWith(value, "@im.chatroom")) return false;
    for (unsigned char c : value) {
        if (c <= 0x20 || c >= 0x7f) return false;
    }
    return true;
}

void RecordRecentProfile(const std::string &wxid, const std::string &nickName) {
    if (wxid.empty()) return;
    std::lock_guard<std::mutex> lock(gRecentMutex);
    time_t now = time(nullptr);
    for (auto &rec : gRecentProfiles) {
        if (rec.wxid == wxid) {
            if (!nickName.empty()) rec.nickName = nickName;
            rec.lastSeen = now;
            return;
        }
    }
    gRecentProfiles.push_back({wxid, nickName, now});
    while (gRecentProfiles.size() > kMaxRecentProfiles) {
        auto oldest = gRecentProfiles.begin();
        for (auto it = gRecentProfiles.begin(); it != gRecentProfiles.end(); ++it) {
            if (it->lastSeen < oldest->lastSeen) oldest = it;
        }
        gRecentProfiles.erase(oldest);
    }
}

/// 往一个空的 libc++ std::string 槽位写入字符串。
/// <= 22 字节时直接按当前架构的 SSO 布局写入，零堆分配；更长时使用 wechat.dylib 自己的 assign。
bool WriteIntoEmptyLibcppString(uint8_t *slot, const std::string &text) {
    if (!slot || text.empty() || text.size() > kMaxWXIDBytes) return false;
    if (!RangeHasProtection(slot, 24, VM_PROT_READ | VM_PROT_WRITE)) return false;
    WCRLibcppStringView view = WCRInspectLibcppString(slot);
    if (!view.valid || view.length != 0) return false;

    if (!view.isLong && text.size() <= 22) {
        uint8_t buf[24] = {};
#if defined(__x86_64__)
        buf[0] = static_cast<uint8_t>(text.size() << 1);
        memcpy(buf + 1, text.data(), text.size());
        buf[1 + text.size()] = '\0';
#else
        memcpy(buf, text.data(), text.size());
        buf[text.size()] = '\0';
        buf[23] = static_cast<uint8_t>(text.size());
#endif
        memcpy(slot, buf, 24);
        return true;
    }

    auto assign = gStringAssign.load(std::memory_order_acquire);
    if (!assign) return false;
    try {
        assign(slot, &text);
        return true;
    } catch (...) {
        return false;
    }
}

void InjectStrangerWXIDIntoHeader(void *sret, const std::string &wxid) {
    if (!sret || wxid.empty()) return;
    auto *header = static_cast<uint8_t *>(sret);
    if (!RangeHasProtection(header, kHeaderMinSize, VM_PROT_READ | VM_PROT_WRITE)) return;
    uint8_t *wechatIdSlot = header + kHeaderWeChatIDOffset;
    if (WriteIntoEmptyLibcppString(wechatIdSlot, wxid)) {
        header[kHeaderShowWeChatIDOffset] = 1;
    }
}

#if defined(__arm64__)
__attribute__((naked)) void CallBuildHeaderArm64(void *vm, void *sret, void *fn) {
    __asm__ volatile(
        "mov x8, x1\n"
        "br x2\n"
    );
}

extern "C" void WCRProfileBuildHeaderDataHookArm64(void *vm, void *sret) {
    void *origFn = nullptr;
    std::string wxid;
    if (tBuildHeaderCtx.active && tBuildHeaderCtx.vm == vm) {
        origFn = tBuildHeaderCtx.origBuildHeader;
        wxid = tBuildHeaderCtx.wxid;
        // 调用原实现前立刻还原真实 vtable，避免内部虚调用受影响。
        *reinterpret_cast<void ***>(vm) = tBuildHeaderCtx.origVtable;
        tBuildHeaderCtx.active = false;
    }
    if (!origFn) return;
    CallBuildHeaderArm64(vm, sret, origFn);
    if (!wxid.empty()) {
        InjectStrangerWXIDIntoHeader(sret, wxid);
    }
}

__attribute__((naked)) void BuildHeaderDataTrampolineArm64(void) {
    __asm__ volatile(
        "mov x1, x8\n"
        "b _WCRProfileBuildHeaderDataHookArm64\n"
    );
}
#elif defined(__x86_64__)
using BuildHeaderX86Fn = void *(*)(void *sret, void *vm);

void *BuildHeaderDataHookX86(void *sret, void *vm) {
    void *origFn = nullptr;
    std::string wxid;
    if (tBuildHeaderCtx.active && tBuildHeaderCtx.vm == vm) {
        origFn = tBuildHeaderCtx.origBuildHeader;
        wxid = tBuildHeaderCtx.wxid;
        *reinterpret_cast<void ***>(vm) = tBuildHeaderCtx.origVtable;
        tBuildHeaderCtx.active = false;
    }
    if (!origFn) return sret;
    void *ret = reinterpret_cast<BuildHeaderX86Fn>(origFn)(sret, vm);
    if (!wxid.empty()) {
        InjectStrangerWXIDIntoHeader(sret, wxid);
    }
    return ret;
}
#endif

struct ScopedShadowBuildHeader {
    void *vm = nullptr;
    void **origVtable = nullptr;
    bool armed = false;

    ScopedShadowBuildHeader(void *targetVM, const std::string &wxid) {
        if (!targetVM || wxid.empty() || tBuildHeaderCtx.active) return;
        if (!RangeHasProtection(targetVM, sizeof(void *), VM_PROT_READ | VM_PROT_WRITE)) return;
        void **vtable = *reinterpret_cast<void ***>(targetVM);
        if (!vtable || !IsReadable(vtable, kShadowVtableSlots * sizeof(void *))) return;
        void *origBuildHeader = vtable[kBuildHeaderVtableIndex];
        if (!origBuildHeader) return;

        memcpy(tShadowVtable, vtable, kShadowVtableSlots * sizeof(void *));
#if defined(__arm64__)
        tShadowVtable[kBuildHeaderVtableIndex] = reinterpret_cast<void *>(&BuildHeaderDataTrampolineArm64);
#elif defined(__x86_64__)
        tShadowVtable[kBuildHeaderVtableIndex] = reinterpret_cast<void *>(&BuildHeaderDataHookX86);
#else
        return;
#endif
        vm = targetVM;
        origVtable = vtable;
        tBuildHeaderCtx.vm = targetVM;
        tBuildHeaderCtx.origVtable = vtable;
        tBuildHeaderCtx.origBuildHeader = origBuildHeader;
        tBuildHeaderCtx.wxid = wxid;
        tBuildHeaderCtx.active = true;
        *reinterpret_cast<void ***>(targetVM) = tShadowVtable;
        armed = true;
    }

    ~ScopedShadowBuildHeader() {
        if (!armed || !vm) return;
        if (tBuildHeaderCtx.active && tBuildHeaderCtx.vm == vm) {
            *reinterpret_cast<void ***>(vm) = origVtable;
            tBuildHeaderCtx.active = false;
        }
        tBuildHeaderCtx.vm = nullptr;
        tBuildHeaderCtx.origVtable = nullptr;
        tBuildHeaderCtx.origBuildHeader = nullptr;
        tBuildHeaderCtx.wxid.clear();
    }

    ScopedShadowBuildHeader(const ScopedShadowBuildHeader &) = delete;
    ScopedShadowBuildHeader &operator=(const ScopedShadowBuildHeader &) = delete;
};

void ProfileNotifyDataUpdatedHook(void *vm) {
    auto orig = gNotifyHook.original<NotifyDataUpdatedFn>();
    if (!orig) return;

    void *disguiseState = nullptr;
    BOOL disguised = NO;
    if (auto enterFn = gDisguiseEnter.load(std::memory_order_acquire)) {
        disguised = enterFn(vm, &disguiseState);
    }

    std::string strangerWXID;
    @autoreleasepool {
        if (vm && !disguised) {
            const size_t dataPtrOff = gProfileVMDataPtrOffset.load(std::memory_order_acquire);
            const auto *vmBytes = static_cast<const uint8_t *>(vm);
            uint8_t *profileData = nullptr;
            if (IsReadable(vmBytes + dataPtrOff, sizeof(profileData))) {
                memcpy(&profileData, vmBytes + dataPtrOff, sizeof(profileData));
            }
            if (profileData && IsReadable(profileData, kProfileDataMinReadSize)) {
                std::string wxid;
                if (!ReadLibcppStringAt(profileData + kProfileDataContactUsernameOffset,
                                        kMaxWXIDBytes, wxid) ||
                    !IsValidUserWXID(wxid)) {
                    wxid.clear();
                    if (!ReadLibcppStringAt(profileData + kProfileDataTargetUsernameOffset,
                                            kMaxWXIDBytes, wxid) ||
                        !IsValidUserWXID(wxid)) {
                        wxid.clear();
                    }
                }
                if (!wxid.empty()) {
                    NSString *wxidNS = [[NSString alloc] initWithBytes:wxid.data()
                                                                length:wxid.size()
                                                              encoding:NSUTF8StringEncoding];
                    if (wxidNS.length > 0 && !WCRProfileConcealsUsername(wxidNS)) {
                        std::string nick;
                        if (!ReadLibcppStringAt(profileData + kProfileDataNickNameOffset, 128, nick)) {
                            ReadLibcppStringAt(profileData + kProfileDataDisplayNameOffset, 128, nick);
                        }
                        RecordRecentProfile(wxid, nick);
                        if (!nick.empty()) {
                            NSString *nickNS = [[NSString alloc] initWithBytes:nick.data()
                                                                        length:nick.size()
                                                                      encoding:NSUTF8StringEncoding];
                            if (nickNS.length > 0) {
                                WCRContactNameRemember(wxidNS, nil, nil, nickNS, nil);
                            }
                        }
                        uint32_t contactType = 0;
                        memcpy(&contactType, profileData + kProfileDataContactTypeOffset,
                               sizeof(contactType));
                        const bool isFriend = (contactType & kContactTypeFriendMask) != 0;
                        if (!isFriend && gStrangerWXIDActive.load(std::memory_order_acquire)) {
                            strangerWXID = wxid;
                        }
                    }
                }
            }
        }
    }

    {
        ScopedShadowBuildHeader shadow(vm, strangerWXID);
        orig(vm);
    }

    if (disguised) {
        if (auto leaveFn = gDisguiseLeave.load(std::memory_order_acquire)) {
            leaveFn(disguiseState);
        }
    }
}

bool InstallInlineHook(InlineHookSlot *slot,
                       uintptr_t slide,
                       uint64_t address,
                       const uint8_t *expectedPrologue,
                       uint8_t hookLen,
                       void *replacement,
                       NSError **error) {
    if (!slot || address == 0 || !expectedPrologue || !replacement) return false;
    if (slot->installed.load(std::memory_order_acquire)) return true;
    auto *entry = reinterpret_cast<uint8_t *>(slide + address);
#if defined(__x86_64__)
    const size_t minCopy = hookLen >= 6 ? hookLen : 6;
    if (!WCRX86HookInstall(&slot->x86, entry, expectedPrologue, 16, minCopy, replacement, error)) {
        return false;
    }
    slot->installed.store(true, std::memory_order_release);
    return true;
#else
    (void)hookLen;
    constexpr size_t kEntryBytes = 16;
    constexpr size_t kTrampBytes = 32;
    if (!IsReadable(entry, kEntryBytes) || memcmp(entry, expectedPrologue, kEntryBytes) != 0) {
        if (error) *error = ProfileError(@"资料页入口字节不匹配，拒绝安装 Hook");
        return false;
    }
    if (!slot->trampoline || slot->trampolineEntry != reinterpret_cast<uintptr_t>(entry)) {
        void *tramp = mmap(nullptr, kTrampBytes, PROT_READ | PROT_WRITE,
                           MAP_ANON | MAP_PRIVATE, -1, 0);
        if (tramp == MAP_FAILED) {
            if (error) *error = ProfileError(@"无法分配资料页 Hook 跳板");
            return false;
        }
        uint8_t *bytes = static_cast<uint8_t *>(tramp);
        memcpy(bytes, entry, kEntryBytes);
        const uint32_t tail[2] = {0x58000050u, 0xD61F0200u};  // ldr x16, #8; br x16
        memcpy(bytes + 16, tail, sizeof(tail));
        uint64_t resume = reinterpret_cast<uint64_t>(entry) + kEntryBytes;
        memcpy(bytes + 24, &resume, sizeof(resume));
        sys_icache_invalidate(bytes, kTrampBytes);
        if (mprotect(tramp, kTrampBytes, PROT_READ | PROT_EXEC) != 0) {
            munmap(tramp, kTrampBytes);
            if (error) *error = ProfileError(@"无法锁定资料页 Hook 跳板");
            return false;
        }
        slot->trampoline = tramp;
        slot->trampolineEntry = reinterpret_cast<uintptr_t>(entry);
    }
    uint8_t patch[kEntryBytes] = {};
    const uint32_t head[2] = {0x58000051u, 0xD61F0220u};  // ldr x17, #8; br x17
    memcpy(patch, head, sizeof(head));
    uint64_t target = reinterpret_cast<uint64_t>(replacement);
    memcpy(patch + 8, &target, sizeof(target));
    memcpy(slot->saved, entry, kEntryBytes);
    slot->entry = entry;
    if (!WCRPatchCodeBytes(entry, patch, sizeof(patch), error)) {
        slot->entry = nullptr;
        return false;
    }
    slot->installed.store(true, std::memory_order_release);
    return true;
#endif
}

bool UninstallInlineHook(InlineHookSlot *slot, NSError **error) {
    if (!slot || !slot->installed.load(std::memory_order_acquire)) return true;
#if defined(__x86_64__)
    if (!WCRX86HookUninstall(&slot->x86, error)) return false;
    slot->installed.store(false, std::memory_order_release);
    return true;
#else
    if (slot->entry && !WCRPatchCodeBytes(slot->entry, slot->saved, sizeof(slot->saved), error)) {
        return false;
    }
    slot->installed.store(false, std::memory_order_release);
    slot->entry = nullptr;
    return true;
#endif
}

bool EnsureHookInstalledLocked(const WCRPatchProfile *profile, NSError **error) {
    if (!profile || !profile->privateFriendProfile ||
        profile->privateFriendProfile->profileNotifyDataUpdatedAddress == 0) {
        if (error) *error = ProfileError(@"当前微信构建尚未适配资料页 wxid 显示");
        return false;
    }
    uintptr_t slide = 0;
    if (!FindWeChatDylibSlide(&slide)) {
        if (error) *error = ProfileError(@"wechat.dylib 尚未加载");
        return false;
    }
    const WCRPrivateFriendProfile *p = profile->privateFriendProfile;
    gProfileVMDataPtrOffset.store(
        p->profileVMDataPtrOffset ? p->profileVMDataPtrOffset : kDefaultProfileVMDataPtrOffset,
        std::memory_order_release);
    if (profile->messageStringAssignAddress != 0) {
        gStringAssign.store(
            reinterpret_cast<StringAssignFn>(slide + profile->messageStringAssignAddress),
            std::memory_order_release);
    }
    return InstallInlineHook(&gNotifyHook, slide,
                             p->profileNotifyDataUpdatedAddress,
                             p->profileNotifyDataUpdatedPrologue,
                             p->profileNotifyDataUpdatedHookLen,
                             reinterpret_cast<void *>(&ProfileNotifyDataUpdatedHook),
                             error);
}

bool MaybeUninstallHookLocked(NSError **error) {
    if (gStrangerWXIDActive.load(std::memory_order_acquire) || gPrivateDisguiseHeld) {
        return true;
    }
    return UninstallInlineHook(&gNotifyHook, error);
}

}  // namespace

BOOL WCRProfileWXIDSupportsProfile(const WCRPatchProfile *profile) {
    return profile && profile->privateFriendProfile &&
           profile->privateFriendProfile->profileNotifyDataUpdatedAddress != 0;
}

BOOL WCRProfileWXIDEnabled(void) {
    id stored = [[NSUserDefaults standardUserDefaults]
        objectForKey:kWCRProfileWXIDEnabledDefaultsKey];
    return stored ? [stored boolValue] : YES;
}

void WCRProfileWXIDSetEnabled(BOOL enabled) {
    [[NSUserDefaults standardUserDefaults] setBool:enabled
                                           forKey:kWCRProfileWXIDEnabledDefaultsKey];
}

BOOL WCRProfileWXIDInstall(const WCRPatchProfile *profile, NSError **error) {
    std::lock_guard<std::mutex> lock(gHookMutex);
    if (!EnsureHookInstalledLocked(profile, error)) {
        os_log_error(ProfileLog(), "profile wxid hook install failed");
        return NO;
    }
    gStrangerWXIDActive.store(true, std::memory_order_release);
    return YES;
}

BOOL WCRProfileWXIDUninstall(NSError **error) {
    std::lock_guard<std::mutex> lock(gHookMutex);
    gStrangerWXIDActive.store(false, std::memory_order_release);
    return MaybeUninstallHookLocked(error) ? YES : NO;
}

BOOL WCRProfileWXIDIsInstalled(void) {
    return gStrangerWXIDActive.load(std::memory_order_acquire) &&
           gNotifyHook.installed.load(std::memory_order_acquire);
}

NSArray<NSDictionary<NSString *, NSString *> *> *WCRProfileWXIDRecentProfiles(void) {
    std::vector<RecentProfileRecord> snapshot;
    {
        std::lock_guard<std::mutex> lock(gRecentMutex);
        snapshot = gRecentProfiles;
    }
    std::sort(snapshot.begin(), snapshot.end(),
              [](const RecentProfileRecord &a, const RecentProfileRecord &b) {
                  return a.lastSeen > b.lastSeen;
              });
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *result = [NSMutableArray array];
    NSDateFormatter *today = [[NSDateFormatter alloc] init];
    today.dateFormat = @"HH:mm";
    NSDateFormatter *otherDay = [[NSDateFormatter alloc] init];
    otherDay.dateFormat = @"M/d HH:mm";
    for (const auto &rec : snapshot) {
        NSString *wxid = [[NSString alloc] initWithBytes:rec.wxid.data()
                                                  length:rec.wxid.size()
                                                encoding:NSUTF8StringEncoding];
        if (wxid.length == 0 || WCRProfileConcealsUsername(wxid)) continue;
        NSString *nick = rec.nickName.empty() ? @"" :
            ([[NSString alloc] initWithBytes:rec.nickName.data()
                                      length:rec.nickName.size()
                                    encoding:NSUTF8StringEncoding] ?: @"");
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:rec.lastSeen];
        NSString *seen = [[NSCalendar currentCalendar] isDateInToday:date]
            ? [today stringFromDate:date]
            : [otherDay stringFromDate:date];
        [result addObject:@{
            @"wxid": wxid,
            @"nickName": nick,
            @"lastSeen": seen ?: @"",
        }];
    }
    return result;
}

void WCRProfileWXIDClearRecentProfiles(void) {
    std::lock_guard<std::mutex> lock(gRecentMutex);
    gRecentProfiles.clear();
}

extern "C" void WCRProfileWXIDSetPrivateDisguiseCallbacks(WCRProfileDisguiseEnterFn enterFn,
                                                          WCRProfileDisguiseLeaveFn leaveFn) {
    gDisguiseEnter.store(enterFn, std::memory_order_release);
    gDisguiseLeave.store(leaveFn, std::memory_order_release);
}

extern "C" BOOL WCRProfileWXIDAcquirePrivateDisguise(const WCRPatchProfile *profile,
                                                     NSError **error) {
    std::lock_guard<std::mutex> lock(gHookMutex);
    if (!EnsureHookInstalledLocked(profile, error)) return NO;
    gPrivateDisguiseHeld = true;
    return YES;
}

extern "C" void WCRProfileWXIDReleasePrivateDisguise(void) {
    std::lock_guard<std::mutex> lock(gHookMutex);
    gPrivateDisguiseHeld = false;
    MaybeUninstallHookLocked(nullptr);
}
