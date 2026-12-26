// FCHWatchdog: arms the hardware watchdog in the AMD chipset, so that a crashed or frozen macOS is reset
// by the chipset instead of staying stuck until someone holds the power button.
//
// The kernel resets the chipset's countdown every kPetEvery seconds. When the kernel stops (a freeze, or a
// crash whose own restart hangs), nothing resets it and the chipset restarts the machine after kTimeout.
// Registers and sequence follow Linux's drivers/watchdog/sp5100_tco.c, layout "efch_mmio" (SMBus revision >= 0x51).
//
// Test it:  sudo sysctl debug.fchwdt_stop=1   stops the resets; the machine must restart within kTimeout.
// State:    ioreg -c FCHWatchdog -r -w0       (ResetByWatchdog = the previous start was ended by the watchdog)
//
// It also records how far a shutdown got. The chipset keeps the countdown's start value across a reset, and a freeze
// while shutting down leaves no log anywhere else, so that value doubles as the record (CountAtStart at the next start):
//   120        the machine stopped (or was reset) while running, or in macOS's own part of the shutdown
//   121        the drivers' shutdown phase had begun (the kernel was telling drivers the machine restarts)
//   122        this driver's own turn in that phase had come
//   130 + n    the final "restart the machine" call was reached, n seconds after the drivers' phase began
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOMessage.h>
#include <IOKit/IOService.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <IOKit/pwr_mgt/RootDomain.h>
#include <sys/sysctl.h>

enum { kTimeout = 120, kPetEvery = 15 };   // seconds
enum { kMarkDrivers = 121, kMarkOwnTurn = 122, kMarkFinalCall = 130 };
enum {
  kAcpiMmio = 0xFED80000,                  // the chipset's own register block
  kPmDecodeEn = 0x300, kPmDecodeEn3 = 0x303, kWdtInAcpiBlock = 0xB00,
  kWdtMain = 0xFEB00000,                   // the watchdog's registers once kDecodeWdt is set
};
enum { kDecodeWdt = 1 << 7, kSecondResolution = 3, kWdtDisableBits = 3 << 2 };                      // PM registers
enum : UInt32 { kRun = 1 << 0, kFired = 1 << 1, kPowerOffNotReset = 1 << 2, kDisabled = 1 << 3, kTrigger = 1 << 7 };   // control

extern "C" { extern int (*PE_halt_restart)(unsigned int type); }   // the platform's last step of a restart or power-off
static int gStop;   // set through sysctl to prove the watchdog fires
SYSCTL_INT(_debug, OID_AUTO, fchwdt_stop, CTLFLAG_RW | CTLFLAG_LOCKED, &gStop, 0, "1 = stop resetting the hardware watchdog");
#ifdef FCHWDT_TEST   // test builds only (FCHWDT_FLAGS=-DFCHWDT_TEST ./build.sh dir): a kernel crash on demand, within kPetEvery
static int gPanic;
SYSCTL_INT(_debug, OID_AUTO, fchwdt_panic, CTLFLAG_RW | CTLFLAG_LOCKED, &gPanic, 0, "1 = crash the kernel (test build)");
#endif

class FCHWatchdog : public IOService {
  OSDeclareDefaultStructors(FCHWatchdog)
  IOMemoryMap *acpiMap, *mainMap;
  volatile UInt8 *pm;
  volatile UInt32 *wdt;   // [0] control, [1] count in seconds
  IOWorkLoop *loop;
  IOTimerEventSource *timer;
  bool restarting, sysctlOn;
  IONotifier *interest;
  uint64_t driversPhaseAt;

  void enable();
  void arm(UInt32 count = kTimeout);
  static IOReturn shutdownBegins(void *target, void *, UInt32 type, IOService *, void *, vm_size_t);
  static int finalCall(unsigned int type);
  void disarm() { wdt[0] = wdt[0] & ~kRun; }
  void tick(IOTimerEventSource *sender);

public:
  bool start(IOService *provider) override;
  void stop(IOService *provider) override;
  void free() override;
  IOReturn setPowerState(unsigned long state, IOService *whatDevice) override;
  void systemWillShutdown(IOOptionBits specifier) override;
};

