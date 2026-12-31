#import "WCRGroupLeaveMemberHook.h"

#import "WCRCodePatch.h"
#import "WCRGroupLeaveMonitor.h"
#import "WCRGroupName.h"
#import "WCRLibcppString.h"
#import "WCROriginalID.h"
#import "WCRX86Hook.h"

#import <Foundation/Foundation.h>
#import <libkern/OSCacheControl.h>
#import <mach-o/dyld.h>
#import <mach/mach.h>
#import <mach/mach_vm.h>
#import <os/log.h>
#import <sys/mman.h>

#include <atomic>
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <functional>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <utility>
#include <vector>

namespace {

constexpr size_t kChatRoomInfoStride = 0x100;
constexpr size_t kChatRoomNameOffset = 0x08;
constexpr size_t kChatRoomMemberElementsOffset = 0x58;
constexpr size_t kChatRoomMemberCountOffset = 0x60;

constexpr size_t kMemberInfoUserNamePtrOffset = 0x08;
constexpr size_t kMemberInfoDisplayNamePtrOffset = 0x10;
constexpr size_t kMemberInfoHasBitsOffset = 0x28;
constexpr uint32_t kMemberHasUserNameBit = 0x1u;
constexpr uint32_t kMemberHasDisplayNameBit = 0x2u;

constexpr size_t kChatMsgFromOffset = 0x18;
constexpr size_t kChatMsgToOffset = 0x30;
constexpr size_t kChatMsgServerIDOffset = 0xE0;
constexpr size_t kChatMsgCreateTimeMsOffset = 0xE8;
constexpr size_t kChatMsgCreateTimeSecOffset = 0xFC;
constexpr size_t kChatMsgStatusOffset = 0x110;
constexpr size_t kChatMsgContentOffset = 0x118;
constexpr size_t kMaxChatMsgBytes = 0x280;

constexpr size_t kMaxRoomsPerBatch = 1024;
constexpr int32_t kMaxMembersPerRoom = 2000;
constexpr size_t kMaxDeparturesPerRoom = 20;
constexpr size_t kMaxFieldBytes = 1024;
constexpr int64_t kInsertDelayNs = 150 * NSEC_PER_MSEC;

constexpr char kChatroomSuffix[] = "@chatroom";
constexpr size_t kChatroomSuffixLen = 9;
constexpr char kImChatroomSuffix[] = "@im.chatroom";
constexpr size_t kImChatroomSuffixLen = 12;

// 非平凡析构函数保证 Clang 按 Itanium ABI 通过隐藏 sret（arm64: x8, x86_64: rdi）
// 接收返回值，与微信内部 std::shared_ptr / std::vector 调用约定一致。
struct WCRSharedPtr {
    void *ptr = nullptr;
    void *control = nullptr;
    WCRSharedPtr() = default;
    ~WCRSharedPtr() {}
};
static_assert(sizeof(WCRSharedPtr) == 16, "WCRSharedPtr layout mismatch");

struct WCRRawVec {
    uint8_t *begin = nullptr;
    uint8_t *end = nullptr;
    uint8_t *cap = nullptr;
    WCRRawVec() = default;
    ~WCRRawVec() {}
};
static_assert(sizeof(WCRRawVec) == 24, "WCRRawVec layout mismatch");

struct WCRSourceLocation {
    const char *functionName;
    const char *fileName;
    uint32_t line;
    uint32_t reserved;
    uintptr_t returnAddress;
};
static_assert(sizeof(WCRSourceLocation) == 0x20, "WCRSourceLocation ABI mismatch");

struct MemberHookSites {
    const char *build;
    uint64_t batchUpdateChatrooms;
    uint64_t getChatroomsByNames;
    uint64_t chatRoomInfoDtor;
    uint64_t chatMsgCtor;
    uint64_t chatMsgDtor;
    uint64_t chatMsgSetType;
    uint64_t chatMsgFinalize;
    uint64_t rootGlobal;
    uint64_t getRoot;
    uint64_t getAccountContext;
    uint64_t getMessageMgr;
    uint64_t addLocalMsg;
    uint64_t releaseControl;
    uint64_t serviceLocatorInstance;
    uint64_t getCoroutineExecutor;
    uint64_t executorPost;
    size_t chatMsgSize;
    size_t finalizedOffset;
#if defined(__arm64__)
    uint32_t serviceLocatorPrologue[4];
#elif defined(__x86_64__)
    uint8_t serviceLocatorPrologue[12];
#endif
};

#if defined(__arm64__)
constexpr MemberHookSites kMemberHookSites[] = {
    {
        "270861",
        0x2B655A4, 0x2B55E98, 0x2A81A2C,
        0x486AE90, 0x486BC44, 0x486D470, 0x486D8DC,
        0x9688720, 0x4380718, 0x4296DB8, 0x27E0594, 0x2F4E57C, 0x6EBED44,
        0x437F8A4, 0x43807A4, 0x4272878,
        0x268, 0x248,
        {0xB0029848u, 0xF9439100u, 0xD65F03C0u, 0xD100C3FFu},
    },
    {
        "270692",
        0x2661DE4, 0x26526D8, 0x257E14C,
        0x41FDD90, 0x41FEB30, 0x4200350, 0x42007BC,
        0x8D8B8C0, 0x3D35CD8, 0x3C4E910, 0x236E330, 0x2A47300, 0x680AD80,
        0x3D34E64, 0x3D35D64, 0x3C2A738,
        0x260, 0x240,
        {0xF00282A8u, 0xF9446100u, 0xD65F03C0u, 0xD100C3FFu},
    },
};

constexpr uint32_t kBatchUpdatePrologue[4] = {
    0xD10183FFu, 0xA90357F6u, 0xA9044FF4u, 0xA9057BFDu,
};
constexpr uint32_t kGetChatroomsPrologue[4] = {
    0xA9BB6FFCu, 0xA9015FF8u, 0xA90257F6u, 0xA9034FF4u,
};
constexpr uint32_t kRoomDtorPrologue[4] = {
    0xA9BD57F6u, 0xA9014FF4u, 0xA9027BFDu, 0x910083FDu,
};
constexpr uint32_t kGetAccountCtxPrologue[4] = {
    0xF9401809u, 0x3CC28000u, 0x3D800100u, 0xB4000089u,
};
constexpr uint32_t kGetMessageMgrPrologue[4] = {
    0xD101C3FFu, 0xA9054FF4u, 0xA9067BFDu, 0x910183FDu,
};
constexpr uint32_t kAddLocalMsgPrologue[4] = {
    0xA9BC5FF8u, 0xA90157F6u, 0xA9024FF4u, 0xA9037BFDu,
};
constexpr uint32_t kSetTypePrologue[4] = {
    0xA9BB6FFCu, 0xA9015FF8u, 0xA90257F6u, 0xA9034FF4u,
};
constexpr uint32_t kGetCoroutineExecutorPrologue[4] = {
    0xF9414C09u, 0x3DC0A400u, 0x3D800100u, 0xB4000089u,
};
constexpr uint32_t kExecutorPostPrologue[4] = {
    0xD106C3FFu, 0xA9166FFCu, 0xA9175FF8u, 0xA91857F6u,
};
constexpr size_t kArmTrampBytes = 32;
#elif defined(__x86_64__)
constexpr MemberHookSites kMemberHookSites[] = {
    {
        "270861",
        0x2FC3E80, 0x2FB0F60, 0x2EBA490,
        0x50A9770, 0x50AA7E0, 0x50AC300, 0x50AC850,
        0x9131CD0, 0x4AFE660, 0x49F75F0, 0x2BBD630, 0x34506C0, 0x78E7230,
        0x4AFD550, 0x4AFE6F0, 0x49CEAD0,
        0x268, 0x248,
        {0x55, 0x48, 0x89, 0xE5, 0x48, 0x8B, 0x05, 0x75, 0x47, 0x63, 0x04, 0x5D},
    },
    {
        "270692",
        0x2A23E50, 0x2A10F30, 0x291A3D0,
        0x4968EB0, 0x4969F20, 0x496BA30, 0x496BF80,
        0x8892790, 0x43E65E0, 0x42E2520, 0x26B9150, 0x2EAC7D0, 0x7182CE0,
        0x43E54D0, 0x43E6670, 0x42B9D90,
        0x260, 0x240,
        {0x55, 0x48, 0x89, 0xE5, 0x48, 0x8B, 0x05, 0xB5, 0xD2, 0x4A, 0x04, 0x5D},
    },
};

constexpr uint8_t kBatchUpdatePrologue[15] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x57, 0x41, 0x56,
    0x41, 0x54, 0x53, 0x48, 0x83, 0xEC, 0x50,
};
constexpr uint8_t kGetChatroomsPrologue[16] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x57, 0x41, 0x56,
    0x41, 0x55, 0x41, 0x54, 0x53, 0x48, 0x81, 0xEC,
};
constexpr uint8_t kRoomDtorPrologue[16] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x57, 0x41, 0x56,
    0x53, 0x50, 0x48, 0x89, 0xFB, 0x4C, 0x8B, 0xB7,
};
constexpr uint8_t kGetAccountCtxPrologue[16] = {
    0x48, 0x89, 0xF8, 0x48, 0x8B, 0x4E, 0x30, 0x0F,
    0x10, 0x46, 0x28, 0x0F, 0x11, 0x07, 0x48, 0x85,
};
constexpr uint8_t kGetMessageMgrPrologue[16] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x56, 0x53, 0x48,
    0x83, 0xEC, 0x50, 0x49, 0x89, 0xF6, 0x48, 0x89,
};
constexpr uint8_t kAddLocalMsgPrologue[16] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x57, 0x41, 0x56,
    0x41, 0x55, 0x41, 0x54, 0x53, 0x48, 0x81, 0xEC,
};
constexpr uint8_t kSetTypePrologue[16] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x57, 0x41, 0x56,
    0x41, 0x55, 0x41, 0x54, 0x53, 0x48, 0x81, 0xEC,
};
constexpr uint8_t kGetCoroutineExecutorPrologue[12] = {
    0x48, 0x89, 0xF8, 0x48, 0x8B, 0x8E, 0x98, 0x02, 0x00, 0x00, 0x0F, 0x10,
};
constexpr uint8_t kExecutorPostPrologue[12] = {
    0x55, 0x48, 0x89, 0xE5, 0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54,
};
#endif

