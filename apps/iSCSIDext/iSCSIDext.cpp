//
//  iSCSIDext.cpp
//  Implementation of the virtual iSCSI SCSI HBA dext.
//
//  Working skeleton wired to the DriverKit SCSI controller contract
//  (SCSIControllerDriverKit, DriverKit 27). The data path is structured
//  around the single-segment framework limitation documented in
//  docs/architecture.md: until Apple ships the "software backend" opt-in
//  (FB23814092), UserProcessParallelTask can only move one physical segment
//  (~4 KiB) per task. TODOs mark where the shared-ring bridge to iscsid plugs
//  in — that plumbing lives in the paired iSCSIUserClient.
//

#include <os/log.h>
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IODispatchQueue.h>
#include <DriverKit/IOLib.h>
#include <DriverKit/IOKitKeys.h>
#include <DriverKit/IOReturn.h>
#include <DriverKit/IOUserClient.h>
#include <DriverKit/IOUserServer.h>
#include <DriverKit/OSAction.h>
#include <DriverKit/OSDictionary.h>
#include <DriverKit/OSNumber.h>
#include <SCSIControllerDriverKit/IOUserSCSIParallelInterfaceController.h>

#include "iSCSIDext.h"
#include "iSCSIUserClientShared.h"

#define Log(fmt, ...) os_log(OS_LOG_DEFAULT, "iSCSIDext: " fmt, ##__VA_ARGS__)

// ---------------------------------------------------------------------------
// Bring-up scaffolding. With this set, the HBA presents ONE target backed by an
// in-dext RAM buffer instead of a real iSCSI LUN. Its only purpose is to prove
// the kernel-side SCSI contract (target publication → probe → task submission →
// completion → /dev/disk) independently of the daemon. Set to 0 once
// UserProcessParallelTask is bridged to iscsid over the shared ring.
// ---------------------------------------------------------------------------
// 0 = real path: READ/WRITE/SYNC CACHE are forwarded to iscsid over the shared
// arena. 1 = bring-up scaffolding backed by an in-dext RAM buffer.
// Set to 1 for the scratch-disk ISOLATION EXPERIMENT (scripts/vm-scratch-apfs.sh):
// serve a RAM buffer from inside the dext, removing the daemon, the network,
// the iSCSI target and the 4Kn block size in one step. If APFS wedges on that
// too, the bug is in our SCSI emulation and the reproducer becomes tiny.
#ifndef ISCSI_DEXT_SCRATCH_DISK
#define ISCSI_DEXT_SCRATCH_DISK 0
#endif

// DIAGNOSTIC BUILD, not a shipping mode. Present the LUN as a FIXED disk
// (RMB=0) that is ready from the moment the controller starts, with geometry
// hardcoded to the scratch target's.
#ifndef ISCSI_DEXT_FIXED_DISK_PROBE
#define ISCSI_DEXT_FIXED_DISK_PROBE 0
#endif
#if ISCSI_DEXT_FIXED_DISK_PROBE
enum : uint64_t { kProbeBlockCount = 10485760 };
enum : uint32_t { kProbeBlockSize  = 4096 };
#endif

// Whether MODE SENSE page 08h reports a write cache (WCE=1). This decides
// whether the kernel has any reason to emit SYNCHRONIZE CACHE at all: with
// WCE=0 the block driver treats every flush as trivially satisfied and the
// device sees nothing. Under investigation — see docs/architecture.md.
// Whether MODE SENSE page 08h reports a write cache (WCE=1). This decides
// whether the kernel emits SYNCHRONIZE CACHE at all: with WCE=0 the block
// driver treats every flush as trivially satisfied and the device never sees
// one — which is exactly the data-unsafe state described in "The flush gap".
// Keep this at 1.
//
// It was set to 0 once as a controlled A/B, to test whether the post-mount
// wedge lived in the barrier machinery. Result: with WCE=0 the daemon logged
// ZERO flushes, confirming the path was genuinely off, and the wedge happened
// anyway (first access completed, second blocked). Barriers are exonerated —
// and since the wedge predates the fixed-disk change, the flush gap and the
// wedge were always two separate bugs that happened to be found together.
#define kAdvertiseWriteCache 1

enum {
    kScratchBlockSize = 512,
    kScratchBlocks    = 1048576,              // 512 MiB — 64 MiB is thin for APFS
};
#define kScratchBytes ((uint64_t)kScratchBlockSize * kScratchBlocks)

// The single target we publish. Must be <= UserReportHighestSupportedDeviceID
// and must not collide with the initiator's own ID.
enum { kVirtualTargetID = 0, kInitiatorID = 7, kHighestTargetID = 7 };

// Reported LUN geometry: fixed in scaffolding mode, daemon-supplied otherwise.
#if ISCSI_DEXT_SCRATCH_DISK
#define kLUNBlockSize  ((uint32_t)kScratchBlockSize)
#define kLUNBlockCount ((uint64_t)kScratchBlocks)
#define kMediumPresent true
#elif ISCSI_DEXT_FIXED_DISK_PROBE
// Ready before the daemon exists, on hardcoded geometry, so the block driver's
// once-per-device init sees a present medium.
#define kLUNBlockSize  (ivars->lunPublished ? ivars->lunBlockSize  : kProbeBlockSize)
#define kLUNBlockCount (ivars->lunPublished ? ivars->lunBlockCount : kProbeBlockCount)
// Present only until the daemon has attached for the FIRST time — that window
// is the entire point of this flag, because the block driver runs its
// once-per-device init there and a device it believes has no medium never gets
// a flush path. Afterwards presence follows the daemon, so its exit still
// drops the media and the kernel's cache with it. Hardwiring this to `true`
// looks equivalent and is not: presence then never changes, the unpublish edge
// disappears, and a dead daemon leaves a disk that serves stale cached pages
// and fails every read.
#define kMediumPresent (ivars->everPublished ? ivars->lunPublished : true)
#else
#define kLUNBlockSize  (ivars->lunBlockSize)
#define kLUNBlockCount (ivars->lunBlockCount)
#define kMediumPresent (ivars->lunPublished)
#endif

// Lifecycle of one slot in the parked-task table. Four contexts touch the
// table concurrently — the controller queue (park), the user client queue
// (fetch/complete), the watchdog thread (timeout), and the stop/TMF paths
// (abort) — so every transition is an atomic CAS on `state` and whoever wins
// the CAS owns the slot until it stores the next state.
//
//   Free ──park──▶ Parking ──fields written──▶ Parked ──fetch──▶ Fetched
//     ▲                                          │                  │
//     │                              (completer or watchdog CAS) Completing
//     │                                          │                  │
//     ├──────────────◀── completion fired ───────┴──────────────────┤
//     │                                                             │
//     └──◀── late daemon completion / expiry / disconnect ── Zombie ┘
//
// Zombie: the watchdog failed a task the daemon had already fetched. The
// kernel got its completion, but the daemon still holds the slot index and may
// yet write into the slot's arena window — so the slot is quarantined (not
// reusable) until the daemon's late completion arrives, the daemon
// disconnects, or the quarantine expires.
enum : uint32_t {
    kSlotFree       = 0,
    kSlotParking    = 1,
    kSlotParked     = 2,
    kSlotFetched    = 3,
    kSlotCompleting = 4,
    kSlotZombie     = 5,
};

// One outstanding SCSI task handed to the daemon. The task's data buffer is
// only obtainable inside UserProcessParallelTask, so we retain the descriptor
// here and copy into it when the daemon answers.
struct ParkedTask
{
    uint32_t   state;        // kSlot*, mutated only via __atomic CAS/stores
    uint64_t   taskTag;
    OSAction * completion;
    IOBufferMemoryDescriptor * dataMD;
    uint8_t *  dataPtr;
    uint64_t   dataLen;
    uint32_t   direction;
    uint64_t   targetID;
    uint64_t   controllerTaskID;
    uint32_t   transferLength;
    uint32_t   cdbLength;
    uint8_t    cdb[16];
    uint64_t   parkTick;     // watchdog tick when this slot was filled
    uint64_t   zombieTick;   // watchdog tick when this slot was quarantined
};

// Slot state helpers. Plain __atomic builtins: DriverKit C++ has no <atomic>.
static inline uint32_t SlotState(ParkedTask * t)
{
    return __atomic_load_n(&t->state, __ATOMIC_ACQUIRE);
}

