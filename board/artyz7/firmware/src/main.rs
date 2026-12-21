//! Bare-metal ARM Cortex-A9 firmware for Rekursiv on Digilent Arty Z7-20.
//!
//! Runs on CPU0 of the Zynq-7020 PS (loaded into DDR3 at 0x0100_0000 via XSDB):
//!   - DDR3 0x0200_0000 (header + boot stream `REKURSIV.BOO`):
//!       0x0200_0000: u32 magic = 0x524B_424F ("RKBO")
//!       0x0200_0004: u32 record_count (number of 64-bit boot records)
//!       0x0200_0008: u32 store_sectors (0 = no backing store / hello/display mode,
//!                                       >0 = REKURSIV.IMG loaded at 0x0C00_0000)
//!       0x0200_000C: u32 reserved
//!       0x0200_0010: [u64; record_count] little-endian boot_stream records
//!   - DDR3 0x0800_0000..0x0BFF_FFFF (64 MiB):
//!       OBJEKT object body RAM accessed directly by PL over S_AXI_HP0!
//!   - DDR3 0x0C00_0000..0x1BFF_FFFF (up to 256 MiB):
//!       `REKURSIV.IMG` backing store served in RAM via `disk_firmware::store::Store`!
//!   - M_AXI_GP0 0x4000_0000: `ps_bridge.sv` control/boot/mailbox/HID registers.
//!   - Zynq UART0 0xE000_0000: console log + simple interactive key/mouse bridge.
#![no_std]
#![no_main]

use core::arch::global_asm;
use core::panic::PanicInfo;
use core::ptr::{read_volatile, write_volatile};
use disk_firmware::disk::{Disk, DiskError, Sector, SECTOR};
use disk_firmware::store::{status, Reply, Request, Store};

global_asm!(
    ".section .text.start",
    ".global _start",
    "_start:",
    // Disable IRQ/FIQ, stay in SVC mode
    "    cpsid if",
    // Set stack pointer
    "    ldr sp, =_stack_top",
    // Clear .bss
    "    ldr r0, =_bss_start",
    "    ldr r1, =_bss_end",
    "    mov r2, #0",
    "1:",
    "    cmp r0, r1",
    "    bhs 2f",
    "    str r2, [r0], #4",
    "    b 1b",
    "2:",
    "    bl main",
    "3:",
    "    wfe",
    "    b 3b",
);

#[panic_handler]
fn panic(_info: &PanicInfo) -> ! {
    reg_write(PL_BASE + 0x40, 0xDEAD_BEEF);
    loop {}
}

// Hardware register bases
const PL_BASE: usize = 0x4000_0000;
const UART0_BASE: usize = 0xE000_0000;

// DDR3 memory layout
const BOOT_HDR_ADDR: usize = 0x0200_0000;
const BOOT_MAGIC: u32 = 0x524B_424F; // "RKBO"
const STORE_DDR_BASE: usize = 0x0C00_0000;

#[inline(always)]
fn reg_read(addr: usize) -> u32 {
    unsafe { read_volatile(addr as *const u32) }
}

#[inline(always)]
fn reg_write(addr: usize, val: u32) {
    unsafe { write_volatile(addr as *mut u32, val) }
}

// ---------------------------------------------------------------------------
// Zynq PS UART0 (115200 8N1, already configured by ps7_init.tcl on Arty Z7)
// ---------------------------------------------------------------------------
const UART_SR: usize = UART0_BASE + 0x2C;
const UART_FIFO: usize = UART0_BASE + 0x30;
const UART_SR_TXFULL: u32 = 1 << 4;
const UART_SR_RXEMPTY: u32 = 1 << 1;

fn uart_putc(b: u8) {
    while (reg_read(UART_SR) & UART_SR_TXFULL) != 0 {}
    reg_write(UART_FIFO, b as u32);
}

