//! M1 mic bring-up: power the mic via nPM1300 LDO1, record 8 s of 16 kHz mono
//! PCM from PDM20 into RAM, log per-chunk levels, then park.
//!
//! The recording stays in `AUDIO` (see `nm`) so the host can pull it with
//! `probe-rs read` and turn it into a WAV (`tools/dump-audio.sh`).
#![no_std]
#![no_main]

use core::ptr::addr_of_mut;

use defmt::{error, info};
use defmt_rtt as _;
use embassy_executor::Spawner;
use embassy_nrf::gpio::{Level, Output, OutputDrive};
use embassy_nrf::pac::pdm::vals::Edge;
use embassy_time::Timer;
use noli_pendant::{board, pdm, pmic};
use nrf_mpsl as _;
use panic_probe as _;

const SECONDS: usize = 8;
const CHUNK: usize = pdm::SAMPLE_RATE as usize / 2; // 0.5 s
const SAMPLES: usize = pdm::SAMPLE_RATE as usize * SECONDS;

#[unsafe(no_mangle)]
static mut AUDIO: [i16; SAMPLES] = [0; SAMPLES];
static mut SPARE: [i16; CHUNK] = [0; CHUNK];
/// Written last, so the host can tell a finished recording: "DONE" + sample count.
#[unsafe(no_mangle)]
static mut AUDIO_DONE: [u32; 2] = [0; 2];

#[embassy_executor::main]
async fn main(_spawner: Spawner) {
    let p = board::init();
    let mut led = Output::new(p.P1_23, Level::High, OutputDrive::Standard); // blue

    let mut pmic = pmic::Pmic::new(p.P1_18, p.P1_17);
    match pmic.ldsw_status() {
        Ok(s) => info!("pmic: LDSW status before = {=u8:#04x}", s),
        Err(e) => error!("pmic: no answer ({})", e),
    }
    if let Err(e) = pmic.enable_ldo1(3300) {
        error!("pmic: enable LDO1 failed ({})", e);
    }
    Timer::after_millis(50).await;
    if let Ok(s) = pmic.ldsw_status() {
        info!("pmic: LDSW status after = {=u8:#04x}", s);
    }

    let mut mic = pdm::Pdm::new(p.P1_13, p.P1_14, Edge::LeftFalling);
    // MSM261 needs ~10 ms after clock start; also lets the HPF settle.
    let mut warmup = [0i16; CHUNK / 8];
    let spare = unsafe { &mut *addr_of_mut!(SPARE) };
    mic.record(&mut warmup, CHUNK / 8, spare, |_, _| {});

    info!("rec: {} s @ {} Hz", SECONDS, pdm::SAMPLE_RATE);
    led.set_low();
    let audio = unsafe { &mut *addr_of_mut!(AUDIO) };
    let mut ends = [0u64; SAMPLES / CHUNK];
    mic.record(audio, CHUNK, spare, |i, _| ends[i] = embassy_time::Instant::now().as_micros());
    audio.chunks(CHUNK).zip(ends).enumerate().for_each(|(i, (s, t))| {
        let (min, max) = s.iter().fold((i16::MAX, i16::MIN), |(lo, hi), &x| (lo.min(x), hi.max(x)));
        let mean = s.iter().map(|&x| x as i64).sum::<i64>() / s.len() as i64;
        let rms = isqrt(s.iter().map(|&x| ((x as i64 - mean) * (x as i64 - mean)) as u64).sum::<u64>() / s.len() as u64);
        let last = s.iter().rposition(|&x| x != 0).map_or(0, |n| n + 1);
        info!("chunk {=usize:02} @ {=u64} us: min {} max {} mean {} rms {} filled {}", i, t, min, max, mean, rms, last);
    });
    led.set_high();
    unsafe { *addr_of_mut!(AUDIO_DONE) = [u32::from_le_bytes(*b"DONE"), SAMPLES as u32] };
    info!("rec: done, AUDIO @ {=u32:#010x}, {} bytes", audio.as_ptr() as u32, SAMPLES * 2);

    loop {
        Timer::after_secs(1).await;
    }
}

fn isqrt(n: u64) -> u64 {
    (0..32).rev().fold(0u64, |r, b| {
        let c = r | 1 << b;
        if c * c <= n { c } else { r }
    })
}