static inline bool SlotCAS(ParkedTask * t, uint32_t from, uint32_t to)
{
    return __atomic_compare_exchange_n(&t->state, &from, to, false,
                                       __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

static inline void SlotStore(ParkedTask * t, uint32_t to)
{
    __atomic_store_n(&t->state, to, __ATOMIC_RELEASE);
}

// Watchdog cadence. Tasks are failed once they have been parked for roughly
// kWatchdogTimeoutTicks * kWatchdogIntervalMs. Ticks avoid needing a clock.
enum {
    kWatchdogIntervalMs   = 2000,
    kWatchdogTimeoutTicks = 8,   // ~16 seconds
};

struct iSCSIDext_IVars
{
    bool controllerStarted;
    uint64_t highestTargetID; // one virtual target (0) for now
    uint32_t nextTaskID;      // monotonic id handed out by UserMapHBAData
    bool targetPublished;
    IOBufferMemoryDescriptor * scratchMD;
    uint8_t * scratch;
    // Dedicated queue for publishing the target. It must NOT be the default
    // queue: UserCreateTargetForID calls UserInitializeTargetForID back into
    // the dext, and that callback is serviced on the default queue — so if the
    // publish runs there, it blocks waiting for the queue it is occupying.
    IODispatchQueue * publishQueue;

    // --- daemon bridge ---
    // Serializes access to tasks[], geometry, arenaMD/arena, and activeDataClient
    // so ABA slot races, torn task reads, geometry underflows, and arena creation
    // races are structurally impossible. ParallelTaskCompletion is ALWAYS invoked
    // outside this queue.
    IODispatchQueue * stateQueue;
    IOUserClient * activeDataClient;
    IOBufferMemoryDescriptor * arenaMD; // shared payload arena (mapped by daemon)
    uint8_t * arena;
    bool lunPublished;
    // Latches on the first successful publish. Only ISCSI_DEXT_FIXED_DISK_PROBE
    // reads it, to end the "pretend a medium is there" window (see kMediumPresent).
    bool everPublished;
    uint32_t lunBlockSize;
    uint64_t lunBlockCount;
    ParkedTask tasks[kISCSIRequestSlotCount];
    uint64_t nextTaskTag;
    bool watchdogStarted;
    uint32_t watchdogRun; // accessed via __atomic_load_n / __atomic_store_n
    // Read from the park path while the watchdog thread increments it; always
    // accessed with __atomic (relaxed is fine — it only ages slots).
    uint64_t watchdogTick;
    // The watchdog's IOSleep loop occupies its queue FOREVER, so it needs its
    // own — anything else dispatched behind it (media-parameters-changed!)
    // would never run.
    IODispatchQueue * watchdogQueue;

    // Instrumentation, all bumped with relaxed __atomic adds. Logged
    // periodically by the watchdog so a stall can be diagnosed from the VM's
    // log stream alone.
    uint64_t cParked;        // tasks handed to the daemon path
    uint64_t cParkFull;      // parks refused (no free slot -> TASK_SET_FULL)
    uint64_t cFetched;       // tasks the daemon picked up
    uint64_t cCompleted;     // clean daemon completions
    uint64_t cWatchdogFail;  // tasks the watchdog had to fail
    uint64_t cAborted;       // tasks failed by TMF/stop/disconnect paths
    uint64_t cZombieLate;    // zombie slots freed by a late daemon completion
    uint64_t cZombieExpired; // zombie slots freed by quarantine expiry
    // Transfers shortened because the request spanned more than one physical
    // segment (FB23814092). Leading suspect for the wedge — see the log site.
    uint64_t cTruncated;
};

static inline void CountUp(uint64_t * counter)
{
    __atomic_fetch_add(counter, 1, __ATOMIC_RELAXED);
}

// Helper: set an OSNumber into the constraints dictionary.
static bool
SetConstraint(OSDictionary * dict, const char * key, uint64_t value, uint32_t bits = 64)
{
    OSNumber * num = OSNumber::withNumber(value, bits);
    if (num == nullptr) return false;
    bool ok = dict->setObject(key, num);
    OSSafeReleaseNULL(num);
    return ok;
}

bool iSCSIDext::init()
{
    if (!super::init()) return false;
    ivars = IONewZero(iSCSIDext_IVars, 1);
    if (ivars == nullptr) return false;
    ivars->highestTargetID = kHighestTargetID;
    if (IODispatchQueue::Create("iSCSIStateQueue", 0, 0, &ivars->stateQueue) != kIOReturnSuccess ||
        ivars->stateQueue == nullptr) {
        IOSafeDeleteNULL(ivars, iSCSIDext_IVars, 1);
        return false;
    }
    return true;
}

void iSCSIDext::free()
{
    if (ivars != nullptr) {
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            OSSafeReleaseNULL(ivars->tasks[i].completion);
            OSSafeReleaseNULL(ivars->tasks[i].dataMD);
            ivars->tasks[i].dataPtr = nullptr;
            ivars->tasks[i].dataLen = 0;
        }
        OSSafeReleaseNULL(ivars->arenaMD);
        ivars->arena = nullptr;
        OSSafeReleaseNULL(ivars->scratchMD);
        OSSafeReleaseNULL(ivars->publishQueue);
        OSSafeReleaseNULL(ivars->watchdogQueue);
        OSSafeReleaseNULL(ivars->stateQueue);
        ivars->scratch = nullptr;
        ivars->activeDataClient = nullptr;
    }
    IOSafeDeleteNULL(ivars, iSCSIDext_IVars, 1);
    super::free();
}

kern_return_t
IMPL(iSCSIDext, Start)
{
    kern_return_t ret = Start(provider, SUPERDISPATCH);
    if (ret != kIOReturnSuccess) {
        Log("super Start failed: 0x%x", ret);
        return ret;
    }
    Log("Start: virtual iSCSI HBA coming up");
    // RegisterService publishes us when matched on IOUserResources (no
    // hardware provider), letting the daemon open the user client.
    ret = RegisterService();
    if (ret != kIOReturnSuccess) {
        Log("RegisterService failed: 0x%x", ret);
    }
    return ret;
}

kern_return_t
IMPL(iSCSIDext, Stop)
{
    Log("Stop");
    if (ivars != nullptr) {
        __atomic_store_n(&ivars->watchdogRun, 0u, __ATOMIC_RELEASE);
        AbortAllParkedTasks("controller stopping");
    }
    return Stop(provider, SUPERDISPATCH);
}

kern_return_t
IMPL(iSCSIDext, NewUserClient)
{
    (void)type;
    // Instantiates the class named by the personality's UserClientProperties
    // dict (IOUserClass = iSCSIUserClient) with this controller as provider.
    IOService * client = nullptr;
    kern_return_t ret = Create(this, "UserClientProperties", &client);
    if (ret != kIOReturnSuccess || client == nullptr) {
        Log("NewUserClient: Create failed 0x%x", ret);
        return ret == kIOReturnSuccess ? kIOReturnError : ret;
    }
    IOUserClient * uc = OSDynamicCast(IOUserClient, client);
    if (uc == nullptr) {
        Log("NewUserClient: created object is not an IOUserClient");
        client->release();
        return kIOReturnError;
    }
    *userClient = uc;
    Log("NewUserClient: handed out iSCSIUserClient");
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserInitializeController)
{
    Log("UserInitializeController");
    ivars->controllerStarted = false;
    ivars->nextTaskID = 1;

    // The framework REQUIRES that we report HBA constraints before this method
    // returns — UserReportHBAConstraints() is a method we CALL (not a callback
    // we override), and all seven keys below are mandatory. Omitting the call
    // makes Start() fail; omitting a key panics the system.
    OSDictionary * constraints = OSDictionary::withCapacity(8);
    if (constraints == nullptr) {
        Log("UserInitializeController: could not allocate constraints dict");
        return kIOReturnNoMemory;
    }

    // Software controller: the framework's DMA path rejects multi-segment
    // buffers before we ever see them (FB23814092), so advertise a single
    // segment and let IOBreaker split larger requests. maxTransferSize must be
    // >= segmentCount * segmentByteCount.
    bool ok = true;
    ok &= SetConstraint(constraints, kIOMaximumSegmentCountReadKey, 1, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentCountWriteKey, 1, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentByteCountReadKey, kISCSIMaxSegmentByteCount, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentByteCountWriteKey, kISCSIMaxSegmentByteCount, 32);
    ok &= SetConstraint(constraints, kIOMinimumSegmentAlignmentByteCountKey, 1, 32);
    ok &= SetConstraint(constraints, kIOMaximumSegmentAddressableBitCountKey, 64, 32);
    ok &= SetConstraint(constraints, kIOMinimumHBADataAlignmentMaskKey, 1, 64);
    if (!ok) {
        Log("UserInitializeController: failed to populate constraints");
        OSSafeReleaseNULL(constraints);
        return kIOReturnNoMemory;
    }

    kern_return_t ret = UserReportHBAConstraints(constraints);
    OSSafeReleaseNULL(constraints);
    if (ret != kIOReturnSuccess) {
        Log("UserReportHBAConstraints failed: 0x%x", ret);
        return ret;
    }
    Log("UserInitializeController: constraints reported");
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserDoesHBASupportMultiPathing)
{
    *result = false; // single connection/session for now (no MC/S)
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserDoesHBASupportSCSIParallelFeature)
{
    // Pure SPI features (sync/wide/DT negotiation) are meaningless for an
    // iSCSI transport: nothing to negotiate on a virtual bus.
    (void)theValue;
    *result = false;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserGetDMASpecification)
{
    // Must agree with the constraints reported in UserInitializeController:
    // maxTransferSize >= maxSegmentCount * maxSegmentByteCount. We advertise a
    // single segment, so the two are equal.
    *maxTransferSize = kISCSIMaxSegmentByteCount;
    *alignment       = 1;   // byte-aligned; no hardware DMA engine behind us
    *numAddressBits  = 64;  // full 64-bit addressing (software controller)
    *segmentType     = kDMAOutputSegmentHost64;
    Log("UserGetDMASpecification -> maxTransfer=%llu align=%u bits=%u",
        *maxTransferSize, *alignment, *numAddressBits);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserMapBundledParallelTaskCommandAndResponseBuffers)
{
    // Opt out of the bundled/shared-buffer path: returning failure here is the
    // documented way to tell the framework to keep using UserProcessParallelTask
    // and UserCompleteParallelTask. Our own shared ring to iscsid lives behind
    // the user client instead.
    // NB: DriverKit's trimmed IOReturn.h has no kIOReturnFailure; kIOReturnError
    // is the general-error code the framework treats as "not mapped".
    Log("UserMapBundledParallelTaskCommandAndResponseBuffers: declining bundled mode");
    return kIOReturnError;
}

void
IMPL(iSCSIDext, UserProcessBundledParallelTasks)
{
    // Unreachable while we decline bundled mode above, but the base declares it
    // pure-virtual so it must exist.
    Log("UserProcessBundledParallelTasks: unexpected (bundled mode declined)");
}

kern_return_t
IMPL(iSCSIDext, UserMapHBAData)
{
    // Called for every SCSIParallelTask created in the kernel. We keep no
    // per-task DMA state (the daemon owns the buffers); just hand out a
    // unique id the kernel uses to identify the task.
    *uniqueTaskID = __atomic_fetch_add(&ivars->nextTaskID, 1u, __ATOMIC_RELAXED);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserStartController)
{
    Log("UserStartController");
    ivars->controllerStarted = true;

    // Start the watchdog before any task can be parked. It gets a DEDICATED
    // queue: its IOSleep loop occupies the queue permanently, and anything
    // dispatched behind it (SetLUNGeometry's media-parameters-changed call
    // uses publishQueue) would otherwise never run.
    if (!ivars->watchdogStarted) {
        if (ivars->watchdogQueue == nullptr) {
            kern_return_t qret = IODispatchQueue::Create(
                "iSCSIWatchdogQueue", 0, 0, &ivars->watchdogQueue);
            if (qret != kIOReturnSuccess) {
                Log("watchdog queue Create failed: 0x%x", qret);
            }
        }
        if (ivars->publishQueue == nullptr) {
            kern_return_t qret = IODispatchQueue::Create(
                "iSCSIPublishQueue", 0, 0, &ivars->publishQueue);
            if (qret != kIOReturnSuccess) {
                Log("publish queue Create failed: 0x%x", qret);
            }
        }
        if (ivars->watchdogQueue != nullptr) {
            ivars->watchdogStarted = true;
            __atomic_store_n(&ivars->watchdogRun, 1u, __ATOMIC_RELEASE);
            // Retain `this` for the lifetime of the watchdog block so `free()`
            // cannot destroy `ivars` while the loop is running.
            this->retain();
            ivars->watchdogQueue->DispatchAsync(^{
                WatchdogLoop();
                this->release();
            });
        }
    }

#if ISCSI_DEXT_SCRATCH_DISK
    // Back the bring-up target with a RAM buffer.
    if (ivars->scratch == nullptr) {
        kern_return_t ret = IOBufferMemoryDescriptor::Create(
            kIOMemoryDirectionInOut, kScratchBytes, 8, &ivars->scratchMD);
        if (ret != kIOReturnSuccess || ivars->scratchMD == nullptr) {
            Log("scratch buffer Create failed: 0x%x", ret);
            return ret == kIOReturnSuccess ? kIOReturnNoMemory : ret;
        }
        IOAddressSegment seg = {};
        ret = ivars->scratchMD->GetAddressRange(&seg);
        if (ret != kIOReturnSuccess) {
            Log("scratch GetAddressRange failed: 0x%x", ret);
            return ret;
        }
        ivars->scratch = reinterpret_cast<uint8_t *>(seg.address);
        Log("scratch disk ready: %llu bytes (%u-byte blocks)",
            kScratchBytes, (unsigned)kScratchBlockSize);
    }

    // No explicit target publication: UserDoesHBAPerformDeviceManagement()
    // returns false, so the family scans the bus and discovers target 0 by
    // INQUIRY. PublishVirtualTarget() is kept for the eventual daemon-driven
    // path but is deliberately NOT called here (see its deadlock note).
#endif
    return kIOReturnSuccess;
}

// Declared in the .iig, so it must always be defined (it lands in the vtable)
// even though nothing calls it while the family does the bus scan.
void
iSCSIDext::PublishVirtualTarget()
{
    if (ivars->targetPublished) return;

    // Give the framework time to finish bringing the controller up before
    // asking it to create a target. Calling immediately after
    // UserStartController returns blocks forever inside UserCreateTargetForID
    // (the target object is created but never registered, and
    // UserInitializeTargetForID is never called back). Safe to sleep here: this
    // runs on our own private queue, not the queue that services callbacks.
    IOSleep(5000);

    Log("PublishVirtualTarget: calling UserCreateTargetForID(%u)", kVirtualTargetID);

    OSDictionary * targetDict = OSDictionary::withCapacity(1);
    if (targetDict == nullptr) {
        Log("PublishVirtualTarget: no memory for target dict");
        return;
    }
    kern_return_t ret = UserCreateTargetForID(kVirtualTargetID, targetDict);
    OSSafeReleaseNULL(targetDict);
    if (ret != kIOReturnSuccess) {
        Log("UserCreateTargetForID(%u) failed: 0x%x", kVirtualTargetID, ret);
        return;
    }
    ivars->targetPublished = true;
    Log("published virtual target %u", kVirtualTargetID);
}

kern_return_t
IMPL(iSCSIDext, UserInitializeTargetForID)
{
    Log("UserInitializeTargetForID %llu", targetID);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserReportInitiatorIdentifier)
{
    *id = kInitiatorID; // our initiator ID on the virtual bus
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserReportHighestSupportedDeviceID)
{
    // MUST be the real max target ID or targets > 0 never probe.
    *id = ivars->highestTargetID;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserReportMaximumTaskCount)
{
    // DTS guidance: make this high and rely on bundled tasks; sized by ring.
    //
    // Tested at 1 (fully serialized, at most one task outstanding, so the family
    // can never re-enter us mid-completion): APFS STILL WEDGED. Concurrency and
    // re-entrancy in the inline completion path are therefore not the cause, and
    // there is no reason to run with a crippled queue depth.
    *count = kISCSIRequestSlotCount;
    Log("UserReportMaximumTaskCount -> %u", *count);
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserReportHBAHighestLogicalUnitNumber)
{
    *value = 0; // single LUN per target for now
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserDoesHBAPerformDeviceManagement)
{
    // FALSE on purpose: let the SCSI family scan the bus and create targets
    // itself (it INQUIRYs each ID through UserProcessParallelTask). Returning
    // true makes target creation OUR job via UserCreateTargetForID — which
    // reliably hangs for this virtual controller: the target object is created
    // but never registered, UserInitializeTargetForID is never called back, and
    // the call never returns (verified both immediately after
    // UserStartController and 5s later, so it is not a start-timing issue).
    *result = false;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserDoesHBAPerformAutoSense)
{
    *result = true; // daemon returns sense inline in the completion slot
    return kIOReturnSuccess;
}

// --- SCSI helpers, used by both the daemon path and the scaffolding. ---

static inline void PutBE32(uint8_t * p, uint32_t v)
{
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);  p[3] = (uint8_t)v;
}

