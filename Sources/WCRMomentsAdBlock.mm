#import "WCRMomentsAdBlock.h"

#import "WCRCodePatch.h"
#import "WCRLibcppString.h"
#import "WCRX86Hook.h"

#import <libkern/OSCacheControl.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <os/log.h>
#import <sys/mman.h>

#include <atomic>
#include <cstdint>
#include <cstring>
#include <mutex>

namespace {

// Trivial 24-byte vector triplet -> indirect x8 (arm64) / hidden rdi (x86_64) when returned by value.
struct WCRSnsVec3 {
    void *begin;
    void *end;
    void *cap;
};
static_assert(sizeof(WCRSnsVec3) == 24, "WCRSnsVec3 must be 24 bytes");

using SnsBuildFeedVMsFn = WCRSnsVec3 (*)(void *self, const void *itemSharedPtr, int scene);
using SnsAddSingleItemFn = void (*)(void *self, const void *itemSharedPtr);

constexpr uintptr_t kMinValidAddress = 0x1000;
constexpr uintptr_t kMaxUserAddress = 0x00007fffffffffffULL;
constexpr size_t kPrologueLen = 16;
#if defined(__arm64__)
constexpr size_t kArm64TrampolineBytes = 32;
#endif

// SnsDataItem 布局（270692 / 270860 / 270861 arm64 & x86_64 一致）：
//   +0x000: uint64_t feedId
//   +0x188: std::string contentDesc（朋友圈正文）
//   +0x288: std::shared_ptr<SnsContentObj> contentObj（分享卡片/公众号文章对象）
//   +0x308: std::shared_ptr<SnsAdInfo> adInfo（仅朋友圈广告非空，普通好友动态恒为 nullptr）
//   总大小 0x328（与 WCRPrivateFriendHooks.mm 中 kSnsDataItemSize 一致）。
//
// SnsContentObj 布局（arm64 & x86_64 一致）：
//   +0x000: std::string title（分享链接/公众号文章标题）
//   +0x018: std::string desc（分享链接/公众号文章摘要）
constexpr size_t kSnsDataItemSize = 0x328;
constexpr size_t kSnsItemIdOffset = 0x000;
constexpr size_t kSnsItemContentDescOffset = 0x188;
constexpr size_t kSnsItemContentObjOffset = 0x288;
constexpr size_t kSnsItemAdInfoOffset = 0x308;

constexpr size_t kSnsContentObjMinReadSize = 0x48;
constexpr size_t kSnsContentObjTitleOffset = 0x000;
constexpr size_t kSnsContentObjDescOffset = 0x018;
constexpr size_t kMaxSnsTextBytes = 16384;

static NSString *const kWCRDefaultsKeyMomentsKeywordList = @"WCRefineMacMomentsKeywordBlockList";

os_log_t AdLog(void) {
    static os_log_t log = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("com.wcrefine.mac", "moments-ad-block");
    });
    return log;
}

NSError *AdError(NSString *message) {
    return [NSError errorWithDomain:@"WCRefineMacMomentsAdBlock"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"禁用朋友圈广告错误"}];
}

BOOL IsValidUserPtr(const void *ptr) {
    const uintptr_t addr = reinterpret_cast<uintptr_t>(ptr);
    return addr >= kMinValidAddress && addr <= kMaxUserAddress;
}

template <typename T>
BOOL SafeRead(const void *addr, T *out) {
    if (!IsValidUserPtr(addr) || !out) return NO;
    mach_vm_size_t outSize = 0;
    const kern_return_t kr = mach_vm_read_overwrite(
        mach_task_self(),
        static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(addr)),
        sizeof(T),
        static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(out)),
        &outSize);
    return kr == KERN_SUCCESS && outSize == sizeof(T);
}

BOOL IsReadable(const void *addr, size_t len) {
    if (!IsValidUserPtr(addr) || len == 0) return NO;
    uint8_t first = 0;
    uint8_t last = 0;
    if (!SafeRead(addr, &first)) return NO;
    if (len > 1) {
        const auto *endPtr = static_cast<const uint8_t *>(addr) + (len - 1);
        if (!SafeRead(endPtr, &last)) return NO;
    }
    return YES;
}

