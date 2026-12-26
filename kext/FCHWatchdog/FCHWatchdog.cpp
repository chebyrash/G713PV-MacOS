// FCHWatchdog: arms the hardware watchdog in the AMD chipset, so that a crashed or frozen macOS is reset
// by the chipset instead of staying stuck until someone holds the power button.
//
// The kernel resets the chipset's countdown every kPetEvery seconds. When the kernel stops (a freeze, or a
// crash whose own restart hangs), nothing resets it and the chipset restarts the machine after kTimeout.
// Registers and sequence follow Linux's drivers/watchdog/sp5100_tco.c, layout "efch_mmio" (SMBus revision >= 0x51).
//
// Test it:  sudo sysctl debug.fchwdt_stop=1   stops the resets; the machine must restart within kTimeout.
// State:    ioreg -c FCHWatchdog -r -w0       (ResetByWatchdog = the previous start was ended by the watchdog)
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOMessage.h>
#include <IOKit/IOService.h>
#include <IOKit/IOTimerEventSource.h>
#include <IOKit/IOWorkLoop.h>
#include <sys/sysctl.h>

enum { kTimeout = 120, kPetEvery = 15 };   // seconds
enum {
  kAcpiMmio = 0xFED80000,                  // the chipset's own register block
  kPmDecodeEn = 0x300, kPmDecodeEn3 = 0x303, kWdtInAcpiBlock = 0xB00,
  kWdtMain = 0xFEB00000,                   // the watchdog's registers once kDecodeWdt is set
};
enum { kDecodeWdt = 1 << 7, kSecondResolution = 3, kWdtDisableBits = 3 << 2 };                      // PM registers
enum : UInt32 { kRun = 1 << 0, kFired = 1 << 1, kPowerOffNotReset = 1 << 2, kDisabled = 1 << 3, kTrigger = 1 << 7 };   // control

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

  void enable();
  void arm();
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

void FCHWatchdog::arm() {
  UInt32 c = wdt[0] & ~(kRun | kPowerOffNotReset);   // on expiry: reset, not power off
  wdt[0] = c;
  wdt[1] = kTimeout;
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
    if (restarting) arm(); else disarm();
  }
  IOService::systemWillShutdown(specifier);
}

void FCHWatchdog::stop(IOService *provider) {
#ifdef FCHWDT_TEST
  if (sysctlOn) sysctl_unregister_oid(&sysctl__debug_fchwdt_panic);
#endif
  if (sysctlOn) sysctl_unregister_oid(&sysctl__debug_fchwdt_stop);
  sysctlOn = false;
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
