# Source from Bash/Zsh. New prompts read a private env file without spawning
# probe utilities. Existing pane shells need this sourced once to opt in.
if [[ -n ${BASH_VERSION:-} ]]; then
    _hlwm_x11_hook_source=${BASH_SOURCE[0]}
elif [[ -n ${ZSH_VERSION:-} ]]; then
    eval '_hlwm_x11_hook_source=${(%):-%N}'
fi
if [[ -n ${_hlwm_x11_hook_source:-} ]]; then
    HLWM_X11_HOOK_HELPER=$(cd -- "$(dirname -- "$_hlwm_x11_hook_source")" && pwd -P)/bin/fix-x11-auth-env.sh
    unset _hlwm_x11_hook_source
fi
hlwm_x11_refresh() {
    local env_file=${HLWM_X11_ENV_FILE:-} helper exports
    if [[ -z $env_file && ${HLWM_X11_HOOK_TRIED:-0} != 1 ]]; then
        HLWM_X11_HOOK_TRIED=1
        helper=${HLWM_X11_HOOK_HELPER:-${HLWM_BIN:-${XDG_CONFIG_HOME:-$HOME/.config}/herbstluftwm/bin}/fix-x11-auth-env.sh}
        if [[ -x $helper ]] && exports=$("$helper"); then
            eval "$exports"
            env_file=${HLWM_X11_ENV_FILE:-}
        fi
    fi
    if [[ -n $env_file && -f $env_file && -r $env_file && -O $env_file && ! -L $env_file ]]; then
        source "$env_file"
    fi
    return 0
}
hlwm_x11_refresh
if [[ -n ${BASH_VERSION:-} ]]; then
    if [[ $(declare -p PROMPT_COMMAND 2>/dev/null) == 'declare -a '* ]]; then
        if [[ " ${PROMPT_COMMAND[*]} " != *' hlwm_x11_refresh '* ]]; then
            PROMPT_COMMAND=(hlwm_x11_refresh "${PROMPT_COMMAND[@]}")
        fi
    elif [[ ";${PROMPT_COMMAND:-};" != *';hlwm_x11_refresh;'* ]]; then
        PROMPT_COMMAND="hlwm_x11_refresh${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
    fi
elif [[ -n ${ZSH_VERSION:-} ]]; then
    autoload -Uz add-zsh-hook
    add-zsh-hook -d precmd hlwm_x11_refresh 2>/dev/null
    add-zsh-hook precmd hlwm_x11_refresh
fi
