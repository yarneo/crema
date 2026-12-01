# Crema AI advisor client: ships finished shots + taste answers to the Mac
# advisor server, polls for the AI's dial-in advice, and applies it.

package require http
package require json

namespace eval ::crema {}

# fill defaults WITHOUT clobbering values already loaded from disk
foreach {__k __v} {
	server_url ""
	auto_qa 1
	min_shot_seconds 8
	theme_variant "dark"
	grinder_name ""
	grinder_range ""
	grinder_mode stepless
	grinder_click 1
	grinder_finer lower
	theme_status ""
	ai_mode "standalone"
	ai_provider "anthropic"
	ai_api_key ""
	ai_model ""
	ai_base_url ""
	setup_complete 0
	last_grind ""
} {
	if {![info exists ::crema_settings($__k)]} { set ::crema_settings($__k) $__v }
}
unset -nocomplain __k __v

# clamp long text at a word boundary with an ellipsis
proc ::crema::trim_words {text max} {
	if {[string length $text] <= $max} { return $text }
	set cut [string range $text 0 [expr {$max - 1}]]
	set sp [string last " " $cut]
	if {$sp > [expr {$max / 2}]} { set cut [string range $cut 0 [expr {$sp - 1}]] }
	return "$cut\u2026"
}

# snap a grind value to the 0.05 grid and format it cleanly (0.10 -> 0.1,
# 0.15 -> 0.15) so manual bumps and AI grinds share a consistent fine scale.
proc ::crema::snap_grind {v} {
	if {![string is double -strict $v]} { return $v }
	set v [expr {round($v * 20) / 20.0}]
	set v [format %.2f $v]
	regsub {(\.\d)0$} $v {\1} v
	return $v
}

proc ::crema::dial_step {} {
	if {$::crema_settings(grinder_mode) ne "clicks"} { return 0.05 }
	set size $::crema_settings(grinder_click)
	if {![string is double -strict $size] || !($size >= 0.0001 && $size <= 100)} { return 1 }
	return $size
}

proc ::crema::dial_number {v} { return [string trimright [string trimright [format %.10f $v] 0] .] }

proc ::crema::dial_direction {delta} {
	return [expr {($delta > 0) == ($::crema_settings(grinder_finer) eq "higher") ? "finer" : "coarser"}]
}

proc ::crema::dial_move {base target} {
	set delta [expr {$target - $base}]
	if {$delta == 0} { return "[::crema::tr {Keep grinder at}] $base" }
	set qty [dial_number [expr {abs($delta)}]]
	if {$::crema_settings(grinder_mode) eq "clicks"} {
		set clicks [expr {round(abs($delta)/double([dial_step]))}]
		set qty "$clicks [::crema::tr [expr {$clicks == 1 ? "click" : "clicks"}]]"
	}
	return "$qty [::crema::tr [dial_direction $delta]]"
}

proc ::crema::dial_prompt {} {
	set direction [expr {$::crema_settings(grinder_finer) eq "higher" ? "Higher" : "Lower"}]
	set text "$direction numbers are finer. Delta is signed dial units (target minus current). Keep dial numbers in the grind action and diagnosis focused on taste and flow."
	if {$::crema_settings(grinder_mode) eq "clicks"} {
		return "One click = [dial_step] dial units. Use only whole clicks from the recorded setting. If a full click would overshoot, keep the dial and consider a yield change. $text"
	}
	return "Stepless dial. $text"
}

proc ::crema::fit_grind {adv base} {
	if {![dict exists $adv actions grind]} { return $adv }
	set action [dict get $adv actions grind]
	set target [::crema::llm::ifdget $action target ""]
	set delta [::crema::llm::ifdget $action delta ""]
	set have_base [expr {[string is double -strict $base] && $base > 0 && $base <= 100}]
	if {$target eq "" && $have_base && [string is double -strict $delta] && $delta != 0} {set target [expr {$base + $delta}]}
	if {![string is double -strict $target] || !($target > 0 && $target <= 100)} {return $adv}
	if {$::crema_settings(grinder_mode) eq "clicks"} {
		set origin [expr {$have_base ? $base : 0}]
		set offset [expr {$target - $origin}]
		set step [dial_step]
		set n [expr {round(abs($offset)/double($step) + 1e-10)}]
		set target [dial_number [expr {$origin + ($offset < 0 ? -1 : 1)*$n*$step}]]
		if {$target <= 0 || $target > 100} {set target [expr {$have_base ? $base : ""}]}
		if {$target eq ""} { dict set adv actions grind target ""; dict set adv actions grind delta 0; return $adv }
	}
	dict set adv actions grind target $target
	if {$have_base} {
		dict set adv actions grind delta [dial_number [expr {$target-$base}]]
		if {($::crema_settings(grinder_mode) eq "clicks" || $::crema_settings(grinder_finer) eq "higher") && ($target != $base || ([dict exists $action target] && [string is double -strict [dict get $action target]] && [dict get $action target] != $target) || ([string is double -strict $delta] && $delta != 0))} {
			set line [dial_move $base $target]
			if {$target != $base} {append line " · $base → $target"}
			foreach {k label unit} {dose_g Dose g target_yield_g Yield g temperature_c Temp °C} {
				if {[dict exists $adv actions $k] && [string is double -strict [dict get $adv actions $k]]} {
					append line " · [::crema::tr $label] [dict get $adv actions $k] $unit"
				}
			}
			if {[dict exists $adv profile action] && [dict get $adv profile action] in {create switch}} {
				set label [::crema::llm::ifdget [dict get $adv profile] switch_to ""]
				if {[dict exists $adv profile created_profile title]} {set label [dict get $adv profile created_profile title]}
				if {$label ne ""} {append line " · [::crema::tr Profile] $label"}
			}
			dict set adv screen_summary $line
		}
	}
	return $adv
}

# New bags have a durable ID. Older shot records use their original coffee and roast date.
proc ::crema::lock_key {bean} {
	if {[dict exists $bean bag_id] && [dict get $bean bag_id] ne ""} {return [list bag [dict get $bean bag_id]]}
	set key [list legacy]
	foreach k {name roaster roast_date} {lappend key [string trim [::crema::llm::ifdget $bean $k ""]]}
	return $key
}

proc ::crema::bag_locks {bean} {
	set key [lock_key $bean]
	if {[info exists ::crema_settings(bag_locks)] && [dict exists $::crema_settings(bag_locks) $key]} {
		return [dict get $::crema_settings(bag_locks) $key]
	}
	return {}
}

proc ::crema::fixed_settings {locks} {
	set parts {}
	foreach {field label unit} {dose_g Dose { g} grind Grind {}} {
		if {[dict exists $locks $field]} {lappend parts "[tr $label] [dict get $locks $field]$unit"}
	}
	return [join $parts " · "]
}

proc ::crema::lock_prompt {bean} {
	set locks [bag_locks $bean]
	if {![dict size $locks]} {return ""}
	set values {}
	foreach {field label unit} {dose_g dose { g} grind grind {}} {
		if {[dict exists $locks $field]} {lappend values "$label [dict get $locks $field]$unit"}
	}
	return "Fixed for this bag: [join $values {, }]. Keep these exact settings in all actions and explanations, including on a profile change. Adjust other settings when useful."
}

proc ::crema::fit_bag_advice {adv base bean} {
	set adv [fit_grind $adv $base]
	set locks [bag_locks $bean]
	set conflict 0
	foreach {field path} {dose_g {actions dose_g} grind {actions grind target}} {
		if {![dict exists $locks $field]} {continue}
		set fixed [dict get $locks $field]
		if {[dict exists $adv {*}$path]} {
			set wanted [dict get $adv {*}$path]
			if {[string is double -strict $wanted] && $wanted != $fixed} {set conflict 1}
		}
		dict set adv {*}$path $fixed
		if {$field eq "grind"} {
			set delta 0
			if {[string is double -strict $base]} {set delta [dial_number [expr {$fixed - $base}]]}
			dict set adv actions grind delta $delta
		}
	}
	if {$conflict} {
		set summary "[tr {Fixed for this bag}] · [fixed_settings $locks]"
		foreach {field label unit path} {dose_g Dose { g} {actions dose_g} grind Grind {} {actions grind target}
			yield Yield { g} {actions target_yield_g} temperature Temp { °C} {actions temperature_c}} {
			if {![dict exists $locks $field] && [dict exists $adv {*}$path] && [string is double -strict [dict get $adv {*}$path]]} {
				append summary " · [tr $label] [dict get $adv {*}$path]$unit"
			}
		}
		dict set adv screen_summary $summary
		dict set adv diagnosis [tr {The fixed settings are kept for this bag.}]
	}
	return $adv
}

# Store crema settings at the WRITABLE homedir root - the same place the core
# settings.tdb lives - NOT under the skin folder, which on a tablet can be a
# read-only bundle where writes silently fail (device bug #1).
proc ::crema::settings_filename {} {
	return "[homedir]/crema_settings.tdb"
}

# one-time migration: pull any settings shipped in the old skin-dir location
proc ::crema::legacy_settings_filename {} {
	return "[skin_directory]/crema_settings.tdb"
}

proc ::crema::load_settings {} {
	set loaded 0
	catch {
		array set ::crema_settings [encoding convertfrom utf-8 [read_binary_file [::crema::settings_filename]]]
		set loaded 1
	}
	if {!$loaded} {
		# first run on this device: seed from the bundled defaults, then own it
		catch {
			array set ::crema_settings [encoding convertfrom utf-8 [read_binary_file [::crema::legacy_settings_filename]]]
		}
	}
	# theme_status is a "saved - restart to apply" nudge meant for the moments
	# right after you press the button. It gets persisted with everything else,
	# so it survived the very restart it was asking for and then sat on the
	# settings page claiming a pending change that had already happened.
	set ::crema_settings(theme_status) ""
}

proc ::crema::save_settings {} {
	# the grinder name feeds shot metadata (and thus the advisor prompt)
	catch {
		set ::settings(grinder_model) $::crema_settings(grinder_name)
	}
	if {[catch {
		iconik_array_to_file ::crema_settings [::crema::settings_filename]
	} err]} {
		msg -ERROR "crema: save_settings failed: $err (file [::crema::settings_filename])"
	}
}

namespace eval ::crema::advisor {
	variable last_shot_id ""
	variable poll_attempts 0
	variable max_poll_attempts 60
	variable advice_seen 1

	# snapshot of the just-finished shot, captured at flow-end so that
	# steaming/watering afterwards can't corrupt it. Rating can happen now
	# or later (device bug #4).
	variable pending_shot ""    ;# server mode: the ::shot::create JSON, or ""
	variable pending_desc ""    ;# short label for the "rate later" prompt
	variable pending_record ""  ;# frozen settings and curves for this cup

	proc mark_seen {} {
		variable advice_seen
		set advice_seen 1
	}

	proc standalone {} { return [expr {$::crema_settings(ai_mode) eq "standalone"}] }

