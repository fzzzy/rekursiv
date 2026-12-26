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
//!   - Zynq UART0 0xE000_0000: console log + line-based HID protocol:
//!       M <dx> <dy>        relative mouse move (signed integers; steps workstation.sv)
//!       W <x> <y>          absolute warp (home to 0,0 via -640,-480 then step +x,+y)
//!       K <code> <0|1>     key/button event (code 0..255; 130=Red/L, 129=Yellow/M, 128=Blue/R)
//!       D <ms>             delay N milliseconds (keeps servicing OBJEKT store!)
//!       P                  ping -> replies "OK\n"
//!       S                  status -> replies "ST <status> <served> <x> <y>\n"
//!       All other commands reply "OK\n" (or "ERR\n") after completing so host scripts stay synchronized.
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
    "    cpsid if",
    "    ldr sp, =_stack_top",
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
// ARM Global Timer (64-bit, runs at CPU_3x2x = 325 MHz on 650 MHz Arty Z7-20)
const GTIMER_BASE: usize = 0xF8F0_0200;
const GTIMER_TICKS_PER_MS: u64 = 325_000;

// DDR3 memory layout
const BOOT_HDR_ADDR: usize = 0x0200_0000;
const BOOT_MAGIC: u32 = 0x524B_424F; // "RKBO"
const STORE_DDR_BASE: usize = 0x0C00_0000;

const SCREEN_W: i32 = 640;
const SCREEN_H: i32 = 480;

#[inline(always)]
fn reg_read(addr: usize) -> u32 {
    unsafe { read_volatile(addr as *const u32) }
}

#[inline(always)]
fn reg_write(addr: usize, val: u32) {
    unsafe { write_volatile(addr as *mut u32, val) }
}

fn gtimer_init() {
    // Enable ARM Global Timer (bit 0)
    reg_write(GTIMER_BASE + 0x08, 1);
}

fn gtimer_now() -> u64 {
    loop {
        let hi1 = reg_read(GTIMER_BASE + 0x04);
        let lo = reg_read(GTIMER_BASE + 0x00);
        let hi2 = reg_read(GTIMER_BASE + 0x04);
        if hi1 == hi2 {
            return (u64::from(hi1) << 32) | u64::from(lo);
        }
    }
}

// ---------------------------------------------------------------------------
// Zynq PS UART0 (115200 8N1, configured by ps7_init.tcl on Arty Z7)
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

