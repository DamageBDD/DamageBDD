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

## Build a plan on your own or with a trainer

From **Training plan**, select **Edit plan**. If you have an unfinished draft, select **Resume draft** instead. Finish or discard an active session first. The editor works with the Demo or an imported program. You can create your own cycle without a spreadsheet.

1. Choose **Solo** or **With trainer** in the editor. For a shared review, enter the trainer's name. You can start a draft on your own and switch to **With trainer** later.
2. Choose **New cycle** for a blank Week 1, Day 1, or **Browse** to change an existing cycle, week or day. Use **Rename cycle** to give the block a name.
3. Use **Add day**, **Edit day** or **Copy day**. Enter a week, an optional variant such as A or B, and the day number. Add a title and instructions. Changing the week or number moves a day to an unused slot. Use **Save to draft** to keep the form.
4. Select **Add movement** to enter a new lift. Or choose **From plan**, search by name and choose **Use targets**. The picker offers one example per movement, starting with the current day and cycle. Check the suggested targets before saving.
5. Enter sets, reps or time, load, target RPE and a cue. Use a blank set count for open sets. Reps can be a range such as `8-10`, a per-side count such as `8ea`, or a hold such as `30s`. Use **Edit**, **Copy**, the up and down arrows or **Remove** on a row. Each day needs a movement before publishing.
6. **Copy week** copies the selected week's days and movements into an unused week number. If the source is Week 4B, only variant B is copied. The destination has no variant. Set new targets on the copies. Copies start without workbook results or previous session feedback.
7. Choose **Review plan**. Step through **Next change** to check all affected days. Then select **Publish plan** or **Trainer approval & publish**. The latter records the trainer's name on this device. There is no remote invitation or identity verification. You can run either plan solo or with a trainer.

For example, to add a fourth day to Week 1, select **Add day**, enter week `1` and day `4`, give it a title and choose **Save to draft**. Add a movement or reuse one from the plan. Review and publish, then choose your session mode on the training screen.

Completed edits are saved locally as a draft. Use **Save draft & exit** to leave the editor and train from the published version. Text in a form is only saved when you submit it. **Discard draft** removes all unpublished changes after confirmation. Removing a day or cycle from a draft has no effect on finished sessions. Publishing replaces the current plan, so review deletions first.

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

Editing in Gym keeps the original program file intact. Published cycles and a single draft share the program's local state and history. A saved workout keeps the original day instructions, targets, cues, plan revision and planning mode. Exports include these details. Reordering a movement preserves its last trainer cue. Renaming or copying a movement gives it a fresh identity.

Importing a different workbook prescription selects a separate local plan and history. Restoring the original program restores its local edits and log. Renaming the same workbook leaves its history intact. Existing standalone GymApp state and old Org and CSV files are left in place. The old automation functions based on a single completion flag per movement are not mapped to individual sets.

```erlang
{ok, Pid} = gymapp_gtkgs:start().
{ok, Pid} = erm_workout:show().
erm_gym:status().
erm_gym:close().
```

The older `erm_workout:show_legacy().` and `erm_workout:close_legacy().` commands open and close the same GTKGS Gym window. Existing workout logs are preserved.

Run `sh apps/erm/test/gym_isolated/run.sh` from the checkout to exercise conversion, plan editing and approval, solo and supervised logging, corrections, persistence and export in a temporary home.
