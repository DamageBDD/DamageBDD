# ECAI Robotics Lab for Apitor

In your Junior session choose **ECAI → ECAI Robotics Lab** from the desktop panel
or search for **Apitor** in Applications. The lab ships with ECAI Desktop.
Opening it again shows the same window and preserves the current draft.
The ten experiments start in simulation. Junior can use the Bluetooth setup
and model scanner in **Live kit**. Physical runs require an administrator
to approve one attempt in the desktop's own prompt. Stay in Junior throughout.
Use a standard Junior account without administrator privileges.

## Your first experiment

1. **Predict.** Traffic lights opens with five blocks. Which light will you see
   after yellow? Type your guess before the first step.
2. **Build.** Press **Step** to follow one block at a time. **Continue** runs
   the rest. **Simulate** starts a full playback. **Stop** cancels playback and
   keeps your plan and prediction.
3. **Observe.** After the final block, describe what happened. Click **Save
   trial**. Choose **Notebook** to read the plan, prediction, simulated result
   and your note. Use **Gherkin** to inspect the simulation scenario.
4. **Test a change.** Select the first wait, choose **Replace selected**, set
   the time to 1000 ms and press **Wait**. Write a new prediction. Which colour
   stays on longer? Compare the timer with the last trial.

Use **Up**, **Down** and **Remove** on the selected block. **Undo** restores a
previous plan. **Restore starter** brings back the lesson's original blocks.
**New trial** keeps the blocks and the previous result for comparison. Changing
a completed plan clears the old prediction and result from the new trial.
Save your observation before editing. Each lesson keeps its own unfinished
draft until the window closes. Only saved notes survive closing the lab.

## Experiments without Bluetooth

Keep the hub switched off for manual measurements. Choose
**My kit** for an observation you made yourself. Run the starter simulation
or step to the end to unlock the observation fields. Use **Simulation** when
describing the model alone.

| Experiment | Change or check |
| --- | --- |
| Traffic lights | Lengthen one wait. Which colour lasts longer? |
| Motor pulse | Change the port. Which total changes? |
| Reversing | Try equal pulses in opposite directions, then the same direction. |
| Speed comparison | Keep both times the same and change one speed. |
| Time comparison | Keep the speed fixed and double the second pulse. |
| Wheel mapping | Follow the cables on the powered-off model and label each wheel. |
| Gear ratio | Count the teeth on two meshing gears. Enter the driving and driven counts. |
| Friction | Roll a loose wheel by hand over paper and cloth. Enter the two distances in cm. |
| Signal code | Make a code from two colours and ask a friend to read it. |
| Repeatability | Change the wait between matching pulses. Which values stay the same? |

For gears, the predicted output turns per input turn equal driving teeth divided
by driven teeth. For example, 12 driving 24 gives half a turn. For friction, use
a consistent starting point and push. Repeat the roll to see how much it varies.
The comparison reports a difference in distance. It cannot determine a friction
coefficient. The readings are optional. Leave both blank or fill both with whole
numbers up to 9999. Teeth must be positive.

## Model, data and verification

The ten starters work offline without the Damage or ECAI applications. If
available, ERM uses the ECAI lesson catalogue, fills missing entries and keeps
Junior questions for known starter plans. It can use the Damage simulator.
The local model and Gherkin are checked against Damage when present.

A plan has 1 to 16 blocks and up to 10 seconds of model time. Motor pulses
last 500 to 1000 ms on port 1 or 2 at speeds 1 to 3. Direction 1 adds speed
times milliseconds to the total and direction 2 subtracts it. M1 and M2 show
these symbolic totals. They cannot predict actual travel, rotations or wiring.
Waits last 500 to 2000 ms. The editor offers 500 and 1000 ms presets.
Every simulated trace ends in a stop. Instant blocks have a short visible
playback interval which adds nothing to model time.

The notebook shows up to 20 recent saved trials from
`~/.local/share/ecai/robotics-notebook`. New files are UTF-8 text with mode
0600 in a private directory with mode 0700. The lab can read earlier ECAI
notes. It does not upload, index or execute entries. Keep each prediction and
observation within 4096 UTF-8 bytes. Simulated results and manual observations
are labelled separately. Offline use needs no wallet, remote runner or BLE access.