	# called by the shot-finish hook: freeze this shot's data
	proc capture_shot {{setup {}}} {
		variable pending_shot
		variable pending_desc
		variable pending_record
		if {$pending_record ne ""} { catch { ::crema::store::save $pending_record } }
		if {[catch { set pending_record [::crema::store::capture $setup] } err]} {
			msg -ERROR "crema: capture_shot (store) failed: $err"
			set pending_record ""
		}
		if {![standalone]} {
			if {[catch { set pending_shot [::shot::create] } err]} {
				msg -ERROR "crema: capture_shot failed: $err"
				set pending_shot ""
			}
		}
		set secs "?"
		catch { set secs "[format %.0f [lindex [espresso_elapsed range end end] 0]]s" }
		set bean [string trim $::settings(bean_type)]
		if {$bean eq ""} { set bean "shot" }
		set pending_desc "$bean · $secs"
		# the home chart's idle ghost is now stale
		catch { ::crema::pages::crema_home::ghost_invalidate }
		chime
	}

	# An audible mark at the end of a shot, the way Bestpresso does it. You are
	# looking at the cup and the scale, not the tablet, so the moment the shot
	# is captured and ready to rate is worth hearing.
	#
	# Off by setting crema_settings(shot_chime) to 0. Every call is caught:
	# `borg` only exists on Android, and a missing beep must never be able to
	# interfere with saving a shot.
	proc chime {} {
		if {[ifexists ::crema_settings(shot_chime) 1] == 0} { return }
		catch { borg beep }
	}

	proc has_pending {} {
		variable pending_shot
		variable pending_record
		if {[standalone]} { return [expr {$pending_record ne ""}] }
		return [expr {$pending_shot ne ""}]
	}

	proc clear_pending {} {
		variable pending_shot
		variable pending_desc
		variable pending_record
		set pending_shot ""
		set pending_desc ""
		set pending_record ""
	}

	# Save the shot + rating to the local history WITHOUT calling the AI. Mirrors
	# send_shot_standalone's record assembly (settled final yield + answers) but
	# stores advice as null instead of firing the LLM - for when the barista just
	# wants to log the shot with no wait and no model call.
	proc save_rating_only {answers_list} {
		variable pending_record
		set rec $pending_record
		if {$rec eq ""} { set rec [::crema::store::capture] }
		# upgrade to the settled scale weight, same as the advice path does
		set cap_yield ""
		catch { set cap_yield [dict get $rec final_yield_g] }
		set dw [settled_final_yield $cap_yield]
		if {$dw ne ""} { dict set rec final_yield_g $dw }
		set ans [dict create]
		foreach {k v} $answers_list { dict set ans $k $v }
		dict set rec answers $ans
		dict set rec advice null
		if {![::crema::store::save $rec]} { return 0 }
		clear_pending
		return 1
	}

	# advice display state, read by the crema_advice page
	variable status "idle"   ;# idle | sending | waiting | done | error
	variable advice
	array set advice {}

	proc json_escape {s} {
		return [string map [list "\\" "\\\\" "\"" "\\\"" "\n" "\\n" "\r" "" "\t" "\\t"] $s]
	}

	proc log_daily {answers} {
		variable pending_record
		if {![dict exists $pending_record id]} {error [::crema::tr {Could not save. Try again.}]}
		set rec $pending_record
		dict set answers daily_log 1
		dict set rec answers $answers
		dict set rec advice null
		if {![::crema::store::save $rec]} {error [::crema::tr {Could not save. Try again.}]}
		if {![standalone]} {
			set id [dict get $rec id]
			set folder [file join [homedir] crema_daily_outbox]
			file mkdir $folder
			set path [file join $folder "$id.request"]
			if {![file exists $path]} {
				if {![dict exists $pending_record archive_key]} {
					dict set pending_record archive_key "$id-[clock microseconds]-[expr {int(rand()*1000000)}]"
				}
				dict set answers crema_archive_key [dict get $pending_record archive_key]
				set upload [list $::crema_settings(server_url) [build_payload $answers]]
				set f [open "$path.tmp" w]
				try {
					fconfigure $f -encoding utf-8
					puts $f $upload
				} finally {close $f}
				file rename -force "$path.tmp" $path
			}
			after 0 ::crema::advisor::flush_daily
		}
	}

	variable daily_upload ""
	variable daily_timer ""
	proc flush_daily {} {
		variable daily_upload; variable daily_timer
		after cancel $daily_timer
		set daily_timer ""
		if {$daily_upload ne "" || [standalone]} return
		foreach path [glob -nocomplain -directory [file join [homedir] crema_daily_outbox] *.request] {
			if {[catch {lassign [read_saved_dict $path] url body}] || $url ne $::crema_settings(server_url)} continue
			set daily_upload $path
			if {[catch {::http::geturl "$url/shot/history" -type application/json -timeout 8000 \
				-query [encoding convertto utf-8 $body] -command [list [namespace current]::daily_sent $path]}]} {
				set daily_upload ""
				set daily_timer [after 60000 [namespace current]::flush_daily]
			}
			return
		}
	}
	proc daily_sent {path tok} {
		variable daily_upload ""; variable daily_timer
		set ok 0
		catch {set ok [expr {[::http::ncode $tok] == 200 && [dict exists [::json::json2dict [::http::data $tok]] shot_id]}]}
		catch {::http::cleanup $tok}
		if {$ok} {file delete $path}
		set daily_timer [after [expr {$ok ? 0 : 60000}] [namespace current]::flush_daily]
	}

	# Build {"shot": <v2 shot json>, "answers": {...}} for the server.
	# Uses the frozen snapshot from shot-finish if present (so steaming after
	# the shot doesn't change the curves), else a fresh create.
	proc build_payload {answers_list} {
		variable pending_shot
		if {$pending_shot ne ""} {
			set shot_json $pending_shot
		} else {
			set shot_json [::shot::create]
		}
		variable pending_record
		if {[dict exists $pending_record brewed_profile]} {
			# The server already persists string-valued answers. Keep the exact
			# native setup with the shot, including post-shot grinder corrections.
			set setup {}
			foreach key {brewed_profile bean dose_g grinder} {
				dict set setup $key [dict get $pending_record $key]
			}
			if {[dict exists $pending_record brewed_steps]} { dict set setup brewed_steps [dict get $pending_record brewed_steps] }
			lappend answers_list crema_brew_setup $setup
		}
		if {[dict exists $pending_record id]} {dict set answers_list crema_local_id [dict get $pending_record id]}
		if {[dict exists $pending_record bean bag_id]} { dict set answers_list crema_bag_id [dict get $pending_record bean bag_id] }
		# Existing Mac companions pass free_note straight through to the model.
		if {[dict exists $answers_list taste_goal]} {
			set fit [::crema::store::shot_goal_fit [dict replace $pending_record answers $answers_list]]
			set goal_text [::crema::store::taste_goal_prompt [dict get $answers_list taste_goal] $fit]
			if {$goal_text ne ""} {
				set note ""
				if {[dict exists $answers_list free_note]} { set note [dict get $answers_list free_note] }
				append note "\n$goal_text"
				if {[dict exists $answers_list comparison_observation]} {
					append note "\n[::crema::llm::comparison_feedback $answers_list]"
				}
				# A prior Save only lives on the tablet. Include its observation
				# when the next request is handled by a Mac companion.
				foreach prior [previous_for $pending_record] {
					if {[dict exists $prior answers comparison_observation]} {
						append note "\nEarlier shot from this bag ([dict get $prior created_at]): [::crema::llm::comparison_feedback [dict get $prior answers]]"
						break
					}
				}
				dict set answers_list free_note [string trim $note]
			}
		}
		dict set answers_list crema_grinder_dial [::crema::dial_prompt]
		dict append answers_list free_note "\n[::crema::dial_prompt]"
		set bean [::crema::llm::ifdget $pending_record bean [current_bag]]
		set constraint [::crema::lock_prompt $bean]
		if {$constraint ne ""} {dict append answers_list free_note "\n$constraint"}
		set pairs {}
		foreach {k v} $answers_list {
			if {[string is double -strict $v]} {
				lappend pairs "\"[json_escape $k]\": $v"
			} else {
				lappend pairs "[::crema::llm::jstr $k]: [::crema::llm::jstr $v]"
			}
		}
		return "\{\"shot\": $shot_json, \"answers\": \{[join $pairs ", "]\}\}"
	}

	# For compatible-mode (the Mac server), verify the configured server is
	# reachable; if not, auto-discover it on the LAN and re-point, THEN proceed.
	# For direct-API providers, just proceed. ready_cb is always run exactly once.
	# This is what makes a changed Mac IP self-heal instead of failing advice.
	# Cached "the server is reachable" flag. Once a request succeeds (or a health
	# check / discovery confirms the server), skip the pre-flight health round-trip
	# on every subsequent request - so steady-state advice has ZERO discovery
	# overhead. A failed advice request clears it, so the NEXT request re-checks and
	# auto-discovers if the Mac's IP moved.
	variable server_verified 0

	proc ensure_server_reachable {ready_cb} {
		variable server_verified
		if {[::crema::llm::provider] ni {compatible server}} { after 0 $ready_cb ; return }
		# ALWAYS health-check first (2.5s cap, ~50ms when reachable). We must NOT
		# trust a cached server_verified: the Mac's IP changes on DHCP renewal, so a
		# verified flag from a prior shot can point at a now-dead IP. Skipping the
		# check there sent the 90s advice POST straight at the stale IP and hung the
		# whole minute the barista saw. The cheap health probe catches a moved server
		# and hands off to LAN discovery in seconds instead.
		set base [::crema::llm::base_url]
		if {[catch {
			::http::geturl "$base/health" -timeout 2500 \
				-command [list ::crema::advisor::_reach_done $ready_cb]
		}]} {
			::crema::llm::discover_server [list ::crema::advisor::_reach_after $ready_cb]
		}
	}
	proc _reach_done {ready_cb tok} {
		variable server_verified
		set ok 0
		catch { if {[::http::ncode $tok] == 200 && [string match *claude* [::http::data $tok]]} { set ok 1 } }
		catch { ::http::cleanup $tok }
		if {$ok} { set server_verified 1 ; after 0 $ready_cb ; return }
		# unreachable -> scan the LAN for the server, then proceed regardless
		::crema::llm::discover_server [list ::crema::advisor::_reach_after $ready_cb]
	}
	proc _reach_after {ready_cb found} {
		variable server_verified
		if {$found ne ""} { set server_verified 1 }
		after 0 $ready_cb
	}

	proc send_shot {answers_list} {
		variable status
		variable advice_seen
		set advice_seen 0
		set status "waiting"
		::crema::advisor::update_advice_page
		if {[standalone]} {
			variable pending_record
			ensure_server_reachable [list ::crema::advisor::send_shot_standalone $answers_list $pending_record]
		} else {
			variable pending_record
			if {$pending_record ne ""} {
				dict set pending_record answers $answers_list
				::crema::store::save $pending_record
			}
			send_shot_server $answers_list
		}
	}

