"""Test central for the pendant GATT protocol (v2.md §7) — Mac/Linux via bleak.

Subscribes to data, writes TIME, reassembles pages, checks CRC, ACKs the
highest contiguous page, and writes the PCM to a WAV.
    python tools/ble-client.py [seconds] [out.wav]
"""
import asyncio, struct, sys, time, wave, zlib
from bleak import BleakClient, BleakScanner

BASE = "6e6f6c69-7632-4000-8000-0000000000%02x"
SVC, INFO, CONTROL, DATA = BASE % 0, BASE % 1, BASE % 2, BASE % 3
PAGE, HEADER, PCM_OFFSET = 4096, 32, 36

async def main(seconds: float, out: str):
    dev = await BleakScanner.find_device_by_filter(
        lambda d, ad: SVC in [u.lower() for u in ad.service_uuids], timeout=15)
    if dev is None:
        sys.exit("pendant not found")
    async with BleakClient(dev) as c:
        print(f"connected {dev.address}, mtu {c.mtu_size}")
        pages: dict[tuple[int, int], bytearray] = {}
        done: dict[int, bytes] = {}
        stats = {"bytes": 0, "bad_crc": 0, "t0": time.monotonic()}
        boot = None
        acked = -1

        def on_data(_, d: bytearray):
            nonlocal boot
            b, seq, off, flags = struct.unpack_from("<IIHB", d)
            boot = b
            buf = pages.setdefault((b, seq), bytearray(PAGE))
            buf[off:off + len(d) - 11] = d[11:]
            stats["bytes"] += len(d)
            if flags & 2:
                page = bytes(pages.pop((b, seq)))
                magic, ver, _, plen, pb, pseq, t0, crc = struct.unpack_from("<4sBBHIIQI", page)
                calc = zlib.crc32(page[:24] + b"\0\0\0\0" + page[28:HEADER + plen])
                if magic != b"NOLI" or calc != crc or pseq != seq:
                    stats["bad_crc"] += 1
                    return
                done[seq] = page[PCM_OFFSET:HEADER + plen]

        def on_info(_, d: bytearray):
            ver, state, batt, _, b, dev_id, t, head, tail, dropped = struct.unpack("<BBBBIQQIII", d)
            print(f"info boot={b:#x} t={t/16000:.1f}s head={head} tail={tail} dropped={dropped}")

        await c.start_notify(DATA, on_data)
        await c.start_notify(INFO, on_info)
        await c.write_gatt_char(CONTROL, struct.pack("<BQ", 1, int(time.time() * 1000)), response=True)
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            await asyncio.sleep(0.5)
            first = min(done) if done else None
            if first is not None:
                top = first
                while top + 1 in done:
                    top += 1
                if top > acked:
                    await c.write_gatt_char(CONTROL, struct.pack("<BII", 2, boot, top), response=True)
                    acked = top
        dt = time.monotonic() - stats["t0"]
        print(f"pages {len(done)} (seq {min(done, default=0)}..{max(done, default=0)}), "
              f"bad {stats['bad_crc']}, {stats['bytes']/dt/1000:.1f} kB/s over {dt:.1f}s")
        pcm = b"".join(done[s] for s in sorted(done))
        with wave.open(out, "wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000); w.writeframes(pcm)
        print(f"{out}: {len(pcm)/32000:.1f}s")

asyncio.run(main(float(sys.argv[1]) if len(sys.argv) > 1 else 20, sys.argv[2] if len(sys.argv) > 2 else "ble.wav"))
