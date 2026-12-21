# Atheros AR9271 USB Wi-Fi codecs

`kernel/dev/ath9k_htc` implements firmware download planning, USB bulk stream
framing, HTC service setup and WMI command encoding and reply parsing. The
wire format follows the Linux 6.6 ath9k driver. Each bulk packet starts with
a little-endian 16-bit length followed by a little-endian 16-bit tag
(`0x4e00` for RX or `0x697e` for TX).

## Host tests

Run `v run tests/ath9k_htc/run.v` from the repository root to exercise the
codecs with synthetic firmware and a simulated target. For additional checks,
set `ATH9K_SRC` to the Linux 6.6 directory containing `hif_usb.h`, `htc_hst.h`
and `wmi.h`, and `VINIX_AR9271_FW` to a local `htc_9271-1.4.0.fw` file.
With both set, run `v run tests/ath9k_htc/mutants.v` to verify that the tests
catch deliberately introduced defects.

## Remaining work

The kernel does not bind these codecs to a device yet. Hardware support
requires USB enumeration, firmware loading, bulk and interrupt transfers,
radio calibration, channel setup and integration with the network stack.
Verify the device ID, firmware handshake and packet traffic on real hardware.