static inline void PutBE64(uint8_t * p, uint64_t v)
{
    PutBE32(p, (uint32_t)(v >> 32));
    PutBE32(p + 4, (uint32_t)v);
}

static inline uint32_t GetBE32(const uint8_t * p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline uint64_t GetBE64(const uint8_t * p)
{
    return ((uint64_t)GetBE32(p) << 32) | (uint64_t)GetBE32(p + 4);
}

// Fills fixed-format sense data (SPC): response code 0x70.
static uint8_t
MakeSense(uint8_t * sense, uint8_t key, uint8_t asc, uint8_t ascq)
{
    for (int i = 0; i < 18; i++) sense[i] = 0;
    sense[0] = 0x70;      // current error, fixed format
    sense[2] = key;
    sense[7] = 10;        // additional sense length
    sense[12] = asc;
    sense[13] = ascq;
    return 18;
}

// --- Daemon bridge (LOCALONLY; called by iSCSIUserClient in-process). ------

bool
iSCSIDext::ClaimDataClient(IOUserClient * client)
{
    if (client == nullptr || ivars == nullptr || ivars->stateQueue == nullptr) return false;
    __block bool claimed = false;
    ivars->stateQueue->DispatchSync(^{
        if (ivars->activeDataClient == nullptr || ivars->activeDataClient == client) {
            ivars->activeDataClient = client;
            claimed = true;
        }
    });
    return claimed;
}

void
iSCSIDext::ReleaseDataClient(IOUserClient * client)
{
    if (client == nullptr || ivars == nullptr || ivars->stateQueue == nullptr) return;
    ivars->stateQueue->DispatchSync(^{
        if (ivars->activeDataClient == client) {
            ivars->activeDataClient = nullptr;
        }
    });
}

bool
iSCSIDext::IsDataClient(IOUserClient * client)
{
    if (client == nullptr || ivars == nullptr || ivars->stateQueue == nullptr) return false;
    __block bool match = false;
    ivars->stateQueue->DispatchSync(^{
        match = (ivars->activeDataClient == client);
    });
    return match;
}

IOBufferMemoryDescriptor *
iSCSIDext::CopyPayloadArena()
{
    if (ivars == nullptr || ivars->stateQueue == nullptr) return nullptr;
    __block IOBufferMemoryDescriptor * out = nullptr;
    ivars->stateQueue->DispatchSync(^{
        if (ivars->arenaMD == nullptr) {
            IOBufferMemoryDescriptor * md = nullptr;
            kern_return_t ret = IOBufferMemoryDescriptor::Create(
                kIOMemoryDirectionInOut, kISCSIDataRegionBytes, 8, &md);
            if (ret != kIOReturnSuccess || md == nullptr) {
                Log("arena Create failed: 0x%x", ret);
                return;
            }
            IOAddressSegment seg = {};
            if (md->GetAddressRange(&seg) != kIOReturnSuccess ||
                seg.address == 0 || seg.length < kISCSIDataRegionBytes) {
                Log("arena GetAddressRange failed or short (len=%llu)", seg.length);
                OSSafeReleaseNULL(md);
                return;
            }
            ivars->arenaMD = md;
            ivars->arena = reinterpret_cast<uint8_t *>(seg.address);
            memset(ivars->arena, 0, kISCSIDataRegionBytes);
            Log("payload arena ready: %u bytes", (unsigned)kISCSIDataRegionBytes);
        }
        ivars->arenaMD->retain();
        out = ivars->arenaMD;
    });
    return out;
}

bool
iSCSIDext::SetLUNGeometry(uint32_t blockSize, uint64_t blockCount)
{
    if (ivars == nullptr || ivars->stateQueue == nullptr) return false;
    const bool unpublish = (blockSize == 0 && blockCount == 0);
    if (!unpublish) {
        if (blockSize < 512 || blockSize > kISCSISlotPayloadBytes ||
            (blockSize & (blockSize - 1)) != 0 ||
            blockCount == 0 || blockCount > (~0ull / (uint64_t)blockSize)) {
            Log("refusing invalid LUN geometry: %u x %llu", blockSize, blockCount);
            return false;
        }
    }

    __block bool changed = false;
    __block uint32_t newSize = 0;
    __block uint64_t newCount = 0;
    __block bool newPresent = false;
    __block bool published = false;
    ivars->stateQueue->DispatchSync(^{
        uint32_t oldSize    = kLUNBlockSize;
        uint64_t oldCount   = kLUNBlockCount;
        bool     oldPresent = kMediumPresent;

        if (unpublish) {
            ivars->lunPublished  = false;
            ivars->lunBlockSize  = 0;
            ivars->lunBlockCount = 0;
        } else {
            ivars->lunBlockSize  = blockSize;
            ivars->lunBlockCount = blockCount;
            ivars->lunPublished  = true;
            ivars->everPublished = true;
        }

        newSize    = kLUNBlockSize;
        newCount   = kLUNBlockCount;
        newPresent = kMediumPresent;
        published  = ivars->lunPublished;

        changed = (newPresent != oldPresent) ||
                  (newPresent && (newSize != oldSize || newCount != oldCount));
    });

    Log("LUN geometry: %u x %llu (ready=%d) effective %u x %llu present=%d changed=%d",
        blockSize, blockCount, published ? 1 : 0,
        newSize, newCount, newPresent ? 1 : 0, changed ? 1 : 0);

    if (changed && ivars->publishQueue != nullptr) {
        this->retain();
        ivars->publishQueue->DispatchAsync(^{
            kern_return_t r = UserCallMediaParametersHaveChanged();
            Log("media parameters changed -> 0x%x", r);
            this->release();
        });
    }
    return true;
}

void
iSCSIDext::CopyStats(uint64_t * out, uint32_t count)
{
    if (out == nullptr || count < kISCSIStatsScalarCount || ivars == nullptr || ivars->stateQueue == nullptr) return;

    __block uint32_t live = 0, zombies = 0;
    ivars->stateQueue->DispatchSync(^{
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            uint32_t s = SlotState(&ivars->tasks[i]);
            if (s == kSlotParked || s == kSlotFetched) live++;
            else if (s == kSlotZombie) zombies++;
        }
    });

    out[kISCSIStatsParked]        = __atomic_load_n(&ivars->cParked, __ATOMIC_RELAXED);
    out[kISCSIStatsParkFull]      = __atomic_load_n(&ivars->cParkFull, __ATOMIC_RELAXED);
    out[kISCSIStatsFetched]       = __atomic_load_n(&ivars->cFetched, __ATOMIC_RELAXED);
    out[kISCSIStatsCompleted]     = __atomic_load_n(&ivars->cCompleted, __ATOMIC_RELAXED);
    out[kISCSIStatsWatchdogFail]  = __atomic_load_n(&ivars->cWatchdogFail, __ATOMIC_RELAXED);
    out[kISCSIStatsAborted]       = __atomic_load_n(&ivars->cAborted, __ATOMIC_RELAXED);
    out[kISCSIStatsZombieLate]    = __atomic_load_n(&ivars->cZombieLate, __ATOMIC_RELAXED);
    out[kISCSIStatsZombieExpired] = __atomic_load_n(&ivars->cZombieExpired, __ATOMIC_RELAXED);
    out[kISCSIStatsInflight]      = live;
    out[kISCSIStatsZombies]       = zombies;
    out[kISCSIStatsWatchdogTick]  = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED);
    out[kISCSIStatsTruncated]     = __atomic_load_n(&ivars->cTruncated, __ATOMIC_RELAXED);
}

