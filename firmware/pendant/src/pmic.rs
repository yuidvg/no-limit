//! nPM1300 (PMIC) over bit-banged I2C.
//!
//! The PMIC sits on SDA P1.18 / SCL P1.17, which are not TWIM clock-capable
//! pins on this board (Seeed's Zephyr board uses `gpio-i2c` for the same
//! reason). Traffic is a handful of register writes at boot, so a ~100 kHz
//! software master is enough.
//!
//! Register map: Zephyr `drivers/regulator/regulator_npm13xx.c`. Addresses are
//! two bytes `[base, offset]`.

use cortex_m::asm::delay;
use embassy_nrf::Peri;
use embassy_nrf::gpio::{Flex, OutputDrive, Pin, Pull};

pub const ADDR: u8 = 0x6b;

const LDSW_BASE: u8 = 0x08;
const LDSW_EN_SET: u8 = 0x00; // + 2*chan
const LDSW_STATUS: u8 = 0x04;
const LDSW_LDOSEL: u8 = 0x08; // + chan
const LDSW_VOUTSEL: u8 = 0x0C; // + chan

/// Half of the SCL period at 128 MHz CPU clock: 5 us -> ~100 kHz.
const HALF: u32 = 640;

#[derive(Debug, defmt::Format)]
pub enum Error {
    Nack,
}

pub struct Pmic<'d> {
    sda: Flex<'d>,
    scl: Flex<'d>,
}

impl<'d> Pmic<'d> {
    pub fn new(sda: Peri<'d, impl Pin>, scl: Peri<'d, impl Pin>) -> Self {
        let mut sda = Flex::new(sda);
        let mut scl = Flex::new(scl);
        // Open drain with internal pull-up as a backstop for the board pull-ups.
        sda.set_high();
        scl.set_high();
        sda.set_as_input_output(Pull::Up, OutputDrive::Standard0Disconnect1);
        scl.set_as_input_output(Pull::Up, OutputDrive::Standard0Disconnect1);
        delay(HALF * 4);
        Self { sda, scl }
    }

    fn start(&mut self) {
        self.sda.set_high();
        self.scl.set_high();
        delay(HALF);
        self.sda.set_low();
        delay(HALF);
        self.scl.set_low();
        delay(HALF);
    }

    fn stop(&mut self) {
        self.sda.set_low();
        delay(HALF);
        self.scl.set_high();
        delay(HALF);
        self.sda.set_high();
        delay(HALF);
    }

    fn scl_high(&mut self) {
        self.scl.set_high();
        // Clock stretching: wait (bounded) for the target to release SCL.
        (0..10_000).find(|_| self.scl.is_high());
    }

    fn write_byte(&mut self, byte: u8) -> Result<(), Error> {
        (0..8).rev().for_each(|bit| {
            self.sda.set_level(((byte >> bit) & 1 == 1).into());
            delay(HALF);
            self.scl_high();
            delay(HALF);
            self.scl.set_low();
        });
        // ACK slot
        self.sda.set_high();
        delay(HALF);
        self.scl_high();
        let ack = self.sda.is_low();
        delay(HALF);
        self.scl.set_low();
        ack.then_some(()).ok_or(Error::Nack)
    }

    fn read_byte(&mut self, last: bool) -> u8 {
        self.sda.set_high();
        let byte = (0..8).fold(0u8, |acc, _| {
            delay(HALF);
            self.scl_high();
            let bit = self.sda.is_high() as u8;
            delay(HALF);
            self.scl.set_low();
            acc << 1 | bit
        });
        // ACK all but the last byte
        self.sda.set_level((last).into());
        delay(HALF);
        self.scl_high();
        delay(HALF);
        self.scl.set_low();
        self.sda.set_high();
        byte
    }

    fn transaction<T>(&mut self, f: impl FnOnce(&mut Self) -> Result<T, Error>) -> Result<T, Error> {
        self.start();
        let r = f(self);
        self.stop();
        r
    }

    pub fn write_reg(&mut self, base: u8, offset: u8, value: u8) -> Result<(), Error> {
        self.transaction(|p| {
            p.write_byte(ADDR << 1)?;
            p.write_byte(base)?;
            p.write_byte(offset)?;
            p.write_byte(value)
        })
    }

    pub fn read_reg(&mut self, base: u8, offset: u8) -> Result<u8, Error> {
        self.transaction(|p| {
            p.write_byte(ADDR << 1)?;
            p.write_byte(base)?;
            p.write_byte(offset)
        })?;
        self.transaction(|p| {
            p.write_byte(ADDR << 1 | 1)?;
            Ok(p.read_byte(true))
        })
    }

    /// LDSW status: bit0 LDSW1 on (switch), bit1 LDO1 on, bit2/3 the same for channel 2.
    pub fn ldsw_status(&mut self) -> Result<u8, Error> {
        self.read_reg(LDSW_BASE, LDSW_STATUS)
    }

    /// Turn LDSW1 on as an LDO at `millivolts` (1000..=3300, 100 mV steps).
    /// LDO1 powers the PDM microphone and the IMU (`dmic_vdd` / `imu_vdd`).
    pub fn enable_ldo1(&mut self, millivolts: u16) -> Result<(), Error> {
        let sel = (millivolts.clamp(1000, 3300) - 1000) / 100;
        self.write_reg(LDSW_BASE, LDSW_VOUTSEL, sel as u8)?;
        self.write_reg(LDSW_BASE, LDSW_LDOSEL, 1)?;
        self.write_reg(LDSW_BASE, LDSW_EN_SET, 1)
    }
}
