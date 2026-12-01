# Crema AI pages: post-shot questionnaire, advice card, bean & grind card.
# All DUI pages on the 2560x1600 reference canvas, styled by the skin theme.

namespace eval ::crema::pages {}

# de1app force-loads the advanced editor's selection even on the Profiles
# tab. After switching to a shorter or classic profile the widget can still
# select an old row. Core already handles an empty selection.
proc ::crema::pages::check_step_selection {cmd op} {
	if {![info exists ::advanced_shot_steps_widget] || ![winfo exists $::advanced_shot_steps_widget]} { return }
	set widget $::advanced_shot_steps_widget
	set row [$widget curselection]
	if {$row ne "" && ![dict exists [lindex $::settings(advanced_shot) $row] name]} {
		$widget selection clear 0 end
		set ::current_step_number 0
	}
}
if {[llength [info commands ::load_advanced_profile_step]]} {
	trace add execution ::load_advanced_profile_step enter ::crema::pages::check_step_selection
}

# Shared bottom tab bar (design: persistent nav on every screen).
# active: which tab gets the accent + underline. prenav: script run before
# navigating away (e.g. beans saves its fields).
proc ::crema::pages::add_nav {page active {prenav {}}} {
	# Profiles opens de1app's own settings pages, so it must enter them the way
	# de1app does: through show_settings, which snapshots ::settings first. Ok
	# compares against that snapshot to decide whether the app must restart, and
	# Cancel restores from it. Loading the page directly skipped the snapshot, so
	# the first Ok after every boot saw every restart-key as "changed" and quit
	# the app, and Cancel had nothing to go back to.
	set tabs {
		brew     "Brew"          120  90  { ::crema::go_home }
		shots    "Shots"         320  95  { dui page load crema_dashboard }
		beans    "Beans & grind" 600  225 { dui page load crema_beans }
		profiles "Profiles"      1040 135 { ::show_settings settings_1 ; after 250 { catch { fill_profiles_listbox ; set_profiles_scrollbar_dimensions } } }
		settings "Settings"      1340 140 { ::page_to_show_when_off "iconik_settings" }
	}
	foreach {key label nx w cmd} $tabs {
		if {$key eq $active} {
			dui add dtext $page $nx 1530 -text [::crema::tr $label] -font_family "Mazzard SemiBold" \
				-font_size 19 -fill [::theme accent] -anchor w
			dui add shape round $page $nx 1562 -bwidth $w -bheight 6 -radius 3 \
				-fill [::theme accent]
		} else {
			set full $cmd
			if {$prenav ne ""} { set full "catch { $prenav }\n$cmd" }
			dui add dbutton $page $nx 1490 [expr {$nx + $w + 110}] 1585 \
				-tags nav_${key} -fill {} -label [::crema::tr $label] -label_pos {0 0.5} \
				-label_anchor w -label_font_size 19 -label_fill [::theme muted] \
				-command $full
		}
	}
}

# ---------------------------------------------------------------------------
# crema_qa — "How was that shot?" (4 quick rows, <10s to answer)
# ---------------------------------------------------------------------------
namespace eval ::crema::pages::crema_qa {
	variable widgets;  array set widgets {}
	variable data
	array set data {taste "" body "" flow "" aftertaste "" enjoyment ""}

	variable groups
	set groups {
		taste     {sour "Sour" salty "Salty" balanced "Balanced" bitter "Bitter" harsh "Harsh"}
		body      {thin "Thin" good "Good" heavy "Heavy"}
		flow      {even "Even" spritzy "Spritzy" gushed "Gushed" choked "Choked"}
		aftertaste {clean "Clean" short "Short" lingering "Lingering" astringent "Dry/astringent"}
		enjoyment {1 "1" 2 "2" 3 "3" 4 "4" 5 "5"}
	}

	variable prev {}
	variable changes {}
	variable outcome ""
	variable showing_id ""
	variable offer_goal 0
	variable taste_goal ""

	proc refresh_goal {} {
		variable offer_goal; variable taste_goal
		set state [expr {$offer_goal ? "normal" : "hidden"}]
		foreach tag {goal_title goal_hint} { dui item config crema_qa $tag -state $state }
		foreach {key label} $::crema::store::taste_goals {
			dui item config crema_qa goal_${key}* -state $state
			set on [expr {$taste_goal eq $key}]
			dui item config crema_qa goal_${key}-btn -fill [expr {$on ? [::theme accent] : [::theme button]}]
			dui item config crema_qa goal_${key}-lbl -fill [expr {$on ? [::theme accent_text] : [::theme button_text_dark]}]
		}
	}

	proc choose_goal {key} {
		variable offer_goal; variable taste_goal
		if {!$offer_goal || ![dict exists $::crema::store::taste_goals $key]} { return }
		set taste_goal [expr {$taste_goal eq $key ? "" : $key}]
		refresh_goal
	}

	proc goal_answers {} {
		variable taste_goal
		if {$taste_goal eq ""} { return {} }
		return [list taste_goal $taste_goal]
	}
	variable settled 0
	variable revisiting 0
	variable choices {better Better same {About the same} worse Worse skip Skip}

	proc comparison_copy {} {
		variable taste_goal; variable choices
		set title "Did that change help?"
		set labels $choices
		if {[dict exists $::crema::store::goal_questions $taste_goal]} {
			lassign [dict get $::crema::store::goal_questions $taste_goal] title better worse
			dict set labels same {Just right}
			dict set labels better $better
			dict set labels worse $worse
		}
		return [list $title $labels]
	}

	proc refresh_comparison {} {
		variable prev; variable changes; variable outcome
		lassign [comparison_copy] title labels
		set rec $::crema::advisor::pending_record
		set next {}
		if {$prev ne "" && $rec ne ""} { set next [::crema::store::shot_changes $prev $rec 1] }
		if {$next ne $changes} { set outcome ""; set changes $next }
		set page crema_qa
		variable settled; variable revisiting
		set collapsed [expr {$settled && !$revisiting}]
		set available [expr {[llength $changes] || $settled}]
		set state [expr {$available ? "normal" : "hidden"}]
		dui item config $page compare_revisit* -state [expr {$collapsed ? "normal" : "hidden"}]
		foreach tag {compare_title compare_changes compare_details} {
			dui item config $page $tag -state $state
		}
		if {$available} {
			if {$collapsed} { set title "Taste goal reached" }
			dui item config $page compare_title -text [::crema::tr $title]
			set text "[::crema::tr {Changed since the last shot with this bag}]  ·  [join $changes {  ·  }]"
			if {![llength $changes]} { set text [::crema::tr {No recorded changes since the last shot with this bag}] }
			if {[string length $text] > 128} { set text "[string range $text 0 121]…  ›" }
			dui item config $page compare_changes -text $text
		}
		foreach {key label} $labels {
			dui item config $page compare_${key}* -state [expr {$collapsed ? "hidden" : $state}]
			set on [expr {$outcome eq $key}]
			dui item config $page compare_${key}-btn -fill [expr {$on ? [::theme accent] : [::theme button]}]
			dui item config $page compare_${key}-lbl -text [::crema::tr $label] -fill [expr {$on ? [::theme accent_text] : [::theme button_text_dark]}]
		}
	}

	proc revisit {} {
		variable revisiting
		set revisiting 1
		refresh_comparison
	}

	proc choose_outcome {value} {
		variable outcome
		set outcome $value
		refresh_comparison
	}

	proc comparison_answers {} {
		variable prev; variable changes; variable outcome
		variable settled
		if {$outcome in {"" skip} || (![llength $changes] && !$settled)} { return {} }
		set result [list comparison_previous_id [dict get $prev id] comparison_changes [join $changes " · "]]
		variable taste_goal
		if {[dict exists $::crema::store::taste_goals $taste_goal]} {
			lassign [comparison_copy] title labels
			dict set result comparison_goal [dict get $::crema::store::taste_goals $taste_goal]
			dict set result comparison_observation [dict get $labels $outcome]
			dict set result comparison_fit [dict get {better low same right worse high} $outcome]
			if {![llength $changes]} { dict set result comparison_changes {No recorded changes since the last shot with this bag} }
		} else {
			dict set result comparison_outcome $outcome
		}
		return $result
	}

	proc edit_actual_grind {} {
		variable edit_grind [current_grind]
		dui page open_dialog dui_number_editor [namespace current]::edit_grind -n_decimals 4 -min 0.0001 -max 100 \
			-smallincrement 0.01 -bigincrement 0.1 -page_title [::crema::tr "Grind used"] -return_callback [namespace current]::set_grind
	}

	proc pick {group value} {
		variable data
		set data($group) $value
		refresh_marks
	}

	# Correct the grind you ACTUALLY used before submitting - the app's tracked
	# number can drift from your grinder, and the advisor reasons from this value.
	proc bump_grind {delta} {
		set cur [current_grind]
		if {![string is double -strict $cur]} { set cur 0 }
		set_grind [::crema::dial_number [expr {$cur + $delta * [::crema::dial_step]}]]
	}

	# Use the setting captured for this cup until the barista corrects it.
	proc current_grind {} {
		if {[dict exists $::crema::advisor::pending_record grinder_setting]} {
			return [dict get $::crema::advisor::pending_record grinder_setting]
		}
		set lg [ifexists ::crema_settings(last_grind) ""]
		if {[string is double -strict $lg] && $lg > 0} { return $lg }
		return $::settings(grinder_setting)
	}

	# Set the grind everywhere at once: the live de1app setting, Crema's durable
	# memory, and the frozen shot record the AI reasons from - then repaint.
	proc set_grind {val} {
		if {![string is double -strict $val] || !($val > 0 && $val <= 100)} { return }
		set ::settings(grinder_setting) $val
		set ::crema_settings(last_grind) $val
		catch { ::save_settings }
		catch { ::crema::save_settings }
		catch {
			if {$::crema::advisor::pending_record ne ""} {
				dict set ::crema::advisor::pending_record grinder_setting $val
				dict set ::crema::advisor::pending_record grinder setting $val
			}
		}
		refresh_grind
		refresh_comparison
	}

	proc refresh_grind {} {
		set page [namespace tail [namespace current]]
		catch { dui item config $page qa_grind -text [current_grind] }
		dui item config $page qa_gminus-lbl -text "−[::crema::dial_step]"
		dui item config $page qa_gplus-lbl -text "+[::crema::dial_step]"
	}

	proc refresh_marks {} {
		variable data
		variable groups
		set page [namespace tail [namespace current]]
		foreach {group options} $groups {
			foreach {value label} $options {
				set tag opt_${group}_${value}
				if {$data($group) eq $value} {
					catch { dui item config $page ${tag}-btn -fill [::theme accent] }
					catch { dui item config $page ${tag}-lbl -fill [::theme accent_text] }
				} else {
					catch { dui item config $page ${tag}-btn -fill [::theme button] }
					catch { dui item config $page ${tag}-lbl -fill [::theme button_text_dark] }
				}
			}
		}
	}

	proc submit {} {
		variable archiving
		if {$archiving ne ""} return
		variable data
		variable offer_goal; variable taste_goal
		# an all-blank rating gives the AI nothing to reason from - nudge instead
		if {$data(taste) eq "" && $data(body) eq "" && $data(flow) eq "" \
				&& $data(aftertaste) eq "" && $data(enjoyment) eq "" && ![llength [comparison_answers]] && !($offer_goal && $taste_goal ne "")} {
			set page [namespace tail [namespace current]]
			catch { dui item config $page qa_saved_msg \
				-text "Tell the AI how it tasted first — pick at least a score." -fill [::theme accent] }
			return
		}
		set answers [list \
			taste_balance $data(taste) \
			body $data(body) \
			flow_look $data(flow) \
			aftertaste $data(aftertaste) \
			enjoyment $data(enjoyment) \
			grinder_setting_now [current_grind] {*}[comparison_answers] {*}[goal_answers]]
		# Land on the ADVICE page in its "AI is working..." state, then fire the
		# request on a short delay (the network call blocks the event loop, so an
		# inline send would freeze with no feedback). The advice page auto-updates
		# to the verdict when it lands (advisor::update_advice_page -> refresh); the
		# barista can also head home, where the chip turns tan when it's ready.
		set ::crema::advisor::status "waiting"
		set ::crema::advisor::advice_seen 0
		catch { dui page load crema_advice }
		catch { ::crema::pages::crema_home::refresh_pending }
		catch { update }
		after 250 [list ::crema::pages::crema_qa::send_now $answers]
	}

	proc send_now {answers} {
		::crema::advisor::send_shot $answers
		::crema::advisor::clear_pending
		catch { ::crema::pages::crema_home::refresh_pending }
	}

