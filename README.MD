# MegaCD_MiSTer — RetroAchievements Fork

This is a fork of the official [Mega CD / Sega CD core for MiSTer](https://github.com/MiSTer-devel/MegaCD_MiSTer) with modifications to support **RetroAchievements** on MiSTer FPGA.

> **Status:** Experimental / Proof of Concept — works together with the [modified Main_MiSTer binary](https://github.com/odelot/Main_MiSTer).

## What's Different from the Original

The upstream MegaCD core is an FPGA Sega CD / Mega CD implementation. This fork adds two new modules and minor wiring changes so the ARM side (Main_MiSTer) can read emulated Mega CD RAM for achievement evaluation. **No emulation logic was changed** — the core plays games identically to the original.

### Added Files

| File | Purpose |
|------|--------|
| `rtl/ra_ram_mirror_mcd.sv` | Reads requested 68K Work RAM and MCD Program RAM addresses from SDRAM and writes cached values to DDRAM for the ARM CPU |
| `rtl/ddram_ra_mcd.sv` | Simple DDRAM pass-through bridge for the RA module (no arbitration needed — RA is the sole DDRAM consumer) |

### Modified Files

| File | Change |
|------|--------|
| `MegaCD.sv` | Instantiates both new modules, wires SDRAM read channel and DDRAM read/write channels for RA |
| `files.qip` | Adds both new `.sv` files to the Quartus project |

### How the RAM Mirror Works

The Mega CD has significantly more RAM than the base Genesis — 64 KB of 68K Work RAM plus 512 KB of MCD Program RAM. The core uses the **selective address protocol (Option C)**, the same approach used for Genesis, SNES, PSX, and other cores:

1. The **ARM binary** writes a list of RAM addresses it needs to evaluate to DDRAM offset `0x40000` (up to 4096 addresses per frame).
2. On each **VBlank**, the FPGA module reads those addresses from SDRAM (not BRAM, unlike MegaDrive) and accumulates the byte values.
3. The values are written in 8-byte chunks to DDRAM offset `0x48000`, and a response counter is updated so the ARM knows the data is ready.
4. The ARM binary reads the values and feeds them to the rcheevos achievement engine.

**Memory regions exposed:**

| Region | Address Range | Size | Source | Description |
|--------|-------------|------|--------|-------------|
| 68K Work RAM | $00000–$0FFFF | 64 KB | SDRAM bank 1 | CPU variables, stack, heap |
| MCD Program RAM | $10000–$8FFFF | 512 KB | SDRAM banks 0/1 | Sub-CPU program area (bank-switched) |

**Total exposed: 576 KB**

### Key Differences from MegaDrive

| Aspect | MegaDrive | Mega CD |
|--------|-----------|--------|
| Console ID | 1 | 9 (RC_CONSOLE_SEGA_CD) |
| RAM size | 64 KB | 576 KB |
| RAM source | BRAM (on-chip) | SDRAM |
| Game format | ROM cartridge | Disc image (CUE+BIN / CHD) |
| DDRAM arbiter | Full arbiter (audio DSP competing) | Simple pass-through (RA is sole user) |
| Address quirk | FC1004 bit-13 inversion | Standard SDRAM addressing with bank switching |

### DDRAM Layout

```
0x00000   Header:   magic ("RACH") + flags + frame counter
0x40000   AddrReq:  ARM → FPGA address request list (count + request_id + addresses)
0x48000   ValResp:  FPGA → ARM value response cache (response_id + response_frame + values)
```

All data flows through shared DDRAM at ARM physical address **0x3D000000**.

### CD / Disc Hashing

Mega CD games are disc images. The Main_MiSTer binary uses `rc_hash_generate_from_file()` from the rcheevos library, which handles `.cue+.bin` and `.chd` formats transparently.

### Architecture Diagram

```
┌───────────────────────────────────────┐
│       Mega CD FPGA Core               │
│                                       │
│  68K Work RAM (64KB)  in SDRAM        │
│  MCD PRG RAM (512KB)  in SDRAM        │
└─────────────┬─────────────────────────┘
              │  VBlank
              ▼
┌───────────────────────────────────────┐
│     ra_ram_mirror_mcd.sv              │
│  Reads requested addrs from SDRAM     │
│  Bank-switched PRG RAM access         │
│  Writes header + values to DDRAM      │
│                                       │
│     ddram_ra_mcd.sv                   │
│  Pass-through bridge (no arbitration) │
└─────────────┬─────────────────────────┘
              │  DDRAM @ 0x3D000000
              ▼
┌───────────────────────────────────────┐
│     Main_MiSTer (ARM binary)          │
│  mmap /dev/mem → reads mirror         │
│  Writes address list → reads values   │
│  rcheevos hashes disc + evaluates     │
└───────────────────────────────────────┘
```

## How to Try It

1. Download the latest Mega CD core binary (`MegaCD_*.rbf`) from the [Releases](https://github.com/odelot/MegaCD_MiSTer/releases) page.
2. Copy the `.rbf` file to `/media/fat/_Console/` on your MiSTer SD card (replacing or alongside the stock MegaCD core).
3. You will also need the **modified Main_MiSTer binary** from [odelot/Main_MiSTer](https://github.com/odelot/Main_MiSTer) — follow the setup instructions there to configure your RetroAchievements credentials.
4. Reboot your MiSTer, load the Mega CD core, and open a game that has achievements on [retroachievements.org](https://retroachievements.org/).

## Building from Source

Open the project in Quartus Prime (use the same version as the upstream MiSTer MegaCD core) and compile. Both `ra_ram_mirror_mcd.sv` and `ddram_ra_mcd.sv` are already included in `files.qip`.

## Links

- Original MegaCD core: [MiSTer-devel/MegaCD_MiSTer](https://github.com/MiSTer-devel/MegaCD_MiSTer)
- Modified Main binary (required): [odelot/Main_MiSTer](https://github.com/odelot/Main_MiSTer)
- RetroAchievements: [retroachievements.org](https://retroachievements.org/)

---

# Original Mega CD Core Documentation

*Everything below is from the upstream [MegaCD_MiSTer](https://github.com/MiSTer-devel/MegaCD_MiSTer) README and applies unchanged to this fork.*

## [Sega MegaCD](https://en.wikipedia.org/wiki/Sega_CD) for [MiSTer Platform](https://github.com/MiSTer-devel/Main_MiSTer/wiki)

## Installation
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
