# Theme & Appearance

Open **Theme & Appearance** from the panel, the applications menu or the settings button in Gym or Shop. In the desktop session, run `erm appearance` or `erm open appearance`. These entry points open the same window.

1. Pick **Damage Dark**, **Midnight**, **Amber Terminal** or **Clean Light**. Midnight uses the original navy and mint colours of the desktop panel.
2. Choose the theme's own accent or pick Mint, Blue, Violet or Gold. Choose a typeface and set app text size from 90% to 120%. **Theme** follows the preset, including the monospace type in Amber Terminal.
3. Check the Gym and Shop sample cards. Only these samples use the draft. **Revert** restores the saved choices. **Defaults** previews Damage Dark at 100% with the theme's accent and typeface.
4. Select **Apply** to update the open windows and save the choices. **Close** drops unapplied changes. A running workout, the current store, the basket and a pending invoice stay open.

## Scope

Gym and Shop use the shared colours, typeface and text size. The ERM panel, application picker and portal file dialog use the shared colours while retaining their fixed X11 text measurements. Separate ERM processes pick up changes within about two seconds. Product images, tray icons, graph data and the white QR backing keep their original colours. Other apps with independent stylesheets, the login screen, the window manager and the system GTK theme are unchanged.

The per-user setting is stored in **$XDG_CONFIG_HOME/erm/appearance.json**, falling back to **~/.config/erm/appearance.json**. The editor saves a complete file by atomic replacement. An invalid file leaves the last successfully applied open styles in place. New windows fall back to the configured preset. A missing file uses the prior ERM theme or the **damage_dark** default. The settings file stores fixed choices only.

## Erlang shell

```erlang
erm_appearance:show().
erm_theme:settings().
erm_theme:set_current(midnight).
erm_theme:save((erm_theme:settings())#{accent := blue, scale := 110}).
erm_theme:save(erm_theme:defaults()).
```

The legacy erm_ui theme selector uses the same save path. wx controls read the selection when created or repainted.

## Adding an ERM window

Register a scoped stylesheet with gtkgs:set_themed_stylesheet/2. Use tokens such as {{bg}}, {{card}}, {{text}}, {{muted}}, {{accent}}, {{on_accent}}, {{font}} and {{15px}}. Use {{accent_text}} for coloured text on normal surfaces and {{on_accent}} on solid accent buttons. Only marked pixel sizes follow text scaling. Providers are global to the renderer, so scope every selector to the window class. Remove the named sheet on close.

Ordinary gtkgs:set_stylesheet/2 providers, including image data, remain literal. Replacing a themed provider with a literal one removes its binding. The settings registry re-renders only bound sheets, avoiding widget recreation. The isolated appearance tests use a deterministic renderer, a temporary configuration directory and a preview store.
