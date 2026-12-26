# ug-fand Unraid toolkit

Scripts to run [`ug-fand`](https://github.com/Reevoy24/ugreen-idx6011-panel) safely on a **UGREEN NASync iDX6011 (non-Pro)** under Unraid.

The stock firmware fan curve doesn't follow HDD temperature. `ug-fand` by Reevoy24 fixes that: it talks to the ITE EC from userspace, with no kernel module. Its Unraid package starts the daemon with a plain `nohup`, though. If it crashes, the fans stay at the last speed it set, and nothing brings them back.

This toolkit wraps the daemon so that every failure ends with the firmware in control of the fans:

1. `ug-fand-supervisor.sh` restarts the daemon within about 2 s. If the board isn't an iDX6011 (exit code 2), or the daemon dies 5 times in a row in under 60 s each, it hands the fans back to the firmware and stops. A stop leaves a tombstone in `/run`, so nothing restarts it in a loop.
2. `ug-fand-release.sh` writes `enable=0` to the fan registers (`0x9C`-`0x9F`) and reads them back. That's the only thing that returns control to the firmware: a clean exit of `ug-fand` leaves the fans at 70% with `enable=1`. If the release fails, the supervisor retries it, then leaves a marker for the watchdog.
3. `ug-fand-watchdog.sh` runs every minute as a User Script. If the supervisor is gone, it releases the fans and relaunches it. It also catches a hung daemon (status file older than 180 s), keeps retrying a failed release, and raises Unraid notifications. It checks the supervisor's lock, not `pgrep`, so it never fights a live supervisor.
4. `start.sh` launches one supervisor under `flock`, from `/boot/config/go`. Running it twice is harmless.
5. `uninstall.sh` stops everything, releases the fans, and removes the `go` block. It only edits `go` when it finds exactly one marker pair, and it keeps a backup.
6. `ug-fand-mon.sh` is a read-only monitor. It logs CPU, NVMe and disk temperatures plus fan RPM to CSV. It only uses the EC read command, and it reads disks with `smartctl -n standby`, so sleeping HDDs stay asleep.

`drivetemp` is opt-in (`touch /boot/config/ug-fand/use-drivetemp`). Check first that reading it doesn't wake your spun-down disks.

## Status

It has run 24/7 on my iDX6011 since August 2026: Unraid 7.3.x, 2 HDDs that spin down, 2 NVMe drives. I tested a stop, a release with readback, a crashloop stop (with a stub binary) and a relaunch on the real machine. The path where the EC refuses the release I've only tested in simulation, because there is no safe way to force it.

**Non-Pro only.** The Pro uses other fan registers (`0xB0`-`0xB7`). Don't run `ug-fand-release.sh` on a Pro.

## Install

1. Build or download `ug-fand` from [Reevoy24/ugreen-idx6011-panel](https://github.com/Reevoy24/ugreen-idx6011-panel/releases) (the non-Pro, display-free build). I build it myself from the tagged source, because the release assets have no attestation.
2. Copy the binary, these scripts and a `config` (start from `config.example`) to `/boot/config/ug-fand/`.
3. Add this block to `/boot/config/go`:

   ```sh
   # >>> ug-fand >>>
   sh /boot/config/ug-fand/start.sh || true
   # <<< ug-fand <<<
   ```

4. Create a User Script named `ug-fand-watchdog` with the contents of `ug-fand-watchdog.sh` and a custom schedule of `* * * * *`.
5. Run `sh /boot/config/ug-fand/start.sh` once, or reboot. Watch `/var/log/ug-fand.log`.

To go back to the firmware curve: `sh /boot/config/ug-fand/uninstall.sh`, then delete the User Script. A power cycle alone isn't enough, because the `go` block starts ug-fand again.

`config.example` is my curve: 25% at rest (about 700 RPM), ramping from 44 °C on the hottest disk to 100% at 56 °C.

## How we got here

Fan and LED control on this box took a few people. My part, besides these scripts:

- I tested the front LEDs on Unraid, found the I801 SMBus empty, and proved with an Ubuntu live USB that the LED MCU sits on I801 ([miskcoo/ugreen_leds_controller#93](https://github.com/miskcoo/ugreen_leds_controller/issues/93)).
- I traced it to two kernel options Unraid didn't enable and filed [the request to Limetech](https://product.unraid.net/p/kernel-enable-config_pinctrl_meteorlake-config_mfd_intel_lpss_pci-ugreen-idx6011-i2c). Unraid 7.3.4 ships both modules, and the bus came back.
- I tested ugreen-nas-control on the non-Pro and reported where its EC access clashed with ug-fand ([#318](https://github.com/ugreen-nas-control/ugreen-nas-control/issues/318)). Version 5.7.0 coexists with it.

## Credits

- [`ug-fand`](https://github.com/Reevoy24/ugreen-idx6011-panel) by Sebastian Kowski (Reevoy24), MIT. The daemon and its non-Pro support are his.
- [miskcoo/ugreen_leds_controller](https://github.com/miskcoo/ugreen_leds_controller) for the LED protocol.

## License

MIT. See [LICENSE](LICENSE).
