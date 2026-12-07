if [ "$TOUCH_MODE" = 1 ]; then
    tag_names=(main web term code media chat files float)
    tag_keys=(1 2 3 4 5 6 7 8)
else
    tag_names=(1 2 3 4 5 6 7 8 9)
    tag_keys=(1 2 3 4 5 6 7 8 9)
fi

hc rename default "${tag_names[0]}" 2>/dev/null || true

for tag in "${tag_names[@]}"; do
    hc add "$tag" 2>/dev/null || true
done

# Mark float/mobile scratch tags as end tags if present.
hc set_attr tags.by-name.float.at_end true 2>/dev/null || true

Mod=${Mod:-Mod4}

for i in "${!tag_names[@]}"; do
    key="${tag_keys[$i]}"
    tag="${tag_names[$i]}"

    [ -z "$key" ] && continue

    hc keybind "$Mod-$key" use "$tag"
    hc keybind "$Mod-Shift-$key" move "$tag"
done
