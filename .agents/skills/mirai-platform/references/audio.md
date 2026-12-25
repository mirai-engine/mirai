# Package `audio`

SDL-free mixing library. The output device is in [`platform`](platform.md#audio-device).

## Mixer

`mixer_create(Mixer_Desc)` sets the sample rate, output channels (1 or 2), capacities and the speed
of sound. `mixer_render(m,out)` replaces `out` with interleaved f32 frames, under full scale through
the [limiter](#buses) of the master.

### Threads

`mixer_render` can run on an audio thread; everything else belongs to a single other thread (the
game thread), with no shared locks. With `decoder_thread`, a third thread decodes [feeds](#feeds).

- The game thread's requests enter a lock-free queue; when full, the function returns false or a
  handle 0 and adds to `commands_dropped`.
- The audio thread drains the queue at the start of each chunk (`CHUNK_FRAMES` or less) and ramps
  over it every change of volume, pan, position, pause and bus.
- What it reports comes back through atomics. Call `mixer_update` once per frame on the game thread:
  it frees what finished and, without a decoder thread, decodes ahead.
- `mixer_render` and the decoder thread count subnormal floats as zero, so no filter or delay line
  carries a guard of its own.
- While parameters do not change, one call or chunks of any size give the same samples.
- `mixer_destroy` requires that the audio thread is no longer rendering.

## Sounds

Mono or stereo, at their own sample rate. `sound_create` copies f32 samples made in memory.
`sound_load` takes a WAV, an Ogg Vorbis or a lossless file, told apart by their first bytes, and
keeps the file as it came: every voice decodes it a little ahead of what plays. A short sound and
music take the same path: no decode at load, no copy of decoded samples and no stream API.

- **Loading checks, decodes nothing.** It refuses files that cannot start (no frames, a rate out of
  range, a broken block table or Vorbis setup). A damaged block or page inside plays as silence.
- **Vorbis setups.** The expanded setup of a Vorbis file (150-190 KB) is the same for every file of
  one encoder mode, so the mixer keeps one `Vorbis_Setup` per distinct header
  (`third_party/stb_vorbis/shared.c`).
- **Lossless** (`lossless.odin`): 16 bit samples coded as FLAC codes them, in blocks that decode on
  their own, so a voice starts at any frame. It decodes to the same f32 as the 16-bit WAV.
- **Loop start.** `sound_set_loop_start` names the frame a loop goes back to, so an intro plays
  once; the import reads it from a WAV's sampler chunk or a Vorbis `LOOPSTART` comment.
- `sound_destroy` invalidates the handle at once and ends its voices; memory goes in a later
  `mixer_update`.
- `decode`, `wav_decode` and `vorbis_decode` decode a whole file without a mixer. A truncated WAV
  gives its complete frames; more than two channels give `Unsupported_Format`.

### Feeds

A voice of a loaded sound plays from a feed: a ring of decoded 16 bit frames that a decoder fills
ahead and the audio thread reads without waits. They come from one pool allocated with the mixer
(`feed_capacity`, `feed_frames`); each voice has its own, also when many play the same sound.

- **A start sounds when it was scheduled**, whatever the decoder thread does, so the same input
  mixes the same samples on every run and machine. Every loaded sound keeps its first frames
  decoded, and a start from its beginning copies them (0.4 µs). Any other start (an offset, a high
  pitch) decodes on the calling thread: 10-30 µs for an Ogg, 80 µs for a lossless block in a dev
  build.
- **Without a decoder thread**, whoever renders calls `mixer_update` or `mixer_decode` before each
  render; a recording calls `mixer_decode`.
- **A late decode** goes silent (`underruns`) and resumes with the frame it stopped at.
- A loop is sample exact, also for interpolating. `voice_set_loop(false)` ends at the next end of
  the sound; turning a loop on applies at an end not decoded yet.
- The pitch of a voice that plays from a feed is capped.
- No free feed: `voice_play` returns 0 and counts `feeds_busy`. A fading voice keeps its feed until
  it ends.

## Voices

`voice_play(m,sound,desc)`: start from `VOICE_DEFAULT`, because a zeroed desc is silent. The handle
is valid until a `mixer_update` sees the voice finish or until it is stolen.

- **Resampling.** At its own pitch and the mixer's rate a voice copies its samples; otherwise it
  takes Godot's cubic Hermite, which keeps the highs that linear interpolation dulls.
- **Pan.** Mono: constant power. Stereo: balance, lowers the side it moves away from.
- **Fades** are linear and exact to the sample. A voice fading out to stop accepts no other fade.
  Stopping without a fade and pausing ramp within one chunk.
- **Aligned start.** With `start_frame` (mixer clock) the first sample comes out on that frame, even
  in the middle of a render; `delay` counts from there. Requests between `mixer_batch_begin` and
  `mixer_batch_end` take effect in one chunk: the layers of a sound stay in step to the sample.
- A low-pass, a position or a reverb send mixes the voice apart; any other goes straight to its bus
  at no extra cost. A binaural voice is sent to the reverb as one source, before its HRTF.
- **Stealing.** Without free voices, `voice_play` takes the one with the lowest priority and, among
  equals, the oldest, if its priority does not exceed the new one's; if not, it returns 0. It is the
  last resort: `engine/audio` hands the voices to the sources heard most.

## Buses

Every voice sounds on a bus and every bus on the master (`BUS_MASTER`) or on one created before it.
Buses are a fixed set, never a graph, and are not destroyed. A game's named buses belong to
[`engine/audio`](../../mirai-gameplay/references/libraries.md#audio).

- A bus runs its [reverb](#reverb), its filters in order, its effects and its volume.
- **Limiter.** The master goes through a limiter with no lookahead (Godot's hard limiter without its
  delay, so the mix adds no latency). A mix that never reaches full scale comes out as it is.
- **Filters** (`bus_set_filter`): the Audio EQ Cookbook's biquads; `q` 0 is Butterworth. A change
  crossfades over a chunk, so a sweep has no steps.
- **Effects** (`bus_set_effect`): what a plugin adds, a `"contextless"` procedure on the stereo
  frames in place. The mixer owns its state and frees a replaced one once the audio thread let go;
  until then the slot refuses another. The echo is the `echo` plugin
  ([plugins](../../mirai-plugins/references/plugins.md#first-party-plugins)). Reverb, filters and
  ducking stay stages of every bus because snapshots blend their values.
- **Mute and solo.** While any bus is soloed (never the master), only the soloed ones, those that
  play into them and those they play through are heard; Godot's solo silences what plays into it.
- **Meters.** `bus_meter` gives the peak of each channel after the volume, from any thread.
- **Ducking.** `bus_set_duck` lowers a bus while the peak of `source`, after its volume and filters,
  exceeds `threshold`. A source created before the bus is heard one chunk late. The master is not
  ducked.

## Reverb

`reverb.odin`: early reflections in two feedback delay networks and a late tank after Dattorro's
plate; its memory is reserved when the mixer is created. There are two kinds:

- **The room's**, one per mixer, to which voices send their signal after their gains and filter: a
  distant or covered voice sends less. `reverb_set` chooses the bus where it returns, before that
  bus's volume, filter and ducking. `wet` 0 turns it off and clears it.
- **One per bus** (`bus_set_reverb`): adds its tail to what the bus plays dry.

The room's model (`Reverb_Model`, `Mixer_Desc.reverb_model`, `mixer_set_reverb_model`; in a game
`Audio_Output.reverb_model`) trades reach for character:

| Model | What it is |
| --- | --- |
| `Plate` (default) | The above. `REVERB_TIMES` holds its times at the band middles over a grid of `room_size` and `damping`, read as ISO 3382-1 does (`the_plate_rings_as_its_calibration_says`): 0.86 to 8.9 s at 400 Hz, highs down to 0.36 s at the smallest size and 1.6 s at the largest. |
| `Network` | `reverb_network.odin`: a feedback delay network (Gerzon 1971; Stautner and Puckette 1982; Smith, *Physical Audio Signal Processing*, 3.7.1). 16 lines of prime lengths from 8 to 40 ms (15556 frames, Schroeder and Logan's mode density up to 2.16 s), mixed by a Hadamard matrix (fast Walsh-Hadamard). After each line the EQ of a voice at `Deep` takes 10^(-3M/(fs T60)) of each band at its middle, by the line's delay (Jot and Chaigne 1991, AES preprint 3030; Schlecht and Habets 2017), never above unity. |
| `Scattering` | `reverb_scattering.odin`: the scattering delay network of De Sena, Hacıhabiboğlu, Cvetković and Smith 2015 (IEEE/ACM TASLP 23:1478). A node on each wall of the measured room (up to six) where the listener's own reflection meets it, joined two by two by delay lines as long as the way between them, scattering by the isotropic matrix (eq. 9) and taking what its wall absorbs, √(1 - α) a band (eq. 10). First reflections arrive when and as loud as their paths; it decays as Eyring with the mean length of its lines (`reverb_scattering_test.odin`). Without walls, the network rings. |

- The network rings for any time of each band from 0.1 s, within 10 % from 0.17 to 8 s
  (`reverb_network_test.odin`). No tonal correction: a band's energy grows nearly with its time
  (about -6 % at 1 s), as a room's with its Sabine time, 1/A. Its two outputs take orthogonal rows
  of the matrix, nearly uncorrelated. Its tail carries the plate's energy at about a second
  (`NETWORK_GAIN`). Without times it rings for those of the plate at the `room_size` and `damping`
  heard (`reverb_times_of`).
- Cost: 64 voices sending to it mix 10 ms in 234 µs against 177 µs with the plate (+32 %;
  `benchmark_mixing_ten_milliseconds`, `Room_Reverb`, release, i5-7400).
- **The filter of each line** (`Network_Filter`, `mixer_set_network_filter`; in a game
  `Audio_Output.network_filter`): `Two_Stage` (default) is the attenuation filter of Välimäki,
  Prawda and Schlecht 2024 (IEEE SPL 31:391): a first-order low shelf (eq. 6) that meets the target
  at 0 Hz and at half the rate (eq. 5), then the EQ for what remains at each middle (eq. 7).
  Against the times asked between and past the band middles it rings within 2.9 % on average and
  28 % at worst; `Equalizer`, the EQ alone, within 12 % and 42 % (`reverb_network_test.odin`), one
  first-order filter a line cheaper.
- **Times of a measured room** (`room_times_set`, from the [acoustics](acoustics.md) plugin) replace
  `room_size` and `damping`. The network rings for them; the plate for the nearest point of its grid
  (`reverb_for_times`), so a room shorter than its range is heard at its edge.
- **Level of a measured room** (`room_levels_set`: the tail's energy over the direct sound at 1 m,
  read off the echogram). With the network at measured times, `wet` is multiplied by
  √(level / (`NETWORK_ENERGY` · T)) at the middle band (`NETWORK_ENERGY` 0.0474; within 3 % at 2
  and 4 s, 7 % at 1 s: `the_network_gives_back_energy_by_its_time`), and each spatial voice sends as
  heard from 1 m (`send_scale`, at most `SEND_SCALE_MAX`, 40 dB). The tail is then a diffuse field,
  as loud anywhere, within 5 % from 1 m and 4 m
  (`a_measured_room_rings_as_loud_as_its_level_from_anywhere`). `wet` and a voice's `reverb` still
  multiply it: at 1 they are physical. The plate, and a room measured in time alone, ring at their
  wet. A voice's first chunk sends unramped.

## Early reflections

`reflections.odin`: a spatial voice heard again from the image sources of a room (Allen and Berkley
1979; Vorländer 2008, *Auralization*, 11.3) that a plugin finds
([acoustics](acoustics.md#image-sources)) and gives with `voice_set_reflections`, up to
`REFLECTIONS_MAX` (24: two orders of a box room).

- **Each image** (`Reflection`): its place and the pressure each band's walls give back,
  R = sqrt(1 - alpha) a wall (eq. 11.37). Heard as the voice from there: attenuation, volume, the
  listener's air or medium, and delayed by its longer path, rounded to the frame. `leaves`, the way
  its path leaves the source, takes a `Directivity`'s gains per band
  (`an_image_takes_what_the_source_sends_its_way`); without it, none.
- **Bands:** the voice's mid at unity (or with `Reflection_Width.Stereo` each channel), after its
  low-pass, split by a fourth-order Linkwitz-Riley crossover at 800 Hz and 8 kHz (with an all-pass
  on the low band), so equal gains lose and add nothing. Each band within 0.6 dB at its middle, the
  others 24 dB or more under (`reflections_test.odin`).
- **Taps** add the bands by their gains, panned by direction, into a ring of `EARLY_FRAMES`
  (8192: 165 ms more of path at most) per bus.
- **The head, on headphones** (`head.odin`, `Reflection_Head`, `mixer_set_reflection_head`; in a
  game `Audio_Output.reflection_head`): what each image becomes at each ear, a delay and a gain of
  each band, worked out as the image moves; the three forms cost the same.
  - `Sphere` (the zero value): Brown and Duda 1998 (IEEE Trans. Speech Audio Process. 6:476):
    Rayleigh's sphere, Woodworth and Schlosberg's time between the ears (eq. 2) and the head-shadow
    filter (eqs. 3-5): up to 6 dB more of the highs at the near ear, 20 dB less at the far.
  - `Pinna`: the sphere and the five echoes of the outer ear of their table I (eq. 8).
  - `Torso`: those and the echo of the torso, the "snowman" of Algazi et al. 2002 (JASA 112:2053)
    fitted to KEMAR (sec. V.A: radius 16.9 cm, its middle 30.9 cm under the head's), as its
    specular reflection above the torso-shadow cone. From overhead it comes 0.57 ms late and its
    first notch falls at 880 Hz, between the 700 Hz of their HRIR and the 1 kHz of their fig. 6
    (`head_test.odin`).
- **Changes** ramp over a chunk; a changed delay fades from its old place to its new; a voice that
  pauses or stops fades them, one that starts has them whole. An image keeps its index while it is
  the same. A delay that moves by `REFLECTION_DELAY_SLACK` (8 frames) or less is kept.
- **Cost** (`Speakers_Reflected`, release, i5-7400; 24 moving images every 10 ms, the worst case):
  22.6 µs a voice each 10 ms (64 voices: 1.94 ms against 0.49 ms). Still, 64 voices add 0.78 ms. The
  plugin gives them to the 8 nearest sources at most.

## A sound that dies faster

`Voice_Desc.fall` (`audio.play`'s `fall`) takes a voice down by that many dB over the length of its
sound, evenly in dB, besides what the sound does. A sound written as a damped sine that ends D dB
down rings with its damping times 1 + fall/D, at any pitch; below 0 it dies slower (`FALL_MIN`). The
`water` plugin gives each liquid's bubbles their own damping this way from three banks. Such a voice
is mixed apart, as one with reflections is.

## Formants of a voice

`formants.odin`: a voice whose vocal tract another gas fills keeps its pitch and moves its formants
by k = c / c_air, as a tract's resonances fall c/2l apart (Fant 1970, *Acoustic Theory of Speech
Production*, p. 61): lower in CO2 (0.77) and SF6 (0.39), higher in helium. `Voice_Desc.formants` (0:
as recorded) and `voice_set_formants`; in a game `engine/audio`'s `Vocal_Tract`, whose `sound_speed`
the `water` plugin writes from the fluid at the entity.

- **Form** (`Formant_Form`, `mixer_set_formant_form`; in a game `Audio_Output.formants`): `Wall`
  (default), Fant's tract whose yielding walls resonate with its cavity at `FORMANT_WALL` (150 Hz,
  p. 131), so the first formant moves less; `Scaled`, each formant by k alone, a hard lossless
  tube; `Off`, as recorded, taking no slot. `Wall` and `Scaled` cost the same.

- **How:** frames of `FORMANT_FRAME` (1024) a quarter apart under a root-Hann window. The envelope
  up to `FORMANT_BAND` (6 kHz, past the five formants of Fant's table 2.31-1) is fitted by selective
  linear prediction (Makhoul 1975, III-C and III-D eq. 69; preemphasis eqs. 87-88; Durbin eqs.
  38a-e) of order `FORMANT_ORDER` (16), in f64 with white noise 60 dB under the frame on its
  diagonal (`FORMANT_FLOOR`, p. 574). Each bin f takes the envelope at f/k over that at f; above the
  band the envelope is that of its edge.
- **Why so:** fitted to the whole band at 48 kHz the model spends its poles on the harmonics; in f32
  a band of 100 dB is no longer a valid autocorrelation.
- **Price:** the voice comes 21 ms late, in the air too, so it never jumps going in and out of a
  gas; a sound's last 21 ms are not heard. `FORMANT_SLOTS` (8) voices at once; one more plays as
  recorded. 49 µs a voice each 10 ms (`Speakers_Sung`, release, i5-7400).
- **Checked** (`formants_test.odin`): k 1 gives the voice back; a vowel [a] of 120 Hz at 0.773 and
  1.3 peaks within a harmonic of each formant times k. Live, the gallery's singers: the envelope
  moves by 0.775 in CO2 (k 0.773) and 0.390 in SF6 (k 0.389).

## Positional audio

Right-handed, Y up, meters: a listener without rotation looks toward -Z with +X to its right. The
direct, binaural and panning effects translate Steam Audio's.

- Closer than `min_distance` the gain is 1; every model fades to 0 before `max_distance`, so a far
  source is not heard rather than heard faintly everywhere.
- **Direct effect.** One gain and a three-band EQ per voice: its directivity toward the listener,
  air absorption, and `occlusion` blending each band toward `transmission`. The EQ never raises a
  band and is left out near and in sight.
- **Directivity:** a dipole (`weight`, `power`) the same in every band, or a talker (`talker`,
  `Audio_Source.talker`): `TALKER_DIRECTIVITY`, the dipole fitted per band to Chu and Warnock 2002
  (NRC IRC RR-104, appendix, 40 talkers, horizontal plane) within 0.40, 0.97 and 0.39 dB; at 180°
  5.3, 9.1 and 18.9 dB down. Out of the horizontal plane the angle from the axis counts as azimuth.
- **What of a stereo voice reflects** (`Reflection_Width`, `Mixer_Desc.reflection_width`,
  `mixer_set_reflection_width`; in a game `Audio_Output.reflection_width`, a machine setting):
  `Mid` (default) its mid alone, so a wide ambience's side is not in its echoes; `Stereo` each
  channel by its own crossover, panned from the image by atan(spread / 2d) to either side at half
  gain (`a_stereo_voice_reflects_its_side_by_its_channels`). 10 ms of 64 stereo voices with 24
  images, spread 2 m: 2436 µs `Mid`, 3590 µs `Stereo` (+47 %); of 256, 9106 and 14437 µs (+59 %).
- **How deep the EQ goes** (`Eq_Depth`, `Mixer_Desc.eq_depth`, `mixer_set_eq_depth`; in a game
  `Audio_Output.eq_depth`, a machine setting):
  - `Steam_Audio` (default): each band at most 24 dB under the loudest (`EQEffect::normalizeGains`
    in its `direct_effect.cpp`); its three filters miss each band's middle by up to 1.1 dB.
  - `Deep`: the high band down to 72 dB under, by one or two more high shelves of 24 dB at most,
    gains corrected twice for what each filter takes of the others: low and mid within 0.1 dB, high
    within 2.5 dB (`audio/eq_depth_test.odin`). 1.84 m into CO₂, 16 kHz is heard 23.0 dB under
    400 Hz with `Steam_Audio`, 70.0 dB under with `Deep`.
  - Cost (`benchmark_mixing_ten_milliseconds`, release, i5-7400): only a voice whose high band is
    past 24 dB under runs more filters. Within 2.5 m in CO₂, 64 voices: 516 / 1737 µs (speakers /
    headphones) with `Steam_Audio`, 756 (+47 %) / 2042 µs (+18 %) with `Deep`; 256 on speakers,
    2034 and 3084 µs (+52 %). All filters run in one pass (`eq_stages`).
- **The medium of a listener** (`listener_air_set`): the nepers a meter of each band at
  `BAND_MIDDLES` (400 Hz, 2.53 kHz, 16 kHz) and its speed of sound, which delay and Doppler follow.
- **The air** (`audio/air.odin`, `Air`: kelvin, relative humidity, pascals):
  - `air_absorption_at`: ISO 9613-1:1993 as Bass et al. 1995 write it (eq. 2-6, the 0.01275 of
    their 1996 erratum), within 0.15 % of the standard's table 1. Vapor held to 6 %. The standard
    states 10 % from -20 to 50 °C and 50 % above 200 K; past those it is an extrapolation.
  - `air_sound_speed`: Cramer 1993, eq. 15 and table III, vapor by Giacomo's formulas; 0 to 30 °C
    and 75 to 102 kPa, beyond which the nearer edge's speed goes as $$\sqrt{T}$$.
  - `air_bands` takes both at `BAND_MIDDLES`. `AIR_ABSORPTION` and `AIR_SPEED` are those of
    `AIR_STANDARD` (20 °C, 50 %, 101.325 kPa): $$\{2.58, 16.0, 420\} \times 10^{-4}$$ Np/m and
    343.99 m/s. Past about 1.4 m the EQ dulls the highs.
- **The water** (`audio/water.odin`, `Water`: °C, salinity ‰, pH, depth m): `water_absorption_at`
  is Francois & Garrison 1982 (parts I and II, fig. 7), within 0.4 % of their table IV and within
  the 10 % of Ainslie & McColm 1998 (JASA 103:1671, eqs. 1-3). `WATER_ABSORPTION` is that of
  `WATER_FRESH` (20 °C, no salt): 6.5e-6 Np/m at 16 kHz.
- **Other media** give theirs in `phys.Fluid_Properties.sound_absorption`
  ([fluid media](../../mirai-world/references/fluid-media.md)): CO₂ takes 6.3 Np/m at 16 kHz. At the
  bottom of the gallery's CO₂ pit, 2.3 m from its speaker, the high band is 21.0 dB under the low
  with `Steam_Audio` and 62.4 dB with `Deep`, where the gas would take 129 dB.
- **Across the surface of a fluid** (`crossing.odin`): a listener hears a source in another fluid
  along the ray Snell's law bends at the surface, with the pressure transmission of Medwin and Clay
  1998, *Fundamentals of Acoustical Oceanography* (eq. 2.6.11b) and the spreading of its tube of
  rays (3.2.4); at normal incidence it is the boundary transmission, -29.5 dB from air into water.
  The `water` plugin names the bodies of fluid as regions of `Audio_Medium`, so a placed one-shot
  crosses as a source does. `Medium_Crossing` (`mixer_set_crossing`; in a game
  `Audio_Output.crossing`): `Plane_Wave` (default) the bent ray, the same in every band;
  `Evanescent` also the wave past the critical angle (eqs. 2.6.13, 2.6.14) that runs along the
  surface and dies away from it, which brings the lows of a source in the air to a listener close
  under it.
- **Around an edge** (`diffraction.odin`): a source hidden by a body is heard around its edge.
  `Edge_Diffraction` (`mixer_set_diffraction`; in a game `Audio_Output.diffraction`): `Utd`
  (default), the uniform theory of diffraction of a thin screen of infinite edge as Tsingos et al.
  2001 apply it (with Kawai's approximation); `Btm`, the secondary sources of Svensson, Fred and
  Vanderkooy 1999 (JASA 106:2331) along the edge as far as it goes, integrated over time and read
  per band: within 1.5 dB of the UTD on a long edge, fewer lows around a short one, at some 74
  thousand operations a hidden voice and frame; `Off`, only through what hides it.
- **Output.** One `Output_Kind` per mixer. Headphones convolve each voice with the HRTF of its
  direction and come out `BINAURAL_OVERLAP` samples late; speakers pan on the horizontal plane; mono
  plays centered.
- The HRTF is Steam Audio's CIPIC (`audio/hrtf/cipic_124.hrtf`) at `MIXER_RATE`, the only rate the
  mixer renders at. It loads the first time the output is headphones; speakers never pay for it.
- **Near the listener.** Within `near_radius` a voice loses its direction gradually, so a source
  through the listener crosses between ears without a jump.
- Values that are not a number are refused by the voice and listener setters.
- `delay` of a spatial voice starts it later by its distance over the speed of sound; it is not a
  delay line, so a source that moves afterwards only shifts its pitch by Doppler.
- **Listeners.** Up to `LISTENERS_MAX` (split screen), each with the bands its medium lets through
  (`lowpass_bands` under water). A voice is heard from one slot; choosing it belongs to
  `engine/audio`. With more than one, Doppler ignores listener velocity, so switching never jumps in
  pitch.
- A stereo sound with a position keeps its width by its `spread`, meters across it: wide up close
  and a point far away. The default is Unreal's, the width of a pair of speakers; 0 is a point
  source, its channels averaged.

## What it does not do

More than one room reverb, reflections, pathing, baked or convolution reverb from geometry (a room's
length from rays is the `acoustics` plugin), ambisonics, other HRTFs, sounds or output of more than
two channels, and seeking or querying the position of a playing voice.