using BatchUpdateFn = uint8_t (*)(void *, const void *, uint8_t);

std::mutex gInstallMutex;
std::atomic<bool> gInstalled{false};
std::atomic<bool> gActive{false};
std::atomic<uintptr_t> gSlide{0};
std::atomic<const MemberHookSites *> gSites{nullptr};
std::mutex gRoomCacheMutex;
std::unordered_map<std::string, std::unordered_map<std::string, std::string>> gCachedRoomMembers;

#if defined(__arm64__)
std::atomic<BatchUpdateFn> gOriginal{nullptr};
uint8_t *gEntryAddress = nullptr;
uint8_t gSavedEntry[16] = {};
void *gTrampoline = nullptr;
uint8_t *gTrampolineEntry = nullptr;
#elif defined(__x86_64__)
WCRX86Hook gX86Hook = {};
#endif

os_log_t MemberHookLog(void) {
    static os_log_t log;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        log = os_log_create("com.wcrefine.mac", "group-leave-member");
    });
    return log;
}

// 仅记录构建号、装卸状态与数量，绝不写入群 ID、微信号、昵称或消息正文。
void AppendDiagLog(NSString *line) {
    if (!line.length) return;
    @autoreleasepool {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/WCRefine"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        NSString *path = [dir stringByAppendingPathComponent:@"group-leave.log"];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
        if ([attrs fileSize] > 256 * 1024) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
        time_t now = time(nullptr);
        struct tm tmBuf = {};
        localtime_r(&now, &tmBuf);
        char ts[32] = {};
        snprintf(ts, sizeof(ts), "%04d-%02d-%02d %02d:%02d:%02d",
                 tmBuf.tm_year + 1900, tmBuf.tm_mon + 1, tmBuf.tm_mday,
                 tmBuf.tm_hour, tmBuf.tm_min, tmBuf.tm_sec);
        NSString *entry = [NSString stringWithFormat:@"%s %@\n", ts, line];
        NSData *data = [entry dataUsingEncoding:NSUTF8StringEncoding];
        if (!data.length) return;
        FILE *fp = fopen(path.fileSystemRepresentation, "a");
        if (fp) {
            fwrite(data.bytes, 1, data.length, fp);
            fclose(fp);
        }
    }
}

