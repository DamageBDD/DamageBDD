# DOOM Eternal on Arch Linux with CPU Vulkan

This is an experiment for an existing, licensed Steam installation of [DOOM Eternal, app 782330](https://store.steampowered.com/app/782330/DOOM_Eternal/). Use native Arch Steam with a current Proton version and the Steam Linux Runtime. The game uses Vulkan. Mesa lavapipe performs the software rendering here. The ECAI PTX translator has no role in this path.

Expect software rendering to be slow. The title can reject a CPU Vulkan device or require unavailable features or memory. A successful probe only confirms that the local Vulkan tools can use the software driver. OpenGL tests and PTX timings say nothing about the game's frame rate. This package contains no game files and changes no game binaries, Steam configuration or system driver settings.

## Using ERM Games

For one launch at a time, use **Copy** on the DOOM Eternal page in ERM Games. The equivalent command is `"${XDG_DATA_HOME:-$HOME/.local/share}/erm/games/ecai/erm-ecai-launch" --print-option 782330`. Save any previous launch options, paste this single line into Steam and close Properties before using **Launch with ECAI**. With no pending request, Steam calls its original command. The following instructions for `--print-options` are for standalone, always-on software launches only.

## Install and probe

Enable the multilib repository if needed for Arch Steam. Install or update the packages below. The full system upgrade can update other installed packages too.

```sh
sudo pacman -Syu --needed vulkan-swrast lib32-vulkan-swrast vulkan-tools vulkan-icd-loader lib32-vulkan-icd-loader
```

Keep the kit in a stable directory accessible to Steam. Run these commands from its root in an ordinary terminal on the graphical desktop. No Steam process or ECAI build is needed for this check.

```sh
chmod +x ./doom-eternal.sh
./doom-eternal.sh --check
./doom-eternal.sh --print-options
```

The launcher probes `vulkaninfo --summary` twice. First it pins the local Mesa manifest using `VK_DRIVER_FILES`. Next it removes the absolute override and checks the portable `VK_LOADER_DRIVERS_SELECT=lvp_icd*` filter. Each probe must list exactly one CPU device named llvmpipe or lavapipe. It then runs `vkcube --c 30` with the filter. Let the cube close by itself. Any missing tool, missing display, wrong device, failed command or timeout stops the attempt.

## Opt in for this game

1. In Steam, select DOOM Eternal → Properties → Compatibility. Select a current Proton release.
2. In Properties → General → Launch Options, save any existing text elsewhere and paste the entire line printed by `--print-options`. Retain its escaping and literal `%command%`. The line runs this script with `--steam` and Steam's original command and arguments.
3. Press Play. The wrapper checks the app ID, repeats the desktop probes and opens the cube before handing off to Steam's command. The cube can appear briefly each launch. To undo this, clear the launch option or restore the previous text.

The wrapper keeps the manifest filename filter for Steam because its container can relocate driver files. It avoids passing the host's absolute manifest path into that container. Use a recent loader and Steam runtime. An older loader may ignore the filter, and the container can change the Vulkan devices it exposes. A driver selection request cannot guarantee hardware isolation. If choosing a hardware GPU would be unacceptable, stop at the standalone check.

## Inspect the evidence

Every invocation that runs checks prints a new private directory. To inspect the most recent attempt in Bash, run

```bash
base="${XDG_STATE_HOME:-$HOME/.local/state}/ecai/doom-eternal"
run=$(find "$base" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort | tail -n1)
cd -- "$base/$run"
cat launcher.log
grep -E 'device(Type|Name)|driverName|apiVersion' explicit.txt filtered.txt
cat explicit.err filtered.err vkcube.log
grep -iE 'llvmpipe|lavapipe|lvp_icd|physical device|selected.*device|using.*driver|VK_ERROR|failed|fatal' \
  steam.log steam-782330.log | tail -n 100
```

- **Preflight**. Inspect the summaries and cube log. A stop message in `launcher.log` explains which stage failed. `--check` ends before Steam and creates no Steam logs.
- **Handoff**. The handoff message says the wrapper is about to execute the supplied command. `steam.log` captures the command's stdout and stderr, including requested Vulkan loader diagnostics. Proton may additionally emit `steam-782330.log`. A crash before Proton starts, or an inaccessible log directory inside the container, can leave a log absent.
- **Actual device**. Look for the game process selecting or creating a device on llvmpipe or lavapipe. A manifest found during enumeration, a line from an overlay or a CPU name in the standalone probes is insufficient. If device selection is ambiguous, report it as unconfirmed. Stop if the game selected a physical GPU.
- **Gameplay**. Confirm the title reaches its menu and a playable level with visible frames and working input. Only report FPS measured during that gameplay. A successful process exit alone proves neither rendering nor performance.

Diagnostic logs can be large and can contain usernames, paths and process arguments. Review before sharing. Remove the launch option after testing to stop logging.

## Verification and references

`python3 tests/doom-launcher.py` exercises launcher decisions, command quoting, logging and failure handling using local fixtures. This is separate from the real graphics probe. The development environment lacked Vulkan tools and an ICD, so the real check stopped before rendering. Neither this Steam title nor its performance was verified there.

- Arch package contents for [64-bit lavapipe](https://archlinux.org/packages/extra/x86_64/vulkan-swrast/files/), [32-bit lavapipe](https://archlinux.org/packages/multilib/x86_64/lib32-vulkan-swrast/files/) and [Vulkan tools](https://archlinux.org/packages/extra/x86_64/vulkan-tools/files/).
- Khronos [driver selection and filtering](https://github.com/KhronosGroup/Vulkan-Loader/blob/main/docs/LoaderDriverInterface.md#driver-filtering) requires a loader built with Vulkan headers 1.3.234 or later for filename filtering.
- Valve's [Proton launch options and logging](https://github.com/ValveSoftware/Proton#runtime-config-options) and [Steam Runtime driver filter discussion](https://github.com/ValveSoftware/steam-runtime/issues/558).