BOOL FindWeChatDylibSlide(uintptr_t *outSlide) {
    const uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        const char *base = std::strrchr(name, '/');
        base = base ? (base + 1) : name;
        if (std::strcmp(base, "wechat.dylib") == 0) {
            if (outSlide) *outSlide = static_cast<uintptr_t>(_dyld_get_image_vmaddr_slide(i));
            return YES;
        }
    }
    return NO;
}

BOOL ResolveRVA(uintptr_t slide, uint64_t rva, uintptr_t *outAddr) {
    if (rva == 0) return NO;
    const uintptr_t addr = slide + static_cast<uintptr_t>(rva);
    if (addr < kMinValidAddress || addr > kMaxUserAddress) return NO;
    if (outAddr) *outAddr = addr;
    return YES;
}

BOOL CheckPrologue(uintptr_t slide, uint64_t rva, const uint8_t *expected,
                   size_t len, uintptr_t *outAddr) {
    if (!expected || len == 0 || len > kPrologueLen) return NO;
    uintptr_t addr = 0;
    if (!ResolveRVA(slide, rva, &addr)) return NO;
    uint8_t actual[kPrologueLen] = {};
    mach_vm_size_t outSize = 0;
    const kern_return_t kr = mach_vm_read_overwrite(
        mach_task_self(),
        static_cast<mach_vm_address_t>(addr),
        len,
        static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(actual)),
        &outSize);
    if (kr != KERN_SUCCESS || outSize != len) return NO;
    if (std::memcmp(actual, expected, len) != 0) return NO;
    if (outAddr) *outAddr = addr;
    return YES;
}

struct InlineHookSlot {
    uint8_t *entry = nullptr;
    std::atomic_bool installed{false};
#if defined(__arm64__)
    uint8_t saved[16] = {};
    void *hookFn = nullptr;
    std::atomic<void *> trampoline{nullptr};
#elif defined(__x86_64__)
    WCRX86Hook x86 = {};
#endif

    template <typename Fn>
    Fn original() const {
#if defined(__arm64__)
        return reinterpret_cast<Fn>(trampoline.load(std::memory_order_acquire));
#elif defined(__x86_64__)
        return x86.original<Fn>();
#endif
    }
};