	# save the rating to history but do NOT call the AI - just log the shot
	proc rating_answers {} {
		variable data
		return [list \
			taste_balance $data(taste) \
			body $data(body) \
			flow_look $data(flow) \
			aftertaste $data(aftertaste) \
			enjoyment $data(enjoyment) \
			grinder_setting_now [current_grind] {*}[comparison_answers] {*}[goal_answers]]
	}

	proc choose_daily {} {
		variable archiving
		if {$archiving ne "" || ![::crema::advisor::has_pending]} return
		set rec $::crema::advisor::pending_record
		if {[catch {
			dict set rec answers crema_local_id [dict get $rec id]
			set choice [::crema::advisor::daily_choice [dict get $rec id] $rec]
			::crema::advisor::log_daily [rating_answers]
			::crema::advisor::save_daily [dict get $rec bean] $choice
		} err]} {dui item config crema_qa qa_saved_msg -text $err; return}
		::crema::advisor::clear_pending
		if {[::crema::lock_key [dict get $rec bean]] eq [::crema::lock_key [::crema::advisor::current_bag]]} {
			dui page load crema_daily
		} else {::crema::go_home}
	}

	proc save_only {{skipped 0}} {
		variable archiving
		if {$archiving ne "" || ![::crema::advisor::has_pending]} return
		set answers [rating_answers]
		if {$skipped} {
			if {![dict exists $::crema::advisor::pending_record id]} return
			dict set answers skip_dial_in 1
			if {![::crema::advisor::standalone]} {
				archive_on_server $answers
				return
			}
		}
		if {![::crema::advisor::save_rating_only $answers]} {
			dui item config crema_qa qa_saved_msg -text [::crema::tr "Could not save this rating. Try again."]
			return
		}
		catch { ::crema::pages::crema_home::refresh_pending }
		# acknowledge the save on-screen, then drop home after a beat
		set page [namespace tail [namespace current]]
		catch { dui item config $page qa_saved_msg -text [::crema::tr "✓ Shot saved to history"] -fill [::theme success] }
		after 900 { catch { ::crema::pages::crema_qa::_finish_save } }
	}
	# The Mac is the history source in server mode. Archive via a save-only
	# endpoint and keep the pending cup on the tablet if the request fails.
	variable archiving ""
	proc archive_on_server {answers} {
		variable archiving
		if {$archiving ne ""} return
		set rec $::crema::advisor::pending_record
		set id [dict get $rec id]
		set archiving $id
		if {![dict exists $rec archive_key]} {
			dict set ::crema::advisor::pending_record archive_key "$id-[clock microseconds]-[expr {int(rand()*1000000)}]"
		}
		dict set answers crema_archive_key [dict get $::crema::advisor::pending_record archive_key]
		dict set rec answers $answers
		dict set rec advice null
		if {[catch {
			set payload [::crema::advisor::build_payload $answers]
			::http::geturl "$::crema_settings(server_url)/shot/history" -timeout 8000 -type application/json \
				-query [encoding convertto utf-8 $payload] -command [list [namespace current]::archive_done $rec]
		}]} {set archiving ""; dui item config crema_qa qa_saved_msg -text [::crema::tr {Could not save. Try again.}]}
	}

	proc archive_done {rec tok} {
		variable archiving ""
		set ok 0
		catch {set ok [expr {[::http::ncode $tok] == 200 && [dict exists [::json::json2dict [::http::data $tok]] shot_id]}]}
		catch {::http::cleanup $tok}
		if {!$ok || ![::crema::store::save $rec]} {
			dui item config crema_qa qa_saved_msg -text [::crema::tr {Could not save. Try again.}]
			return
		}
		if {[dict exists $::crema::advisor::pending_record id] && [dict get $rec id] eq [dict get $::crema::advisor::pending_record id]} {
			::crema::advisor::clear_pending
			if {[dui page current] eq "crema_qa"} {::crema::go_home}
		}
	}

	proc _finish_save {} {
		set page [namespace tail [namespace current]]
		catch { dui item config $page qa_saved_msg -text "" }
		::crema::go_home
	}

	# keep the frozen shot; home shows a "Rate your shot" prompt to finish later
	proc later {} {
		catch { ::crema::pages::crema_home::refresh_pending }
		::crema::go_home
	}

	# discard this shot's rating entirely
	proc skip {} {
		::crema::advisor::clear_pending
		catch { ::crema::pages::crema_home::refresh_pending }
		::crema::go_home
	}

	proc row {page y title group options} {
		dui add dtext $page 120 [expr {$y + 42}] -text [string toupper [::crema::tr $title]] \
			-font_family "Mazzard Medium" -font_size 15 -fill [::theme muted] \
			-anchor w -tags lbl_$group
		set n [llength $options]
		set x 640
		foreach {value label} $options {
			set w [expr {$n >= 5 ? 336 : ($n == 4 ? 427 : 580)}]
			dui add dbutton $page $x $y [expr {$x + $w}] [expr {$y + 108}] \
				-tags opt_${group}_${value} -shape round -radius 50 \
				-fill [::theme button] -label [::crema::tr $label] -label_pos {0.5 0.5} \
				-label_font_size 20 -label_fill [::theme button_text_dark] \
				-command [list ::crema::pages::crema_qa::pick $group $value]
			incr x [expr {$w + 30}]
		}
	}

	proc setup {} {
		variable groups
		set page [namespace tail [namespace current]]

		dui add dtext $page 120 90 -text [::crema::tr "How was that shot?"] \
			-font_family "Mazzard SemiBold" -font_size 38 \
			-fill [::theme background_text] -anchor w -tags qa_title
		dui add dtext $page 120 165 -text "" -tags qa_summary \
			-font_size 19 -fill [::theme muted] -anchor w

		# confirm the grind you actually used (the AI reasons from this)
		dui add dbutton $page 955 58 1540 154 -tags qa_daily -shape round -radius 20 -fill [::theme button] \
			-label [::crema::tr {This bag is dialed in}] -label_pos {0.5 0.5} -label_font_size 17 -label_fill [::theme accent] \
			-command [namespace current]::choose_daily
		dui add dtext $page 1620 108 -text [::crema::tr "GRIND USED"] -font_family "Mazzard Medium" \
			-font_size 15 -fill [::theme muted] -anchor w
		dui add dtext $page 1930 100 -text "" -tags qa_grind \
			-font_family "Mazzard SemiBold" -font_size 32 -fill [::theme accent] -anchor w
		dui add dbutton $page 2130 68 2270 158 -tags qa_gminus -shape round -radius 20 \
			-fill [::theme button] -label "-0.05" -label_pos {0.5 0.5} -label_font_size 18 \
			-label_fill [::theme background_text] \
			-command [list ::crema::pages::crema_qa::bump_grind -1]
		dui add dbutton $page 2290 68 2430 158 -tags qa_gplus -shape round -radius 20 \
			-fill [::theme button] -label "+0.05" -label_pos {0.5 0.5} -label_font_size 18 \
			-label_fill [::theme background_text] \
			-command [list ::crema::pages::crema_qa::bump_grind 1]

		dui add dbutton $page 1900 60 2100 150 -tags edit_actual_grind -fill {} -command [namespace current]::edit_actual_grind
		set y 240
		foreach {group options} $groups {
			set title [string totitle $group]
			if {$group eq "flow"} { set title "Flow looked" }
			if {$group eq "aftertaste"} { set title "Finish" }
			if {$group eq "enjoyment"} { set title "Enjoyment" }
			row $page $y $title $group $options
			incr y 150
		}

		dui add dtext $page 120 1015 -tags compare_title -text [::crema::tr "Did that change help?"] \
			-font_family "Mazzard SemiBold" -font_size 24 -fill [::theme background_text] -anchor w -initial_state hidden
		dui add dtext $page 120 1078 -tags compare_changes -text "" \
			-font_size 17 -fill [::theme muted] -anchor nw -width 2250 -initial_state hidden
		dui add dbutton $page 100 1045 2440 1158 -tags compare_details -fill {} -initial_state hidden \
			-command { tk_messageBox -title [::crema::tr "Since your last shot"] -message [expr {[llength $::crema::pages::crema_qa::changes] ? [join $::crema::pages::crema_qa::changes "\n"] : [::crema::tr {No recorded changes since the last shot with this bag}]}] }
		dui add dbutton $page 120 1160 780 1255 -tags compare_revisit -shape round -radius 36 \
			-fill [::theme button] -label [::crema::tr "Update taste feedback"] -label_pos {0.5 0.5} -label_font_size 18 -initial_state hidden \
			-command [namespace current]::revisit
		variable choices
		set x 120
		foreach {key label} $choices {
			dui add dbutton $page $x 1160 [expr {$x+510}] 1255 -tags compare_$key -shape round -radius 36 \
				-fill [::theme button] -label [::crema::tr $label] -label_pos {0.5 0.5} -label_font_size 18 -initial_state hidden \
				-command [list [namespace current]::choose_outcome $key]
			incr x 550
		}

		dui add dtext $page 120 1015 -tags goal_title -text [::crema::tr "What would you like from this bag?"] \
			-font_family "Mazzard SemiBold" -font_size 24 -fill [::theme background_text] -anchor w -initial_state hidden
		dui add dtext $page 120 1078 -tags goal_hint -text [::crema::tr "Choose one taste goal for AI advice, or leave it open."] \
			-font_size 17 -fill [::theme muted] -anchor nw -initial_state hidden
		set x 120
		foreach {key label} $::crema::store::taste_goals {
			dui add dbutton $page $x 1160 [expr {$x+510}] 1255 -tags goal_$key -shape round -radius 36 \
				-fill [::theme button] -label [::crema::tr $label] -label_pos {0.5 0.5} -label_font_size 18 -initial_state hidden \
				-command [list [namespace current]::choose_goal $key]
			incr x 550
		}

		# Three clear outcomes, left to right by weight: DISCARD (throw the shot
		# away) - SAVE ONLY (log it + rating, no AI) - GET ADVICE (log + AI). We
		# dropped the old "Rate later": leaving this page via the nav bar already
		# keeps the shot pending, and home surfaces it as a "Rate your shot" chip.
		# "Skip" was renamed "Discard" because users read Skip as "keep the shot".
		dui add dbutton $page 120 1300 435 1420 -tags qa_skip -shape outline \
			-outline [::theme card_outline] -arc_offset 20 -label [::crema::tr "Discard"] \
			-label_pos {0.5 0.5} -label_font_size 20 -label_fill [::theme muted] \
			-command ::crema::pages::crema_qa::skip

		# save the rating to history WITHOUT calling the AI (no wait, no LLM cost)
		dui add dbutton $page 475 1300 1240 1420 -tags qa_skip_dial -shape outline \
			-outline [::theme card_outline] -arc_offset 20 -label [::crema::tr {Skip this shot for dial-in}] \
			-label_pos {0.5 0.5} -label_font_size 18 -label_fill [::theme background_text] -command [list [namespace current]::save_only 1]
		dui add dbutton $page 1280 1300 1780 1420 -tags qa_saveonly -shape outline \
			-outline [::theme card_outline] -arc_offset 20 -label [::crema::tr "Save only"] \
			-label_pos {0.5 0.5} -label_font_size 20 -label_fill [::theme background_text] \
			-command ::crema::pages::crema_qa::save_only

		dui add dbutton $page 1880 1300 2400 1420 -tags qa_submit -shape round -radius 20 \
			-fill [::theme accent] -label [::crema::tr "Get advice"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 22 \
			-label_fill [::theme accent_text] \
			-command ::crema::pages::crema_qa::submit

		# brief confirmation shown after "Save only" before we drop back home
		dui add dtext $page 1280 1278 -text "" -tags qa_saved_msg -font_size 24 \
			-fill [::theme success] -anchor center -justify center

		::crema::pages::add_nav $page {}
	}

	proc show {args} {
		variable data
		variable offer_goal; variable taste_goal
		variable showing_id; variable prev; variable changes; variable outcome
		set rec $::crema::advisor::pending_record
		set id ""; catch { set id [dict get $rec id] }
		variable settled; variable revisiting
		dui item config crema_qa qa_daily* -state [expr {[dict exists $rec bean] && [::crema::history::bag_key [dict get $rec bean]] ne "" ? "normal" : "hidden"}]
		set new_shot [expr {$id ne $showing_id || $id eq ""}]
		set latest {}
		if {[dict exists $rec bean name] && [dict get $rec bean name] ne ""} {
			set latest [lindex [::crema::store::recent 1 [dict get $rec bean name] $id [dict get $rec bean] {} 1] 0]
		}
		if {$new_shot} {
			set showing_id $id
			array set data {taste "" body "" flow "" aftertaste "" enjoyment ""}
		}
		if {$new_shot || $prev ne $latest} {
			set prev $latest
			set changes {}; set outcome ""; set revisiting 0
			set offer_goal [expr {[dict exists $rec bean name] && [dict get $rec bean name] ne "" && $prev eq ""}]
			set taste_goal [::crema::store::shot_goal $prev]
			set fit [::crema::store::shot_goal_fit $prev]
			set settled [expr {$taste_goal ne "" && $fit eq "right"}]
			if {$rec ne ""} {
				dict unset ::crema::advisor::pending_record bag_goal_fit
				dict unset ::crema::advisor::pending_record taste_goal
				if {$taste_goal ne ""} {dict set ::crema::advisor::pending_record taste_goal $taste_goal}
				if {$fit ne ""} {dict set ::crema::advisor::pending_record bag_goal_fit $fit}
			}
		}
		refresh_marks
		set page [namespace tail [namespace current]]
		set parts {}
		catch {
			set secs [lindex [espresso_elapsed range end end] 0]
			if {[string is double -strict $secs] && $secs > 0} {
				lappend parts "[format %.0f $secs]s"
			}
		}
		catch {
			set w $::de1(scale_weight)
			if {[string is double -strict $w] && $w > 0.4} {
				lappend parts "[format %.1f $w] g in cup"
			}
		}
		lappend parts "a few taps, the AI does the rest"
		catch { dui item config $page qa_summary -text [join $parts "  ·  "] }
		refresh_comparison
		refresh_goal
		refresh_grind
	}
}

# ---------------------------------------------------------------------------
# crema_advice — the AI's verdict + one-tap apply
# ---------------------------------------------------------------------------
namespace eval ::crema::pages::crema_advice {
	variable widgets; array set widgets {}
	variable data;    array set data {}
	variable primary_mode "done"