NSError *MemberHookError(NSString *message) {
    return [NSError errorWithDomain:@"WCRefineMac.GroupLeaveMemberHook"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey: message ?: @"群成员监控错误"}];
}

dispatch_queue_t InsertQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.wcrefine.mac.group-leave-insert",
                                      DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

bool IsAddressRangeReadable(const void *address, size_t length) {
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
        kern_return_t result = mach_vm_region(mach_task_self(),
                                              &region,
                                              &regionSize,
                                              VM_REGION_BASIC_INFO_64,
                                              reinterpret_cast<vm_region_info_t>(&info),
                                              &infoCount,
                                              &objectName);
        if (objectName != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), objectName);
        if (result != KERN_SUCCESS || regionSize == 0 ||
            region > current || (info.protection & VM_PROT_READ) == 0) {
            return false;
        }
        uintptr_t next = static_cast<uintptr_t>(region + regionSize);
        if (next <= current) return false;
        current = next;
    }
    return true;
}

bool FindWeChatSlide(uintptr_t *outSlide) {
    static const char kSuffix[] = "/Contents/Resources/wechat.dylib";
    const size_t suffixLength = sizeof(kSuffix) - 1;
    for (uint32_t index = 0; index < _dyld_image_count(); ++index) {
        const char *name = _dyld_get_image_name(index);
        if (!name) continue;
        size_t length = strlen(name);
        if (length < suffixLength) continue;
        if (memcmp(name + length - suffixLength, kSuffix, suffixLength) != 0) continue;
        *outSlide = static_cast<uintptr_t>(_dyld_get_image_vmaddr_slide(index));
        return true;
    }
    return false;
}

const MemberHookSites *SitesForBuild(const char *build) {
    if (!build) return nullptr;
#if defined(__arm64__) || defined(__x86_64__)
    for (const MemberHookSites &sites : kMemberHookSites) {
        if (strcmp(sites.build, build) == 0) return &sites;
    }
#endif
    return nullptr;
}

bool MatchesBytes(uintptr_t slide, uint64_t offset, const void *expected, size_t length) {
    uintptr_t address = slide + offset;
    if (address < 0x1000 || !IsAddressRangeReadable(reinterpret_cast<const void *>(address), length)) {
        return false;
    }
    return memcmp(reinterpret_cast<const void *>(address), expected, length) == 0;
}

bool VerifySitePrologues(uintptr_t slide, const MemberHookSites *sites) {
    if (!sites) return false;
#if defined(__arm64__)
    return MatchesBytes(slide, sites->batchUpdateChatrooms,
                        kBatchUpdatePrologue, sizeof(kBatchUpdatePrologue)) &&
           MatchesBytes(slide, sites->getChatroomsByNames,
                        kGetChatroomsPrologue, sizeof(kGetChatroomsPrologue)) &&
           MatchesBytes(slide, sites->chatRoomInfoDtor,
                        kRoomDtorPrologue, sizeof(kRoomDtorPrologue)) &&
           MatchesBytes(slide, sites->getAccountContext,
                        kGetAccountCtxPrologue, sizeof(kGetAccountCtxPrologue)) &&
           MatchesBytes(slide, sites->getMessageMgr,
                        kGetMessageMgrPrologue, sizeof(kGetMessageMgrPrologue)) &&
           MatchesBytes(slide, sites->addLocalMsg,
                        kAddLocalMsgPrologue, sizeof(kAddLocalMsgPrologue)) &&
           MatchesBytes(slide, sites->chatMsgSetType,
                        kSetTypePrologue, sizeof(kSetTypePrologue)) &&
           MatchesBytes(slide, sites->serviceLocatorInstance,
                        sites->serviceLocatorPrologue, sizeof(sites->serviceLocatorPrologue)) &&
           MatchesBytes(slide, sites->getCoroutineExecutor,
                        kGetCoroutineExecutorPrologue, sizeof(kGetCoroutineExecutorPrologue)) &&
           MatchesBytes(slide, sites->executorPost,
                        kExecutorPostPrologue, sizeof(kExecutorPostPrologue)) &&
           IsAddressRangeReadable(reinterpret_cast<const void *>(slide + sites->rootGlobal),
                                  sizeof(void *));
#elif defined(__x86_64__)
    return MatchesBytes(slide, sites->batchUpdateChatrooms,
                        kBatchUpdatePrologue, sizeof(kBatchUpdatePrologue)) &&
           MatchesBytes(slide, sites->getChatroomsByNames,
                        kGetChatroomsPrologue, sizeof(kGetChatroomsPrologue)) &&
           MatchesBytes(slide, sites->chatRoomInfoDtor,
                        kRoomDtorPrologue, sizeof(kRoomDtorPrologue)) &&
           MatchesBytes(slide, sites->getAccountContext,
                        kGetAccountCtxPrologue, sizeof(kGetAccountCtxPrologue)) &&
           MatchesBytes(slide, sites->getMessageMgr,
                        kGetMessageMgrPrologue, sizeof(kGetMessageMgrPrologue)) &&
           MatchesBytes(slide, sites->addLocalMsg,
                        kAddLocalMsgPrologue, sizeof(kAddLocalMsgPrologue)) &&
           MatchesBytes(slide, sites->chatMsgSetType,
                        kSetTypePrologue, sizeof(kSetTypePrologue)) &&
           MatchesBytes(slide, sites->serviceLocatorInstance,
                        sites->serviceLocatorPrologue, sizeof(sites->serviceLocatorPrologue)) &&
           MatchesBytes(slide, sites->getCoroutineExecutor,
                        kGetCoroutineExecutorPrologue, sizeof(kGetCoroutineExecutorPrologue)) &&
           MatchesBytes(slide, sites->executorPost,
                        kExecutorPostPrologue, sizeof(kExecutorPostPrologue)) &&
           IsAddressRangeReadable(reinterpret_cast<const void *>(slide + sites->rootGlobal),
                                  sizeof(void *));
#else
    (void)slide;
    return false;
#endif
}

