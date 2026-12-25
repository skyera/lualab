# Compiler and flags
CXX = g++
LUAJIT_DIR = LuaJIT
LUAJIT_INC = $(LUAJIT_DIR)/src
LUAJIT_LIB = $(LUAJIT_DIR)/src/libluajit.a

CXXFLAGS = -Wall -O2 -std=c++11 -ILuaBridge/Source/LuaBridge \
    -ILuaBridge/Source -I$(LUAJIT_INC)

# Files to compile
SRC = embed_luabridge_demo.cpp embed_custom_userdata.cpp \
    embed_stack_api.cpp embed_repl_simple.cpp

# Output binaries
BIN1 = demo_luabridge
BIN2 = demo_custom_userdata
BIN3 = demo_stack_api
BIN4 = demo_repl

# Linking libraries (LuaJIT, libdl, libreadline)
LIBS = $(LUAJIT_LIB) -ldl -lreadline

.PHONY: all clean clean-all test check lint lint-all

# Targets
all: $(LUAJIT_LIB) $(BIN1) $(BIN2) $(BIN3) $(BIN4)

test: $(LUAJIT_LIB)
	$(LUAJIT_DIR)/src/luajit test_ffi_duplicates.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_duplicates_tui.lua
	$(LUAJIT_DIR)/src/luajit test_gallery_portrait.lua
	$(LUAJIT_DIR)/src/luajit test_pix.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_3d_viewer.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_fractal_explorer.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_image_filter_studio.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_system_info.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_verlet_cloth.lua
	$(LUAJIT_DIR)/src/luajit test_ffi_dict.lua
	luajit test_lan_dashboard.lua
	-$(LUAJIT_DIR)/src/luajit test_ffi_suite.lua

# Self-contained Python suites (terminal/PTY, deploy, local servers).
# test_battery_pty.py is not listed: test_battery_cli.sh runs it.
LUAJIT ?= luajit
PY_SUITES = test_hwinfo_tui_pty.py test_termkit_pty.py test_luatop_pty.py \
    test_deploy_dependencies.py test_deploy_mdview.py \
    test_ffi_duplicates_tui_pty.py test_mdview_pty.py test_lazygit_lite.py \
    test_lan_dashboard_scan.py test_landrop_web_http.py \
    test_luadbg_tui_pty.py test_cutline_server.py test_wrap_lua.py \
    gitglance/test_server.py test_mdview_browser.py test_luvit_web.py \
    test_web_shell_safety.py \
    wiki_web/tests/test_linux_http.py

SHELL_SUITES = test_battery_cli.sh

# Suites that need the Luvit runtime.
LUVIT_SUITES = notes_app/test_net_util.lua notes_app/test_notes_store.lua \
    pixel_live/test_pixel_live.lua ssh_term/test_ssh_term.lua \
    sysmon_live/test_server.lua

# Suites that need Node.js.
NODE_SUITES = dictionary_web/tests/test_curl_windows.js \
    dictionary_web/tests/test_http.js dictionary_web/tests/test_theme.js \
    dictionary_web/tests/test_ui.js notes_app/test_notes_util.mjs \
    sysmon_live/test_format.mjs sysmon_live/test_summary.mjs \
    sysmon_live/test_theme.mjs test_lan_dashboard_ui.js \
    test_landrop_web_ui.js wiki_web/tests/test_http.js \
    wiki_web/tests/test_theme.js wiki_web/tests/test_ui.js

# Run each file of $(2) with command $(1), adding failures to $$failed.
define run_suites
	for suite in $(2); do \
		echo "=== $$suite"; \
		$(1) $$suite || failed="$$failed $$suite"; \
	done;
endef

# Not run by `make check`: Windows-only suites; test_yt.lua and test_yt_web.lua
# (internet); test_codefind_web.lua (needs a search index); test_browser.js
# (needs Playwright). test_linux_http.py runs wiki_web's test_dictionary.lua.

# Run the Lua suites (run_all_tests.lua) and the suites above; keep going after
# a failure and exit non-zero if anything failed. A missing luvit or node counts
# as a failure. Uses `luajit` from PATH (LUAJIT=... to override).
check:
	@failed=""; \
	$(LUAJIT) run_all_tests.lua || failed="$$failed run_all_tests.lua"; \
	$(call run_suites,python3,$(PY_SUITES)) \
	$(call run_suites,bash,$(SHELL_SUITES)) \
	$(call run_suites,luvit,$(LUVIT_SUITES)) \
	$(call run_suites,node,$(NODE_SUITES)) \
	echo; \
	if [ -n "$$failed" ]; then echo "FAILED:$$failed"; exit 1; fi; \
	echo "ALL SUITES PASSED"

$(LUAJIT_LIB):
	$(MAKE) -C $(LUAJIT_DIR)

$(BIN1): embed_luabridge_demo.cpp $(LUAJIT_LIB)
	$(CXX) $(CXXFLAGS) -o $@ $< $(LIBS)

$(BIN2): embed_custom_userdata.cpp $(LUAJIT_LIB)
	$(CXX) $(CXXFLAGS) -o $@ $< $(LIBS)

$(BIN3): embed_stack_api.cpp $(LUAJIT_LIB)
	$(CXX) $(CXXFLAGS) -o $@ $< $(LIBS)

$(BIN4): embed_repl_simple.cpp $(LUAJIT_LIB)
	$(CXX) $(CXXFLAGS) -o $@ $< $(LIBS)

# Clean up
clean:
	rm -f $(BIN1) $(BIN2) $(BIN3) $(BIN4) *.o

clean-all: clean
	$(MAKE) -C $(LUAJIT_DIR) clean

# Fail if an added or modified Lua file gained luacheck warnings (.luacheckrc).
lint:
	sh lint_changed.sh

# Report every luacheck warning in the repo, including legacy code.
lint-all:
	luacheck .
