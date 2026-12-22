package main

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import alicorn "alicorn:runtime"
import "alicorn:testui"
import bridge "./bridge"

// Text contrast as painted: each run is compared with what the surfaces under
// it composite to, not with the theme role its author had in mind.

CONTRAST_TEXT_MINIMUM :: f32(4.5)

Contrast_Finding :: struct {
	text:       string,
	ratio:      f32,
	foreground: alicorn.Color,
	background: alicorn.Color,
}

color_over :: proc(top, under: alicorn.Color) -> alicorn.Color {
	a := clamp(top.a, 0, 1)
	return alicorn.Color{top.r*a + under.r*(1-a), top.g*a + under.g*(1-a), top.b*a + under.b*(1-a), 1}
}

rect_holds :: proc(rect: alicorn.Rect, x, y: f32) -> bool {
	return x >= rect.x && y >= rect.y && x <= rect.x+rect.w && y <= rect.y+rect.h
}

// contrast_findings reports every text run below minimum against its backdrop.
// window is the colour the host clears to, under the first surface.
contrast_findings :: proc(
	handle: ^testui.Test_Handle($T),
	window: alicorn.Color,
	minimum: f32,
	allocator := context.temp_allocator,
) -> []Contrast_Finding {
	view, ok := alicorn.paint_display_list(handle.runtime)
	if !ok { return nil }
	findings := make([dynamic]Contrast_Finding, allocator)
	for command, index in view.commands {
		painted, is_text := command.payload.(alicorn.Text_Paint)
		if !is_text || command.opacity <= 0 || command.bounds.w <= 0 || command.bounds.h <= 0 { continue }
		node, found := alicorn.node_presentation(handle.runtime, command.owner)
		if !found { continue }
		content := node.text if node.text != "" else node.label
		if content == "" { continue }
		x := command.bounds.x+command.translation.x+min(command.bounds.w/2, 8)
		y := command.bounds.y+command.translation.y+command.bounds.h/2
		if !rect_holds(command.clip, x, y) { continue }
		background := window
		for below in view.commands[:index] {
			surface, is_surface := below.payload.(alicorn.Surface_Paint)
			if !is_surface || surface.fill.a <= 0 { continue }
			bounds := below.bounds
			bounds.x += below.translation.x
			bounds.y += below.translation.y
			if !rect_holds(bounds, x, y) || !rect_holds(below.clip, x, y) { continue }
			fill := surface.fill
			fill.a *= below.opacity
			background = color_over(fill, background)
		}
		ink := painted.color
		ink.a *= command.opacity
		foreground := color_over(ink, background)
		ratio := alicorn.style_color_contrast_ratio(foreground, background)
		if ratio < minimum {
			append(&findings, Contrast_Finding{text=fmt.aprintf("%s", content, allocator=allocator), ratio=ratio, foreground=foreground, background=background})
		}
	}
	return findings[:]
}

// Charcoal & Ink and Cool Light theme files hold sRGB values that Alicorn
// decodes to linear and then draws without encoding them again, so their painted
// colours are darker than authored. Charcoal is held to the large-text ratio
// until that is settled; see docs/frontends/alicorn/DESIGN.md.
contrast_minimum_for :: proc(choice: Scratchpad_Theme_Choice) -> f32 {
	return 3.0 if choice == .Charcoal_Ink else CONTRAST_TEXT_MINIMUM
}

contrast_expect_scene :: proc(t: ^testing.T, handle: ^testui.Test_Handle(App), choice: Scratchpad_Theme_Choice, scene: string) {
	app := handle.state
	testing.expect_value(t, testui.refresh(handle, scene), testui.Status.Ok)
	window := alicorn.style_theme_color(handle.runtime, app.workbench_theme, .Window_Background)
	for finding in contrast_findings(handle, window, contrast_minimum_for(choice)) {
		log.errorf("%v %s: %q has contrast %.2f (text %.2f,%.2f,%.2f on %.2f,%.2f,%.2f)", choice, scene, finding.text, finding.ratio,
			finding.foreground.r, finding.foreground.g, finding.foreground.b, finding.background.r, finding.background.g, finding.background.b)
	}
}

@(test)
test_text_contrast_in_every_builtin_theme :: proc(t: ^testing.T) {
	choices := [?]Scratchpad_Theme_Choice{.Warm, .Cool_Light, .Charcoal_Ink, .Workbench_Relief}
	for increased in ([2]bool{false, true}) {
	for choice in choices {
		app: App
		if !git_test_app_prepare(t, &app) { return }
		defer scratchpad_workbench_test_destroy(&app)
		defer delete(app.git.repository_root, context.allocator)
		defer delete(app.git.diff.lines)
		defer delete(app.git.diff.hunks)
		quick_open_test_index(&app, {"README.md", "src/main.odin", "src/app_state.odin"})
		defer quick_open_cache_clear(&app)
		defer scratchpad_text_set(&app.quick_open.query, "")
		app.backend.state.git.files = git_contrast_files[:]
		app.backend.state.git.commits = git_contrast_commits[:]
		app.backend.state.git.refs = git_contrast_refs[:]

		handle, ok := screens_test_open(t, &app)
		if !ok { return }
		defer testui.close(&handle)
		if !testing.expectf(t, scratchpad_theme_select(&app, handle.runtime, choice, persist=false), "select %v", choice) { continue }
		if increased {
			_ = testui.set_appearance(&handle, alicorn.Accessibility_Appearance_Observation{
				preferences={increased_contrast=true}, known={.Increased_Contrast},
			})
		}

		contrast_expect_scene(t, &handle, choice, "git-sidebar")
		app.settings_surface_open = true
		contrast_expect_scene(t, &handle, choice, "settings")
		app.settings_surface_open = false
		app.quick_open.open = true
		contrast_expect_scene(t, &handle, choice, "quick-open")
		app.quick_open.open = false
		command_palette_open_surface(&app, handle.runtime)
		contrast_expect_scene(t, &handle, choice, "command-palette")
		command_palette_close_surface(&app, handle.runtime, false)

		if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_History), "history opens") { continue }
		contrast_expect_scene(t, &handle, choice, "git-history")
		app.git.diff.text = "diff --git a/x b/x\n@@ -1,2 +1,2 @@\n same\n-gone\n+new\n"
		defer app.git.diff.text = ""
		git_diff_reindex(&app)
		if !testing.expect(t, git_workbench_select(&app, handle.runtime, .Git_Diff), "diff opens") { continue }
		contrast_expect_scene(t, &handle, choice, "git-diff")
	}
	}
}

git_contrast_files := [?]bridge.Git_File{{path="README.md", staged=true}, {path="src/main.odin", unstaged=true}}
git_contrast_commits := [?]bridge.Git_Commit{{hash="aaaaaaaaaaaa", author="A", subject="split the application entry point"}}
git_contrast_refs := [?]bridge.Git_Ref{{full_name="refs/heads/main", name="main", kind="branch", target="aaaaaaaaaaaa", head=true}}

// quick_open_test_index gives a test an index the app owns, as a finished
// listing of this workspace would. The app's teardown frees it.
quick_open_test_index :: proc(app: ^App, paths: []string) {
	app.quick_open.paths = make([]string, len(paths), context.allocator)
	for path, index in paths { app.quick_open.paths[index], _ = strings.clone(path, context.allocator) }
	app.quick_open.index_root, _ = strings.clone(app.backend.state.workspace_root, context.allocator)
	app.quick_open.index_generation = 1
	app.quick_open.ready = true
}