bool EndsWithChatroom(const std::string &value) {
    if (value.size() > kChatroomSuffixLen &&
        value.compare(value.size() - kChatroomSuffixLen,
                      kChatroomSuffixLen, kChatroomSuffix) == 0) {
        return true;
    }
    return value.size() > kImChatroomSuffixLen &&
           value.compare(value.size() - kImChatroomSuffixLen,
                         kImChatroomSuffixLen, kImChatroomSuffix) == 0;
}

bool ReadLibcppStringAt(const void *slot, std::string &out) {
    if (!slot || !IsAddressRangeReadable(slot, 24)) return false;
    WCRLibcppStringView view = WCRInspectLibcppString(reinterpret_cast<const uint8_t *>(slot));
    if (!view.valid || !view.data) return false;
    if (view.length == 0) {
        out.clear();
        return true;
    }
    if (view.length > kMaxFieldBytes) return false;
    if (view.isLong && !IsAddressRangeReadable(view.data, view.length)) return false;
    out.assign(view.data, view.length);
    return true;
}

struct RoomSnapshot {
    std::string groupID;
    // wxid -> 群名片 displayName（可能为空）
    std::unordered_map<std::string, std::string> members;
};

bool ExtractRoomSnapshot(const uint8_t *roomBase, RoomSnapshot *out) {
    if (!roomBase || !out || !IsAddressRangeReadable(roomBase, kChatRoomInfoStride)) {
        return false;
    }
    std::string groupID;
    if (!ReadLibcppStringAt(roomBase + kChatRoomNameOffset, groupID) ||
        !EndsWithChatroom(groupID)) {
        return false;
    }
    int32_t memberCount = 0;
    memcpy(&memberCount, roomBase + kChatRoomMemberCountOffset, sizeof(memberCount));
    if (memberCount <= 0 || memberCount > kMaxMembersPerRoom) {
        return false;
    }
    const void *const *elements = nullptr;
    memcpy(&elements, roomBase + kChatRoomMemberElementsOffset, sizeof(elements));
    if (!elements ||
        !IsAddressRangeReadable(elements, static_cast<size_t>(memberCount) * sizeof(void *))) {
        return false;
    }

    out->groupID = std::move(groupID);
    out->members.clear();
    out->members.reserve(static_cast<size_t>(memberCount));
    for (int32_t idx = 0; idx < memberCount; ++idx) {
        const auto *member = reinterpret_cast<const uint8_t *>(elements[idx]);
        if (!member || !IsAddressRangeReadable(member, kMemberInfoHasBitsOffset + sizeof(uint32_t))) {
            continue;
        }
        uint32_t hasBits = 0;
        memcpy(&hasBits, member + kMemberInfoHasBitsOffset, sizeof(hasBits));
        if ((hasBits & kMemberHasUserNameBit) == 0) continue;

        const void *userPtr = nullptr;
        memcpy(&userPtr, member + kMemberInfoUserNamePtrOffset, sizeof(userPtr));
        std::string wxid;
        if (!ReadLibcppStringAt(userPtr, wxid)) continue;
        if (wxid.empty() || wxid.size() > 128 ||
            wxid == out->groupID || EndsWithChatroom(wxid)) {
            continue;
        }

        std::string displayName;
        if ((hasBits & kMemberHasDisplayNameBit) != 0) {
            const void *displayPtr = nullptr;
            memcpy(&displayPtr, member + kMemberInfoDisplayNamePtrOffset, sizeof(displayPtr));
            ReadLibcppStringAt(displayPtr, displayName);
        }
        out->members.emplace(std::move(wxid), std::move(displayName));
    }
    return !out->members.empty();
}

void ReleaseSharedPtr(WCRSharedPtr &value, uintptr_t slide, uint64_t releaseControl) {
    void *control = value.control;
    value.ptr = nullptr;
    value.control = nullptr;
    if (!slide || !control || !releaseControl) return;
    if (!IsAddressRangeReadable(control, 24)) return;
    auto *ref = reinterpret_cast<std::atomic<long> *>(control) + 1;
    if (ref->fetch_sub(1, std::memory_order_acq_rel) != 0) return;
    void *vtable = *reinterpret_cast<void **>(control);
    if (!vtable ||
        !IsAddressRangeReadable(reinterpret_cast<const char *>(vtable) + 16, sizeof(void *))) {
        return;
    }
    auto destroy = *reinterpret_cast<void (**)(void *)>(
        reinterpret_cast<char *>(vtable) + 16);
    if (destroy) destroy(control);
    reinterpret_cast<void (*)(void *)>(slide + releaseControl)(control);
}

struct SharedPtrReleaseGuard {
    WCRSharedPtr &target;
    uintptr_t slide;
    uint64_t releaseControl;
    SharedPtrReleaseGuard(WCRSharedPtr &t, uintptr_t s, uint64_t rc)
        : target(t), slide(s), releaseControl(rc) {}
    ~SharedPtrReleaseGuard() { ReleaseSharedPtr(target, slide, releaseControl); }
    SharedPtrReleaseGuard(const SharedPtrReleaseGuard &) = delete;
    SharedPtrReleaseGuard &operator=(const SharedPtrReleaseGuard &) = delete;
};