fn uart_puts(s: &str) {
    for &b in s.as_bytes() {
        if b == b'\n' {
            uart_putc(b'\r');
        }
        uart_putc(b);
    }
}

fn uart_put_hex(v: u32) {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    for i in (0..8).rev() {
        uart_putc(HEX[((v >> (i * 4)) & 0xF) as usize]);
    }
}

fn uart_try_getc() -> Option<u8> {
    if (reg_read(UART_SR) & UART_SR_RXEMPTY) != 0 {
        None
    } else {
        Some((reg_read(UART_FIFO) & 0xFF) as u8)
    }
}

// ---------------------------------------------------------------------------
// ps_bridge.sv helpers (base 0x4000_0000)
// ---------------------------------------------------------------------------
fn host_display(row: usize, val: u32) {
    reg_write(PL_BASE + 0x40 + 4 * (row & 7), val);
}

fn pl_status() -> u32 {
    reg_read(PL_BASE + 0x00)
}

fn pl_set_reset(assert: bool) {
    reg_write(PL_BASE + 0x00, if assert { 1 } else { 0 });
}

fn pl_send_boot_record(rec: u64) {
    reg_write(PL_BASE + 0x04, rec as u32);
    reg_write(PL_BASE + 0x08, (rec >> 32) as u32);
    // Wait for boot_pending (bit 4) to clear
    while (pl_status() & (1 << 4)) != 0 {}
}

fn mb_request() -> Option<Request> {
    if (reg_read(PL_BASE + 0x80) & 1) == 0 {
        return None;
    }
    let word = |off: usize| -> u64 {
        u64::from(reg_read(PL_BASE + off)) | (u64::from(reg_read(PL_BASE + off + 4)) << 32)
    };
    Some(Request {
        op: reg_read(PL_BASE + 0x84) as u8,
        reference: word(0x88),
        class: word(0x90),
        size: reg_read(PL_BASE + 0x98),
        cond: reg_read(PL_BASE + 0x9C) != 0,
        offset: reg_read(PL_BASE + 0xA0),
        data: word(0xA4),
    })
}

fn mb_respond(reply: &Reply) {
    reg_write(PL_BASE + 0xC0, u32::from(reply.status));
    reg_write(PL_BASE + 0xC4, reply.reference as u32);
    reg_write(PL_BASE + 0xC8, (reply.reference >> 32) as u32);
    reg_write(PL_BASE + 0xCC, reply.class as u32);
    reg_write(PL_BASE + 0xD0, (reply.class >> 32) as u32);
    reg_write(PL_BASE + 0xD4, reply.size);
    reg_write(PL_BASE + 0xD8, u32::from(reply.cond));
    reg_write(PL_BASE + 0xDC, reply.data as u32);
    reg_write(PL_BASE + 0xE0, (reply.data >> 32) as u32);
    reg_write(PL_BASE + 0xE4, 1);
}

fn hid_send_key(code: u8, down: bool) {
    reg_write(PL_BASE + 0x60, (code as u32) | (if down { 1 << 8 } else { 0 }));
}

// ---------------------------------------------------------------------------
// DDR3-backed Disk implementation for REKURSIV.IMG
// ---------------------------------------------------------------------------
struct RamDisk {
    base: usize,
    sectors: u32,
}

impl Disk for RamDisk {
    fn read(&mut self, sector: u32, data: &mut Sector) -> Result<(), DiskError> {
        if sector >= self.sectors {
            return Err(DiskError);
        }
        let src = (self.base + (sector as usize) * SECTOR) as *const u8;
        unsafe {
            core::ptr::copy_nonoverlapping(src, data.as_mut_ptr(), SECTOR);
        }
        Ok(())
    }

    fn write(&mut self, sector: u32, data: &Sector) -> Result<(), DiskError> {
        if sector >= self.sectors {
            return Err(DiskError);
        }
        let dst = (self.base + (sector as usize) * SECTOR) as *mut u8;
        unsafe {
            core::ptr::copy_nonoverlapping(data.as_ptr(), dst, SECTOR);
        }
        Ok(())
    }
}

