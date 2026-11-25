//! M0 bring-up: advertise as "noli" over BLE using Nordic's SoftDevice
//! Controller (nrf-sdc), and blink the green LED (P1.24, active low).
#![no_std]
#![no_main]

use bt_hci::cmd::SyncCmd;
use bt_hci::cmd::le::{LeSetAdvData, LeSetAdvEnable, LeSetAdvParams};
use bt_hci::param::{AddrKind, AdvChannelMap, AdvFilterPolicy, AdvKind, BdAddr, Duration as HciDuration};
use defmt::{info, unwrap};
use defmt_rtt as _;
use embassy_executor::Spawner;
use embassy_nrf::gpio::{Level, Output, OutputDrive};
use embassy_nrf::mode::Blocking;
use embassy_nrf::{bind_interrupts, cracen, pac};
use embassy_time::Timer;
use noli_pendant::board;
use nrf_sdc::mpsl::MultiprotocolServiceLayer;
use nrf_sdc::vendor::ZephyrWriteBdAddr;
use nrf_sdc::{self as sdc, mpsl};
use panic_probe as _;
use static_cell::StaticCell;

bind_interrupts!(struct Irqs {
    SWI00 => mpsl::LowPrioInterruptHandler;
    CLOCK_POWER => mpsl::ClockInterruptHandler;
    RADIO_0 => mpsl::HighPrioInterruptHandler;
    TIMER10 => mpsl::HighPrioInterruptHandler;
    GRTC_3 => mpsl::HighPrioInterruptHandler;
});

/// Static random address derived from the factory DEVICEADDR.
fn bd_addr() -> BdAddr {
    let ficr = pac::FICR;
    let addr = u64::from(ficr.deviceaddr(1).read()) << 32 | u64::from(ficr.deviceaddr(0).read());
    let addr = addr | 0x0000_c000_0000_0000;
    BdAddr::new(unwrap!(addr.to_le_bytes()[..6].try_into()))
}

#[embassy_executor::task]
async fn mpsl_task(mpsl: &'static MultiprotocolServiceLayer<'static>) -> ! {
    mpsl.run().await
}

#[embassy_executor::main]
async fn main(spawner: Spawner) {
    let p = board::init();

    let mpsl_p = mpsl::Peripherals::new(
        p.GRTC_CH7, p.GRTC_CH8, p.GRTC_CH9, p.GRTC_CH10, p.GRTC_CH11,
        p.TIMER10, p.TIMER20, p.TEMP, p.PPI10_CH0, p.PPI20_CH1, p.PPIB11_CH0, p.PPIB21_CH0,
    );
    let lfclk_cfg = mpsl::raw::mpsl_clock_lfclk_cfg_t {
        source: mpsl::raw::MPSL_CLOCK_LF_SRC_XTAL as u8,
        rc_ctiv: 0,
        rc_temp_ctiv: 0,
        accuracy_ppm: 20, // LFXO on this board is 20 ppm
        skip_wait_lfclk_started: false,
    };
    static MPSL: StaticCell<MultiprotocolServiceLayer> = StaticCell::new();
    let mpsl = MPSL.init(unwrap!(MultiprotocolServiceLayer::new(mpsl_p, Irqs, lfclk_cfg)));
    spawner.spawn(unwrap!(mpsl_task(&*mpsl)));

    let sdc_p = sdc::Peripherals::new(
        p.PPI00_CH1, p.PPI00_CH3, p.PPI10_CH1, p.PPI10_CH2, p.PPI10_CH3, p.PPI10_CH4, p.PPI10_CH5,
        p.PPI10_CH6, p.PPI10_CH7, p.PPI10_CH8, p.PPI10_CH9, p.PPI10_CH10, p.PPI10_CH11, p.PPIB00_CH1,
        p.PPIB00_CH2, p.PPIB00_CH3, p.PPIB10_CH1, p.PPIB10_CH2, p.PPIB10_CH3,
    );
    let mut rng: cracen::Cracen<'static, Blocking> = cracen::Cracen::new_blocking(p.CRACEN);
    let mut sdc_mem = sdc::Mem::<1024>::new(); // adv-only needs 816 B
    let sdc = unwrap!(sdc::Builder::new().and_then(|b| b.support_adv().build(sdc_p, &mut rng, mpsl, &mut sdc_mem)));

    let addr = bd_addr();
    unwrap!(ZephyrWriteBdAddr::new(addr).exec(&sdc).await);
    unwrap!(
        LeSetAdvParams::new(
            HciDuration::from_millis(100),
            HciDuration::from_millis(100),
            AdvKind::AdvScanInd,
            AddrKind::PUBLIC,
            AddrKind::PUBLIC,
            BdAddr::default(),
            AdvChannelMap::ALL,
            AdvFilterPolicy::default(),
        )
        .exec(&sdc)
        .await
    );
    // Flags (LE General Discoverable, BR/EDR not supported) + Complete Local Name "noli".
    let adv: &[u8] = &[0x02, 0x01, 0x06, 0x05, 0x09, b'n', b'o', b'l', b'i'];
    let mut data = [0u8; 31];
    data[..adv.len()].copy_from_slice(adv);
    unwrap!(LeSetAdvData::new(adv.len() as u8, data).exec(&sdc).await);
    unwrap!(LeSetAdvEnable::new(true).exec(&sdc).await);
    info!("noli: advertising as 'noli' addr={:?}", addr);

    let mut led = Output::new(p.P1_24, Level::High, OutputDrive::Standard);
    loop {
        led.toggle();
        Timer::after_millis(300).await;
    }
}