BOOL InstallInlineHook(InlineHookSlot *slot,
                       uintptr_t slide,
                       uint64_t rva,
                       const uint8_t *expectedPrologue,
                       uint8_t hookLen,
                       void *hookFn,
                       NSError **error) {
    if (!slot || !expectedPrologue || !hookFn) {
        if (error) *error = AdError(@"Hook 参数不完整");
        return NO;
    }
    if (slot->installed.load(std::memory_order_acquire)) return YES;

    uintptr_t addr = 0;
    if (!CheckPrologue(slide, rva, expectedPrologue, kPrologueLen, &addr)) {
        if (error) *error = AdError(@"朋友圈时间线入口字节不匹配");
        return NO;
    }
    uint8_t *entry = reinterpret_cast<uint8_t *>(addr);

#if defined(__arm64__)
    (void)hookLen;
    void *tramp = slot->trampoline.load(std::memory_order_acquire);
    if (tramp) {
        if (slot->entry != entry || slot->hookFn != hookFn ||
            std::memcmp(slot->saved, expectedPrologue, kPrologueLen) != 0) {
            if (error) *error = AdError(@"已保存的 arm64 Hook 信息不匹配");
            return NO;
        }
    } else {
        tramp = mmap(nullptr, kArm64TrampolineBytes, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANON, -1, 0);
        if (tramp == MAP_FAILED) {
            if (error) *error = AdError(@"无法分配 arm64 跳板内存");
            return NO;
        }
        uint8_t *t = static_cast<uint8_t *>(tramp);
        std::memcpy(t, expectedPrologue, kPrologueLen);
        const uint32_t ldrX16 = 0x58000050u; // ldr x16, #8
        const uint32_t brX16 = 0xD61F0200u;  // br x16
        const uint64_t resume = reinterpret_cast<uint64_t>(entry + kPrologueLen);
        std::memcpy(t + 16, &ldrX16, sizeof(ldrX16));
        std::memcpy(t + 20, &brX16, sizeof(brX16));
        std::memcpy(t + 24, &resume, sizeof(resume));
        sys_icache_invalidate(t, kArm64TrampolineBytes);
        if (mprotect(t, kArm64TrampolineBytes, PROT_READ | PROT_EXEC) != 0) {
            munmap(t, kArm64TrampolineBytes);
            if (error) *error = AdError(@"无法设置 arm64 跳板为可执行");
            return NO;
        }
        slot->entry = entry;
        slot->hookFn = hookFn;
        std::memcpy(slot->saved, expectedPrologue, kPrologueLen);
        slot->trampoline.store(tramp, std::memory_order_release);
    }

    uint8_t patch[16] = {};
    const uint32_t ldrX16 = 0x58000050u;
    const uint32_t brX16 = 0xD61F0200u;
    const uint64_t target = reinterpret_cast<uint64_t>(hookFn);
    std::memcpy(patch + 0, &ldrX16, sizeof(ldrX16));
    std::memcpy(patch + 4, &brX16, sizeof(brX16));
    std::memcpy(patch + 8, &target, sizeof(target));
    if (!WCRPatchCodeBytes(entry, patch, sizeof(patch), error)) {
        return NO;
    }
    slot->installed.store(true, std::memory_order_release);
    return YES;
#elif defined(__x86_64__)
    if (hookLen < 5 || hookLen > 16) {
        if (error) *error = AdError(@"x86_64 Hook 覆盖长度无效");
        return NO;
    }
    if (!WCRX86HookInstall(&slot->x86, entry, expectedPrologue, kPrologueLen,
                           hookLen, hookFn, error)) {
        return NO;
    }
    slot->entry = entry;
    slot->installed.store(true, std::memory_order_release);
    return YES;
#endif
}

BOOL UninstallInlineHook(InlineHookSlot *slot, NSError **error) {
    if (!slot || !slot->installed.load(std::memory_order_acquire)) return YES;
#if defined(__arm64__)
    if (!WCRPatchCodeBytes(slot->entry, slot->saved, kPrologueLen, error)) {
        return NO;
    }
    slot->installed.store(false, std::memory_order_release);
    return YES;
#elif defined(__x86_64__)
    if (!WCRX86HookUninstall(&slot->x86, error)) {
        return NO;
    }
    slot->installed.store(false, std::memory_order_release);
    return YES;
#endif
}

std::mutex gHooksMutex;
InlineHookSlot gSnsBuildFeedVMsHook;
InlineHookSlot gSnsAddSingleItemHook;

std::atomic_bool gAdBlockActive{false};
std::atomic_bool gKeywordBlockActive{false};
std::atomic<WCRMomentsTimelineFilterPredicate> gPrivatePredicate{nullptr};
bool gPrivateConsumerHeld = false;

std::mutex gKeywordMutex;
NSArray<NSString *> *gCachedKeywords = nil;
bool gKeywordsLoaded = false;