#[no_mangle]
pub extern "C" fn main() -> ! {
    uart_puts("\n=== Rekursiv Arty Z7-20 PS7 Host ===\n");
    let magic = reg_read(PL_BASE + 0x14);
    let build = reg_read(PL_BASE + 0x0C);
    uart_puts("PL MAGIC = 0x");
    uart_put_hex(magic);
    uart_puts("  BUILD = 0x");
    uart_put_hex(build);
    uart_puts("\n");

    host_display(0, 0x524B_5A37); // "RKZ7"
    host_display(1, build);

    // Inspect boot header in DDR3
    let hdr_magic = reg_read(BOOT_HDR_ADDR);
    let rec_count = reg_read(BOOT_HDR_ADDR + 4);
    let store_sectors = reg_read(BOOT_HDR_ADDR + 8);
    host_display(2, store_sectors);

    if hdr_magic != BOOT_MAGIC {
        uart_puts("No RKBO boot header at 0x02000000 (got 0x");
        uart_put_hex(hdr_magic);
        uart_puts(")\n");
        host_display(0, 0xE000_0001);
        loop {}
    }

    // Open DDR3 backing store if present
    let mut store: Option<Store<RamDisk>> = if store_sectors > 0 {
        let disk = RamDisk {
            base: STORE_DDR_BASE,
            sectors: store_sectors,
        };
        match Store::open(disk) {
            Ok(s) => {
                uart_puts("Opened DDR3 REKURSIV.IMG store\n");
                Some(s)
            }
            Err(e) => {
                uart_puts("Store::open failed: 0x");
                uart_put_hex(e as u32);
                uart_puts("\n");
                host_display(0, 0xE300_0000 | (e as u32));
                None
            }
        }
    } else {
        None
    };

    // Release Rekursiv core from soft reset
    pl_set_reset(true);
    for _ in 0..1024 {
        core::hint::spin_loop();
    }
    pl_set_reset(false);
    // Wait until LOGIK reports halted & ready for boot records
    while (pl_status() & 1) == 0 {}

    uart_puts("Streaming boot records: 0x");
    uart_put_hex(rec_count);
    uart_puts("\n");

    let mut sent = 0u32;
    let rec_base = (BOOT_HDR_ADDR + 16) as *const u32;
    for i in 0..rec_count {
        let lo = unsafe { read_volatile(rec_base.add((i * 2) as usize)) };
        let hi = unsafe { read_volatile(rec_base.add((i * 2 + 1) as usize)) };
        let rec = (u64::from(hi) << 32) | u64::from(lo);
        if (rec >> 62) == 0 {
            continue;
        }
        pl_send_boot_record(rec);
        sent += 1;
        if (sent & 0xFF) == 0 {
            host_display(3, sent);
        }
    }
    host_display(3, sent);
    uart_puts("Booted! Status = 0x");
    uart_put_hex(pl_status());
    uart_puts("\n");

    // Main service loop: serve OBJEKT backing-store requests & forward UART keys
    let mut served = 0u32;
    loop {
        if let Some(ref mut st) = store {
            let sb = st.superblock();
            host_display(4, sb.generation);
            host_display(5, sb.log_head);
        }
        if let Some(req) = mb_request() {
            let reply = if let Some(ref mut st) = store {
                st.request(req)
            } else {
                Reply {
                    status: status::SERVICE_ERROR,
                    ..Reply::default()
                }
            };
            mb_respond(&reply);
            served = served.wrapping_add(1);
            host_display(6, served);
            host_display(7, (u32::from(req.op) << 28) | ((req.reference as u32) & 0x0FFF_FFFF));
        }
        // Simple UART -> keyboard injection for quick interactive tests
        if let Some(ch) = uart_try_getc() {
            hid_send_key(ch, true);
            hid_send_key(ch, false);
        }
    }
}