	# --- standalone: call the AI provider directly, store the result -------
	variable pending_answers ""
	# whether the last advice request was a "starting point" (no shot) - so the
	# error-state "Try again" button knows to re-run the STARTER, not a shot retry
	variable last_request_starter 0

	# The final shot weight (grams), exactly as every de1app skin reads it:
	# ::settings(drink_weight) - the drip-corrected, settled scale weight written by
	# save_drink_weight on after_flow_complete. de1app's own shot save does literally
	# this (shot.tcl):  out = ::settings(drink_weight), fall back to pour_volume.
	#
	# NO sanity band. The old version cross-checked this against a "flow-validated"
	# value and rejected it when they disagreed - but that anchor was pour_volume
	# (a mL volume estimate that balloons on gushers), so a perfectly good scale
	# reading like 45.5g got thrown away and the AI was fed the wrong ratio. de1app
	# trusts drink_weight outright; so do we. ref is unused, kept for call-site compat.
	proc settled_final_yield {{ref ""}} {
		foreach var {::settings(drink_weight) ::de1(final_espresso_weight)} {
			set v ""
			catch { set v [set $var] }
			if {[string is double -strict $v] && $v > 0.3 && $v < 500} {
				return [format %.1f $v]
			}
		}
		return ""
	}

	proc send_shot_standalone {answers_list rec} {
		variable status
		variable pending_answers
		variable last_request_starter
		set last_request_starter 0
		# assemble the payload/record from the frozen shot + answers
		if {$rec eq ""} { set rec [::crema::store::capture] }
		# The curves were frozen at flow-end, but the FINAL WEIGHT only settles a
		# few seconds later (after_flow_complete -> ::de1(final_espresso_weight) ->
		# ::settings(drink_weight)): the DE1 stops the pump early to leave room for
		# drips, so the weight vector's last value is several grams SHORT of the
		# real drink weight. By questionnaire-submit time that settled value is
		# authoritative - use it so the advisor sees the TRUE yield/ratio, not a
		# pre-drip undercount (which made it wrongly think the shot fell short of
		# target and keep prescribing "extend the yield").
		set cap_yield ""
		catch { set cap_yield [dict get $rec final_yield_g] }
		set dw [settled_final_yield $cap_yield]
		if {$dw ne ""} { dict set rec final_yield_g $dw }
		set ans [dict create]
		foreach {k v} $answers_list { dict set ans $k $v }
		dict set rec answers $ans
		set pending_answers $rec
		::crema::store::save $rec
		if {![::crema::llm::configured]} {
			set status "error"
			set ::crema::advisor::advice(error) "No API key set. Settings > AI setup."
			::crema::advisor::update_advice_page
			return
		}
		::crema::llm::get_advice_async $rec [previous_for $rec] \
			[list ::crema::advisor::standalone_done $rec]
	}

	# recent shots for the same bean, minus this shot's own record
	proc previous_for {rec} {
		if {![dict exists $rec bean name] || [dict get $rec bean name] eq ""} { return {} }
		set before ""; catch { set before [dict get $rec id] }
		return [::crema::store::recent 8 [dict get $rec bean name] $before [dict get $rec bean] {} 1]
	}

	# run (or re-run) advice for a shot already in the local store - e.g. one
	# whose advice failed earlier or was never requested. The stored record IS
	# the payload (curves + answers). On success the record is updated in place.
	# cb is called {cb ok <advice>} / {cb error <msg>}.
	proc advise_stored {id cb} {
		if {![::crema::llm::configured]} {
			after 0 [list {*}$cb error "No API key set. Settings > AI setup."]
			return
		}
		set rec [::crema::store::get $id]
		if {[::crema::store::skipped $rec]} {after 0 [list {*}$cb error [::crema::tr {Skipped for dial-in}]]; return}
		if {![dict size $rec]} {
			after 0 [list {*}$cb error "Shot not found."]
			return
		}
		# route through ensure_server_reachable so a moved Mac-server IP is
		# rediscovered (no-op for direct-provider modes) - same as the shot path
		ensure_server_reachable [list ::crema::llm::get_advice_async $rec [previous_for $rec] \
			[list ::crema::advisor::advise_stored_done $rec $cb]]
	}
	proc advise_stored_done {rec cb outcome payload} {
		if {$outcome ne "ok"} { after 0 [list {*}$cb error $payload]; return }
		set latest [::crema::store::get [dict get $rec id]]
		if {![dict size $latest] || [::crema::store::skipped $latest]} {after 0 [list {*}$cb error [::crema::tr {Skipped for dial-in}]]; return}
		set rec $latest
		set payload [::crema::fit_bag_advice $payload [::crema::llm::ifdget $rec grinder_setting ""] [dict get $rec bean]]
		dict set rec advice $payload
		catch { ::crema::store::save $rec }
		after 0 [list {*}$cb ok $payload]
	}

	# Re-ask the AI about a stored shot with the barista's disagreement. The
	# revised advice replaces the shot's advice; the reason is kept on the record.
	proc reconsider_stored {id reason cb} {
		if {![::crema::llm::configured]} {
			after 0 [list {*}$cb error "No API key set. Settings > AI setup."]
			return
		}
		set rec [::crema::store::get $id]
		if {[::crema::store::skipped $rec]} {after 0 [list {*}$cb error [::crema::tr {Skipped for dial-in}]]; return}
		if {![dict size $rec]} {
			after 0 [list {*}$cb error "Shot not found."]
			return
		}
		# route through ensure_server_reachable so a moved Mac-server IP is
		# rediscovered (no-op for direct-provider modes) - Reconsider used to hit
		# the stale IP directly and error instantly when the Mac's DHCP IP changed
		ensure_server_reachable [list ::crema::llm::get_advice_async $rec [previous_for $rec] \
			[list ::crema::advisor::reconsider_done $rec $reason $cb] $reason]
	}
	proc reconsider_done {rec reason cb outcome payload} {
		if {$outcome ne "ok"} { after 0 [list {*}$cb error $payload]; return }
		set latest [::crema::store::get [dict get $rec id]]
		if {![dict size $latest] || [::crema::store::skipped $latest]} {after 0 [list {*}$cb error [::crema::tr {Skipped for dial-in}]]; return}
		set rec $latest
		set payload [::crema::fit_bag_advice $payload [::crema::llm::ifdget $rec grinder_setting ""] [dict get $rec bean]]
		dict set rec advice $payload
		dict set rec rebuttal $reason
		catch { ::crema::store::save $rec }
		after 0 [list {*}$cb ok $payload]
	}

	# STARTER: for a bean with NO shots yet, ask the AI for a starting point
	# (profile + grind + dose + ratio + temp) from the bean alone. Shows on the
	# advice page like any advice; the same Apply button applies it. Nothing is
	# saved to the shot store (there's no shot) - it's a starting recommendation.
	proc request_starter {} {
		variable status
		variable advice
		variable advice_seen
		variable advice_bean
		variable last_request_starter
		set last_request_starter 1
		if {![::crema::llm::configured]} {
			set status "error"
			set advice(error) "No API key set. Settings > AI setup."
			update_advice_page
			return
		}
		# a starting point leans hardest on the roast level - without it the rec is
		# a guess. Nudge the barista to set it (one tap on the Beans page) before
		# spending a call, but leave the "Get a starting point" button in place.
		if {[string trim [ifexists ::settings(bean_roast_level) ""]] eq ""} {
			set status "empty"
			update_advice_page
			catch { dui item config crema_advice adv_wait \
				-text "Set the roast level on the Beans page first (light / medium / dark).\nIt's the biggest input for a good starting point - then tap Get a starting point." }
			return
		}
		set advice_seen 0
		set status "waiting"
		set advice_bean [string trim [ifexists ::settings(bean_type) ""]]
		update_advice_page
		set rec [dict create \
			bean [dict replace [current_bag] roast_level [ifexists ::settings(bean_roast_level) ""]] \
			grinder [dict create \
				model [ifexists ::crema_settings(grinder_name) [ifexists ::settings(grinder_model) ""]] \
				setting [ifexists ::settings(grinder_setting) ""]] \
			dose_g [ifexists ::settings(grinder_dose_weight) ""]]
		ensure_server_reachable [list ::crema::llm::get_advice_async $rec {} [list ::crema::advisor::starter_done] "" 1]
	}

	proc starter_done {outcome payload} {
		variable status
		variable advice
		variable advice_bean
		variable server_verified
		if {$outcome ne "ok"} {
			msg -ERROR "crema: starter advice failed: $payload"
			set server_verified 0
			set status "error"
			set advice(error) $payload
			deliver_advice
			return
		}
		set server_verified 1
		ingest_advice $payload
		set advice_bean [string trim [ifexists ::settings(bean_type) ""]]
		set status "done"
		catch { msg -INFO "crema: starter advice: $advice(summary)" }
		deliver_advice
	}

	# re-run advice on EVERY stored shot with the current provider/prompt.
	# Oldest-first so each shot's history reflects the updated earlier advice.
	# Synchronous (blocks) - it's a one-off batch, run off the main UI flow.
	proc readvise_all {} {
		if {![::crema::llm::configured]} { msg -ERROR "crema: readvise_all: not configured"; return }
		set ids {}
		catch {
			foreach f [glob -nocomplain "[::crema::store::dir]/*.shot"] {
				set b [file rootname [file tail $f]]
				if {[string is integer -strict $b]} { lappend ids $b }
			}
		}
		set ids [lsort -integer $ids]
		set n [llength $ids]
		set i 0
		foreach id $ids {
			incr i
			set rec [::crema::store::get $id]
			if {![dict size $rec] || [::crema::store::skipped $rec]} { continue }
			if {[catch {
				set adv [::crema::llm::get_advice $rec [previous_for $rec]]
				dict set rec advice [::crema::fit_bag_advice $adv [::crema::llm::ifdget $rec grinder_setting ""] [dict get $rec bean]]
				::crema::store::save $rec
				msg -INFO "crema: readvise ${i}/${n} id=$id -> [dict get $adv screen_summary]"
			} e]} {
				msg -ERROR "crema: readvise ${i}/${n} id=$id FAILED: $e"
			}
		}
		msg -INFO "crema: readvise_all done ($n shots)"
	}

	# re-request advice for the last shot after a failure, without losing it
	proc retry {} {
		variable status
		variable pending_answers
		variable last_request_starter
		if {![::crema::llm::configured]} {
			set status "error"
			set ::crema::advisor::advice(error) "No API key set. Settings > AI setup."
			::crema::advisor::update_advice_page
			return
		}
		# No pending shot to resend means the failed request was a STARTING-POINT
		# (there's no other way to reach the error state without a pending shot).
		# Re-run the starter - this also works after an app restart, where the
		# last_request_starter flag has reset but pending_answers is still empty.
		if {$last_request_starter || $pending_answers eq ""} {
			request_starter
			return
		}
		set ::crema::advisor::advice_seen 0
		set status "waiting"
		::crema::advisor::update_advice_page
		set rec $pending_answers
		ensure_server_reachable [list ::crema::llm::get_advice_async $rec [previous_for $rec] \
			[list ::crema::advisor::standalone_done $rec]]
	}

