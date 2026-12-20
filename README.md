# Printer Helper

Shell helper for a Brother HL-3170CDW (and similar Brother lasers): query status over SNMP, read the LCD, print diagnostics, and recover from stuck jobs with raw PJL over port 9100.

Two standalone implementations with identical subcommands:

- **Bash** — `printer.bash`. Source it as a function, or run it directly.
- **Fish** — `printer.fish`. A self-contained Fish function, no Bash needed.

## Files

- `printer.bash` — full Bash helper.
- `printer.fish` — full Fish helper.
- `testpage.pdf` — 6-page toner exercise / artifact diagnostic page (Letter). Both helpers load it from the directory next to their script, then from `~/.config/printer-helper/`.

## What it provides

```text
printer status       Device info, uptime, and current status
printer toner        Toner cartridge status: OK / Low / Very Low / Replace / Unknown (aftermarket)
printer supplies     Drum and belt life remaining with bar graphs
printer pages        Total page count
printer alerts       Recent printer alert/error messages
printer cancel       Send a PJL reset to cancel a stuck print job
printer display      Read the LCD text and status code
printer reset-toner  Print the manual toner counter reset procedure
printer reset-drum   Print the manual drum counter reset procedure
printer check        Run pre-print checks and report pass/warn/fail (exit 0/1/2)
printer testpage     Print the 6-page toner exercise diagnostic (PDF)
printer blank [n]    Send blank page(s) to isolate roller/path marks
printer purge [K|C|M|Y]
                     Print solid fill bands to exercise each toner station
printer summary      Show status, toner, supplies, pages, and alerts
printer help         Show help text
```

Running `printer` with no subcommand is the same as `printer summary`.

## Requirements

The printer must be reachable on the network and must allow SNMP v2c reads with the configured community string.

Default configuration (both implementations):

```text
PRINTER_IP=192.168.0.119
PRINTER_COMMUNITY=public
```

Required commands:

- `ping`, `snmpget`, `snmpwalk`
- `nc` (netcat) — needed by `cancel`, `display`, `testpage`, `blank`, `purge`
- `pdftops` (poppler-utils) **or** `gs` (ghostscript) — needed by `testpage` only. The printer speaks PostScript on port 9100, not PDF, so the helper converts the test page before sending.

### Install dependencies

Debian / Ubuntu:

```bash
sudo apt update
sudo apt install bash iputils-ping snmp netcat-openbsd poppler-utils
```

Arch / Garuda:

```bash
sudo pacman -S bash iputils net-snmp openbsd-netcat poppler
```

Fedora:

```bash
sudo dnf install bash iputils net-snmp-utils nmap-ncat poppler-utils
```

---

# Setup path 1: Bash

## Bash per-user function install

Run from the directory containing `printer.bash` and `testpage.pdf`:

```bash
mkdir -p ~/.local/lib/printer-helper
cp printer.bash testpage.pdf ~/.local/lib/printer-helper/
chmod 644 ~/.local/lib/printer-helper/printer.bash
```

Add the helper to `~/.bashrc`:

```bash
cat >> ~/.bashrc <<'BASHRC'

# Printer helper
if [ -r "$HOME/.local/lib/printer-helper/printer.bash" ]; then
  . "$HOME/.local/lib/printer-helper/printer.bash"
fi
BASHRC
```

Reload Bash: `source ~/.bashrc`, then verify:

```bash
type printer
printer help
```

## Bash persistent defaults

Add these lines above the printer helper source block in `~/.bashrc` if your printer IP or SNMP community differs from the defaults:

```bash
export PRINTER_IP=192.168.0.119
export PRINTER_COMMUNITY=public
```

## Bash one-off override

```bash
PRINTER_IP=192.168.0.119 PRINTER_COMMUNITY=public printer status
```

## Bash alternative: standalone executable

```bash
sudo install -D -m 0755 printer.bash /usr/local/bin/printer
sudo install -D -m 0644 testpage.pdf ~/.config/printer-helper/testpage.pdf
```

This works because `printer.bash` calls its internal `printer` function when executed directly. For `testpage`, the PDF is looked up next to the installed script, then in `~/.config/printer-helper/`.

---

# Setup path 2: Fish

The Fish implementation is standalone: it talks SNMP, PJL, and port 9100 directly.

## Fish per-user function install

