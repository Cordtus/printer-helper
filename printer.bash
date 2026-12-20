#!/usr/bin/env bash
# Brother HL-3170CDW printer helper commands.
# Source this file to add the `printer` function, or run it directly.

# resolve the helper directory once at source time, so the shipped
# testpage.pdf is found even if the shell changes directory later
PRINTER_HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"

printer() {
  local PRINTER_IP="${PRINTER_IP:-192.168.0.119}"
  local COMMUNITY="${PRINTER_COMMUNITY:-public}"
  local subcmd="${1:-summary}"

  # OID constants
  local OID_MODEL="1.3.6.1.2.1.25.3.2.1.3.1"
  local OID_SERIAL="1.3.6.1.2.1.43.5.1.1.17.1"
  local OID_FIRMWARE="1.3.6.1.2.1.1.1.0"
  local OID_UPTIME="1.3.6.1.2.1.1.3.0"
  local OID_STATUS="1.3.6.1.2.1.25.3.5.1.1.1"
  local OID_PAGECOUNT="1.3.6.1.2.1.43.10.2.1.4.1.1"
  local OID_LCD="1.3.6.1.2.1.43.16.5.1.2.1.1"
  local OID_SUPPLY_MAX="1.3.6.1.2.1.43.11.1.1.8.1"
  local OID_SUPPLY_CUR="1.3.6.1.2.1.43.11.1.1.9.1"
  local OID_BR_ALERTS="1.3.6.1.4.1.2435.2.3.9.4.2.1.5.5.51.2.1.2"
  local OID_BR_STATUS="1.3.6.1.4.1.2435.2.3.9.4.2.1.5.5.20.0"

  __printer_need_cmd() {
    command -v "$1" >/dev/null 2>&1 || {
      printf 'Missing dependency: %s\n' "$1" >&2
      return 1
    }
  }

  __printer_clean() {
    sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/^"//; s/"$//'
  }

  __printer_get() {
    snmpget -v2c -c "$COMMUNITY" -Oqv "$PRINTER_IP" "$1" 2>/dev/null | sed 's/\r$//'
  }

  __printer_walk() {
    snmpwalk -v2c -c "$COMMUNITY" -Oqv "$PRINTER_IP" "$1" 2>/dev/null | sed 's/\r$//'
  }

  __printer_require_network() {
    __printer_need_cmd ping || return 1

    if ! ping -c 1 -W 1 "$PRINTER_IP" >/dev/null 2>&1; then
      printf 'Printer at %s is not reachable\n' "$PRINTER_IP"
      return 1
    fi
  }

  __printer_require_snmp() {
    __printer_need_cmd snmpget || return 1
    __printer_require_network || return 1
  }

  __printer_bar() {
    local pct="$1"
    local filled=$((pct / 5))
    local bar="" i
    for ((i = 0; i < filled; i++)); do bar+="#"; done
    for ((i = filled; i < 20; i++)); do bar+="-"; done
    printf '%s' "$bar"
  }

  __printer_status_text() {
    # map hrPrinterStatus code to text
    case "$1" in
      1) echo "Other" ;;
      2) echo "Unknown" ;;
      3) echo "Idle" ;;
      4) echo "Printing" ;;
      5) echo "Warmup" ;;
      "") echo "Unknown" ;;
      *) echo "$1" ;;
    esac
  }

  # toner state per cartridge, order Black Cyan Magenta Yellow
  __printer_toner_states() {
    local raw bytes tag val state level
    local tags=("A4" "A1" "A2" "A3")
    local idx

    raw="$(__printer_get "$OID_BR_STATUS")"
    raw="$(printf '%s' "$raw" | tr -s ' ' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' | tr -d '\r')"
    read -r -a bytes <<< "$(printf '%s\n' "$raw" | tr '[:lower:]' '[:upper:]' | tr '\n' ' ')"

    for idx in 1 2 3 4; do
      tag="${tags[$((idx - 1))]}"
      # Brother reports -3 (unknown) for cartridges whose level sensor it
      # cannot read, normal for aftermarket chips; the status byte is then
      # unreliable.
      level="$(__printer_get "$OID_SUPPLY_CUR.$idx")"
      level="$(printf '%s' "$level" | __printer_clean)"
      state="Unknown"
      local j val_idx val
      for ((j = 0; j < ${#bytes[@]}; j++)); do
        if [[ "${bytes[$j]}" == "$tag" ]]; then
          val_idx=$((j + 2))
          if ((val_idx < ${#bytes[@]})); then
            val="${bytes[$val_idx]}"
            case "$val" in
              00) state="OK" ;;
              01) state="Low" ;;
              02) state="Very Low" ;;
              03) state="Replace" ;;
              *) state="Unknown (aftermarket)" ;;
            esac
          fi
          break
        fi
      done
      if [[ "$level" =~ ^-[0-9]+$ ]] && [[ "$state" != "Replace" ]]; then
        state="Unknown (aftermarket)"
      fi
      echo "$state"
    done
  }

  # pre-print checks, one "STATE|text" line each
  __printer_findings() {
    local lines=()
    local st st_text pages
    st="$(__printer_get "$OID_STATUS" | __printer_clean)"
    pages="$(__printer_get "$OID_PAGECOUNT" | __printer_clean)"
    st_text="$(__printer_status_text "$st")"
    lines+=("OK|Status: $st_text, $pages pages printed")

    local states=() names=("K" "C" "M" "Y")
    mapfile -t states < <(__printer_toner_states)
    local tstate="OK" ttext="" i s
    for i in 1 2 3 4; do
      s="${states[$((i - 1))]}"
      ttext="$ttext ${names[$((i - 1))]}=$s"
      if [[ "$s" == "Replace" ]]; then
        tstate="FAIL"
      elif [[ "$s" == "Low" || "$s" == "Very Low" ]] && [[ "$tstate" == "OK" ]]; then
        tstate="WARN"
      fi
    done
    lines+=("$tstate|Toner:$ttext")

    local dstate="OK" dtext=""
    local didx=(7 8 9 10 6) dlab=("K" "C" "M" "Y" "Belt")
    local mx cu pct
    for i in 1 2 3 4 5; do
      mx="$(__printer_get "$OID_SUPPLY_MAX.${didx[$((i - 1))]}" | __printer_clean)"
      cu="$(__printer_get "$OID_SUPPLY_CUR.${didx[$((i - 1))]}" | __printer_clean)"
      if [[ "$mx" =~ ^[0-9]+$ ]] && [[ "$cu" =~ ^[0-9]+$ ]] && ((mx > 0)); then
        pct=$((100 * cu / mx))
        dtext="$dtext ${dlab[$((i - 1))]}=$pct%"
        if ((pct < 10)); then
          dstate="FAIL"
        elif ((pct < 20)) && [[ "$dstate" == "OK" ]]; then
          dstate="WARN"
        fi
      else
        dtext="$dtext ${dlab[$((i - 1))]}=?"
      fi
    done
    lines+=("$dstate|Drums:$dtext")

    local alerts=()
    mapfile -t alerts < <(__printer_walk "$OID_BR_ALERTS" | sed '/^[[:space:]]*$/d')
    if ((${#alerts[@]} == 0)); then
      lines+=("OK|Alerts: none")
    else
      # this list is history, not live state; only warn if not idle
      local astate="WARN" latest
      latest="$(printf '%s' "${alerts[0]}" | __printer_clean)"
      if [[ "${st_text,,}" == *idle* || "${st_text,,}" == *ready* || "${st_text,,}" == *warmup* ]]; then
        astate="INFO"
      fi
      lines+=("$astate|Alerts: ${#alerts[@]} in history, latest: $latest")
    fi

    local worst="OK" line
    for line in "${lines[@]}"; do
      [[ "$line" == WARN\|* ]] && [[ "$worst" == "OK" ]] && worst="WARN"
      [[ "$line" == FAIL\|* ]] && worst="FAIL"
    done
    lines+=("$worst|Verdict: $worst")

    printf '%s\n' "${lines[@]}"
  }

  # send one PJL command to port 9100, return the CR-stripped reply
  __printer_pjl() {
    printf '\033%%-12345X%s\r\n\033%%-12345X' "$1" | nc -w 5 "$PRINTER_IP" 9100 | tr -d '\r'
  }

  # locate the shipped 6-page diagnostic PDF
  __printer_testpage_pdf() {
    local pdf
    pdf="${PRINTER_HELPER_DIR:-.}/testpage.pdf"
    if [[ ! -f "$pdf" ]]; then
      pdf="$HOME/.config/printer-helper/testpage.pdf"
    fi
    printf '%s' "$pdf"
  }

  # check connectivity
  if [[ "$subcmd" != "help" && "$subcmd" != "-h" && "$subcmd" != "--help" ]]; then
    __printer_require_network || return 1
  fi

  case "$subcmd" in
    status|info)
      __printer_require_snmp || return 1

      local model serial firmware uptime raw_status pages fw_ver
      model="$(__printer_get "$OID_MODEL" | __printer_clean)"
      serial="$(__printer_get "$OID_SERIAL" | __printer_clean)"
      firmware="$(__printer_get "$OID_FIRMWARE")"
      uptime="$(__printer_get "$OID_UPTIME")"
      raw_status="$(__printer_get "$OID_STATUS" | __printer_clean)"
      pages="$(__printer_get "$OID_PAGECOUNT" | __printer_clean)"

      # extract firmware version from sysDescr
      fw_ver="$(printf '%s' "$firmware" | grep -oE 'Firmware Ver\.[0-9.]+' | head -1 | sed -E 's/Firmware Ver\.//')"

      echo "Brother HL-3170CDW"
      echo "----------------------------"
      printf "  %-14s %s\n" "Model:" "$model"
      printf "  %-14s %s\n" "Serial:" "$serial"
      printf "  %-14s %s\n" "Firmware:" "$fw_ver"
      printf "  %-14s %s\n" "IP Address:" "$PRINTER_IP"
      printf "  %-14s %s\n" "Status:" "$(__printer_status_text "$raw_status")"
      printf "  %-14s %s\n" "Uptime:" "$(printf '%s' "$uptime" | sed -E 's/^\(([0-9]+)\)[[:space:]]*//')"
      printf "  %-14s %s\n" "Total Pages:" "$pages"
      ;;

    toner)
      __printer_require_snmp || return 1

      echo "Toner Status"
      echo "----------------------------"

      local toner_names=("Black" "Cyan" "Magenta" "Yellow")
      local states=()
      mapfile -t states < <(__printer_toner_states)
      local i name state indicator
      for i in 1 2 3 4; do
        name="${toner_names[$((i - 1))]}"
        state="${states[$((i - 1))]}"
        case "$state" in
          OK) indicator="[OK]" ;;
          Low|"Very Low") indicator="[!!]" ;;
          Replace) indicator="[XX]" ;;
          *) indicator="[??]" ;;
        esac
        printf "  %-12s %s %s\n" "$name:" "$indicator" "$state"
      done
      ;;

    supplies|drums|drum|belt)
      __printer_require_snmp || return 1

      echo "Drum & Belt Life"
      echo "----------------------------"

      # indices: 6=Belt, 7=Black Drum, 8=Cyan Drum, 9=Magenta Drum, 10=Yellow Drum
      local supply_indices=(6 7 8 9 10)
      local supply_labels=("Belt Unit" "Black Drum" "Cyan Drum" "Magenta Drum" "Yellow Drum")
      local i supply_idx label max_val cur_val pct bar
      for i in 1 2 3 4 5; do
        supply_idx="${supply_indices[$((i - 1))]}"
        label="${supply_labels[$((i - 1))]}"
        max_val="$(__printer_get "$OID_SUPPLY_MAX.$supply_idx" | __printer_clean)"
        cur_val="$(__printer_get "$OID_SUPPLY_CUR.$supply_idx" | __printer_clean)"

        if [[ "$max_val" =~ ^[0-9]+$ ]] && [[ "$cur_val" =~ ^[0-9]+$ ]] && ((max_val > 0)); then
          pct=$((100 * cur_val / max_val))
          bar="$(__printer_bar "$pct")"
          printf "  %-14s [%s] %3d%%\n" "$label:" "$bar" "$pct"
          printf "  %14s %s / %s pages remaining\n" "" "$cur_val" "$max_val"
        else
          printf "  %-14s N/A\n" "$label:"
        fi
      done
      ;;

    pages|count)
      __printer_require_snmp || return 1

      local total
      total="$(__printer_get "$OID_PAGECOUNT" | __printer_clean)"
      echo "Page Counts"
      echo "----------------------------"
      printf "  %-14s %s\n" "Total:" "$total"
      ;;

    alerts|errors)
      __printer_need_cmd snmpwalk || return 1

      echo "Recent Alerts"
      echo "----------------------------"

      local alerts alert i msg
      mapfile -t alerts < <(__printer_walk "$OID_BR_ALERTS" | sed '/^[[:space:]]*$/d')

      if ((${#alerts[@]} == 0)); then
        echo "  No alerts"
      else
        i=1
        for alert in "${alerts[@]}"; do
          msg="$(printf '%s' "$alert" | __printer_clean)"
          printf "  %2d. %s\n" "$i" "$msg"
          i=$((i + 1))
        done
      fi
      ;;

    reset-toner)
      echo "Toner Counter Reset Procedure"
      echo "----------------------------"
      echo
      echo "  Use this when aftermarket cartridges trigger false"
      echo "  'Replace Toner' errors (counter-based, not actual level)."
      echo
      echo "  1. Open the front cover"
      echo "  2. Press and hold the Cancel button"
      echo "  3. While holding Cancel, press Secure (up arrow)"
      echo "     to cycle through toners:"
      echo "       TN-K = Black"
      echo "       TN-C = Cyan"
      echo "       TN-M = Magenta"
      echo "       TN-Y = Yellow"
      echo "  4. When the desired toner is shown, press Start"
      echo "     (while still holding Cancel) to reset that counter"
      echo "  5. Repeat steps 3-4 for each color that needs resetting"
      echo "  6. Close the front cover"
      echo
      echo "  If the printer is frozen ('standing by on/off to resume'"
      echo "  with unresponsive buttons), unplug the power cable for"
      echo "  30 seconds first, then follow the steps above after reboot."
      echo
      echo "  Replacing a drum/imaging unit instead? See: printer reset-drum"
      ;;

    reset-drum|drum-reset)
      echo "Drum Counter Reset Procedure"
      echo "----------------------------"
      echo
      echo "  Use this after installing aftermarket / remanufactured"
      echo "  drum units (the counter trips long before the drum dies)."
      echo
      echo "  1. Turn the printer on and ensure the top cover is"
      echo "     completely closed"
      echo "  2. Press and hold OK for about 4-5 seconds, until"
      echo "     'Drum Unit' appears on the LCD"
      echo "  3. Press OK once more"
      echo "  4. Use the Up/Down arrows to select the color drum you"
      echo "     just replaced, or 'Reset All' for the entire set"
      echo "  5. Press OK"
      echo "  6. Press Up to confirm -- the screen briefly flashes"
      echo "     'Accepted'"
      echo "  7. Repeat steps 4-6 for any other colors if you did not"
      echo "     choose Reset All"
      echo
      echo "  Toner counters are separate; see: printer reset-toner"
      ;;

    check|verify)
      local rc=0 f p state mark lines=()
      mapfile -t lines < <(__printer_findings)
      if ((${#lines[@]} == 0)); then
        echo "Could not read printer status (SNMP)"
        return 1
      fi
      for f in "${lines[@]}"; do
        p="${f%%|*}"
        state="${f#*|}"
        mark="[INFO]"
        case "$p" in
          OK) mark="[ OK ]" ;;
          WARN) mark="[WARN]"; rc=1 ;;
          FAIL) mark="[FAIL]"; rc=2 ;;
        esac
        printf "  %s %s\n" "$mark" "$state"
      done
      return "$rc"
      ;;

    testpage|test-page)
      local pdf tmp
      pdf="$(__printer_testpage_pdf)"
      if [[ ! -f "$pdf" ]]; then
        echo "Test page not found: looked next to printer.bash and in ~/.config/printer-helper"
        return 1
      fi

      echo "Pre-print checks:"
      local f p state mark lines=()
      mapfile -t lines < <(__printer_findings)
      if ((${#lines[@]} == 0)); then
        echo "Could not read printer status (SNMP)"
        return 1
      fi
      for f in "${lines[@]}"; do
        p="${f%%|*}"
        state="${f#*|}"
        mark="[ OK ]"
        case "$p" in
          WARN) mark="[WARN]" ;;
          FAIL) mark="[FAIL]" ;;
        esac
        printf "  %s %s\n" "$mark" "$state"
      done

      # the printer speaks PostScript on port 9100, not PDF: convert first
      __printer_need_cmd nc || return 1
      tmp="$(mktemp /tmp/printer-testpage.XXXXXX.ps)"
      if command -v pdftops >/dev/null 2>&1; then
        pdftops -level2 -paper letter "$pdf" "$tmp" || { rm -f "$tmp"; echo "PDF to PostScript conversion failed"; return 1; }
      elif command -v gs >/dev/null 2>&1; then
        gs -q -dNOPAUSE -dBATCH -sDEVICE=ps2write -sOutputFile="$tmp" "$pdf" || { rm -f "$tmp"; echo "PDF to PostScript conversion failed"; return 1; }
      else
        echo "Need pdftops (poppler-utils) or gs (ghostscript) to print the PDF test page"
        rm -f "$tmp"
        return 1
      fi

      echo "Sending 6-page diagnostic from $pdf to $PRINTER_IP:9100..."
      nc -w 10 "$PRINTER_IP" 9100 < "$tmp"
      rm -f "$tmp"

      echo
      echo "  Print settings: 100% / Actual Size, Letter, colour, best"
      echo "  quality, Toner Save OFF (if Toner Save is set on the"
      echo "  printer panel, disable it there)."
      echo
      echo "  Inspect the printed pages for:"
      echo "    - tint ramps: each 5% step distinct and even"
      echo "    - line and pattern fidelity: all weights crisp, no merging"
      echo "    - text: black and reversed, sharp at 5pt and above"
      echo "    - registration rings and crosshairs concentric, no fringes"
      echo "    - solid 100% bands: uniform, no streaks, spots, light edges"
      echo "    - frame 0.25in from the edge complete on all four sides"
      echo
      echo "  If the printer emits raw PostScript text instead of an image,"
      echo "  switch its emulation to BR-Script3 (PostScript)."
      ;;

    display|lcd)
      __printer_need_cmd nc || return 1
      __printer_require_snmp || return 1

      echo "Front Panel"
      echo "----------------------------"
      local out disp code text
      out="$(__printer_pjl '@PJL INFO STATUS')"
      disp="$(printf '%s' "$out" | grep -o 'DISPLAY="[^"]*"' | head -1 | sed -E 's/DISPLAY="([^"]*)"/\1/')"
      code="$(printf '%s' "$out" | grep -o 'CODE=[0-9]*' | head -1 | cut -d= -f2)"
      text="no reply (offline or busy)"
      if [[ -n "$disp" ]]; then
        text="$disp"
      else
        # PJL can answer empty on some firmware; the Printer MIB mirrors the LCD
        local lcd
        lcd="$(__printer_get "$OID_LCD" | __printer_clean)"
        if [[ -n "$lcd" ]]; then
          text="$lcd"
        fi
      fi
      printf "  %-10s %s\n" "Display:" "$text"
      if [[ -n "$code" ]]; then
        printf "  %-10s %s\n" "Code:" "$code"
      fi
      ;;

    purge)
      local cols=("K" "C" "M" "Y") single=0
      __printer_need_cmd nc || return 1
      local arg2="${2^^}"
      case "$arg2" in
        K|C|M|Y) cols=("$arg2"); single=1 ;;
        "") ;;
        *) echo "Usage: printer purge [K|C|M|Y]" >&2; return 1 ;;
      esac

      local ys=(700 540 380 220) h=150
      if ((single == 1)); then
        ys=(100); h=600
      fi

      echo "Sending solid-fill page for ${cols[*]} to $PRINTER_IP:9100..."
      {
        printf '%s\n' '%!PS-Adobe-3.0' '%%Creator: printer purge' '%%EndComments' '%%Page: 1 1'
        local i c ytop ink txt
        for ((i = 0; i < ${#cols[@]}; i++)); do
          c="${cols[$i]}"
          ytop="${ys[$i]}"
          case "$c" in
            K) ink="0 0 0 1"; txt="1 1 1" ;;
            C) ink="1 0 0 0"; txt="0 0 0" ;;
            M) ink="0 1 0 0"; txt="0 0 0" ;;
            Y) ink="0 0 1 0"; txt="0 0 0" ;;
          esac
          printf '%s setcmykcolor newpath 36 %d moveto 540 0 rlineto 0 %d rlineto -540 0 rlineto closepath fill\n' "$ink" "$ytop" "$h"
          printf '%s setrgbcolor /Helvetica-Bold findfont 12 scalefont setfont 44 %d moveto (%s solid fill) show\n' "$txt" "$((ytop + 30))" "$c"
        done
        printf '%s\n' 'showpage' '%%EOF'
      } | nc -w 5 "$PRINTER_IP" 9100
      ;;

    blank)
      local n=1
      __printer_need_cmd nc || return 1
      if [[ "$2" =~ ^[1-9][0-9]*$ ]]; then
        n="$2"
      fi
      echo "Sending $n blank page(s) to $PRINTER_IP:9100..."
      {
        printf '%s\n' '%!PS-Adobe-3.0' '%%Creator: printer blank' '%%EndComments' '%%Page: 1 1'
        local i
        for ((i = 0; i < n; i++)); do
          printf 'showpage\n'
        done
        printf '%s\n' '%%EOF'
      } | nc -w 5 "$PRINTER_IP" 9100
      ;;

    cancel|flush)
      __printer_need_cmd nc || return 1
      __printer_require_snmp || return 1

      echo "Sending PJL cancel/reset to printer..."
      printf '\033%%-12345X@PJL\r\n@PJL INITIALIZE\r\n@PJL RESET\r\n\033%%-12345X' | nc -w 5 "$PRINTER_IP" 9100 2>&1
      sleep 3

      local new_status
      new_status="$(__printer_get "$OID_STATUS" | __printer_clean)"
      case "$new_status" in
        3) echo "Printer is now idle." ;;
        4) echo "Printer still reports 'printing' -- may need a power cycle." ;;
        *) echo "Printer status: $new_status" ;;
      esac
      ;;

    summary|all)
      printer status || return 1
      echo
      printer toner || return 1
      echo
      printer supplies || return 1
      echo
      printer pages || return 1
      echo
      printer alerts || return 1
      ;;

    help|-h|--help|*)
      echo "Usage: printer [subcommand]"
      echo
      echo "Subcommands:"
      echo "  status       Device info, uptime, and current status"
      echo "  toner        Toner cartridge status (OK / Low / Replace)"
      echo "  supplies     Drum and belt life remaining with bar graphs"
      echo "  pages        Page count statistics"
      echo "  alerts       Recent alert/error messages from the printer"
      echo "  cancel       Send PJL reset to cancel a stuck print job"
      echo "  display      Read the LCD text and status code from the printer"
      echo "  reset-toner  Show toner counter reset procedure"
      echo "  reset-drum   Show drum counter reset procedure"
      echo "  testpage     Print the 6-page toner exercise diagnostic (PDF)"
      echo "  blank        Send blank page(s) to isolate roller/path marks"
      echo "  purge        Print solid K/C/M/Y fill bands to exercise stations"
      echo "  check        Run pre-print checks and report pass/warn/fail"
      echo "  (none)       Show all of the above"
      echo "  help         Show this help"
      echo
      echo "Environment overrides:"
      echo "  PRINTER_IP=192.168.0.119"
      echo "  PRINTER_COMMUNITY=public"
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  printer "$@"
fi
