//! XIAO nRF54LM20A (V1.0) board bring-up.

use embassy_nrf::config::{self, ClockSpeed, HfclkSource, LfclkSource};
use embassy_nrf::pac;

/// Number of GRTC compare channels on nRF54LM20A.
const GRTC_CC_COUNT: usize = 12;
/// Application (secure) domain index for GRTC INTEN/SYSCOUNTER registers.
const GRTC_DOMAIN_APP_S: usize = 2;

/// The GRTC lives in the always-on domain and keeps its configuration across
/// a system reset. A previous image (e.g. the Zephyr build, which uses
/// CC[6]) can leave a compare interrupt enabled with its event set; the
/// embassy time driver only services its own channel, so that leftover
/// interrupt would fire forever and starve the executor.
///
/// Must run before `embassy_nrf::init`.
pub fn reset_retained_grtc() {
    let grtc = pac::GRTC;
    grtc.intenclr(GRTC_DOMAIN_APP_S).write(|w| w.0 = 0xFFFF_FFFF);
    (0..GRTC_CC_COUNT).for_each(|n| grtc.events_compare(n).write_value(0));
}

/// Clock configuration for this board: both crystals are populated
/// (32 MHz HFXO, 32.768 kHz LFXO), and the CPU runs at 128 MHz.
pub fn clock_config() -> config::Config {
    let mut cfg = config::Config::default();
    cfg.clock_speed = ClockSpeed::CK128;
    cfg.hfclk_source = HfclkSource::ExternalXtal;
    cfg.lfclk_source = LfclkSource::ExternalXtal;
    cfg
}

/// Reset retained state, then initialise embassy-nrf with the board clocks.
pub fn init() -> embassy_nrf::Peripherals {
    reset_retained_grtc();
    embassy_nrf::init(clock_config())
}