NSArray<NSString *> *CopyActiveKeywordsLocked(void) {
    if (!gKeywordsLoaded) {
        id stored = [[NSUserDefaults standardUserDefaults] objectForKey:kWCRDefaultsKeyMomentsKeywordList];
        NSMutableArray<NSString *> *cleaned = [NSMutableArray array];
        if ([stored isKindOfClass:[NSArray class]]) {
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            for (id entry in (NSArray *)stored) {
                if (![entry isKindOfClass:[NSString class]]) continue;
                NSString *trimmed = [(NSString *)entry stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (trimmed.length == 0) continue;
                NSString *key = [trimmed lowercaseString];
                if ([seen containsObject:key]) continue;
                [seen addObject:key];
                [cleaned addObject:trimmed];
            }
        }
        gCachedKeywords = [cleaned copy];
        gKeywordsLoaded = true;
    }
    return gCachedKeywords;
}

NSArray<NSString *> *SnapshotActiveKeywords(void) {
    std::lock_guard<std::mutex> lock(gKeywordMutex);
    return CopyActiveKeywordsLocked();
}

NSString *SafeReadLibcppNSString(const uint8_t *strFieldPtr) {
    if (!strFieldPtr || !IsReadable(strFieldPtr, 24)) return nil;
    uint8_t raw[24] = {};
    mach_vm_size_t outSize = 0;
    if (mach_vm_read_overwrite(
            mach_task_self(),
            static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(strFieldPtr)),
            sizeof(raw),
            static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(raw)),
            &outSize) != KERN_SUCCESS || outSize != sizeof(raw)) {
        return nil;
    }
    const WCRLibcppStringView view = WCRInspectLibcppString(raw);
    if (!view.valid || view.length == 0) return nil;
    const size_t readLen = view.length < kMaxSnsTextBytes ? view.length : kMaxSnsTextBytes;
    if (!view.isLong) {
        return [[NSString alloc] initWithBytes:view.data
                                        length:readLen
                                      encoding:NSUTF8StringEncoding];
    }
    if (!IsValidUserPtr(view.data)) return nil;
    NSMutableData *buf = [NSMutableData dataWithLength:readLen];
    mach_vm_size_t textRead = 0;
    if (mach_vm_read_overwrite(
            mach_task_self(),
            static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(view.data)),
            readLen,
            static_cast<mach_vm_address_t>(reinterpret_cast<uintptr_t>(buf.mutableBytes)),
            &textRead) != KERN_SUCCESS || textRead == 0) {
        return nil;
    }
    return [[NSString alloc] initWithBytes:buf.bytes
                                    length:static_cast<NSUInteger>(textRead)
                                  encoding:NSUTF8StringEncoding];
}

BOOL IsAdSnsItemSharedPtr(const void *itemSharedPtr) {
    if (!itemSharedPtr) return NO;
    const uint8_t *item = nullptr;
    if (!SafeRead(itemSharedPtr, &item) || !item || !IsReadable(item, kSnsDataItemSize)) {
        return NO;
    }
    uint64_t feedId = 0;
    const void *adInfo = nullptr;
    if (!SafeRead(item + kSnsItemIdOffset, &feedId) || feedId == 0) {
        return NO;
    }
    if (!SafeRead(item + kSnsItemAdInfoOffset, &adInfo)) {
        return NO;
    }
    return adInfo != nullptr && IsValidUserPtr(adInfo);
}

BOOL IsKeywordBlockedSnsItemSharedPtr(const void *itemSharedPtr) {
    if (!itemSharedPtr) return NO;
    NSArray<NSString *> *keywords = SnapshotActiveKeywords();
    if (keywords.count == 0) return NO;

    const uint8_t *item = nullptr;
    if (!SafeRead(itemSharedPtr, &item) || !item || !IsReadable(item, kSnsDataItemSize)) {
        return NO;
    }

    @autoreleasepool {
        NSString *contentDesc = SafeReadLibcppNSString(item + kSnsItemContentDescOffset);
        if (WCRMomentsTextMatchesKeywords(contentDesc, keywords)) {
            return YES;
        }
        const uint8_t *contentObj = nullptr;
        if (SafeRead(item + kSnsItemContentObjOffset, &contentObj) &&
            contentObj != nullptr && IsReadable(contentObj, kSnsContentObjMinReadSize)) {
            NSString *title = SafeReadLibcppNSString(contentObj + kSnsContentObjTitleOffset);
            if (WCRMomentsTextMatchesKeywords(title, keywords)) {
                return YES;
            }
            NSString *desc = SafeReadLibcppNSString(contentObj + kSnsContentObjDescOffset);
            if (WCRMomentsTextMatchesKeywords(desc, keywords)) {
                return YES;
            }
        }
    }
    return NO;
}

