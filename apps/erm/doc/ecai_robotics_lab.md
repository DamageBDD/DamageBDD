# ECAI Robotics Lab / ECAI Junior — phase 1
Target: StarLite Manjaro x86_64, existing ERM userspace, GTKGS/GTK4.
No Android, cloud account, payment or Damage node required for local simulation.

## Install and integration
Use the three scoped patches from the bundle in order: damage, ecai, erm.
The ERM CLI catalogue change is based on the local ERM snapshot (commit d7f0301);
the Damage and ECAI modules are additive. No complete live umbrella checkout was
available; apply/review and run full verification on your current main.
The ERM snapshot documents one-app work scopes, so do not import the full patch into
a single app item. For each app:
    erm work new "ECAI Robotics Lab: APP" --app APP
    erm work import /absolute/path/ecai-robotics-APP.patch --to ITEM
    erm work prepare ITEM
    erm work review ITEM
    erm work verify ITEM --profile eunit
    erm work accept ITEM
    erm work queue ITEM
    erm work merge ITEM --profile eunit
Replace APP and ITEM, use the returned ID for each item. Follow your installed
Workbench version if it changes merge-first semantics. Do not bypass failed
verification. Rebuild and deploy with your existing unified **userspace** package;
the full installer script was not available, so no installer manifest was modified.
Restart only the ERM user service/session using the existing installation procedure.
Don't change display manager; no root or reboot needed for the menu entry.

Run as the StarLite's ordinary student account:
    erm open robotics
    sh /path/to/repo/apps/erm/priv/robotics/install-junior.sh

The optional Junior profile is an app menu shortcut only, not a parental-control
system. Keep the existing Manjaro desktop. Verify ERM's user service is in
userspace mode, not a production Damage VM. Do not install production sys.config,
credentials, wallets, SSH keys, distributed Erlang cookies, or payment services.
Create a separate unprivileged child account, no sudo/admin/wheel membership, no
production ECAI secrets. The app only exposes local simulator functions, not
general commands. Existing ERM apps and desktop privileges remain unchanged;
if running the entire ERM app catalogue for a child, review and restrict access
to Workbench, Shop, terminal, shell, signing, privileged services separately.
Do not expose the adult Bluetooth commissioning helper or grant broad Bluetooth
control to the child before checking OS permissions. A menu shortcut alone
cannot enforce device access restrictions.

## Learning workflow
Choose a lesson, tap coloured-light/motor/wait blocks, undo/clear, simulate, see
generated Gherkin and record predictions/observations. Plan limits: maximum 16
blocks, 10 seconds cumulative requested wait/motor time, speed 1-3/12, motor
pulses 0.5-1 second, no motor 3, no loops. Simulator executes symbolic commands
without sleeping, not a physics model. It always appends a stop event. No child
UI hardware control is enabled in this release. Notebook directory mode 0700
and files mode 0600 under ~/.local/share/ecai/robotics-notebook. No sync/export.

The native Erlang API is damage_robotics_plan:validate/1, gherkin/1,
simulate/1 and calibration/1. Damage auto-discovers steps_*.beam in the
inspected snapshot. Do not use the paid execution endpoint for Junior experiments;
the local simulator is free and contains no settlement integration. The
simulator.feature can be exercised in the trusted existing Damage test runner;
actual Gherkin runner end-to-end remains to be tested.
The offline tutor provides curated lesson text; ecai_robotics_tutor:
approved_explanation/3 is an adapter contract for trusted parent-side code,
not a configured remote ECAI endpoint. It forwards only curated lesson text
to an explicitly supplied adapter and returns text, never executable commands.
No notebook contents are transmitted. Configure authentication, transport,
child-safe response handling and a parent-side approval gate before connecting it.
ECAI indexing of notebooks is not wired in this phase; avoid automatic upload.

## Adult-only hardware commissioning (Robot J only)
Reference: https://github.com/kaxpur/apitor-ble/blob/main/docs/PROTOCOL.md (MIT).
Other models and Wheels are not enabled. Do not infer motor direction from kit
name: actual build and wiring determine it. Hardware helper only sends one 500 ms
pulse to M1 or M2 at speed 1–3, with authentication, pre-stop, post-stop,
and best-effort error/signal cleanup. GATT paths and Robot J name are checked.
The helper is a separate native C process using libsystemd sd-bus. A physical
stop is mandatory: a disconnect, OS freeze, SIGKILL or firmware error may
prevent a stop frame reaching the robot. D-Bus latency can extend motion past
the nominal pulse period. Software alone cannot guarantee safe stopping.
No unattended, floor-driving, lifting, accessory motors, obstacle avoidance
or child execution. Keep wheels lifted, clear of fingers/hair and with
power switch accessible; switch off immediately if unexpected movement occurs.

On the adult account only:
    sudo pacman -S --needed bluez bluez-utils base-devel pkgconf systemd
    sudo systemctl enable --now bluetooth
    bluetoothctl list
    bluetoothctl --timeout 15 scan le

Confirm the exact kit and advertised ApitorTJ device. Use bluetoothctl
connect for the selected owned device if necessary to populate the GATT tree,
then inspect with `busctl tree org.bluez`. Read UUID properties with
`busctl get-property org.bluez PATH org.bluez.GattService1 UUID` or
`org.bluez.GattCharacteristic1 UUID`. Select the same device, service F0FF,
write F001 and notify F002 paths. Disconnect the official app and other
controllers. Build using:
    make -C apps/damage/priv/robotics
Run from the trusted adult account (not the child's):
    apps/damage/priv/robotics/apitor_guard ADULT-WHEELS-LIFTED DEVICE SERVICE TX RX 1 1 1
Substitute the four actual object paths. Type y only after checking the lifted
chassis and power switch. Repeat for other motor/direction at speed 1 after
power isolation and rechecking the build. Do not install the binary setuid or
in a child-accessible account; keep it on the parent's machine/account or use
root-controlled group permissions if deploying it. The helper does not
implement device scanning itself, telemetry subscriptions are only enabled
for handshake (notifications are not consumed), and hardware LEDs or full
program execution are not implemented. Calibration API validates an
adult-observed map, but does not persist/sign it or enable physical movement
from the UI. Use the manual hardware feature as a commissioning checklist;
it is deliberately named .feature.manual so automated runners cannot execute it.

## Evidence classes
- simulated: validated symbolic trace; no physical claim.
- transport only: BlueZ accepted writes; does not prove robot moved or stopped.
- learner/adult observation: manual record, not independently verified.
- hardware verified: reserved for measured, reviewed physical evidence; not
  produced by this phase. No hardware was connected in development.

## Validation
OTP 25 isolated compile with warnings as errors and EUnit on the supplied
modules plus the real historical Damage tokenizer. Nine tests passed.
Full umbrella build, GTKGS live rendering, Manjaro package install, native
BlueZ helper build under target headers, and physical Robot J tests pending.