bool
iSCSIDext::FetchPendingTask(uint64_t * taskTag, uint32_t * slotIndex,
                            uint32_t * targetID, uint32_t * lun,
                            uint32_t * direction, uint32_t * transferLength,
                            uint64_t * cdbLow, uint64_t * cdbHigh,
                            uint32_t * cdbLength)
{
    if (ivars == nullptr || ivars->stateQueue == nullptr) return false;
    __block bool found = false;
    ivars->stateQueue->DispatchSync(^{
        uint32_t best = kISCSIRequestSlotCount;
        uint64_t bestTag = ~0ull;
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            if (SlotState(t) != kSlotParked) continue;
            if (t->taskTag < bestTag) { bestTag = t->taskTag; best = i; }
        }
        if (best >= kISCSIRequestSlotCount) return;

        ParkedTask * t = &ivars->tasks[best];
        SlotStore(t, kSlotFetched);
        CountUp(&ivars->cFetched);
        *taskTag        = t->taskTag;
        *slotIndex      = best;
        *targetID       = (uint32_t)t->targetID;
        *lun            = 0;
        *direction      = t->direction;
        *transferLength = t->transferLength;
        uint64_t lo = 0, hi = 0;
        for (int b = 0; b < 8; b++) {
            lo |= (uint64_t)t->cdb[b] << (8 * b);
            hi |= (uint64_t)t->cdb[b + 8] << (8 * b);
        }
        *cdbLow    = lo;
        *cdbHigh   = hi;
        *cdbLength = t->cdbLength;
        found = true;
    });
    return found;
}