struct OldRoomsGuard {
    WCRRawVec &vec;
    void (*dtor)(void *);
    OldRoomsGuard(WCRRawVec &v, void (*d)(void *)) : vec(v), dtor(d) {}
    ~OldRoomsGuard() {
        if (!vec.begin) return;
        if (vec.end >= vec.begin &&
            ((static_cast<size_t>(vec.end - vec.begin) % kChatRoomInfoStride) == 0) &&
            dtor) {
            for (uint8_t *cur = vec.end; cur > vec.begin;) {
                cur -= kChatRoomInfoStride;
                dtor(cur);
            }
        }
        ::operator delete(vec.begin);
        vec.begin = nullptr;
        vec.end = nullptr;
        vec.cap = nullptr;
    }
    OldRoomsGuard(const OldRoomsGuard &) = delete;
    OldRoomsGuard &operator=(const OldRoomsGuard &) = delete;
};

bool InsertLocalLeaveSysMsg(uintptr_t slide,
                            const MemberHookSites *sites,
                            const std::string &groupID,
                            const std::string &selfWXID,
                            const std::string &payload,
                            double epoch) {
    if (!slide || !sites || groupID.empty() || payload.empty()) return false;
    if (sites->chatMsgSize > kMaxChatMsgBytes ||
        sites->finalizedOffset >= sites->chatMsgSize) {
        return false;
    }

    const void *rootSlot = reinterpret_cast<const void *>(slide + sites->rootGlobal);
    if (!IsAddressRangeReadable(rootSlot, sizeof(void *))) return false;
    void *rootRaw = nullptr;
    memcpy(&rootRaw, rootSlot, sizeof(rootRaw));
    if (!rootRaw) return false;

    auto getRoot = reinterpret_cast<WCRSharedPtr (*)()>(slide + sites->getRoot);
    WCRSharedPtr root = getRoot();
    SharedPtrReleaseGuard rootGuard{root, slide, sites->releaseControl};
    if (!root.ptr) return false;

    auto getAccountContext = reinterpret_cast<WCRSharedPtr (*)(void *)>(
        slide + sites->getAccountContext);
    WCRSharedPtr accountCtx = getAccountContext(root.ptr);
    SharedPtrReleaseGuard ctxGuard{accountCtx, slide, sites->releaseControl};
    if (!accountCtx.ptr) return false;

    auto getMessageMgr = reinterpret_cast<WCRSharedPtr (*)(void *)>(
        slide + sites->getMessageMgr);
    WCRSharedPtr msgMgr = getMessageMgr(accountCtx.ptr);
    SharedPtrReleaseGuard mgrGuard{msgMgr, slide, sites->releaseControl};
    if (!msgMgr.ptr) return false;

    auto ctor = reinterpret_cast<void (*)(void *)>(slide + sites->chatMsgCtor);
    auto dtor = reinterpret_cast<void (*)(void *)>(slide + sites->chatMsgDtor);
    auto setType = reinterpret_cast<void (*)(void *, uint32_t)>(slide + sites->chatMsgSetType);
    auto finalize = reinterpret_cast<void (*)(void *, uint32_t)>(slide + sites->chatMsgFinalize);
    auto addLocalMsg = reinterpret_cast<uint8_t (*)(void *, void *)>(slide + sites->addLocalMsg);

    alignas(16) uint8_t msgBuf[kMaxChatMsgBytes] = {};
    ctor(msgBuf);
    struct ChatMsgGuard {
        void *ptr;
        void (*destroy)(void *);
        ~ChatMsgGuard() {
            if (ptr && destroy) destroy(ptr);
        }
    } msgGuard{msgBuf, dtor};

    setType(msgBuf, 10000u);

    const std::string &toUser = selfWXID.empty() ? groupID : selfWXID;
    reinterpret_cast<std::string *>(msgBuf + kChatMsgFromOffset)->assign(groupID);
    reinterpret_cast<std::string *>(msgBuf + kChatMsgToOffset)->assign(toUser);

    uint64_t serverID = 0;
    uint32_t nowSec = static_cast<uint32_t>(epoch > 0 ? epoch : static_cast<double>(time(nullptr)));
    uint64_t nowMs = static_cast<uint64_t>(nowSec) * 1000ULL;
    uint32_t status = 1u;
    memcpy(msgBuf + kChatMsgServerIDOffset, &serverID, sizeof(serverID));
    memcpy(msgBuf + kChatMsgCreateTimeMsOffset, &nowMs, sizeof(nowMs));
    memcpy(msgBuf + kChatMsgCreateTimeSecOffset, &nowSec, sizeof(nowSec));
    memcpy(msgBuf + kChatMsgStatusOffset, &status, sizeof(status));

    msgBuf[sites->finalizedOffset] = 0;
    reinterpret_cast<std::string *>(msgBuf + kChatMsgContentOffset)->assign(payload);

    finalize(msgBuf, 1u);
    uint8_t ok = addLocalMsg(msgMgr.ptr, msgBuf);
    return ok != 0;
}

struct PendingDeparture {
    std::string groupID;
    std::string wxid;
    std::string displayName;
};

NSString *UTF8String(const std::string &value) {
    if (value.empty()) return @"";
    return [[NSString alloc] initWithBytes:value.data()
                                    length:value.size()
                                  encoding:NSUTF8StringEncoding] ?: @"";
}

