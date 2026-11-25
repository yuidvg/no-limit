//! M2 skeleton: mic → RAM page ring → GATT notify, freed on the phone's ACK
//! (v2.md §6.5, §7). No VAD / Opus / flash yet: pages carry raw PCM.
//!
//! GATT service `6e6f6c69-7632-4000-8000-000000000000`:
//! - `…0001 info`    read/notify, 36 B: see [`info_bytes`]
//! - `…0002 control` write: `01 unix_ms:u64` (TIME), `02 boot_id:u32 seq:u32` (ACK)
//! - `…0003 data`    notify: `[boot_id:u32][seq:u32][offset:u16][flags:u8][page bytes…]`,
//!   flags bit0 = first fragment, bit1 = last fragment of the page
//!
//! All integers little-endian.
#![no_std]
#![no_main]

use defmt::{info, unwrap, warn};
use defmt_rtt as _;
use embassy_executor::Spawner;
use embassy_futures::join::join;
use embassy_futures::select::{Either, select, select3};
use embassy_nrf::gpio::{Level, Output, OutputDrive};
use embassy_nrf::interrupt::Priority;
use embassy_nrf::mode::Blocking;
use embassy_nrf::pac::pdm::vals::Edge;
use embassy_nrf::{bind_interrupts, cracen, pac};
use embassy_time::{Duration, Timer};
use noli_pendant::page::{self, PAGE, RING};
use noli_pendant::{board, pdm, pmic};
use nrf_sdc::mpsl::MultiprotocolServiceLayer;
use nrf_sdc::{self as sdc, mpsl};
use panic_probe as _;
use static_cell::StaticCell;
use trouble_host::prelude::*;

bind_interrupts!(struct Irqs {
    SWI00 => mpsl::LowPrioInterruptHandler;
    CLOCK_POWER => mpsl::ClockInterruptHandler;
    RADIO_0 => mpsl::HighPrioInterruptHandler;
    TIMER10 => mpsl::HighPrioInterruptHandler;
    GRTC_3 => mpsl::HighPrioInterruptHandler;
    PDM20 => pdm::InterruptHandler;
});

const PROTOCOL_VERSION: u8 = 1;
const INFO_LEN: usize = 36;
/// Largest notify payload we ever build (ATT MTU 247 - 3).
const DATA_MAX: usize = 244;
const FRAG_HEADER: usize = 11;
/// Unacked pages in flight before waiting for an ACK (§7 flow control).
const WINDOW: u32 = 16;
/// No ACK progress for this long → resend from `tail` (lost notifies,
/// late subscription).
const RESEND_AFTER: Duration = Duration::from_secs(3);

type Sdc<'d> = nrf_sdc::SoftdeviceController<'d>;
type BleStack<'d> = Stack<'d, Sdc<'d>, DefaultPacketPool>;
type Conn<'v, 's> = GattConnection<'v, 's, DefaultPacketPool>;

const L2CAP_TXQ: u8 = 6;
const L2CAP_RXQ: u8 = 3;

#[gatt_server]
struct Server {
    noli: NoliService,
}

#[gatt_service(uuid = "6e6f6c69-7632-4000-8000-000000000000")]
struct NoliService {
    #[characteristic(uuid = "6e6f6c69-7632-4000-8000-000000000001", read, notify, value = [0; INFO_LEN])]
    info: [u8; INFO_LEN],
    #[characteristic(uuid = "6e6f6c69-7632-4000-8000-000000000002", write, value = [0; 16])]
    control: [u8; 16],
    #[characteristic(uuid = "6e6f6c69-7632-4000-8000-000000000003", notify, value = [0; DATA_MAX])]
    data: [u8; DATA_MAX],
}

fn device_id() -> u64 {
    let ficr = pac::FICR;
    u64::from(ficr.info().deviceid(1).read()) << 32 | u64::from(ficr.info().deviceid(0).read())
}

/// Static random address from the factory DEVICEADDR (top two bits set).
fn address() -> Address {
    let ficr = pac::FICR;
    let addr = u64::from(ficr.deviceaddr(1).read()) << 32 | u64::from(ficr.deviceaddr(0).read());
    let bytes = (addr | 0x0000_c000_0000_0000).to_le_bytes();
    Address::random(unwrap!(bytes[..6].try_into()))
}

