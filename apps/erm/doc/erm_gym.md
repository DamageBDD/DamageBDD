# ERM Gym

Open **ERM Gym** from the panel or application menu, run `erm gym` in the desktop session, or call `erm_gym:show().` in the running ERM shell. Each route opens the same GTKGS window. Use an ERM build with OTP 27 or newer and its GTK4 renderer. The included three-day **Demo** has its own log.

## Load a training plan

If you already have a converted program, install it outside the checkout. Save a copy of any existing program before replacing it. Close the Gym window and reopen it to load the new plan.

```sh
dir="${XDG_DATA_HOME:-$HOME/.local/share}/erm/gym"
install -d -m 700 "$dir"
install -m 600 ~/Downloads/training-plan.json "$dir/program.json"
erm gym
```

To convert an updated GymApp workbook locally, pass the original XLSX to the importer. Python 3.9+ needs no additional packages. From the source checkout run

```sh
python3 apps/erm/tools/erm_gym_import.py "/path/to/training.xlsx"
```

A packaged release includes the same script in `share/erm-user/`. A second argument chooses the JSON destination. The default is `$XDG_DATA_HOME/erm/gym/program.json`, falling back to `~/.local/share/erm/gym/program.json`. Set `ERM_GYM_PROGRAM` in the ERM service environment to override this path. An explicitly selected missing file or malformed plan produces an error.

The importer expects **Exercises** and **DAY N** in column B, **Week N** headers and groups of **Sets**, **Reps**, **Load**, **Result** and **RPE**. Repeated sections create separate cycles. Repeated week headers have A/B suffixes. The first block is labelled **Current cycle**. The **INFO** sheet supplies the strength and aerobic effort guides. Review **Check** warnings against the named cells. The converter reads saved formula results, interprets Excel date serials in the template's range and result columns, and leaves suspect loads and fractional rep formulas blank. Loads keep the workbook's units. Workbook results stay visible for reference.

## Run a session

1. Select the cycle and week at the top right. Pick the day and check the targets. Repeated lifts retain their individual rows.
2. Choose **Solo** to log your own sets. Choose **With trainer** to share the screen with an in-person trainer. Enter the trainer's name. Select the rest interval, or turn it off.
3. Enter actual reps, load and RPE for each set. **Use targets** fills empty fields with unambiguous reps and load only. A range, a series and a total-reps goal still need a manual count. Enter a number or a per-side count such as `10ea`. For timed targets, enter seconds such as `15s`. Use **Quick RPE** or type a decimal such as `7.5`. Load and effort are optional. Keep load units consistent across sessions. Press Enter to advance through the fields, then Enter on the note to log or confirm.
4. The rest clock starts after logging. Extend it by 30 seconds, restart it or skip it. Select another movement at any time. For a blank set count, log as many sets as needed, then choose **Complete movement**. Use **Undo last set** on the relevant movement to restore its last entry for correction. Clear any new draft first.
5. **Pause** freezes both clocks. Closing the window saves the active session locally. Reopen it and select **Resume**. To abandon it, use **Discard session** and confirm.
6. **Review** shows planned and actual sets. Go back to correct entries. The clock stops during review. A trainer can leave feedback and select **Trainer sign-off**. The next time you train the same workout, you’ll see the most recent trainer cue for each movement, including in solo mode. This records a local acknowledgement on the shared device. It does not authenticate a trainer or provide remote supervision. Only logged sets count. Saving early records skipped and partial movements and drops any unlogged drafts.
7. Open **History** for saved sessions. **Export CSV + Org** creates uniquely named files in `~/Org/workouts/`. The desktop user must own this directory and other users must lack write access.

## Local data and compatibility

The log is stored under `$XDG_STATE_HOME/erm/gym` or `~/.local/state/erm/gym`. Set `ERM_GYM_STATE_DIR` to an absolute directory to override it. Back up both the program and state directory. The single-writer snapshot has a 16 MiB limit per program. Program data, notes and exports stay on this device as ordinary files. Restrict access to the desktop user. New sets are saved before advancing. A failed save shows a warning.

An edited plan has a separate history. Restoring the previous program restores its log. Renaming the same workbook leaves its history intact. Existing standalone GymApp state and old Org and CSV files are left in place. The old automation functions based on a single completion flag per movement are not mapped to individual sets.

```erlang
{ok, Pid} = gymapp_gtkgs:start().
{ok, Pid} = erm_workout:show().
erm_gym:status().
erm_gym:close().
```

The original manual wx grid remains available as `erm_workout:show_legacy().` and `erm_workout:close_legacy().` in a wx-enabled ERM session.

Run `sh apps/erm/test/gym_isolated/run.sh` from the checkout to exercise conversion, logging, corrections, persistence, export and both GTKGS workflows in a temporary home.