	proc standalone_done {rec outcome payload} {
		variable status
		variable advice
		variable server_verified
		if {$outcome ne "ok"} {
			msg -ERROR "crema: standalone advice failed: $payload"
			set server_verified 0
			set status "error"
			set advice(error) $payload
			# keep the rated shot + feedback so it isn't lost and can be retried
			catch { ::crema::store::save $rec }
			deliver_advice
			return
		}
		set server_verified 1
		set payload [ingest_advice $payload [::crema::llm::ifdget $rec grinder_setting ""] [dict get $rec bean]]
		variable advice_bean
		set advice_bean ""
		catch { set advice_bean [string trim [dict get $rec bean name]] }
		# persist the rated shot + its advice to local memory
		dict set rec advice $payload
		catch { ::crema::store::save $rec }
		set status "done"
		msg -INFO "crema: advice (standalone): $advice(summary)"
		deliver_advice
	}

	proc send_shot_server {answers_list} {
		variable server_dial [::crema::llm::ifdget $answers_list grinder_setting_now [ifexists ::settings(grinder_setting) ""]]
		variable status
		variable poll_attempts
		if {[catch {
			set payload [build_payload $answers_list]
			set url "$::crema_settings(server_url)/shot"
			set status "sending"
			::http::geturl $url -method POST -type "application/json" \
				-query [encoding convertto utf-8 $payload] -timeout 15000 \
				-command ::crema::advisor::send_done
			set poll_attempts 0
		} err]} {
			msg -ERROR "crema: send_shot failed: $err"
			set status "error"
			set ::crema::advisor::advice(error) "Could not reach advisor: $err"
			::crema::advisor::update_advice_page
		}
	}

	proc send_done {token} {
		variable status
		variable last_shot_id
		if {[catch {
			set ncode [::http::ncode $token]
			set body [encoding convertfrom utf-8 [::http::data $token]]
			::http::cleanup $token
			if {$ncode != 200} { error "server returned $ncode" }
			set response [::json::json2dict $body]
			set last_shot_id [dict get $response shot_id]
			set status "waiting"
			::crema::advisor::update_advice_page
			after 4000 [list ::crema::advisor::poll_advice]
			msg -INFO "crema: shot sent, id=$last_shot_id"
		} err]} {
			msg -ERROR "crema: send_done failed: $err"
			set status "error"
			set ::crema::advisor::advice(error) "Upload failed: $err"
			::crema::advisor::update_advice_page
		}
	}

	proc poll_advice {} {
		variable last_shot_id
		variable poll_attempts
		variable max_poll_attempts
		variable status
		if {$status ne "waiting"} { return }
		if {[incr poll_attempts] > $max_poll_attempts} {
			set status "error"
			set ::crema::advisor::advice(error) "Timed out waiting for advice"
			::crema::advisor::update_advice_page
			return
		}
		if {[catch {
			::http::geturl "$::crema_settings(server_url)/advice/$last_shot_id" \
				-timeout 10000 -command ::crema::advisor::poll_done
		} err]} {
			msg -ERROR "crema: poll failed: $err"
			after 5000 [list ::crema::advisor::poll_advice]
		}
	}

	proc poll_done {token} {
		variable status
		variable advice
		if {$status ne "waiting"} { catch { ::http::cleanup $token }; return }
		# NOTE: no `return` inside the catch body — catch intercepts it as an
		# error code and we'd schedule the poll loop twice per cycle.
		set action repoll
		if {[catch {
			set body [encoding convertfrom utf-8 [::http::data $token]]
			::http::cleanup $token
			set response [::json::json2dict $body]
			set rstatus [dict get $response status]
			if {$rstatus eq "error"} {
				set status "error"
				set advice(error) [dict get $response error]
				set action refresh
			} elseif {$rstatus eq "done"} {
				variable server_dial
				ingest_advice [dict get $response advice] $server_dial
				set status "done"
				set action deliver
				msg -INFO "crema: advice received: $advice(summary)"
			}
		} err]} {
			msg -ERROR "crema: poll_done failed: $err"
		}
		if {$action eq "repoll"} {
			after 5000 [list ::crema::advisor::poll_advice]
		} elseif {$action eq "deliver"} {
			::crema::advisor::deliver_advice
		} else {
			::crema::advisor::update_advice_page
		}
	}

	# Parse a server advice dict into the local advice array
	proc ingest_advice {adv {base ""} {bean ""}} {
		if {$base eq ""} {set base [ifexists ::settings(grinder_setting) ""]}
		set raw $adv
		if {$bean eq ""} {set bean [current_bag]}
		set adv [::crema::fit_bag_advice $adv $base $bean]
		variable advice
		array unset advice
		set advice(raw) $raw
		set advice(grind_base) $base
		set advice(summary)    [dict get $adv screen_summary]
		set advice(diagnosis)  [dict get $adv diagnosis]
		set advice(confidence) [dict get $adv confidence]
		foreach {key path} {
			grind_delta  {actions grind delta}
			grind_target {actions grind target}
			dose_g       {actions dose_g}
			yield_g      {actions target_yield_g}
			temp_c       {actions temperature_c}
		} {
			set advice($key) ""
			catch {
				set v [dict get $adv {*}$path]
				if {[string is double -strict $v]} { set advice($key) $v }
			}
		}
		set advice(profile_action) "keep"
		set advice(profile_switch_to) ""
		set advice(profile_reason) ""
		catch { set advice(profile_action) [dict get $adv profile action] }
		catch { set advice(profile_switch_to) [dict get $adv profile switch_to] }
		catch { set advice(profile_reason) [dict get $adv profile reason] }
		set advice(created_profile) ""
		catch {
			set cp [dict get $adv profile created_profile]
			if {[dict exists $cp steps]} { set advice(created_profile) $cp }
		}
		return $adv
	}

	# Apply a stored shot's advice dict directly (from the history detail page):
	# load it into the advice array, then run the same appliers as the live
	# screen (grind number, dose/yield/temp -> profile + DE1, profile create/switch).
	proc apply_stored_advice {adv {base ""}} {
		ingest_advice $adv $base
		apply_advice
	}

	# Older records can recover the original profile from de1app's own history.
	# The server keeps the DE1 start clock. Older local records have a finish
	# clock instead, so corroborate the candidate using both captured curves.
	proc archived_setup {rec} {
		set times {}
		if {[dict exists $rec clock] && [string is integer -strict [dict get $rec clock]]} {
			lappend times [dict get $rec clock]
		} elseif {[dict exists $rec id] && [dict exists $rec duration_s] && [string is double -strict [dict get $rec duration_s]]} {
			set start [expr {round([dict get $rec id] - [dict get $rec duration_s])}]
			for {set t [expr {$start-4}]} {$t <= $start+4} {incr t} { lappend times $t }
		}
		foreach t $times {
			set path [file join [homedir] history "[clock format $t -format %Y%m%dT%H%M%S].shot"]
			if {![file exists $path] || [catch {set native [read_saved_dict $path]}]} continue
			if {![dict exists $native settings] || [dict get $native clock] != $t} continue
			set source [dict get $native settings]
			if {![dict exists $source bean_type] || [string trim [dict get $source bean_type]] ne [dict get $rec bean name]} continue
			if {![dict exists $rec clock]} {
				if {[llength [dict get $rec elapsed]] < 4 || [dict get $rec elapsed] ne [dict get $native espresso_elapsed] ||
					[dict get $rec pressure] ne [dict get $native espresso_pressure]} continue
			}
			dict set rec brewed_profile $source
			dict set rec dose_g [dict get $source grinder_dose_weight]
			return $rec
		}
		error [::crema::tr "The original brew profile is unavailable for this shot."]
	}

	proc select_replay_bean {rec grind} {
		::crema::pages::crema_beans::ensure_lib
		set bean [dict get $rec bean]
		set slot {}
		foreach {source field setting} {name name bean_type roaster roaster bean_brand roast_date roast roast_date roast_level level bean_roast_level} {
			set value [::crema::pages::crema_beans::ifdict $bean $source ""]
			if {$value eq "null"} { set value "" }
			dict set slot $field $value
			set ::settings($setting) $value
		}
		dict set slot bag_id [::crema::pages::crema_beans::ifdict $bean bag_id ""]
		set idx 0
		foreach b $::crema_settings(beans) {
			set matches 1
			foreach key {name roaster roast bag_id} {
				if {[::crema::pages::crema_beans::ifdict $b $key ""] ne [dict get $slot $key]} {set matches 0; break}
			}
			if {$matches} break
			incr idx
		}
		set slot [dict merge [lindex $::crema_settings(beans) $idx] $slot]
		if {[dict get $slot bag_id] eq ""} { dict unset slot bag_id }
		dict set slot dose [dict get $rec dose_g]
		dict set slot grind $grind
		lset ::crema_settings(beans) $idx $slot
		set ::crema_settings(bean_sel) $idx
	}

	# Make a separate copy so reloading this revision cannot overwrite a profile
	# of the same title. Repeated restores reuse an identical copy.
	proc replay_profile_file {id profile} {
		if {![string is integer -strict $id]} { error "Invalid shot ID" }
		set base "crema_shot_$id"
		set filename $base
		for {set i 1} {1} {incr i} {
			set path [file join [homedir] profiles "$filename.tcl"]
			if {![file exists $path]} break
			if {[list {*}[read_saved_dict $path]] eq [list {*}$profile]} { return $filename }
			set filename "${base}_$i"
		}
		set tmp [file tempfile path_tmp [file join [homedir] profiles .crema-shot]]
		try {
			fconfigure $tmp -encoding utf-8
			puts $tmp $profile
			close $tmp
			file rename $path_tmp $path
		} finally {
			catch {close $tmp}
			catch {file delete $path_tmp}
		}
		return $filename
	}

	proc replay_setup {rec} {
		set rec [::crema::history::brew_record $rec]
		if {![dict exists $rec brewed_profile]} { set rec [archived_setup $rec] }
		set source [dict get $rec brewed_profile]
		set profile {}
		foreach key [profile_vars] {
			if {[dict exists $source $key]} { dict set profile $key [dict get $source $key] }
		}
		set type [::profile::fix_profile_type [dict get $profile settings_profile_type]]
		if {$type ni {settings_2a settings_2b settings_2c} || [dict get $profile profile_title] eq "" ||
			($type eq "settings_2c" && ![llength [dict get $profile advanced_shot]])} {
			error [::crema::tr "The original brew profile is unavailable for this shot."]
		}
		set title [dict get $profile profile_title]
		set grind [dict get $rec grinder setting]
		if {$grind eq "null"} {set grind ""}
		set dose [dict get $rec dose_g]
		dict set profile settings_profile_type $type
		dict set profile profile_grinder_dose_weight $dose
		dict set profile profile_grinder_setting $grind
		dict set profile read_only 0
		dict set profile read_only_backup {}
		return [dict create bean [dict get $rec bean] grinder [dict get $rec grinder] dose_g $dose brewed_profile $profile]
	}

