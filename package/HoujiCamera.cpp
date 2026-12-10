// SPDX-License-Identifier: BSD-2-Clause-Patent
// Camera bring-up on houji (Xiaomi 14), stage 1: power each camera in turn and find what answers on its bus, then power it down again.
// iOS 27: ported unchanged in function from the iOS 16/18 port (fork kernel/overlay/iokit/Kernel/houji-camera/HoujiCamera.cpp, verified
// there: all four sensors answered with their chip IDs). Runs only on request, from the USB console: "camera probe" (all cells),
// "camera probe N" (cell N only); "camera stream": stage 2a, the tele sensor streaming its test pattern (frame counter read back);
// "camera capture": stage 3, those frames received into memory; "camera state" prints the last result.
// Facts from the handset's stock dtbo (fragments 67-70, qcom,cam-sensorN): the front sensor (cell 1) and its EEPROM sit on QUP2 SE1's
// I2C (SDA GPIO 4, SCL GPIO 5); the rear ones on CCI: CCI0 master 0 (GPIO 113/114) tele, CCI0 master 1 (115/116) wide, CCI1 master 0
// (117/118, fragment@69's cci_i2c_*2 pins) ultra-wide. Each
// has an MCLK pin (function 1) fed by a camcc MCLK RCG/branch pair (camcc-sm8650.c), an active-low reset GPIO, and supplies (vio, vana,
// vdig); the rear vana supplies are fixed regulators switched by a GPIO. camcc needs the MMCX rail (on for the display), GCC's camera
// AHB (0x26004) and XO (0x26028) branches and, for the MCLKs, the Titan top GDSC. I2C is driven by toggling the two pins (open drain:
// low = output 0, high = input), so no QUP or CCI programming is involved; the probe only reads.
#include <IOKit/IOLib.h>
#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOBufferMemoryDescriptor.h>
#include <kern/thread.h>
#include <pexpert/pexpert.h>
#include <string.h>
#include "QcomRpmh.h"
#include "S5kjn1Tables.h"   // GPL-2.0 register data from the Linux S5KJN1 driver

// [0] stage (negative: the step that failed), [1] rails found (bit 0 BOB2, then 3 bits per cell), [2] last mclk branch after enable,
// [3] devices answering, [4..7] the first addresses (cell << 8 | address), [8] Titan top GDSC (high bits of GDSCR; bit 0: power-up
// complete), [9] cells with a device
extern "C" {volatile int32_t native_camera_stats[10];}
extern "C" const char *houji_smmu_route_stream(uint16_t stream, uint64_t dma, uint64_t bytes, uint32_t report[3]);
extern "C" bool houji_smmu_global_fault(uint32_t out[4], bool clear);