uint8_t BatchUpdateChatroomsHook(void *storage, const void *roomsVec, uint8_t flag) {
#if defined(__x86_64__)
    BatchUpdateFn original = gX86Hook.original<BatchUpdateFn>();
#elif defined(__arm64__)
    BatchUpdateFn original = gOriginal.load(std::memory_order_acquire);
#else
    BatchUpdateFn original = nullptr;
#endif
    if (!original) return 0;

    static thread_local bool tInHook = false;
    if (!gActive.load(std::memory_order_acquire) || tInHook || !storage || !roomsVec) {
        return original(storage, roomsVec, flag);
    }

    uintptr_t slide = gSlide.load(std::memory_order_acquire);
    const MemberHookSites *sites = gSites.load(std::memory_order_acquire);
    if (!slide || !sites) {
        return original(storage, roomsVec, flag);
    }

    tInHook = true;
    struct ReentrancyGuard {
        bool &flagRef;
        ~ReentrancyGuard() { flagRef = false; }
    } reentrancyGuard{tInHook};

    std::vector<PendingDeparture> departures;
    double eventEpoch = 0;

    try {
        if (IsAddressRangeReadable(roomsVec, sizeof(WCRRawVec))) {
            struct RawVecView {
                uint8_t *begin;
                uint8_t *end;
                uint8_t *cap;
            };
            RawVecView inVec = {};
            memcpy(&inVec, roomsVec, sizeof(inVec));
            if (inVec.begin && inVec.end > inVec.begin) {
                size_t byteLen = static_cast<size_t>(inVec.end - inVec.begin);
                if ((byteLen % kChatRoomInfoStride) == 0) {
                    size_t roomCount = byteLen / kChatRoomInfoStride;
                    if (roomCount > 0 && roomCount <= kMaxRoomsPerBatch) {
                        std::unordered_map<std::string, RoomSnapshot> newByGroup;
                        std::vector<std::string> queryNames;
                        queryNames.reserve(roomCount);
                        for (size_t i = 0; i < roomCount; ++i) {
                            RoomSnapshot snap;
                            if (!ExtractRoomSnapshot(inVec.begin + i * kChatRoomInfoStride, &snap)) {
                                continue;
                            }
                            if (newByGroup.find(snap.groupID) == newByGroup.end()) {
                                queryNames.push_back(snap.groupID);
                            }
                            {
                                std::lock_guard<std::mutex> lock(gRoomCacheMutex);
                                gCachedRoomMembers[snap.groupID] = snap.members;
                            }
                            newByGroup[snap.groupID] = std::move(snap);
                        }

                        if (!queryNames.empty()) {
                            std::string selfWXID;
                            @autoreleasepool {
                                NSString *selfNS = WCROriginalIDSelfWXID();
                                if (selfNS.length > 0 && selfNS.UTF8String) {
                                    selfWXID = selfNS.UTF8String;
                                }
                            }

                            auto getByNames = reinterpret_cast<
                                WCRRawVec (*)(void *, const std::vector<std::string> *)>(
                                slide + sites->getChatroomsByNames);
                            auto roomDtor = reinterpret_cast<void (*)(void *)>(
                                slide + sites->chatRoomInfoDtor);

                            WCRRawVec oldVec = getByNames(storage, &queryNames);
                            OldRoomsGuard oldGuard{oldVec, roomDtor};

                            if (oldVec.begin && oldVec.end > oldVec.begin) {
                                size_t oldBytes = static_cast<size_t>(oldVec.end - oldVec.begin);
                                if ((oldBytes % kChatRoomInfoStride) == 0) {
                                    size_t oldCount = oldBytes / kChatRoomInfoStride;
                                    if (oldCount > kMaxRoomsPerBatch) oldCount = kMaxRoomsPerBatch;
                                    for (size_t i = 0; i < oldCount; ++i) {
                                        RoomSnapshot oldSnap;
                                        if (!ExtractRoomSnapshot(oldVec.begin + i * kChatRoomInfoStride,
                                                                 &oldSnap)) {
                                            continue;
                                        }
                                        // 首次同步或原本不足 2 人的群不计差量。
                                        if (oldSnap.members.size() < 2) continue;
                                        auto itNew = newByGroup.find(oldSnap.groupID);
                                        if (itNew == newByGroup.end()) continue;
                                        const auto &newMembers = itNew->second.members;
                                        if (newMembers.empty()) continue;

                                        // 若本人原本在群里、新列表里已不在（本人退群或被移出），整群跳过。
                                        if (!selfWXID.empty() &&
                                            oldSnap.members.find(selfWXID) != oldSnap.members.end() &&
                                            newMembers.find(selfWXID) == newMembers.end()) {
                                            continue;
                                        }

                                        std::vector<PendingDeparture> roomRemoved;
                                        for (const auto &kv : oldSnap.members) {
                                            if (!selfWXID.empty() && kv.first == selfWXID) continue;
                                            if (newMembers.find(kv.first) == newMembers.end()) {
                                                roomRemoved.push_back({oldSnap.groupID, kv.first, kv.second});
                                            }
                                        }
                                        if (roomRemoved.empty()) continue;
                                        // 群解散/重置防护：一次骤减超过 10 人且剩余 <= 1 人时忽略。
                                        if (roomRemoved.size() > 10 && newMembers.size() <= 1) {
                                            continue;
                                        }
                                        if (roomRemoved.size() > kMaxDeparturesPerRoom) {
                                            roomRemoved.resize(kMaxDeparturesPerRoom);
                                        }
                                        departures.insert(departures.end(),
                                                          std::make_move_iterator(roomRemoved.begin()),
                                                          std::make_move_iterator(roomRemoved.end()));
                                    }
                                }
                            }
                            if (!departures.empty()) {
                                eventEpoch = static_cast<double>(time(nullptr));
                            }
                        }
                    }
                }
            }
        }
    } catch (...) {
        departures.clear();
    }

    uint8_t ok = original(storage, roomsVec, flag);
    if (ok != 0 && !departures.empty() && gActive.load(std::memory_order_acquire)) {
        auto batch = std::make_shared<std::vector<PendingDeparture>>(std::move(departures));
        AppendDiagLog([NSString stringWithFormat:@"diff detected count=%lu",
                       (unsigned long)batch->size()]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kInsertDelayNs), InsertQueue(), ^{
            if (!gActive.load(std::memory_order_acquire)) return;
            uintptr_t activeSlide = gSlide.load(std::memory_order_acquire);
            const MemberHookSites *activeSites = gSites.load(std::memory_order_acquire);
            if (!activeSlide || !activeSites) return;
            @autoreleasepool {
                std::string selfWXID;
                NSString *selfNS = WCROriginalIDSelfWXID();
                if (selfNS.length > 0 && selfNS.UTF8String) {
                    selfWXID = selfNS.UTF8String;
                }
                std::vector<std::pair<std::string, std::string>> readyItems;
                readyItems.reserve(batch->size());
                size_t skipped = 0;
                for (const auto &dep : *batch) {
                    if (!gActive.load(std::memory_order_acquire)) break;
                    NSString *groupNS = UTF8String(dep.groupID);
                    NSString *wxidNS = UTF8String(dep.wxid);
                    NSString *displayNS = dep.displayName.empty() ? nil : UTF8String(dep.displayName);
                    NSString *liveNick = WCRContactShowNameLive(wxidNS);
                    NSString *payloadNS = WCRGroupLeaveConsumeMemberDeparture(
                        groupNS, wxidNS, displayNS, liveNick, eventEpoch);
                    if (payloadNS.length == 0) {
                        skipped++;
                        continue;
                    }
                    NSUInteger byteLen = [payloadNS lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
                    const char *bytes = payloadNS.UTF8String;
                    if (!bytes || byteLen == NSNotFound || byteLen == 0) {
                        skipped++;
                        continue;
                    }
                    readyItems.emplace_back(dep.groupID, std::string(bytes, byteLen));
                }

                if (readyItems.empty()) {
                    os_log_info(MemberHookLog(),
                                "member-diff processed inserted=0 skipped=%zu failed=0",
                                skipped);
                    AppendDiagLog([NSString stringWithFormat:
                        @"insert done inserted=0 skipped=%zu failed=0", skipped]);
                    return;
                }

                // MessageMgr 获取内部依赖微信协程 TLS 上下文；在普通 GCD 线程上直接调用
                // 会因 TLS 为空解引用 +0x288 崩溃，因此投递到微信协程执行器执行写入。
                using ServiceLocatorInstanceFn = void *(*)(void);
                using GetCoroutineExecutorFn = std::shared_ptr<void> (*)(void *);
                using ExecutorPostFn = std::shared_ptr<void> (*)(void *,
                                                                 const WCRSourceLocation *,
                                                                 std::function<void()> *,
                                                                 int32_t);
                try {
                    auto locatorFn = reinterpret_cast<ServiceLocatorInstanceFn>(
                        activeSlide + activeSites->serviceLocatorInstance);
                    void *locator = locatorFn();
                    if (!locator) {
                        AppendDiagLog(@"insert skip reason=locator_null");
                        return;
                    }
                    auto getExecFn = reinterpret_cast<GetCoroutineExecutorFn>(
                        activeSlide + activeSites->getCoroutineExecutor);
                    std::shared_ptr<void> executor = getExecFn(locator);
                    if (!executor) {
                        AppendDiagLog(@"insert skip reason=executor_null");
                        return;
                    }
                    WCRSourceLocation loc = {
                        "WCRGroupLeaveMemberInsert",
                        "WCRGroupLeaveMemberHook.mm",
                        1,
                        0,
                        0,
                    };
                    auto itemsPtr = std::make_shared<std::vector<std::pair<std::string, std::string>>>(
                        std::move(readyItems));
                    std::function<void()> task = [activeSlide, activeSites, itemsPtr, selfWXID,
                                                  eventEpoch, skipped]() {
                        if (!gActive.load(std::memory_order_acquire)) return;
                        @autoreleasepool {
                            size_t inserted = 0;
                            size_t failed = 0;
                            for (const auto &item : *itemsPtr) {
                                if (!gActive.load(std::memory_order_acquire)) break;
                                bool didInsert = false;
                                try {
                                    didInsert = InsertLocalLeaveSysMsg(
                                        activeSlide, activeSites, item.first, selfWXID,
                                        item.second, eventEpoch);
                                } catch (...) {
                                    didInsert = false;
                                }
                                if (didInsert) {
                                    inserted++;
                                } else {
                                    failed++;
                                }
                            }
                            os_log_info(MemberHookLog(),
                                        "member-diff processed inserted=%zu skipped=%zu failed=%zu",
                                        inserted, skipped, failed);
                            AppendDiagLog([NSString stringWithFormat:
                                @"insert done inserted=%zu skipped=%zu failed=%zu",
                                inserted, skipped, failed]);
                        }
                    };
                    auto postFn = reinterpret_cast<ExecutorPostFn>(
                        activeSlide + activeSites->executorPost);
                    std::shared_ptr<void> handle = postFn(executor.get(), &loc, &task, 1);
                    (void)handle;
                } catch (...) {
                    AppendDiagLog(@"insert skip reason=executor_post_threw");
                }
            }
        });
    }
    return ok;
}

