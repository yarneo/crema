# Crema local shot memory — replaces the Mac server's database when running
# standalone. Each rated shot is one file under the writable homedir. Records
# are stored as Tcl dict strings (a dict is a valid Tcl list, so it round-trips
# through the filesystem without any JSON serializer) and hold everything the
# advisor prompt, dashboard, and detail page need.

namespace eval ::crema::store {
	variable subdir "crema_shots"
	variable taste_goals {sweetness {More sweetness} body {Fuller body} brightness {More brightness} bitterness {Less bitterness}}

	variable goal_questions {
		sweetness  {{How was the sweetness for you?} {Not sweet enough} {Too sweet}}
		body       {{How was the body for you?} {Too light} {Too full}}
		brightness {{How was the brightness for you?} {Not bright enough} {Too bright}}
		bitterness {{How was the bitterness for you?} {Too little bitterness} {Too bitter}}
	}

	proc shot_goal_fit {rec} {
		set rec [evidence $rec]
		if {![dict exists $rec answers comparison_fit] && [dict exists $rec bag_goal_fit] && [dict exists $rec bean name] && [dict exists $rec id]} {
			set older [recent 0 [dict get $rec bean name] [dict get $rec id] [dict get $rec bean] {answers taste_goal}]
			set changed 0
			set previous_fit ""
			foreach shot $older {
				if {[skipped $shot]} {set changed 1; continue}
				set shot [evidence $shot]
				if {$previous_fit eq "" && [shot_goal $shot] eq [shot_goal $rec] && [dict exists $shot answers comparison_fit]} {
					set previous_fit [dict get $shot answers comparison_fit]
				}
			}
			if {$changed} {return $previous_fit}
		}
		foreach path {{answers comparison_fit} bag_goal_fit} {
			if {[dict exists $rec {*}$path] && [dict get $rec {*}$path] in {low right high}} {
				return [dict get $rec {*}$path]
			}
		}
		return ""
	}

	proc shot_goal {rec} {
		variable taste_goals
		foreach path {{answers taste_goal} taste_goal} {
			if {[dict exists $rec {*}$path]} {
				set value [dict get $rec {*}$path]
				if {[dict exists $taste_goals $value]} { return $value }
			}
		}
		return ""
	}

	proc taste_goal_prompt {goal {fit ""}} {
		variable taste_goals
		if {![dict exists $taste_goals $goal]} { return "" }
		set text "Taste goal for this bag: [dict get $taste_goals $goal]. Aim for the barista's preferred level. Their latest explicit taste feedback takes precedence over the original direction."
		variable goal_questions
		lassign [dict get $goal_questions $goal] title low high
		if {$fit in {low right high}} {
			append text " Latest preference feedback: [dict get [list low $low right {Just right} high $high] $fit]."
		}
		if {$fit eq "right"} { append text " The goal is met. Recommend repeating the recipe unless the barista reports another issue. Preserve this taste level." }
		return $text
	}

	proc dir {} {
		set d "[homedir]/$::crema::store::subdir"
		catch { file mkdir $d }
		return $d
	}