/// `info` layout: `ver:u8 state:u8 battery:u8 rsv:u8 boot_id:u32 device_id:u64
/// t:u64 head_seq:u32 tail_seq:u32 dropped_pages:u32`. `t` is the sample count
/// at the end of the last committed page; battery 0xFF = unknown.
fn info_bytes() -> [u8; INFO_LEN] {
    let st = RING.state();
    let t = u64::from(st.committed) * u64::from(page::PCM_SAMPLES);
    let mut b = [0u8; INFO_LEN];
    b[0] = PROTOCOL_VERSION;
    b[1] = 1; // CAPTURE (no VAD yet)
    b[2] = 0xFF;
    b[4..8].copy_from_slice(&RING.boot_id().to_le_bytes());
    b[8..16].copy_from_slice(&device_id().to_le_bytes());
    b[16..24].copy_from_slice(&t.to_le_bytes());
    b[24..28].copy_from_slice(&st.committed.to_le_bytes());
    b[28..32].copy_from_slice(&st.tail.to_le_bytes());
    b[32..36].copy_from_slice(&st.dropped.to_le_bytes());
    b
}

#[embassy_executor::task]
async fn mpsl_task(mpsl: &'static MultiprotocolServiceLayer<'static>) -> ! {
    mpsl.run().await
}

#[embassy_executor::task]
async fn mic_task(mut mic: pdm::Pdm<'static>) -> ! {
    let mut queued = 0u32;
    let mut filled = 0u32;
    let first = RING.claim(0);
    mic.stream(
        page::PCM_BYTES as u16,
        first,
        || {
            queued += 1;
            RING.claim(queued)
        },
        || {
            RING.commit(filled);
            filled += 1;
        },
    )
    .await
}