	proc setup {} {
		set page [namespace tail [namespace current]]

		dui add dtext $page 120 100 -text [::crema::tr "Dial-in advice"] \
			-font_family "Mazzard SemiBold" -font_size 34 \
			-fill [::theme background_text] -anchor w -tags adv_title
		dui add dtext $page 760 118 -text "" -tags adv_status -font_size 17 \
			-fill [::theme muted] -anchor w -width 1660

		# verdict hero + kicker
		dui add dtext $page 120 330 -text "" -tags adv_grind_hero \
			-font_family "Mazzard Light" -font_size 96 -fill [::theme accent] \
			-anchor w
		dui add dtext $page 120 490 -text "" -tags adv_grind_sub \
			-font_family "Mazzard Medium" -font_size 15 -fill [::theme muted] -anchor w

		dui add dtext $page 120 530 -text "" -tags adv_summary \
			-font_size 29 -fill [::theme background_text] -anchor nw -justify left -width 2240

		# action chips
		for {set i 0} {$i < 5} {incr i} {
			set x [expr {120 + $i * 470}]
			dui add shape round $page $x 800 -bwidth 440 -bheight 140 \
				-fill [::theme button] -radius 20 -tags achip_${i}_bg \
				-initial_state hidden
			dui add dtext $page [expr {$x + 30}] 832 -text "" -tags achip_${i}_key \
				-font_family "Mazzard Medium" -font_size 12 -fill [::theme muted] -anchor w
			dui add dtext $page [expr {$x + 30}] 888 -text "" -tags achip_${i}_val \
				-font_family "Mazzard Medium" -font_size 22 -fill [::theme accent] -anchor w \
				-width 380
		}

		# WHY card
		dui add shape outline $page 120 980 -bwidth 2320 -bheight 290 \
			-outline [::theme card_outline] -width 2 -arc_offset 24 -tags adv_why_frame \
			-initial_state hidden
		dui add dtext $page 1280 700 -text "" -tags adv_wait -font_size 26 \
			-fill [::theme muted] -anchor center -justify center -width 1700
		dui add dtext $page 160 1020 -text [::crema::tr "WHY"] -font_family "Mazzard Medium" \
			-font_size 12 -fill [::theme muted] -anchor w -tags adv_why_lbl \
			-initial_state hidden
		dui add dtext $page 280 1010 -text "" -tags adv_why -font_size 16 \
			-fill [::theme button_text_dark] -anchor nw -justify left -width 2120

		dui add dbutton $page 120 1300 640 1440 -tags adv_apply_all -shape round -radius 20 \
			-initial_state hidden -fill [::theme accent] -label [::crema::tr "Got it"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 24 \
			-label_fill [::theme accent_text] \
			-command ::crema::pages::crema_advice::primary_press

		# Undo sits beside Apply and appears only once Apply has run. It shares no
		# slot with adv_fixsetup, which only exists in the error state.
		# Same outline treatment as adv_fixsetup: this page's established
		# secondary-button style, so Undo cannot be mistaken for the primary
		# action. (An earlier draft used `[::theme card]`, which is not a theme
		# key — ::theme returns empty for an unknown one rather than erroring,
		# so it would have rendered an unfilled button and looked like a bug.)
		dui add dbutton $page 680 1300 1200 1440 -tags adv_undo -shape outline \
			-initial_state hidden -outline [::theme card_outline] -arc_offset 20 \
			-label [::crema::tr "Undo"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 24 \
			-label_fill [::theme background_text] \
			-command ::crema::pages::crema_advice::undo_press

		# shown only in the error state (same slot as Apply, never both at once)
		dui add dbutton $page 120 1300 640 1440 -tags adv_retry -shape round -radius 20 \
			-initial_state hidden -fill [::theme accent] -label [::crema::tr "Try again"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 24 \
			-label_fill [::theme accent_text] \
			-command ::crema::advisor::retry

		# error state only: jump straight to the AI setup wizard - a bad/missing key
		# or unreachable server is the usual cause, and hunting through Settings for
		# it is a two-hop maze
		dui add dbutton $page 680 1300 1200 1440 -tags adv_fixsetup -shape outline \
			-initial_state hidden -outline [::theme card_outline] -arc_offset 20 \
			-label [::crema::tr "Fix AI setup"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 24 \
			-label_fill [::theme background_text] \
			-command ::crema::pages::crema_advice::open_setup

		# shown only for a bean with NO shots yet: ask the AI for a starting point
		dui add dbutton $page 120 1300 760 1440 -tags adv_starter -shape round -radius 20 \
			-initial_state hidden -fill [::theme accent] -label [::crema::tr "Get a starting point"] \
			-label_pos {0.5 0.5} -label_font_family "Mazzard SemiBold" -label_font_size 24 \
			-label_fill [::theme accent_text] \
			-command ::crema::advisor::request_starter

		dui add dbutton $page 1980 1300 2400 1440 -tags adv_done -shape outline \
			-outline [::theme card_outline] -arc_offset 20 -label [::crema::tr "Done"] \
			-label_pos {0.5 0.5} -label_font_family "Mazzard SemiBold" \
			-label_font_size 24 -label_fill [::theme background_text] \
			-command ::crema::pages::crema_advice::done

		::crema::pages::add_nav $page {}
	}

	proc show {args} {
		# only mark seen when there is real advice on screen - peeking at the
		# waiting page must not swallow the "Advice ready" chip
		if {$::crema::advisor::status eq "done"} { ::crema::advisor::mark_seen }
		refresh
		if {$::crema::advisor::status ni {done sending waiting error}} {
			::crema::advisor::hydrate_from_server
		}
	}

	# dui item show/hide no-op during page transitions (they check the current
	# page); config -state on both the shape and its -lbl item is unconditional
	proc setvis {page tag visible} {
		set st [expr {$visible ? "normal" : "hidden"}]
		# every dbutton subitem (shape -btn, label -lbl, click rect) carries
		# the literal tag "<tag>*"
		catch { dui item config $page ${tag}* -state $st }
	}

	proc setlabel {page tag text} {
		catch { dui item config $page ${tag}-lbl -text [::crema::tr $text] }
	}

	proc set_chip {i key val} {
		set page [namespace tail [namespace current]]
		if {$key eq ""} {
			catch { dui item config $page achip_${i}_bg* -state hidden }
			catch { dui item config $page achip_${i}_key -state hidden }
			catch { dui item config $page achip_${i}_val -state hidden }
			return
		}
		catch { dui item config $page achip_${i}_bg* -state normal }
		catch { dui item config $page achip_${i}_key -state normal -text [::crema::tr $key] }
		catch { dui item config $page achip_${i}_val -state normal -text $val }
	}

	proc show_skeleton {page visible} {
		set st [expr {$visible ? "normal" : "hidden"}]
		catch { dui item config $page adv_why_frame* -state $st }
		catch { dui item config $page adv_why_lbl -state $st }
		if {!$visible} {
			for {set i 0} {$i < 5} {incr i} { set_chip $i "" "" }
		}
	}

	proc refresh {} {
		variable primary_mode
		set page [namespace tail [namespace current]]
		set status $::crema::advisor::status

		setvis $page adv_apply_all 0
		catch { setvis $page adv_undo 0 }
		setvis $page adv_retry 0
		setvis $page adv_fixsetup 0
		setvis $page adv_starter 0

		if {$status ne "done"} {
			show_skeleton $page 0
			foreach t {adv_grind_hero adv_grind_sub adv_summary adv_why adv_status} {
				catch { dui item config $page $t -text "" }
			}
		}
		if {$status eq "empty"} {
			if {[ifexists ::crema::advisor::advice_has_shots 0]} {
				# bean HAS shots, just none with AI advice yet (saved without advice)
				dui item config $page adv_wait \
					-text "No AI advice saved for this bean yet.\nPull a shot and tap 'Get advice' - your dial-in tips land here."
			} else {
				# brand-new bean, never pulled - offer an AI starting point
				dui item config $page adv_wait \
					-text "No shots yet for this bean.\nGet an AI starting point - profile, grind, dose, ratio and temp - to pull your first shot from."
			}
			setvis $page adv_starter 1
		} elseif {$status ni {done sending waiting error}} {
			dui item config $page adv_wait -text [::crema::tr "Loading last advice..."]
		} elseif {$status eq "sending"} {
			dui item config $page adv_wait -text "Sending your shot..."
		} elseif {$status eq "waiting"} {
			dui item config $page adv_wait \
				-text "The AI is working on it — usually 15–60 seconds.\n\nYour advice will appear right here automatically. You don't need to tap anything.\n\n(You can leave; it'll be waiting for you on the home screen.)"
		} elseif {$status eq "error"} {
			set err ""
			catch { set err $::crema::advisor::advice(error) }
			dui item config $page adv_wait -text "Couldn't get advice.\n$err\n\nYour shot is saved. Tap Try again, or Fix AI setup."
			setvis $page adv_retry 1
			setvis $page adv_fixsetup 1
		} elseif {$status eq "done"} {
			::crema::advisor::mark_seen
			if {[info exists ::crema::advisor::advice(raw)]} {
				::crema::advisor::ingest_advice $::crema::advisor::advice(raw) $::crema::advisor::advice(grind_base)
			}
			dui item config $page adv_wait -text ""
			show_skeleton $page 1
			set status_line "Confidence [string tolower $::crema::advisor::advice(confidence)]"
			set fixed [::crema::fixed_settings [::crema::bag_locks [::crema::advisor::current_bag]]]
			if {$fixed ne ""} {append status_line "  ·  [::crema::tr {Fixed for this bag}] · $fixed"}
			dui item config $page adv_status -text $status_line
			dui item config $page adv_summary -text $::crema::advisor::advice(summary)

			set a ::crema::advisor::advice
			set cur [ifexists ::crema::advisor::advice(grind_base) $::settings(grinder_setting)]
			set target [set ${a}(grind_target)]
			set grind_changes [expr {$target ne "" && $target != $cur}]
			set has_profile [expr {[set ${a}(created_profile)] ne "" || \
				([set ${a}(profile_action)] eq "switch" && [set ${a}(profile_switch_to)] ni {"" null})}]
			set temp [set ${a}(temp_c)]
			set dose [set ${a}(dose_g)]
			set yield [set ${a}(yield_g)]
			set has_temp  [expr {$temp ne "" && $temp != $::settings(espresso_temperature)}]
			set has_dose  [expr {$dose ne "" && $dose != $::settings(grinder_dose_weight)}]
			set has_yield [expr {$yield ne "" && $yield != $::settings(final_desired_shot_weight)}]

			# verdict hero
			if {$grind_changes} {
				if {[string is double -strict $cur]} {
					set move [::crema::dial_move $cur $target]
					dui item config $page adv_grind_hero -text $move
					if {[set ${a}(summary)] eq "$move · $cur → $target"} {dui item config $page adv_summary -text ""}
				} else {
					dui item config $page adv_grind_hero -text [::crema::advisor::grinder_instruction $target]
				}
				dui item config $page adv_grind_sub -text "GRIND · $cur › $target · [::crema::grinder_label]"
			} elseif {[set ${a}(created_profile)] ne ""} {
				dui item config $page adv_grind_hero -text [::crema::tr "new profile"]
				dui item config $page adv_grind_sub -text "GRIND · $cur unchanged · [::crema::grinder_label]"
			} elseif {[set ${a}(profile_action)] eq "switch" && [set ${a}(profile_switch_to)] ni {"" null}} {
				dui item config $page adv_grind_hero -text "switch profile"
				dui item config $page adv_grind_sub -text "GRIND · $cur unchanged · [::crema::grinder_label]"
			} elseif {$has_temp} {
				set word [expr {$temp > $::settings(espresso_temperature) ? "hotter" : "cooler"}]
				dui item config $page adv_grind_hero -text "$word ${temp}C"
				dui item config $page adv_grind_sub -text "GRIND · $cur unchanged · [::crema::grinder_label]"
			} elseif {$has_yield} {
				dui item config $page adv_grind_hero -text "yield ${yield}g"
				dui item config $page adv_grind_sub -text "GRIND · $cur unchanged · [::crema::grinder_label]"
			} elseif {$has_dose} {
				dui item config $page adv_grind_hero -text "dose ${dose}g"
				dui item config $page adv_grind_sub -text "GRIND · $cur unchanged · [::crema::grinder_label]"
			} else {
				dui item config $page adv_grind_hero -text "keep $cur"
				dui item config $page adv_grind_sub -text "GRIND · $cur unchanged · [::crema::grinder_label]"
			}

			# action chips
			set chips {}
			if {$grind_changes} {
				lappend chips "GRIND" "$cur › $target"
			} else {
				lappend chips "GRIND" "keep $cur"
			}
			if {$has_temp}  { lappend chips "TEMP" "$::settings(espresso_temperature) › ${temp}C" }
			if {$has_dose}  { lappend chips "DOSE" "$::settings(grinder_dose_weight) › ${dose} g" }
			if {$has_yield} { lappend chips "YIELD" "› ${yield} g" }
			if {[set ${a}(created_profile)] ne ""} {
				lappend chips "PROFILE" "new profile"
			} elseif {[set ${a}(profile_action)] eq "switch" && [set ${a}(profile_switch_to)] ni {"" null}} {
				lappend chips "PROFILE" "→ [::crema::trim_words [set ${a}(profile_switch_to)] 13]"
			} else {
				lappend chips "PROFILE" "unchanged"
			}
			set i 0
			foreach {k v} $chips {
				if {$i > 4} { break }
				set_chip $i $k [::crema::trim_words $v 24]
				incr i
			}
			for {} {$i < 5} {incr i} { set_chip $i "" "" }

			set why ""
			catch { set why $::crema::advisor::advice(diagnosis) }
			if {[string length $why] > 460} { set why "[string range $why 0 457]..." }
			dui item config $page adv_why -text $why

			if {$grind_changes || $has_temp || $has_dose || $has_yield || $has_profile} {
				set primary_mode "apply"
				setlabel $page adv_apply_all "Apply"
				setvis $page adv_apply_all 1
			} else {
				set primary_mode "done"
				setvis $page adv_apply_all 0
			}
		}
	}

	proc primary_press {} {
		variable primary_mode
		if {$primary_mode eq "apply"} {
			apply_all
		} else {
			done
		}
	}

	# Put the machine back where it was before Apply. One-shot: the button hides
	# itself again so a second press cannot re-apply a stale snapshot over
	# something changed by hand since.
	proc undo_press {} {
		set page [namespace tail [namespace current]]
		if {[catch { ::crema::advisor::undo_last_apply } ok]} {
			msg -ERROR "crema: undo failed: $ok"
			catch { dui item config $page adv_status -text "Undo failed - see the log" }
			return
		}
		catch { setvis $page adv_undo 0 }
		variable primary_mode
		set primary_mode "apply"
		catch { setlabel $page adv_apply_all "Apply" }
		catch { dui item config $page adv_status \
			-text [expr {$ok ? {Undone - back to your previous settings} : {Nothing to undo}}] }
	}

	proc apply_all {} {
		# Before anything moves: Apply can change grind, dose, yield, every
		# step's temperature and the profile in one press.
		catch { ::crema::advisor::capture_undo }
		set page [namespace tail [namespace current]]
		if {[catch { ::crema::advisor::apply_advice } result]} {
			msg -ERROR "crema: Apply failed: $result"
			dui item config $page adv_status -text "[::crema::tr {Check Apply}] · $result"
			return
		}
		variable primary_mode
		set primary_mode "done"
		setlabel $page adv_apply_all "Applied"
		catch { setvis $page adv_undo 1 }
		dui item config $page adv_status -text $result
	}

	proc done {} {
		::crema::go_home
	}

	# deep-link from the error state straight to the AI setup wizard
	proc open_setup {} { catch { dui page load crema_setup } }
}

# Called from the advisor's background callbacks. Only refreshes when the
# advice page is actually showing - forcing '-state normal' on its widgets
# from the background leaks them onto whatever page is up (during the page's
# own show{} the old page still reads as current, so show{} calls refresh
# directly instead).
proc ::crema::pages::advice_refresh {} {
	set cur ""
	catch { set cur [dui page current] }
	if {$cur ne "crema_advice"} { return }
	catch { ::crema::pages::crema_advice::refresh }
}

# ---------------------------------------------------------------------------
# crema_beans — bean & grind card (binds straight into ::settings so every
# saved shot carries the metadata)
# ---------------------------------------------------------------------------
namespace eval ::crema::pages::crema_beans {
	variable widgets; array set widgets {}
	variable data;    array set data {}
	variable max_cards 4

	proc ensure_lib {{editing 0}} {
		if {![info exists ::crema_settings(beans)] || ![llength $::crema_settings(beans)]} {
			set ::crema_settings(beans) [list [dict create \
				roaster $::settings(bean_brand) name $::settings(bean_type) \
				roast $::settings(roast_date) dose $::settings(grinder_dose_weight) \
				level [ifexists ::settings(bean_roast_level) ""]]]
			set ::crema_settings(bean_sel) 0
		}
		if {![info exists ::crema_settings(bean_sel)]} { set ::crema_settings(bean_sel) 0 }
		if {![info exists ::settings(bean_roast_level)]} { set ::settings(bean_roast_level) "" }
		# Heal ONLY exact-clone slots (EVERY field identical) with a real name -
		# never key on name+roast alone (that would delete genuinely different
		# beans that share a name or a blank roast date, and re-seed corruption).
		# Re-map bean_sel to the SURVIVING slot of the selected bean BY IDENTITY,
		# never a blind clamp - a clamp after re-indexing is what let save() clobber
		# the wrong slot (the real root of the "two ninga hills" bug).
		set selbean ""
		catch { set selbean [lindex $::crema_settings(beans) $::crema_settings(bean_sel)] }
		set seen {}; set out {}
		foreach b $::crema_settings(beans) {
			set nm ""; catch { set nm [string trim [dict get $b name]] }
			if {$nm ne "" && $nm ne "New bean" && [lsearch -exact $seen $b] >= 0} { continue }
			lappend seen $b; lappend out $b
		}
		if {[llength $out] != [llength $::crema_settings(beans)]} {
			set ::crema_settings(beans) $out
			set ni [lsearch -exact $out $selbean]
			if {$ni >= 0} { set ::crema_settings(bean_sel) $ni }
			catch { ::crema::save_settings }
		}
		# hard bounds-check so lreplace in save() can never target a bad slot
		set n [llength $::crema_settings(beans)]
		if {$::crema_settings(bean_sel) < 0} { set ::crema_settings(bean_sel) 0 }
		if {$::crema_settings(bean_sel) >= $n} { set ::crema_settings(bean_sel) [expr {$n - 1}] }
		set selected [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
		if {!$editing || ![dict exists $selected bag_id]} { reconcile }
	}

	# ROOT-CAUSE GUARD for the "two ninga hills" corruption: bean_sel (stored in
	# crema_settings) and the LIVE bean identity (::settings(bean_type), loaded
	# from settings.tdb) are two separate stores that can drift apart - e.g. after
	# an app restart, or an external settings edit. If they disagree, save() would
	# write the live bean's fields into whatever slot bean_sel points at, cloning
	# one bean over another. Here we treat the LIVE bean as the source of truth and
	# snap bean_sel (and the per-bean last_grind) back to the slot that actually
	# matches it, so save() can never target the wrong slot. If the live name
	# matches NO slot, it's a genuine rename in progress - leave bean_sel alone.
	proc reconcile {} {
		if {![info exists ::crema_settings(beans)] || ![llength $::crema_settings(beans)]} { return }
		set bt [string trim [ifexists ::settings(bean_type) ""]]
		if {$bt eq ""} { return }
		set br [string trim [ifexists ::settings(bean_brand) ""]]
		set bd [string trim [ifexists ::settings(roast_date) ""]]
		# Match on FULL identity (name+roaster+roast) first so two beans that share
		# a name can't be confused; fall back to name-only (a roaster/roast edit in
		# progress leaves the live fields ahead of the stored slot for a moment).
		set selected [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
		if {[ifdict $selected name ""] eq $bt && [ifdict $selected roaster ""] eq $br && [ifdict $selected roast ""] eq $bd} { return }
		set i 0; set found -1; set namehit -1
		foreach b $::crema_settings(beans) {
			set nm [string trim [ifdict $b name ""]]
			if {$nm eq $bt} {
				if {$namehit < 0} { set namehit $i }
				if {[string trim [ifdict $b roaster ""]] eq $br && \
						[string trim [ifdict $b roast ""]] eq $bd} { set found $i; break }
			}
			incr i
		}
		if {$found < 0} { set found $namehit }
		if {$found < 0} { return }
		# When the live identity matches a DIFFERENT slot than bean_sel currently
		# points at, snap bean_sel to it AND reload that slot's per-bean fields
		# (grind/level/dose). This reload is the critical anti-corruption step:
		# without it the live grinder_setting/level still belong to the PREVIOUS
		# bean, and the next save() would clone them into this slot - which is
		# EXACTLY how ninga hill inherited cloudburst's 0.7/medium after a restart
		# desync. The reload is safe here BECAUSE the slot actually changed: an
		# in-progress grind edit keeps bean_type constant, so it lands on
		# found == bean_sel and skips this whole branch (no edit clobber). A rename
		# in progress matches no slot (found < 0, returned above), so it's safe too.
		if {$::crema_settings(bean_sel) != $found} {
			set ::crema_settings(bean_sel) $found
			set nb [lindex $::crema_settings(beans) $found]
			set ng ""; catch { set ng [dict get $nb grind] }
			if {[string is double -strict $ng] && $ng > 0} {
				set ::settings(grinder_setting) $ng
				set ::crema_settings(last_grind) $ng
			}
			set ::settings(bean_roast_level) [ifdict $nb level ""]
			set ::settings(grinder_dose_weight) [ifdict $nb dose $::settings(grinder_dose_weight)]
			catch { ::save_settings }
			catch { ::crema::save_settings }
		}
	}

	proc pick_level {lv} {
		if {[ifexists ::settings(bean_roast_level) ""] eq $lv} { set lv "" } ;# tap again clears
		set ::settings(bean_roast_level) $lv
		refresh_level
		save
	}

	proc refresh_level {} {
		set page [namespace tail [namespace current]]
		set cur [ifexists ::settings(bean_roast_level) ""]
		foreach lv {light medium dark} {
			set on [expr {$cur eq $lv}]
			catch { dui item config $page rl_${lv}-btn \
				-fill [expr {$on ? [::theme accent] : [::theme button]}] }
			catch { dui item config $page rl_${lv}-lbl \
				-fill [expr {$on ? [::theme accent_text] : [::theme background_text]}] }
		}
	}

	# write the live ::settings bag back into the library slot. The grind is
	# stored PER BEAN here so each bean keeps its own dial even with no shot
	# history (the previous global last_grind got clobbered on bean switch).
	proc save {} {
		# Keep explicit edits on the selected bag, even if its details match an older bag.
		ensure_lib [expr {[dui page current] eq "crema_beans"}]
		set i $::crema_settings(bean_sel)
		set g $::settings(grinder_setting)
		catch { if {[string is double -strict $::crema_settings(last_grind)] && $::crema_settings(last_grind) > 0} { set g $::crema_settings(last_grind) } }
		set b [dict create roaster $::settings(bean_brand) name $::settings(bean_type) \
			roast $::settings(roast_date) dose $::settings(grinder_dose_weight) \
			level [ifexists ::settings(bean_roast_level) ""] grind $g]
		# carry over any saved starter dial-in snapshot so editing bean details
		# doesn't wipe the profile/dose/yield a starting point set for this bean
		catch {
			set old [lindex $::crema_settings(beans) $i]
			foreach k {bag_id start_choice dialin_filename dialin_profile dialin_grind dialin_dose dialin_yield dialin_saved_at} {
				if {[dict exists $old $k]} { dict set b $k [dict get $old $k] }
			}
		}
		set ::crema_settings(beans) [lreplace $::crema_settings(beans) $i $i $b]
		catch { ::save_settings }
		::crema::save_settings
		catch { ::crema::pages::crema_home::refresh_texts }
	}

	# dict get with a default (missing/partial bean slots must not throw)
	proc ifdict {d k def} {
		if {[catch { dict get $d $k } v]} { return $def }
		if {$v eq ""} { return $def }
		return $v
	}

	# apply a bean dict's saved fields to the live settings, restore its grind
	# from the bean record (the per-bean source of truth), and pull in its
	# yield/profile/AI context from shot history. Returns nothing.
	proc apply_bean {b} {
		# guard: a missing/partial slot must not throw (that left bean_sel desynced
		# and blocked bean switches). Use ifexists-style defaults for every field.
		if {![dict size $b]} { return }
		set ::settings(bean_brand)  [ifdict $b roaster ""]
		set ::settings(bean_type)   [ifdict $b name ""]
		set ::settings(roast_date)  [ifdict $b roast ""]
		set ::settings(grinder_dose_weight) [ifdict $b dose $::settings(grinder_dose_weight)]
		set ::settings(bean_roast_level) [ifdict $b level ""]
		# per-bean grind: the bean's own saved value wins over shot history
		set have_grind 0
		set bg ""
		catch { set bg [dict get $b grind] }
		if {[string is double -strict $bg] && $bg > 0} {
			set ::settings(grinder_setting) $bg
			set ::crema_settings(last_grind) $bg
			set have_grind 1
		}
		catch { ::save_settings }
		catch { ::crema::save_settings }
		# yield/profile/AI context from history; restore grind ONLY if the bean
		# had no saved grind of its own (so we never override the user's dial)
		set daily [::crema::advisor::daily_recipe [::crema::advisor::current_bag]]
		if {$daily ne ""} {
			::crema::advisor::replay_shot [dict get $daily id] [dict get $daily setup] {} 1
		} else {catch { ::crema::advisor::restore_bean_dialin [ifdict $b name ""] [expr {!$have_grind}] }}
	}

	proc select {i} {
		ensure_lib
		set n [llength $::crema_settings(beans)]
		if {![string is integer -strict $i] || $i < 0 || $i >= $n} { return }
		save
		set ::crema_settings(bean_sel) $i
		if {[catch {apply_bean [lindex $::crema_settings(beans) $i]} err]} {
			refresh_cards
			dui item config crema_beans beans_saved_msg -text $err
			return
		}
		refresh_cards
		if {[::crema::advisor::daily_recipe [::crema::advisor::current_bag]] ne "" && [dui page current] eq "crema_beans"} {dui page load crema_daily; return}
		if {[llength [previous_bests]] && [dui page current] eq "crema_beans"} { dui page load crema_bag_start }
	}

	proc remove_bean {} {
		variable max_cards
		ensure_lib
		if {[llength $::crema_settings(beans)] < 2} { return }
		set i $::crema_settings(bean_sel)
		set ::crema_settings(beans) [lreplace $::crema_settings(beans) $i $i]
		set ::crema_settings(bean_sel) [expr {$i > 0 ? $i - 1 : 0}]
		apply_bean [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
		refresh_cards
	}

	proc add_bean {} {
		variable max_cards
		save
		if {[llength $::crema_settings(beans)] >= $max_cards} { return }
		lappend ::crema_settings(beans) [dict create bag_id [clock microseconds] roaster "" name "New bean" roast "" dose "" level ""]
		select [expr {[llength $::crema_settings(beans)] - 1}]
	}

	proc selected_bag_key {} {
		set slot [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
		return [::crema::history::bag_key [dict create name [ifdict $slot name ""] roaster [ifdict $slot roaster ""] \
			roast_date [ifdict $slot roast ""] bag_id [ifdict $slot bag_id ""]]]
	}

	proc previous_bests {} {
		set key [selected_bag_key]
		if {$key eq "" || ![info exists ::crema_settings(best_shots)]} { return {} }
		set slot [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
		if {[dict exists $slot start_choice] || [::crema::history::best_id $key] ne ""} {return {}}
		lassign $key mode name roaster date bag
		set candidates {}
		dict for {old id} $::crema_settings(best_shots) {
			if {$old eq $key || ($bag ne "" && [lindex $old 4] eq $bag) || [lrange $old 0 2] ne [lrange $key 0 2]} continue
			set olddate [lindex $old 3]
			if {$date ne "" && $olddate ne "" && [string compare $olddate $date] > 0} continue
			lappend candidates $old
		}
		if {[llength $candidates] && [llength [::crema::store::recent 1 $name "" [dict create roaster $roaster roast_date $date bag_id $bag]]]} {return {}}
		return [lsort -decreasing -index 3 $candidates]
	}

	proc refresh_best {} {
		set daily [::crema::advisor::daily_recipe [::crema::advisor::current_bag]]
		dui item config crema_beans bag_daily* -state [expr {$daily ne "" ? "normal" : "hidden"}]
		dui item config crema_beans bag_start* -state [expr {$daily eq "" && [llength [previous_bests]] ? "normal" : "hidden"}]
		variable best_record {}
		foreach tag {bag_best_title bag_best_dial bag_best_profile bag_best_recipe bag_best_replay*} {
			dui item config crema_beans $tag -state hidden
		}
		set key [selected_bag_key]
		set id [::crema::history::best_id $key]
		if {$id ne ""} { ::crema::history::get $id [list [namespace current]::best_loaded $key $id] }
	}

	proc best_loaded {key id shot} {
		variable best_record
		if {[dui page current] ne "crema_beans" || [selected_bag_key] ne $key ||
				[::crema::history::best_id $key] ne $id || ![dict exists $shot id] || [dict get $shot id] ne $id} return
		set rec [::crema::history::brew_record [dict get $shot payload]]
		if {[::crema::history::bag_key [dict get $rec bean]] ne $key} return
		set best_record $shot
		if {![dict exists $rec brewed_profile]} {
			# Older shots may keep the exact setup only in de1app's shot archive.
			catch { set rec [::crema::advisor::archived_setup $rec] }
		}
		set profile [ifdict $rec brewed_profile {}]
		set title [ifdict $profile profile_title [ifdict $rec profile_title ""]]
		if {$title eq "" && [dict exists $rec profile title]} { set title [dict get $rec profile title] }
		if {[string length $title] > 34} { set title "[string range $title 0 30]…" }
		set grind [ifdict [ifdict $rec grinder {}] setting ""]
		if {$grind eq "null"} { set grind "" }
		set dose [ifdict $rec dose_g ""]
		set target [ifdict $rec target_yield_g ""]
		if {$target in {"" null}} {
			set target [ifdict $profile [expr {[ifdict $profile settings_profile_type ""] eq "settings_2c" ?
				"final_desired_shot_weight_advanced" : "final_desired_shot_weight"}] ""]
		}
		set parts {}
		if {[string is double -strict $dose]} { lappend parts "[::crema::tr Dose] $dose g" }
		if {[string is double -strict $target]} { lappend parts "[::crema::tr {Target yield}] $target g" }
		dui item config crema_beans bag_best_profile -text $title
		dui item config crema_beans bag_best_recipe -text [join $parts " · "]
		dui item config crema_beans bag_best_dial -text [::crema::advisor::grinder_instruction $grind]
		foreach tag {bag_best_title bag_best_dial bag_best_profile bag_best_recipe bag_best_replay*} {
			dui item config crema_beans $tag -state normal
		}
	}

	proc replay_best {} {
		variable best_record
		if {![dict exists $best_record id]} return
		set id [dict get $best_record id]
		if {[::crema::history::best_id [selected_bag_key]] ne $id} return
		# Reuse the detail receipt and the verified replay path.
		set ::crema::pages::crema_shot::data(id) $id
		dui page load crema_shot
		::crema::pages::crema_shot::clear
		::crema::pages::crema_shot::loaded $best_record
		::crema::pages::crema_shot::brew_again
	}

	proc refresh_cards {} {
		variable max_cards
		set page [namespace tail [namespace current]]
		ensure_lib
		set n [llength $::crema_settings(beans)]
		for {set i 0} {$i < $max_cards} {incr i} {
			set st [expr {$i < $n ? "normal" : "hidden"}]
			foreach t [list bcard_${i}* bname_$i bsub_$i bmeta_$i bsel_$i btap_${i}*] {
				catch { dui item config $page $t -state $st }
			}
			if {$i >= $n} { continue }
			set b [lindex $::crema_settings(beans) $i]
			set sel [expr {$i == $::crema_settings(bean_sel)}]
			set name [ifdict $b name ""]
			if {$name eq ""} { set name "Unnamed" }
			catch { dui item config $page bname_$i -text $name \
				-fill [expr {$sel ? [::theme accent] : [::theme background_text]}] }
			catch { dui item config $page bsub_$i -text [ifdict $b roaster ""] }
			set meta ""
			catch {
				set days [expr {([clock seconds] - [clock scan [dict get $b roast] -format "%Y-%m-%d"]) / 86400}]
				if {$days >= 0 && $days < 400} { set meta "roasted ${days}d ago" }
			}
			catch {
				set dose [dict get $b dose]
				if {$dose ni {0 {} 0.0}} {
					if {$meta ne ""} { append meta "  ·  " }
					append meta "dose ${dose} g"
				}
			}
			catch { dui item config $page bmeta_$i -text $meta }
			catch { dui item config $page bsel_$i -state [expr {$sel ? "normal" : "hidden"}] }
		}
		set addst [expr {$n < $max_cards ? "normal" : "hidden"}]
		catch { dui item config $page bean_add* -state $addst }
		if {$n >= $max_cards} {
			catch { dui item config $page beans_cap_msg -text "Max $max_cards beans — remove one to add another." }
		} else {
			catch { dui item config $page beans_cap_msg -text "" }
		}
		set rmst [expr {$n > 1 ? "normal" : "hidden"}]
		catch { dui item config $page bean_remove* -state $rmst }
		catch { refresh_level }
		refresh_locks
		refresh_best
		# repaint the grind card too - a bean switch auto-restores that bean's
		# grind, so the number must update to match (else it shows the old bean's)
		catch { refresh_grind }
	}

	proc bump_grind {delta} {
		set cur [expr {[string is double -strict $::crema_settings(last_grind)] && $::crema_settings(last_grind) > 0 \
			? $::crema_settings(last_grind) : $::settings(grinder_setting)}]
		if {![string is double -strict $cur]} { set cur 0 }
		set v [::crema::dial_number [expr {$cur + $delta * [::crema::dial_step]}]]
		if {$v <= 0 || $v > 100} return
		set ::settings(grinder_setting) $v
		# persist to Crema's durable per-bean grind memory too, so it sticks and
		# feeds the current_grind used on the feedback page + bean restore
		set ::crema_settings(last_grind) $v
		refresh_grind
		# persist immediately - don't rely on tab-away (device bug #1)
		catch { ::save_settings }
		catch { ::crema::save_settings }
	}

	proc refresh_grind {} {
		set page [namespace tail [namespace current]]
		set g $::settings(grinder_setting)
		catch {
			if {[string is double -strict $::crema_settings(last_grind)] && $::crema_settings(last_grind) > 0} {
				set g $::crema_settings(last_grind)
			}
		}
		catch { dui item config $page grind_value -text $g }
		dui item config $page grind_minus-lbl -text "−[::crema::dial_step]"
		dui item config $page grind_plus-lbl -text "+[::crema::dial_step]"
		dui item config $page beans_dial_direction -text "[::crema::tr [::crema::dial_direction -1]]  ‹     ›  [::crema::tr [::crema::dial_direction 1]]"
		catch { dui item config $page beans_grind_eyebrow \
			-text "GRIND · [::crema::grinder_label]" }
	}

	proc toggle_lock {field} {
		save
		set bag [::crema::advisor::current_bag]
		set key [::crema::lock_key $bag]
		set old [ifexists ::crema_settings(bag_locks) {}]
		set updated $old
		if {[dict exists $updated $key $field]} {
			dict unset updated $key $field
		} else {
			set value [expr {$field eq "dose_g" ? $::settings(grinder_dose_weight) : $::settings(grinder_setting)}]
			if {![string is double -strict $value] || !($value > 0 && $value < Inf)} {
				dui item config crema_beans beans_saved_msg -text [::crema::tr {Set a value first}]
				return
			}
			dict set updated $key $field $value
		}
		set ::crema_settings(bag_locks) $updated
		::crema::save_settings
		if {[catch {dict get [::crema::advisor::read_saved_dict [::crema::settings_filename]] bag_locks} saved] || $saved ne $updated} {
			set ::crema_settings(bag_locks) $old
			dui item config crema_beans beans_saved_msg -text [::crema::tr {Could not verify fixed settings}]
		}
		refresh_locks
	}

	proc refresh_locks {} {
		set locks [::crema::bag_locks [::crema::advisor::current_bag]]
		foreach {field on off unit} {dose_g {Unlock dose} {Lock dose} { g} grind {Unlock grind} {Lock grind} {}} {
			set locked [dict exists $locks $field]
			set label [::crema::tr [expr {$locked ? $on : $off}]]
			if {$locked} {append label " · [dict get $locks $field]$unit"}
			dui item config crema_beans lock_${field}-lbl -text $label -fill [expr {$locked ? [::theme accent_text] : [::theme background_text]}]
			dui item config crema_beans lock_${field}-btn -fill [expr {$locked ? [::theme accent] : [::theme button]}]
		}
	}

	# A field, not a form box. The entry itself was already borderless; what read
	# as a form was the 1px highlight rectangle around it. A rounded card behind
	# it, added first so the entry draws on top, makes it match the bean cards
	# and the grind card either side of it.
	proc entry_row {page x y width label var} {
		# The label, the field's box and the column all start at $x; the text
		# inside is padded. Previously the box hung 18px to the LEFT of its own
		# label, so no two things in a column of fields shared an edge.
		dui add dtext $page $x [expr {$y - 46}] -text [string toupper [::crema::tr $label]] \
			-font_family "Mazzard Medium" -font_size 13 -fill [::theme muted] -anchor w
		dui add shape round $page $x [expr {$y - 12}] \
			-bwidth $width -bheight 70 -radius 20 -fill [::theme card_fill]
		dui add entry $page [expr {$x + 22}] $y -canvas_width [expr {$width - 44}] -font_size 22 \
			-textvariable $var -borderwidth 0 -relief flat -highlightthickness 0 \
			-bg [::theme card_fill] -foreground [::theme background_text] \
			-insertbackground [::theme accent]
	}

	proc setup {} {
		variable max_cards
		set page [namespace tail [namespace current]]

		dui add dtext $page 120 100 -text [::crema::tr "Beans & grind"] \
			-font_family "Mazzard SemiBold" -font_size 38 \
			-fill [::theme background_text] -anchor w

		dui add dbutton $page 820 60 1680 170 -tags bag_daily -shape round -radius 20 -fill [::theme button] \
			-initial_state hidden -label [::crema::tr {Daily recipe}] -label_pos {0.5 0.5} -label_font_size 20 \
			-label_fill [::theme accent] -command {dui page load crema_daily}
		dui add dbutton $page 820 60 1680 170 -tags bag_start -shape round -radius 20 -fill [::theme accent] \
			-initial_state hidden -label [::crema::tr "Start from a previous bag"] -label_pos {0.5 0.5} -label_font_size 18 \
			-label_fill [::theme accent_text] -command {dui page load crema_bag_start}
		dui add dbutton $page 1720 60 2440 170 -tags bag_recap -shape outline -outline [::theme card_outline] \
			-arc_offset 20 -label [::crema::tr "What worked for this bag?"] -label_pos {0.5 0.5} -label_font_size 18 \
			-label_fill [::theme background_text] -command { ::crema::pages::crema_beans::save; dui page load crema_recap }

		# bean library cards
		for {set i 0} {$i < $max_cards} {incr i} {
			set y [expr {230 + $i * 195}]
			dui add shape round $page 120 $y -bwidth 740 -bheight 170 \
				-fill [::theme card_fill] -radius 20 -tags [list bcard_$i btap_$i]
			dui add shape round $page 132 [expr {$y + 25}] -bwidth 9 -bheight 120 \
				-radius 4 -fill [::theme accent] -tags [list bsel_$i btap_$i] -initial_state hidden
			dui add dtext $page 175 [expr {$y + 28}] -text "" -tags [list bname_$i btap_$i] \
				-font_family "Mazzard SemiBold" -font_size 21 \
				-fill [::theme background_text] -anchor nw -width 640
			dui add dtext $page 175 [expr {$y + 82}] -text "" -tags [list bsub_$i btap_$i] \
				-font_size 15 -fill [::theme muted] -anchor nw -width 640
			dui add dtext $page 175 [expr {$y + 125}] -text "" -tags [list bmeta_$i btap_$i] \
				-font_size 13 -fill [::theme muted] -anchor nw -width 640
			dui add dbutton $page 120 $y 860 [expr {$y + 170}] -tags [list bhit_$i btap_$i] \
				-fill {} -label "" \
				-command [list ::crema::pages::crema_beans::select $i]
			catch { .can bind btap_$i [::dui::platform::button_press] \
				[list ::crema::pages::crema_beans::select $i] }
		}
		dui add dbutton $page 120 1020 460 1110 -tags bean_add -shape outline \
			-outline [::theme card_outline] -arc_offset 24 -label [::crema::tr "+ New bean"] \
			-label_pos {0.5 0.5} -label_font_size 17 -label_fill [::theme muted] \
			-command ::crema::pages::crema_beans::add_bean
		dui add dbutton $page 500 1020 860 1110 -tags bean_remove -shape outline \
			-outline [::theme card_outline] -arc_offset 24 -label [::crema::tr "− Remove"] \
			-label_pos {0.5 0.5} -label_font_size 17 -label_fill [::theme muted] \
			-command ::crema::pages::crema_beans::remove_bean
		# explains why "+ New bean" disappears at the cap (it used to just vanish)
		dui add dtext $page 120 1150 -text "" -tags beans_cap_msg \
			-font_family "Mazzard Medium" -font_size 16 -fill [::theme muted] -anchor w -width 740


		dui add dtext $page 120 1212 -text [::crema::tr {Keep this setting fixed}] -anchor w \
			-font_family "Mazzard SemiBold" -font_size 19 -fill [::theme background_text]
		dui add dtext $page 120 1260 -text [::crema::tr {For AI advice and Apply on this bag.}] -anchor w -font_size 14 -fill [::theme muted]
		foreach {field x} {dose_g 120 grind 500} {
			dui add dbutton $page $x 1300 [expr {$x + 360}] 1400 -tags lock_$field -shape round -radius 20 \
				-fill [::theme button] -label " " -label_pos {0.5 0.5} -label_font_size 15 -label_fill [::theme background_text] \
				-command [list [namespace current]::toggle_lock $field]
		}

		# selected bean fields
		entry_row $page 990 320 760 "Roaster" {::settings(bean_brand)}
		entry_row $page 990 540 760 "Beans" {::settings(bean_type)}
		entry_row $page 990 760 760 "Roast date (YYYY-MM-DD)" {::settings(roast_date)}
		dui add dtext $page 990 812 -text "" -tags beans_date_hint \
			-font_family "Mazzard Medium" -font_size 14 -fill [::theme accent] -anchor w -width 760
		entry_row $page 990 980 760 "Dose (g)" {::settings(grinder_dose_weight)}

		# roast level selector (feeds the AI advisor)
		dui add dtext $page 990 1195 -text [::crema::tr "ROAST LEVEL (helps the AI)"] \
			-font_family "Mazzard Medium" -font_size 14 -fill [::theme muted] -anchor w
		set lx 990
		foreach {lv label} {light "Light" medium "Medium" dark "Dark"} {
			dui add dbutton $page $lx 1230 [expr {$lx + 236}] 1320 -tags rl_$lv \
				-shape round -radius 50 -fill [::theme button] -label [::crema::tr $label] \
				-label_pos {0.5 0.5} -label_font_size 19 -label_fill [::theme background_text] \
				-command [list ::crema::pages::crema_beans::pick_level $lv]
			set lx [expr {$lx + 262}]
		}

		# grind card
		dui add shape round $page 1880 260 -bwidth 560 -bheight 560 \
			-fill [::theme card_fill] -radius 24
		dui add shape outline $page 1880 260 -bwidth 560 -bheight 560 \
			-outline [::theme card_outline] -width 2 -arc_offset 24
		dui add dtext $page 2160 330 -text [::crema::tr "GRIND"] -tags beans_grind_eyebrow \
			-font_family "Mazzard Medium" -font_size 14 -fill [::theme muted] \
			-anchor center -justify center
		dui add dtext $page 2160 510 -text $::settings(grinder_setting) -tags grind_value \
			-font_family "Mazzard Medium" -font_size 96 -fill [::theme accent] \
			-anchor center -justify center
		dui add dtext $page 2160 630 -tags beans_dial_direction -text "" -font_size 14 \
			-fill [::theme muted] -anchor center -justify center
		dui add dbutton $page 1930 690 2140 790 -tags grind_minus -shape round -radius 20 \
			-fill [::theme button] -label "-0.05" -label_pos {0.5 0.5} \
			-label_font_size 22 -label_fill [::theme background_text] \
			-command [list ::crema::pages::crema_beans::bump_grind -1]
		dui add dbutton $page 2180 690 2390 790 -tags grind_plus -shape round -radius 20 \
			-fill [::theme button] -label "+0.05" -label_pos {0.5 0.5} \
			-label_font_size 22 -label_fill [::theme background_text] \
			-command [list ::crema::pages::crema_beans::bump_grind 1]

		dui add dtext $page 1880 858 -tags bag_best_title -text [::crema::tr "Best shot for this bag"] \
			-font_family "Mazzard SemiBold" -font_size 20 -fill [::theme background_text] -anchor w -initial_state hidden
		dui add dtext $page 1880 920 -tags bag_best_dial -text "" -font_family "Mazzard SemiBold" \
			-font_size 23 -fill [::theme accent] -anchor w -initial_state hidden
		dui add dtext $page 1880 981 -tags bag_best_profile -text "" -font_size 16 -fill [::theme background_text] -anchor w -initial_state hidden
		dui add dtext $page 1880 1030 -tags bag_best_recipe -text "" -font_size 14 -fill [::theme muted] -anchor w -initial_state hidden
		dui add dbutton $page 1880 1065 2440 1155 -tags bag_best_replay -shape round -radius 20 \
			-fill [::theme button] -label [::crema::tr "Brew this shot again"] -label_pos {0.5 0.5} -label_font_size 17 \
			-label_fill [::theme background_text] -initial_state hidden -command [namespace current]::replay_best

		# explicit Save (edits also autosave on tab-away, but this is the
		# discoverable affordance - device bug #3)
		dui add dbutton $page 1880 1190 2440 1320 -tags beans_save -shape round -radius 24 \
			-fill [::theme accent] -label [::crema::tr "Save"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 22 \
			-label_fill [::theme accent_text] \
			-command ::crema::pages::crema_beans::save_and_confirm

		dui add dtext $page 2160 1370 -text "" -tags beans_saved_msg -font_size 15 \
			-fill [::theme primary_dark] -anchor center -justify center

		::crema::pages::add_nav $page beans ::crema::pages::crema_beans::save
	}

	proc save_and_confirm {} {
		save
		set page [namespace tail [namespace current]]
		refresh_cards
		check_roast_date
		if {[llength [previous_bests]]} { dui page load crema_bag_start; return }
		catch { dui item config $page beans_saved_msg -text "Saved ✓" }
		# NEW bean (real name, no shots yet) -> hand off to the AI starting-point
		# offer so it's obvious you can get a profile / grind / dose / temp to start
		# from, instead of inheriting whatever was loaded. Existing beans just stay.
		set handoff 0
		catch {
			set bn [string trim [ifexists ::settings(bean_type) ""]]
			if {$bn ni {"" "New bean" "Unnamed"} && ![llength [::crema::store::recent 1 $bn "" [::crema::advisor::current_bag]]]} { set handoff 1 }
		}
		if {$handoff} {
			after 900 { catch { dui page load crema_advice } }
		} else {
			after 2500 [list catch [list dui item config $page beans_saved_msg -text ""]]
		}
	}

	# flag a malformed roast date so the "days off roast" calc (which the AI uses)
	# doesn't just fail silently and drop freshness from the advice
	proc check_roast_date {} {
		set page [namespace tail [namespace current]]
		set rd [string trim [ifexists ::settings(roast_date) ""]]
		set ok 1
		if {$rd ne ""} {
			if {![regexp {^\d{4}-\d{2}-\d{2}$} $rd] || [catch { clock scan $rd -format "%Y-%m-%d" }]} { set ok 0 }
		}
		catch { dui item config $page beans_date_hint \
			-text [expr {$ok ? "" : "Use YYYY-MM-DD (e.g. 2026-08-01) so “days off roast” works."}] }
	}

	proc show {args} {
		ensure_lib
		refresh_cards
		refresh_grind
		check_roast_date
	}
}

# ---------------------------------------------------------------------------
# crema_reconsider - push back on the AI's advice (quick reasons + free text),
# then re-ask. Reached from the shot detail page's "Disagree" button.
# ---------------------------------------------------------------------------
namespace eval ::crema::pages::crema_daily {
	proc setup {} {
		set page crema_daily
		dui add dtext $page 120 110 -text [::crema::tr {Daily recipe}] -anchor w -font_family "Mazzard SemiBold" -font_size 38 -fill [::theme background_text]
		dui add shape round $page 120 260 -bwidth 2320 -bheight 920 -radius 32 -fill [::theme card_fill]
		foreach {tag y size color} {bean 345 22 muted grinder 485 48 accent profile 660 30 background_text recipe 810 24 background_text} {
			dui add dtext $page 185 $y -tags daily_$tag -text "" -anchor nw -width 2140 -font_family "Mazzard Medium" -font_size $size -fill [::theme $color]
		}
		dui add dtext $page 185 1030 -text [::crema::tr {Shots are logged automatically. Taste prompts are paused for this bag.}] \
			-anchor w -font_size 19 -fill [::theme muted] -width 2100
		dui add dbutton $page 120 1240 720 1370 -shape round -radius 20 -fill [::theme button] -label [::crema::tr {Dial in again}] \
			-label_pos {0.5 0.5} -label_font_size 20 -label_fill [::theme background_text] -command [namespace current]::resume
		dui add dbutton $page 1820 1240 2440 1370 -shape round -radius 20 -fill [::theme accent] -label [::crema::tr {Back to brew}] \
			-label_pos {0.5 0.5} -label_font_size 20 -label_fill [::theme accent_text] -command ::crema::go_home
		::crema::pages::add_nav $page {}
	}
	proc show {args} {
		set bean [::crema::advisor::current_bag]
		set daily [::crema::advisor::daily_recipe $bean]
		if {$daily eq ""} {dui page load crema_beans; return}
		set rec [dict get $daily setup]
		set profile [dict get $rec brewed_profile]
		set advanced [expr {[dict get $profile settings_profile_type] eq "settings_2c"}]
		set target [dict get $profile [expr {$advanced ? "final_desired_shot_weight_advanced" : "final_desired_shot_weight"}]]
		dui item config crema_daily daily_bean -text [join [lsearch -all -inline -not -exact [list [dict get $bean name] [dict get $bean roaster] [dict get $bean roast_date]] ""] " · "]
		dui item config crema_daily daily_grinder -text [::crema::advisor::grinder_instruction [dict get $profile profile_grinder_setting]]
		dui item config crema_daily daily_profile -text [dict get $profile profile_title]
		dui item config crema_daily daily_recipe -text "[::crema::tr Dose] [dict get $rec dose_g] g   ·   [::crema::tr {Target yield}] $target g   ·   [dict get $profile espresso_temperature] °C"
	}
	proc resume {} {
		if {[catch {::crema::advisor::save_daily [::crema::advisor::current_bag] {}} err]} {
			dui item config crema_daily daily_recipe -text $err
			return
		}
		dui page load crema_beans
	}
}

namespace eval ::crema::pages::crema_bag_start {
	variable widgets; array set widgets {}
	variable target {}; variable sources {}; variable index 0; variable record {}

	proc setup {} {
		set page crema_bag_start
		dui add shape round $page 120 300 -bwidth 2290 -bheight 1010 -radius 28 -fill [::theme card_fill]
		foreach {tag x y size color width} {
			title 120 100 38 background_text 2280
			target 120 205 21 muted 2280
			source 200 365 22 muted 1550
			rating 200 472 26 background_text 2100
			dial 200 625 32 accent 2100
			recipe 200 748 22 background_text 2090
			note 200 1210 18 muted 2110
		} {
			dui add dtext $page $x $y -tags start_$tag -text "" -font_family "Mazzard Medium" -font_size $size \
				-fill [::theme $color] -anchor nw -width $width
		}
		foreach {tag x y right bottom label cmd} {
			other 1640 338 2320 450 {Another saved best} {::crema::pages::crema_bag_start::next_source}
			copy 200 1000 1030 1140 {Use as starting point} {::crema::pages::crema_bag_start::choose 1}
			fresh 1110 1000 1660 1140 {Start fresh} {::crema::pages::crema_bag_start::choose 0}
			back 200 1000 830 1140 {Back to beans} {dui page load crema_beans}
		} {
			set primary [expr {$tag eq "copy"}]
			dui add dbutton $page $x $y $right $bottom -tags start_$tag -shape round -radius 24 \
				-fill [expr {$primary ? [::theme accent] : [::theme button]}] -label [::crema::tr $label] -label_pos {0.5 0.5} \
				-label_font_size 21 -label_fill [expr {$primary ? [::theme accent_text] : [::theme background_text]}] -command $cmd
		}
		::crema::pages::add_nav $page beans
	}

	proc show {args} {
		variable target [::crema::pages::crema_beans::selected_bag_key]
		variable sources [::crema::pages::crema_beans::previous_bests]
		variable index 0
		dui item config crema_bag_start start_title -text [::crema::tr "Start this bag from a previous bag"]
		dui item config crema_bag_start start_target -text "[lindex $target 1] · [lindex $target 2] · [lindex $target 3]"
		load_source
	}

	proc next_source {} {
		variable sources; variable index
		if {[llength $sources] < 2} return
		set index [expr {($index+1)%[llength $sources]}]
		load_source
	}

	proc load_source {} {
		variable sources; variable index; variable target; variable record {}; variable loaded_id ""
		set page crema_bag_start
		foreach t {copy back} { dui item config $page start_${t}* -state hidden }
		dui item config $page start_other* -state [expr {[llength $sources]>1 ? "normal" : "hidden"}]
		dui item config $page start_fresh* -state normal
		foreach t {dial recipe rating note} { dui item config $page start_$t -text "" }
		set key [lindex $sources $index]
		dui item config $page start_source -text "[::crema::tr {Saved best}] · [lindex $key 3]"
		set id [::crema::history::best_id $key]
		if {$id ne ""} { ::crema::history::get $id [list [namespace current]::loaded $target $key $id] }
	}

	proc loaded {destination key id shot} {
		variable target; variable sources; variable index; variable record
		set page crema_bag_start
		if {[dui page current] ne $page || $target ne $destination || $key ne [lindex $sources $index] || $id ne [::crema::history::best_id $key]} return
		if {[catch {
			set payload [dict get $shot payload]
			set rec [::crema::history::brew_record $payload]
			if {[::crema::history::bag_key [dict get $rec bean]] ne $key || [dict get $shot id] ne $id} { error unavailable }
			if {![dict exists $rec brewed_profile]} {set rec [::crema::advisor::archived_setup $rec]}
			set pf [dict get $rec brewed_profile]
			set grind [dict get $rec grinder setting]
			if {$grind eq "null"} {set grind ""}
			set dial [::crema::advisor::grinder_instruction $grind]
			if {$grind ne "" && [dict exists $rec grinder model]} {append dial " · [dict get $rec grinder model]"}
			set a [::crema::llm::ifdget $payload answers {}]
			set rating {}
			foreach k {comparison_goal comparison_observation} {
				if {[dict exists $a $k]} { lappend rating [::crema::tr [dict get $a $k]] }
			}
			if {[::crema::llm::ifdget $a enjoyment ""] ne ""} {lappend rating "[dict get $a enjoyment]/5"}
			set yieldkey [expr {[dict get $pf settings_profile_type] in {settings_2c settings_2c2} ? "final_desired_shot_weight_advanced" : "final_desired_shot_weight"}]
			set recipe "[::crema::advisor::profile_summary $pf]
[::crema::tr Dose] [dict get $rec dose_g] g · [::crema::tr {Target yield}] [dict get $pf $yieldkey] g"
		}]} {dui item config $page start_note -text [::crema::tr "The original brew profile is unavailable for this shot."];return}
		variable loaded_id $id
		set record $rec
		dui item config $page start_note -text [::crema::tr "Start fresh keeps your current setup."]
		foreach {t txt} [list dial $dial recipe $recipe rating [join $rating " · "]] {dui item config $page start_$t -text $txt}
		dui item config $page start_copy* -state normal
	}

	proc choose {copy} {
		variable target; variable sources; variable index; variable record
		set page crema_bag_start
		set key [lindex $sources $index]
		if {$target ne [::crema::pages::crema_beans::selected_bag_key] || $key ni [::crema::pages::crema_beans::previous_bests]} return
		if {[catch {
			if {$copy} {
				if {$record eq ""} return
				variable loaded_id
				set id [::crema::history::best_id $key]
				if {$id ne $loaded_id} {load_source; return}
				lassign [::crema::advisor::replay_shot $id $record $target] dial recipe
				set msg "Starting point saved for this bag"
			} else {
				set idx $::crema_settings(bean_sel)
				set before $::crema_settings(beans)
				::crema::advisor::persist_bean_dialin
				set b [lindex $::crema_settings(beans) $idx]
				dict set b start_choice fresh
				lset ::crema_settings(beans) $idx $b
				if {[catch {::crema::save_settings; set disk [::crema::advisor::read_saved_dict [::crema::settings_filename]]}] ||
					![dict exists [lindex [dict get $disk beans] $idx] start_choice]} {
					set ::crema_settings(beans) $before
					error [::crema::tr "Could not save. Try again."]
				}
				set dial [::crema::advisor::grinder_instruction $::settings(grinder_setting)]
				set recipe ""; set msg "Starting fresh"
			}
		} err]} {dui item config $page start_note -text $err;return}
		set sources {}; set record {}
		foreach t {copy fresh other} {dui item config $page start_${t}* -state hidden}
		foreach {t txt} [list source [::crema::tr $msg] rating "" dial $dial recipe $recipe note ""] {dui item config $page start_$t -text $txt}
		dui item config $page start_back* -state normal
	}
}

namespace eval ::crema::pages::crema_recap {
	variable widgets; array set widgets {}
	variable rows {}
	variable cursor 0
	variable bag {}
	variable full_changes {}

	proc setup {} {
		set page crema_recap
		dui add shape round $page 120 294 -bwidth 2300 -bheight 1060 -radius 28 -fill [::theme card_fill]
		dui add shape round $page 178 525 -bwidth 2190 -bheight 2 -radius 1 -fill [::theme card_outline]
		dui add shape round $page 178 1058 -bwidth 2190 -bheight 2 -radius 1 -fill [::theme card_outline]
		foreach {tag x y size color width} {
			heading 120 105 38 background_text 1820
			bag 120 204 21 muted 2240
			when 178 355 17 muted 1100
			profile 178 425 31 background_text 1150
			rating_title 178 590 21 muted 925
			verdict 178 675 26 accent 945
			rating 178 790 21 background_text 945
			diff_title 1250 590 21 muted 1060
			changes 1250 675 22 background_text 1060
			dial 178 1135 23 accent 1300
			receipt 178 1260 18 background_text 2120
		} {
			dui add dtext $page $x $y -tags recap_$tag -text "" -font_family "Mazzard Medium" -font_size $size \
				-fill [::theme $color] -anchor nw -width $width
		}
		foreach {tag x y right bottom label command} {
			back 1930 62 2420 175 {Back to beans} {dui page load crema_beans}
			older 1440 360 1880 465 {Older shot} {::crema::pages::crema_recap::move 1}
			newer 1930 360 2370 465 {Newer shot} {::crema::pages::crema_recap::move -1}
			more 1250 970 1910 1055 {View all changes} {::crema::pages::crema_recap::show_changes}
			replay 1650 1090 2370 1215 {Brew this shot again} {::crema::pages::crema_recap::replay}
		} {
			set primary [expr {$tag eq "replay"}]
			dui add dbutton $page $x $y $right $bottom -tags recap_$tag -shape round -radius 22 \
				-fill [expr {$primary ? [::theme accent] : [::theme button]}] -label [::crema::tr $label] \
				-label_pos {0.5 0.5} -label_font_size 19 -label_fill [expr {$primary ? [::theme accent_text] : [::theme background_text]}] -command $command
		}
		::crema::pages::add_nav $page beans
	}

	proc show {args} {
		variable rows {}; variable cursor 0; variable bag
		set bag [::crema::pages::crema_beans::selected_bag_key]
		set prev {}
		if {$bag ne ""} {
			lassign $bag source name roaster roast id
			set fields {id answers grinder grinder_setting dose_g target_yield_g brew_temp profile_title brewed_steps}
			set shots [::crema::store::recent 0 $name "" [dict create roaster $roaster roast_date $roast bag_id $id] $fields 1]
			foreach rec [lreverse $shots] {
				set a [::crema::llm::ifdget $rec answers {}]
				set notes {}
				set score [::crema::llm::ifdget $a enjoyment ""]
				if {$score in {1 2 3 4 5}} { lappend notes "$score / 5" }
				foreach {field label} {taste_balance Taste body Body flow_look Flow aftertaste Finish} {
					set value [::crema::llm::ifdget $a $field ""]
					if {$value ni {"" null}} { lappend notes "[::crema::tr $label] · [::crema::tr $value]" }
				}
				set verdict [::crema::llm::ifdget $a comparison_observation ""]
				if {$verdict ne ""} {
					set verdict "[::crema::tr [::crema::llm::ifdget $a comparison_goal ""]] · [::crema::tr $verdict]"
				} elseif {[::crema::llm::ifdget $a comparison_outcome ""] in {better same worse}} {
					set verdict [::crema::tr [dict get {better Better same {About the same} worse Worse} [dict get $a comparison_outcome]]]
				}
				if {$verdict ne "" || [llength $notes]} {
					set changes {}
					if {[::crema::llm::ifdget $a comparison_changes ""] ne ""} {
						set changes [split [string map [list " · " "\n"] [dict get $a comparison_changes]] "\n"]
					} elseif {$prev eq ""} {
						lappend changes [::crema::tr "No earlier shot available for comparison."]
					} else {
						set changes [::crema::store::shot_changes $prev $rec 1]
					}
					if {![llength $changes]} { lappend changes [::crema::tr "No recorded changes since the last shot with this bag"] }
					set dial [::crema::llm::ifdget $rec grinder_setting [::crema::llm::ifdget [::crema::llm::ifdget $rec grinder {}] setting ""]]
					lappend rows [dict create id [dict get $rec id] profile [::crema::llm::ifdget $rec profile_title ""] verdict $verdict \
						notes $notes changes $changes dial $dial]
				}
				set prev $rec
			}
			set rows [lreverse $rows]
		}
		paint
	}

	proc move {delta} {
		variable rows; variable cursor
		set next [expr {$cursor+$delta}]
		if {$next < 0 || $next >= [llength $rows]} return
		set cursor $next
		paint
	}

	proc paint {} {
		variable rows; variable cursor; variable bag; variable full_changes
		set row [lindex $rows $cursor]
		dui item config crema_recap recap_heading -text [::crema::tr "What worked for this bag?"]
		dui item config crema_recap recap_bag -text [join [lsearch -all -inline -not -exact [lrange $bag 1 3] ""] " · "]
		foreach tag {when profile rating_title verdict rating diff_title changes more* older* newer* dial replay* receipt} {
			dui item config crema_recap recap_$tag -state hidden
		}
		if {$row eq ""} {
			dui item config crema_recap recap_profile -state normal -text [::crema::tr "No rated shots for this bag yet."]
			return
		}
		foreach {tag visible} [list older [expr {$cursor+1 < [llength $rows]}] newer [expr {$cursor>0}]] {
			if {$visible} { dui item config crema_recap recap_${tag}* -state normal }
		}
		set full_changes [dict get $row changes]
		set preview [join [lrange $full_changes 0 2] "\n"]
		if {[llength $full_changes]>3 || [string length $preview]>100} {
			if {[string length $preview]>100} { set preview "[string range $preview 0 96]…" }
			dui item config crema_recap recap_more* -state normal
		}
		set info [list when [clock format [dict get $row id] -format {%b %d, %Y · %H:%M}] profile [dict get $row profile] \
			rating_title [::crema::tr "Your rating"] verdict [dict get $row verdict] rating [join [dict get $row notes] "\n"] \
			diff_title [::crema::tr "Changed since the last shot with this bag"] changes $preview dial [::crema::advisor::grinder_instruction [dict get $row dial]]]
		foreach {tag text} $info { dui item config crema_recap recap_$tag -state normal -text $text }
		dui item config crema_recap recap_replay* -state normal
	}

	proc show_changes {} {
		variable full_changes
		tk_messageBox -title [::crema::tr "Changed since the last shot with this bag"] -message [join $full_changes "\n"]
	}

	proc replay {} {
		variable rows; variable cursor; variable bag
		set row [lindex $rows $cursor]
		if {$row eq "" || $bag ne [::crema::pages::crema_beans::selected_bag_key]} return
		set id [dict get $row id]
		set rec [::crema::store::get $id]
		if {![dict exists $rec bean] || [::crema::history::bag_key [dict get $rec bean]] ne $bag} {
			set message [::crema::tr "Shot unavailable"]
		} elseif {[catch {::crema::advisor::replay_shot $id $rec} result]} {
			set message $result
		} else {
			set message "[::crema::tr {Ready for next shot}] · [join $result { · }]"
		}
		dui item config crema_recap recap_receipt -state normal -text $message
	}
}

namespace eval ::crema::pages::crema_reconsider {
	variable data
	array set data {id ""}
	variable selected {}
	variable busy 0
	# key  short-label(on chip)                      full objection sent to the AI
	variable chips {
		slow    "Already ran slow"      "This shot already ran slow, so slowing it further seems wrong to me."
		worse   "Tasted worse that way" "I have tried that direction before and it tasted worse, not better."
		grind   "Different grind"       "I was not on the grind you assumed - re-check the dial I actually used."
		hot     "Hot enough already"    "The brew temperature is already high enough; I do not want to go hotter."
		channel "Maybe channeling"      "The flow looked or felt uneven - could this be channeling rather than grind?"
		lever   "Try another lever"     "I would rather change the ratio or the profile than the grind."
	}

	proc setup {} {
		variable chips
		set page [namespace tail [namespace current]]
		set ::crema_reconsider_freetext ""

		dui add dbutton $page 120 60 620 140 -tags rc_back -fill {} \
			-label [::crema::tr "‹ Shot"] -label_pos {0 0.5} -label_anchor w \
			-label_font_size 17 -label_fill [::theme accent] \
			-command ::crema::pages::crema_reconsider::back

		dui add dtext $page 120 200 -text [::crema::tr "Push back on the advice"] \
			-font_family "Mazzard SemiBold" -font_size 34 \
			-fill [::theme background_text] -anchor w
		dui add dtext $page 120 285 -text "" -tags rc_context -font_size 18 \
			-fill [::theme muted] -anchor nw -width 2320

		dui add dtext $page 120 420 -text "WHY DO YOU DISAGREE?  (tap any, or type below)" \
			-font_family "Mazzard Medium" -font_size 14 -fill [::theme muted] -anchor w

		set row 0; set col 0
		foreach {key short full} $chips {
			set cx [expr {120 + $col * 740}]
			set cy [expr {480 + $row * 130}]
			dui add dbutton $page $cx $cy [expr {$cx + 700}] [expr {$cy + 110}] \
				-tags rc_chip_$key -shape round -radius 20 -fill [::theme button] \
				-label $short -label_pos {0.5 0.5} -label_font_size 19 \
				-label_fill [::theme background_text] \
				-command [list ::crema::pages::crema_reconsider::toggle $key]
			incr col
			if {$col >= 3} { set col 0; incr row }
		}

		dui add dtext $page 120 810 -text "OR TYPE YOUR OWN" \
			-font_family "Mazzard Medium" -font_size 14 -fill [::theme muted] -anchor w
		dui add entry $page 120 860 -canvas_width 2220 -font_size 22 \
			-textvariable ::crema_reconsider_freetext -borderwidth 0 -relief flat \
			-highlightthickness 1 -highlightcolor [::theme accent] \
			-highlightbackground [::theme card_outline] -bg [::theme card_fill] \
			-foreground [::theme background_text] -insertbackground [::theme accent]

		dui add dbutton $page 120 990 820 1120 -tags rc_go -shape round -radius 24 \
			-fill [::theme accent] -label [::crema::tr "Reconsider"] -label_pos {0.5 0.5} \
			-label_font_family "Mazzard SemiBold" -label_font_size 24 \
			-label_fill [::theme accent_text] \
			-command ::crema::pages::crema_reconsider::submit
		dui add dtext $page 120 1200 -text "" -tags rc_status -font_size 17 \
			-fill [::theme muted] -anchor w -width 2200

		::crema::pages::add_nav $page {}
	}

	proc open {id} {
		variable data
		variable selected
		set data(id) $id
		set selected {}
		set ::crema_reconsider_freetext ""
		catch { dui page load crema_reconsider }
	}

	proc show {args} {
		variable busy
		set busy 0
		refresh_chips
		refresh_context
		set page [namespace tail [namespace current]]
		catch { dui item config $page rc_status -text "" }
		catch { dui item config $page rc_go-lbl -text [::crema::tr "Reconsider"] }
	}

	proc back {} {
		variable data
		if {$data(id) ne ""} { ::crema::pages::crema_shot::open $data(id) } \
		else { dui page load crema_dashboard }
	}

	proc toggle {key} {
		variable selected
		if {$key in $selected} {
			set selected [lsearch -all -inline -not -exact $selected $key]
		} else {
			lappend selected $key
		}
		refresh_chips
	}

	proc refresh_chips {} {
		variable selected
		variable chips
		set page [namespace tail [namespace current]]
		foreach {key short full} $chips {
			set on [expr {$key in $selected}]
			catch { dui item config $page rc_chip_${key}-btn \
				-fill [expr {$on ? [::theme accent] : [::theme button]}] }
			catch { dui item config $page rc_chip_${key}-lbl \
				-fill [expr {$on ? [::theme accent_text] : [::theme background_text]}] }
		}
	}

	proc refresh_context {} {
		variable data
		set page [namespace tail [namespace current]]
		set txt "You are disagreeing with the AI's last advice for this shot."
		catch {
			set rec [::crema::store::get $data(id)]
			set sum ""
			catch { set sum [dict get $rec advice screen_summary] }
			if {$sum ne "" && $sum ne "null"} {
				set txt "The AI said:  “$sum”"
			}
		}
		catch { dui item config $page rc_context -text $txt }
	}

	proc reason_text {} {
		variable selected
		variable chips
		set parts {}
		foreach {key short full} $chips {
			if {$key in $selected} { lappend parts $full }
		}
		set ft [string trim [ifexists ::crema_reconsider_freetext ""]]
		if {$ft ne ""} { lappend parts $ft }
		return [join $parts " "]
	}

	proc submit {} {
		variable data
		variable busy
		set page [namespace tail [namespace current]]
		if {$busy} { return }
		set reason [reason_text]
		if {$reason eq ""} {
			catch { dui item config $page rc_status \
				-text "Tap a reason or type why you disagree first." }
			return
		}
		set busy 1
		catch { dui item config $page rc_go-lbl -text [::crema::tr "Re-asking…"] }
		catch { dui item config $page rc_status \
			-text "Re-asking the AI with your feedback… usually 15-60 seconds." }
		catch { update }
		after 200 [list ::crema::advisor::reconsider_stored $data(id) $reason \
			::crema::pages::crema_reconsider::done]
	}

	proc done {outcome payload} {
		variable data
		variable busy
		set busy 0
		set page [namespace tail [namespace current]]
		catch { dui item config $page rc_go-lbl -text [::crema::tr "Reconsider"] }
		if {$outcome eq "ok"} {
			# revised advice is saved on the record - reopen the shot to show it
			::crema::pages::crema_shot::open $data(id)
		} else {
			catch { dui item config $page rc_status \
				-text "Couldn't reconsider: $payload" }
		}
	}
}

# ---------------------------------------------------------------------------
# page registration + home-screen entry button
# ---------------------------------------------------------------------------
proc ::crema::pages::init {} {
	dui page add crema_qa        -namespace ::crema::pages::crema_qa
	dui page add crema_advice    -namespace ::crema::pages::crema_advice
	dui page add crema_daily -namespace ::crema::pages::crema_daily
	dui page add crema_bag_start -namespace ::crema::pages::crema_bag_start
	dui page add crema_recap     -namespace ::crema::pages::crema_recap
	dui page add crema_beans     -namespace ::crema::pages::crema_beans
	dui page add crema_dashboard -namespace ::crema::pages::crema_dashboard
	dui page add crema_shot      -namespace ::crema::pages::crema_shot
	dui page add crema_reconsider -namespace ::crema::pages::crema_reconsider
	::crema::pages::home_init
	::crema::pages::setup_init
}
