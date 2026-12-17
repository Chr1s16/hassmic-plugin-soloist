# hassmic-plugin-soloist

**Spotify Connect for Amazon Echo devices running [hassmic](https://github.com/Gamer92000/echo-dot-assist), v1.0.0.**

Spotify's own **Soloist** player runs as a root service beside hassmic. The hassmic plugin *Spotify Connect (Soloist)*
plays its sound as a hassmic music source, keeps Spotify's volume and the Echo's in step, and shows Soloist's state on the
hassmic settings page and in Home Assistant.

## How it works

- **Service.** One marked line in hassmic's `main.sh` (`# soloist-hook`) starts `launch.sh` at boot. The service mounts two
  squashfs images read-only: `base.sqsh` (a small Debian glibc runtime with PulseAudio, the shim and `sqfstar`) and
  `soloist.sqsh` (Soloist, packed on the Echo from Spotify's release archive). Soloist runs in that chroot, as root, with
  group `3990`.
- **Shim.** `libpulse.so.0` is preloaded into Soloist. It stands in for PulseAudio's client library, takes Soloist's PCM and
  passes it on to the plugin. The 1.0.0 shim is installed beside the image as `/data/local/soloist/tap/libpulse.so.0`; the
  service binds it over the copy inside `base.sqsh`.
- **Audio: UDP, paced by TCP credit.** The shim sends the PCM to the plugin as UDP datagrams of type `Q` (up to 8192 B),
  written straight into the plugin's ring. The shim keeps a TCP connection to the plugin, and that connection carries only
  the plugin's **credit** back: how much PCM has left its ring. The shim never writes to it, and keeps at most 600 ms of `Q`
  audio in flight beyond the last credit. A lost datagram counts as received, so packet loss cannot shut the window. The
  stream is dropped only if the window stays shut and no credit arrives for 20 s, and retried after 1 s. The speaker's
  clock, through hassmic's music stream, thus paces Soloist, and no clock-drift resampler is needed. (The older timed UDP
  tap, type `P`, stays only as a fallback.)
- **Why the patch.** hassmic's `net.listen` refuses TCP connections from the Echo's own address. The credit channel needs
  exactly such a connection, from the root service to the plugin, so 1.0.0 needs hassmic with the root own-address patch
  (see Requirements).
- **One source at a time.** Spotify (Soloist), AirPlay 2 and Music Assistant share hassmic's music stream: the source
  started last wins. Spotify and AirPlay stay on the Echo; nothing is routed through Home Assistant or Music Assistant.
- **Expiry and auto-renew.** Spotify's Soloist builds expire after about 90 days (the settings page shows the days left).
  From 7 days before expiry, and only while nothing is playing, the service downloads the current build from Spotify and
  renews by itself. The **Update Soloist** button does the same on demand.
- **Space.** Every 10 minutes the service removes Amazon's old crash reports (`/data/acedropbox/*.zip`,
  `SYSTEM_TOMBSTONE*`, `/data/logd/*.zip`), so plugin installs keep their 32 MB. It never touches `/data/davs`, `.tmp`
  files or `seq`.

## Requirements

- A rooted ARM Amazon Echo running hassmic with root adb over Wi-Fi (port 5555). Built and tested on an Echo Dot (3rd gen); should work on other ARM Echo models supported by hassmic (minor path adjustments such as busybox location may be needed on untested models).
- hassmic with the **root own-address `net.listen` patch** (accepts a connection from the Echo itself only when a root
  process made it). PR to `Gamer92000/echo-dot-assist`: https://github.com/Gamer92000/echo-dot-assist/pull/384. Until it is merged, use a hassmic build that
  includes it.