OSDefineMetaClassAndStructors(FCHWatchdog, IOService)

static IOMemoryMap *mapPage(IOPhysicalAddress address) {
  IOMemoryDescriptor *d = IOMemoryDescriptor::withPhysicalAddress(address, 0x1000, kIODirectionInOut);
  IOMemoryMap *m = d ? d->map(kIOMapInhibitCache) : nullptr;
  OSSafeReleaseNULL(d);
  return m;
}

// Turns the chipset's watchdog block on and sets it to count in seconds. Also after a wake: sleep may clear these
// registers, and a timer counting in finer units would reset the machine within a moment of waking.
void FCHWatchdog::enable() {
  pm[kPmDecodeEn3] = (pm[kPmDecodeEn3] & ~kWdtDisableBits) | kSecondResolution;
  pm[kPmDecodeEn] = pm[kPmDecodeEn] | kDecodeWdt;
}

static FCHWatchdog *gSelf;
static int (*gNextFinalCall)(unsigned int);

// The kernel sends this first when a restart or power-off reaches the drivers, before it walks the power tree.
IOReturn FCHWatchdog::shutdownBegins(void *target, void *, UInt32 type, IOService *, void *, vm_size_t) {
  FCHWatchdog *s = (FCHWatchdog *)target;
  if (type == kIOMessageSystemWillRestart && s->timer) {
    s->timer->cancelTimeout(); s->restarting = true; s->driversPhaseAt = mach_absolute_time();
    s->arm(kMarkDrivers);
  }
  return kIOReturnSuccess;
}

// Wrapped around the platform's own final step (AppleACPIPlatform's), which resets the machine.
int FCHWatchdog::finalCall(unsigned int type) {
  FCHWatchdog *s = gSelf;
  if (s && s->restarting && s->wdt) {
    uint64_t ns = 0; absolutetime_to_nanoseconds(mach_absolute_time() - s->driversPhaseAt, &ns);
    UInt32 n = (UInt32)(ns / 1000000000ULL);
    s->arm(kMarkFinalCall + (n > 100 ? 100 : n));
  }
  return gNextFinalCall ? gNextFinalCall(type) : -1;
}

void FCHWatchdog::arm(UInt32 count) {
  UInt32 c = wdt[0] & ~(kRun | kPowerOffNotReset);   // on expiry: reset, not power off
  wdt[0] = c;
  wdt[1] = count;
  wdt[0] = c | kRun;
  wdt[0] = c | kRun | kTrigger;                      // loading the count is a separate write, as in sp5100_tco
}

void FCHWatchdog::tick(IOTimerEventSource *sender) {
#ifdef FCHWDT_TEST
  if (gPanic) panic("FCHWatchdog: crash requested through debug.fchwdt_panic");
#endif
  if (gStop) return;
  wdt[0] = wdt[0] | kTrigger;
  sender->setTimeoutMS(kPetEvery * 1000);
}