Run `sh apps/erm/test/robotics_lab/run.sh` from the repository to exercise
the standalone build and GTKGS event path with an in-memory renderer and a
temporary notebook. The scoped EUnit profile also discovers this test via
`erm_robotics_lab_tests`. For the native check open the app, step through
Traffic lights, interrupt a replay, save a trial, and reopen it in Notebook.
Check **Gear ratio** with 12 and 24 and **Friction** with 40 and 25.

## Supervised Robot J experiments

**The Live kit tab can start real motors.** Only use it with an adult present
and controlling the computer and the physical power switch. This integration
has been tested against a simulated BlueZ hub. Check compatibility on your
exact kit before trying movement. Follow the instructions supplied with the kit.

**Only Robot J can run live plans.** The scan can help identify other kits
without connecting to them. See the model guide below. For a possible J the
lab rechecks the selected name and address and requires service F0FF, write
characteristic F001 and notify characteristic F002 on that device. Even a
match cannot establish ownership or firmware compatibility. If unsure, cancel.

### Set up Bluetooth from Junior

1. From **Live kit**, choose **Set up Bluetooth**. The lab starts the system
   Bluetooth service if needed, powers on an adapter if none are powered
   and scans for about five seconds. If the desktop requests permission to
   start the service, an adult can approve that specific change. This grants
   no permission to run the robot. Bluetooth can remain on after closing
   the window. The lab makes no persistent service enablement change.
2. Choose **Scan only** to refresh nearby hubs without changing power or
   starting a stopped Bluetooth service. Close the phone app, keep other
   controllers disconnected and turn on the intended hub only. Keep the
   model secure with wheels clear. No scan connects, pairs or runs blocks.
3. Select the matching row after checking the hub label. If the kit is
   unknown or marked **scan only**, continue with the simulator. Selection
   is always manual. A scan is usable for two minutes within this lesson.
   If it expires, scan again. Switching lessons clears the selection.

### Identify an unknown hub