BOOL ShouldFilterSnsItem(const void *itemSharedPtr) {
    if (gAdBlockActive.load(std::memory_order_acquire) &&
        IsAdSnsItemSharedPtr(itemSharedPtr)) {
        return YES;
    }
    if (gKeywordBlockActive.load(std::memory_order_acquire) &&
        IsKeywordBlockedSnsItemSharedPtr(itemSharedPtr)) {
        return YES;
    }
    const auto pred = gPrivatePredicate.load(std::memory_order_acquire);
    if (pred && pred(itemSharedPtr)) {
        return YES;
    }
    return NO;
}

WCRSnsVec3 SnsBuildFeedVMsHook(void *self, const void *itemSharedPtr, int scene) {
    if (ShouldFilterSnsItem(itemSharedPtr)) {
        return {nullptr, nullptr, nullptr};
    }
    if (auto orig = gSnsBuildFeedVMsHook.original<SnsBuildFeedVMsFn>()) {
        return orig(self, itemSharedPtr, scene);
    }
    return {nullptr, nullptr, nullptr};
}

void SnsAddSingleItemHook(void *self, const void *itemSharedPtr) {
    if (ShouldFilterSnsItem(itemSharedPtr)) {
        return;
    }
    if (auto orig = gSnsAddSingleItemHook.original<SnsAddSingleItemFn>()) {
        orig(self, itemSharedPtr);
    }
}

void EnsureHooksInstalledLocked(const WCRPatchProfile *profile,
                                BOOL *outBuildOk,
                                BOOL *outAddOk,
                                NSError **error) {
    if (outBuildOk) *outBuildOk = NO;
    if (outAddOk) *outAddOk = NO;
    if (!profile || !profile->privateFriendProfile) {
        if (error) *error = AdError(@"当前微信构建未适配朋友圈广告过滤");
        return;
    }
    const WCRPrivateFriendProfile *p = profile->privateFriendProfile;
    if (p->snsBuildFeedVMsAddress == 0 && p->snsAddSingleItemAddress == 0) {
        if (error) *error = AdError(@"当前微信构建没有朋友圈时间线过滤入口");
        return;
    }
    uintptr_t slide = 0;
    if (!FindWeChatDylibSlide(&slide)) {
        if (error) *error = AdError(@"wechat.dylib 尚未加载");
        return;
    }

    NSError *buildError = nil;
    if (p->snsBuildFeedVMsAddress != 0) {
        if (!InstallInlineHook(&gSnsBuildFeedVMsHook, slide,
                               p->snsBuildFeedVMsAddress, p->snsBuildFeedVMsPrologue,
                               p->snsBuildFeedVMsHookLen,
                               reinterpret_cast<void *>(SnsBuildFeedVMsHook),
                               &buildError)) {
            os_log_error(AdLog(), "snsBuildFeedVMs hook failed: %{public}@",
                         buildError.localizedDescription ?: @"unknown");
        }
    }
    NSError *addError = nil;
    if (p->snsAddSingleItemAddress != 0) {
        if (!InstallInlineHook(&gSnsAddSingleItemHook, slide,
                               p->snsAddSingleItemAddress, p->snsAddSingleItemPrologue,
                               p->snsAddSingleItemHookLen,
                               reinterpret_cast<void *>(SnsAddSingleItemHook),
                               &addError)) {
            os_log_error(AdLog(), "snsAddSingleItem hook failed: %{public}@",
                         addError.localizedDescription ?: @"unknown");
        }
    }

    const BOOL buildOk = gSnsBuildFeedVMsHook.installed.load(std::memory_order_acquire);
    const BOOL addOk = gSnsAddSingleItemHook.installed.load(std::memory_order_acquire);
    if (outBuildOk) *outBuildOk = buildOk;
    if (outAddOk) *outAddOk = addOk;
    if (!buildOk && !addOk && error) {
        *error = buildError ?: (addError ?: AdError(@"无法安装朋友圈时间线过滤 Hook"));
    }
}

