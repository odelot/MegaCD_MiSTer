
# MegaCD_MiSTer — RetroAchievements Fork

This is a fork of the [MiSTer-devel MegaCD core](https://github.com/MiSTer-devel/MegaCD_MiSTer) with modifications to support **RetroAchievements** on MiSTer FPGA.

> **Status:** Experimental / Proof of Concept
>
> This core must be used together with the [modified Main_MiSTer binary](https://github.com/odelot/Main_MiSTer).

## How to Test

Pre-built `.rbf` files are available on the [Releases](https://github.com/odelot/MegaCD_MiSTer/releases) page — no need to compile the core yourself.

1. Download the latest `MegaCD_*.rbf` from this repo's [Releases](https://github.com/odelot/MegaCD_MiSTer/releases).
2. Copy it to `/media/fat/_Console/` on your MiSTer SD card, replacing the original MegaCD core.
3. You also need the **modified Main_MiSTer binary** — download it from [odelot/Main_MiSTer Releases](https://github.com/odelot/Main_MiSTer/releases) and follow its README to set up `retroachievements.cfg`.
4. Set up your MegaCD BIOS and games as described in the [Original Core Features](#original-core-features) section below.
5. Reboot, load the MegaCD core, and open a game that has achievements on [retroachievements.org](https://retroachievements.org/).

## What's Different from the Original

The [upstream MegaCD core](https://github.com/MiSTer-devel/MegaCD_MiSTer) is an FPGA implementation of the Sega CD / Mega-CD system. This fork adds a **RAM mirroring layer** that exposes the 68K Work RAM, MCD PRG RAM and CD Word RAM to the ARM CPU for RetroAchievements evaluation, without changing any existing core behaviour.

### Files Added

| File | Purpose |
|------|---------|
| `rtl/ra_ram_mirror_mcd.sv` | Reads 68K Work RAM and MCD PRG RAM from SDRAM, and CD Word RAM from a read-only BRAM port, on every VBlank and writes requested values to DDRAM using the Selective Address (Option C) protocol, plus a realtime-query mailbox for on-demand single-address reads |
| `rtl/ddram_ra_mcd.sv` | Dedicated DDRAM bridge — translates the RA mirror's toggle req/ack protocol directly to the physical DDRAM bus. No arbitration is needed since DDRAM has no other consumer in this core |

### Files Modified

| File | Change |
|------|--------|
| `MegaCD.sv` | Adds `hardcore` status bit (forces cheats off when hardcore mode is on), instantiates the RA mirror and DDRAM bridge, wires RA as a new read-only channel on the SDRAM arbiter and to the Word RAM read port, and removes the previously-instantiated generic `ddram` cache module — dead code in this core since `use_sdr` is hardcoded to 1 |
| `rtl/sdram.sv` | Adds a 4th, lowest-priority, read-only arbiter channel (`addr3`/`rd3`/`dout3`/`busy3`) dedicated to RA reads, so it can inspect Work RAM / PRG RAM without contending with the existing CPU/DMA channels |
| `rtl/MCD/MCD.vhd` | The two Word RAM banks (`WORDRAM0/1`) become dual-port: port A is the core's, unchanged; port B is read-only, clocked by the RA mirror (`RA_CLK`), and exported as `RA_WORDRAM_A` / `RA_WORDRAM0_Q` / `RA_WORDRAM1_Q` |
| `rtl/bram.vhd` | Adds `dpram_difclk`, a copy of `dpram_dif` with a separate clock per port, because the MCD runs on `clk_sys` and the mirror on `clk_ram` |
| `files.qip` | Adds the two new `.sv` files to the Quartus project |

### How the RAM Mirror Works

The MegaCD RA integration uses the **Selective Address (smart-cache)** protocol, plus a realtime-query mailbox for cheap on-demand single-address polling (gated behind an ARM-armed flag read once per VBlank, so the FPGA doesn't poll DDRAM when RA isn't active).

**Memory exposed:**
- **68K Work RAM** (`$00000–$0FFFF`) — 64 KB
- **MCD PRG RAM** (`$10000–$8FFFF`) — 512 KB, bank-switchable
- **CD Word RAM** (`$90000–$AFFFF`) — 128 KB, the first half of the 256 KB Word RAM in 2M mode (the size rcheevos maps)
- Addresses from `$B0000` up read 0.

**RAM architecture:**
Unlike cores where Work RAM lives in dedicated BRAM, MegaCD already keeps both 68K Work RAM and MCD PRG RAM in the shared SDRAM (Work RAM in bank 1, PRG RAM in bank 0). Rather than adding new BRAM, the mirror adds a 4th read-only channel to the existing 3-port SDRAM arbiter (`rtl/sdram.sv`), at the lowest priority so it never delays the CPU/VDP channels already using ports 0–2. Address translation is computed per request: Work RAM addresses map straight to SDRAM bank 1, while PRG RAM addresses are translated with a bank prefix that depends on the `mcd_bank23` status bit (selecting between banks 0/1 and 2/3).

**Word RAM:**
Word RAM is not in SDRAM: the core keeps it in two 128 KB BRAM banks inside `MCD.vhd`. The mirror reads them through a second, read-only port on its own clock, so it never touches the port the core uses. The layout follows Genesis Plus GX, the reference emulator:

- **Byte order:** `$90000 + n` with `n` even is the low byte of a 16-bit word, the same convention as the SDRAM regions.
- **Bank interleave:** in 2M mode, consecutive words alternate between the two banks. The bank is `n[1]`, the word index inside the bank is `n >> 2`, and `n[0]` selects the byte. Genesis Plus GX (`word_ram_switch()`) and this core's `ASIC.vhd` decode it the same way.
- **1M mode:** Genesis Plus GX does not update its 2M view of Word RAM while the game is in 1M mode, so RA reads there return old data in the emulator. This core reads the physical memory with the 2M decoding and returns the current value. The difference is intentional.

**DDRAM handling:**
The generic `ddram` cache module that ships with the core turned out to be dead code in this configuration — `use_sdr` is hardcoded to `1`, so the module's physical DDRAM connection was never actually used. This fork removes that instantiation and hands the DDRAM PHY interface entirely to a new dedicated bridge (`ddram_ra_mcd.sv`), which simply translates the RA mirror's toggle req/ack signals to the DDRAM Avalon bus. No arbitration logic is required since RA is the only consumer.

**CD / disc hashing:**
Mega CD games are disc images rather than ROM files. The Main_MiSTer binary hashes them with `rc_hash_generate_from_file()` from the rcheevos library, which handles `.cue+.bin` and `.chd` formats transparently — no special-casing was needed on the FPGA side for game identification.

**Key differences from MegaDrive:**

| Aspect | MegaDrive | Mega CD |
|--------|-----------|---------|
| Console ID | 1 | 9 (`RC_CONSOLE_SEGA_CD`) |
| RAM exposed | 64 KB | 704 KB (64 KB Work RAM + 512 KB PRG RAM + 128 KB Word RAM) |
| RAM source | BRAM (on-chip) | SDRAM (Work RAM, PRG RAM) + BRAM (Word RAM) |
| Game format | ROM cartridge | Disc image (CUE+BIN / CHD) |
| DDRAM usage | Arbitrated (shared with audio DSP) | Dedicated (RA is the sole consumer) |
| Address quirk | FC1004 bit-13 inversion | Standard SDRAM addressing with bank switching |

**Data flow:**
```
68K CPUs / VDP DMA
      ↓ writes
SDRAM (Work RAM bank 1 + PRG RAM bank 0)   ARM (Main_MiSTer)
BRAM  (Word RAM banks 0/1, in MCD.vhd)           ↓
      ↓ SDRAM 4th channel / BRAM port B          ↓
RA Mirror State Machine                    writes address list
      ↓                                     to DDRAM 0x3D040000
DDRAM Bridge (no arbitration)                    ↓
      ↓                                    reads values from
Physical DDRAM                             DDRAM 0x3D048000
(ARM phys 0x3D000000)                            ↓
                                           rcheevos evaluates
                                          achievement conditions
```

## Original Core Features

Below is the original README content from the upstream MegaCD core.

---

# [Sega MegaCD](https://en.wikipedia.org/wiki/Sega_CD) for [MiSTer Platform](https://github.com/MiSTer-devel/Main_MiSTer/wiki)

# Installation
Place BIOS to MegaCD folder with name boot.rom

# Features
About 150 games tested without long playing, US/EU regions only.

### Known issues:
- Microcosm & Ultraverse Prime (US) - graphic glitch in game
- Supreme Warrior - Ying Heung (US) - can't select 2 disk

### Supported image formats:
- CUE + single image
- CUE + multiple images (image per track)
- CHD file

### ZIP
ZIP is supported but doesn't work due to long positioning time.
So DON'T zip the images!

### CD BIOS
support BIOS per game. Place cd_bios.rom in game's folder.

### Pier Solar
Place cartridge dump named cart.rom into game's folder