#if defined(__arm64__)
void Put32(uint8_t *out, size_t offset, uint32_t value) {
    memcpy(out + offset, &value, sizeof(value));
}

void Put64(uint8_t *out, size_t offset, uint64_t value) {
    memcpy(out + offset, &value, sizeof(value));
}
#endif

}  // namespace

BOOL WCRGroupLeaveMemberHookSupportsProfile(const WCRPatchProfile *profile) {
    return profile && profile->buildVersion && SitesForBuild(profile->buildVersion) != nullptr;
}

BOOL WCRGroupLeaveMemberHookInstall(const WCRPatchProfile *profile, NSError **error) {
    std::lock_guard<std::mutex> lock(gInstallMutex);
    if (gInstalled.load(std::memory_order_acquire)) {
        gActive.store(true, std::memory_order_release);
        return YES;
    }
    if (!WCRGroupLeaveMemberHookSupportsProfile(profile)) {
        if (error) *error = MemberHookError(@"当前微信构建尚未登记群成员差量钩子");
        return NO;
    }
    const MemberHookSites *sites = SitesForBuild(profile->buildVersion);
    uintptr_t slide = 0;
    if (!FindWeChatSlide(&slide)) {
        if (error) *error = MemberHookError(@"wechat.dylib 尚未加载");
        return NO;
    }
    if (!VerifySitePrologues(slide, sites)) {
        AppendDiagLog([NSString stringWithFormat:@"install skip build=%s reason=prologue_mismatch",
                       sites->build]);
        if (error) *error = MemberHookError(@"群成员同步函数序言不匹配，拒绝安装");
        return NO;
    }

    uint8_t *entry = reinterpret_cast<uint8_t *>(slide + sites->batchUpdateChatrooms);
    gSlide.store(slide, std::memory_order_release);
    gSites.store(sites, std::memory_order_release);

#if defined(__arm64__)
    void *trampoline = gTrampoline;
    if (!trampoline || gTrampolineEntry != entry) {
        trampoline = mmap(nullptr, kArmTrampBytes, PROT_READ | PROT_WRITE,
                          MAP_PRIVATE | MAP_ANON, -1, 0);
        if (trampoline == MAP_FAILED) {
            if (error) *error = MemberHookError(@"无法分配群成员钩子跳板");
            return NO;
        }
        auto *t = static_cast<uint8_t *>(trampoline);
        memcpy(t, kBatchUpdatePrologue, sizeof(kBatchUpdatePrologue));
        Put32(t, 0x10, 0x58000051u);  // ldr x17, [pc, #8]
        Put32(t, 0x14, 0xD61F0220u);  // br x17
        Put64(t, 0x18, reinterpret_cast<uint64_t>(entry) + 16);
        sys_icache_invalidate(t, kArmTrampBytes);
        if (mprotect(trampoline, kArmTrampBytes, PROT_READ | PROT_EXEC) != 0) {
            int savedErrno = errno;
            munmap(trampoline, kArmTrampBytes);
            if (error) {
                *error = MemberHookError([NSString stringWithFormat:
                    @"无法将群成员钩子跳板设为可执行: %s", strerror(savedErrno)]);
            }
            return NO;
        }
        gTrampoline = trampoline;
        gTrampolineEntry = entry;
    }

    memcpy(gSavedEntry, entry, sizeof(gSavedEntry));
    gEntryAddress = entry;
    gOriginal.store(reinterpret_cast<BatchUpdateFn>(trampoline), std::memory_order_release);
    gActive.store(true, std::memory_order_release);

    uint32_t patchBytes[4] = {};
    patchBytes[0] = 0x58000051u;  // ldr x17, [pc, #8]
    patchBytes[1] = 0xD61F0220u;  // br x17
    uint64_t hookAddr = reinterpret_cast<uint64_t>(&BatchUpdateChatroomsHook);
    memcpy(&patchBytes[2], &hookAddr, sizeof(hookAddr));
    if (!WCRPatchCodeBytes(entry, patchBytes, sizeof(patchBytes), error)) {
        gActive.store(false, std::memory_order_release);
        gEntryAddress = nullptr;
        AppendDiagLog([NSString stringWithFormat:@"install failed build=%s reason=patch_failed",
                       sites->build]);
        return NO;
    }
    gInstalled.store(true, std::memory_order_release);
    os_log_info(MemberHookLog(), "member-diff hook installed for build %{public}s", sites->build);
    AppendDiagLog([NSString stringWithFormat:@"installed build=%s arch=arm64", sites->build]);
    return YES;
#elif defined(__x86_64__)
    gActive.store(true, std::memory_order_release);
    if (!WCRX86HookInstall(&gX86Hook, entry,
                           kBatchUpdatePrologue, sizeof(kBatchUpdatePrologue),
                           sizeof(kBatchUpdatePrologue),
                           reinterpret_cast<void *>(&BatchUpdateChatroomsHook), error)) {
        gActive.store(false, std::memory_order_release);
        AppendDiagLog([NSString stringWithFormat:@"install failed build=%s reason=x86_patch_failed",
                       sites->build]);
        return NO;
    }
    gInstalled.store(true, std::memory_order_release);
    os_log_info(MemberHookLog(), "member-diff hook installed for build %{public}s", sites->build);
    AppendDiagLog([NSString stringWithFormat:@"installed build=%s arch=x86_64", sites->build]);
    return YES;
#else
    if (error) *error = MemberHookError(@"不支持当前架构");
    return NO;
#endif
}

