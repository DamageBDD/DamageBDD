# ERM local Pinentry

Use one installed GnuPG Pinentry frontend for GPG passphrases and local sudo
requests. Each invocation opens a fresh process. Passwords stay off the
dashboard, the ERM message bus, command arguments, environment and disk.

## Build on Arch Linux

Install a C toolchain, make, pkgconf, libassuan, libgpg-error and pinentry
with its GTK runtime (gtk3 on current Arch). Tests also use Python 3.
Run these commands from the project root on the desktop host.

```sh
cd apps/erm/priv/pinentry
make
make test
sudo make install
```

The default installation places a regular executable at
`/usr/local/libexec/erm-pinentry` and a relative symlink named
`/usr/local/libexec/erm-askpass` beside it. Neither needs setuid or a
sudoers exception. To inspect the files before installation, use
`make install DESTDIR="$PWD/stage"` as an ordinary user.

The first available root-owned executable in /usr/bin wins. The order is
pinentry-gtk, pinentry-gtk-2, pinentry-qt, pinentry-gnome3. To prefer Qt,
use `make clean && make CPPFLAGS=-DERM_PREFER_QT` before installing.
Check that the preferred frontend runs with `/usr/bin/pinentry-gtk --version`
or the equivalent Qt command. Missing shared libraries, a broken display or
a cancelled dialog end the request. The adapter never prompts again after
a frontend fails.

## GPG agent

To opt in, edit `gpg-agent.conf` in the directory printed by
`gpgconf --list-dirs homedir`. Keep one active pinentry-program directive
and save any previous setting for rollback.

```text
pinentry-program /usr/local/libexec/erm-pinentry
```

Reload your own agent and update its display from the graphical session.

```sh
gpgconf --reload gpg-agent
gpg-connect-agent updatestartuptty /bye
```

To undo this change restore your previous directive and reload the agent.
GPG continues to manage its own cache, key identity, repeat prompts and
confirmation dialogs. The selector immediately executes stock Pinentry and
passes the agent protocol through. Without a display it chooses
pinentry-curses or pinentry-tty. For terminal sessions set GPG_TTY from
`tty` when a controlling terminal exists.

## sudo

For a single local action, run the following from a graphical login.

```sh
SUDO_ASKPASS=/usr/local/libexec/erm-askpass sudo -A -k -- /usr/bin/id -u
```

Use the symlink name exactly. sudo still controls authorisation, policy
and retries. The prompt always identifies sudo and ignores caller-provided
text. This mode targets conventional password authentication. Use your
normal terminal flow for customised PAM conversations or MFA challenges.
Cancel an unexpected request. A window title cannot prove who requested it.

The sudo adapter uses libassuan to request a single response with a
120-second Pinentry timeout. It disables tracing and core dumps, locks and
wipes its response buffer, and writes only a successful single-line reply
to the askpass pipe. There is no terminal fallback for sudo -A and no
shared passphrase cache. Locked-memory restrictions can prevent a prompt.
The graphical helper belongs in the user's interactive session. Leave
NoNewPrivileges in place on the standalone ERM service.

## Checks

`make test` runs a synthetic Assuan peer, checks cancellation after partial
data, escaped and split records, invalid bytes, excessive size and refusal
to write to a file. It also probes a real terminal frontend with GETINFO
version when available. No test needs sudo, an unlocked key or a password.
