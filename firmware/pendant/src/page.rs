//! Log pages (v2.md §6.5) held in a RAM ring until the phone ACKs them.
//!
//! Page (4096 B, little-endian):
//!
//! | off | size | field |
//! |----:|-----:|-------|
//! | 0   | 4 | magic `"NOLI"` |
//! | 4   | 1 | format_version (1) |
//! | 5   | 1 | flags (0) |
//! | 6   | 2 | payload_len |
//! | 8   | 4 | boot_id |
//! | 12  | 4 | seq (per boot, from 0) |
//! | 16  | 8 | t0: samples since capture start (16 kHz) |
//! | 24  | 4 | crc32 (IEEE) over header + payload, this field taken as 0 |
//! | 28  | 4 | reserved |
//! | 32  | … | payload: TLV `[type:u8][rsv:u8][len:u16][value]` |
//!
//! Until Opus lands, every page carries one `PCM` TLV (s16le, 16 kHz mono)
//! that PDM DMA writes in place, so a page is exactly one DMA buffer.

use core::cell::{Cell, UnsafeCell};
use core::sync::atomic::{AtomicU32, Ordering};

use embassy_sync::blocking_mutex::Mutex;
use embassy_sync::blocking_mutex::raw::CriticalSectionRawMutex;
use embassy_sync::signal::Signal;

pub const PAGE: usize = 4096;
pub const HEADER: usize = 32;
pub const TLV_HEADER: usize = 4;
pub const PCM_OFFSET: usize = HEADER + TLV_HEADER;
pub const PCM_BYTES: usize = PAGE - PCM_OFFSET; // 4060
pub const PCM_SAMPLES: u32 = (PCM_BYTES / 2) as u32; // 2030 = 126.9 ms
pub const FORMAT_VERSION: u8 = 1;
pub const TLV_PCM_S16LE_16K: u8 = 0x10;

/// RAM ring: ~3 s of PCM. Becomes the SPI NOR log in M4.
pub const SLOTS: usize = 24;

#[repr(C, align(4))]
struct Pages(UnsafeCell<[[u8; PAGE]; SLOTS]>);
// Access is coordinated through `Ring` (a slot is written only while it is
// outside [tail, committed) and read only while inside it).
unsafe impl Sync for Pages {}

static PAGES: Pages = Pages(UnsafeCell::new([[0; PAGE]; SLOTS]));

#[derive(Clone, Copy, Default, defmt::Format)]
pub struct State {
    /// Oldest page not yet ACKed by the phone.
    pub tail: u32,
    /// Pages `[tail, committed)` are complete and sendable.
    pub committed: u32,
    /// Pages overwritten before they were ACKed.
    pub dropped: u32,
}

pub struct Ring {
    state: Mutex<CriticalSectionRawMutex, Cell<State>>,
    /// Raised when a page is committed or ACKed.
    pub changed: Signal<CriticalSectionRawMutex, ()>,
    boot_id: AtomicU32,
}

pub static RING: Ring = Ring {
    state: Mutex::new(Cell::new(State { tail: 0, committed: 0, dropped: 0 })),
    changed: Signal::new(),
    boot_id: AtomicU32::new(0),
};

fn slot_ptr(seq: u32) -> *mut u8 {
    unsafe { (*PAGES.0.get())[seq as usize % SLOTS].as_mut_ptr() }
}

impl Ring {
    pub fn init(&self, boot_id: u32) {
        self.boot_id.store(boot_id, Ordering::Relaxed);
    }

    pub fn boot_id(&self) -> u32 {
        self.boot_id.load(Ordering::Relaxed)
    }

    pub fn state(&self) -> State {
        self.state.lock(|s| s.get())
    }

    /// Claim the slot for `seq` as a DMA target, overwriting the oldest
    /// unACKed pages if needed. Returns the address the PCM goes to.
    ///
    /// `seq` reuses the slot of page `seq - SLOTS`, so everything up to that
    /// page is given up (page `seq - 1` is still filling and not sendable).
    pub fn claim(&self, seq: u32) -> u32 {
        self.state.lock(|s| {
            let mut st = s.get();
            let min_tail = (seq + 1).saturating_sub(SLOTS as u32);
            if st.tail < min_tail {
                st.dropped += min_tail - st.tail;
                st.tail = min_tail;
            }
            s.set(st);
        });
        slot_ptr(seq) as u32 + PCM_OFFSET as u32
    }

    /// Finish page `seq` (its PCM is in place): write header + CRC, publish.
    pub fn commit(&self, seq: u32) {
        let page = unsafe { core::slice::from_raw_parts_mut(slot_ptr(seq), PAGE) };
        let t0 = u64::from(seq) * u64::from(PCM_SAMPLES);
        let payload_len = (TLV_HEADER + PCM_BYTES) as u16;
        page[0..4].copy_from_slice(b"NOLI");
        page[4] = FORMAT_VERSION;
        page[5] = 0;
        page[6..8].copy_from_slice(&payload_len.to_le_bytes());
        page[8..12].copy_from_slice(&self.boot_id().to_le_bytes());
        page[12..16].copy_from_slice(&seq.to_le_bytes());
        page[16..24].copy_from_slice(&t0.to_le_bytes());
        page[24..32].fill(0);
        page[32] = TLV_PCM_S16LE_16K;
        page[33] = 0;
        page[34..36].copy_from_slice(&(PCM_BYTES as u16).to_le_bytes());
        let crc = crc32(&page[..HEADER + payload_len as usize]);
        page[24..28].copy_from_slice(&crc.to_le_bytes());
        self.state.lock(|s| {
            let mut st = s.get();
            st.committed = seq + 1;
            s.set(st);
        });
        self.changed.signal(());
    }

    /// The phone has persisted everything up to and including `seq`.
    pub fn ack(&self, boot_id: u32, seq: u32) -> State {
        let st = self.state.lock(|s| {
            let mut st = s.get();
            if boot_id == self.boot_id() {
                st.tail = st.tail.max((seq + 1).min(st.committed));
            }
            s.set(st);
            st
        });
        self.changed.signal(());
        st
    }

    /// Copy `out.len()` bytes of page `seq` from `offset`. `false` if the
    /// page is not (or no longer) sendable, in which case `out` is garbage.
    pub fn read(&self, seq: u32, offset: usize, out: &mut [u8]) -> bool {
        let live = |st: State| st.tail <= seq && seq < st.committed;
        if !live(self.state()) {
            return false;
        }
        let src = unsafe { core::slice::from_raw_parts(slot_ptr(seq).add(offset), out.len()) };
        out.copy_from_slice(src);
        // Re-check: the mic may have reclaimed the slot while we copied.
        live(self.state())
    }
}

/// CRC-32/IEEE (zlib, Python `zlib.crc32`).
pub fn crc32(data: &[u8]) -> u32 {
    !data.iter().fold(!0u32, |crc, &b| {
        (0..8).fold(crc ^ u32::from(b), |c, _| if c & 1 != 0 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 })
    })
}
