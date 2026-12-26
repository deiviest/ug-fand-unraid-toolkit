# ug-fand Unraid toolkit

Scripts to run [`ug-fand`](https://github.com/Reevoy24/ugreen-idx6011-panel) safely on a **UGREEN NASync iDX6011 (non-Pro)** under Unraid.

The stock firmware fan curve doesn't follow HDD temperature. `ug-fand` by Reevoy24 fixes that: it talks to the ITE EC from userspace, with no kernel module. Its Unraid package starts the daemon with a plain `nohup`, though. If it crashes or hangs, the fans stay at the last speed it set, and nothing brings them back.

This toolkit wraps the daemon so that a failure ends with either a working daemon or the firmware in control of the fans:

1. `ug-fand-supervisor.sh` restarts the daemon about 2 s after it exits. If `ug-fand` refuses to start (exit code 2: not an iDX6011), it stops without touching the EC. If the daemon dies 5 times in a row, each run under 60 s, it hands the fans back to the firmware and stops. A stop leaves a tombstone in `/run`, so nothing restarts it in a loop.
2. `ug-fand-release.sh` writes 0 to the enable and duty registers (`0x9C`-`0x9F`) and reads `0x9C` and `0x9E` back. That's the only thing that returns control to the firmware: a clean exit of `ug-fand` leaves the fans at 70% with `enable=1`. It checks DMI first and refuses, writing nothing, on any board that isn't a non-Pro iDX6011. If the release fails, the supervisor retries it 5 times, then leaves a marker for the watchdog.
3. `ug-fand-watchdog.sh` runs every minute as a User Script. If neither the supervisor nor the daemon is running, it releases the fans and relaunches them. If the daemon hangs (status file older than 180 s), it restarts it, then kills it with `SIGKILL`, and if it still hangs, stops everything and releases the fans. The same happens when the daemon hangs again after each restart: the third hang restart within 30 minutes stops it. It also keeps retrying a failed release, and raises Unraid notifications. It checks the supervisor's lock, not `pgrep`, so it never fights a live supervisor.
4. `start.sh` launches one supervisor under `flock`, from `/boot/config/go`. Running it twice is harmless. It also copies the release script to the rootfs, so a release still works if the flash drive drops out, and it stops a `ug-fand` that something started outside the toolkit.
5. `uninstall.sh` stops everything, waits for the daemon to really exit, releases the fans, and removes the `go` block and all of `/boot/config/ug-fand` (config included). If the release fails, it stops before deleting anything. It only edits `go` with exactly one begin marker before one end marker, after a dated backup.
6. `ug-fand-mon.sh` is a read-only monitor. It logs CPU, NVMe and disk temperatures plus fan RPM to CSV. It only uses the EC read command, and it reads disks with `smartctl -n standby`, so sleeping HDDs stay asleep.

`drivetemp` is opt-in (`touch /boot/config/ug-fand/use-drivetemp`). Check first that reading it doesn't wake your spun-down disks.

## Status

My iDX6011 has run this design 24/7 since August 2026: Unraid 7.3.x, 2 HDDs that spin down, 2 NVMe drives, `ug-fand` 1.1.1 and, since December, 1.1.2. On the real machine I tested a stop, a release with readback, a crashloop stop (with a stub binary) and a relaunch. This published revision adds the hardening from a code review (DMI guards, hang escalation, a safer uninstaller); it's covered by the tests below, and my NAS moves to it next.

My own watchdog sends its alerts to Telegram. The one here uses Unraid notifications instead, and adds the hang escalation. Those parts and the main failure paths are covered by `tests/run.sh`: 15 scenarios with a stub daemon in a throwaway namespace (crashloop, failed release, dead supervisor, hung daemon, repeated hangs, stray daemon, wrong board, slow exit, busy lock, broken `go` markers). Run it as a normal user on a Linux box that allows unprivileged user namespaces (Ubuntu 24.04 and later restrict them through AppArmor). The path where the real EC refuses the release can't be forced safely, so it's only tested that way.

**Non-Pro only.** The Pro uses other fan registers (`0xB0`-`0xB7`). The release script refuses to run on it.

Before you rely on it, check once on your box that `enable=0` really hands the fans back. Stop the supervisor too, or it restarts the daemon in 2 s:

```sh
touch /run/ug-fand.stopped                      # keeps the watchdog from relaunching it
pkill -f '[u]g-fand-supervisor'; pkill -x ug-fand; sleep 3
sh /boot/config/ug-fand/ug-fand-release.sh      # expect "released: ... readback 0x9C=0 0x9E=0"
sh /boot/config/ug-fand/ug-fand-mon.sh 5        # RPM should now follow the firmware curve
sh /boot/config/ug-fand/start.sh                # back to ug-fand
```

It did on mine.

## Install

1. Get `ug-fand` 1.1.2 or later from [Reevoy24/ugreen-idx6011-panel](https://github.com/Reevoy24/ugreen-idx6011-panel/releases) (tags `ug-fand-v*`, asset `ug-fand_<version>_unraid_amd64.tar.gz`). Take only the binary: don't run that package's `install.sh`, which installs its own `start.sh` over this one. I build it myself from the tagged source, because the release assets have no attestation. Version 1.1.2 fixes a failsafe bug: a sensor lost while running left the fans at the last speed.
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

`config.example` is my curve: 25% at rest (about 700 RPM), ramping from 44 °C on the hottest drive (HDD or NVMe) to 100% at 56 °C.

## How we got here

Fan and LED control on this box took a few people. My part, besides these scripts:

- I tested the front LEDs on Unraid, found the I801 SMBus empty, and proved with an Ubuntu live USB that the LED MCU sits on I801 ([miskcoo/ugreen_leds_controller#93](https://github.com/miskcoo/ugreen_leds_controller/issues/93)).
- I traced it to two kernel options Unraid didn't enable and filed [the request to Limetech](https://product.unraid.net/p/kernel-enable-config_pinctrl_meteorlake-config_mfd_intel_lpss_pci-ugreen-idx6011-i2c). Unraid 7.3.4 ships both modules, and the bus came back.
- I tested ugreen-nas-control on the non-Pro, gave its author the fan numbers from this box, and reported where its EC access clashed with ug-fand ([#318](https://github.com/ugreen-nas-control/ugreen-nas-control/issues/318)). Version 5.7.0 coexists with it.
- I sent `ug-fand` a fix so `--version` and `--help` answer instead of starting a second daemon ([#12](https://github.com/Reevoy24/ugreen-idx6011-panel/pull/12)).

## Credits

- [`ug-fand`](https://github.com/Reevoy24/ugreen-idx6011-panel) by Sebastian Kowski (Reevoy24), MIT. The daemon and its non-Pro support are his, and the EC helper functions in these scripts come from his code.
- [miskcoo/ugreen_leds_controller](https://github.com/miskcoo/ugreen_leds_controller) for the LED protocol.

## License

MIT. See [LICENSE](LICENSE).
