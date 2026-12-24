package main
import "core:testing"
import alicorn "alicorn:runtime"
import gui "alicorn:ui"

accept_open :: proc(h: ^App_Harness, t: ^testing.T, files: []App_Harness_File) -> bool {
	return app_harness_open(h, t, files, check_stale=true)
}
accept_services :: proc(h: ^App_Harness, clipboard: alicorn.Clipboard_Service, windows: alicorn.Hosted_Window_Service) {
	h.services.clipboard_text = clipboard
	h.services.windows = windows
}
accept_command :: proc(h: ^App_Harness, command: alicorn.Action_ID) {
	application_menu_command(h.app, gui.Application_Context(h.ui.runtime), command)
}
accept_child_windows :: proc(_: ^App_Harness, rt: ^alicorn.Runtime, services: ^Accept_Child_Services, windows: alicorn.Hosted_Window_Service) {
	services.windows = windows
	alicorn.application_services_bind(rt, services)
}
Accept_Child_Services :: alicorn.Application_Host_Services
