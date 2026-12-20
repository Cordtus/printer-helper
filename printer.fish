function printer -d "Brother HL-3170CDW printer status and info"
	set -l PRINTER_IP $PRINTER_IP
	set -q PRINTER_IP[1]; or set PRINTER_IP 192.168.0.119
	set -l COMMUNITY $PRINTER_COMMUNITY
	set -q PRINTER_COMMUNITY[1]; or set COMMUNITY public
	set -l subcmd $argv[1]

	# OID constants
	set -l OID_MODEL 1.3.6.1.2.1.25.3.2.1.3.1
	set -l OID_SERIAL 1.3.6.1.2.1.43.5.1.1.17.1
	set -l OID_FIRMWARE 1.3.6.1.2.1.1.1.0
	set -l OID_UPTIME 1.3.6.1.2.1.1.3.0
	set -l OID_STATUS 1.3.6.1.2.1.25.3.5.1.1.1
	set -l OID_PAGECOUNT 1.3.6.1.2.1.43.10.2.1.4.1.1
	set -l OID_LCD 1.3.6.1.2.1.43.16.5.1.2.1.1
	set -l OID_SUPPLY_MAX 1.3.6.1.2.1.43.11.1.1.8.1
	set -l OID_SUPPLY_CUR 1.3.6.1.2.1.43.11.1.1.9.1
	set -l OID_BR_ALERTS 1.3.6.1.4.1.2435.2.3.9.4.2.1.5.5.51.2.1.2
	set -l OID_BR_STATUS 1.3.6.1.4.1.2435.2.3.9.4.2.1.5.5.20.0

	# helper: query a single OID, return just the value
	function __printer_get -S
		snmpget -v2c -c $COMMUNITY -Oqv $PRINTER_IP $argv[1] 2>/dev/null
	end

	# helper: walk an OID subtree, return values only
	function __printer_walk -S
		snmpwalk -v2c -c $COMMUNITY -Oqv $PRINTER_IP $argv[1] 2>/dev/null
	end

	# helper: toner state per cartridge, order Black Cyan Magenta Yellow
	function __printer_toner_states -S
		set -l bytes (string split ' ' -- (string trim -- (__printer_get $OID_BR_STATUS)))
		set -l idx 0
		for tag in A4 A1 A2 A3
			set idx (math $idx + 1)
			# Brother reports -3 (unknown) for carts whose level sensor it cannot read,
			# which is normal for aftermarket chips; the status byte is then unreliable.
			set -l level (__printer_get "$OID_SUPPLY_CUR.$idx")
			set -l state "Unknown"
			for j in (seq 1 (count $bytes))
				if test (string upper -- "$bytes[$j]") = "$tag"
					set -l val_idx (math $j + 2)
					if test $val_idx -le (count $bytes)
						set -l val (string upper -- "$bytes[$val_idx]")
						switch "$val"
							case "00"; set state "OK"
							case "01"; set state "Low"
							case "02"; set state "Very Low"
							case "03"; set state "Replace"
							case '*'; set state "Unknown (aftermarket)"
						end
					end
					break
				end
			end
			if test "$level" -lt 0 2>/dev/null; and test "$state" != "Replace"
				set state "Unknown (aftermarket)"
			end
			echo "$state"
		end
	end

	# helper: pre-print checks, one "STATE|text" line each
	function __printer_findings -S
		set -l lines

		set -l st (string trim -- (__printer_get $OID_STATUS))
		set -l pages (__printer_get $OID_PAGECOUNT)
		set -l st_text "$st"
		if string match -qr '^[0-9]+$' -- "$st"
			switch "$st"
				case 1; set st_text "Other"
				case 2; set st_text "Unknown"
				case 3; set st_text "Idle"
				case 4; set st_text "Printing"
				case 5; set st_text "Warmup"
				case '*'; set st_text "State $st"
			end
		end
		if test -z "$st_text"
			set st_text "Unknown"
		end
		set -a lines "OK|Status: $st_text, $pages pages printed"

		set -l states (__printer_toner_states)
		set -l names K C M Y
		set -l tstate OK
		set -l ttext
		for i in 1 2 3 4
			set -l s $states[$i]
			set ttext "$ttext $names[$i]=$s"
			if test "$s" = "Replace"
				set tstate FAIL
			else if contains -- "$s" "Low" "Very Low"
				if test "$tstate" = "OK"
					set tstate WARN
				end
			end
		end
		set -a lines "$tstate|Toner:$ttext"

		set -l dstate OK
		set -l dtext
		set -l didx 7 8 9 10 6
		set -l dlab K C M Y Belt
		for i in (seq 1 5)
			set -l mx (__printer_get "$OID_SUPPLY_MAX.$didx[$i]")
			set -l cu (__printer_get "$OID_SUPPLY_CUR.$didx[$i]")
			if test "$mx" -gt 0 2>/dev/null; and test "$cu" -ge 0 2>/dev/null
				set -l pct (math -s0 "100 * $cu / $mx")
				set dtext "$dtext $dlab[$i]=$pct%"
				if test $pct -lt 10
					set dstate FAIL
				else if test $pct -lt 20; and test "$dstate" = "OK"
					set dstate WARN
				end
			else
				set dtext "$dtext $dlab[$i]=?"
			end
		end
		set -a lines "$dstate|Drums:$dtext"

		set -l alerts (__printer_walk $OID_BR_ALERTS)
		if test (count $alerts) -eq 0
			set -a lines "OK|Alerts: none"
		else
			# this list is history, not live state; only warn if the printer is not idle
			set -l astate WARN
			if string match -qi -- 'idle' "$st_text"; or string match -qi -- 'ready' "$st_text"; or string match -qi -- 'warmup' "$st_text"
				set astate INFO
			end
			set -a lines "$astate|Alerts: "(count $alerts)" in history, latest: "(string trim -c '"' -- "$alerts[1]")
		end

		set -l worst OK
		if test (count (string match -e 'WARN|' $lines)) -gt 0
			set worst WARN
		end
		if test (count (string match -e 'FAIL|' $lines)) -gt 0
			set worst FAIL
		end
		set -a lines "$worst|Verdict: $worst"

		printf '%s\n' $lines
	end

	# helper: send one PJL command to port 9100, return the CR-stripped reply
	function __printer_pjl -S
		printf '\x1b%%-12345X%s\r\n\x1b%%-12345X' "$argv[1]" | nc -w 5 $PRINTER_IP 9100 | tr -d '\r'
	end

	# check connectivity
	if not ping -c1 -W1 $PRINTER_IP >/dev/null 2>&1
		echo "Printer at $PRINTER_IP is not reachable"
		return 1
	end

	switch "$subcmd"
		case status info
			set -l model (string trim -- (__printer_get $OID_MODEL))
			set -l serial (string trim -c '"' -- (__printer_get $OID_SERIAL))
			set -l firmware (__printer_get $OID_FIRMWARE)
			set -l uptime (__printer_get $OID_UPTIME)
			set -l raw_status (__printer_get $OID_STATUS)
			set -l pages (__printer_get $OID_PAGECOUNT)

			set -l status_text
			switch "$raw_status"
				case 1; set status_text "Other"
				case 2; set status_text "Unknown"
				case 3; set status_text "Idle"
				case 4; set status_text "Printing"
				case 5; set status_text "Warmup"
				case '*'; set status_text "$raw_status"
			end

			# extract firmware version from sysDescr
			set -l fw_ver (string match -r 'Firmware Ver\.([\d.]+)' -- "$firmware")

			echo "Brother HL-3170CDW"
			echo "----------------------------"
			printf "  %-14s %s\n" "Model:" "$model"
			printf "  %-14s %s\n" "Serial:" "$serial"
			printf "  %-14s %s\n" "Firmware:" "$fw_ver[2]"
			printf "  %-14s %s\n" "IP Address:" "$PRINTER_IP"
			printf "  %-14s %s\n" "Status:" "$status_text"
			printf "  %-14s %s\n" "Uptime:" (string replace -r '^\((\d+)\)\s*' '' -- "$uptime")
			printf "  %-14s %s\n" "Total Pages:" "$pages"

		case toner
			echo "Toner Status"
			echo "----------------------------"

			# A1=Cyan, A2=Magenta, A3=Yellow, A4=Black
			set -l toner_names "Black" "Cyan" "Magenta" "Yellow"
			set -l states (__printer_toner_states)

			for i in 1 2 3 4
				set -l name $toner_names[$i]
				set -l state $states[$i]

				set -l indicator
				switch "$state"
					case "OK"; set indicator "[OK]"
					case "Low"; set indicator "[!!]"
					case "Very Low"; set indicator "[!!]"
					case "Replace"; set indicator "[XX]"
					case '*'; set indicator "[??]"
				end

				printf "  %-12s %s %s\n" "$name:" "$indicator" "$state"
			end

		case supplies drums drum belt
			echo "Drum & Belt Life"
			echo "----------------------------"

			# indices: 6=Belt, 7=Black Drum, 8=Cyan Drum, 9=Magenta Drum, 10=Yellow Drum
			set -l supply_indices 6 7 8 9 10
			set -l supply_labels "Belt Unit" "Black Drum" "Cyan Drum" "Magenta Drum" "Yellow Drum"

			for i in (seq 1 (count $supply_indices))
				set -l idx $supply_indices[$i]
				set -l label $supply_labels[$i]
				set -l max_val (__printer_get "$OID_SUPPLY_MAX.$idx")
				set -l cur_val (__printer_get "$OID_SUPPLY_CUR.$idx")

				if test "$max_val" -gt 0 2>/dev/null; and test "$cur_val" -ge 0 2>/dev/null
					set -l pct (math -s0 "100 * $cur_val / $max_val")
	
					# bar graph (20 chars wide)
					set -l filled (math -s0 "$pct / 5")
					set -l empty (math "20 - $filled")
					set -l bar ""
					for _j in (seq 1 $filled)
						set bar "$bar#"
					end
					for _j in (seq 1 $empty)
						set bar "$bar-"
					end

					printf "  %-14s [%s] %3d%%\n" "$label:" "$bar" "$pct"
					printf "  %14s %s / %s pages remaining\n" "" "$cur_val" "$max_val"
				else
					printf "  %-14s N/A\n" "$label:"
				end
			end

		case pages count
			set -l total (__printer_get $OID_PAGECOUNT)
			echo "Page Counts"
			echo "----------------------------"
			printf "  %-14s %s\n" "Total:" "$total"

		case alerts errors
			echo "Recent Alerts"
			echo "----------------------------"
			set -l alerts (__printer_walk $OID_BR_ALERTS)
			if test (count $alerts) -eq 0
				echo "  No alerts"
			else
				set -l i 1
				for alert in $alerts
					set -l msg (string trim -c '"' -- "$alert")
					printf "  %2d. %s\n" $i "$msg"
					set i (math $i + 1)
				end
			end

		case reset-toner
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

		case reset-drum drum-reset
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

		case check verify
			if not type -q snmpget
				echo "Missing dependency: snmpget"
				return 1
			end
			set -l fs (__printer_findings)
			if test (count $fs) -eq 0
				echo "Could not read printer status (SNMP)"
				return 1
			end
			set -l rc 0
			for f in $fs
				set -l p (string split -m1 '|' -- $f)
				set -l mark "[INFO]"
				switch $p[1]
					case OK; set mark "[ OK ]"
					case WARN; set mark "[WARN]"; set rc 1
					case FAIL; set mark "[FAIL]"; set rc 2
				end
				printf "  %s %s\n" "$mark" "$p[2]"
			end
			return $rc

		case testpage test-page
		# locate the shipped 6-page diagnostic PDF
		set -l pdf (dirname (status filename))/testpage.pdf
		if not test -f "$pdf"
			set pdf ~/.config/printer-helper/testpage.pdf
		end
		if not test -f "$pdf"
			echo "Test page not found: looked next to printer.fish and in ~/.config/printer-helper"
			return 1
		end

		if not type -q snmpget
			echo "Missing dependency: snmpget"
			return 1
		end

		echo "Pre-print checks:"
		set -l findings (__printer_findings)
		if test (count $findings) -eq 0
			echo "Could not read printer status (SNMP)"
			return 1
		end
		for f in $findings
			set -l p (string split -m1 '|' -- $f)
			set -l mark "[ OK ]"
			switch $p[1]
				case WARN; set mark "[WARN]"
				case FAIL; set mark "[FAIL]"
			end
			printf "  %s %s\n" "$mark" "$p[2]"
		end

		# the printer speaks PostScript on port 9100, not PDF: convert first
		set -l tmp (mktemp /tmp/printer-testpage.XXXXXX.ps)
		if type -q pdftops
			if not pdftops -level2 -paper letter "$pdf" "$tmp"
				command rm -f "$tmp"
				echo "PDF to PostScript conversion failed"
				return 1
			end
		else if type -q gs
			if not gs -q -dNOPAUSE -dBATCH -sDEVICE=ps2write -sOutputFile="$tmp" "$pdf"
				command rm -f "$tmp"
				echo "PDF to PostScript conversion failed"
				return 1
			end
		else
			echo "Need pdftops (poppler-utils) or gs (ghostscript) to print the PDF test page"
			command rm -f "$tmp"
			return 1
		end

		echo "Sending 6-page diagnostic from $pdf to $PRINTER_IP:9100..."
		nc -w 10 $PRINTER_IP 9100 < "$tmp"
		command rm -f "$tmp"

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

	case display lcd
			echo "Front Panel"
			echo "----------------------------"
			set -l out (__printer_pjl "@PJL INFO STATUS")
			set -l disp (string match -r 'DISPLAY="([^"]*)"' -- $out)
			set -l code (string match -r 'CODE=([0-9]+)' -- $out)
			set -l text "no reply (offline or busy)"
			if test (count $disp) -ge 2
				set text $disp[2]
			else
				# PJL can answer empty on some firmware; the Printer MIB mirrors the LCD
				set -l lcd (string trim -c '" ' -- (__printer_get $OID_LCD))
				if test -n "$lcd"
					set text "$lcd"
				end
			end
			printf "  %-10s %s\n" "Display:" "$text"
			if test (count $code) -ge 2
				printf "  %-10s %s\n" "Code:" "$code[2]"
			end

		case purge
			set -l cols K C M Y
			set -l single 0
			if set -q argv[2]
				if contains -- (string upper -- "$argv[2]") K C M Y
					set cols (string upper -- "$argv[2]")
					set single 1
				else
					echo "Usage: printer purge [K|C|M|Y]"
					return 1
				end
			end
			if not type -q nc
				echo "Missing dependency: nc"
				return 1
			end
			echo "Sending solid-fill page for $cols to $PRINTER_IP:9100..."
			begin
				printf '%s\n' '%!PS-Adobe-3.0' '%%Creator: printer purge' '%%EndComments' '%%Page: 1 1'
				set -l ys 700 540 380 220
				set -l h 150
				if test $single -eq 1
					set ys 100
					set h 600
				end
				for i in (seq 1 (count $cols))
					set -l c $cols[$i]
					set -l ytop $ys[$i]
					switch $c
						case K; set ink "0 0 0 1"; set txt "1 1 1"
						case C; set ink "1 0 0 0"; set txt "0 0 0"
						case M; set ink "0 1 0 0"; set txt "0 0 0"
						case Y; set ink "0 0 1 0"; set txt "0 0 0"
					end
					printf '%s setcmykcolor newpath 36 %d moveto 540 0 rlineto 0 %d rlineto -540 0 rlineto closepath fill\n' $ink $ytop $h
					printf '%s setrgbcolor /Helvetica-Bold findfont 12 scalefont setfont 44 %d moveto (%s solid fill) show\n' $txt (math $ytop + 30) $c
				end
				printf '%s\n' 'showpage' '%%EOF'
			end | nc -w 5 $PRINTER_IP 9100

		case blank
			if not type -q nc
				echo "Missing dependency: nc"
				return 1
			end
			set -l n 1
			if test -n "$argv[2]"; and string match -qr '^[1-9][0-9]*$' -- "$argv[2]"
				set n $argv[2]
			end
			echo "Sending $n blank page(s) to $PRINTER_IP:9100..."
			begin
				printf '%s\n' '%!PS-Adobe-3.0' '%%Creator: printer blank' '%%EndComments' '%%Page: 1 1'
				for i in (seq 1 $n)
					printf 'showpage\n'
				end
				printf '%s\n' '%%EOF'
			end | nc -w 5 $PRINTER_IP 9100

		case cancel flush
			echo "Sending PJL cancel/reset to printer..."
			printf '\x1b%%-12345X@PJL\r\n@PJL INITIALIZE\r\n@PJL RESET\r\n\x1b%%-12345X' | nc -w 5 $PRINTER_IP 9100 2>&1
			sleep 3
			set -l new_status (__printer_get $OID_STATUS)
			switch "$new_status"
				case 3; echo "Printer is now idle."
				case 4; echo "Printer still reports 'printing' -- may need a power cycle."
				case '*'; echo "Printer status: $new_status"
			end

		case '' summary all
			# show everything
			printer status
			echo
			printer toner
			echo
			printer supplies
			echo
			printer pages
			echo
			printer alerts

		case help '*'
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
	end
end