bool
iSCSIDext::FailParkedSlot(uint32_t index)
{
    if (ivars == nullptr || ivars->stateQueue == nullptr || index >= kISCSIRequestSlotCount) return false;
    __block bool failed = false;
    __block OSAction * completion = nullptr;
    __block SCSIUserParallelResponse resp = {};

    ivars->stateQueue->DispatchSync(^{
        ParkedTask * t = &ivars->tasks[index];
        uint32_t s = SlotState(t);
        if (s != kSlotParked && s != kSlotFetched) return;
        bool wasFetched = (s == kSlotFetched);

        resp.version = kScsiUserParallelTaskResponseCurrentVersion1;
        resp.fTargetID = t->targetID;
        resp.fControllerTaskIdentifier = t->controllerTaskID;
        resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
        resp.fCompletionStatus = kSCSITaskStatus_DeliveryFailure;
        resp.fBytesTransferred = 0;

        completion = t->completion;
        OSSafeReleaseNULL(t->dataMD);
        t->completion = nullptr;
        t->dataPtr = nullptr;
        t->dataLen = 0;

        if (wasFetched) {
            t->zombieTick = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED);
            SlotStore(t, kSlotZombie);
        } else {
            if (ivars->arena != nullptr) {
                memset(ivars->arena + ((uint64_t)index * kISCSISlotPayloadBytes), 0, kISCSISlotPayloadBytes);
            }
            SlotStore(t, kSlotFree);
        }
        failed = true;
    });

    if (completion != nullptr) {
        ParallelTaskCompletion(completion, resp);
        completion->release();
    }
    return failed;
}

void
iSCSIDext::WatchdogLoop()
{
    Log("watchdog: running (interval %ums, timeout ~%us)",
        (unsigned)kWatchdogIntervalMs,
        (unsigned)(kWatchdogIntervalMs * kWatchdogTimeoutTicks / 1000));
    uint64_t lastStatsTick = 0;
    while (ivars != nullptr && __atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) != 0) {
        IOSleep(kWatchdogIntervalMs);
        if (ivars == nullptr || __atomic_load_n(&ivars->watchdogRun, __ATOMIC_ACQUIRE) == 0) break;
        uint64_t tick =
            __atomic_add_fetch(&ivars->watchdogTick, 1, __ATOMIC_RELAXED);

        uint32_t timedOutIndices[kISCSIRequestSlotCount];
        uint32_t * timedOutPtr = timedOutIndices;
        __block uint32_t timedOutCount = 0, live = 0, zombies = 0;
        ivars->stateQueue->DispatchSync(^{
            for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
                ParkedTask * t = &ivars->tasks[i];
                uint32_t s = SlotState(t);
                if (s == kSlotParked || s == kSlotFetched) {
                    live++;
                    if (tick - t->parkTick >= kWatchdogTimeoutTicks) {
                        timedOutPtr[timedOutCount++] = i;
                    }
                } else if (s == kSlotZombie) {
                    zombies++;
                    if (tick - t->zombieTick >= kWatchdogTimeoutTicks) {
                        if (ivars->arena != nullptr) {
                            memset(ivars->arena + ((uint64_t)i * kISCSISlotPayloadBytes), 0, kISCSISlotPayloadBytes);
                        }
                        SlotStore(t, kSlotFree);
                        CountUp(&ivars->cZombieExpired);
                    }
                }
            }
        });

        uint32_t failedNow = 0;
        for (uint32_t k = 0; k < timedOutCount; k++) {
            if (FailParkedSlot(timedOutIndices[k])) {
                CountUp(&ivars->cWatchdogFail);
                failedNow++;
            }
        }
        if (failedNow != 0) {
            Log("watchdog: failed %u task(s) the daemon never answered", failedNow);
        }
        bool due = (tick - lastStatsTick) >= 15;
        if (failedNow != 0 || due) {
            lastStatsTick = tick;
            Log("stats: parked=%llu full=%llu fetched=%llu completed=%llu "
                "wdFail=%llu aborted=%llu zLate=%llu zExpired=%llu "
                "inflight=%u zombies=%u",
                __atomic_load_n(&ivars->cParked, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cParkFull, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cFetched, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cCompleted, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cWatchdogFail, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cAborted, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cZombieLate, __ATOMIC_RELAXED),
                __atomic_load_n(&ivars->cZombieExpired, __ATOMIC_RELAXED),
                live, zombies);
        }
    }
    Log("watchdog: stopped");
}

void
iSCSIDext::AbortAllParkedTasks(const char * reason)
{
    if (ivars == nullptr || ivars->stateQueue == nullptr) return;
    uint32_t n = 0;
    for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
        if (FailParkedSlot(i)) {
            CountUp(&ivars->cAborted);
            n++;
        }
    }
    __block uint32_t reclaimed = 0;
    ivars->stateQueue->DispatchSync(^{
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            if (SlotState(t) == kSlotZombie) {
                if (ivars->arena != nullptr) {
                    memset(ivars->arena + ((uint64_t)i * kISCSISlotPayloadBytes), 0, kISCSISlotPayloadBytes);
                }
                SlotStore(t, kSlotFree);
                reclaimed++;
            }
        }
    });
    if (n != 0 || reclaimed != 0) {
        Log("aborted %u parked task(s), reclaimed %u zombie slot(s): %s",
            n, reclaimed, reason);
    }
}

uint32_t
iSCSIDext::AbortParkedTasksFor(uint64_t targetID, uint64_t lun)
{
    (void)lun; // single LUN (0) per target
    if (ivars == nullptr || ivars->stateQueue == nullptr) return 0;
    uint32_t candidates[kISCSIRequestSlotCount];
    uint32_t * candidatesPtr = candidates;
    __block uint32_t count = 0;
    ivars->stateQueue->DispatchSync(^{
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            uint32_t s = SlotState(t);
            if ((s == kSlotParked || s == kSlotFetched) && t->targetID == targetID) {
                candidatesPtr[count++] = i;
            }
        }
    });
    uint32_t n = 0;
    for (uint32_t k = 0; k < count; k++) {
        if (FailParkedSlot(candidates[k])) {
            CountUp(&ivars->cAborted);
            n++;
        }
    }
    return n;
}

uint32_t
iSCSIDext::AbortParkedTask(uint64_t targetID, uint64_t lun, uint64_t controllerTaskID)
{
    (void)lun;
    if (ivars == nullptr || ivars->stateQueue == nullptr) return 0;
    __block uint32_t matchIndex = kISCSIRequestSlotCount;
    ivars->stateQueue->DispatchSync(^{
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            uint32_t s = SlotState(t);
            if ((s == kSlotParked || s == kSlotFetched) &&
                t->targetID == targetID && t->controllerTaskID == controllerTaskID) {
                matchIndex = i;
                break;
            }
        }
    });
    if (matchIndex < kISCSIRequestSlotCount && FailParkedSlot(matchIndex)) {
        CountUp(&ivars->cAborted);
        return 1;
    }
    return 0;
}

