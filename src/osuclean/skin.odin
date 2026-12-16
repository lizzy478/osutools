package osuclean

import "core:os"
import "core:strings"

// Skin elements osu!stable takes from a beatmap folder ("beatmap skins"),
// from the osu! wiki skinning pages: elements marked as beatmap skinnable,
// plus the ones the wiki lists as conditional or unclear. Elements stable
// never reads from a beatmap (menus, ranking screen, mania keys, ...) are
// not listed: in a beatmap folder they are junk.
//
// Names are lower case, without extension, "@2x" and animation frame
// suffix ("-0", "-1", ...): hit300-3@2x.png matches "hit300".
@(private, rodata)
SKIN_IMAGES := [?]string {
	// osu!
	"approachcircle", "hitcircle", "hitcircleoverlay", "hitcircleselect", "followpoint", "lighting",
	"sliderstartcircle", "sliderstartcircleoverlay", "sliderendcircle", "sliderendcircleoverlay",
	"reversearrow", "sliderfollowcircle", "sliderb", "sliderb-nd", "sliderb-spec",
	"sliderpoint10", "sliderpoint30", "sliderscorepoint",
	"spinner-background", "spinner-circle", "spinner-metre", "spinner-osu", "spinner-glow",
	"spinner-bottom", "spinner-top", "spinner-middle", "spinner-middle2", "spinner-approachcircle",
	"spinner-rpm", "spinner-clear", "spinner-spin", "spinner-warning",
	"particle50", "particle100", "particle300", "comboburst", "default",
	// interface during gameplay
	"cursor", "cursormiddle", "cursor-smoke", "cursortrail", "cursor-ripple",
	"play-skip", "play-unranked", "play-warningarrow", "arrow-pause", "arrow-warning",
	"multi-skipped", "section-fail", "section-pass",
	"count1", "count2", "count3", "go", "ready",
	"hit0", "hit50", "hit100", "hit100k", "hit300", "hit300g", "hit300k",
	"inputoverlay-background", "inputoverlay-key",
	"pause-overlay", "fail-background", "pause-back", "pause-continue", "pause-retry",
	"scorebar-bg", "scorebar-colour", "scorebar-ki", "scorebar-kidanger", "scorebar-kidanger2", "scorebar-marker",
	"score", "score-comma", "score-dot", "score-percent", "score-x", "score-pp",
	"scoreentry", "scoreentry-comma", "scoreentry-dot", "scoreentry-percent", "scoreentry-x",
	"ranking-xh-small", "ranking-x-small", "ranking-sh-small", "ranking-s-small",
	"ranking-a-small", "ranking-b-small", "ranking-c-small", "ranking-d-small",
	"menu-button-background", "selection-tab", "star2",
	// osu!taiko
	"taiko-hit0", "taiko-hit100", "taiko-hit100k", "taiko-hit300", "taiko-hit300k",
	"taikobigcircle", "taikobigcircleoverlay", "taikohitcircle", "taikohitcircleoverlay", "taiko-glow",
	"taiko-slider", "taiko-flower-group", "taiko-bar-left", "taiko-bar-right", "taiko-bar-right-glow",
	"taiko-drum-inner", "taiko-drum-outer", "taiko-roll-middle", "taiko-roll-end",
	// osu!catch
	"fruit-catcher-idle", "fruit-catcher-fail", "fruit-catcher-kiai", "fruit-ryuuta", "comboburst-fruits",
	"fruit-pear", "fruit-pear-overlay", "fruit-grapes", "fruit-grapes-overlay",
	"fruit-apple", "fruit-apple-overlay", "fruit-orange", "fruit-orange-overlay",
	"fruit-bananas", "fruit-bananas-overlay", "fruit-drop", "fruit-drop-overlay",
	// osu!mania
	"mania-hit0", "mania-hit50", "mania-hit100", "mania-hit200", "mania-hit300", "mania-hit300g",
	"comboburst-mania", "mania-stage-bottom",
}

// Gameplay sounds (countdown, playfield, spinner). Hitsound samples
// (soft-hitclap, ...) are separate, see is_hitsound_name.
@(private, rodata)
SKIN_SOUNDS := [?]string {
	"count", "count1s", "count2s", "count3s", "gos", "readys",
	"comboburst", "combobreak", "failsound", "sectionpass", "sectionfail",
	"spinnerspin", "spinnerbonus", "applause", "pause-loop",
}

// True for a beatmap skin override like `hitcircle@2x.png`,
// `fruit-catcher-idle-3.png` or `combobreak.wav`. Only files directly in the
// beatmap folder count: osu! doesn't look into subfolders for them.
is_skin_element :: proc(rel: string) -> bool {
	if strings.contains_any(rel, "\\/") {
		return false
	}
	name := strings.to_lower(rel, context.temp_allocator)
	ext := os.ext(name)
	name = name[:len(name) - len(ext)]
	name = strings.trim_suffix(name, "@2x")

	list: []string
	switch ext {
	case ".png", ".jpg", ".jpeg":
		list = SKIN_IMAGES[:]
		// animation frames without dash: sliderb0, pippidonidle3
		for prefix in ([]string{"sliderb", "pippidonclear", "pippidonfail", "pippidonidle", "pippidonkiai"}) {
			if strings.has_prefix(name, prefix) && is_digits(name[len(prefix):]) {
				return true
			}
		}
		if strings.has_prefix(name, "selection-mod-") {
			return true
		}
	case ".wav", ".ogg", ".mp3":
		list = SKIN_SOUNDS[:]
	case:
		return false
	}
	if contains(list, name) {
		return true
	}
	// strip an animation frame / digit suffix: hit300-3, default-7, comboburst-2
	if dash := strings.last_index_byte(name, '-'); dash > 0 && is_digits(name[dash + 1:]) {
		return contains(list, name[:dash])
	}
	return false
}

@(private = "file")
contains :: proc(list: []string, name: string) -> bool {
	for s in list {
		if s == name {
			return true
		}
	}
	return false
}

@(private = "file")
is_digits :: proc(s: string) -> bool {
	if s == "" {
		return false
	}
	for ch in s {
		if ch < '0' || ch > '9' {
			return false
		}
	}
	return true
}
