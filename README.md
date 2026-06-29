# flushdns

> Passwordless DNS cache flushing for **macOS** and **Linux**.

On a flaky connection you often need to flush the OS DNS cache — but the flush
commands require `sudo`, so you get nagged for your password every single time.
`flushdns` installs a **narrowly scoped** sudoers rule so you can flush the cache
passwordlessly, plus an optional `flushdns` shell alias.

It **auto-detects** your platform and the DNS-cache mechanism in use, then grants
passwordless `sudo` for **only** the detected command(s) — nothing broader:

| Platform | Detected mechanism | Flush command(s) |
|---|---|---|
| macOS | `dscacheutil` + `mDNSResponder` | `dscacheutil -flushcache` && `killall -HUP mDNSResponder` |
| Linux | systemd-resolved (active) | `resolvectl flush-caches` |
| Linux | systemd-resolved (legacy) | `systemd-resolve --flush-caches` |
| Linux | nscd | `nscd -i hosts` |
| Linux | dnsmasq | `systemctl restart dnsmasq` |

Detection order on Linux is top-to-bottom; the first match wins. If no known
resolver is found, the script **fails loudly** instead of silently doing nothing.

> Note: the dnsmasq path uses `systemctl restart dnsmasq`, which clears the cache
> by restarting the service — heavier than a pure flush and causes a brief DNS
> interruption. The other resolvers flush in place without a restart.

## Install

Run from a **real terminal**, as your **normal user** (not with `sudo` — the
script calls `sudo` itself, and **refuses to run as root**). `sudo` needs a TTY
to prompt for your password the first time.

### Clone

```bash
git clone https://github.com/husniadil/flushdns.git
cd flushdns
./install-flushdns.sh
```

### Without cloning

This script edits a file under `/etc/sudoers.d/`, so the **recommended** path is
download → review → run — not a blind pipe to a shell:

```bash
curl -fsSL https://raw.githubusercontent.com/husniadil/flushdns/main/install-flushdns.sh -o install-flushdns.sh
less install-flushdns.sh        # review what it does
bash install-flushdns.sh        # or: bash install-flushdns.sh --print  (dry run)
```

If you accept the trade-off, the one-liner works too — `sudo` still prompts for
your password because it reads from the terminal (`/dev/tty`), not the pipe:

```bash
curl -fsSL https://raw.githubusercontent.com/husniadil/flushdns/main/install-flushdns.sh | bash
```

Pass flags after `-s --`:

```bash
curl -fsSL .../install-flushdns.sh | bash -s -- --print      # dry run, write nothing
curl -fsSL .../install-flushdns.sh | bash -s -- --no-alias   # sudoers rule only
```

> Pipe to **`bash`**, not `zsh` — the script is bash and relies on bash
> behaviour. The interpreter you pipe to is unrelated to where the `flushdns`
> alias is installed; that's detected from your `$SHELL` regardless (so
> `| zsh` buys you nothing and may break).

After install, reload your shell (the script prints the exact rc file to
`source` — e.g. `source ~/.zshrc` for zsh, `~/.bashrc`/`~/.bash_profile` for
bash) and flush DNS with:

```bash
flushdns
```

## Usage

```bash
./install-flushdns.sh                # install sudoers rule + flushdns alias
./install-flushdns.sh --no-alias     # install sudoers rule only
./install-flushdns.sh --print        # dry run: show what would be installed (no sudo)
./install-flushdns.sh --schedule 30m # run the flush automatically every 30m
./install-flushdns.sh --unschedule   # remove the automatic schedule
./install-flushdns.sh --uninstall    # remove the rule and the alias
./install-flushdns.sh --help         # show usage
```

## Scheduling (run the flush automatically)

Flush the DNS cache on a fixed interval, no manual `flushdns` needed:

```bash
./install-flushdns.sh --schedule 30m   # every 30 minutes (also: 90s, 2h)
./install-flushdns.sh --unschedule     # stop and remove it
```

- **Backend** — a per-user **launchd agent** on macOS
  (`~/Library/LaunchAgents/io.github.husniadil.flushdns.plist`) or a **systemd
  user timer** on Linux (`~/.config/systemd/user/flushdns.{service,timer}`). No
  root needed to install or remove it.
- **Interval** — `<number><s|m|h>`, e.g. `90s`, `30m`, `2h`.
- **Idempotent** — re-running `--schedule` with a new interval replaces the
  existing schedule (it never stacks duplicates).
- **Requires the sudoers rule first** — the scheduled job runs the flush via
  `sudo` with no terminal, which only works passwordlessly once the rule is
  installed. `--schedule` checks this with `sudo -n -l` and refuses (with a
  clear message) if the rule is missing — run `./install-flushdns.sh` first.
- The job runs the **flush commands directly**, not the `flushdns` alias —
  schedulers don't load your shell's rc, so aliases aren't available to them.

> **Linux note:** systemd *user* timers only fire while you're logged in. To run
> them even when logged out, enable lingering once:
> `sudo loginctl enable-linger "$USER"`.

## How it works

- **Cross-platform** — `uname` selects macOS vs Linux; on Linux the resolver is
  detected via `command -v` + `systemctl is-active`. Absolute command paths are
  resolved at install time so the alias always matches the sudoers rule.
- **Idempotent** — safe to re-run, converges to a single end state:
  - the sudoers file is overwritten with identical content;
  - the alias lives in a **managed marker block** (`# >>> flushdns alias ...`).
    Each install strips any existing block and re-appends a fresh one, so you
    always end up with exactly one block — even if the alias text changes.
- **Safe by design** — validates the sudoers syntax with `visudo -cf` on a temp
  file *before* touching `/etc`, then **re-validates the installed file and rolls
  back** if it fails. A typo can never brick `sudo`.
- **Robust uninstall** — block removal uses fixed-string exact-line matching
  (`awk '$0==marker'`), not regex, so it can't be thrown off by special
  characters in the alias definition. The rc file is rewritten in place,
  preserving its permissions.
- **Scope** — username via `id -un`; sudoers group is `wheel` on macOS, `root`
  on Linux.
- **Shell detection** — the alias targets your *interactive* shell, identified
  from `$SHELL` (with a `$PPID`-based fallback if `$SHELL` is empty):
  - `zsh` → `~/.zshrc`
  - `bash` → `~/.bash_profile` on macOS (Terminal opens login shells),
    `~/.bashrc` on Linux
  - anything else (e.g. fish) → `~/.profile` as best-effort, **with a warning**
    that the bash/zsh alias syntax may not apply (for fish, add it to
    `~/.config/fish/config.fish` manually).
- **Self-cleaning** — all temp files are tracked and removed on any exit via a
  trap.

## Requirements

- **Bash** (the script's interpreter) and standard POSIX tools (`awk`, `sed`,
  `install`, `visudo`).
- **Linux**: `/etc/sudoers.d/` must be included from `/etc/sudoers`
  (`#includedir /etc/sudoers.d` — the default on modern distros).
- The detected DNS-cache service should actually be the one your system uses; if
  you run an unusual resolver, the script will report that nothing was detected.

## Security

The NOPASSWD grant is intentionally limited to the exact detected command(s)
with their exact arguments. Adding any other flag makes `sudo` prompt for a
password again — that's the security boundary, not a bug. Never broaden this to
`NOPASSWD: ALL`, which would grant full passwordless root.

Review the script before running it — it edits a file under `/etc/sudoers.d/`.
Use `./install-flushdns.sh --print` to see exactly what would be written, without
writing anything.

## License

This is free and unencumbered software released into the **public domain** under
the [Unlicense](UNLICENSE).