BOOL WCRGroupLeaveMemberHookUninstall(NSError **error) {
    std::lock_guard<std::mutex> lock(gInstallMutex);
    gActive.store(false, std::memory_order_release);
    if (!gInstalled.load(std::memory_order_acquire)) return YES;
#if defined(__arm64__)
    if (gEntryAddress &&
        !WCRPatchCodeBytes(gEntryAddress, gSavedEntry, sizeof(gSavedEntry), error)) {
        return NO;
    }
    gInstalled.store(false, std::memory_order_release);
    gEntryAddress = nullptr;
    AppendDiagLog(@"uninstalled arch=arm64");
    return YES;
#elif defined(__x86_64__)
    if (!WCRX86HookUninstall(&gX86Hook, error)) return NO;
    gInstalled.store(false, std::memory_order_release);
    AppendDiagLog(@"uninstalled arch=x86_64");
    return YES;
#else
    (void)error;
    gInstalled.store(false, std::memory_order_release);
    return YES;
#endif
}

BOOL WCRGroupLeaveMemberHookIsInstalled(void) {
    return gInstalled.load(std::memory_order_acquire) && gActive.load(std::memory_order_acquire);
}

NSArray<NSDictionary<NSString *, NSString *> *> *WCRGroupLeaveQueryRoomMembers(NSString *groupID) {
    if (![groupID isKindOfClass:[NSString class]] || groupID.length == 0) return @[];
    std::string key(groupID.UTF8String ?: "");
    if (key.empty()) return @[];
    std::unordered_map<std::string, std::string> snapshot;
    {
        std::lock_guard<std::mutex> lock(gRoomCacheMutex);
        auto it = gCachedRoomMembers.find(key);
        if (it == gCachedRoomMembers.end()) return @[];
        snapshot = it->second;
    }
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *result =
        [NSMutableArray arrayWithCapacity:snapshot.size()];
    for (const auto &kv : snapshot) {
        NSString *wxid = UTF8String(kv.first);
        if (wxid.length == 0) continue;
        NSString *display = UTF8String(kv.second);
        [result addObject:@{
            @"wxid": wxid,
            @"displayName": display ?: @"",
        }];
    }
    return result;
}