BOOL MaybeUninstallHooksLocked(NSError **error) {
    if (gAdBlockActive.load(std::memory_order_acquire) ||
        gKeywordBlockActive.load(std::memory_order_acquire) ||
        gPrivateConsumerHeld) {
        return YES;
    }
    NSError *err1 = nil;
    NSError *err2 = nil;
    BOOL ok1 = UninstallInlineHook(&gSnsBuildFeedVMsHook, &err1);
    BOOL ok2 = UninstallInlineHook(&gSnsAddSingleItemHook, &err2);
    if (!ok1 || !ok2) {
        if (error) *error = err1 ?: err2;
        return NO;
    }
    return YES;
}

} // namespace

BOOL WCRMomentsAdBlockSupportsProfile(const WCRPatchProfile *profile) {
    if (!profile || !profile->privateFriendProfile) return NO;
    return profile->privateFriendProfile->snsBuildFeedVMsAddress != 0 ||
           profile->privateFriendProfile->snsAddSingleItemAddress != 0;
}

BOOL WCRMomentsAdBlockIsInstalled(void) {
    return gAdBlockActive.load(std::memory_order_acquire) &&
           (gSnsBuildFeedVMsHook.installed.load(std::memory_order_acquire) ||
            gSnsAddSingleItemHook.installed.load(std::memory_order_acquire));
}

BOOL WCRMomentsAdBlockInstall(const WCRPatchProfile *profile, NSError **error) {
    std::lock_guard<std::mutex> lock(gHooksMutex);
    BOOL buildOk = NO;
    BOOL addOk = NO;
    EnsureHooksInstalledLocked(profile, &buildOk, &addOk, error);
    if (!buildOk && !addOk) {
        return NO;
    }
    gAdBlockActive.store(true, std::memory_order_release);
    os_log_info(AdLog(), "moments ad block installed (build=%d add=%d)",
                buildOk ? 1 : 0, addOk ? 1 : 0);
    return YES;
}

BOOL WCRMomentsAdBlockUninstall(NSError **error) {
    std::lock_guard<std::mutex> lock(gHooksMutex);
    gAdBlockActive.store(false, std::memory_order_release);
    BOOL ok = MaybeUninstallHooksLocked(error);
    if (ok) {
        os_log_info(AdLog(), "moments ad block uninstalled (keyword=%d privateHeld=%d)",
                    gKeywordBlockActive.load(std::memory_order_acquire) ? 1 : 0,
                    gPrivateConsumerHeld ? 1 : 0);
    }
    return ok;
}

BOOL WCRMomentsKeywordBlockSupportsProfile(const WCRPatchProfile *profile) {
    return WCRMomentsAdBlockSupportsProfile(profile);
}

BOOL WCRMomentsKeywordBlockIsInstalled(void) {
    return gKeywordBlockActive.load(std::memory_order_acquire) &&
           (gSnsBuildFeedVMsHook.installed.load(std::memory_order_acquire) ||
            gSnsAddSingleItemHook.installed.load(std::memory_order_acquire));
}

BOOL WCRMomentsKeywordBlockInstall(const WCRPatchProfile *profile, NSError **error) {
    std::lock_guard<std::mutex> lock(gHooksMutex);
    BOOL buildOk = NO;
    BOOL addOk = NO;
    EnsureHooksInstalledLocked(profile, &buildOk, &addOk, error);
    if (!buildOk && !addOk) {
        return NO;
    }
    gKeywordBlockActive.store(true, std::memory_order_release);
    os_log_info(AdLog(), "moments keyword block installed (build=%d add=%d)",
                buildOk ? 1 : 0, addOk ? 1 : 0);
    return YES;
}

BOOL WCRMomentsKeywordBlockUninstall(NSError **error) {
    std::lock_guard<std::mutex> lock(gHooksMutex);
    gKeywordBlockActive.store(false, std::memory_order_release);
    BOOL ok = MaybeUninstallHooksLocked(error);
    if (ok) {
        os_log_info(AdLog(), "moments keyword block uninstalled (ad=%d privateHeld=%d)",
                    gAdBlockActive.load(std::memory_order_acquire) ? 1 : 0,
                    gPrivateConsumerHeld ? 1 : 0);
    }
    return ok;
}