#[embassy_executor::main]
async fn main(spawner: Spawner) {
    let p = board::init();
    let mut led = Output::new(p.P1_24, Level::High, OutputDrive::Standard); // green

    // Mic power (nPM1300 LDO1) and capture start first: the log runs whether
    // or not a phone is around.
    let mut pmic = pmic::Pmic::new(p.P1_18, p.P1_17);
    if let Err(e) = pmic.enable_ldo1(3300) {
        warn!("pmic: enable LDO1 failed ({})", e);
    }
    Timer::after_millis(20).await;

    let mut rng: cracen::Cracen<'static, Blocking> = cracen::Cracen::new_blocking(p.CRACEN);
    // TODO(M4): persist and increment in flash (§6.5). Random until then.
    RING.init(rng.blocking_next_u32());
    info!("noli: device_id {=u64:#018x} boot_id {=u32:#010x}", device_id(), RING.boot_id());

    pdm::set_priority(Priority::P3);
    let mic = pdm::Pdm::new(p.P1_13, p.P1_14, Edge::LeftFalling);
    spawner.spawn(unwrap!(mic_task(mic)));

    let mpsl_p = mpsl::Peripherals::new(
        p.GRTC_CH7, p.GRTC_CH8, p.GRTC_CH9, p.GRTC_CH10, p.GRTC_CH11,
        p.TIMER10, p.TIMER20, p.TEMP, p.PPI10_CH0, p.PPI20_CH1, p.PPIB11_CH0, p.PPIB21_CH0,
    );
    let lfclk_cfg = mpsl::raw::mpsl_clock_lfclk_cfg_t {
        source: mpsl::raw::MPSL_CLOCK_LF_SRC_XTAL as u8,
        rc_ctiv: 0,
        rc_temp_ctiv: 0,
        accuracy_ppm: 20,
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
    static SDC_MEM: StaticCell<sdc::Mem<4096>> = StaticCell::new();
    let sdc_mem = SDC_MEM.init(sdc::Mem::new());
    let sdc = unwrap!(sdc::Builder::new().and_then(|b| {
        b.support_adv()
            .support_peripheral()
            .support_dle_peripheral()
            .support_le_2m_phy()
            .support_phy_update_peripheral()
            .peripheral_count(1)?
            .buffer_cfg(DefaultPacketPool::MTU as u16, DefaultPacketPool::MTU as u16, L2CAP_TXQ, L2CAP_RXQ)?
            .build(sdc_p, &mut rng, mpsl, sdc_mem)
    }));

    let mut resources: HostResources<DefaultPacketPool, 1, 2> = HostResources::new();
    let stack = trouble_host::new(sdc, &mut resources).set_random_address(address()).build();
    let mut runner = stack.runner();
    let mut peripheral = stack.peripheral();
    let server = unwrap!(Server::new_with_config(GapConfig::Peripheral(PeripheralConfig {
        name: "noli",
        appearance: &appearance::UNKNOWN,
    })));

    join(
        async {
            loop {
                if let Err(e) = runner.run().await {
                    panic!("[ble] runner: {:?}", defmt::Debug2Format(&e));
                }
            }
        },
        async {
            loop {
                led.set_high();
                let conn = match advertise(&mut peripheral, &server).await {
                    Ok(c) => c,
                    Err(e) => panic!("[adv] {:?}", defmt::Debug2Format(&e)),
                };
                led.set_low();
                select3(gatt_events(&server, &conn), sender(&server, &conn, &stack), info_ticker(&server, &conn)).await;
                info!("[ble] session over, advertising again");
            }
        },
    )
    .await;
}

async fn advertise<'v, 's, C: Controller>(
    peripheral: &mut Peripheral<'v, C, DefaultPacketPool>,
    server: &'s Server<'v>,
) -> Result<GattConnection<'v, 's, DefaultPacketPool>, BleHostError<C::Error>> {
    // 128-bit service UUID, little-endian on air.
    let uuid = *b"\x00\x00\x00\x00\x00\x00\x00\x80\x00\x40\x32\x76\x69\x6c\x6f\x6e";
    let mut adv = [0u8; 31];
    let len = AdStructure::encode_slice(
        &[
            AdStructure::Flags(LE_GENERAL_DISCOVERABLE | BR_EDR_NOT_SUPPORTED),
            AdStructure::CompleteServiceUuids128(&[uuid]),
        ],
        &mut adv[..],
    )?;
    let mut scan = [0u8; 31];
    let scan_len = AdStructure::encode_slice(&[AdStructure::CompleteLocalName(b"noli")], &mut scan[..])?;
    let advertiser = peripheral
        .advertise(
            &AdvertisementParameters {
                interval_min: Duration::from_millis(100),
                interval_max: Duration::from_millis(100),
                ..Default::default()
            },
            Advertisement::ConnectableScannableUndirected { adv_data: &adv[..len], scan_data: &scan[..scan_len] },
        )
        .await?;
    info!("[adv] advertising");
    let conn = advertiser.accept().await?.with_attribute_server(server)?;
    info!("[adv] connected");
    Ok(conn)
}

/// Handle reads/writes until disconnect. `control` writes land here.
async fn gatt_events<P: PacketPool>(server: &Server<'_>, conn: &GattConnection<'_, '_, P>) {
    let control = server.noli.control.handle;
    let reason = loop {
        match conn.next().await {
            GattConnectionEvent::Disconnected { reason } => break reason,
            GattConnectionEvent::Gatt { event } => {
                if let GattEvent::Write(w) = &event {
                    if w.handle() == control {
                        w.with_data(|_, data| handle_control(data));
                    }
                }
                match event.accept() {
                    Ok(reply) => reply.send().await,
                    Err(e) => warn!("[gatt] reply: {:?}", e),
                }
            }
            _ => {}
        }
    };
    info!("[gatt] disconnected: {:?}", reason);
}

fn handle_control(data: &[u8]) {
    let u32_at = |i: usize| data.get(i..i + 4).map(|b| u32::from_le_bytes(unwrap!(b.try_into())));
    match data.first() {
        Some(0x01) if data.len() >= 9 => {
            let unix_ms = u64::from_le_bytes(unwrap!(data[1..9].try_into()));
            let t = u64::from(RING.state().committed) * u64::from(page::PCM_SAMPLES);
            // TODO: append an ANCHOR TLV to the log (§6.6).
            info!("[ctl] TIME unix_ms={=u64} at t={=u64}", unix_ms, t);
        }
        Some(0x02) => match (u32_at(1), u32_at(5)) {
            (Some(boot), Some(seq)) => {
                let st = RING.ack(boot, seq);
                info!("[ctl] ACK seq={=u32} → tail={=u32} head={=u32}", seq, st.tail, st.committed);
            }
            _ => warn!("[ctl] short ACK"),
        },
        _ => warn!("[ctl] unknown command {=[u8]:x}", data),
    }
}

/// Push unacked pages, oldest first, up to `WINDOW` ahead of the ACKed tail.
async fn sender(server: &Server<'_>, conn: &Conn<'_, '_>, stack: &BleStack<'_>)
{
    tune_link(conn, stack).await;

    let data = server.noli.data;
    let mut buf = [0u8; DATA_MAX];
    let mut next = RING.state().tail;
    let mut sent = 0u32;
    let since = embassy_time::Instant::now();
    loop {
        let st = RING.state();
        next = next.max(st.tail);
        if next < st.committed && next < st.tail + WINDOW {
            let mut offset = 0;
            while offset < PAGE {
                // Re-read every fragment: iOS exchanges the MTU only after connecting.
                let frag = usize::from(conn.raw().att_mtu()).saturating_sub(3).min(DATA_MAX) - FRAG_HEADER;
                let n = frag.min(PAGE - offset);
                buf[0..4].copy_from_slice(&RING.boot_id().to_le_bytes());
                buf[4..8].copy_from_slice(&next.to_le_bytes());
                buf[8..10].copy_from_slice(&(offset as u16).to_le_bytes());
                buf[10] = u8::from(offset == 0) | u8::from(offset + n == PAGE) << 1;
                if !RING.read(next, offset, &mut buf[FRAG_HEADER..FRAG_HEADER + n]) {
                    break; // overwritten while sending; the phone sees a gap
                }
                if let Err(e) = data.notify_raw(conn, &buf[..FRAG_HEADER + n], false).await {
                    warn!("[tx] notify: {:?}", e);
                    return;
                }
                offset += n;
            }
            next += 1;
            sent += 1;
            if sent % 16 == 0 {
                let secs = since.elapsed().as_millis().max(1) as u32;
                info!("[tx] {} pages, {} B/s, att_mtu {}", sent, sent * PAGE as u32 * 1000 / secs, conn.raw().att_mtu());
            }
        } else {
            match select(RING.changed.wait(), Timer::after(RESEND_AFTER)).await {
                Either::First(()) => {}
                Either::Second(()) => {
                    let st = RING.state();
                    if st.tail < next {
                        info!("[tx] no ACK for {}s, resending from {=u32}", RESEND_AFTER.as_secs(), st.tail);
                        next = st.tail;
                    }
                }
            }
        }
    }
}

/// Ask for 2M PHY, 251-byte LL packets and a short interval. Failures are
/// logged only: the link still works, just slower.
async fn tune_link(conn: &Conn<'_, '_>, stack: &BleStack<'_>)
{
    let raw = conn.raw();
    if let Err(e) = raw.update_data_length(stack, 251, 2120).await {
        warn!("[link] data length: {:?}", defmt::Debug2Format(&e));
    }
    if let Err(e) = raw.set_phy(stack, PhyKind::Le2M).await {
        warn!("[link] 2M PHY: {:?}", defmt::Debug2Format(&e));
    }
    let params = RequestedConnParams {
        min_connection_interval: Duration::from_millis(15),
        max_connection_interval: Duration::from_millis(30),
        max_latency: 0,
        supervision_timeout: Duration::from_secs(4),
        ..Default::default()
    };
    if let Err(e) = raw.update_connection_params(stack, &params).await {
        warn!("[link] conn params: {:?}", defmt::Debug2Format(&e));
    }
    info!("[link] att_mtu {}", raw.att_mtu());
}

async fn info_ticker<P: PacketPool>(server: &Server<'_>, conn: &GattConnection<'_, '_, P>) {
    loop {
        let v = info_bytes();
        if server.noli.info.notify(conn, &v, true).await.is_err() {
            return;
        }
        Timer::after_secs(1).await;
    }
}
