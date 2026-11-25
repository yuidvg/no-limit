//! M0 bring-up: blink the red user LED (P1.22, active low) and log over RTT.
#![no_std]
#![no_main]

use defmt::info;
use defmt_rtt as _;
use embassy_executor::Spawner;
use embassy_nrf::gpio::{Level, Output, OutputDrive};
use embassy_time::Timer;
use noli_pendant::board;
// nrf-mpsl provides the critical-section implementation for the whole crate
// (it must own it once the BLE controller runs).
use nrf_mpsl as _;
use panic_probe as _;

#[embassy_executor::main]
async fn main(_spawner: Spawner) {
    let p = board::init();
    let mut led = Output::new(p.P1_22, Level::High, OutputDrive::Standard);

    let mut tick: u32 = 0;
    loop {
        led.toggle();
        info!("noli: alive {}", tick);
        tick = tick.wrapping_add(1);
        Timer::after_millis(500).await;
    }
}