	proc daily_recipe {bean} {
		set key [::crema::lock_key $bean]
		if {[info exists ::crema_settings(daily_recipes)] && [dict exists $::crema_settings(daily_recipes) $key]} {
			return [dict get $::crema_settings(daily_recipes) $key]
		}
		return {}
	}

	proc save_daily {bean recipe} {
		set key [::crema::lock_key $bean]
		set old [ifexists ::crema_settings(daily_recipes) {}]
		set next $old
		if {$recipe eq ""} {dict unset next $key} else {dict set next $key $recipe}
		set ::crema_settings(daily_recipes) $next
		::crema::save_settings
		if {[catch {dict get [read_saved_dict [::crema::settings_filename]] daily_recipes} saved] || $saved ne $next} {
			set ::crema_settings(daily_recipes) $old
			error [::crema::tr {Could not save. Try again.}]
		}
	}

	proc daily_choice {id payload} {
		set setup [replay_setup $payload]
		if {[::crema::history::bag_key [dict get $setup bean]] eq ""} {error [::crema::tr {Select a bag first.}]}
		set source [expr {[standalone] ? "local" : $::crema_settings(server_url)}]
		if {[dict exists $payload answers crema_local_id]} {set source local; set id [dict get $payload answers crema_local_id]}
		return [dict create id $id source $source setup $setup]
	}

