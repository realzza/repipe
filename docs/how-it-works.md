# How it works

These notes come from the unified log (`log show --info --debug`, process `kernel` and `WindowServer`) and from disassembling the running kernel's `AppleDisplayManager` and `AppleDisplayCrossbar` code. Machine: Mac mini M4 (Mac16,10, T8132), macOS 27.2. Displays: Samsung Odyssey G80HS (6K, dual pipe, DisplayPort on a USB-C port) and Samsung Smart Monitor M8 (single pipe, HDMI).

## Pipes on this machine

The display crossbar connects **ports** (DFPs) to **display pipes** (UFPs). `ioreg` shows its state as `current-state` on `AppleT8132DisplayCrossbar`:

```
"dfp" = ("0:ufp0,0-dfp0,0", "0:ufp1,0-dfp3,0")   pipe → port
"ufp" = ("0:ufp2,0-ufp1,0")                       ufp2 is the peer of ufp1
```

| pipe | driver | width limit |
|---|---|---|
| ufp0 | DCP (`disp0`) | 5120 |
| ufp1 | DCPEXT0 (`dispext0`) | 6144 alone, 7680 with its peer |
| ufp2 | DCPEXT1 (`dispext1`) | 6144, or peer of ufp1 |

The G80HS's 120 Hz+ modes need ufp1 plus peer ufp2. In the normal state the M8 sits on ufp0. (The IOAV crossbar log names the pipes `dispext0`–`dispext2` for ufp0–ufp2.)

## What happens at the steal

Trimmed kernel and WindowServer log, with the G80HS switching back from a console input:

```
00:19:10.171 dispext0: Dualpipe tear down                            ← G80HS hot-plug line falls
00:19:10.674 WindowServer  RearrangeDisplays FB ID:0 Max Width :7680 Max BW:19906
00:19:10.674 AED: display_rearrange: fb 0 max_width 7680 max_bw 19906
00:19:10.675 HDMI debounce: setting display to zero pipes in re-arrange path
00:19:10.675 update dfp(3,0)=0 option=0x0                            ← AED zeroes the sinkless G80HS
00:19:10.675 disconnect ufp(1,0) from dfp(3,0)
00:19:10.675 update dfp(0,0)=1 option=0x44
00:19:10.675 disconnect ufp(0,0) from dfp(0,0)
00:19:10.675 connect ufp(1,0) to dfp(0,0)                            ← M8 moves onto ufp1
00:19:10.760 connect 0:dispext2,0 -> atc3,0                          ← G80HS port gets ufp2, alone
00:19:12.640 setDisplayHints: failed to allocate peer ufp for mainUFP 0x00000002
00:19:13.532 AED display_rearrange: fb 2 dual-capable (pipes 1, max 2); skipping rearrange for it
00:19:13.532 no available peer pipe for rearrangement
```

- **Why the M8 moves.** WindowServer asks to rearrange a display when its maximum needs are more than its current pipe gives. It rates the M8 at a max width of 7680: twice its native 3840, the backing width of a "looks like 3840×2160" HiDPI mode. That is more than ufp0's 5120, which is why the M8 lists only modes up to 5120 wide while it sits there. While the G80HS holds ufp1 and ufp2 the request fails. During the blip it succeeds.
- **Why nothing moves it back.** AED's rearrange (`option 0x44`) only moves a single-pipe display to a pipe that has a free peer. It never moves one back to ufp0, and it skips dual-capable displays.
- **Why asking for more doesn't work.** `ValidateAllocationSetEx` and `AllocationSet` for the G80HS answer *"native dual pipe, no reconfig; mode set intent with 2 pipes"*. That only records an intent to grow at the next modeset, and WindowServer never makes that modeset because the G80HS no longer lists modes that need two pipes. `ReconfigComplete` then maps it back to one pipe.
- **Why a replug works.** With the M8 unplugged for 10 s, the kernel's inactive-sink timer releases its pipe. The G80HS gets the pair back, and the M8 returns on ufp0.

Things that don't free the pipe: the M8's standby, an input change on the M8, and turning the M8 off in software (`CGSConfigureDisplayEnabled`). The pipe mapping stays in place through all of these.

## The fix: AED's mapping-set (`set_config`)