namespace {
volatile int32_t *const cs = native_camera_stats;
struct Window {IOMemoryMap *map; volatile uint32_t *va;};
bool mapWindow(Window &w, uint64_t base, uint64_t size) {
    IODeviceMemory *m = IODeviceMemory::withRange(base, size);
    w.map = m ? m->map(kIOMapAnywhere | kIOMapInhibitCache) : nullptr;
    if (m) m->release();
    w.va = w.map ? reinterpret_cast<volatile uint32_t *>(w.map->getVirtualAddress()) : nullptr;
    return w.va != nullptr;
}
void release(Window &w) {if (w.map) w.map->release(); w = {};}
void dsb() {__asm__ volatile("dsb sy" ::: "memory");}

constexpr uint64_t kTlmm = 0xf100000, kGcc = 0x100000, kCamcc = 0x0ade0000;
unsigned kSda = 4, kScl = 5;   // the bus being probed
constexpr uint64_t kRscDrv = 0x17a20000, kRscTcs = 0xd00, kCmdDb = 0x81c60000, kCmdDbSize = 0x20000;
Window gTlmm, gGcc, gCamcc;

// ---- TLMM: config at pin * 0x1000 (pull 1:0, function 5:2, drive 8:6, output enable 9), io at +4 (bit 0 in, bit 1 out) ----
volatile uint32_t &pinCfg(unsigned pin) {return gTlmm.va[pin * 0x1000 / 4];}
volatile uint32_t &pinIo(unsigned pin) {return gTlmm.va[(pin * 0x1000 + 4) / 4];}
// Pins with an island (egpio) function belong to the application processor only while EGPIO_ENABLE (bit 12) is set; EGPIO_PRESENT is
// bit 11 (pinctrl-sm8650.c, msm_pinmux_set_mux). Without it writes here do not reach the pin.
void setCfg(unsigned pin, uint32_t v) {pinCfg(pin) = v | ((pinCfg(pin) & (1u << 11)) ? 1u << 12 : 0u);}
void pinGpio(unsigned pin, bool output, int level) {
    if (level >= 0) pinIo(pin) = level ? 2u : 0u;
    setCfg(pin, (output ? 1u << 9 : 0u) | (1u << 6));   // function 0 (GPIO), 4 mA, no pull
    dsb();
}

// ---- I2C by hand, Fast-Mode (~400-500 kHz; sclRelease honors slave clock stretching) ----
void half() {IODelay(1);}
void sdaLow() {pinIo(kSda) = 0; setCfg(kSda, (1u << 9) | (1u << 6)); dsb();}
void sdaRelease() {setCfg(kSda, 1u << 6); dsb();}
void sclLow() {pinIo(kScl) = 0; setCfg(kScl, (1u << 9) | (1u << 6)); dsb();}
bool sclRelease() {setCfg(kScl, 1u << 6); dsb(); for (unsigned i = 0; i < 1000; ++i) {if (pinIo(kScl) & 1) return true; IODelay(1);} return false;}
bool sdaRead() {return pinIo(kSda) & 1;}
void start() {sdaRelease(); sclRelease(); half(); sdaLow(); half(); sclLow(); half();}
void stop() {sdaLow(); half(); sclRelease(); half(); sdaRelease(); half();}
bool writeByte(uint8_t b) {   // true: acknowledged
    for (int i = 7; i >= 0; --i) {if ((b >> i) & 1) sdaRelease(); else sdaLow(); half(); sclRelease(); half(); sclLow();}
    sdaRelease(); half(); sclRelease(); half();
    const bool ack = !sdaRead();
    sclLow(); half();
    return ack;
}
uint8_t readByte(bool ack) {
    uint8_t b = 0;
    sdaRelease();
    for (int i = 7; i >= 0; --i) {half(); sclRelease(); half(); b = (uint8_t)(b << 1 | (sdaRead() ? 1 : 0)); sclLow();}
    if (ack) sdaLow(); else sdaRelease();
    half(); sclRelease(); half(); sclLow(); sdaRelease();
    return b;
}
bool probe(uint8_t addr) {start(); const bool a = writeByte((uint8_t)(addr << 1)); stop(); return a;}
// a 16-bit register address, one byte back (the sensors' convention); -1 when not acknowledged
int read16(uint8_t addr, uint16_t reg) {
    start();
    if (!writeByte((uint8_t)(addr << 1)) || !writeByte((uint8_t)(reg >> 8)) || !writeByte((uint8_t)reg)) {stop(); return -1;}
    start();
    if (!writeByte((uint8_t)(addr << 1 | 1))) {stop(); return -1;}
    const uint8_t v = readByte(false);
    stop();
    return v;
}
// a 16-bit register address and a 16-bit value (the S5KJN1 tables' CCI_REG16 writes, high byte first); an 8-bit value with bytes == 1
bool write16(uint8_t addr, uint16_t reg, uint16_t value, unsigned bytes = 2) {
    start();
    bool ok = writeByte((uint8_t)(addr << 1)) && writeByte((uint8_t)(reg >> 8)) && writeByte((uint8_t)reg);
    if (ok && bytes == 2) ok = writeByte((uint8_t)(value >> 8));
    if (ok) ok = writeByte((uint8_t)value);
    stop();
    return ok;
}

// ---- RPMh: the camera rails through active TCS 2 (the ADSP uses 1, Wi-Fi 0) ----
struct Rpmh {
    uint8_t *db; Window rsc; QcomRscLayout layout;
    bool open() {
        db = static_cast<uint8_t *>(IOMallocData(kCmdDbSize));
        Window dbw = {};
        if (!db || !mapWindow(dbw, kCmdDb, kCmdDbSize)) return false;
        for (uint64_t i = 0; i < kCmdDbSize; i += 4) {const uint32_t w = dbw.va[i / 4]; memcpy(db + i, &w, 4);}
        release(dbw);
        if (!mapWindow(rsc, kRscDrv, 0x10000)) return false;
        layout = qcom_rsc_layout(rsc.va[0]);
        return true;
    }
    void close() {if (db) IOFreeData(db, kCmdDbSize); db = nullptr; release(rsc);}
    void send(uint32_t address, uint32_t value) {
        QcomRpmhWrite writes[16];
        const unsigned n = qcom_rpmh_active_request(&layout, 2, &address, &value, 1, writes, 16);
        for (unsigned i = 0; i < n; ++i) rsc.va[(kRscTcs + writes[i].offset) / 4] = writes[i].value;
        dsb(); IOSleep(2);
        const unsigned m = qcom_rpmh_finish(&layout, 2, writes, 16);
        for (unsigned i = 0; i < m; ++i) rsc.va[(kRscTcs + writes[i].offset) / 4] = writes[i].value;
    }
    // A BCM vote (Linux bcm-voter BCM_TCS_CMD: commit bit 30, valid bit 29, x << 14, y); returns false if cmd-db has no such BCM.
    bool bcm(const char *name, uint32_t x, uint32_t y) {
        QcomRpmhResource r;
        if (qcom_cmd_db_find(db, kCmdDbSize, name, &r)) return false;
        send(r.address, (1u << 30) | (1u << 29) | ((x & 0x3fffu) << 14) | (y & 0x3fffu));
        return true;
    }
    bool ldo(const char *name, uint32_t mv, bool on, uint32_t mode = 7) {   // mode 7: LDO HPM; 6: BOB auto
        QcomRpmhResource r;
        if (qcom_cmd_db_find(db, kCmdDbSize, name, &r)) return false;
        if (on) {send(r.address + 8, mode); send(r.address, mv); send(r.address + 4, 1);}
        else send(r.address + 4, 0);
        IOSleep(3);
        return true;
    }
};

bool waitBits(volatile uint32_t *reg, uint32_t mask, bool set, unsigned us) {
    for (unsigned i = 0; i < us; i += 10) {if (((*reg & mask) != 0) == set) return true; IODelay(10);}
    return ((*reg & mask) != 0) == set;
}

struct Rail {const char *name; uint32_t mv; bool keep;};   // keep: shared, left on afterwards
struct Camera {
    const char *name; unsigned sda, scl, mclkPin, reset; int vanaGpio; uint32_t rcg, cbcr; Rail vio, vana, vdig;
    unsigned phy; uint8_t i2cAddr; bool defaultCphy;
};
// cell index = position; vana with a GPIO has no rail
// Explicit __DATA,__data: clang promotes an unwritten internal table with pointers to __DATA_CONST,__const, which the
// prelinked collection holds to 0x120000 bytes (with HOUJI_WIFI_LINK=1 it went 184 bytes over); __DATA has room.
__attribute__((section("__DATA,__data"))) Camera kCameras[4] = {
    {"wide", 115, 116, 100, 108, 127, 0x15000, 0x15018, {"ldob10", 1800, true}, {nullptr, 0, false}, {"ldom2", 1250, false}, 5, 0x10, true},
    {"front", 4, 5, 104, 7, -1, 0x15070, 0x15088, {"ldom5", 1800, false}, {"ldom3", 2800, false}, {"ldom1", 1100, false}, 4, 0x10, false},
    {"ultra-wide", 117, 118, 101, 109, 126, 0x1501c, 0x15034, {"ldob10", 1800, true}, {nullptr, 0, false}, {"ldoc2", 1104, false}, 2, 0x3d, false},
    {"tele", 113, 114, 103, 110, 125, 0x15054, 0x1506c, {"ldob10", 1800, true}, {nullptr, 0, false}, {"ldoe1", 1104, false}, 1, 0x2d, false},
};
volatile int32_t gOnly = -1;   // a console request for one cell
volatile unsigned gStreamVariant, gCaptureSettle, gCaptureRxCfg1;   // "camera stream N"; optional settle/rx_cfg1 for "camera capture CELL SETTLE RXCFG1"

// camcc PLL2 (Rivian EVO at camcc + 0x2000; camcc-sm8650.c cam_cc_pll2_config, clk-alpha-pll.c clk_rivian_evo_pll_configure and
// alpha_pll_lucid_5lpe_enable): L 50 from the 19.2 MHz crystal, 960 MHz. The MCLK RCGs take its even output as source 3; 24 MHz is
// that divided by 10 (CFG SRC_DIV 19) and by M/N 1/4 (camcc-sm8650.c ftbl_cam_cc_mclk0_clk_src). Returns whether it locked.
bool pll2On() {
    volatile uint32_t *pll = gCamcc.va + 0x2000 / 4;
    if (pll[0] & (1u << 31)) return true;   // already locked
    pll[0x1c / 4] = 0x10000030u; pll[0x20 / 4] = 0x80890263u; pll[0x24 / 4] = 0x00000217u;   // CONFIG_CTL, _U, _U1
    pll[0x10 / 4] = 0x32u;                                                                // L
    pll[0x14 / 4] = 0x1u; pll[0x18 / 4] = 0x0u;                                           // USER_CTL, _U
    pll[0x04 / 4] = 0x0u;                                                                 // OPMODE standby
    pll[0] = (pll[0] & ~1u) | (1u << 2) | (1u << 1); dsb();                               // RESET_N, BYPASSNL, outputs off
    pll[0] |= 1u << 2; pll[0x04 / 4] = 0x1u; dsb();                                       // run
    const bool locked = waitBits(&pll[0], 1u << 31, true, 2000);
    if (locked) {pll[0x14 / 4] |= 0x7u; pll[0] |= 1u; dsb();}                            // PLL outputs, then the global output
    IOLog("HOUJI CAMERA: PLL2 %s (mode %08x opmode %x l %x user %x)\n", locked ? "locked" : "NOT locked", (unsigned)pll[0],
          (unsigned)pll[1], (unsigned)pll[0x10 / 4], (unsigned)pll[0x14 / 4]);
    return locked;
}
volatile bool gStreamRequest;   // "camera stream": stage 2a on the tele camera

struct Powered {unsigned pins[5]; uint32_t saved[5]; uint32_t found; bool running;};
// supplies, MCLK and reset for one camera, its bus released (the stage-1 sequence)
Powered powerUp(Rpmh &rpmh, unsigned cell) {
    const Camera &c = kCameras[cell];
    kSda = c.sda; kScl = c.scl;
    Powered pw = {{c.sda, c.scl, c.reset, c.mclkPin, c.vanaGpio >= 0 ? (unsigned)c.vanaGpio : c.reset}, {}, 0, false};
    unsigned *pins = pw.pins; uint32_t *saved = pw.saved;
    for (unsigned i = 0; i < 5; ++i) saved[i] = pinCfg(pins[i]);
    IOLog("HOUJI CAMERA: cell %u %s, pins before: sda %08x scl %08x reset %08x mclk %08x vana %08x\n", cell, c.name, saved[0], saved[1],
          saved[2], saved[3], saved[4]);
    // supplies in the sensor's order: vio, vana, vdig
    uint32_t found = 0;
    if (rpmh.ldo(c.vio.name, c.vio.mv, true)) found |= 1;
    if (c.vanaGpio >= 0) {pinGpio((unsigned)c.vanaGpio, true, 1); found |= 2;}
    else if (rpmh.ldo(c.vana.name, c.vana.mv, true)) found |= 2;
    if (rpmh.ldo(c.vdig.name, c.vdig.mv, true)) found |= 4;
    cs[1] = cs[1] | (int32_t)(found << (1 + 3 * cell));
    IOSleep(5);
    // MCLK: RCG from the crystal, divider 1 (CFG source 0, SRC_DIV 2 * 1 - 1), update, then the branch; then the pin to the clock
    volatile uint32_t *rcg = gCamcc.va + c.rcg / 4, *cbcr = gCamcc.va + c.cbcr / 4;
    if (gStreamVariant == 2 && pll2On()) {
        rcg[2] = 1u; rcg[3] = 0xfcu; rcg[4] = 0xfbu;            // M 1, N ~(4 - 1), D ~4 (8-bit fields)
        rcg[1] = (3u << 8) | 19u | (2u << 12); dsb();          // PLL2 even, divide by 10, dual edge (M/N)
    } else {
        rcg[1] = 1u; dsb();
    }
    rcg[0] |= 1u; dsb();
    waitBits(&rcg[0], 1u, false, 2000);
    *cbcr |= 1u; dsb();
    const bool running = waitBits(cbcr, 1u << 31, false, 2000);
    cs[2] = (int32_t)*cbcr;
    setCfg(c.mclkPin, (1u << 2) | (1u << 6)); dsb();   // function 1, 4 mA
    // reset: low, then released after the clock runs
    pinGpio(c.reset, true, 0); IOSleep(2);
    pinGpio(c.reset, true, 1); IOSleep(8);
    // the bus: both lines released, a scan, then the ID registers of whatever answered
    pinGpio(kSda, false, -1); pinGpio(kScl, false, -1);
    IOSleep(1);
    IOLog("HOUJI CAMERA: cell %u rails %x, mclk %s (rcg cmd %08x cbcr %08x), bus idle sda %u scl %u\n", cell, found,
          running ? "running" : "NOT running", (unsigned)rcg[0], (unsigned)*cbcr, (unsigned)(pinIo(kSda) & 1), (unsigned)(pinIo(kScl) & 1));
    pw.found = found; pw.running = running;
    return pw;
}
// reset, pins back, clock, supplies in reverse (shared ones stay)
void powerDown(Rpmh &rpmh, unsigned cell, const Powered &pw) {
    const Camera &c = kCameras[cell];
    pinGpio(c.reset, true, 0);
    if (c.vanaGpio >= 0) pinGpio((unsigned)c.vanaGpio, true, 0);
    IOSleep(1);
    for (unsigned i = 0; i < 5; ++i) pinCfg(pw.pins[i]) = pw.saved[i];
    dsb();
    volatile uint32_t *cbcr = gCamcc.va + c.cbcr / 4;
    *cbcr &= ~1u; dsb();
    if (!c.vdig.keep) rpmh.ldo(c.vdig.name, 0, false);
    if (c.vana.name && !c.vana.keep) rpmh.ldo(c.vana.name, 0, false);
    if (!c.vio.keep) rpmh.ldo(c.vio.name, 0, false);
}
unsigned runCamera(Rpmh &rpmh, unsigned cell, unsigned &total) {
    const Camera &c = kCameras[cell];
    const Powered pw = powerUp(rpmh, cell);
    unsigned count = 0;
    if ((pinIo(kSda) & 1) && (pinIo(kScl) & 1)) for (uint8_t a = 0x08; a < 0x78; ++a) {
        if (!probe(a)) continue;
        if (total < 4) cs[4 + total] = (int32_t)(cell << 8 | a);
        ++count; ++total;
        const int o0 = read16(a, 0x300a), o1 = read16(a, 0x300b), o2 = read16(a, 0x300c), s0 = read16(a, 0x0016), s1 = read16(a, 0x0017),
                  m0 = read16(a, 0x0000), m1 = read16(a, 0x0001);
        IOLog("HOUJI CAMERA: cell %u device 0x%02x answers: 300a-300c %02x %02x %02x, 0016-0017 %02x %02x, 0000-0001 %02x %02x\n", cell, a,
              o0 & 0xff, o1 & 0xff, o2 & 0xff, s0 & 0xff, s1 & 0xff, m0 & 0xff, m1 & 0xff);
    }
    IOLog("HOUJI CAMERA: cell %u %s: %u devices\n", cell, c.name, count);
    powerDown(rpmh, cell, pw);
    return count;
}

// Stage 2a, the tele S5KJN1 (cell 3, address 0x2d) alone: the Linux driver's stream start (s5kjn1_enable_streams: version and page
// writes, init_array_setting, the 4080x3072 mode), with EXTCLK (0x0136) set to the 19.2 MHz this MCLK runs at instead of the table's
// 24 MHz (the PLLs then run 20 % slower), the colour-bar test pattern (0x0600 = 2), streaming on (0x0100 = 1), then the frame counter
// (0x0005) sampled for about 1.5 s: it counts only while frames go out on the MIPI lanes. Streaming off and the camera powered down
// afterwards. Nothing receives the lanes yet (no CSIPHY), so no memory is written.
constexpr unsigned kTeleCell = 3; constexpr uint8_t kTeleAddr = 0x2d;
volatile int32_t gStreamResult[6];   // [0] stage, [1] failed writes, [2..5] frame counter samples
struct CamRegEntry { uint16_t reg, val; uint8_t bytes, delayMs; uint16_t pad; };
struct CellTable { CamRegEntry *entries; unsigned count, cap; };
CellTable gCellTables[4];
struct CamStreamCfg {
    unsigned cell, width, height;
    uint64_t stride;
    uint8_t i2cAddr, dt;
    bool cphy, mclk24;
    unsigned settle;
};
CamStreamCfg gActiveCfg = {kTeleCell, 4080, 3072, 5104, kTeleAddr, 0x2b, false, true, 29};

// Program either a userspace-loaded register table (for OV32B40 front / OVX9000 wide) or the built-in GPL S5KJN1 tables (tele / ultra-wide).
void sensorProgramCell(unsigned cell, uint8_t addr, unsigned &failed, bool testPattern) {
    if (cell < 4 && gCellTables[cell].entries && gCellTables[cell].count > 0) {
        const CellTable &t = gCellTables[cell];
        for (unsigned i = 0; i < t.count; ++i) {
            const CamRegEntry &e = t.entries[i];
            if (!write16(addr, e.reg, e.val, e.bytes ? e.bytes : 1)) ++failed;
            if (e.delayMs) IOSleep(e.delayMs);
        }
        return;
    }
    auto w = [&](uint16_t reg, uint16_t value) {if (!write16(addr, reg, value)) ++failed;};
    w(0x6028, 0x4000); w(0x0000, 0x0003); w(0x0000, 0x38e1); w(0x001e, 0x0007); w(0x6028, 0x4000); w(0x6010, 0x0001);
    IOSleep(6);
    w(0x6226, 0x0001);
    IOSleep(11);
    for (const S5kjn1Reg &x : kS5kjn1Init) w(x.reg, x.value);
    for (const S5kjn1Reg &x : kS5kjn1Mode4080x3072) w(x.reg, x.value);
    const unsigned variant = gStreamVariant;
    if (variant != 2) w(0x0136, 0x1333);   // EXTCLK 19.2 MHz (8.8 fixed point); variant 2 keeps the table's 24 MHz
    if (variant == 1) {w(0x0306, 0x00af); w(0x0310, 0x00b6);}   // VT 140 -> 175, OP 146 -> 182: 840 and 873.6 MHz as with 24 MHz
    if (testPattern) {
        w(0x0600, 0x0002);   // colour bars
    } else {
        w(0x0600, 0x0000);   // live sensor image
        w(0x0202, 0x0f00);   // coarse integration time: 3840 / 4288 lines (~30 ms)
        w(0x0204, 0x0100);   // analog gain: 8x (0x0020 = 1x; max 16x = 0x0200)
    }
}
void sensorProgram(unsigned &failed, bool testPattern) { sensorProgramCell(kTeleCell, kTeleAddr, failed, testPattern); }
void streamTele(Rpmh &rpmh) {
    volatile int32_t *r = gStreamResult;
    for (unsigned i = 0; i < 6; ++i) r[i] = 0;
    const Powered pw = powerUp(rpmh, kTeleCell);
    r[0] = 1;
    unsigned failed = 0;
    auto w = [&](uint16_t reg, uint16_t value, unsigned bytes = 2) {if (!write16(kTeleAddr, reg, value, bytes)) ++failed;};
    const int id0 = read16(kTeleAddr, 0x0000), id1 = read16(kTeleAddr, 0x0001);
    const int before = read16(kTeleAddr, 0x0005);
    sensorProgram(failed, true);
    const unsigned variant = gStreamVariant;
    r[0] = 2; r[1] = (int32_t)failed;
    w(0x0100, 0x01, 1);
    r[0] = 3;
    static const unsigned waits[4] = {50, 200, 500, 700};
    for (unsigned i = 0; i < 4; ++i) {IOSleep(waits[i]); r[2 + i] = read16(kTeleAddr, 0x0005);}
    const int mode = read16(kTeleAddr, 0x0100), clk0 = read16(kTeleAddr, 0x0136), clk1 = read16(kTeleAddr, 0x0137);
    IOLog("HOUJI CAMERA STREAM: variant %u, tele id %02x%02x, %u of %u writes not acknowledged, mode reg %02x, extclk %02x%02x, frame counter before %d, after %d %d %d %d\n",
          variant, id0 & 0xff, id1 & 0xff, failed, (unsigned)(sizeof kS5kjn1Init / sizeof *kS5kjn1Init + sizeof kS5kjn1Mode4080x3072 / sizeof *kS5kjn1Mode4080x3072 + 10),
          mode & 0xff, clk0 & 0xff, clk1 & 0xff, before, (int)r[2], (int)r[3], (int)r[4], (int)r[5]);
    w(0x0100, 0x00, 1);
    IOSleep(50);
    powerDown(rpmh, kTeleCell, pw);
    r[0] = 4;
}

// Stage 3, "camera capture": the tele's colour bars received through CSIPHY 1, CSID lite 0 and VFE lite 0's RDI 0 write master into one
// physically contiguous buffer, the camera's SMMU stream (0x800, sm8650-camss.yaml iommus) given a pass-through context for it. The
// register values are the mainline camss driver's for SM8650 (camss.c csiphy/csid/vfe_res_sm8650, camss-csiphy-3ph-1-0.c
// lane_regs_sm8650, camss-csid-gen3.c, camss-vfe-gen3.c; the CSID 880 offsets confirmed by the vendor's cam_ife_csid880.h) and camcc's
// (camcc-sm8650.c). Every wait is bounded, nothing raises an interrupt, and the receive path is switched off again afterwards. Data rate:
// the mode's 560.64 Mpixel/s (s5kjn1_freq_to_pixel_rate of its 700 MHz link) at 10 bits on 4 lanes is 1401.6 Mbit/s a lane, so the
// settle count (csiphy_settle_cnt_calc, 400 MHz PHY timer) is (85000 + 6 * 714) / 2500 - 6 = 29.
constexpr uint64_t kCsiphy1 = 0x0ace6000, kCsidLite0 = 0x0accb000, kVfeLite0 = 0x0accc000;
constexpr uint64_t kCpasTop = 0x0ac13000;   // the handset's qcom,cam-cpas node: cam_cpas_top (cam_camnoc 0xac19000, cam_cesta 0xadd7000)
constexpr uint16_t kCameraStream = 0x800;
constexpr unsigned kSettleCount = 29, kWidth = 4080, kHeight = 3072;
constexpr uint64_t kStride = (kWidth * 10 / 8 + 15) & ~15ull;   // 5104: MIPI RAW10 rows, 16-byte aligned as vfe_wm_start does
constexpr uint64_t kCaptureBytes = 24ull << 20;
Window gCsiphy1, gCsidLite0, gVfeLite0, gCpasTop;
volatile int32_t gCaptureResult[8];   // [0] stage, [1] CSID/PHY versions, [2] RX status, [3] buf done, [4..5] byte counters, [6] sum

// camcc PLL0 (Lucid OLE at camcc + 0; cam_cc_pll0_config, clk_lucid_ole_pll_configure): L 0x3e and alpha 0x8000 on the crystal, 1200
// MHz main, 600 even, 400 odd. The receive path's clocks all come from it.
bool pll0On() {
    volatile uint32_t *pll = gCamcc.va;
    if ((pll[0x04 / 4] & 1u) && (pll[0] & 1u)) return true;
    pll[0x20 / 4] = 0x20485699u; pll[0x24 / 4] = 0x00182261u; pll[0x28 / 4] = 0x82aa299cu;   // CONFIG_CTL, _U, _U1
    pll[0x10 / 4] = 0x3eu | (0x44u << 16) | (0x44u << 24);                                // L with the calibration L fields
    pll[0x14 / 4] = 0x8000u;                                                              // ALPHA
    pll[0x18 / 4] = 0x8400u; pll[0x1c / 4] = 0x5u;                                        // USER_CTL, _U
    pll[0x2c / 4] = 0x0u; pll[0x30 / 4] = 0x3u; pll[0x34 / 4] = 0x9000u; pll[0x38 / 4] = 0x34u;   // TEST_CTL, _U, _U1, _U2
    pll[0] = (pll[0] & ~1u) | (1u << 2); dsb();                                          // output off, RESET_N
    pll[0x04 / 4] = 0x1u; dsb();                                                          // run
    const bool locked = waitBits(&pll[0], 1u << 31, true, 2000);   // LOCK_DET in PLL_MODE (clk-alpha-pll.c wait_for_pll)
    if (locked) {pll[0x18 / 4] |= 0x7u; pll[0] |= 1u; dsb();}
    IOLog("HOUJI CAMERA: PLL0 %s (mode %08x status %08x l %08x)\n", locked ? "locked" : "NOT locked", (unsigned)pll[0],
          (unsigned)pll[0x0c / 4], (unsigned)pll[0x10 / 4]);
    return locked;
}
// RCG: CFG (source 10:8, half-integer divider 4:0) then the update bit; branch: enable, then the halt bit clearing.
bool rcgSet(uint32_t cmd, uint32_t src, uint32_t div) {
    volatile uint32_t *r = gCamcc.va + cmd / 4;
    r[1] = (src << 8) | div; dsb();
    r[0] |= 1u; dsb();
    return waitBits(&r[0], 1u, false, 2000);
}
bool branchOn(uint32_t off) {volatile uint32_t *b = gCamcc.va + off / 4; *b |= 1u; dsb(); return waitBits(b, 1u << 31, false, 2000);}
// camcc-sm8650.c ftbl_*: slow AHB 80 MHz (PLL0 even / 7.5), CAMNOC RT AXI 300 (even / 2), IFE lite and its CSID 400 (main / 3), CPHY RX
// 400, CSI1 PHY timer 400; parent map 0 is the crystal, 1 PLL0 main, 2 PLL0 even.
struct Rcg {uint32_t cmd, src, div;};
// + the fast AHB, 300 MHz (PLL0 even / 2), for cpas_fast_ahb (the handset's cam-cpas clock list)
// CAMNOC RT AXI 600 MHz (PLL0 even / 1), IFE lite / CSID / CPHY RX 600 MHz (PLL0 main / 2) for 3.0 Gsps C-PHY headroom.
const Rcg kCaptureRcgs[] = {{0x10034, 2, 14}, {0x1325c, 2, 1}, {0x13000, 1, 3}, {0x13028, 1, 3}, {0x1104c, 1, 3}, {0x15104, 1, 5},
                            {0x10018, 2, 3}};
// cpas_ahb, camnoc_axi_rt, cpas_ife_lite, ife_lite_ahb, ife_lite, ife_lite_csid, ife_lite_cphy_rx, csid_csiphy_rx, csiphy1,
// csi1phytimer, qdss_debug_xo (camss.c's lite VFE, lite CSID and CSIPHY 1 clock lists)
// + what the handset's cam-cpas node also enables (cpas_fast_ahb, camnoc_axi_nrt; camnoc_dcd_xo and camnoc_xo of the CAMNOC):
// with only mainline's list the CAMNOC Q-channel never accepted (root573, QACCEPTN 0).
const uint32_t kCaptureBranches[] = {0x13220, 0x13274, 0x13024, 0x13050, 0x13018, 0x13040, 0x1304c, 0x15100, 0x15120, 0x1511c, 0x132b8,
                                     0x1322c, 0x13284, 0x13290, 0x13294};
constexpr uint32_t kCamccCoreAhb = 0x132d0;     // cpas_core_ahb: BRANCH_HALT_DELAY, no halt bit to poll
constexpr uint32_t kGccCameraHfAxi = 0x26010, kGccCameraSfAxi = 0x2601c;   // halt checks skipped (gcc-sm8650.c)

// CSIPHY 1: the common block at + 0x1000 (CSIPHY_3PH_CMN_CSI_COMMON_CTRLn), lane_regs_sm8650 verbatim with the settle count in the
// CSIPHY_SETTLE_CNT_LOWER_BYTE entries (type 2).
volatile uint32_t &phyCtrl(unsigned n) {return gCsiphy1.va[(0x1000 + 4 * n) / 4];}
struct PhyReg {uint16_t addr; uint8_t value, type;};
const PhyReg kLaneRegs[] = {
    {0x0e94, 0x00, 0}, {0x0ea0, 0x00, 0}, {0x0e90, 0x0f, 0}, {0x0e98, 0x08, 0}, {0x0e94, 0x07, 0}, {0x0e30, 0x00, 0}, {0x0e28, 0x04, 0},
    {0x0e00, 0x80, 0}, {0x0e0c, 0xff, 0}, {0x0e38, 0x1f, 0}, {0x0e2c, 0x01, 0}, {0x0e34, 0x0f, 0}, {0x0e1c, 0x0a, 0}, {0x0e14, 0x60, 0},
    {0x0e3c, 0xb8, 0}, {0x0e04, 0x0c, 0}, {0x0e20, 0x00, 0}, {0x0e08, 0x19, 2}, {0x0e10, 0x52, 0},
    {0x0094, 0x00, 0}, {0x00a0, 0x00, 0}, {0x0090, 0x0f, 0}, {0x0098, 0x08, 0}, {0x0094, 0x07, 0}, {0x0030, 0x00, 0}, {0x0000, 0x8e, 0},
    {0x0038, 0xfe, 0}, {0x002c, 0x01, 0}, {0x0034, 0x0f, 0}, {0x001c, 0x0a, 0}, {0x0014, 0x60, 0}, {0x003c, 0xb8, 0}, {0x0004, 0x0c, 0},
    {0x0020, 0x00, 0}, {0x0008, 0x19, 2}, {0x0010, 0x52, 0},
    {0x0494, 0x00, 0}, {0x04a0, 0x00, 0}, {0x0490, 0x0f, 0}, {0x0498, 0x08, 0}, {0x0494, 0x07, 0}, {0x0430, 0x00, 0}, {0x0400, 0x8e, 0},
    {0x0438, 0xfe, 0}, {0x042c, 0x01, 0}, {0x0434, 0x0f, 0}, {0x041c, 0x0a, 0}, {0x0414, 0x60, 0}, {0x043c, 0xb8, 0}, {0x0404, 0x0c, 0},
    {0x0420, 0x00, 0}, {0x0408, 0x19, 2}, {0x0410, 0x52, 0},
    {0x0894, 0x00, 0}, {0x08a0, 0x00, 0}, {0x0890, 0x0f, 0}, {0x0898, 0x08, 0}, {0x0894, 0x07, 0}, {0x0830, 0x00, 0}, {0x0800, 0x8e, 0},
    {0x0838, 0xfe, 0}, {0x082c, 0x01, 0}, {0x0834, 0x0f, 0}, {0x081c, 0x0a, 0}, {0x0814, 0x60, 0}, {0x083c, 0xb8, 0}, {0x0804, 0x0c, 0},
    {0x0820, 0x00, 0}, {0x0808, 0x19, 2}, {0x0810, 0x52, 0},
    {0x0c94, 0x00, 0}, {0x0ca0, 0x00, 0}, {0x0c90, 0x0f, 0}, {0x0c98, 0x08, 0}, {0x0c94, 0x07, 0}, {0x0c30, 0x00, 0}, {0x0c00, 0x8e, 0},
    {0x0c38, 0xfe, 0}, {0x0c2c, 0x01, 0}, {0x0c34, 0x0f, 0}, {0x0c1c, 0x0a, 0}, {0x0c14, 0x60, 0}, {0x0c3c, 0xb8, 0}, {0x0c04, 0x0c, 0},
    {0x0c20, 0x00, 0}, {0x0c08, 0x19, 2}, {0x0c10, 0x52, 0},
};
// csiphy_reset, then csiphy_lanes_enable:
// - D-PHY 4-lane: CTRL5 = 0xd5 (lanes 0-3 + clock), kLaneRegs with settle count
// - C-PHY 3-trio: CTRL5 = 0x2a (trios 0-2), csiphy_3ph_v2_2_0_reg + 2.5 Gsps AFE settings (cam_csiphy_2_2_0_hwreg.h)
void csiphyUp(bool cphy, unsigned settle) {
    phyCtrl(0) = 1u; dsb(); IODelay(5000);
    if (cphy) {
        phyCtrl(0) = 0x0eu; dsb(); IODelay(3048);   // exit reset FIRST (CSIPHY_3PH_REGS), then program CTRL5/6/7!
        gCsiphy1.va[0x1084 / 4] = 0u; gCsiphy1.va[0x108c / 4] = 0u;
        phyCtrl(7) = 0x7au; phyCtrl(6) = 1u; phyCtrl(5) = 0x2au; dsb();
        for (unsigned t = 0; t < 3; ++t) {
            const uint32_t b = 0x0200u + t * 0x0400u;
            gCsiphy1.va[(b + 0xf4) / 4] = 0x00u; gCsiphy1.va[(b + 0xf8) / 4] = 0x00u;
            gCsiphy1.va[(b + 0xfc) / 4] = 0x00u; gCsiphy1.va[(b + 0xf0) / 4] = 0xefu; dsb(); IODelay(211);
        }
        for (unsigned t = 0; t < 3; ++t) {
            const uint32_t b = 0x0200u + t * 0x0400u;
            // Base 3ph lane settings (csiphy_3ph_v2_2_0_reg)
            gCsiphy1.va[(b + 0x04) / 4] = 0x00u; gCsiphy1.va[(b + 0xe4) / 4] = 0x00u;
            gCsiphy1.va[(b + 0xe8) / 4] = 0x7fu; gCsiphy1.va[(b + 0xec) / 4] = 0x7fu;
            gCsiphy1.va[(b + 0x18) / 4] = 0x3eu; gCsiphy1.va[(b + 0x1c) / 4] = 0x41u;
            gCsiphy1.va[(b + 0x20) / 4] = 0x41u; gCsiphy1.va[(b + 0x24) / 4] = 0x7fu;
            gCsiphy1.va[(b + 0x28) / 4] = 0x00u; gCsiphy1.va[(b + 0x2c) / 4] = 0x00u;
            gCsiphy1.va[(b + 0x64) / 4] = 0x01u; gCsiphy1.va[(b + 0x44) / 4] = 0xb2u;
            gCsiphy1.va[(b + 0x110) / 4] = 0x35u; gCsiphy1.va[(b + 0xbc) / 4] = 0xd0u;
            gCsiphy1.va[(b + 0x54) / 4] = 0x00u; gCsiphy1.va[(b + 0x40) / 4] = 0x00u;
            gCsiphy1.va[(b + 0x60) / 4] = 0xa8u; gCsiphy1.va[(b + 0x84) / 4] = 0x00u;
            gCsiphy1.va[(b + 0x90) / 4] = 0x02u;
            // Datarate-matched AFE & settle settings (cam_csiphy_2_2_0_hwreg.h datarate_220_*)
            const uint32_t cdr  = settle >= 54 ? 0x58u : (settle >= 44 ? 0x45u : (settle >= 38 ? 0x2eu : (settle >= 33 ? 0x20u : (settle >= 31 ? 0x17u : 0x10u))));
            const uint32_t r214 = settle >= 41 ? 0x09u : 0x00u;
            gCsiphy1.va[(b + 0x68) / 4] = 0xf1u; gCsiphy1.va[(b + 0x94) / 4] = 0x01u;
            gCsiphy1.va[(b + 0x78) / 4] = cdr;   gCsiphy1.va[(b + 0x88) / 4] = 0x20u;
            gCsiphy1.va[(b + 0x6c) / 4] = 0x05u; gCsiphy1.va[(b + 0x8c) / 4] = 0x37u;
            gCsiphy1.va[(b + 0x70) / 4] = 0x00u; gCsiphy1.va[(b + 0x74) / 4] = 0x03u;
            gCsiphy1.va[(b + 0x0c) / 4] = settle & 0xffu; gCsiphy1.va[(b + 0x08) / 4] = (settle >> 8) & 0xffu;
            gCsiphy1.va[(b + 0x10) / 4] = 0x00u; gCsiphy1.va[(b + 0x14) / 4] = r214;
            dsb();
        }
        IODelay(10);
    } else {
        phyCtrl(0) = 0u; dsb();
        phyCtrl(5) = 0xd5u; phyCtrl(6) = 1u; phyCtrl(7) = 0x02u; phyCtrl(0) = 0u; dsb();
        for (const PhyReg &r : kLaneRegs) {
            gCsiphy1.va[r.addr / 4] = r.type == 2 ? settle : r.value; dsb();
            if ((r.addr & 0xff) == 0x94 && r.value == 0x07) IODelay(209);
        }
    }
    for (unsigned n = 11; n < 22; ++n) phyCtrl(n) = 0u;
    dsb();
}
void csiphy1Down() {phyCtrl(5) = 0u; phyCtrl(6) = 0u; dsb();}

// CSID lite 0 (gen3, CSID 880): CSI2 RX CFG0 0x200 (D-PHY: 4 lanes as 3, 0x3210; C-PHY: 3 trios as 2, 0x0210, phy_type bit 24),
// PHY select (phy + 1) << 20, CFG1 0x204 (ECC correction); RDI 0 CFG0 0x500 (DT 0x2b RAW10, VC 0, enable bit 31).
volatile uint32_t &csid(uint32_t off) {return gCsidLite0.va[off / 4];}
void csidConfigure(unsigned phy, bool cphy, uint32_t dt) {
    // buf done RDI 0, CSI2 RX and RDI 0 status: clear, IRQ_CMD clear, then masks (csid_reset; cam_ife_csid880.h irq_mask_all) so the
    // status registers latch; no interrupt is routed to a handler, everything here is polled.
    csid(0x94) = 2u; csid(0xa4) = 0xfffffffu; csid(0xf4) = 0xffffffffu; csid(0x14) = 1u; dsb();
    csid(0x90) = 2u; csid(0xa0) = 0xfffffffu; csid(0xf0) = 0xffffffffu; dsb();
    csid(0x208) = 1u | (1u << 1) | (cphy ? (1u << 2) : 0u) | (dt << 4) | (cphy ? (dt << 20) : 0u); dsb();
    csid(0x500) = (1u << 6) | (1u << 8) | (0xfu << 12) | (dt << 16); dsb();
    // CFG1: MIPI packing and pixel store only. With mainline's drop and crop enables (bits 5-8) and the drop patterns at their reset
    // values, RDI 0 reported FRAME_DROP_SOF/SOL/EOL for every frame and passed none on (root566; cam_ife_csid880.h path_irq_desc).
    // Frame, pixel and line drop: pattern 0, period 1, nothing dropped.
    csid(0x510) = (1u << 15) | (1u << 10) | (1u << 3); dsb();
    csid(0x580) = 1u; dsb();
    csid(0x540) = 0u; csid(0x544) = 1u; csid(0x558) = 0u; csid(0x55c) = 1u; csid(0x560) = 0u; csid(0x564) = 1u; dsb();
    csid(0x54c) = 0u; csid(0x548) = 1u; csid(0x504) = 0u; dsb();
    csid(0x500) |= 1u << 31; dsb();
    if (cphy) csid(0x200) = 2u | (0x0210u << 4) | ((phy + 1u) << 20) | (1u << 24);
    else      csid(0x200) = 3u | (0x3210u << 4) | ((phy + 1u) << 20);
    // C-PHY requires EPD_MODE (bit 8) in CSI2_RX_CFG1 (0x204) for OVX9000 short-packet/EOF framing (root678).
    csid(0x204) = cphy ? (gCaptureRxCfg1 ? (gCaptureRxCfg1 & 0xffffu) : (1u | (1u << 8))) : 1u; dsb();
}
void csidStop() {csid(0x504) = 0u; csid(0x500) = 0u; csid(0x200) = 0u; dsb();}

// VFE lite 0 bus: write master 0 (RDI 0) at bus base 0x200 + 0x200; IMAGE_ADDR and FRAME_INCR in 256-byte units (vfe_wm_start).
volatile uint32_t &vfe(uint32_t off) {return gVfeLite0.va[off / 4];}
constexpr uint32_t kWm0 = 0x400;
bool vfeWmStart(uint64_t pa) {
    vfe(0x208) = 0x7ffffffu; vfe(0x2dc) = 0u; dsb();                           // CGC override, test bus off
    // FRAME_INCR 0: a frame the address update did not move lands on the same buffer again. With the frame's size here (mainline's
    // value) a second frame went to the address plus 15.7 MB, past the end of the 16 MiB buffer.
    vfe(kWm0 + 0x08) = 0u;                                                       // FRAME_INCR
    vfe(kWm0 + 0x0c) = 0xffffu; vfe(kWm0 + 0x14) = 0xffffu; vfe(kWm0 + 0x18) = 0u;   // IMAGE_CFG_0/2 defaults, packer: as received
    vfe(kWm0 + 0x38) = 0u; vfe(kWm0 + 0x3c) = 1u; vfe(kWm0 + 0x30) = 0u; vfe(kWm0 + 0x34) = 1u;   // frame drop, IRQ subsample
    vfe(kWm0 + 0x60) = 1u; vfe(kWm0 + 0x64) = 0xffffffffu;                      // MMU prefetch
    vfe(kWm0 + 0x04) = (uint32_t)(pa >> 8); dsb();                             // IMAGE_ADDR
    vfe(kWm0) = (1u << 0) | (1u << 16); dsb();                                 // enable, frame-based mode
    return vfe(kWm0 + 0x04) == (uint32_t)(pa >> 8);
}
// Register rows for the capture report: 8 words a line from `from` to `to` of a window.
void dumpRegs(const char *what, const Window &w, uint32_t from, uint32_t to) {
    for (uint32_t o = from; o < to; o += 32)
        IOLog("HOUJI CAMERA REGS %s %04x: %08x %08x %08x %08x %08x %08x %08x %08x\n", what, o, (unsigned)w.va[o / 4], (unsigned)w.va[o / 4 + 1],
              (unsigned)w.va[o / 4 + 2], (unsigned)w.va[o / 4 + 3], (unsigned)w.va[o / 4 + 4], (unsigned)w.va[o / 4 + 5], (unsigned)w.va[o / 4 + 6],
              (unsigned)w.va[o / 4 + 7]);
}
void cleanInvalidate(const void *va, uint64_t bytes) {
    uint64_t ctr; __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
    const uintptr_t line = (uintptr_t)4 << ((ctr >> 16) & 15);
    for (uintptr_t a = (uintptr_t)va & ~(line - 1); a < (uintptr_t)va + bytes; a += line) __asm__ volatile("dc civac, %0" :: "r"(a) : "memory");
    __asm__ volatile("dsb sy" ::: "memory");
}

// The CAMNOC's Q-channel (vendor cpastop_v880_100.h qchannel_ctrl 0x5c, qchannel_status 0x60 of the CPAS top;
// cam_cpastop_qchannel_handshake): at power on QACCEPTN (status bit 0) must be 1; if it is not, ctrl 1 forces the channel on. A
// quiesced CAMNOC passes no transaction and raises no fault. The handshake needs the ICP clock (errata enable_icp_clk_for_qchannel;
// cam_cc_icp_clk_src 0x131a4 at 400 MHz from PLL0 odd, cam_cc_icp_clk 0x131bc). Returns the ctrl value found, to restore after.
uint32_t camnocQchannelOn() {
    if (!mapWindow(gCpasTop, kCpasTop, 0x1000)) {IOLog("HOUJI CAMERA: CPAS top map failed\n"); return 0xffffffffu;}
    volatile uint32_t *top = gCpasTop.va;
    const bool icp = rcgSet(0x131a4, 3, 1) && branchOn(0x131bc);
    const uint32_t ctrl = top[0x5c / 4], before = top[0x60 / 4];
    bool accepted = (before & 1u) != 0;
    if (!accepted) {top[0x5c / 4] = 1u; dsb(); accepted = waitBits(&top[0x60 / 4], 1u, true, 10000);}
    IOLog("HOUJI CAMERA: CPAS top version %08x caps %08x %08x, ICP clock %s, Q-channel ctrl %08x status %08x -> ctrl %08x status %08x (%s)\n",
          (unsigned)top[0], (unsigned)top[0x8 / 4], (unsigned)top[0xdc / 4], icp ? "on" : "NOT on", ctrl, before, (unsigned)top[0x5c / 4],
          (unsigned)top[0x60 / 4], accepted ? "accepted" : "NOT accepted");
    gCamcc.va[0x131bc / 4] &= ~1u; dsb();
    return ctrl;
}
// Stage 4, streaming for the HoujiCameraFrames user client (HoujiCameraService.cpp): the same path, the write master alternating
// between two 16 MiB buffers. At each buf done the finished buffer is published (sequence, index) and the other one is put in
// IMAGE_ADDR with an address and register update (CSID RUP/AUP, RDI 0), latched at the next frame start inside the vertical blanking
// (VTS 4288 for 3072 lines: about 9 ms). Runs until stopped or 25 polls of 200 ms see no frame.
IOBufferMemoryDescriptor *gStreamMd[2];
volatile bool gStreamRun;
volatile uint64_t gStreamSeq, gStreamLatest, gStreamTimeouts, gStreamStarted;
void streamLoop(uint8_t *const va[2], const uint64_t pa[2], uint64_t frameBytes) {
    unsigned cur = 0, idle = 0;
    gStreamSeq = 0; gStreamTimeouts = 0;
    if (!frameBytes || frameBytes > kCaptureBytes) frameBytes = kCaptureBytes;
    while (gStreamRun && idle < 25) {
        bool frame = false;   // slept, not spun: a spinning poll would hold a core for most of every 33 ms frame
        for (unsigned ms = 0; ms < 200 && !(frame = (csid(0x8c) & (1u << 1)) != 0); ++ms) IOSleep(1);
        if (!frame) {
            ++idle; ++gStreamTimeouts;
            // Recover WM0/RDI0 if a VFE bus violation (vfe 0x228) or C-PHY CCIF_VIOLATION (csid 0xec bit 29) halted capture.
            if (vfe(0x228) || (csid(0xec) & (1u << 29))) {
                vfe(kWm0) = 0u; dsb();
                vfe(0x22c) = 0xffffffffu; vfe(0x230) = 0xffffffffu; vfe(0x234) = 1u; dsb();
                csid(0x504) = 0u; csid(0xf4) = 0xffffffffu; csid(0x94) = 2u; csid(0x14) = 1u; dsb();
                vfe(kWm0 + 0x04) = (uint32_t)(pa[cur] >> 8); dsb();
                vfe(kWm0) = (1u << 0) | (1u << 16); dsb();
                csid(0x504) = 1u; csid(0x18) = (1u << 4) | (1u << 20); dsb();
            }
            continue;
        }
        idle = 0;
        csid(0x94) = 2u; csid(0xf4) = 0xffffffffu; csid(0x14) = 1u; dsb();   // buf done RDI 0 + RDI status cleared
        const unsigned done = cur;
        cur ^= 1u;
        vfe(kWm0 + 0x04) = (uint32_t)(pa[cur] >> 8); dsb();
        csid(0x18) = (1u << 4) | (1u << 20); dsb();                  // RUP/AUP: the next frame goes to the other buffer
        // Client maps gBuffers with kIOMapWriteCombineCache (non-cacheable), so no 22 MiB per-frame dc civac is needed.
        (void)va; (void)frameBytes;
        gStreamLatest = done;
        gStreamSeq = gStreamSeq + 1;
    }
    IOLog("HOUJI CAMERA STREAM: stopped after %llu frames (%s), %llu empty polls\n", (unsigned long long)gStreamSeq,
          gStreamRun ? "no frame for 5 s" : "asked", (unsigned long long)gStreamTimeouts);
    gStreamRun = false;
}
void captureTele(Rpmh &rpmh) {
    volatile int32_t *r = gCaptureResult;
    IOBufferMemoryDescriptor *const *streamMd = gStreamRun ? gStreamMd : nullptr;
    const CamStreamCfg cfg = streamMd ? gActiveCfg : CamStreamCfg{
        (gOnly >= 0 && gOnly < 4) ? (unsigned)gOnly : kTeleCell,
        4080, 3072, 5104,
        kCameras[(gOnly >= 0 && gOnly < 4) ? (unsigned)gOnly : kTeleCell].i2cAddr,
        (uint8_t)(kCameras[(gOnly >= 0 && gOnly < 4) ? (unsigned)gOnly : kTeleCell].defaultCphy ? 0x2du : 0x2bu),
        kCameras[(gOnly >= 0 && gOnly < 4) ? (unsigned)gOnly : kTeleCell].defaultCphy,
        ((gOnly >= 0 && gOnly < 4) ? (unsigned)gOnly : kTeleCell) >= 2,   // 24 MHz for S5KJN1, 19.2 MHz for OV
        gCaptureSettle ? gCaptureSettle : 29u,
    };
    const unsigned cell = cfg.cell < 4 ? cfg.cell : kTeleCell;
    const unsigned phy = kCameras[cell].phy;
    const uint64_t phyBase = 0x0ace4000ull + (uint64_t)phy * 0x2000ull;
    const uint32_t phyTimerRcg = phy ? (0x15104u + (phy - 1u) * 0x20u) : 0x150e0u;
    const uint32_t phyTimerCbcr = phy ? (0x1511cu + (phy - 1u) * 0x20u) : 0x150f8u;
    const uint32_t phyCbcr = phy ? (0x15120u + (phy - 1u) * 0x20u) : 0x150fcu;
    for (unsigned i = 0; i < 8; ++i) r[i] = 0;
    gStreamVariant = cfg.mclk24 ? 2u : 0u;   // 24 MHz for S5KJN1 GPL tables, 19.2 MHz for OV vendor tables
    const Powered pw = powerUp(rpmh, cell);
    IOBufferMemoryDescriptor *md = nullptr;
    unsigned branchesOn = 0;
    bool phyClksOn = false, windows = false, gccAxi = false, mm1 = false;
    uint32_t qctrl = 0xffffffffu;
    do {
        r[0] = 10;
        if (!pll0On()) {r[0] = -10; break;}
        bool rcgs = true;
        for (const Rcg &c : kCaptureRcgs) if (!rcgSet(c.cmd, c.src, c.div)) {IOLog("HOUJI CAMERA: RCG %x not updated\n", c.cmd); rcgs = false;}
        if (phy != 1 && !rcgSet(phyTimerRcg, 1, 5)) {IOLog("HOUJI CAMERA: PHY%u timer RCG %x not updated\n", phy, phyTimerRcg); rcgs = false;}
        if (!rcgs) {r[0] = -11; break;}
        gGcc.va[kGccCameraHfAxi / 4] |= 1u; gGcc.va[kGccCameraSfAxi / 4] |= 1u; dsb(); gccAxi = true;   // before the CAMNOC branches
        gCamcc.va[kCamccCoreAhb / 4] |= 1u; dsb(); IODelay(10);
        for (uint32_t off : kCaptureBranches) {
            if (!branchOn(off)) {IOLog("HOUJI CAMERA: branch %x halted (%08x)\n", off, (unsigned)gCamcc.va[off / 4]); r[0] = -12;}
            ++branchesOn;
        }
        if (phy != 1) {
            if (!branchOn(phyCbcr) || !branchOn(phyTimerCbcr)) {IOLog("HOUJI CAMERA: PHY%u branch halted\n", phy); r[0] = -12;}
            phyClksOn = true;
        }
        if (r[0] == -12) break;
        // RCG CMD (bit 31 ROOT_OFF) of every source used, and the XO source of the CAMNOC's XO clocks (0x132d4)
        IOLog("HOUJI CAMERA: cell %u (%s) phy %u (%s) addr 0x%02x %ux%u stride %llu mclk %s\n",
              cell, kCameras[cell].name, phy, cfg.cphy ? "CPHY" : "DPHY", cfg.i2cAddr, cfg.width, cfg.height,
              (unsigned long long)cfg.stride, cfg.mclk24 ? "24MHz" : "19.2MHz");
        if (!mapWindow(gCsiphy1, phyBase, 0x2000) || !mapWindow(gCsidLite0, kCsidLite0, 0x1000) || !mapWindow(gVfeLite0, kVfeLite0, 0x2000)) {
            r[0] = -13; break;
        }
        windows = true;
        qctrl = camnocQchannelOn();
        r[0] = 14;
        uint8_t *vas[2] = {}; uint64_t pas[2] = {};
        if (streamMd) {
            for (unsigned i = 0; i < 2; ++i) {vas[i] = static_cast<uint8_t *>(streamMd[i]->getBytesNoCopy());
                                              pas[i] = streamMd[i]->getPhysicalSegment(0, nullptr, kIOMemoryMapperNone);}
        } else {
            md = IOBufferMemoryDescriptor::inTaskWithPhysicalMask(kernel_task, (IOOptionBits)kIODirectionInOut |
                                                                  (IOOptionBits)kIOMemoryPhysicallyContiguous, kCaptureBytes, 0xfffffffffffff000ull);
            if (!md || md->prepare() != kIOReturnSuccess) {r[0] = -14; break;}
            vas[0] = static_cast<uint8_t *>(md->getBytesNoCopy());
            pas[0] = md->getPhysicalSegment(0, nullptr, kIOMemoryMapperNone);
        }
        uint8_t *va = vas[0];
        const uint64_t pa = pas[0];
        memset(va, 0, kCaptureBytes);
        cleanInvalidate(va, kCaptureBytes);
        if (vas[1]) {memset(vas[1], 0, kCaptureBytes); cleanInvalidate(vas[1], kCaptureBytes);}
        // Both streams of the binding's <0x800 0x20> (0x800 and 0x820): which of them the IFE lite writes on is not in any reference.
        const char *why = nullptr;
        const uint16_t streams[2] = {kCameraStream, (uint16_t)(kCameraStream | 0x20)};
        for (uint16_t stream : streams) {
            uint32_t route[3] = {};
            why = houji_smmu_route_stream(stream, pa, kCaptureBytes, route);
            IOLog("HOUJI CAMERA: buffer pa %llx, SMMU stream %x: %s (slot %u bank %u cbar %08x sctlr %08x)\n", (unsigned long long)pa, stream,
                  why ? why : "pass-through", route[0] & 0xffff, route[0] >> 16, route[1], route[2]);
            if (why) break;
        }
        if (why) {r[0] = -15; break;}
        uint32_t gf[4];
        houji_smmu_global_fault(gf, true);
        IOLog("HOUJI CAMERA: SMMU global fault before: sGFSR %08x syn %08x %08x %08x (cleared)\n", gf[0], gf[1], gf[2], gf[3]);
        r[0] = 16;
        // CSIPHY supplies: the QRD gives CSIPHY 3/5 L2I 0.88 V and L3I 1.2 V (sm8650-qrd.dts); L1I and L3I are already up for the DSI and
        // USB PHYs. Houji's CSIPHY 0/1 pair is not in any reference, so L2I is raised too and, possibly shared, left on.
        const bool l2i = rpmh.ldo("ldoi2", 880, true);
        // The camera's port into the multimedia NoC (qnm_camnoc_hf) is on BCM MM1, an enable BCM (mainline icc sm8650.c bcm_mm1,
        // enable_mask BIT(0), with the other camera and video ports); the display votes only MM0, and nothing here votes MM1. The IFE
        // lite started frame 1 and never wrote a byte (root570): its writes had no path. Enabled for the capture, withdrawn after.
        mm1 = rpmh.bcm("MM1", 1, 1);
        IOLog("HOUJI CAMERA: ldoi2 %s, BCM MM1 %s\n", l2i ? "on" : "not in cmd-db", mm1 ? "enabled" : "not in cmd-db");
        const bool wm = vfeWmStart(pa);
        csidConfigure(phy, cfg.cphy, cfg.dt ? (uint32_t)cfg.dt : 0x2bu);
        csiphyUp(cfg.cphy, cfg.settle ? cfg.settle : kSettleCount);
        phyCtrl(6) |= 1u << 1; dsb();   // SHOW_REV_ID (csiphy_hw_version_read: status 12-15)
        uint32_t phyRev = 0;
        for (unsigned n = 0; n < 4; ++n) phyRev |= (gCsiphy1.va[(0x1000 + 0xb0 + 4 * (12 + n)) / 4] & 0xff) << (8 * n);
        IOLog("HOUJI CAMERA: CSID version %08x, CSIPHY %u version %08x\n", (unsigned)csid(0x0), phy, phyRev);
        phyCtrl(6) &= ~(1u << 1); dsb();
        r[1] = (int32_t)phyRev;
        r[0] = 17;
        // RDI start, then the reg update (mainline order: csid_configure_stream, then the VFE's reg_update); its RUP done comes at the
        // next frame start, so it is read after streaming.
        csid(0x504) = 1u; dsb();
        csid(0x18) = (1u << 4) | (1u << 20); dsb();
        // IFE lite diagnostics (vendor cam_vfe_lite78x.h, its offsets less 0x1000: the vendor maps IFE lite from the CSID lite base):
        // diag_config 0x40 bit 0 (the sensor's measured lines and pixels in diag_sensor_status 0x44/0x48), top_debug_cfg 0x74 = 3
        // (top_debug 0x5c-0x6c; RDI 0's state is 0x68 bits 3:0), top IRQ masks 0x24/0x28 and bus IRQ mask 0x218 all set (status
        // latches; no interrupt is routed), WM 0 debug_status_cfg 0x484.
        vfe(0x40) |= 1u; vfe(0x74) = 3u; vfe(0x24) = 0xffffffffu; vfe(0x28) = 0xffffffffu; vfe(0x218) = 0xffffffffu; vfe(kWm0 + 0x84) = 1u; dsb();
        if (!streamMd) dumpRegs("vfe-before", gVfeLite0, 0x0, 0x80);
        unsigned failed = 0;
        sensorProgramCell(cell, cfg.i2cAddr, failed, !streamMd);
        r[0] = 18;
        write16(cfg.i2cAddr, 0x0100, 0x01, 1);
        if (streamMd) {
            gStreamStarted = gStreamStarted + 1;
            streamLoop(vas, pas, cfg.stride * cfg.height);
            write16(cfg.i2cAddr, 0x0100, 0x00, 1);
            IOSleep(10);
            csidStop(); csiphy1Down(); vfe(kWm0) = 0u; dsb();
            r[0] = 20;
            break;
        }
        const bool done = waitBits(&csid(0x8c), 1u << 1, true, 500000);
        const bool rup = csid(0xec) & (1u << 23);
        const int frames = read16(cfg.i2cAddr, 0x0005);
        IOLog("HOUJI CAMERA RX: pkts %08x ecc %08x crc %08x unmap %08x %08x short %08x %08x long %08x %08x rdi %08x top %08x, cphy hdr %08x lanes %02x %02x %02x, fm %08x %08x %08x camif %08x %08x\n",
              (unsigned)csid(0x240), (unsigned)csid(0x244), (unsigned)csid(0x248),
              (unsigned)csid(0x210), (unsigned)csid(0x214), (unsigned)csid(0x218),
              (unsigned)csid(0x21c), (unsigned)csid(0x220), (unsigned)csid(0x224), (unsigned)csid(0xec), (unsigned)csid(0x7c),
              (unsigned)csid(0x22c), (unsigned)(gCsiphy1.va[0x358 / 4] & 0xff), (unsigned)(gCsiphy1.va[0x758 / 4] & 0xff),
              (unsigned)(gCsiphy1.va[0xb58 / 4] & 0xff), (unsigned)csid(0x588), (unsigned)csid(0x58c), (unsigned)csid(0x590),
              (unsigned)csid(0x538), (unsigned)csid(0x53c));
        dumpRegs("vfe-after", gVfeLite0, 0x0, 0x80); dumpRegs("vfe-after", gVfeLite0, 0x200, 0x280); dumpRegs("vfe-after", gVfeLite0, 0x2c0, 0x2e0);
        dumpRegs("vfe-after", gVfeLite0, 0x460, 0x4a0);
        dumpRegs("csid-after", gCsidLite0, 0x7c, 0x9c); dumpRegs("csid-after", gCsidLite0, 0x580, 0x600);
        houji_smmu_global_fault(gf, false);
        IOLog("HOUJI CAMERA: SMMU global fault after: sGFSR %08x syn %08x stream-id %08x %08x; WM0 cfg %08x addr %08x, VFE lite %08x %08x\n",
              gf[0], gf[1], gf[2], gf[3], (unsigned)vfe(kWm0), (unsigned)vfe(kWm0 + 0x04), (unsigned)vfe(0x0), (unsigned)vfe(0x4));
        write16(cfg.i2cAddr, 0x0100, 0x00, 1);
        IOSleep(50);
        r[2] = (int32_t)csid(0x9c); r[3] = (int32_t)csid(0x8c); r[4] = (int32_t)csid(0x520); r[5] = (int32_t)csid(0x524);
        csidStop(); csiphy1Down(); vfe(kWm0) = 0u; dsb();
        r[0] = 19;
        cleanInvalidate(va, kCaptureBytes);
        uint32_t sum = 0, nonzero = 0;
        for (uint64_t i = 0; i < (1ull << 20); ++i) {sum += va[i]; nonzero += va[i] != 0;}
        r[6] = (int32_t)sum;
        uint16_t px[8];
        for (unsigned k = 0; k < 2; ++k) {
            const uint8_t *b = va + 5 * k;
            for (unsigned j = 0; j < 4; ++j) px[4 * k + j] = (uint16_t)(b[j] << 2 | ((b[4] >> (2 * j)) & 3));
        }
        // The middle of each of the 8 colour bars (510 pixels each), rows 0-3, for a line pitch of 5100 (packed) and 5104 (16-byte
        // aligned): the pitch whose rows 0 and 2 agree is the one written; RAW10 MIPI packing, 4 pixels in 5 bytes.
        auto pixel = [&](uint64_t pitch, unsigned x, unsigned y) -> unsigned {
            const uint8_t *g = va + y * pitch + (x / 4) * 5;
            const unsigned j = x % 4;
            return (unsigned)(g[j] << 2 | ((g[4] >> (2 * j)) & 3));
        };
        const uint64_t pitches[2] = {5100, 5104};
        for (uint64_t pitch : pitches)
            for (unsigned y = 0; y < 4; ++y)
                IOLog("HOUJI CAMERA BARS pitch %llu row %u: %03x %03x %03x %03x %03x %03x %03x %03x | %03x %03x %03x %03x %03x %03x %03x %03x\n",
                      (unsigned long long)pitch, y, pixel(pitch, 254, y), pixel(pitch, 764, y), pixel(pitch, 1274, y), pixel(pitch, 1784, y),
                      pixel(pitch, 2294, y), pixel(pitch, 2804, y), pixel(pitch, 3314, y), pixel(pitch, 3824, y), pixel(pitch, 255, y),
                      pixel(pitch, 765, y), pixel(pitch, 1275, y), pixel(pitch, 1785, y), pixel(pitch, 2295, y), pixel(pitch, 2805, y),
                      pixel(pitch, 3315, y), pixel(pitch, 3825, y));
        const uint8_t *last = va + kStride * (kHeight - 1);
        IOLog("HOUJI CAMERA CAPTURE: wm %d rup %d bufdone %d, %u writes not acknowledged, frame counter %d, versions %06x, rx %08x bufdone %08x"
              " bytes %08x %08x, first MiB sum %08x nonzero %u, px %03x %03x %03x %03x %03x %03x %03x %03x, last row %02x %02x %02x %02x\n",
              wm, rup, done, failed, frames, (unsigned)r[1], (unsigned)r[2], (unsigned)r[3], (unsigned)r[4], (unsigned)r[5], sum, nonzero,
              px[0], px[1], px[2], px[3], px[4], px[5], px[6], px[7], last[0], last[1], last[2], last[3]);
        r[0] = 20;
    } while (false);
    if (qctrl != 0xffffffffu && gCpasTop.va) {gCpasTop.va[0x5c / 4] = qctrl; dsb();}
    if (gCpasTop.va) release(gCpasTop);
    if (windows) {release(gCsiphy1); release(gCsidLite0); release(gVfeLite0);}
    if (mm1) rpmh.bcm("MM1", 0, 0);
    if (phyClksOn) {gCamcc.va[phyCbcr / 4] &= ~1u; gCamcc.va[phyTimerCbcr / 4] &= ~1u; dsb();}
    for (unsigned i = branchesOn; i--;) {gCamcc.va[kCaptureBranches[i] / 4] &= ~1u; dsb();}
    if (gccAxi) {gCamcc.va[kCamccCoreAhb / 4] &= ~1u; gGcc.va[kGccCameraSfAxi / 4] &= ~1u; gGcc.va[kGccCameraHfAxi / 4] &= ~1u; dsb();}
    if (md) {md->complete(); md->release();}
    powerDown(rpmh, cell, pw);
    IOLog("HOUJI CAMERA CAPTURE: stage %d\n", (int)r[0]);
}
volatile bool gCaptureRequest;   // "camera capture"


void cameraThread(void *, wait_result_t) {
    thread_set_thread_name(current_thread(), "houji-camera");
    for (unsigned i = 1; i < 10; ++i) cs[i] = 0;
    Rpmh rpmh = {};
    if ((!gTlmm.va && !mapWindow(gTlmm, kTlmm, 0x100000)) || (!gGcc.va && !mapWindow(gGcc, kGcc, 0x80000)) || !rpmh.open()) {cs[0] = -1; return;}
    cs[0] = 1;
    // camcc's rail MMCX is already up for the display (dispcc shares it); a vote from this DRV would replace the firmware's, so none here.
    static const uint32_t branches[] = {0x26004u, 0x26028u};
    for (uint32_t off : branches) {gGcc.va[off / 4] |= 1u; dsb(); waitBits(&gGcc.va[off / 4], 1u << 31, false, 1000);}
    if (!gCamcc.va && !mapWindow(gCamcc, kCamcc, 0x20000)) {cs[0] = -2; rpmh.close(); return;}
    cs[0] = 2;
    // BOB2: PM8010's L3/L4 input (sm8650 boards: vdd-l3-l4-supply); every stock sensor lists cam_bob2, 2.704-3.296 V. Left on afterwards:
    // other consumers may share it and this DRV's vote would replace the firmware's.
    if (rpmh.ldo("bobb2", 3296, true, 6)) cs[1] = 1;
    IOSleep(2);
    // Titan top GDSC (camcc 0x132bc, the stock cam_clk supply): clear SW_COLLAPSE (bit 0), keep flip-flop retention (bit 11), then poll
    // POWER_UP_COMPLETE (bit 16 of the CFG_GDSCR at +4) as Linux does for POLL_CFG_GDSCR
    volatile uint32_t *gdsc = gCamcc.va + 0x132bc / 4;
    *gdsc = (*gdsc & ~1u) | (1u << 11); dsb();
    const bool gdscOn = waitBits(&gdsc[1], 1u << 16, true, 5000);
    cs[8] = (int32_t)((gdsc[0] & 0xfffff000u) | (gdscOn ? 1u : 0u));
    cs[0] = 3;
    if (gStreamRequest || gCaptureRequest) {
        const bool capture = gCaptureRequest;
        gStreamRequest = gCaptureRequest = false;
        if (capture) captureTele(rpmh); else streamTele(rpmh);
        *gdsc |= 1u; dsb();
        rpmh.close();
        cs[0] = 7;
        return;
    }
    unsigned total = 0;
    const int only = gOnly;
    for (unsigned cell = 0; cell < 4; ++cell) {
        if (only >= 0 && (unsigned)only != cell) continue;
        if (runCamera(rpmh, cell, total)) cs[9] = cs[9] | (1 << cell);
    }
    cs[3] = (int32_t)total;
    cs[0] = 6;
    *gdsc |= 1u; dsb();
    rpmh.close();
    cs[0] = 7;
}
}  // namespace

