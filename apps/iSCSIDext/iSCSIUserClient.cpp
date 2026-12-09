//
//  iSCSIUserClient.cpp
//  Skeleton user client: owns the shared IOBufferMemoryDescriptor ring and
//  routes daemon calls to the controller. See iSCSIUserClientShared.h for the
//  selector and ring definitions.
//

#include <os/log.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IOUserClient.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>

#include "iSCSIUserClient.h"
#include "iSCSIDext.h"
#include "iSCSIUserClientShared.h"

#define Log(fmt, ...) os_log(OS_LOG_DEFAULT, "iSCSIUserClient: " fmt, ##__VA_ARGS__)

struct iSCSIUserClient_IVars
{
    iSCSIDext * controller; // our provider; owns the arena and the task table (accessed atomically)
    // Whether THIS client holds exclusive data-plane ownership.
    bool ownsDataPlane;
    // Whether THIS client ever published the LUN.
    bool didPublish;
};

static inline iSCSIDext * LoadController(iSCSIUserClient_IVars * ivars)
{
    if (ivars == nullptr) return nullptr;
    return __atomic_load_n(&ivars->controller, __ATOMIC_ACQUIRE);
}

bool iSCSIUserClient::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(iSCSIUserClient_IVars, 1);
    return ivars != nullptr;
}

void iSCSIUserClient::free()
{
    IOSafeDeleteNULL(ivars, iSCSIUserClient_IVars, 1);
    super::free();
}