`AppleDisplayManagerMappingSet` (in `IOMobileFramebuffer.framework`) reaches AED's `set_config`:

1. It matches each requested display by name and product ID.
2. It sets the requested pipe count on it.
3. It calls the crossbar's `setDisplayConnectionMapping`. That runs in two phases: first it detaches every display whose pipe count changes, then it allocates the detached displays in list order. Only if every step succeeds does it apply the result, and only then if it isn't a test.

Requesting `{M8: 0, G80HS: 2}` in the stolen state gives this (test-only run):

```
set_config: Applied pipe_cnt=0 to Smart M80C (PID:0x1e0) via robust matching
set_config: Applied pipe_cnt=2 to Odyssey G80HS (PID:0x5c7c) via robust matching
update dfp(0,0)=0 option=0x0
disconnect ufp(1,0) from dfp(0,0)
update dfp(3,0)=2 option=0x0
disconnect ufp(2,0) from dfp(3,0)
connect ufp(1,0) to dfp(3,0)
connect peer ufp(2,0) to ufp(1,0) flags 0x0
testOnly with success
```

In the real run, the crossbar's own allocation pass reconnected the M8 to the one free pipe, ufp0, 0.5 s later (`disp0: Plug on non dual pipe device`). No second call was needed. WindowServer then sees both displays reconnect, and the G80HS lists its 120 Hz+ modes again.

The obvious alternative, `{G80HS: 2, M8: 1}`, fails (`no available ufp peer found`). The M8's count doesn't change, so it is never detached, and ufp1 stays taken.

## Interfaces

All are `int f(void *handle, void *buffer)` in `IOMobileFramebuffer.framework`. You get the handle from `AppleDisplayManagerOpenDefault(&handle)`. Integers are little-endian, and the structs are packed.

**`AppleDisplayManagerMappingGet`**: output, 0x2c1 bytes

```
u8   count
16 × { u32 pipes; u32 max_pipes; char name[32]; u32 product_id; }      // 44 bytes each
```

`product_id` is CoreGraphics' model number with its bytes swapped (0x5c7c ↔ `CGDisplayModelNumber` 0x7c5c).

**`AppleDisplayManagerAllocationGetV2`**: output, 0x281 bytes; WindowServer logs the same numbers

```
u8   count
16 × { u32 fb; u64 bw_allocated; u64 bw_available; u64 bw_external_sync;
       u32 width_allocated; u32 width_available; u32 width_external_sync; }   // 40 bytes each
```

When a pipe is stolen, available equals allocated for every framebuffer. A dual-pipe display on one pipe whose peer is free shows `width_available` 7680 against `width_allocated` 6144.

**`AppleDisplayManagerMappingSet`**: input, 0x263 bytes

```
u8   count
16 × { u8 index; u8 pipes; char name[32]; u32 product_id; }   // 38 bytes each, product_id at +34
u8   test_only    // 0x261
u8   identified   // 0x262: 1 = match by name/product_id as given;
                  //        0 = kernel fills them in from `index`
```

After `set_config` the kernel validates the resulting mapping against the request. A **test-only** call that found a plan therefore returns `kIOReturnError` (0xe00002bc): the plan succeeded, and validation failed because nothing changed. A plan that fails returns the crossbar's error, for example `kIOReturnNoResources` (0xe00002be).

## Reverse-engineering notes

- The running kernelcache is at `/System/Volumes/Preboot/<boot uuid>/boot/<hash in active>/System/Library/Caches/com.apple.kernelcaches/kernelcache`. It is an IM4P container around an LZFSE (`bvx2`) stream, which `compression_decode_buffer(…, COMPRESSION_LZFSE)` decompresses.
- The result is an `MH_FILESET`. Its segments are mapped linearly (vm = base + file offset), and `com.apple.driver.AppleDisplayManager` and `com.apple.driver.AppleDisplayCrossbar` are fileset entries. llvm-objdump doesn't read fileset entries directly. Copy a kext's `__text` out, `.incbin` it into a stub object, then fix up the addresses.
- Most of the logic was found by looking up where log strings are used (ADRP/ADD pairs): `set_config: Applied pipe_cnt…`, `update dfp(%d,%d)=%d option=0x%x`, `no available peer pipe for rearrangement`, `testOnly with success`.