	# Build a shot record dict from the live espresso vectors + settings.
	# Called at flow-end (before steam/water can change the vectors).
	proc capture_setup {} {
		set rec [dict create]
		dict set rec bean [dict create \
			name [string trim $::settings(bean_type)] \
			roaster [string trim $::settings(bean_brand)] \
			roast_date $::settings(roast_date) \
			roast_level [ifexists ::settings(bean_roast_level) ""]]
		# New library cards distinguish two physical bags from the very same roast.
		# Untagged legacy cards continue matching their existing shot history.
		if {[info exists ::crema_settings(beans)] && [info exists ::crema_settings(bean_sel)]} {
			set slot [lindex $::crema_settings(beans) $::crema_settings(bean_sel)]
			if {[dict exists $slot bag_id] && [dict get $slot name] eq [dict get $rec bean name] &&
					[dict get $slot roaster] eq [dict get $rec bean roaster] && [dict get $slot roast] eq [dict get $rec bean roast_date]} {
				dict set rec bean bag_id [dict get $slot bag_id]
			}
		}
		dict set rec grinder [dict create \
			model [ifexists ::crema_settings(grinder_name) $::settings(grinder_model)] \
			setting $::settings(grinder_setting)]
		dict set rec grinder_setting $::settings(grinder_setting)
		dict set rec dose_g $::settings(grinder_dose_weight)
		catch { dict set rec target_yield_g $::settings(final_desired_shot_weight) }
		# pick a REAL profile title, never the literal "Saved" that save_profile
		# transiently leaves in ::settings(profile) right after an AI profile
		# creation (else the shot - and the advisor prompt - would say Profile 'Saved')
		set ptitle ""
		foreach __c [list [ifexists ::settings(profile_title) ""] [ifexists ::settings(profile) ""]] {
			if {$__c ne "" && $__c ne "Saved"} { set ptitle $__c; break }
		}
		dict set rec profile_title $ptitle
		# the real brew temperature (profile target) - the basket_temp curve is a
		# metal-sensor reading that runs much cooler and must NOT be read as brew temp
		dict set rec brew_temp [ifexists ::settings(espresso_temperature) ""]

		# The profile's STEP NAMES, in order. Stored so a shot's graph can be
		# banded and labelled after the fact - "wet | bloom | rise | hold |
		# decline" - which is what turns a curve from a squiggle into something
		# you can read. Names only: the boundaries are recovered from the goal
		# curves, which are already captured below, so this stays small.
		set pnames {}
		catch {
			foreach step [ifexists ::settings(advanced_shot) {}] {
				set nm ""
				catch { set nm [dict get $step name] }
				lappend pnames $nm
			}
		}
		dict set rec profile_steps $pnames
		set type [ifexists ::settings(settings_profile_type)]
		if {$type in {settings_2c settings_2c2}} {
			dict set rec brewed_steps [ifexists ::settings(advanced_shot) {}]
			if {[info exists ::settings(final_desired_shot_weight_advanced)]} {
				dict set rec target_yield_g $::settings(final_desired_shot_weight_advanced)
			}
		} elseif {$type in {settings_2a settings_2b}} {
			set convert [expr {$type eq "settings_2a" ? "pressure_to_advanced_list" : "flow_to_advanced_list"}]
			catch { dict set rec brewed_steps [dict get [::profile::${convert}] advanced_shot] }
		}

		set profile [dict remove [::profile::settings_to_advanced_list] profile_filename read_only_backup]
		dict set profile profile_title $ptitle
		dict set rec brewed_profile $profile
		return $rec
	}

	proc capture {{setup {}}} {
		if {$setup eq ""} { set setup [capture_setup] }
		set rec $setup
		dict set rec id [clock seconds]
		dict set rec created_at [clock format [clock seconds] -format "%Y-%m-%dT%H:%M:%S"]
		# curves from the BLT vectors. pressure_goal/flow_goal are the profile's
		# INTENDED curves - capturing them lets the advisor read intended-vs-actual
		# (did the machine hit the profile?) instead of guessing the profile shape.
		foreach {key vec} {elapsed espresso_elapsed pressure espresso_pressure \
				flow espresso_flow weight_flow espresso_flow_weight \
				pressure_goal espresso_pressure_goal flow_goal espresso_flow_goal \
				basket_temp espresso_temperature_basket \
				in_cup espresso_weight} {
			set vals {}
			catch { set vals [$vec range 0 end] }
			dict set rec $key $vals
		}
		# final yield (grams) - PROVISIONAL at flow-end; the settled drink_weight
		# overrides this at rating time (advisor::settled_final_yield). Mirror how
		# de1app captures the shot "out" (shot.tcl): the scale weight, falling back
		# to pour_volume ONLY when there is no scale reading. Here at flow-end the
		# best THIS-shot value is the live cumulative scale vector `espresso_weight`
		# (fed from ::de1(scale_weight)); ::settings(drink_weight) may still hold the
		# PREVIOUS shot until after_flow_complete fires, so we don't read it yet.
		#   NO cross-check band. The old code read a non-existent vector
		#   (`espresso_weight_raw`) so EVERY shot silently fell back to pour_volume -
		#   a mL VOLUME estimate that balloons on gushers (the 60.9g the barista
		#   saw) - and a later band even downgraded good scale weights to it. Gone.
		set fy ""
		catch {
			set wv [lindex [espresso_weight range end end] 0]
			if {[string is double -strict $wv] && $wv > 0.3 && $wv < 500} { set fy $wv }
		}
		if {$fy eq ""} { set fy [ifexists ::de1(pour_volume) ""] }
		# round - pour_volume comes as a long raw float (e.g. 37.50043202304)
		if {[string is double -strict $fy]} { set fy [format %.1f $fy] }
		dict set rec final_yield_g $fy
		set dur ""
		catch { set dur [lindex [dict get $rec elapsed] end] }
		dict set rec duration_s $dur
		set bag [dict get $rec bean]
		if {[dict get $bag name] ne ""} {
			set prior [lindex [recent 1 [dict get $bag name] [dict get $rec id] $bag {} 1] 0]
			set goal [shot_goal $prior]
			if {$goal ne ""} {
				dict set rec taste_goal $goal
				set fit [shot_goal_fit $prior]
				if {$fit ne ""} { dict set rec bag_goal_fit $fit }
			}
		}
		return $rec
	}