The results list shows a model estimate, advertised name and address.
Model estimates use the product prefixes in the [community protocol
guide](https://github.com/kaxpur/apitor-ble/blob/main/docs/PROTOCOL.md).
Names are trimmed and sanitised to 32 ASCII characters. The prefix comparison
ignores case. Only nearby entries with signal data and an Apitor name or the
F0FF service are listed.

| Bluetooth name begins with | Likely model | Live controls |
| --- | --- | --- |
| ApitorTJ | Robot J | Requires selection, simulation, service checks and adult approval |
| ApitorTX | Robot X | Scan only |
| ApitorTS | Robot S | Scan only |
| ApitorTQ | Robot Q | Scan only |
| ApitorTR | Robot R | Scan only |
| ApitorTW | Wheels | Scan only |
| Other Apitor name, or unidentified F0FF device | Unknown | Scan only |

Check the printed kit label or manual and compare the address with your own
device. If a different model or an unknown name appears, use simulation.
Do not guess a profile. The model prefix and kit label are enough to report
a compatibility issue. Keep the full address private. If no device appears,
check that Bluetooth is powered, move the hub closer and scan again. Switch
the hub off when finished. Reopen **Experiment** for the bench test.

### First bench test

1. **Power off.** Secure the chassis with all driven parts clear of the
   bench. Keep hands, hair, clothing and loose parts away. Keep the power
   switch in the adult's reach. Close the phone app and other controllers.
   Do not drive on the floor, lift loads or run unattended.
2. **Predict and simulate.** Start with **Traffic lights**. Check that
   the plan contains only lights and waits. Record a prediction in
   **Experiment**, then choose **Simulate**. You can also use **Simulate
   plan** from **Live kit** and return after it finishes. A valid hub
   selection survives the rehearsal. Leave observation fields blank.
3. **Check the hub.** Open **Live kit** and select your own Robot J if
   needed. An adult should review the address, block list, motor time,
   clearances and power switch before requesting approval.
4. **Ask an adult.** The plan is locked. The adult authenticates in the
   desktop administrator prompt for one simulated Robot J trial. Only use
   the system prompt. Robotics has no password field. The lab waits up to
   60 seconds and never stores a credential. Cancel an unexpected prompt.
   If no prompt appears, keep the hub off and use the simulator.
5. **Run once.** After approval the helper rechecks the address, name and
   services, connects, subscribes to notifications, sends the activation
   frame and requests a motor stop. No blocks start yet. The adult has 15
   seconds after the connection is ready to press **Run once**. The timer
   is visible in the app. **STOP KIT** cancels. A cancellation, a failed
   connection or expiry requires fresh approval. There is no automatic
   reconnection, resumption or replay.
6. **Observe and power off.** Check the light sequence. After the run, switch
   off before handling the model. Choose **Back to experiment**, describe
   what actually happened and save the trial. If the light sequence is
   unexpected, stop testing and check the hub model and firmware.
7. **Only after a successful light check**, try **Motor pulse** on a secured,
   unloaded model. Check for a single 500 ms pulse at speed 1 on the intended
   port. Repeat the simulation and approval procedure. Check direction and
   stop by sight. Switch off before changing wiring, gearing or orientation.
   Keep gear counting and friction measurements powered off.

**If the hub moves unexpectedly, fails to stop or loses Bluetooth, cut power
immediately.** STOP KIT, closing the window, low-power notifications and loss
of the controlling process request a stop where possible. A disconnect,
suspend, crash, firmware issue or delayed write can prevent or delay a stop.
Never wait for software recovery before using the power switch.

### Limits and evidence

The helper validates every plan again. It accepts 1 to 16 blocks, up to
10 seconds of programmed waits and motor pulses combined, and up to 3 seconds
of total motor time. Only motors 1 and 2, directions 1 and 2, speeds 1 through
3 and 500 or 1000 ms pulses are enabled. Each pulse is followed by a motor
stop. Waits range from 500 to 2000 ms. LEDs support off, red, yellow, green and
blue. Hardware timing includes communication and settling delays. These are
software limits on requested actions. They cannot limit a stalled controller.

One approved attempt consumes the current trial. Complete a new simulation
for another attempt. Saving records the simulated plan and result, the last
block requested, the transport outcome and the observer's own text. The
address and authentication data are excluded. An interrupted or uncertain
attempt carries its own label. BlueZ accepts writes without a device response.
Acceptance cannot establish the physical movement, colour or stop. No hardware
test runs from Gherkin, a saved note or a background schedule.

The frame layout follows the repository's `damage_apitor_protocol` and the
[community Robot J protocol](https://github.com/kaxpur/apitor-ble/blob/main/docs/PROTOCOL.md).
See also the [BlueZ GATT API](https://bluez.readthedocs.io/en/latest/gatt-api/).
The standalone Damage commissioning utility remains independent of the lab.

### Desktop integration and troubleshooting

The ECAI Desktop package (`erm-user`) installs the production helper and
`org.damagebdd.erm.apitor.run` policy. Native packages include dependencies
for BlueZ, polkit and a graphical authentication agent. ECAI Desktop
starts an agent in its graphical session. Plasma and GNOME use
their existing agents. A manual tar installation needs the same dependencies
on the target. A freshly installed agent may need the next graphical session
before it starts. The package update is a one-time desktop maintenance
operation. A student does not have to change accounts for setup or trials.

The policy requires a fresh `auth_admin` challenge for an active local seat.
Silent, denied and retained grants are rejected. This replaces the earlier
group and copy-code workflow. The app never adds Junior to any group, runs
as root or takes an administrator password. The system decides which accounts
qualify as administrators. Keep Junior outside that set. An administrator
credential does not establish age or physical presence. The supervising adult
must stay at the switch. This protects the ERM helper only. It cannot restrict
other Bluetooth applications or defend against a compromised desktop.

- **No adapter** — check airplane mode, the Bluetooth hardware switch and
  the adapter connection. Try **Set up Bluetooth** again.
- **Approval unavailable** — check the installed release, active graphical
  session and desktop authentication agent. Keep simulation available until
  the system dialog works. Do not weaken the policy or give Junior admin rights.
- **No hub** — check that only the intended model is awake and nearby. Close
  other controllers. Do not share the address when reporting a model prefix.
- **Interrupted or uncertain** — switch off immediately. Save what was
  observed and check the hardware before another simulation.

Developers can run `sh apps/erm/test/apitor_bluez/run.sh` to exercise the
native helper on a private bus with simulated BlueZ, systemd and polkit
services. The production helper uses the system bus only. The test suite
requires a C compiler, GLib/GIO development files, pkg-config, dbus-run-session,
Python 3 and PyGObject. Production does not require a Python Bluetooth library.
See the [polkit manual](https://polkit.pages.freedesktop.org/polkit/polkit.8.html).