void
iSCSIDext::CompleteTaskFromDaemonEx(uint64_t taskTag, uint32_t scsiStatus,
                                    uint32_t dataLength, uint32_t senseLength)
{
    if (ivars == nullptr || ivars->stateQueue == nullptr) return;
    __block bool found = false;
    __block OSAction * completion = nullptr;
    __block SCSIUserParallelResponse resp = {};

    ivars->stateQueue->DispatchSync(^{
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            uint32_t s = SlotState(t);
            if (s == kSlotFree || s == kSlotParking) continue;
            if (t->taskTag != taskTag) continue;

            found = true;
            if (s == kSlotZombie) {
                if (ivars->arena != nullptr) {
                    memset(ivars->arena + ((uint64_t)i * kISCSISlotPayloadBytes), 0, kISCSISlotPayloadBytes);
                }
                SlotStore(t, kSlotFree);
                CountUp(&ivars->cZombieLate);
                return;
            }
            if (s != kSlotFetched) return;

            resp.version = kScsiUserParallelTaskResponseCurrentVersion1;
            resp.fTargetID = t->targetID;
            resp.fControllerTaskIdentifier = t->controllerTaskID;
            resp.fServiceResponse  = kSCSIServiceResponse_TASK_COMPLETE;
            resp.fCompletionStatus = (scsiStatus == 0) ? kSCSITaskStatus_GOOD
                                                       : kSCSITaskStatus_CHECK_CONDITION;

            uint8_t * slot = ivars->arena
                ? ivars->arena + ((uint64_t)i * kISCSISlotPayloadBytes) : nullptr;

            if (scsiStatus != 0 && senseLength > 0 && slot != nullptr) {
                uint32_t n = senseLength > kMaxSenseBufferSize ? kMaxSenseBufferSize : senseLength;
                if (n > 255) n = 255;
                memcpy(resp.fSenseBuffer, slot, n);
                resp.fSenseLength = (uint8_t)n;
                resp.fBytesTransferred = 0;
            } else if (t->direction == kISCSIDirectionRead) {
                if (scsiStatus == 0 && dataLength > 0 && slot != nullptr && t->dataPtr != nullptr) {
                    uint64_t n = dataLength;
                    if (n > t->dataLen) n = t->dataLen;
                    if (n > t->transferLength) n = t->transferLength;
                    if (n > kISCSISlotPayloadBytes) n = kISCSISlotPayloadBytes;
                    memcpy(t->dataPtr, slot, (size_t)n);
                    resp.fBytesTransferred = n;
                } else {
                    resp.fBytesTransferred = 0;
                }
            } else if (t->direction == kISCSIDirectionWrite && scsiStatus == 0) {
                uint64_t n = dataLength;
                if (n > t->transferLength) n = t->transferLength;
                if (n > kISCSISlotPayloadBytes) n = kISCSISlotPayloadBytes;
                resp.fBytesTransferred = n;
            } else {
                resp.fBytesTransferred = 0;
            }

            if (slot != nullptr) {
                memset(slot, 0, kISCSISlotPayloadBytes);
            }
            completion = t->completion;
            OSSafeReleaseNULL(t->dataMD);
            t->completion = nullptr;
            t->dataPtr = nullptr;
            t->dataLen = 0;
            SlotStore(t, kSlotFree);
            CountUp(&ivars->cCompleted);
            return;
        }
    });

    if (completion != nullptr) {
        ParallelTaskCompletion(completion, resp);
        completion->release();
    } else if (!found) {
        Log("CompleteTaskFromDaemon: unknown tag %llu", taskTag);
    }
}

