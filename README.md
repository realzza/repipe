# repipe

Gets a 6K / high-refresh monitor back to full refresh rate on an Apple Silicon Mac after a second monitor "steals" one of its display pipes. No replugging.

## The problem

Some monitors need **two display pipes** for their fast modes (for example 6K at 120 Hz+). With a second monitor connected, this can happen:

1. The big monitor's hot-plug line blips. Typical triggers are switching its input back from a console or another computer, or waking.
2. For that moment macOS thinks it was unplugged and moves the other monitor onto the pipe pair it was using.
3. The big monitor comes back with **one pipe**. It is now capped at 60 Hz, and the fast modes are gone from System Settings.
4. The only known fix is to unplug the *other* monitor for 10 seconds.

`repipe` notices this state and asks macOS's display manager to re-plan the pipes. Your monitor is back at full refresh rate a few seconds after it reconnects. Both screens blank for about half a second while that happens.

```
                ufp0 (DCP, ≤5120 wide)   ufp1             ufp2
normal          other monitor            big: main        big: peer
after the blip  –                        other monitor    big, alone → 60 Hz
after repipe    other monitor            big: main        big: peer
```

## Requirements

- An Apple Silicon Mac. Tested on a Mac mini M4 (Mac16,10) running macOS 27.2.
- Exactly two external displays: one that can use two pipes (AED reports it with a max pipe count of 2) and one ordinary display.
- Xcode or the Command Line Tools, to build.

Tested with a Samsung Odyssey G8 G80HS (6K, DisplayPort) and a Samsung Smart Monitor M8 (HDMI).

## Install

```sh
git clone https://github.com/realzza/repipe && cd repipe
make
./repipe status        # what macOS's display manager sees right now
./repipe check         # dry run; nothing changes on screen
./repipe install       # run `repipe watch` at login (LaunchAgent local.repipe)
```

`install` points the LaunchAgent at the binary's current path, so keep the clone where it is, or run `make install` to copy the binary to `~/.local/bin` and install from there. The log is `~/Library/Logs/repipe.log`. Remove the agent with `./repipe uninstall`.

## Commands

| command | what it does |
|---|---|
| `status` | displays, pipe counts, AED's allocations, and whether a pipe is stolen |
| `check` | dry run of the repair (AED's test-only mode); nothing changes |
| `fix` | repair now if a pipe is stolen, then restore the remembered mode |
| `watch` | stay running; check after every display change and wake |
| `install` / `uninstall` | LaunchAgent that runs `watch` at login |

macOS often brings the monitor back at a 60 Hz mode even when it has both pipes. `watch` remembers the mode you pick while the monitor has all its pipes, and puts it back after a reconnect or a repair. Pick your mode once in System Settings.

## How it works

Short version (full details, kernel logs and struct layouts are in [docs/how-it-works.md](docs/how-it-works.md)):

- At the blip, WindowServer asks the kernel's display manager (**AED**, `AppleDisplayManager`) to "rearrange" the other monitor. WindowServer rates its max width (7680, for a 4K monitor's HiDPI modes) above what its DCP pipe allows (5120), so AED moves it onto the now-free pipe pair.
- AED's rearrange only ever moves a display *toward* a pipe pair and skips dual-pipe displays, so nothing moves it back. Asking for a bigger allocation only records a modeset intent that WindowServer never acts on.
- AED has a **mapping-set** call (`AppleDisplayManagerMappingSet`, `set_config` in the kernel). It takes a pipe count per display and makes the display crossbar re-plan in one transaction. repipe asks for *other monitor: 0 pipes, big monitor: 2 pipes*. The crossbar gives the big monitor the pipe pair, then reconnects the other monitor to the free DCP pipe by itself, in about 0.6 s.
- The call has a test-only mode, and repipe always does a dry run first.

A pipe only counts as stolen when the dual-pipe display runs on fewer pipes than it can use **and** AED reports that no display can grow. A display that is on one pipe because its mode needs only one is left alone.

## Caveats

- This uses **private, undocumented** macOS interfaces, found by reverse-engineering the kernel. A macOS update can change or break them. Run `repipe check` after updating.
- It repairs the steal after it happens; it can't prevent it. During the rearrange, AED drops the pipes of the display that blipped.
- Both screens blank for about half a second during a repair.
- One repair attempt per steal. If it fails, repipe logs it and leaves things alone, so unplugging the other monitor for 10 s still works as before.
- Not affiliated with Apple or Samsung. Use at your own risk.

## License

MIT
