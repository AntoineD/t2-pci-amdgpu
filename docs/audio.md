# Audio: speakers and microphone

Detail behind the rules in [CLAUDE.md](../CLAUDE.md): reasoning, measurements and failed attempts. Moved there verbatim on 2026-11-25. Measurements are on iMac20,2 unless stated.

## Speaker audio — stereo sink over the 4-channel T2 output

On iMac20,2 the T2 card (`106b:1803`, ALSA driver `AppleT2x4`, card id `Audio`)
uses t2linux-audio's UCM `HiFi-x4.conf`. Its speaker sink has 4 channels,
`FL FR RL RR`, which are two driver pairs, not front and rear speakers.
t2linux-audio has DSP graphs only for MacBooks (`/usr/share/t2linux-audio/<NN_N>`),
none for `20_2`. Unfiltered, 5.1 puts FC dialogue on FL/FR and surround on RL/RR,
and stereo gets PipeWire's default `psd` upmix (RL/RR = L−R, delayed 12 ms). The
user heard voices "from the rear only" and "strange" sound in videos.

`install.sh` generates `/etc/wireplumber/wireplumber.conf.d/50-t2-stereo-speakers.conf`
from `t2-audio-wireplumber.conf.in` (`@T2_AUDIO_PCI@` → `pci-0000_04_00.3`,
`@MODEL@` → `iMac`), and only when `/proc/asound/cards` has an `AppleT2x4` card and
there is no DSP graph for the model. Match the driver with `/\]: AppleT2x4 - /`,
not `$3`: the padded `[Audio          ]` id splits into several fields. The file
holds a `node.software-dsp.rules` filter (builtin `copy` nodes: L → FL+RL, R →
FR+RR) and `monitor.alsa.rules` renames.

Design choices, each tried 2026-10-18:
- **The filter, not a `pipewire.conf.d` loopback.** WirePlumber creates the
  filter on the raw sink's `node-added` and frees it on removal, so a headphones
  profile leaves no dead "iMac Speakers" output behind.
- **No `node.dont-fallback` on a static loopback.** At PipeWire start the raw
  sink does not exist yet, so WirePlumber fails the stream ("defined target not
  found") and the loopback module unloads itself. The filter can use it, because
  it is created only after the target exists.
- **`hide-parent = false`.** Hiding removes the raw sink from every client, `pactl`
  and `wpctl` included. Its volume, a card route volume in `default-routes`, could
  then never be raised.
- **Priority does not pick the default output.** WirePlumber prefers its
  `default.configured.audio.sink.N` history, which on this machine lists the raw
  sink, over `priority.session`. The user has to pick "iMac Speakers" once.
- **The volume is restored by `media.name`.** `state-stream.lua` keys virtual
  `Audio/*` nodes as `Audio/Sink:media.name:<name>`, so renaming `media.name` loses
  the saved volume.

Expected warning, harmless: `wp-proxy: … wp_proxy_get_bound_id: runtime check failed`
each time the raw sink goes away — at login from gdm's greeter WirePlumber (the seat
moves to the user), at shutdown, and on a profile switch. WirePlumber 0.5.14's
`software-dsp.lua` (line 79) reads `node["bound-id"]` in its `node-removed` hook, after
the proxy is unbound; the filter is still freed. Any `node.software-dsp.rules` filter
triggers it, so the config cannot avoid it. Reproduced 2026-10-18 with
`pactl set-card-profile … off`, then back to `HiFi (Mic, Speaker)`.

Verify routing by recording `<raw>.monitor` with an explicit
`--channel-map=front-left,front-right,rear-left,rear-right` while playing L=440 Hz,
R=880 Hz. Muting the raw sink keeps the speakers silent, and the monitor still
carries the signal. Without the channel map the capture is remixed: the result
(FL=L, FR=0, RL=R, RR=L+R) looked like a broken graph when the graph was fine.

## Built-in microphone — +40 dB mono source over the raw T2 mic

The T2 exposes the mic raw: `amixer -c Audio` has no capture control (only
`Codec Output Jack`), and speech arrives near −50 dBFS. This holds for every
T2 Mac, not this unit: t2linux-audio's MacBook `mic.json` graphs all add gain
after their beamformer (mixer ×80, or 35 dB amp + 5 dB makeup), and there is
none for `20_2`. `install.sh` generates `/etc/wireplumber/wireplumber.conf.d/51-t2-mic.conf`
from `t2-mic-wireplumber.conf.in`, on the same gate as the speaker filter
(one `wp_conf` helper generates, installs or retires both). Its limiter is LV2
(`lv2-swh-plugins`, plus `pipewire-module-filter-chain-lv2`). Nothing
depends on either any more: t2linux-audio 3.0 (split into `t2linux-audio` +
`-dsp`, 2026-11-10) dropped `lv2-swh-plugins`, and `dnf autoremove` removed it
on 2026-11-14. The filter then fails (`lilv_lib_open … No such file`, `can't
start graph`), and `t2_mic`, still the default source, records pure zeros,
with `out of buffers` warnings every 2 s. So `install.sh` installs the file only
when both are present (`T2_MIC_LV2`, else it retires it and prints the `dnf
install`), and `amdgpu-check.sh` flags a missing plugin. Installing them by
hand marks them user-installed, which autoremove leaves alone. The raw source
keeps the `HiFi__Mic__source` name the rule matches from t2linux-audio's UCM.

The graph, measured 2026-11-07 on iMac20,2:
- Raw channels: AUX0 and AUX1 correlate 0.93 in 200–4000 Hz, and AUX1 has a
  constant DC offset (~7e-3, −43 dBFS). AUX2 is a live capsule, uncorrelated
  with them (−0.2): it rose +14 dB with the others on a room transient. It is
  left out, since summing it without a beamformer would comb-filter.
- **Always capture with an AUX channel map.** `parecord --channels=3` without
  `--channel-map=aux0,aux1,aux2` remixes to FL/FR/FC and returns AUX2 as 100 %
  zeros. Handy's session concluded "AUX2 is dead" from exactly that.
- Builtin `mixer` gains and `linear`'s `Mult` are clamped to 10. `Mult = 100`
  silently gave +20.0 dB, so the gain is two stages: mixer 5+5 (+20 dB on the
  mean), then the limiter's `ingain = 20`. Measured at +40.0 dB against the raw
  source (+40.1 dB after the `linear` stage was folded into `ingain`).
- The limiter (`limit −1`, `release 0.25`) was checked by setting `limit −20` with
  `ingain +20`: peaks stopped at −20.00 dBFS.
- The same +40 dB in Handy's user-level filter gave dictation peaks near
  −5 dBFS and 22 dB above room noise. Handy's own `imac-t2` filter
  (`~/.config/pipewire/pipewire.conf.d/handy-mic-filter.conf`) duplicates this one;
  with both active there are two amplified sources, not double gain, but only
  one should stay.

The raw source keeps 100 % volume and stays visible (`hide-parent = false`),
as for the speakers. The filter's source has `priority.session = 2000` against
the raw source's 1728, but WirePlumber's saved default wins, so the user picks
"iMac Microphone" once.

