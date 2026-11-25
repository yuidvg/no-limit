//! Minimal PDM20 driver for nRF54LM20A (embassy-nrf 0.11 has no nRF54L PDM).
//!
//! 16 kHz mono, 16-bit: PCLK32M / 25 = 1.28 MHz PDM clock, decimation 80.
//! EasyDMA is double-buffered by hardware: SAMPLE.PTR is latched on START and
//! again each time a buffer fills, so the next pointer must be written after
//! every STARTED event.

use core::future::poll_fn;
use core::sync::atomic::{Ordering, compiler_fence};
use core::task::Poll;

use embassy_nrf::interrupt::typelevel::{self, Interrupt as _};
use embassy_nrf::{Peri, interrupt};
use embassy_sync::waitqueue::AtomicWaker;
use embassy_nrf::gpio::{Input, Level, Output, OutputDrive, Pin, Pull};
use embassy_nrf::pac;
use embassy_nrf::pac::pdm::vals;

pub const SAMPLE_RATE: u32 = 16_000;
const PRESCALER: u8 = 25; // 32 MHz / 25 = 1.28 MHz
const RATIO: vals::Ratio = vals::Ratio::Ratio80; // 1.28 MHz / 80 = 16 kHz

pub struct Pdm<'d> {
    _clk: Output<'d>,
    _din: Input<'d>,
}

fn regs() -> pac::pdm::Pdm {
    pac::PDM20
}

impl<'d> Pdm<'d> {
    pub fn new(clk: Peri<'d, impl Pin>, din: Peri<'d, impl Pin>, edge: vals::Edge) -> Self {
        let r = regs();
        r.psel().clk().write_value(clk.psel_bits());
        r.psel().din().write_value(din.psel_bits());
        let clk = Output::new(clk, Level::Low, OutputDrive::Standard);
        let din = Input::new(din, Pull::None);

        apply_clock();
        r.mode().write(|w| {
            w.set_operation(vals::Operation::Mono);
            w.set_edge(edge);
        });
        // +20 dB (max). At the default 0 dB a quiet room sits at ~1.5 LSB rms,
        // so 16-bit rounding would eat the noise floor and soft speech.
        r.gainl().write(|w| w.set_gainl(vals::Gain::MaxGain));
        r.gainr().write(|w| w.set_gainr(vals::Gain::MaxGain));
        r.inten().write(|w| w.0 = 0);
        r.enable().write(|w| w.set_enable(true));
        defmt::debug!(
            "pdm: clksel {=u32:#x} prescaler {=u32} ratio {=u32} mode {=u32:#x} psel clk {=u32:#x} din {=u32:#x}",
            r.clkselect().read().0,
            r.prescaler().read().0,
            r.ratio().read().0,
            r.mode().read().0,
            r.psel().clk().read().0,
            r.psel().din().read().0
        );
        Self { _clk: clk, _din: din }
    }

    /// Fill `buf` in chunks of `chunk` samples. `spare` (>= `chunk`) absorbs
    /// the samples that arrive between the last chunk filling and STOP taking
    /// effect. `on_chunk(i, samples)` runs after chunk `i` is complete.
    pub fn record(&mut self, buf: &mut [i16], chunk: usize, spare: &mut [i16], mut on_chunk: impl FnMut(usize, &[i16])) {
        let r = regs();
        assert!(buf.len() % chunk == 0 && spare.len() >= chunk && chunk * 2 <= u16::MAX as usize);
        let n = buf.len() / chunk;
        let base = buf.as_mut_ptr() as u32;
        let spare = spare.as_mut_ptr() as u32;
        let ptr = |i: usize| if i < n { base + (i * chunk * 2) as u32 } else { spare };

        r.sample().maxcnt().write(|w| w.set_buffsize((chunk * 2) as u16));
        r.sample().ptr().write_value(ptr(0));
        [r.events_started(), r.events_end(), r.events_stopped()]
            .iter()
            .for_each(|e| e.write_value(0));
        // nRF54LM20A: after a STOP the PDM restarts at the minimum divisor
        // (PCLK32M/4, i.e. 100 kHz output at RATIO 80) unless the clock is
        // reprogrammed, even though PRESCALER still reads back the old value.
        apply_clock();
        r.tasks_start().write_value(1);

        (0..n).for_each(|i| {
            // STARTED: chunk i is being filled, queue i+1 (or the spare).
            wait(r.events_started());
            r.sample().ptr().write_value(ptr(i + 1));
            // END: chunk i is complete.
            wait(r.events_end());
            compiler_fence(Ordering::SeqCst);
            on_chunk(i, &buf[i * chunk..(i + 1) * chunk]);
        });

        r.tasks_stop().write_value(1);
        wait(r.events_stopped());
    }
}

impl Pdm<'_> {
    /// Capture forever. `first` and every value returned by `next` are DMA
    /// targets of `bytes` bytes (4-byte aligned, valid until the matching
    /// `done`). `next` is called as soon as a buffer starts filling and must
    /// return the buffer after it; `done` is called when a buffer is full.
    /// Requires `bind_interrupts!(PDM20 => pdm::InterruptHandler)`.
    pub async fn stream(&mut self, bytes: u16, first: u32, mut next: impl FnMut() -> u32, mut done: impl FnMut()) -> ! {
        let r = regs();
        r.sample().maxcnt().write(|w| w.set_buffsize(bytes));
        r.sample().ptr().write_value(first);
        [r.events_started(), r.events_end(), r.events_stopped()]
            .iter()
            .for_each(|e| e.write_value(0));
        apply_clock(); // see `record`
        typelevel::PDM20::unpend();
        unsafe { typelevel::PDM20::enable() };
        r.tasks_start().write_value(1);
        loop {
            wait_irq(Ev::Started).await;
            r.sample().ptr().write_value(next());
            wait_irq(Ev::End).await;
            compiler_fence(Ordering::SeqCst);
            done();
        }
    }
}

static WAKER: AtomicWaker = AtomicWaker::new();

pub struct InterruptHandler;

impl typelevel::Handler<typelevel::PDM20> for InterruptHandler {
    unsafe fn on_interrupt() {
        // Mask what fired; the waiting future clears the event and re-arms.
        regs().intenclr().write(|w| {
            w.set_started(true);
            w.set_end(true);
        });
        WAKER.wake();
    }
}

#[derive(Clone, Copy)]
enum Ev {
    Started,
    End,
}

async fn wait_irq(ev: Ev) {
    let r = regs();
    let reg = match ev {
        Ev::Started => r.events_started(),
        Ev::End => r.events_end(),
    };
    poll_fn(|cx| {
        WAKER.register(cx.waker());
        if reg.read() != 0 {
            reg.write_value(0);
            Poll::Ready(())
        } else {
            r.intenset().write(|w| match ev {
                Ev::Started => w.set_started(true),
                Ev::End => w.set_end(true),
            });
            Poll::Pending
        }
    })
    .await
}

/// Interrupt priority for PDM20. Must not be 0 (reserved for MPSL).
pub fn set_priority(prio: interrupt::Priority) {
    typelevel::PDM20::set_priority(prio);
}

impl Drop for Pdm<'_> {
    fn drop(&mut self) {
        regs().enable().write(|w| w.set_enable(false));
    }
}

fn apply_clock() {
    let r = regs();
    r.clkselect().write(|w| w.set_src(vals::Src::Pclk32m));
    r.prescaler().write(|w| w.set_divisor(PRESCALER));
    r.ratio().write(|w| w.set_ratio(RATIO));
}

fn wait(event: pac::common::Reg<u32, pac::common::RW>) {
    while event.read() == 0 {}
    event.write_value(0);
}

