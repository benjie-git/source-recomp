# Back taps: detector, recordings and dataset

How Portal 2 and Portal on iPhone turn a tap on the back of the phone into a
portal shot. For players, [ios.md](ios.md#back-taps) is enough; this page is for
tuning the detector (`runtime/ios/back_tap.c`, tested by
`tests/checks_back_tap.c`).

[How a tap is detected](#how-a-tap-is-detected) · [Thresholds](#thresholds) ·
[Raw recordings](#raw-recordings) ·
[Tap dataset](#tap-dataset-guessed-labels) · [Log](#log)

## How a tap is detected

1. **Opening.** A candidate opens at half the thresholds: user acceleration and
   its sample-to-sample change (jerk), or a sudden change in rotation around x.
2. **Verdict**, 100 ms later, against the full thresholds, on either of two
   paths:
   - acceleration: 0.10 g and 6 g/s;
   - gyroscope: 0.06 g, 6 g/s and 0.30 rad/s of rotation, with the phone still
     just before. On the left, the index finger rotates the phone (0.4 to 0.7
     rad/s) while barely accelerating it (0.07 to 0.10 g).
3. **Side**, from a score: 0.5 × the brief rotation around the device's x axis
   (vertical in landscape), plus the rotation around z relative to the screen
   (the tapping hand pivots the phone within its own plane: z > 0 for a left
   tap, in both landscape orientations). A "lateral" fallback, for a tap on the
   edge of the phone, uses the sign of the y acceleration.
4. **Click**: press, then release after 50 ms and at least two frames.

A candidate is rejected when:

- a menu is open or the overlay is hidden (up to 80 ms before the peak);
- a touch starts or ends within ±80 ms;
- the phone was shaken, or gravity changed, before the peak;
- the phone lies flat, screen up (gravity z < -0.95).

<details>
<summary>Details of the side and agitation rules</summary>

- The score's x axis follows the screen orientation, or gravity as a fallback
  when the orientation is unknown. The Duo's inner display turns the sensor
  frame a quarter turn, see [ios.md](ios.md#sdk-uiscene-and-the-iphone-duo).
- The score is right for 79 of 79 labeled taps, versus 72 of 79 with x alone
  (taps near a corner, phone flipped).
- Agitation is measured over a 300 ms window, looking back as far as 600 ms and
  skipping the 250 ms that follow the two previous candidates. In the 50 ms just
  before the peak, their vibration must have dropped below 25 % of the peak,
  otherwise it counts as a jolt.

</details>

<details>
<summary>Calibration (26 October 2026, iPhone 15 Pro Max)</summary>

- With `P2_BACKTAP_LOG=1`, 30 out of 30 back taps were on the correct side in
  both landscape orientations.
- The hand makes the phone vibrate 50 to 100 ms after the tap, hence the relaxed
  duration limit. CoreMotion delivers 100 Hz at most.
- Hard taps peak 30 to 40 ms after they start and make the phone vibrate for
  more than 150 ms: the rise-time criterion was dropped, and vibration is
  excluded for 250 ms (0.03 to 0.04 g RMS measured beyond that).
- A back tap has a_z < 0 at the peak, a tap on the screen a_z > 0.
- Taps on the edge of the phone have not been tried.

</details>

> [!NOTE]
> Known limitation: the first jolt of a sudden movement from rest looks like a
> tap. Filtering it out would delay every shot.

**When the sensors run.** Only while a tap can be accepted: they stop after 2 s
in a menu or with the overlay hidden for a controller or keyboard, at once when
the app becomes inactive, and restart as soon as the game is back (log:
`[ios] tapes au dos : capteurs arrêtés` / `en marche`). The first 150 ms after a
restart count as menu time, so the touch that closed the menu (handled by SDL,
not the overlay) cannot fire a portal. Recordings and the dataset therefore have
gaps in menus; dataset labels still pending when the sensors stop are written
when they restart.

## Thresholds

| Variable | Default | Purpose |
|---|---|---|
| `P2_BACKTAP_ACCEL` | 0.10 g | minimum acceleration peak |
| `P2_BACKTAP_JERK` | 6 g/s | minimum jerk |
| `P2_BACKTAP_ROT` | 0.08 rad/s | minimum rotation score to decide the side |
| `P2_BACKTAP_SIDE_X` | 0.5 | weight of rotation around x relative to rotation around z (`100`: x only, the old rule) |
| `P2_BACKTAP_GYRO_ACCEL` | 0.06 g | gyroscope path: minimum acceleration peak |
| `P2_BACKTAP_GYRO_ROT` | 0.30 rad/s | gyroscope path: minimum rotation around x (`99` disables it) |
| `P2_BACKTAP_GYRO_JERK` | 15 rad/s² | gyroscope path: rotation change that opens a candidate |
| `P2_BACKTAP_GYRO_CALM` | 0.03 g | gyroscope path: maximum agitation in the preceding 50 ms (phone still) |
| `P2_BACKTAP_REFRACTORY` | 0.25 s | nothing after a candidate |
| `P2_BACKTAP_TOUCH_GUARD` | 0.08 s | nothing around the start or end of a touch |
| `P2_BACKTAP_FLAT` | -0.95 g | gravity z below this threshold: phone lying flat, ignored (`-2`: never) |
| `P2_BACKTAP_WIDTH` | 0.12 s | maximum peak duration (above 35% of its maximum; measured over 100 ms, so inactive by default) |
| `P2_BACKTAP_AGITATION` | 0.05 g | maximum RMS over the preceding 300 ms (excluding vibration from taps) |
| `P2_BACKTAP_GRAVITY` | 0.12 g | maximum change in gravity over the preceding 200 ms |
| `P2_BACKTAP_INVERT` | 0 | `1`: left and right swapped (on top of the correction the app applies by itself on an iPhone Duo) |
| `P2_BACKTAP_LATERAL` | 1 | tap on the edge of the phone: `-1` reversed direction, `0` ignored |
| `P2_BACKTAP_ZSIGN` | 0 | `±1`: requires this sign of a_z at the start of the peak (back vs. screen) |
| `P2_BACKTAP_HOLD` | 0.05 s | press duration |
| `P2_BACKTAP_HZ` | 200 | rate requested from CoreMotion (100 Hz obtained on iPhone 15 Pro Max) |

`P2_TOUCH_CONTROLS=0` also disables back taps.

## Raw recordings

To tune the thresholds on the Mac, record the samples and touches on the phone:

- Settings > Portal 2 > Record taps writes one dated file per launch in
  `Documents/backtap/`, visible in the Files app;
- or set `P2_BACKTAP_RAW=Documents/backtap.raw`.

Then replay the file, with the same `P2_BACKTAP_*` variables:

```sh
cc -O2 -o build/backtap-replay tools/backtap_replay.c -lm
build/backtap-replay backtap.raw
```

## Tap dataset (guessed labels)

While Record taps is on (or with `P2_BACKTAP_DATASET` set), the game also keeps
a dataset of candidates, labeled from what the player does next. It is
groundwork for a detector that learns from each player
(`runtime/ios/backtap_dataset.c`, tested by `tests/checks_backtap_dataset.c`).

A second detector with a wider gate (a quarter of the thresholds instead of
half; `P2_BACKTAP_WIDE`) runs next to the game's, so taps too soft to reach the
game's detector are recorded too. Each candidate becomes
one CSV line in `Documents/backtap/dataset.csv`, kept across sessions: the
detector's features, the raw sensor window (0.35 s before the peak to the
verdict, 100 ms after), and a label set 1.5 s later:

| Label | Rule |
|---|---|
| `fired` | the game fired within 60 ms of it |
| `wrong_side` | fired, then the other portal 0.2 to 1.2 s later with the camera still (under 60 mouse counts, ~4°): probably the wrong side, the label side is the other one |
| `missed` | not fired, at least half the game's thresholds (acceleration or x rotation), and a shot follows 0.2 to 1.0 s later: probably a missed tap tried again; one per shot, the strongest |
| `after_fire` | not fired, less than 1.5 s after a shot (hand rebound) |
| `quiet` | none of the above: probably not a tap |

### Correcting a label

The ✗ button (top right, left of pause; only while the dataset is on, so never
with Record taps off) lets
the player say "that was wrong". Its meaning comes from context, and it takes
precedence over the guessed labels:

| Label | Rule |
|---|---|
| `user_false` | a shot less than 2.5 s before the press, with no other shot in between, and the other portal does not follow within 2 s: false detection |
| `user_wrong_side` | same, but the other portal follows within 2 s of the press: wrong side, the label side is the other one |
| `user_missed` | no shot in the 2.5 s before the press: the strongest candidate of that window (not a rebound, not within 100 ms of a touch, since pressing the button shakes the phone) was a missed tap, on the side of the shot that follows within 2 s if any |

Labels are therefore written 4.8 s after the candidate (2.5 s + 2 s, plus the
game detector's verdict delay). With several presses, the first one that
applies counts.

These labels are hints, not ground truth: the columns `prev_dt`, `next_dt`,
`next_side` and `next_look` keep the timing and camera motion to the
neighbouring shots, so labels can be recomputed with other rules offline.
Replaying the 2026-10-26 recordings (25 minutes, mostly calibration) gives
about 2.5 candidates per second, 13 shots a minute, 0.6 `wrong_side` and 5
`missed` a minute; the file grows by about 30 MB per hour of play.

### On screen

The FPS counter shows a third line, `DATA taps/corrections Xreported`:
examples labeled as taps (`fired`, `missed`, `wrong_side`, `user_wrong_side`,
`user_missed`), corrections (`missed`, `wrong_side` and every `user_*`), and
those reported with the ✗ button, counted over the whole file. The line turns
yellow for a second when ✗ is pressed; the X count goes up about 5 s later, and
not at all if no candidate matched (a missed tap too soft even for the wide
detector). Raw recordings also log presses (`f` lines) and each change of display on a Duo
(`w` lines: 1 on the inner display, whose sensor frame is turned a quarter
turn), which the replay tool reads.

### Variables and export

| Variable | Default | Purpose |
|---|---|---|
| `P2_BACKTAP_DATASET` | on with Record taps (`P2_BACKTAP_RAW`), off otherwise | `1` turns it on in `Documents/backtap/dataset.csv`, a path (relative to HOME) turns it on there, `0` keeps it off even with Record taps |
| `P2_BACKTAP_TAG` | empty | written on every line, to mark a session with known intent (e.g. `left-only`, `no-taps`) |
| `P2_BACKTAP_WIDE` | 0.25 | fraction of the thresholds that opens a candidate of the wide detector |

`tools/ios_device.sh backtap` copies the file to
`build/ios/device/backtap/dataset.csv`; `P2_BACKTAP_DATASET=<file.csv>
build/backtap-replay <recording>` builds the same file from a raw recording
(without camera motion, the `wrong_side` rule ignores the camera).

## Log

With `P2_BACKTAP_LOG=1`, each candidate is one line, in French:

`[ios] tape <s> : pic, (x y z), secousse, rotation x y z, montée (délai du
maximum), durée, avant (agitation), gravité (variation, puis vecteur), toucher
(écart en ms), orientation -> côté ou raison du rejet`

That is: tap, peak, (x y z), jerk, rotation x y z, rise (time to maximum),
duration, before (agitation), gravity (change, then vector), touch (gap in ms),
orientation -> side or rejection reason.