	# Only compare fields that were recorded for both cups. Older records can
	# still contribute their recipe even when they have no profile snapshot.
	proc changed_value {label a b {unit ""}} {
		if {$a eq "" || $b eq "" || $a eq $b} { return {} }
		if {[string is double -strict $a] && [string is double -strict $b]} {
			if {$a == $b} { return {} }
			set a [format %g $a]
			set b [format %g $b]
		}
		return "$label $a$unit → $b$unit"
	}

	proc shot_changes {old now {across_profiles 0}} {
		set changes {}
		foreach {key label unit} {grinder_setting Grind {} dose_g Dose { g} target_yield_g {Target yield} { g} brew_temp Temperature { °C} profile_title Profile {}} {
			if {$key eq "grinder_setting" && [dict exists $old grinder model] && [dict exists $now grinder model]} {
				set grinder [changed_value [::crema::tr Grinder] [dict get $old grinder model] [dict get $now grinder model]]
				if {$grinder ne ""} { lappend changes $grinder; continue }
			}
			if {![dict exists $old $key] || ![dict exists $now $key]} continue
			set line [changed_value [::crema::tr $label] [dict get $old $key] [dict get $now $key] $unit]
			if {$line ne ""} { lappend changes $line }
		}
		if {![dict exists $old brewed_steps] || ![dict exists $now brewed_steps]} { return $changes }
		set same [expr {$across_profiles || [dict get $old profile_title] eq [dict get $now profile_title]}]
		set oldsteps [dict get $old brewed_steps]
		set steps [dict get $now brewed_steps]
		set oldnames {}; set names {}; set by_name {}
		foreach step $oldsteps {
			if {![dict exists $step name]} continue
			set name [dict get $step name]
			lappend oldnames $name
			dict lappend by_name $name $step
		}
		foreach step $steps {
			if {[dict exists $step name]} { lappend names [dict get $step name] }
		}
		if {$same && $oldnames ne $names} {
			set from [expr {[llength $oldnames] ? [join $oldnames " / "] : "—"}]
			set to [expr {[llength $names] ? [join $names " / "] : "—"}]
			lappend changes [changed_value [::crema::tr "Profile steps"] $from $to]
		}
		foreach b $steps {
			if {![dict exists $b name] || ![dict exists $b pump]} continue
			set name [dict get $b name]
			if {![dict exists $by_name $name]} continue
			set matches [dict get $by_name $name]
			set a [lindex $matches 0]
			dict set by_name $name [lrange $matches 1 end]
			if {![dict exists $a pump]} continue
			foreach {key label unit} {pump Pump {} flow {Flow target} { mL/s} pressure {Pressure target} { bar}
				temperature {Step temperature} { °C} seconds {Step duration} { s} weight {Stop weight} { g}
				volume {Stop volume} { mL} transition Transition {} sensor Sensor {} exit_if {Exit enabled} {} exit_type {Step exit} {}
				exit_flow_under {Exit below} { mL/s} exit_flow_over {Exit above} { mL/s} exit_pressure_under {Exit below} { bar} exit_pressure_over {Exit above} { bar}
				max_flow_or_pressure {Pressure ceiling} {} max_flow_or_pressure_range {Limit range} {}} {
				if {$key eq "max_flow_or_pressure"} {
					if {[dict get $a pump] ne [dict get $b pump]} continue
					if {[dict get $b pump] eq "pressure"} { set label "Flow limit"; set unit " mL/s" } else { set unit " bar" }
					if {!$same && $label ne "Pressure ceiling"} continue
					set av 0; set bv 0
					if {[dict exists $a $key]} { set av [dict get $a $key] }
					if {[dict exists $b $key]} { set bv [dict get $b $key] }
					if {$av == $bv} continue
					set av [expr {$av > 0 ? "[format %g $av]$unit" : [::crema::tr Off]}]
					set bv [expr {$bv > 0 ? "[format %g $bv]$unit" : [::crema::tr Off]}]
					set unit ""
				} else {
					if {!$same || ![dict exists $a $key] || ![dict exists $b $key]} continue
					if {$key in {flow pressure} && ($key ne [dict get $a pump] || $key ne [dict get $b pump])} continue
					if {$key eq "max_flow_or_pressure_range" && (![dict exists $a max_flow_or_pressure] || ![dict exists $b max_flow_or_pressure] || [dict get $a max_flow_or_pressure] == 0 || [dict get $b max_flow_or_pressure] == 0)} continue
					if {[string match exit_* $key] && $key ne "exit_if"} {
						if {![dict exists $a exit_if] || ![dict get $a exit_if] || ![dict exists $b exit_if] || ![dict get $b exit_if]} continue
						if {$key ne "exit_type" && ($key ne "exit_[dict get $a exit_type]" || $key ne "exit_[dict get $b exit_type]")} continue
					}
					set av [dict get $a $key]; set bv [dict get $b $key]
				}
				set line [changed_value "[::crema::tr $label] ($name)" $av $bv $unit]
				if {$line ne ""} { lappend changes $line }
			}
		}
		return $changes
	}