kern_return_t
IMPL(iSCSIUserClient, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) return ret;

    iSCSIDext * ctrl = OSDynamicCast(iSCSIDext, provider);
    if (ctrl == nullptr) {
        Log("Start: provider is not iSCSIDext");
        return kIOReturnNoDevice;
    }
    __atomic_store_n(&ivars->controller, ctrl, __ATOMIC_RELEASE);
    Log("Start: user client connected");
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIUserClient, Stop)
{
    Log("Stop: user client disconnected");
    iSCSIDext * ctrl = __atomic_exchange_n(&ivars->controller, nullptr, __ATOMIC_ACQ_REL);
    if (ctrl != nullptr) {
        if (ivars->didPublish) {
            ctrl->AbortAllParkedTasks("daemon disconnected");
            ctrl->SetLUNGeometry(0, 0); // back to NOT READY
        }
        if (ivars->ownsDataPlane) {
            ctrl->ReleaseDataClient(this);
            ivars->ownsDataPlane = false;
        }
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t
IMPL(iSCSIUserClient, CopyClientMemoryForType)
{
    iSCSIDext * ctrl = LoadController(ivars);
    if (type == kISCSIUserClientSetRingBuffer && ctrl != nullptr) {
        if (!ivars->ownsDataPlane) {
            if (!ctrl->ClaimDataClient(this)) {
                Log("CopyClientMemoryForType refused: another data client owns the arena");
                return kIOReturnExclusiveAccess;
            }
            ivars->ownsDataPlane = true;
        }
        IOBufferMemoryDescriptor * arena = ctrl->CopyPayloadArena();
        if (arena == nullptr) return kIOReturnNoMemory;
        *memory = arena; // already retained for the caller
        return kIOReturnSuccess;
    }
    return super::CopyClientMemoryForType(type, options, memory, SUPERDISPATCH);
}

// ExternalMethod is the dispatch entry point; iig keeps it in the class but
// generates no trampoline, so implement it as a plain C++ override.
kern_return_t
iSCSIUserClient::ExternalMethod(
    uint64_t selector,
    IOUserClientMethodArguments * arguments,
    const IOUserClientMethodDispatch * dispatch,
    OSObject * target,
    void * reference)
{
    iSCSIDext * ctrl = LoadController(ivars);
    if (ctrl == nullptr) {
        return kIOReturnNotAttached;
    }

    // Read-only stats are safe for any authorized client (e.g. dext-stats).
    if (selector == kISCSIUserClientGetStats) {
        if (arguments->scalarOutputCount < kISCSIStatsScalarCount) {
            return kIOReturnBadArgument;
        }
        uint64_t stats[kISCSIStatsScalarCount] = {};
        ctrl->CopyStats(stats, kISCSIStatsScalarCount);
        for (uint32_t i = 0; i < kISCSIStatsScalarCount; i++) {
            arguments->scalarOutput[i] = stats[i];
        }
        arguments->scalarOutputCount = kISCSIStatsScalarCount;
        return kIOReturnSuccess;
    }

    // All mutating / data-plane selectors require exclusive data-plane ownership.
    if (!ivars->ownsDataPlane) {
        if (!ctrl->ClaimDataClient(this)) {
            Log("ExternalMethod(%llu) refused: not the exclusive data client", selector);
            return kIOReturnExclusiveAccess;
        }
        ivars->ownsDataPlane = true;
    }
    if (!ctrl->IsDataClient(this)) {
        return kIOReturnExclusiveAccess;
    }

    switch (selector) {
        case kISCSIUserClientPublishLUN: {
            if (arguments->scalarInputCount < 2) return kIOReturnBadArgument;
            if (!ctrl->SetLUNGeometry((uint32_t)arguments->scalarInput[0],
                                      arguments->scalarInput[1])) {
                return kIOReturnBadArgument;
            }
            ivars->didPublish = true;
            return kIOReturnSuccess;
        }
        case kISCSIUserClientUnpublishLUN:
            if (!ivars->didPublish) return kIOReturnNotPermitted;
            ctrl->AbortAllParkedTasks("LUN unpublished");
            ctrl->SetLUNGeometry(0, 0);
            ivars->didPublish = false;
            return kIOReturnSuccess;

        case kISCSIUserClientFetchTask: {
            if (arguments->scalarOutputCount < kISCSIFetchScalarCount) {
                return kIOReturnBadArgument;
            }
            uint64_t tag = 0, cdbLow = 0, cdbHigh = 0;
            uint32_t slot = 0, tgt = 0, lun = 0, dir = 0, len = 0, cdbLen = 0;
            if (!ctrl->FetchPendingTask(&tag, &slot, &tgt, &lun,
                                        &dir, &len, &cdbLow,
                                        &cdbHigh, &cdbLen)) {
                tag = 0; // idle
            }
            arguments->scalarOutput[kISCSIFetchTaskTag]        = tag;
            arguments->scalarOutput[kISCSIFetchSlotIndex]      = slot;
            arguments->scalarOutput[kISCSIFetchTargetID]       = tgt;
            arguments->scalarOutput[kISCSIFetchLUN]            = lun;
            arguments->scalarOutput[kISCSIFetchDirection]      = dir;
            arguments->scalarOutput[kISCSIFetchTransferLength] = len;
            arguments->scalarOutput[kISCSIFetchCDBLow]         = cdbLow;
            arguments->scalarOutput[kISCSIFetchCDBHigh]        = cdbHigh;
            arguments->scalarOutput[kISCSIFetchCDBLength]      = cdbLen;
            arguments->scalarOutputCount = kISCSIFetchScalarCount;
            return kIOReturnSuccess;
        }

        case kISCSIUserClientCompleteTask: {
            if (arguments->scalarInputCount < kISCSICompleteScalarCount) {
                return kIOReturnBadArgument;
            }
            ctrl->CompleteTaskFromDaemonEx(
                arguments->scalarInput[kISCSICompleteTaskTag],
                (uint32_t)arguments->scalarInput[kISCSICompleteSCSIStatus],
                (uint32_t)arguments->scalarInput[kISCSICompleteDataLength],
                (uint32_t)arguments->scalarInput[kISCSICompleteSenseLength]);
            return kIOReturnSuccess;
        }
        case kISCSIUserClientTeardownNub:
            Log("TeardownNub");
            return kIOReturnSuccess;
        default:
            return super::ExternalMethod(selector, arguments, dispatch, target, reference);
    }
}