fn hid_mouse_step(dx_step: bool, x_neg: bool, dy_step: bool, y_neg: bool) {
    let mut v = 0u32;
    if dx_step {
        v |= 1 << 0;
    }
    if x_neg {
        v |= 1 << 1;
    }
    if dy_step {
        v |= 1 << 2;
    }
    if y_neg {
        v |= 1 << 3;
    }
    reg_write(PL_BASE + 0x64, v);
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

struct HostState {
    store: Option<Store<RamDisk>>,
    served: u32,
    mouse_x: i32,
    mouse_y: i32,
}

impl HostState {
    fn poll_store(&mut self) {
        if let Some(ref mut st) = self.store {
            let sb = st.superblock();
            host_display(4, sb.generation);
            host_display(5, sb.log_head);
        }
        if let Some(req) = mb_request() {
            let reply = if let Some(ref mut st) = self.store {
                st.request(req)
            } else {
                Reply {
                    status: status::SERVICE_ERROR,
                    ..Reply::default()
                }
            };
            mb_respond(&reply);
            self.served = self.served.wrapping_add(1);
            host_display(6, self.served);
            host_display(
                7,
                (u32::from(req.op) << 28) | ((req.reference as u32) & 0x0FFF_FFFF),
            );
        }
    }

    /// Wait `ms` milliseconds while continuously servicing OBJEKT backing-store requests.
    fn delay_ms(&mut self, ms: u32) {
        let start = gtimer_now();
        let target = u64::from(ms) * GTIMER_TICKS_PER_MS;
        while gtimer_now().wrapping_sub(start) < target {
            self.poll_store();
        }
    }

    /// Step the hardware pointer by (dx, dy), pacing slightly so PL clk_cpu (21 MHz)
    /// sees every step cleanly and keeps serving OBJEKT during long moves.
    fn move_rel(&mut self, dx: i32, dy: i32) {
        let x_neg = dx < 0;
        let y_neg = dy < 0;
        let mut rx = if dx < 0 { -dx } else { dx };
        let mut ry = if dy < 0 { -dy } else { dy };
        while rx > 0 || ry > 0 {
            let sx = rx > 0;
            let sy = ry > 0;
            hid_mouse_step(sx, x_neg, sy, y_neg);
            if sx {
                rx -= 1;
                self.mouse_x = (self.mouse_x + if x_neg { -1 } else { 1 }).clamp(0, SCREEN_W - 1);
            }
            if sy {
                ry -= 1;
                self.mouse_y = (self.mouse_y + if y_neg { -1 } else { 1 }).clamp(0, SCREEN_H - 1);
            }
            // Wait ~1 us (~21 PL cycles) so each AXI write lands on a distinct clk_cpu edge
            let t0 = gtimer_now();
            while gtimer_now().wrapping_sub(t0) < 325 {
                self.poll_store();
            }
        }
    }

    /// Warp reliably to absolute (x, y) by homing to (0,0) first, then stepping to (x,y).
    /// This stays accurate even if Smalltalk itself moved the cursor via Primitive 91!
    fn warp_abs(&mut self, x: i32, y: i32) {
        let tx = x.clamp(0, SCREEN_W - 1);
        let ty = y.clamp(0, SCREEN_H - 1);
        // Slam to top-left (0, 0) cleanly against workstation.sv's 0-clamp
        let mut rem = SCREEN_W;
        while rem > 0 {
            hid_mouse_step(true, true, rem <= SCREEN_H, true);
            rem -= 1;
            let t0 = gtimer_now();
            while gtimer_now().wrapping_sub(t0) < 325 {
                self.poll_store();
            }
        }
        self.mouse_x = 0;
        self.mouse_y = 0;
        self.move_rel(tx, ty);
    }
    /// Capture the 640x480 1-bit framebuffer from display_fb via ps_bridge
    /// (0x068 = FB_ADDR, 0x06C = FB_DATA, 0x070 = CURSOR_XY, 0x074 = DISPLAY_INFO),
    /// PackBits-compress it into a temporary DDR3 scratch buffer, and stream it
    /// over UART as:
    ///   SNAP <w_hex> <h_hex> <cx_hex> <cy_hex> <rle_len_hex>\n
    ///   <rle_len raw bytes>
    ///   OK\n
    /// Keeps polling OBJEKT backing-store requests throughout!
    fn send_snap(&mut self) {
        let info = reg_read(PL_BASE + 0x74);
        let visible = (info >> 31) != 0;
        let w = (info & 0x7FF) as usize;
        let h = ((info >> 11) & 0x7FF) as usize;
        let visible_stride = ((info >> 22) & 0x3F) as usize;
        let packed_stride = (w + 31) / 32;
        if !visible || w == 0 || h == 0 || w > 640 || h > 480 || visible_stride < packed_stride || visible_stride > 20 {
            uart_puts("ERR no visible frame\n");
            return;
        }
        let cxy = reg_read(PL_BASE + 0x70);
        let cx = cxy & 0x7FF;
        let cy = (cxy >> 16) & 0x7FF;

        let total_words = h * packed_stride;
        let total_bytes = total_words * 4;

        // Scratch buffers in DDR3 (0x0300_0000 raw, 0x0302_0000 PackBits RLE)
        let raw_buf = 0x0300_0000 as *mut u8;
        let rle_buf = 0x0302_0000 as *mut u8;

        // 1. Read framebuffer row-by-row using the published visible_stride so
        //    padded rows (visible_stride > ceil(w / 32)) are unpacked cleanly.
        let mut dst_word = 0usize;
        for y in 0..h {
            if (y & 0x3) == 0 {
                self.poll_store();
            }
            if visible_stride != packed_stride || y == 0 {
                reg_write(PL_BASE + 0x68, (y * visible_stride) as u32);
            }
            for _ in 0..packed_stride {
                let word = reg_read(PL_BASE + 0x6C);
                // Big-endian bytes so MSB of byte 0 is pixel 0
                unsafe {
                    raw_buf.add(dst_word * 4 + 0).write((word >> 24) as u8);
                    raw_buf.add(dst_word * 4 + 1).write((word >> 16) as u8);
                    raw_buf.add(dst_word * 4 + 2).write((word >> 8) as u8);
                    raw_buf.add(dst_word * 4 + 3).write(word as u8);
                }
                dst_word += 1;
            }
        }

        // 2. PackBits RLE encode:
        //    header 0..=127  -> copy (header + 1) literal bytes
        //    header 128..=255 -> repeat next byte (257 - header) times (2..=129)
        let mut out_len = 0usize;
        let mut idx = 0usize;
        while idx < total_bytes {
            let b0 = unsafe { raw_buf.add(idx).read() };
            let mut run = 1usize;
            while idx + run < total_bytes && run < 129 && unsafe { raw_buf.add(idx + run).read() } == b0 {
                run += 1;
            }
            if run >= 3 {
                unsafe {
                    rle_buf.add(out_len).write((257 - run) as u8);
                    rle_buf.add(out_len + 1).write(b0);
                }
                out_len += 2;
                idx += run;
            } else {
                let lit_start = idx;
                let mut lit_len = 0usize;
                while idx < total_bytes && lit_len < 128 {
                    let cur = unsafe { raw_buf.add(idx).read() };
                    if idx + 2 < total_bytes
                        && unsafe { raw_buf.add(idx + 1).read() } == cur
                        && unsafe { raw_buf.add(idx + 2).read() } == cur
                    {
                        break;
                    }
                    idx += 1;
                    lit_len += 1;
                }
                unsafe {
                    rle_buf.add(out_len).write((lit_len - 1) as u8);
                    core::ptr::copy_nonoverlapping(raw_buf.add(lit_start), rle_buf.add(out_len + 1), lit_len);
                }
                out_len += 1 + lit_len;
            }
        }

        // 3. Stream header + RLE payload over UART while continuing to poll OBJEKT store!
        uart_puts("SNAP ");
        uart_put_hex(w as u32);
        uart_puts(" ");
        uart_put_hex(h as u32);
        uart_puts(" ");
        uart_put_hex(cx);
        uart_puts(" ");
        uart_put_hex(cy);
        uart_puts(" ");
        uart_put_hex(out_len as u32);
        uart_puts("\n");

        for i in 0..out_len {
            while (reg_read(UART_SR) & UART_SR_TXFULL) != 0 {
                self.poll_store();
            }
            let b = unsafe { rle_buf.add(i).read() };
            reg_write(UART_FIFO, u32::from(b));
        }
        while (reg_read(UART_SR) & UART_SR_TXFULL) != 0 {
            self.poll_store();
        }
        uart_puts("OK\n");
    }
}


fn parse_i32(tok: &[u8]) -> Option<i32> {
    if tok.is_empty() {
        return None;
    }
    let (neg, digits) = if tok[0] == b'-' {
        (true, &tok[1..])
    } else if tok[0] == b'+' {
        (false, &tok[1..])
    } else {
        (false, tok)
    };
    if digits.is_empty() {
        return None;
    }
    let mut acc: i32 = 0;
    for &b in digits {
        if !b.is_ascii_digit() {
            return None;
        }
        acc = acc.checked_mul(10)?.checked_add((b - b'0') as i32)?;
    }
    Some(if neg { -acc } else { acc })
}

fn handle_uart_line(state: &mut HostState, line: &[u8]) {
    // Split up to 4 whitespace-separated tokens
    let mut toks: [&[u8]; 4] = [&[]; 4];
    let mut ntok = 0usize;
    let mut i = 0usize;
    while i < line.len() && ntok < 4 {
        while i < line.len() && (line[i] == b' ' || line[i] == b'\t') {
            i += 1;
        }
        if i >= line.len() {
            break;
        }
        let start = i;
        while i < line.len() && line[i] != b' ' && line[i] != b'\t' {
            i += 1;
        }
        toks[ntok] = &line[start..i];
        ntok += 1;
    }
    if ntok == 0 {
        return;
    }

    match toks[0] {
        b"P" => {
            uart_puts("OK\n");
        }
        b"S" => {
            let cxy = reg_read(PL_BASE + 0x70);
            uart_puts("ST ");
            uart_put_hex(pl_status());
            uart_puts(" ");
            uart_put_hex(state.served);
            uart_puts(" ");
            uart_put_hex(cxy & 0x7FF);
            uart_puts(" ");
            uart_put_hex((cxy >> 16) & 0x7FF);
            uart_puts("\n");
        }
        b"F" => {
            state.send_snap();
        }
        b"C" => {
            uart_puts("PERF");
            for i in 0..8 {
                uart_puts(" ");
                uart_put_hex(reg_read(PL_BASE + 0xF0 + 4 * i));
            }
            uart_puts("\n");
        }
        b"M" if ntok >= 3 => {
            if let (Some(dx), Some(dy)) = (parse_i32(toks[1]), parse_i32(toks[2])) {
                state.move_rel(dx, dy);
                uart_puts("OK\n");
            } else {
                uart_puts("ERR bad M args\n");
            }
        }
        b"W" if ntok >= 3 => {
            if let (Some(x), Some(y)) = (parse_i32(toks[1]), parse_i32(toks[2])) {
                state.warp_abs(x, y);
                uart_puts("OK\n");
            } else {
                uart_puts("ERR bad W args\n");
            }
        }
        b"K" if ntok >= 3 => {
            if let (Some(code), Some(down)) = (parse_i32(toks[1]), parse_i32(toks[2])) {
                if (0..=255).contains(&code) {
                    hid_send_key(code as u8, down != 0);
                    uart_puts("OK\n");
                } else {
                    uart_puts("ERR bad key code\n");
                }
            } else {
                uart_puts("ERR bad K args\n");
            }
        }
        b"D" if ntok >= 2 => {
            if let Some(ms) = parse_i32(toks[1]) {
                if ms > 0 {
                    state.delay_ms(ms as u32);
                }
                uart_puts("OK\n");
            } else {
                uart_puts("ERR bad D arg\n");
            }
        }
        _ => {
            uart_puts("ERR unknown cmd\n");
        }
    }
}

#[no_mangle]
pub extern "C" fn main() -> ! {
    gtimer_init();
    uart_puts("\r\n=== Rekursiv Arty Z7-20 PS7 Host ===\r\n");
    let magic = reg_read(PL_BASE + 0x14);
    let build = reg_read(PL_BASE + 0x0C);
    uart_puts("PL MAGIC = 0x");
    uart_put_hex(magic);
    uart_puts("  BUILD = 0x");
    uart_put_hex(build);
    uart_puts("\r\n");

    host_display(0, 0x524B_5A37); // "RKZ7"
    host_display(1, build);

    let hdr_magic = reg_read(BOOT_HDR_ADDR);
    let rec_count = reg_read(BOOT_HDR_ADDR + 4);
    let store_sectors = reg_read(BOOT_HDR_ADDR + 8);
    host_display(2, store_sectors);

    if hdr_magic != BOOT_MAGIC {
        uart_puts("No RKBO boot header\r\n");
        host_display(0, 0xE000_0001);
        loop {}
    }

    let mut state = HostState {
        store: None,
        served: 0,
        mouse_x: 0,
        mouse_y: 0,
    };

    let boot_machine = |state: &mut HostState| {
        // Hold Rekursiv in soft reset (clears start_q, pending mailbox, and BTN0 reboot_req)
        pl_set_reset(true);
        for _ in 0..1024 {
            core::hint::spin_loop();
        }

        state.store = if store_sectors > 0 {
            let disk = RamDisk {
                base: STORE_DDR_BASE,
                sectors: store_sectors,
            };
            match Store::open(disk) {
                Ok(s) => {
                    uart_puts("Opened DDR3 REKURSIV.IMG store\r\n");
                    Some(s)
                }
                Err(e) => {
                    uart_puts("Store::open failed: 0x");
                    uart_put_hex(e as u32);
                    uart_puts("\r\n");
                    host_display(0, 0xE300_0000 | (e as u32));
                    None
                }
            }
        } else {
            None
        };
        state.served = 0;
        state.mouse_x = 0;
        state.mouse_y = 0;
        host_display(0, 0x524B_5A37);
        host_display(6, 0);
        host_display(7, 0);

        pl_set_reset(false);
        while (pl_status() & 1) == 0 {}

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
        uart_puts("READY\n");
    };

    boot_machine(&mut state);

    let mut line_buf = [0u8; 64];
    let mut line_len = 0usize;

    loop {
        // BTN0 latched a reboot request in ps_bridge (bit 6): cleanly reset and replay boot stream
        if (pl_status() & (1 << 6)) != 0 {
            uart_puts("BTN0 reboot requested; replaying boot stream...\r\n");
            line_len = 0;
            while uart_try_getc().is_some() {}
            boot_machine(&mut state);
            continue;
        }
        state.poll_store();
        while let Some(ch) = uart_try_getc() {
            if ch == b'\n' || ch == b'\r' {
                if line_len > 0 {
                    handle_uart_line(&mut state, &line_buf[..line_len]);
                    line_len = 0;
                }
            } else if line_len < line_buf.len() {
                line_buf[line_len] = ch;
                line_len += 1;
            }
        }
    }
}
