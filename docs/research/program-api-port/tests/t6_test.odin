package main
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
@(test)
accept_t6_workspace_file_count :: proc(t: ^testing.T) {
	sync.mutex_lock(&backend_integration_test_mutex)
	defer sync.mutex_unlock(&backend_integration_test_mutex)
	h: App_Harness
	defer app_harness_close(&h)
	if !accept_open(&h, t, {{"a.txt", "a\n"}, {"b.txt", "b\n"}, {"c.txt", "c\n"}}) { return }
	_ = os.make_directory(fmt.tprintf("%s/sub", h.workspace))
	_ = os.make_directory(fmt.tprintf("%s/.git", h.workspace))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.git/config", h.workspace), "x")
	if !app_harness_open_file(&h, "a.txt") { return }
	app_harness_settle(&h, "count")
	accept_shows(&h, "3 files")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/sub/d.txt", h.workspace), "d")
	accept_command(&h, action_id_for(ACTION_WORKSPACE_REFRESH))
	app_harness_describe(&h)
	app_harness_settle(&h, "recount")
	accept_shows(&h, "4 files")
	app_harness_expect_idle(&h, "after counting")
	// Closing while a count runs must join the worker.
	accept_command(&h, action_id_for(ACTION_WORKSPACE_REFRESH))
}