// HoujiCameraService.cpp: start streaming into the two buffers (each 16 MiB, physically contiguous, prepared), stop, and the state:
// [0] sequence of the latest frame, [1] its buffer index, [2] running, [3] empty polls, [4] stage of the capture, [5] starts.
extern "C" int houji_camera_load_table(unsigned cell, const void *data, unsigned count, bool clear) {
    if (cell >= 4 || count > 4096) return -22;
    CellTable &t = gCellTables[cell];
    if (!t.entries) {
        t.entries = static_cast<CamRegEntry *>(IOMallocData(4096 * sizeof(CamRegEntry)));
        if (!t.entries) return -12;
        t.cap = 4096;
        t.count = 0;
    }
    if (clear) t.count = 0;
    if (t.count + count > t.cap) return -28;
    if (count && data) memcpy(t.entries + t.count, data, count * sizeof(CamRegEntry));
    t.count += count;
    return (int)t.count;
}
extern "C" int houji_camera_stream_start_cfg(IOBufferMemoryDescriptor *buffers[2], unsigned cell, unsigned width, unsigned height,
                                             uint64_t stride, unsigned i2cAddr, unsigned flags, unsigned settle) {
    if (cell >= 4) return -22;
    if (gStreamRun || (native_camera_stats[0] > 0 && native_camera_stats[0] != 7)) return -16;   // EBUSY
    gActiveCfg.cell = cell;
    gActiveCfg.width = width ? width : 4080;
    gActiveCfg.height = height ? height : 3072;
    gActiveCfg.stride = stride ? stride : ((gActiveCfg.width * 10ull / 8ull + 15ull) & ~15ull);
    gActiveCfg.i2cAddr = i2cAddr ? (uint8_t)i2cAddr : kCameras[cell].i2cAddr;
    gActiveCfg.dt = (flags & 4u) ? 0x2du : 0x2bu;   // bit 2: RAW14 (0x2d), else RAW10 (0x2b)
    gActiveCfg.cphy = (flags & 1u) != 0;
    gActiveCfg.mclk24 = (flags & 2u) != 0;
    gActiveCfg.settle = settle ? settle : kSettleCount;
    gStreamSeq = 0; gStreamLatest = 0;
    gStreamMd[0] = buffers[0]; gStreamMd[1] = buffers[1];
    gStreamRun = true;
    gStreamRequest = false; gCaptureRequest = true;
    if (!native_camera_stats[0]) native_camera_stats[0] = 7;
    thread_t t = nullptr;
    if (kernel_thread_start(cameraThread, nullptr, &t) != KERN_SUCCESS) {gStreamRun = false; return -12;}
    thread_deallocate(t);
    return 0;
}
extern "C" int houji_camera_stream_start(IOBufferMemoryDescriptor *buffers[2]) {
    return houji_camera_stream_start_cfg(buffers, kTeleCell, 4080, 3072, 5104, kTeleAddr, 2u, 29);
}
extern "C" void houji_camera_stream_stop(void) {gStreamRun = false;}
extern "C" void houji_camera_stream_state(uint64_t out[6]) {
    out[0] = gStreamSeq; out[1] = gStreamLatest; out[2] = gStreamRun; out[3] = gStreamTimeouts; out[4] = (uint64_t)(int64_t)gCaptureResult[0];
    out[5] = gStreamStarted;
}

