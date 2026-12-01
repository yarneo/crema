# Catalog adapted from streamline-js, © 2025–2026 Decent Espresso (GPL-3.0-or-later).
# Crema's own display strings. de1app owns the tablet language preference.
namespace eval ::crema {}
proc ::crema::tr {english} {
    set lang [language]
    if {$lang in {en ""}} { return $english }
    variable translations
    if {![info exists translations]} {
        package require json
        set f [open [file join [skin_directory] ai translations.json] r]
        fconfigure $f -encoding utf-8
        set json [read $f]
        close $f
        set translations [::json::json2dict $json]
    }
    set key [string tolower $english]
    # SDL Tk on Android uses Decent's pre-shaped / reversed RTL columns.
    if {$lang in {he ar} && ($::android || $::undroid) && [dict exists $translations $key ${lang}b]} {
        return [dict get $translations $key ${lang}b]
    }
    if {[dict exists $translations $key $lang]} { return [dict get $translations $key $lang] }
    if {![dict exists $translations $key] && [info exists ::translation($english)]} { return [::translate $english] }
    return $english
}