- A Spotify account and a **Soloist API key** from the Spotify developer dashboard (<https://developer.spotify.com>).
- A Windows PC with `adb` (Android platform-tools) for `install.ps1`.

## Install

Download `soloist-1.0.0.zip` from the [Releases](https://github.com/Chr1s16/hassmic-plugin-soloist/releases) page and unzip it.

**Not enough space?** hassmic refuses a plugin file unless 32 MB stay free on `/data` after twice the file size. If the
plugin page says there is not enough space, free some first (only old FireOS junk is removed: log archives, crash reports,
metrics; never `/data/davs` or the wake-word models):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Ip <echo-ip> -SpaceOnly   # report only
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Ip <echo-ip> -Clean       # clean
```

1. **Service and shim.** In the unzipped folder:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Ip <echo-ip>
   ```

   It downloads Soloist from Spotify on the PC, installs the service on the Echo, and waits while you do step 2.

2. **Plugin.** On the hassmic settings page (`http://<echo-ip>:28931/`): **Plugins** -> switch on **Community plugins** ->
   **Install from file...** -> `soloist-1.0.0.hmp` -> **Install** -> press the **Action** button on the Echo.
   Then put your Soloist API key in the plugin's **API key** setting (or in `/data/local/soloist/apikey`, root only).

The script then installs the 1.0.0 shim (after the plugin: an older plugin ignores its audio), plays a short test tone,
waits for you to pick **Echo Spotify** in the Spotify app, reboots the Echo and checks everything. Re-running is safe.

**Check the plugin's signature.** `soloist-1.0.0.hmp` is signed with the author's key, whose fingerprint is
`fc92 0651 936b d785`. The hassmic settings page shows the author's key fingerprint of a plugin installed from a file;
`python3 plugin/sdk/plugcheck.py show soloist-1.0.0.hmp` prints it too.

Uninstall: `install.ps1 -Ip <echo-ip> -Uninstall` (`-All` also removes Soloist's data and login). Remove the plugin on the
Plugins page.

After a hassmic update, `main.sh` is replaced; put the hook back with
`sh /data/local/soloist/install.sh --hook-only`.

## What is in here

| Path | Content |
|---|---|
| `plugin/` | The hassmic plugin (`soloist.c`, `manifest.json`); `sdk/` is hassmic's plugin SDK |
| `shim/` | The `libpulse.so.0` shim (`soloshim.c`, `tcpout.h`, `build.sh`) |
| `service/` | The service on the Echo: `soloist-service.sh`, `launch.sh`, `soloist.conf`, `trace.awk`, `install.sh`, `uninstall.sh` |
| `installer/` | `install.ps1` and `device/`: the scripts it runs on the Echo (including `clean-space.sh`) |
| `tools/` | `build-base.sh` (`base.sqsh`), `soloist-fetch.c` (HTTPS download on the Echo), `make-bundle.sh` (release bundle) |
| `tests/` | Service scripts against a fake Echo, and a host smoke test of the shim's credit channel (`tcp/smoke.c`) |

Not in this repository, on purpose: the Soloist binary (Spotify's), any Spotify API key, and the plugin signing keys.

## Build from source

- **Shim:** `sh shim/build.sh /path/to/zig /path/to/pulseaudio/include` (zig 0.13, `arm-linux-gnueabihf.2.28`).
- **Plugin:**
  `cd plugin && zig cc -target arm-linux-musleabihf -mcpu=cortex_a7 -static -Os -s -Wall -Isdk -o plugin soloist.c sdk/hmplugin.c`,
  then `python3 sdk/plugcheck.py elf plugin`.
- **Pack and sign:** `python3 sdk/plugcheck.py pack manifest.json plugin <author.key> soloist-1.0.0.hmp --license ../LICENSE`
  (manifest `version` 11).
- **Runtime image:** `sh tools/build-base.sh ROOTFS shim/libpulse.so.0 base.sqsh SQFSTAR` (see the comments in the script).
- **Download helper:** build `tools/soloist-fetch.c` for armv7 Android with the NDK.
- **Release bundle:** `sh tools/make-bundle.sh OUTDIR base.sqsh shim/libpulse.so.0 soloist-1.0.0.hmp soloist-fetch`.
- **Tests:** `sh tests/run.sh MAIN_SH` (needs mksh, busybox, python3).

## Disclaimer

This is an independent community project. It is not affiliated with, endorsed by or supported by Spotify or Amazon.
"Spotify" and "Soloist" are names of Spotify's products, used only to describe compatibility.

No Spotify binaries are redistributed: the installer downloads the official Soloist build directly from Spotify
(`soloist-builds.spotifycdn.com`), and each user uses their own Soloist API key.

The Echo's firewall (`hassmic_out`) keeps outbound traffic LAN-only. The only exception is group `3990`, used by Soloist
and its download helper to reach Spotify. Amazon's services are not given that access.

## License

MIT, see [LICENSE](LICENSE). Soloist itself is Spotify's and is not covered by it.

The runtime image `base.sqsh` in the release bundle contains files from these **Debian 13 (trixie)** armhf packages,
under their own licenses (LGPL/GPL and others). Their corresponding source is on
[snapshot.debian.org](https://snapshot.debian.org/) (by package and version) and
[packages.debian.org](https://packages.debian.org/trixie/) / <https://sources.debian.org/>:

| Package | Version |
|---|---|
| `libc6` | 2.41-12+deb13u5 |
| `libgcc-s1`, `libstdc++6`, `libatomic1`, `libgomp1` | 14.2.0-19 |
| `pulseaudio`, `libpulse0` | 17.0+dfsg1-2+b1 |
| `libasyncns0` | 0.8-6+b5 |
| `libcap2` | 1:2.75-10+deb13u1+b3 |
| `libdbus-1-3` | 1.16.2-2 |
| `libflac14` | 1.5.0+ds-2 |
| `libltdl7` | 2.5.4-4 |
| `libmp3lame0` | 3.100-6+b3 |
| `libmpg123-0t64` | 1.32.10-1+deb13u1 |
| `libogg0` | 1.3.5-3+b2 |
| `libopus0` | 1.5.2-2 |
| `liborc-0.4-0t64` | 1:0.4.41-1 |
| `libsndfile1` | 1.2.2-2+deb13u1 |
| `libsoxr0` | 0.1.3-4+b2 |
| `libspeexdsp1` | 1.2.1-3 |
| `libsystemd0` | 257.13-1~deb13u1 |
| `libtdb1` | 2:1.4.13+samba4.22.11+dfsg-0+deb13u1 |
| `libvorbis0a`, `libvorbisenc2` | 1.3.7-3 |
| `libwrap0` | 7.6.q-36 |
| `libx11-6`, `libx11-data`, `libx11-xcb1` | 2:1.8.12-1 |
| `libxau6` | 1:1.0.11-1 |
| `libxcb1` | 1.17.0-2+b1 |
| `libxdmcp6` | 1:1.1.5-1 |

It also contains `sqfstar` from [squashfs-tools](https://github.com/plougher/squashfs-tools) 4.6.1 (GPL-2.0-or-later),
the shim (`opt/tap/libpulse.so.0`, MIT, this repository) and the CA certificates bundle.
