package main
import "core:testing"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

accept_open :: proc(h: ^App_Harness, t: ^testing.T, files: []App_Harness_File) -> bool {
	return app_harness_open(h, t, files, SCRATCHPAD_INTERACTION_UPDATE_POLICY, SCRATCHPAD_WAKE_UPDATE_POLICY, check_stale=true)
}
accept_services :: proc(h: ^App_Harness, clipboard: alicorn.Clipboard_Service, windows: alicorn.Hosted_Window_Service) {
	h.app.services.clipboard_text = clipboard
	h.app.services.windows = windows
}
accept_command :: proc(h: ^App_Harness, command: alicorn.Action_ID) {
	application_menu_command(h.app, h.ui.runtime, command)
}
accept_child_windows :: proc(h: ^App_Harness, _: ^alicorn.Runtime, _: ^Accept_Child_Services, windows: alicorn.Hosted_Window_Service) {
	h.app.services.windows = windows
	h.app.floating_window.services.windows = windows
}
Accept_Child_Services :: struct {}