kern_return_t
IMPL(iSCSIDext, UserProcessParallelTask)
{
    SCSIUserParallelResponse resp = {};
    // MANDATORY: if this version does not match, the kernel returns WITHOUT
    // completing the I/O — the task just hangs, with no error reported.
    resp.version                = kScsiUserParallelTaskResponseCurrentVersion1;
    resp.fTargetID              = parallelRequest.fTargetID;
    resp.fControllerTaskIdentifier = parallelRequest.fControllerTaskIdentifier;
    resp.fServiceResponse       = kSCSIServiceResponse_TASK_COMPLETE;
    resp.fCompletionStatus      = kSCSITaskStatus_GOOD;
    resp.fBytesTransferred      = 0;
    resp.fSenseLength           = 0;

    const uint8_t * cdb = parallelRequest.fCommandDescriptorBlock;
    const uint8_t   op  = cdb[0];
    bool deferred = false; // true => daemon owns the completion now

    // fBufferIOVMAddr is a DMA/IOVM address — NOT dereferenceable from the
    // dext. Touching it faults instantly (EXC_BAD_ACCESS, byte write
    // Translation fault, and the dext dies mid-INQUIRY). UserGetDataBuffer is
    // the documented way to get a CPU-accessible mapping. It is only valid
    // inside UserProcessParallelTask, so fetch it here and release below.
    IOBufferMemoryDescriptor * dataMD = nullptr;
    uint8_t * buf   = nullptr;
    uint64_t  avail = parallelRequest.fRequestedTransferCount;
    if (avail > 0) {
        kern_return_t bret = UserGetDataBuffer(
            parallelRequest.fTargetID,
            parallelRequest.fControllerTaskIdentifier,
            &dataMD);
        if (bret == kIOReturnSuccess && dataMD != nullptr) {
            IOAddressSegment seg = {};
            if (dataMD->GetAddressRange(&seg) == kIOReturnSuccess && seg.address != 0) {
                buf = reinterpret_cast<uint8_t *>(seg.address);
                if (seg.length < avail) {
                    // We can only move ONE physical segment (FB23814092), so a
                    // request spanning more than one gets silently shortened
                    // and completed with fBytesTransferred < requested.
                    //
                    // This is the leading suspect for the wedge: we complete
                    // every task and stay responsive, yet the family stops
                    // dispatching. A short transfer it does not expect would do
                    // that, and it is state-dependent on buffer fragmentation —
                    // which fits a failure that survives ~1100 tasks and then
                    // never recovers. Logged and counted so a truncation can be
                    // correlated against the exact moment I/O stops.
                    CountUp(&ivars->cTruncated);
                    Log("TRUNCATED transfer: op=0x%02x requested=%llu segment=%llu "
                        "(short by %llu)",
                        op, avail, seg.length, avail - seg.length);
                    avail = seg.length;
                }
            }
        } else {
            Log("UserGetDataBuffer failed: 0x%x", bret);
        }
    }
    Log("task: target=%llu op=0x%02x len=%llu buf=%s",
        parallelRequest.fTargetID, op, avail, buf ? "ok" : "none");
    // Only LUN 0 exists on this target; check all 8 bytes of the SAM LUN field.
    bool lunZero = true;
    for (int i = 0; i < 8; i++) {
        if (parallelRequest.fLogicalUnitBytes[i] != 0) { lunZero = false; break; }
    }
    // Snapshot geometry atomically under stateQueue for this command.
    __block bool mediumPresent = false;
    __block uint32_t snapBlockSize = 0;
    __block uint64_t snapBlockCount = 0;
    __block bool hasArena = false;
    ivars->stateQueue->DispatchSync(^{
        mediumPresent = kMediumPresent;
        snapBlockSize = kLUNBlockSize;
        snapBlockCount = kLUNBlockCount;
        hasArena = (ivars->arena != nullptr);
    });

    if (parallelRequest.fTargetID != kVirtualTargetID) {
        // The family scans every ID up to UserReportHighestSupportedDeviceID;
        // everything except our one virtual target must report "not present"
        // or the scan stalls waiting on us.
        resp.fServiceResponse  = kSCSIServiceResponse_SERVICE_DELIVERY_OR_TARGET_FAILURE;
        resp.fCompletionStatus = kSCSITaskStatus_DeviceNotPresent;
    } else if (!lunZero) {
        resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
        resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x25, 0x00); // LUN not supported
    } else switch (op) {
    case 0x1B: // START STOP UNIT
        break;

    case 0x1E: // PREVENT ALLOW MEDIUM REMOVAL — sent to removable devices;
        break; // nothing to lock on a virtual drive, succeed as a no-op

    case 0xA0: { // REPORT LUNS — one LUN, number 0
        uint8_t rl[16] = {};
        rl[3] = 8; // LUN list length: one 8-byte entry
        uint64_t n = avail < sizeof(rl) ? avail : sizeof(rl);
        if (buf && n) memcpy(buf, rl, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x00: // TEST UNIT READY
#if !ISCSI_DEXT_SCRATCH_DISK
        // Until the daemon publishes LUN geometry there is no medium behind
        // us. Reporting "becoming ready" makes the SCSI stack keep polling
        // (it retries every ~3s) instead of giving up on the device.
        if (!kMediumPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
        }
#endif
        break;

    case 0x35: // SYNCHRONIZE CACHE (10)
    case 0x91: // SYNCHRONIZE CACHE (16)
#if ISCSI_DEXT_SCRATCH_DISK
        break; // RAM buffer is always coherent
#else
        if (!kMediumPresent) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
        deferred = ParkTaskForDaemon(parallelRequest, completion,
                                     kISCSIDirectionNone, 0, dataMD, buf, avail);
        if (!deferred) {
            resp.fCompletionStatus = kSCSITaskStatus_TASK_SET_FULL;
        }
        break;
#endif

    // NOTE: advertising UNMAP does NOT fix the post-mount wedge — tested.
    // Every configuration where APFS works reports unmap support (hdiutil RAM
    // disk 0x10, internal disk 0x12) while this device reported 0, an exact
    // correlation across every run. Implementing it properly — VPD pages 0xB0
    // and 0xB2, LBPME in READ CAPACITY(16), and UNMAP (0x42) — moved
    // DKIOCGETFEATURES to 0x10 [unmap], confirmed with tools/dkflush.c, and
    // APFS still wedged on the second access. Reverted: it was diagnostic, and
    // claiming a capability we only no-op is not worth carrying. If unmap is
    // wanted later, forward it to the target rather than discarding it.
    case 0x12: { // INQUIRY
        uint8_t inq[36] = {};
        if (cdb[1] & 0x01) { // EVPD
            // Only the mandatory page 0x00 (supported pages).
            if (cdb[2] == 0x00) {
                inq[0] = 0x00; inq[1] = 0x00; inq[3] = 0x01; inq[4] = 0x00;
                uint64_t n = avail < 5 ? avail : 5;
                if (buf && n) memcpy(buf, inq, (size_t)n);
                resp.fBytesTransferred = n;
            } else {
                resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
                resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x24, 0x00);
            }
            break;
        }
        inq[0] = 0x00;  // direct-access block device
        // REMOVABLE on purpose. A fixed disk that is NOT READY at probe gets
        // exactly 45s of ClearNotReadyStatus polling from
        // IOSCSIPeripheralDeviceType00::start, then InitializeDeviceSupport
        // fails PERMANENTLY — and the daemon usually attaches much later than
        // 45s after boot. Removable media is the model that fits an iSCSI LUN
        // anyway: the block driver attaches with "no medium" and polls
        // indefinitely; the disk appears when the daemon publishes geometry
        // and goes away when it drops. Pair with sense 02/3A/00 (MEDIUM NOT
        // PRESENT), never 02/04/01 (BECOMING READY, which implies a bounded
        // wait).
#if ISCSI_DEXT_FIXED_DISK_PROBE
        inq[1] = 0x00;  // fixed disk — diagnostic build, see the flag's comment
#else
        inq[1] = 0x80;  // RMB: removable medium
#endif
        inq[2] = 0x05;  // SPC-3
        inq[3] = 0x02;  // response data format
        inq[4] = 31;    // additional length
        memcpy(&inq[8],  "HERKO   ", 8);
        memcpy(&inq[16], "iSCSI Virtual   ", 16);
        memcpy(&inq[32], "0001", 4);
        uint64_t n = avail < sizeof(inq) ? avail : sizeof(inq);
        if (buf && n) memcpy(buf, inq, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x25: { // READ CAPACITY (10)
#if !ISCSI_DEXT_SCRATCH_DISK
        if (!mediumPresent || snapBlockCount == 0 || snapBlockSize == 0) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
#endif
        uint8_t cap[8] = {};
        uint64_t lastLBA = snapBlockCount - 1;
        PutBE32(&cap[0], lastLBA > 0xFFFFFFFFull ? 0xFFFFFFFFu : (uint32_t)lastLBA);
        PutBE32(&cap[4], snapBlockSize);
        uint64_t n = avail < sizeof(cap) ? avail : sizeof(cap);
        if (buf && n) memcpy(buf, cap, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x9E: { // SERVICE ACTION IN (16) — READ CAPACITY (16) is action 0x10
        if ((cdb[1] & 0x1F) != 0x10) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x20, 0x00);
            break;
        }
#if !ISCSI_DEXT_SCRATCH_DISK
        if (!mediumPresent || snapBlockCount == 0 || snapBlockSize == 0) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
#endif
        uint8_t cap[32] = {};
        PutBE64(&cap[0], snapBlockCount - 1);
        PutBE32(&cap[8], snapBlockSize);
        uint64_t n = avail < sizeof(cap) ? avail : sizeof(cap);
        if (buf && n) memcpy(buf, cap, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x28:   // READ (10)
    case 0x88:   // READ (16)
    case 0x2A:   // WRITE (10)
    case 0x8A: { // WRITE (16)
        const bool isWrite = (op == 0x2A || op == 0x8A);
        const bool is16    = (op == 0x88 || op == 0x8A);
        uint64_t lba    = is16 ? GetBE64(&cdb[2]) : (uint64_t)GetBE32(&cdb[2]);
        uint32_t blocks = is16 ? GetBE32(&cdb[10])
                               : (uint32_t)((cdb[7] << 8) | cdb[8]);
#if ISCSI_DEXT_SCRATCH_DISK
        uint64_t offset = lba * snapBlockSize;
        uint64_t length = (uint64_t)blocks * snapBlockSize;

        if (lba >= snapBlockCount || (uint64_t)blocks > snapBlockCount - lba || offset + length > kScratchBytes) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x21, 0x00); // LBA out of range
            break;
        }
        if (length > avail) length = avail; // honour the mapped segment
        if (buf && length && ivars->scratch) {
            if (isWrite) memcpy(ivars->scratch + offset, buf, (size_t)length);
            else         memcpy(buf, ivars->scratch + offset, (size_t)length);
        }
        resp.fBytesTransferred = length;
#else
        if (!mediumPresent || snapBlockCount == 0 || snapBlockSize == 0) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x02, 0x3A, 0x00);
            break;
        }
        if (lba >= snapBlockCount || (uint64_t)blocks > snapBlockCount - lba) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x21, 0x00);
            break;
        }
        if (!hasArena) {
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x04, 0x08, 0x00); // LU comm failure
            break;
        }
        uint64_t length = (uint64_t)blocks * (uint64_t)snapBlockSize;
        if (length > avail) length = avail;
        if (length > kISCSISlotPayloadBytes) length = kISCSISlotPayloadBytes;
        if (isWrite && buf == nullptr && length > 0) {
            // Never park an unmappable write: doing so would write stale/zero
            // arena bytes onto the LUN. Fail cleanly before parking.
            Log("WRITE with unmappable buffer: lba=%llu blocks=%u — failing task", lba, blocks);
            resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
            resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x04, 0x00, 0x00);
            break;
        }
        deferred = ParkTaskForDaemon(
            parallelRequest, completion,
            isWrite ? kISCSIDirectionWrite : kISCSIDirectionRead,
            (uint32_t)length, dataMD, buf, avail);
        if (!deferred) {
            Log("park refused: op=0x%02x lba=%llu blocks=%u (TASK_SET_FULL)",
                op, lba, blocks);
            resp.fCompletionStatus = kSCSITaskStatus_TASK_SET_FULL;
        }