	proc file_for {id} { return "[dir]/${id}.shot" }

	proc delete {id} { catch { file delete [file_for $id] } }

	proc save {rec} {
		set id [dict get $rec id]
		if {[catch { write_file [file_for $id] $rec } err] || !$err} {
			msg -ERROR "crema-store: save failed: $err"
			return 0
		}
		return 1
	}

	# Merge a rating into a shot already on disk. A shot could only be rated in
	# the moments after pulling it, so any shot you walked away from stayed
	# unscored - and an unscored shot is invisible to the dial-in trail and
	# teaches the advisor nothing.
	proc rate {id answers} {
		set rec [get $id]
		if {![llength $rec]} { return 0 }
		set before [llength [dict keys $rec]]
		set merged [dict create]
		catch { set merged [dict get $rec answers] }
		foreach {k v} $answers {
			if {$v eq "" || $v eq "null"} { continue }
			dict set merged $k $v
		}
		dict set rec answers $merged
		# never write back a record that lost fields - the file holds the curves
		if {[llength [dict keys $rec]] < $before} {
			msg -ERROR "crema-store: refusing to rate $id, record shrank"
			return 0
		}
		return [save $rec]
	}

	proc load_one {fn} {
		set rec [dict create]
		# decode as UTF-8 (records hold chars like ° from the advice text);
		# read_binary_file returns raw bytes, so ° would render as "Â°" otherwise
		catch { set rec [encoding convertfrom utf-8 [read_binary_file $fn]] }
		return $rec
	}

	proc get {id} { return [load_one [file_for $id]] }

	# newest-first list of records, optionally filtered by bean name
	proc skipped {rec} {
		return [expr {[dict exists $rec answers skip_dial_in] && [dict get $rec answers skip_dial_in] eq "1"}]
	}

	# A later verdict can refer to a cup that has since been skipped. Preserve the
	# original entry in history, but omit that comparison from future advice.
	proc evidence {rec} {
		if {[dict exists $rec answers comparison_previous_id]} {
			set prior [dict get $rec answers comparison_previous_id]
			if {[string is integer -strict $prior] && [skipped [get $prior]]} {
				foreach key [dict keys [dict get $rec answers] comparison_*] {dict unset rec answers $key}
				dict unset rec bag_goal_fit
			}
		}
		return $rec
	}

	proc recent {limit {bean ""} {before ""} {bag {}} {fields {}} {dial_in 0}} {
		set files {}
		catch { set files [glob -nocomplain "[dir]/*.shot"] }
		# filename is <clock>.shot -> numeric sort desc
		set ids {}
		foreach f $files {
			set b [file rootname [file tail $f]]
			if {[string is integer -strict $b]} { lappend ids $b }
		}
		set ids [lsort -integer -decreasing $ids]
		set out {}
		foreach id $ids {
			if {$before ne "" && $id >= $before} continue
			set rec [get $id]
			if {![dict size $rec]} { continue }
			if {$bean ne ""} {
				set bn ""
				catch { set bn [dict get $rec bean name] }
				if {$bn ne $bean} { continue }
			}
			if {$bag ne ""} {
				set match 1
				foreach key {roaster roast_date bag_id} {
					set old ""; catch {set old [dict get $rec bean $key]}
					set cur ""; catch {set cur [dict get $bag $key]}
					if {$cur ne $old} {set match 0; break}
				}
				if {!$match} continue
			}
			if {$dial_in} {
				if {[skipped $rec]} continue
				set rec [evidence $rec]
			}
			if {[llength $fields]} {
				set selected {}
				foreach field $fields {
					if {[dict exists $rec $field]} { dict set selected $field [dict get $rec $field] }
				}
				set rec $selected
			}
			lappend out $rec
			if {$limit > 0 && [llength $out] >= $limit} { break }
		}
		return $out
	}

	proc count {} {
		set files {}
		catch { set files [glob -nocomplain "[dir]/*.shot"] }
		return [llength $files]
	}
}