NSArray<NSString *> *WCRMomentsKeywordParseInput(NSString *rawText) {
    if (![rawText isKindOfClass:[NSString class]] || rawText.length == 0) {
        return @[];
    }
    NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@"\r\n,，;；"];
    NSArray<NSString *> *parts = [rawText componentsSeparatedByCharactersInSet:separators];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *part in parts) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:
            [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) continue;
        NSString *key = [trimmed lowercaseString];
        if ([seen containsObject:key]) continue;
        [seen addObject:key];
        [result addObject:trimmed];
    }
    return [result copy];
}

NSArray<NSString *> *WCRMomentsKeywordList(void) {
    return SnapshotActiveKeywords();
}

void WCRMomentsKeywordSetList(NSArray<NSString *> *keywords) {
    NSMutableArray<NSString *> *cleaned = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    if ([keywords isKindOfClass:[NSArray class]]) {
        for (id entry in keywords) {
            if (![entry isKindOfClass:[NSString class]]) continue;
            NSString *trimmed = [(NSString *)entry stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length == 0) continue;
            NSString *key = [trimmed lowercaseString];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            [cleaned addObject:trimmed];
        }
    }
    NSArray<NSString *> *snapshot = [cleaned copy];
    [[NSUserDefaults standardUserDefaults] setObject:snapshot
                                              forKey:kWCRDefaultsKeyMomentsKeywordList];
    {
        std::lock_guard<std::mutex> lock(gKeywordMutex);
        gCachedKeywords = snapshot;
        gKeywordsLoaded = true;
    }
}

void WCRMomentsKeywordReloadFromDefaults(void) {
    std::lock_guard<std::mutex> lock(gKeywordMutex);
    gKeywordsLoaded = false;
    (void)CopyActiveKeywordsLocked();
}

BOOL WCRMomentsTextMatchesKeywords(NSString *text, NSArray<NSString *> *keywords) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) return NO;
    if (![keywords isKindOfClass:[NSArray class]] || keywords.count == 0) return NO;
    for (NSString *kw in keywords) {
        if (kw.length == 0) continue;
        if ([text rangeOfString:kw options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

void WCRMomentsTimelineAcquirePrivateFilter(const WCRPatchProfile *profile,
                                            WCRMomentsTimelineFilterPredicate predicate,
                                            BOOL *outBuildOk,
                                            BOOL *outAddOk) {
    std::lock_guard<std::mutex> lock(gHooksMutex);
    gPrivatePredicate.store(predicate, std::memory_order_release);
    gPrivateConsumerHeld = (predicate != nullptr);
    if (!gPrivateConsumerHeld) {
        if (outBuildOk) *outBuildOk = NO;
        if (outAddOk) *outAddOk = NO;
        MaybeUninstallHooksLocked(nil);
        return;
    }
    EnsureHooksInstalledLocked(profile, outBuildOk, outAddOk, nil);
}

void WCRMomentsTimelineReleasePrivateFilter(void) {
    std::lock_guard<std::mutex> lock(gHooksMutex);
    gPrivatePredicate.store(nullptr, std::memory_order_release);
    gPrivateConsumerHeld = false;
    MaybeUninstallHooksLocked(nil);
}

BOOL WCRMomentsItemPointerIsAd(const void *item, size_t itemBytes) {
    if (!item || itemBytes < kSnsDataItemSize) return NO;
    const auto *bytes = static_cast<const uint8_t *>(item);
    uint64_t feedId = 0;
    const void *adInfo = nullptr;
    std::memcpy(&feedId, bytes + kSnsItemIdOffset, sizeof(feedId));
    std::memcpy(&adInfo, bytes + kSnsItemAdInfoOffset, sizeof(adInfo));
    return feedId != 0 && adInfo != nullptr && IsValidUserPtr(adInfo);
}