#endif
        break;
    }

    case 0x1A:   // MODE SENSE (6)
    case 0x5A: { // MODE SENSE (10)
        // What the block driver actually does with this, measured on macOS 26:
        // on every media arrival it sends exactly ONE MODE SENSE(6), page 0x3F,
        // DBD=0, allocation length 4 — the mode parameter HEADER only — and
        // never asks again, whatever mode data length we report back. So the
        // header is the only thing it reads, and everything downstream (write
        // cache state, FUA, the Barrier storage feature, whether a flush ioctl
        // becomes a real SYNCHRONIZE CACHE) is decided from those 4 bytes. The
        // caching page below is still built correctly for anyone who asks for
        // it, but it is not what gates the flush path.
        const uint8_t page = cdb[2] & 0x3F;
        const bool six = (op == 0x1A);
        const bool dbd = (cdb[1] & 0x08) != 0;
        uint8_t mode[48] = {};
        uint64_t n = six ? 4 : 8;   // header

        // Device-specific parameter byte: DPOFUA (bit 4) says READ/WRITE may
        // carry DPO/FUA. Honest here — the daemon flushes the LUN when a task
        // arrives with FUA set. WP (bit 7) stays clear: the LUN is writable.
        mode[six ? 2 : 3] = 0x10;   // DPOFUA

        // Block descriptor (8 bytes) unless DBD asked it away. Real SCSI
        // disks ALWAYS return this, and the family's caching-page parser
        // expects the page at header+8 — a descriptor-free layout (legal per
        // SPC, but unusual) put the page 8 bytes early, so the WCE bit was
        // read from garbage and the flush machinery ran on an inconsistent
        // cache state (flush ioctl a no-op, post-flush write EIO'd in-kernel).
        if (!dbd) {
            uint8_t * bd = &mode[n];
            uint64_t blocks = snapBlockCount;
            uint32_t nb = blocks > 0xFFFFFF ? 0xFFFFFF : (uint32_t)blocks;
            bd[0] = 0x00;                       // density
            bd[1] = (uint8_t)(nb >> 16); bd[2] = (uint8_t)(nb >> 8); bd[3] = (uint8_t)nb;
            bd[5] = (uint8_t)(snapBlockSize >> 16);
            bd[6] = (uint8_t)(snapBlockSize >> 8);
            bd[7] = (uint8_t)snapBlockSize;
            mode[six ? 3 : 7] = 8;              // block descriptor length
            n += 8;
        }

        if (page == 0x08 || page == 0x3F) {
            uint8_t * pg = &mode[n];
            pg[0] = 0x08;  // caching page
            pg[1] = 0x12;  // page length (18 bytes follow)
            // WCE (bit 2). Under test — see docs/architecture.md → "OPEN: APFS
            // hangs". With WCE=0 the kernel elides flushes entirely: a raw
            // DKIOCSYNCHRONIZECACHE on /dev/rdiskN returns success in ~25µs and
            // no SYNCHRONIZE CACHE ever reaches the driver (tools/dkflush.c),
            // and DKIOCGETFEATURES reports 0 — no barrier support at all.
            pg[2] = kAdvertiseWriteCache ? 0x04 : 0x00;
            n += 20;
        }
        // Unknown pages: header-only response (benign), not CHECK CONDITION —
        // Type00 probes several optional pages and treats hard errors badly.

        if (six) mode[0] = (uint8_t)(n - 1);
        else { mode[0] = (uint8_t)((n - 2) >> 8); mode[1] = (uint8_t)(n - 2); }
        // The block driver asks for the caching page exactly once, on media
        // arrival, and whatever it concludes there is what "WriteCacheState"
        // and the whole barrier/flush path key off for the life of the medium.
        // Log the request and what we returned; a too-small allocation length
        // silently truncating the page away looks identical to WCE=0.
        Log("MODE SENSE(%d) page=0x%02x dbd=%d alloc=%llu built=%llu",
            six ? 6 : 10, page, dbd ? 1 : 0, avail, n);
        if (n > avail) n = avail;
        if (buf && n) memcpy(buf, mode, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    case 0x03: { // REQUEST SENSE — no deferred errors to report
        uint8_t sense[18];
        uint8_t len = MakeSense(sense, 0x00, 0x00, 0x00);
        uint64_t n = avail < len ? avail : len;
        if (buf && n) memcpy(buf, sense, (size_t)n);
        resp.fBytesTransferred = n;
        break;
    }

    default:
        Log("unsupported CDB op 0x%02x", op);
        resp.fCompletionStatus = kSCSITaskStatus_CHECK_CONDITION;
        resp.fSenseLength = MakeSense(resp.fSenseBuffer, 0x05, 0x20, 0x00); // invalid opcode
        break;
    }
    if (deferred) {
        // The daemon owns this task now: it holds the retained data buffer and
        // the completion, and will finish it via CompleteTaskFromDaemonEx().
        *response = kSCSIServiceResponse_Request_In_Process;
        return kIOReturnSuccess;
    }

    // Every inline non-GOOD answer is loggable evidence: when the storage
    // stack reports an I/O error with a healthy daemon underneath, this line
    // is what distinguishes "the dext failed it" from "the kernel never sent
    // it".
    if (resp.fCompletionStatus != kSCSITaskStatus_GOOD &&
        parallelRequest.fTargetID == kVirtualTargetID) {
        // Sense included: "which CHECK CONDITION" is the whole diagnosis.
        // 05/21/00 = LBA out of range, 02/3A/00 = no medium, 04/08/00 = no
        // daemon behind us. They look identical from the storage stack.
        Log("inline non-GOOD: op=0x%02x status=%u response=%u len=%llu sense=%02x/%02x/%02x",
            op, resp.fCompletionStatus, resp.fServiceResponse,
            parallelRequest.fRequestedTransferCount,
            resp.fSenseLength > 2 ? (resp.fSenseBuffer[2] & 0x0F) : 0xFF,
            resp.fSenseLength > 12 ? resp.fSenseBuffer[12] : 0xFF,
            resp.fSenseLength > 13 ? resp.fSenseBuffer[13] : 0xFF);
    }

    OSSafeReleaseNULL(dataMD);

    // Completion is delivered through the OSAction; tell the framework the
    // request itself was accepted.
    ParallelTaskCompletion(completion, resp);
    *response = kSCSIServiceResponse_Request_In_Process;
    return kIOReturnSuccess;
}

// Parks a task for the daemon. For a write the payload is copied into the
// shared arena now, while the task's data buffer is still obtainable; for a
// read the buffer descriptor is retained so the daemon's reply can be copied
// back later. Returns false if no slot is free.
bool
iSCSIDext::ParkTaskForDaemon(SCSIUserParallelTask parallelRequest,
                             OSAction * completion,
                             uint32_t direction,
                             uint32_t transferLength,
                             IOBufferMemoryDescriptor * dataMD,
                             uint8_t * dataPtr,
                             uint64_t dataLen)
{
    if (ivars == nullptr || ivars->stateQueue == nullptr) return false;
    __block bool parked = false;
    ivars->stateQueue->DispatchSync(^{
        if (ivars->arena == nullptr) {
            Log("ParkTaskForDaemon: no arena (daemon never connected)");
            return;
        }
        for (uint32_t i = 0; i < kISCSIRequestSlotCount; i++) {
            ParkedTask * t = &ivars->tasks[i];
            if (SlotState(t) != kSlotFree) continue;

            uint8_t * slot = ivars->arena + ((uint64_t)i * kISCSISlotPayloadBytes);
            if (direction == kISCSIDirectionWrite && dataPtr != nullptr && transferLength > 0) {
                uint64_t n = transferLength;
                if (n > dataLen) n = dataLen;
                if (n > kISCSISlotPayloadBytes) n = kISCSISlotPayloadBytes;
                memcpy(slot, dataPtr, (size_t)n);
            }

            t->parkTick         = __atomic_load_n(&ivars->watchdogTick, __ATOMIC_RELAXED);
            t->taskTag          = __atomic_add_fetch(&ivars->nextTaskTag, 1ull, __ATOMIC_RELAXED);
            t->completion       = completion;
            if (completion != nullptr) completion->retain();
            t->dataMD           = dataMD;   // ownership transfers to the slot
            t->dataPtr          = dataPtr;
            t->dataLen          = dataLen;
            t->direction        = direction;
            t->targetID         = parallelRequest.fTargetID;
            t->controllerTaskID = parallelRequest.fControllerTaskIdentifier;
            t->transferLength   = transferLength;
            t->cdbLength        = parallelRequest.fCommandSize;
            memcpy(t->cdb, parallelRequest.fCommandDescriptorBlock, 16);
            SlotStore(t, kSlotParked);
            CountUp(&ivars->cParked);
            parked = true;
            return;
        }
        CountUp(&ivars->cParkFull);
    });
    return parked;
}

kern_return_t
IMPL(iSCSIDext, UserAbortTaskRequest)
{
    // Abort only the requested task (`theQ`) rather than all tasks on the target.
    uint32_t n = AbortParkedTask(theT, theL, theQ);
    Log("UserAbortTaskRequest t=%llu l=%llu q=%llu -> aborted %u", theT, theL, theQ, n);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserAbortTaskSetRequest)
{
    { uint32_t n = AbortParkedTasksFor(theT, theL);
      Log("UserAbortTaskSetRequest t=%llu l=%llu -> aborted %u", theT, theL, n); }
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE; // TODO: forward ABORT TASK SET to daemon
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserClearACARequest)
{
    Log("UserClearACARequest t=%llu l=%llu", theT, theL);
    *response = 0; // TODO: forward CLEAR ACA to daemon
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserClearTaskSetRequest)
{
    { uint32_t n = AbortParkedTasksFor(theT, theL);
      Log("UserClearTaskSetRequest t=%llu l=%llu -> aborted %u", theT, theL, n); }
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE; // TODO: forward CLEAR TASK SET to daemon
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserLogicalUnitResetRequest)
{
    uint32_t n = AbortParkedTasksFor(theT, theL);
    Log("UserLogicalUnitResetRequest t=%llu l=%llu -> aborted %u", theT, theL, n);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

kern_return_t
IMPL(iSCSIDext, UserTargetResetRequest)
{
    uint32_t n = AbortParkedTasksFor(theT, ~0ull);
    Log("UserTargetResetRequest t=%llu -> aborted %u", theT, n);
    *response = kSCSIServiceResponse_FUNCTION_COMPLETE;
    return kIOReturnSuccess;
}

void
iSCSIDext::CompleteTaskFromDaemon(uint64_t taskTag, uint32_t scsiStatus, uint32_t dataLength)
{
    // TODO: look up the parked ParallelTaskCompletion OSAction by taskTag,
    // populate SCSIUserParallelResponse (version CurrentVersion1), and fire it.
    Log("CompleteTaskFromDaemon tag=%llu status=%u len=%u", taskTag, scsiStatus, dataLength);
}