	proc replay_shot {id rec {destination {}} {daily 0}} {
		if {[::de1::state::current_state] in {Espresso Steam HotWater HotWaterRinse}} { error [::crema::tr "Wait until the machine is idle."] }
		set rec [replay_setup $rec]
		set profile [dict get $rec brewed_profile]
		set title [dict get $profile profile_title]
		set type [dict get $profile settings_profile_type]
		set dose [dict get $rec dose_g]
		set grind [dict get $profile profile_grinder_setting]
		set filename [replay_profile_file $id $profile]
		set old_settings [array get ::settings]
		set old_prefs [array get ::crema_settings]
		try {
			if {$daily} {
				if {[::crema::lock_key [current_bag]] ne [::crema::lock_key [dict get $rec bean]]} {error [::crema::tr {Select the bag again.}]}
			} elseif {$destination eq ""} {
				select_replay_bean $rec $grind
			} elseif {$destination ne [::crema::pages::crema_beans::selected_bag_key]} {
				error [::crema::tr "Select the new bag again."]
			}
			array set ::settings $profile
			foreach k {profile original_profile_title profile_to_save} {set ::settings($k) $title}
			set ::settings(profile_filename) $filename
			set ::settings(advanced_shot_tcl) ""
			set ::current_step_number 0
			set ::settings(grinder_dose_weight) $dose
			set ::settings(grinder_setting) $grind
			set ::crema_settings(last_grind) $grind
			if {$daily} {persist_bean_dialin}
			if {$destination ne ""} {
				persist_bean_dialin
				set slot [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
				dict set slot start_choice $id
				dict set slot dialin_filename $filename
				dict set slot dose $dose
				lset ::crema_settings(beans) $::crema_settings(bean_sel) $slot
			}
			::profile::sync_from_legacy
			::crema::save_settings
			::save_settings
			set active [read_saved_dict [::settings_filename]]
			dict for {k v} $profile { check_saved_value $k $v [dict get $active $k] }
			foreach {k v} [list profile_filename $filename grinder_setting $grind grinder_dose_weight $dose] {
				check_saved_value $k $v [dict get $active $k]
			}
			set prefs [read_saved_dict [::crema::settings_filename]]
			check_saved_value last_grind $grind [dict get $prefs last_grind]
			if {$destination ne ""} {
				set slot [lindex [dict get $prefs beans] [dict get $prefs bean_sel]]
				lassign $destination mode name roaster date bag
				foreach {k v} [list name $name roaster $roaster roast $date start_choice $id] {
					check_saved_value $k $v [dict get $slot $k]
				}
				check_saved_value bag_id $bag [::crema::pages::crema_beans::ifdict $slot bag_id ""]
			}
			send_de1_settings_soon
		} on error {msg opts} {
			array set ::settings $old_settings
			array set ::crema_settings $old_prefs
			catch {::profile::sync_from_legacy}
			catch {::crema::save_settings}
			catch {::save_settings}
			return -options $opts $msg
		}
		catch {update_onscreen_variables}
		set summary_profile $profile
		if {$type ne "settings_2c"} {
			set convert [expr {$type eq "settings_2a" ? "pressure_to_advanced_list" : "flow_to_advanced_list"}]
			set summary_profile [::profile::$convert]
			dict set summary_profile settings_profile_type settings_2c
		}
		set yield_key [expr {$type eq "settings_2c" ? "final_desired_shot_weight_advanced" : "final_desired_shot_weight"}]
		set dial [grinder_instruction $grind]
		if {$grind ne "" && [dict exists $rec grinder model] && [dict get $rec grinder model] ni {"" null {unknown grinder}}} {
			append dial " · [dict get $rec grinder model]"
		}
		return [list $dial "[profile_summary $summary_profile]\n[::crema::tr Dose] $dose g  ·  [::crema::tr {Target yield}] [dict get $active $yield_key] g  ·  [dict get $active espresso_temperature] °C"]
	}

	# Both Apply buttons must save the profile and the bean with the same dial.
	proc apply_advice {} {
		variable advice
		::crema::pages::crema_beans::ensure_lib
		set locks [::crema::bag_locks [current_bag]]
		set gt [::crema::llm::ifdget $locks grind $advice(grind_target)]
		if {![dict exists $locks grind] && $gt ne "" && (![string is double -strict $gt] || !($gt > 0 && $gt <= 100))} {
			error "Invalid recommended grind '$gt'"
		}

		if {$advice(created_profile) ne ""} {
			apply_created_profile
		} elseif {$advice(profile_action) eq "create"} {
			error "The recommendation is missing its profile steps"
		} elseif {$advice(profile_action) eq "switch"} {
			apply_profile_switch
		}
		if {$gt ne ""} {
			set ::settings(grinder_setting) $gt
			set ::crema_settings(last_grind) $gt
		}
		apply_recipe
		if {[dict exists $locks dose_g]} {set ::settings(grinder_dose_weight) [dict get $locks dose_g]}
		set steps {}
		if {$::settings(settings_profile_type) in {settings_2c settings_2c2}} { set steps $::settings(advanced_shot) }
		set wanted_grind $::settings(grinder_setting)
		set title [ai_profile_title]
		set filename [save_bean_profile]
		persist_bean_dialin
		::crema::save_settings
		return [verify_saved_dialin $filename $title $wanted_grind $steps $locks]
	}

	# These files are Tcl dictionaries, not scripts. Reading them must never reload
	# or execute the profile, which would change the live recipe we are checking.
	proc read_saved_dict {path} {
		set f [open $path r]
		fconfigure $f -encoding utf-8
		set contents [read $f]
		close $f
		if {![dict size $contents]} { error "Empty settings file: [file tail $path]" }
		return $contents
	}

	proc profile_steps {profile} {
		if {[dict get $profile settings_profile_type] ni {settings_2c settings_2c2}} { return {} }
		return [dict get $profile advanced_shot]
	}

	proc step_ceiling {step} {
		if {[dict get $step pump] eq "flow" && [dict exists $step max_flow_or_pressure]} {
			set n [dict get $step max_flow_or_pressure]
			if {[string is double -strict $n] && $n > 0} { return $n }
		}
		return ""
	}

	proc ceiling_text {limit} {
		if {$limit eq ""} { return [::crema::tr "No pressure ceiling"] }
		return "$limit bar [::crema::tr max]"
	}

	proc profile_summary {profile} {
		set pours {}
		set other_limits {}
		foreach step [profile_steps $profile] {
			set name [dict get $step name]
			set limit [step_ceiling $step]
			if {[regexp -nocase {\mpour(ing)?\M} $name]} {
				lappend pours "$name · [ceiling_text $limit]"
			} elseif {$limit ne ""} {
				lappend other_limits "$name · [ceiling_text $limit]"
			}
		}
		if {![llength $pours]} { set pours [linsert $other_limits 0 [::crema::tr "No named Pour step"]] }
		return [join [list "[::crema::tr Profile] · [dict get $profile profile_title]" {*}$pours] "  ·  "]
	}

	proc grinder_instruction {grinder} {
		if {$grinder eq ""} {return [::crema::tr "Grinder setting not saved"]}
		return "[::crema::tr {Set grinder to}] $grinder"
	}

	proc applied_summary {profile grinder} {
		return "[profile_summary $profile]  ·  [grinder_instruction $grinder]"
	}

	proc check_saved_value {label expected actual} {
		if {$expected eq $actual} { return }
		error "$label · [::crema::tr Expected] $expected · [::crema::tr {Read back}] $actual"
	}

	proc verify_saved_dialin {filename title grind wanted_steps {locks {}}} {
		set active [read_saved_dict [::settings_filename]]
		check_saved_value [::crema::tr Profile] $filename [dict get $active profile_filename]
		set profile [read_saved_dict [file join [homedir] profiles "${filename}.tcl"]]
		set actual_grind [dict get $active grinder_setting]
		set summary [applied_summary $profile $actual_grind]
		if {[catch {
			foreach source [list $active $profile] {
				check_saved_value [::crema::tr Profile] $title [dict get $source profile_title]
				# Classic profiles store the curve as scalar settings, including when a
				# previous revision has the same bean-specific filename and title.
				foreach key {settings_profile_type espresso_temperature final_desired_shot_weight final_desired_shot_weight_advanced
					espresso_pressure espresso_hold_time espresso_decline_time pressure_end preinfusion_time
					flow_profile_preinfusion flow_profile_preinfusion_time flow_profile_hold flow_profile_hold_time
					flow_profile_decline flow_profile_decline_time maximum_pressure maximum_flow} {
					if {[info exists ::settings($key)]} {
						check_saved_value $key $::settings($key) [dict get $source $key]
					}
				}
				set saved_steps [profile_steps $source]
				if {$saved_steps ne $wanted_steps} {
					foreach expected $wanted_steps saved $saved_steps {
						if {$expected eq "" || $saved eq ""} { break }
						check_saved_value [dict get $expected name] [ceiling_text [step_ceiling $expected]] [ceiling_text [step_ceiling $saved]]
					}
					error [::crema::tr "Saved profile steps differ"]
				}
			}
			check_saved_value [::crema::tr "Grind setting"] $grind $actual_grind
			check_saved_value [::crema::tr "Grind setting"] $grind [dict get $profile profile_grinder_setting]
			if {[dict size $locks]} {append summary "  ·  [::crema::tr {Fixed for this bag}] · [::crema::fixed_settings $locks]"}
			if {[dict exists $locks dose_g]} {
				foreach {source key} [list $active grinder_dose_weight $profile profile_grinder_dose_weight] {
					check_saved_value [::crema::tr Dose] [dict get $locks dose_g] [dict get $source $key]
				}
			}
			set bean [current_bean]
			if {$bean ne ""} {
				set prefs [read_saved_dict [::crema::settings_filename]]
				set b [lindex [dict get $prefs beans] [dict get $prefs bean_sel]]
				check_saved_value [::crema::tr Bean] $bean [string trim [dict get $b name]]
				check_saved_value [::crema::tr Profile] $title [dict get $b dialin_profile]
				check_saved_value [::crema::tr "Grind setting"] $grind [dict get $b dialin_grind]
				if {[dict exists $locks dose_g]} {check_saved_value [::crema::tr Dose] [dict get $locks dose_g] [dict get $b dialin_dose]}
			}
		} reason]} { error "$reason. $summary" }
		return $summary
	}

	# After an app restart the advisor memory is empty but the last shot's
	# advice is still saved - reload it (marked seen: no chip). Standalone reads
	# the local store; server mode asks the Mac server.
	proc hydrate_from_server {} {
		if {[standalone]} { hydrate_local; return }
		if {[catch {
			::http::geturl "$::crema_settings(server_url)/shots?limit=1" 				-timeout 6000 -command ::crema::advisor::hydrate_done
		}]} {
			catch { dui item config crema_advice adv_wait 				-text "No advice yet - pull a shot and rate it." }
		}
	}

	# the bean the in-memory advice belongs to (so the home strip can tell whether
	# the loaded advice is for the currently-selected bean or a different one)
	variable advice_bean ""
	# whether the current bean has ANY stored shots (vs a brand-new, never-pulled
	# bean) - lets the empty advice state show the right message
	variable advice_has_shots 0

	proc current_bag {} {
		set bag [dict create name [current_bean] roaster [ifexists ::settings(bean_brand) ""] roast_date [ifexists ::settings(roast_date) ""]]
		if {[info exists ::crema_settings(beans)] && [info exists ::crema_settings(bean_sel)]} {
			set slot [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
			if {[dict exists $slot bag_id]} {dict set bag bag_id [dict get $slot bag_id]}
		}
		return $bag
	}

	proc current_bean {} { return [string trim [ifexists ::settings(bean_type) ""]] }

	# Standalone: pull the CURRENT BEAN's most recent stored shot and show its
	# advice. Bean-scoped so switching beans doesn't surface another bean's advice.
	proc hydrate_local {} {
		variable status
		variable advice_seen
		variable advice_bean
		# don't stomp an advice request that's still in flight (e.g. the user
		# switched beans while "Asking the AI..." was showing) - let its callback
		# resolve the status; we'd otherwise wipe the waiting/sending indicator
		if {$status in {sending waiting}} { return }
		variable advice_has_shots
		set bean [current_bean]
		set got 0
		set nshots 0
		catch {
			# scan the recent shots (not just the newest) for the latest one that
			# actually HAS advice - the newest shot may be a "Save only" / failed
			# one with no advice, but older shots for this bean still have it
			set recent [::crema::store::recent 8 $bean "" [current_bag] {} 1]
			set nshots [llength $recent]
			foreach rec $recent {
				set adv "null"
				catch { set adv [dict get $rec advice] }
				if {$adv ne "null" && [dict exists $adv screen_summary]} {
					ingest_advice $adv [::crema::llm::ifdget $rec grinder_setting ""]
					set advice_bean $bean
					set status "done"
					set advice_seen 1
					set got 1
					break
				}
			}
		}
		if {$got} { update_advice_page; return }
		# no ADVICE for THIS bean - clear any stale (other-bean) advice so the
		# home strip and advice page don't show a different bean's recommendation.
		# advice_has_shots distinguishes "bean has shots but none advised" (rate one
		# with Get advice) from "brand-new bean, zero shots" (get a starting point).
		array unset advice
		array set advice {}
		set advice_bean $bean
		set advice_has_shots [expr {$nshots > 0}]
		set status "empty"
		update_advice_page
	}

	# Snapshot the live dial-in (profile / grind / dose / yield) into the CURRENT
	# bean's library record. Called after applying AI advice so a bean with no
	# shots yet (a fresh starting point) restores correctly when re-selected -
	# otherwise the starter's profile vanished the moment another bean loaded.
	proc persist_bean_dialin {} {
		set bn [current_bean]
		if {$bn eq ""} { return }
		set idx $::crema_settings(bean_sel)
		set b [lindex $::crema_settings(beans) $idx]
		if {[string trim [dict get $b name]] ne $bn} { return }
		set pf [ifexists ::settings(profile_title) ""]
		if {[string match "AI *" $pf] && $pf ne [ai_profile_title]} { set pf "" }
		dict set b dialin_saved_at [clock seconds]
		dict set b dialin_profile $pf
		dict set b dialin_filename [ifexists ::settings(profile_filename) ""]
		dict set b grind $::settings(grinder_setting)
		dict set b dialin_grind $::settings(grinder_setting)
		dict set b dialin_dose [ifexists ::settings(grinder_dose_weight) ""]
		set yield_key [expr {$::settings(settings_profile_type) in {settings_2c settings_2c2} ? "final_desired_shot_weight_advanced" : "final_desired_shot_weight"}]
		dict set b dialin_yield [ifexists ::settings($yield_key) ""]
		lset ::crema_settings(beans) $idx $b
	}

	# Restore the selected bean's last applied recipe.
	proc restore_bean_snapshot {bean do_grind} {
		set b [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
		if {[string trim [dict get $b name]] ne $bean} { return 0 }
		set pt [::crema::pages::crema_beans::ifdict $b dialin_profile ""]
		if {$pt eq "" || $pt eq "Saved" || ([string match "AI *" $pt] && $pt ne [ai_profile_title])} {
			return 0
		}
		set fn [::crema::pages::crema_beans::ifdict $b dialin_filename ""]
		if {$pt ne [ifexists ::settings(profile_title) ""] || ($fn ne "" && $fn ne [ifexists ::settings(profile_filename) ""])} {
			if {$fn eq "" || ![file exists [file join [homedir] profiles "$fn.tcl"]]} { set fn [resolve_profile_file $pt] }
			if {$fn eq "" || [select_profile $fn] eq "-1"} { return 0 }
		}
		if {$do_grind} {
			catch { if {[dict exists $b dialin_grind]} { set g [dict get $b dialin_grind]
				if {[string is double -strict $g] && $g > 0} { set ::settings(grinder_setting) $g; set ::crema_settings(last_grind) $g } } }
		}
		catch { if {[dict exists $b dialin_yield]} { set y [dict get $b dialin_yield]
			if {[string is double -strict $y] && $y > 0} { set ::settings(final_desired_shot_weight) $y; set ::settings(final_desired_shot_weight_advanced) $y } } }
		catch { if {[dict exists $b dialin_dose]} { set d [dict get $b dialin_dose]
			if {[string is double -strict $d] && $d > 0} { set ::settings(grinder_dose_weight) $d } } }
		catch { ::save_settings }
		catch { send_de1_settings_soon }
		return 1
	}

	# Self-heal: if the current bean is wearing ANOTHER bean's "AI ." profile (a
	# fresh bean inherits the previous profile and only a bean SWITCH corrects it,
	# so on boot/direct-view it can stay wrong), re-run the bean's dial-in restore,
	# which loads its own profile (from a shot or snapshot) or a neutral default.
	proc ensure_bean_profile {} {
		set bn [current_bean]
		if {$bn eq ""} { return }
		set cur [ifexists ::settings(profile_title) ""]
		if {[string match "AI *" $cur] && $cur ne [ai_profile_title]} {
			restore_bean_dialin $bn
		}
	}

	# Auto-restore a bean's dial-in when it's selected: pull that bean's most
	# recent shot and put the machine back where it was for those beans (grind,
	# yield, dose, profile), then re-point the AI strip/history at this bean.
	# Safe settings apply directly; the profile goes through select_profile.
	proc restore_bean_dialin {bean {do_grind 1}} {
		set bean [string trim $bean]
		if {$bean eq ""} { hydrate_local; return }
		set recent {}
		catch { set recent [::crema::store::recent 1 $bean "" [current_bag] {} 1] }
		# A recipe applied after the most recent shot is the next shot's recipe.
		# Older library entries have no timestamp and still use shot history.
		set applied 0
		if {[llength $recent]} {
			catch {
				set b [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
				if {[dict exists $b dialin_saved_at] && [dict get $b dialin_saved_at] >= [dict get [lindex $recent 0] id]} {
					set applied [restore_bean_snapshot $bean $do_grind]
				}
			}
		}
		if {!$applied && [llength $recent]} {
			set rec [lindex $recent 0]
			# Load the profile FIRST - select_profile pulls in the profile's own
			# yield/temperature, so it must run BEFORE we restore this bean's
			# grind/yield/dose, otherwise it would clobber the values we just set.
			catch {
				set pt [dict get $rec profile_title]
				if {$pt ne "" && $pt ne "Saved" && $pt ne [ifexists ::settings(profile_title) ""]} {
					set fn [resolve_profile_file $pt]
					if {$fn ne ""} { select_profile $fn }
				}
			}
			if {$do_grind} {
			catch {
				set g [dict get $rec grinder_setting]
				if {[string is double -strict $g] && $g > 0} {
					set ::settings(grinder_setting) $g
					set ::crema_settings(last_grind) $g
				}
			}
			}
			catch {
				set y [dict get $rec target_yield_g]
				if {[string is double -strict $y] && $y > 0} {
					set ::settings(final_desired_shot_weight) $y
					set ::settings(final_desired_shot_weight_advanced) $y
				}
			}
			catch {
				set d [dict get $rec dose_g]
				if {[string is double -strict $d] && $d > 0} { set ::settings(grinder_dose_weight) $d }
			}
			catch { ::save_settings }
			catch { ::crema::save_settings }
			catch { send_de1_settings_soon }
		} elseif {!$applied} {
			# no shots - restore this bean's saved STARTER dial-in if it has one, so
			# a starting point survives bean switches. If it has no profile of its
			# own, reset to a neutral default so it never wears the PREVIOUS bean's.
			set had_profile 0
			catch { set had_profile [restore_bean_snapshot $bean $do_grind] }
			if {!$had_profile} {
				catch {
					if {[ifexists ::settings(profile_title) ""] ne "Best overall pressure profile"} {
						set fn [resolve_profile_file "Best overall pressure profile"]
						if {$fn ne ""} { select_profile $fn ; catch { ::save_settings } }
					}
				}
			}
		}
		# re-point the AI strip/advice page at this bean (shows its last advice,
		# or clears to "pull a shot" when the bean is new)
		hydrate_local
		catch { ::crema::pages::crema_home::refresh_ai_note }
	}

	proc hydrate_done {token} {
		variable status
		variable advice_seen
		set got 0
		if {![catch {
			set body [encoding convertfrom utf-8 [::http::data $token]]
			::http::cleanup $token
			set shots [dict get [::json::json2dict $body] shots]
			if {[llength $shots]} {
				set shot [lindex $shots 0]
				if {[::crema::store::skipped [dict get $shot payload]]} {hydrate_local; return}
				set rec [::crema::history::brew_record [dict get $shot payload]]
				if {![dict exists $rec bean] || [::crema::history::bag_key [dict get $rec bean]] ne [::crema::history::bag_key [current_bag]]} {
					hydrate_local
					return
				}
				set adv [dict get $shot advice]
				if {$adv ne "null" && [dict exists $adv screen_summary]} {
					ingest_advice $adv [::crema::llm::ifdget $rec grinder_setting ""]
					set status "done"
					set advice_seen 1
					set got 1
				}
			}
		} err]} {
			if {$got} {
				update_advice_page
				return
			}
		}
		if {$got} { update_advice_page; return }
		catch { dui item config crema_advice adv_wait 			-text "No advice yet - pull a shot and rate it." }
	}

	# Push current state into the crema_advice page widgets (safe anytime)
	proc update_advice_page {} {
		catch { ::crema::pages::advice_refresh }
	}

	# Advice arrived: fill the page if it happens to be showing; everywhere
	# else the home-screen chip announces it. Nothing navigates on its own.
	proc deliver_advice {} {
		set cur ""
		catch { set cur [dui page current] }
		if {$cur eq "crema_advice"} {
			update_advice_page
		}
		catch { ::crema::pages::crema_home::refresh_ai_note }
	}

	# ---- undo -------------------------------------------------------------
	# Apply is otherwise a one-way door: it can move the grind, the dose, the
	# yield, every step's temperature AND the selected profile in one press, and
	# putting that back by hand at 6am is miserable.
	#
	# The snapshot is taken verbatim rather than re-derived. Temperature in
	# particular is applied as a DELTA across every profile step, so recomputing
	# the inverse would drift; storing the whole advanced_shot list and the
	# temperature scalars restores exactly what was there.
	variable undo_snapshot ""

	# Settings restored as plain scalars. advanced_shot and the profile are
	# handled separately because they need ordering care.
	variable undo_keys {
		grinder_setting grinder_dose_weight
		final_desired_shot_weight final_desired_shot_weight_advanced
		espresso_temperature espresso_temperature_0 espresso_temperature_1
		espresso_temperature_2 espresso_temperature_3
	}

	proc snapshot_state {} {
		variable undo_keys
		set snap [dict create]
		dict set snap profile_title [ifexists ::settings(profile_title) ""]
		foreach k $undo_keys {
			if {[info exists ::settings($k)]} { dict set snap $k $::settings($k) }
		}
		catch { dict set snap advanced_shot $::settings(advanced_shot) }
		catch { dict set snap last_grind [ifexists ::crema_settings(last_grind) ""] }
		return $snap
	}

	proc restore_state {snap} {
		variable undo_keys
		if {![llength $snap]} { return 0 }

		# PROFILE FIRST, for the same reason apply_all applies it first:
		# select_profile loads that profile's own yield/temperature/dose and
		# would clobber the scalars restored below.
		set title ""
		catch { set title [dict get $snap profile_title] }
		if {$title ne "" && $title ne [ifexists ::settings(profile_title) ""]} {
			set fn [resolve_profile_file $title]
			if {$fn eq ""} {
				# Not fatal: the scalars and steps below still put the machine
				# back where it was, which is most of what undo means.
				msg -ERROR "crema: undo could not find profile '$title'; restoring settings only"
			} elseif {[catch { select_profile $fn } err]} {
				msg -ERROR "crema: undo failed to reselect '$title': $err"
			}
		}

		foreach k $undo_keys {
			if {[dict exists $snap $k]} { set ::settings($k) [dict get $snap $k] }
		}
		catch { if {[dict exists $snap advanced_shot]} { set ::settings(advanced_shot) [dict get $snap advanced_shot] } }
		catch { if {[dict exists $snap last_grind]} { set ::crema_settings(last_grind) [dict get $snap last_grind] } }

		catch { ::save_settings }
		catch { ::crema::save_settings }
		catch { send_de1_settings_soon }
		return 1
	}

	# Called immediately before Apply changes anything.
	proc capture_undo {} {
		variable undo_snapshot
		set undo_snapshot [snapshot_state]
		msg -INFO "crema: undo point captured"
	}

	proc can_undo {} {
		variable undo_snapshot
		return [expr {[llength $undo_snapshot] > 0}]
	}

	# One-shot: the snapshot is cleared so a second press cannot re-apply stale
	# state over something the user has since changed by hand.
	proc undo_last_apply {} {
		variable undo_snapshot
		if {![llength $undo_snapshot]} { return 0 }
		set snap $undo_snapshot
		set undo_snapshot ""
		set ok [restore_state $snap]
		persist_bean_dialin
		::crema::save_settings
		msg -INFO "crema: undo [expr {$ok ? {restored} : {found nothing to restore}}]"
		return $ok
	}

	proc apply_recipe {} {
		variable advice
		if {$advice(dose_g) ne ""} {
			set ::settings(grinder_dose_weight) $advice(dose_g)
		}
		if {$advice(yield_g) ne ""} {
			set ::settings(final_desired_shot_weight) $advice(yield_g)
			set ::settings(final_desired_shot_weight_advanced) $advice(yield_g)
		}
		if {$advice(temp_c) ne ""} {
			apply_temp_target $advice(temp_c)
		}
		msg -INFO "crema: recipe applied dose=$advice(dose_g) yield=$advice(yield_g) temp=$advice(temp_c)"
	}

	# Shift every temperature in the active profile so its main step hits
	# $target (advanced profiles carry per-step temps; classic ones one temp)
	proc apply_temp_target {target} {
		if {$::settings(settings_profile_type) in {settings_2c settings_2c2}} {
			# Anchor on the MAIN extraction temperature, not the first step - the
			# first step is often a cooler preinfusion, and shifting by its delta
			# would leave the main step off the number the AI actually asked for.
			# Use the profile's stated brew temp (espresso_temperature); fall back
			# to the hottest step (the main extraction step).
			set ref [ifexists ::settings(espresso_temperature) ""]
			if {![string is double -strict $ref]} {
				set ref ""
				foreach step $::settings(advanced_shot) {
					catch {
						set t [dict get $step temperature]
						if {[string is double -strict $t] && ($ref eq "" || $t > $ref)} { set ref $t }
					}
				}
			}
			if {$ref eq "" || ![string is double -strict $ref]} { set ref $target }
			set delta [expr {$target - $ref}]
			set new_steps {}
			foreach step $::settings(advanced_shot) {
				catch {
					dict set step temperature \
						[round_to_one_digits [expr {[dict get $step temperature] + $delta}]]
				}
				lappend new_steps $step
			}
			set ::settings(advanced_shot) $new_steps
			# shift the simple-editor MIRROR temps by the same delta (preserve the
			# profile's per-phase shape) rather than flattening them all to $target -
			# a later profile-type switch would otherwise surface wrong flat temps
			catch {
				foreach i {0 1 2 3} {
					set cur [ifexists ::settings(espresso_temperature_$i) ""]
					if {[string is double -strict $cur]} {
						set ::settings(espresso_temperature_$i) \
							[round_to_one_digits [expr {$cur + $delta}]]
					}
				}
			}
		} else {
			# classic single-temperature profile: one temp everywhere
			catch { foreach i {0 1 2 3} { set ::settings(espresso_temperature_$i) $target } }
		}
		set ::settings(espresso_temperature) $target
	}

	# One AI profile slot per bean: every AI-created profile for this bean
	# saves under the same title, overwriting the previous version. Keeps the
	# profile picker clean; old versions live on inside saved shots.
	proc ai_profile_title {} {
		set bean [string trim $::settings(bean_type)]
		if {$bean eq ""} { set bean [string trim $::settings(bean_brand)] }
		if {$bean eq ""} { set bean "house" }
		return "AI · [string range $bean 0 24]"
	}

	# Write the in-memory profile to the bean's OWN AI file and make it current.
	#
	# Core `save_profile` picks its target file from whatever profile is loaded:
	# if that profile is one of Decent's read-only presets it saves INTO that
	# preset's file (keeping the original only as `read_only_backup`), and if the
	# title matches `original_profile_title` it reuses `profile_filename`. Crema
	# saved with the previous profile still loaded, so an AI profile for one bean
	# overwrote "Blooming Espresso" and another overwrote "Adaptive v3". Pinning
	# the filename, clearing read-only and matching the original title makes the
	# target the AI file and nothing else.
	#
	# `save_profile 0` also skips core's delayed reselect (after 500 ms it would
	# reload the file from disk and undo any recipe applied in the meantime) and
	# its habit of renaming the title to the literal "Saved".
	proc save_ai_profile {title} {
		set fname [resolve_profile_file $title]
		if {$fname eq ""} { set fname [::profile::filename_from_title $title] }
		set ::settings(read_only) 0
		unset -nocomplain ::settings(read_only_backup)
		set ::settings(author) "Crema AI"
		set ::settings(profile_filename) $fname
		set ::settings(original_profile_title) $title
		set ::settings(profile_title) $title
		set ::settings(profile_to_save) $title
		set ::settings(profile) $title
		set ::settings(profile_grinder_setting) $::settings(grinder_setting)
		set ::settings(profile_grinder_dose_weight) $::settings(grinder_dose_weight)
		save_profile 0
		set ::settings(profile_title) $title
		catch { ::save_settings }
		catch { send_de1_settings_soon }
		return $fname
	}

	# Build and activate a AI-authored advanced (step-based) profile
	proc apply_created_profile {} {
		variable advice
		set cp $advice(created_profile)
		if {$cp eq ""} { return }
		set steps {}
		foreach s [dict get $cp steps] {
			set step [dict create \
				name [dict get $s name] \
				temperature [dict get $s temperature] \
				seconds [dict get $s seconds] \
				transition [expr {[dict exists $s transition] ? [dict get $s transition] : "fast"}] \
				sensor coffee \
				pressure 0 flow 0 volume 100 \
				exit_if 0 exit_flow_under 0 exit_flow_over 6 \
				exit_pressure_under 0 exit_pressure_over 11]
			if {[dict get $s pump] eq "flow"} {
				dict set step pump flow
				dict set step flow [dict get $s flow]
			} else {
				dict set step pump pressure
				dict set step pressure [dict get $s pressure]
			}
			# A flow step can carry a pressure ceiling in its DE1 extension frame.
			# The inactive pressure setpoint on older advice has no defined meaning.
			if {[dict exists $s pressure_limit_bar]} {
				set limit [dict get $s pressure_limit_bar]
				if {$limit ni {"" null}} {
					if {![string is double -strict $limit] || !($limit >= 0 && $limit <= 10)} {
						error "Invalid pressure limit for step '[dict get $s name]'"
					}
					if {$limit > 0} {
						if {[dict get $step pump] ne "flow"} {
							error "Pressure limit requires a flow step: '[dict get $s name]'"
						}
						dict set step max_flow_or_pressure $limit
						dict set step max_flow_or_pressure_range [ifexists ::settings(maximum_pressure_range_advanced) 0.6]
					}
				}
			}
			# Providers can supply zeroes for unused thresholds on timed steps.
			set type ""
			if {[dict exists $s exit_type]} {
				set type [string tolower [string trim [dict get $s exit_type]]]
			}
			if {$type ni {"" null none}} {
				if {$type ni {pressure_over pressure_under flow_over flow_under}
					|| ![dict exists $s exit_$type] || ![string is double -strict [dict get $s exit_$type]]} {
					error "Invalid exit condition for step '[dict get $s name]'"
				}
				dict set step exit_type $type
				dict set step exit_$type [dict get $s exit_$type]
				dict set step exit_if 1
			}
			lappend steps $step
		}
		if {![llength $steps]} { error "no steps" }

		set title [ai_profile_title]
		set claude_title ""
		catch { set claude_title [dict get $cp title] }
		set ::settings(advanced_shot) $steps
		set ::settings(settings_profile_type) settings_2c
		set ::settings(profile_title) $title
		set ::settings(profile_to_save) $title
		set ::settings(profile) $title
		catch {
			set notes [dict get $cp notes]
			if {$claude_title ne ""} { set notes "$claude_title — $notes" }
			set ::settings(profile_notes) $notes
		}
		catch {
			set tw [dict get $cp target_weight_g]
			if {[string is double -strict $tw]} {
				set ::settings(final_desired_shot_weight) $tw
				set ::settings(final_desired_shot_weight_advanced) $tw
			}
		}
		catch { set ::settings(espresso_temperature) [dict get [lindex $steps 0] temperature] }
	}

	proc apply_profile_switch {} {
		variable advice
		set title [string trim $advice(profile_switch_to)]
		if {$title in {"" null}} { error "The recommendation is missing a profile name" }
		set fn [resolve_profile_file $title]
		if {$fn eq "" || [select_profile $fn] eq "-1"} {
			error "Profile '$title' could not be loaded"
		}
		msg -INFO "crema: switched profile to '$title' (file '$fn')"
	}

	# Snapshot the currently-loaded profile (its curve + the recipe just applied)
	# under a bean-specific AI name and activate it, so applying advice ALWAYS
	# leaves this bean with its own profile in the list (e.g. "AI · abel salinas")
	# instead of borrowing a shared one.
	# Called after apply_recipe so the AI's yield/temp are baked into the saved file.
	proc save_bean_profile {} {
		set ai_title [ai_profile_title]
		set src [string trim [ifexists ::settings(profile_title) ""]]
		if {$src ne "" && $src ne $ai_title && ![string match "AI *" $src]} {
			set ::settings(profile_notes) "Based on $src"
		}
		set filename [save_ai_profile $ai_title]
		msg -INFO "crema: saved bean profile '$ai_title' (from '$src')"
		return $filename
	}

	# Resolve an AI-supplied profile TITLE to an actual profile file basename
	# (what select_profile wants), tolerating case + space/underscore differences -
	# the model may say "Blooming espresso" when the file is "Blooming Espresso".
	# Returns "" if nothing matches, so a bad name is skipped rather than crashing.
	proc resolve_profile_file {title} {
		set files {}
		catch { set files [glob -nocomplain "[homedir]/profiles/*.tcl"] }
		if {![llength $files]} { return "" }
		set norm [string map {" " "" "_" "" "-" ""} [string tolower [string trim $title]]]
		# 1) exact basename (case-insensitive)
		foreach f $files {
			set base [file rootname [file tail $f]]
			if {[string tolower $base] eq [string tolower $title]} { return $base }
		}
		# 2) space/underscore/dash-insensitive, case-insensitive
		foreach f $files {
			set base [file rootname [file tail $f]]
			if {[string map {" " "" "_" "" "-" ""} [string tolower $base]] eq $norm} { return $base }
		}
		# 3) the mangled form filename_from_title would produce (legacy saves)
		set try ""
		catch { set try [::profile::filename_from_title $title] }
		if {$try ne "" && [file exists "[homedir]/profiles/$try.tcl"]} { return $try }
		return ""
	}
}

# Load the questionnaire only if the user is still on a home/brew page. If they
# navigated into Settings/Beans/Profiles in the ~800ms after the shot ended,
# don't yank them off it - just surface the "Rate your shot" chip on home.
proc ::crema::advisor::offer_questionnaire {} {
	if {![has_pending]} return
	set cur ""
	catch { set cur [dui page current] }
	if {[regexp {^(settings_|iconik_settings|crema_beans|crema_dashboard|crema_reconsider|crema_setup|crema_advice|crema_qa)} $cur]} {
		catch { ::crema::pages::crema_home::refresh_pending }
		return
	}
	catch { dui page load crema_qa }
}

# ---- post-shot hook -------------------------------------------------------
# Triggered on the Espresso->Idle state change (instant), NOT on
# after_flow_complete, which lags by after_flow_complete_delay (~5s).
# The shot payload is built at questionnaire SUBMIT time, by which point the
# drip-settle window has long passed.

proc ::crema::after_shot_hook {event_dict} {
	variable brewing_setup
	if {[dict get $event_dict this_state] eq "Espresso"} {
		set brewing_setup [::crema::store::capture_setup]
		return
	}
	if {[dict get $event_dict previous_state] ne "Espresso"} { return }
	if {[dict get $event_dict this_state] ne "Idle"} { return }
	# the core's legacy shot writer does `range 0 end` on every espresso_*
	# vector; some (e.g. flow_delta_negative) are only appended under
	# non-default settings and stay empty -> "index 0 out of range" dialog.
	# Seed empties before the delayed history save runs.
	catch {
		foreach v [blt::vector names ::espresso_*] {
			catch { if {[$v length] == 0} { $v append 0 } }
		}
	}
	set seconds 0
	catch { set seconds [expr {[lindex [espresso_elapsed range end end] 0]}] }
	if {$seconds ne "" && $seconds < $::crema_settings(min_shot_seconds)} {
		msg -INFO "crema: shot too short (${seconds}s), skipping questionnaire"
		return
	}
	# Freeze the shot NOW so later steam/water can't change its curves, then
	# offer the questionnaire. If auto_qa is off, or the user steams instead,
	# the snapshot waits and home shows a "Rate your shot" prompt (bug #4).
	::crema::advisor::capture_shot [ifexists brewing_setup {}]
	unset -nocomplain brewing_setup
	set rec $::crema::advisor::pending_record
	if {[dict exists $rec bean] && [::crema::advisor::daily_recipe [dict get $rec bean]] ne ""} {
		if {![catch {::crema::advisor::log_daily [list grinder_setting_now [dict get $rec grinder setting]]} err]} {
			::crema::advisor::clear_pending
			catch {::crema::pages::crema_home::refresh_pending}
			return
		}
		msg -ERROR "crema: daily shot could not be archived: $err"
	}
	if {$::crema_settings(auto_qa)} {
		after 800 { catch { ::crema::advisor::offer_questionnaire } }
	} else {
		after 800 { catch { ::crema::pages::crema_home::refresh_pending } }
	}
}

::de1::event::listener::on_major_state_change_add ::crema::after_shot_hook

# de1app's settings Ok button restarts the whole app when any of ~30
# "restart-required" settings changed while you were in there, when the scale
# address changed (common right after boot, while the scale is still
# reconnecting), or when an overnight update has landed. It only ever says
# "Please quit and restart", which reads as a crash. Name the cause in the log,
# on the way out, so a restart can be told apart from a real failure.
proc ::crema::log_restart_reason {args} {
	catch {
		if {![array exists ::settings_backup]} { return }
		foreach k {bluetooth_address usb_address enable_fahrenheit orientation screen_size_width
				saver_brightness use_finger_down_for_tap log_enabled hot_water_idle_temp
				espresso_warmup_timeout language skin waterlevel_indicator_on
				default_font_calibration waterlevel_indicator_blink display_rate_espresso
				display_espresso_water_delta_number display_group_head_delta_number
				display_pressure_delta_line display_flow_delta_line display_weight_delta_line
				allow_unheated_water display_time_in_screen_saver enabled_plugins
				app_auto_update plugin_tabs scale_bluetooth_address usb_scale_address} {
			set was [ifexists ::settings_backup($k)]
			set now [ifexists ::settings($k)]
			if {$was ne $now} { msg -NOTICE "crema: restart-required setting changed: $k '$was' -> '$now'" }
		}
		if {[ifexists ::app_has_updated] == 1} { msg -NOTICE "crema: restarting because an app update was installed" }
	}
}
catch { trace add execution app_exit enter ::crema::log_restart_reason }

# Self-heal corrupt profiles at startup. A profile file that got truncated to a
# near-empty size (seen: a 1-byte "Best overall pressure profile.tcl") makes
# de1app flag it "corrupt" and the app chokes/reloads when it's selected. Rather
# than let that crash the user mid-use, quarantine any implausibly-small profile
# (rename to .corrupt.bak) so it drops out of the picker instead of biting.
proc ::crema::quarantine_corrupt_profiles {} {
	set n 0
	catch {
		foreach f [glob -nocomplain "[homedir]/profiles/*.tcl"] {
			if {[catch { set sz [file size $f] }] || $sz >= 50} { continue }
			if {![catch { file rename -force $f "${f}.corrupt.bak" }]} {
				incr n
				msg -INFO "crema: quarantined corrupt profile [file tail $f] (${sz}b)"
			}
		}
	}
	if {$n} { msg -INFO "crema: quarantined $n corrupt profile(s)" }
}
catch { ::crema::quarantine_corrupt_profiles }

# Forensic breadcrumb: log every page change so spontaneous navigation is
# diagnosable from log.txt (cheap, one line per page transition)
catch {
	trace add execution page_display_change enter ::crema::nav_trace
}
# log raw pointer events to tell real taps from phantom ones
catch {
	bind .can <ButtonPress> {+ catch { msg -INFO "crema-touch: down %x %y" } }
}
catch {
	trace add execution ::dui::page::load enter ::crema::nav_trace
}
proc ::crema::nav_trace {cmd op} {
	set who ""
	foreach d {-2 -3 -4} {
		if {![catch { set fr [info frame $d] }]} {
			catch { append who " << [string range [dict get $fr cmd] 0 90]" }
		}
	}
	catch { msg -INFO "crema-nav: [lrange $cmd 0 2] $who" }
}