extern "C" void houji_camera_report(void) {
    const volatile int32_t *s = native_camera_stats;
    if (s[0]) IOLog("HOUJI CAMERA STATE: stage=%d rails=%x mclk=%08x devices=%d %03x %03x %03x %03x gdsc=%08x cells=%x\n", s[0], s[1],
                    (unsigned)s[2], s[3], s[4], s[5], s[6], s[7], (unsigned)s[8], s[9]);
}
// USB console "camera probe [CELL]", "camera stream [VARIANT]", "camera capture [CELL]": run it (again, once the previous run has finished
// (stage 7) or failed); anything else prints the last result
extern "C" void houji_camera_command(const char *what) {
    const bool stream = !strncmp(what, "stream", 6), capture = !strncmp(what, "capture", 7);
    if (strncmp(what, "probe", 5) && !stream && !capture) {houji_camera_report(); return;}
    if (native_camera_stats[0] > 0 && native_camera_stats[0] != 7) {IOLog("HOUJI CAMERA: busy (stage %d)\n", native_camera_stats[0]); return;}
    gStreamRequest = stream;
    gCaptureRequest = capture;
    gStreamVariant = (stream && what[6] == ' ' && what[7] >= '0' && what[7] <= '9') ? (unsigned)(what[7] - '0') : 0;
    const unsigned off = capture ? 7 : 5;
    gOnly = (!stream && what[off] == ' ' && what[off + 1] >= '0' && what[off + 1] <= '3') ? what[off + 1] - '0' : -1;
    unsigned csVal = 0, rxVal = 0;
    if (capture && gOnly >= 0 && what[off + 2] == ' ') {
        const char *p = what + off + 3;
        for (; *p >= '0' && *p <= '9'; ++p) csVal = csVal * 10u + (unsigned)(*p - '0');
        if (*p == ' ') {
            ++p;
            for (; *p >= '0' && *p <= '9'; ++p) rxVal = rxVal * 10u + (unsigned)(*p - '0');
        }
    }
    gCaptureSettle = csVal; gCaptureRxCfg1 = rxVal;
    if (!native_camera_stats[0]) native_camera_stats[0] = 7;
    thread_t t = nullptr;
    if (kernel_thread_start(cameraThread, nullptr, &t) == KERN_SUCCESS) thread_deallocate(t);
}