Run from the directory containing `printer.fish` and `testpage.pdf`:

```fish
mkdir -p ~/.config/fish/functions ~/.config/printer-helper
cp printer.fish ~/.config/fish/functions/printer.fish
cp testpage.pdf ~/.config/printer-helper/testpage.pdf
```

Reload Fish (`exec fish`), then verify:

```fish
type printer
printer help
```

## Fish persistent defaults

```fish
set -Ux PRINTER_IP 192.168.0.119
set -Ux PRINTER_COMMUNITY public
```

## Fish one-off override

`printer` is a Fish function, so `env` cannot find it. Use a scoped variable instead:

```fish
begin
  set -lx PRINTER_IP 192.168.0.119
  set -lx PRINTER_COMMUNITY public
  printer status
end
```

---

# Compatibility

Target environment:

- Linux
- Bash 4+ or Fish 3+
- Brother HL-3170CDW
- SNMP v2c using the printer's configured community string

# Model-specific behavior

Large parts of this helper are specific to the **Brother HL-3170CDW** and may need adjustment for other models:

- **Toner status bytes** (`OID_BR_STATUS`) use Brother's private MIB and the `A1`/`A2`/`A3`/`A4` tag layout. Other Brother models may use different tags or a different OID.
- **Drum and belt supply indexes** (rows 6-10 of the Printer MIB supply table) are this printer's layout. Other models may expose different rows, so `printer supplies` and the drum percentages in `printer check` can be wrong until adjusted.
- **The reset procedures** (`reset-toner`, `reset-drum`) are the HL-3170CDW button sequences. Other models use different key combinations -- check the model's manual.
- **The alert table OID** (`OID_BR_ALERTS`) is Brother-specific.
- **`testpage.pdf`** assumes Letter paper and a color laser engine; A4-only or mono printers will waste toner or misprint.

Users of other (similar) Brother models: run `snmpwalk` against the supply table and the Brother status OID on your printer, compare with the OIDs at the top of the script, and adjust the indexes and tag mapping before trusting the toner, supplies, and check output. The generic parts (status, pages, LCD via Printer MIB, PJL port 9100 commands) usually work unchanged.

The standard printer MIB OIDs may work on other Brother printers and some non-Brother network printers. The Brother-specific toner status bytes, drum/belt supply indexes, and reset procedures are model-specific and may need adjustment.

`cancel`, `display`, `testpage`, `blank`, and `purge` use TCP port `9100` (raw socket printing / PJL / PostScript). If the printer does not accept raw socket printing, these commands may fail or do nothing.

# Guidance and caveats

- **Aftermarket toner:** Brother reports level `-3` (unknown) for cartridges whose chip it cannot read, and the status byte is then unreliable. `printer toner` shows `Unknown (aftermarket)` in that case. This is normal, not a fault.
- **False "Replace Toner" errors** with aftermarket cartridges are counter-based, not level-based. Use `printer reset-toner` for the manual reset procedure.
- **Drum counter** trips long before the drum actually dies, especially with remanufactured units. Use `printer reset-drum` after replacing a drum/imaging unit. Toner counters are separate.
- **The alerts list is history, not live state.** Old jams and errors stay listed; `printer check` only warns about them when the printer is not idle.
- **`printer testpage` print settings:** 100% / Actual Size, Letter, colour, best quality, Toner Save OFF. If Toner Save is enabled on the printer panel, disable it there first.
- **Inspecting the test page:** tint ramps (each 5% step distinct), line/pattern fidelity (all weights crisp, no merging), black and reversed text (sharp at 5pt+), registration rings and crosshairs (concentric, no colour fringes), solid 100% bands (uniform, no streaks/spots/light edges), and the frame 0.25 in from the edge complete on all four sides.
- **If the printer emits raw PostScript text instead of an image,** switch its emulation to BR-Script3 (PostScript).
- **`printer blank`** helps isolate marks that move with the paper path (rollers) from marks that stay in place (drums, belt).
- **`printer purge`** without an argument prints K/C/M/Y bands for all four stations; with `K`, `C`, `M`, or `Y` it prints one large band for a single station.
- The helper only writes to the printer on port 9100 for `cancel`, `testpage`, `blank`, and `purge`. Everything else is read-only SNMP. `reset-toner` and `reset-drum` only print manual instructions.