bool FCHWatchdog::start(IOService *provider) {
  if (!IOService::start(provider)) return false;
  // matched on the chipset's SMBus device (1022:790B); older revisions use another register layout
  OSData *rev = OSDynamicCast(OSData, provider->getProperty("revision-id"));
  if (!rev || rev->getLength() < 1 || *(const UInt8 *)rev->getBytesNoCopy() < 0x51) return false;

  acpiMap = mapPage(kAcpiMmio);
  if (!acpiMap) return false;
  pm = (volatile UInt8 *)acpiMap->getVirtualAddress();
  enable();

  if (pm[kPmDecodeEn] & kDecodeWdt) mainMap = mapPage(kWdtMain);
  if (mainMap) wdt = (volatile UInt32 *)mainMap->getVirtualAddress();
  if (!wdt || wdt[0] == 0xFFFFFFFF) wdt = (volatile UInt32 *)(pm + kWdtInAcpiBlock);

  UInt32 c = wdt[0];
  setProperty("ControlAtStart", c, 32);
  setProperty("CountAtStart", wdt[1], 32);
  setProperty("ResetByWatchdog", (c != 0xFFFFFFFF && (c & kFired)) ? kOSBooleanTrue : kOSBooleanFalse);
  setProperty("TimeoutSeconds", kTimeout, 32);
  if (c == 0xFFFFFFFF || (c & kDisabled)) {
    IOLog("FCHWatchdog: the chipset watchdog is absent or disabled by the firmware (control %08x)\n", c);
    return false;
  }

  loop = IOWorkLoop::workLoop();   // its own thread: a blocked shared work loop must not look like a dead kernel
  timer = IOTimerEventSource::timerEventSource(this, OSMemberFunctionCast(IOTimerEventSource::Action, this, &FCHWatchdog::tick));
  if (!loop || !timer || loop->addEventSource(timer) != kIOReturnSuccess) return false;

  static IOPMPowerState states[2] = {
    {kIOPMPowerStateVersion1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0},
    {kIOPMPowerStateVersion1, kIOPMPowerOn, kIOPMPowerOn, kIOPMPowerOn, 0, 0, 0, 0, 0, 0, 0, 0},
  };
  PMinit();
  provider->joinPMtree(this);
  registerPowerDriver(this, states, 2);

  sysctl_register_oid(&sysctl__debug_fchwdt_stop);
#ifdef FCHWDT_TEST
  sysctl_register_oid(&sysctl__debug_fchwdt_panic);
#endif
  sysctlOn = true;
  gSelf = this;
  interest = getPMRootDomain()->registerInterest(gIOPriorityPowerStateInterest, &FCHWatchdog::shutdownBegins, this, nullptr);
  gNextFinalCall = PE_halt_restart; PE_halt_restart = &FCHWatchdog::finalCall;
  arm();
  timer->setTimeoutMS(kPetEvery * 1000);
  IOLog("FCHWatchdog: armed, %d s (control at start %08x%s)\n", kTimeout, c, (c & kFired) ? ", the previous start was ended by the watchdog" : "");
  registerService();
  return true;
}

// asleep: nothing can reset the countdown, so it is stopped; awake: started again
IOReturn FCHWatchdog::setPowerState(unsigned long state, IOService *) {
  if (state) {
    setProperty("DecodeAtWake", ((UInt32)pm[kPmDecodeEn3] << 8) | pm[kPmDecodeEn], 32);   // what sleep left in the two registers
    enable();
    arm();
    timer->setTimeoutMS(kPetEvery * 1000);
  } else {
    timer->cancelTimeout();
    if (!restarting) disarm();
  }
  return kIOPMAckImplied;
}

// A restart keeps the countdown running, so a restart that freezes is reset too. Power-off stops it.
// (Other messages, such as paging going off, arrive here as well and change nothing.)
void FCHWatchdog::systemWillShutdown(IOOptionBits specifier) {
  if (timer && (specifier == kIOMessageSystemWillRestart || specifier == kIOMessageSystemWillPowerOff)) {
    timer->cancelTimeout();
    restarting = specifier == kIOMessageSystemWillRestart;
    if (restarting) arm(kMarkOwnTurn); else disarm();
  }
  IOService::systemWillShutdown(specifier);
}

void FCHWatchdog::stop(IOService *provider) {
#ifdef FCHWDT_TEST
  if (sysctlOn) sysctl_unregister_oid(&sysctl__debug_fchwdt_panic);
#endif
  if (sysctlOn) sysctl_unregister_oid(&sysctl__debug_fchwdt_stop);
  sysctlOn = false;
  if (PE_halt_restart == &FCHWatchdog::finalCall) PE_halt_restart = gNextFinalCall;
  if (interest) { interest->remove(); interest = nullptr; }
  gSelf = nullptr;
  if (timer) {
    timer->cancelTimeout();
    if (loop) loop->removeEventSource(timer);
    disarm();
    PMstop();
  }
  IOService::stop(provider);
}

void FCHWatchdog::free() {
  OSSafeReleaseNULL(timer);
  OSSafeReleaseNULL(loop);
  OSSafeReleaseNULL(mainMap);
  OSSafeReleaseNULL(acpiMap);
  IOService::free();
}
