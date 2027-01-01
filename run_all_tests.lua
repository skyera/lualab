#!/usr/bin/env luajit
--[[
    run_all_tests.lua
    Unified test suite runner for the repository.
    Discovers and executes all test suites, aggregating results and exit codes.
]]

local test_suites = {
    {
        file = "tests/test_ffi_duplicates.lua",
        description = "FFI read-only duplicate-file finder"
    },
    {
        file = "tests/test_ffi_duplicates_tui.lua",
        description = "Duplicate finder TUI rendering and input"
    },
    {
        file = "tests/test_ffi_suite.lua",
        description = "LuaJIT FFI Structs & C Binding Suite"
    },
    {
        file = "tests/test_gallery_portrait.lua",
        description = "Procedural Portrait Gallery & HTML Exporter"
    },
    {
        file = "tests/test_ffi_log_explorer.lua",
        description = "Windows/Linux Log Explorer Suite"
    },
    {
        file = "tests/test_pix.lua",
        description = "pix — Terminal Gallery Image Viewer"
    },
    {
        file = "tests/test_pix_video_viewport.lua",
        description = "pix — Video viewport transition rendering"
    },
    {
        file = "tests/test_ffi_3d_viewer.lua",
        description = "FFI 3D Wireframe/Lambertian Software Renderer"
    },
    {
        file = "tests/test_ffi_fractal_explorer.lua",
        description = "FFI Multi-Fractal Interactive Renderer"
    },
    {
        file = "tests/test_ffi_image_filter_studio.lua",
        description = "FFI Image Filter & Convolution Studio"
    },
    {
        file = "tests/test_todo_tui.lua",
        description = "LuaJIT FFI Todo TUI Application Suite"
    },
    {
        file = "tests/test_ffi_system_info.lua",
        description = "FFI System Diagnostics & Hardware Suite"
    },
    {
        file = "tests/test_ffi_tetris.lua",
        description = "LuaJIT FFI Tetris Suite"
    },
    {
        file = "tests/test_ffi_chinese_chess.lua",
        description = "LuaJIT FFI Chinese Chess (Xiangqi) Engine & Rules Suite"
    },
    {
        file = "tests/test_ffi_chip8.lua",
        description = "LuaJIT FFI Retro Chip-8 CPU Emulator & VM Suite"
    },
    {
        file = "tests/test_ffi_falling_sand.lua",
        description = "LuaJIT FFI Falling Sand & Cellular Physics Suite"
    },
    {
        file = "tests/test_ffi_verlet_cloth.lua",
        description = "LuaJIT FFI Verlet Cloth & Rope Physics Suite"
    },
    {
        file = "tests/test_ffi_demoscene_studio.lua",
        description = "LuaJIT FFI 1990s Demoscene Effects Studio Suite"
    },
    {
        file = "tests/test_ffi_wolf3d_raycaster.lua",
        description = "LuaJIT FFI 1990s Wolfenstein 3D Raycasting Engine Suite"
    },
    {
        file = "tests/test_ffi_game_2048.lua",
        description = "LuaJIT FFI 2048 Sliding Puzzle & Expectimax AI Suite"
    },
    {
        file = "tests/test_ffi_asteroids.lua",
        description = "LuaJIT FFI Terminal Asteroids Suite"
    },
    {
        file = "tests/test_ffi_breakout.lua",
        description = "LuaJIT FFI Breakout Terminal Arcade Suite"
    },
    {
        file = "tests/test_ffi_racer.lua",
        description = "LuaJIT FFI Turbo Circuit Top-Down ASCII Racing Suite"
    },
    {
        file = "tests/test_ffi_image_defect_detector.lua",
        description = "LuaJIT FFI Optical Defect Inspection & Image Diff Suite"
    },
    {
        file = "tests/test_ffi_wafer_d2d_inspector.lua",
        description =
            "Semiconductor 300mm Wafer Die-to-Die (D2D) Inspector Suite"
    },
    {
        file = "tests/test_luatop.lua",
        description =
            "luatop — LuaJIT FFI Real-Time System & Hardware Monitor Suite"
    },
    {
        file = "tests/test_luatop_screens.lua",
        description = "luatop — Recorded Screens for Scripted Keys Suite"
    },
    {
        file = "tests/test_luatop_windows.lua",
        description = "luatop — Simulated Windows Process Reader Suite"
    },
    {
        file = "tests/test_hwinfo_tui.lua",
        description = "hwinfo_tui — Tabbed Hardware Inventory TUI Suite"
    },
    {
        file = "tests/test_termkit.lua",
        description = "termkit — Shared POSIX Terminal Toolkit Suite"
    },
    {
        file = "tests/test_weblite.lua",
        description = "weblite — Vim-Driven Terminal Web Browser Suite"
    },
    {
        file = "tests/test_lumina.lua",
        description = "lumina — Miller Columns File Manager Suite"
    },
    {
        file = "tests/test_lumina_regressions.lua",
        description = "lumina — File Safety and Key Handling Regressions"
    },
    {
        file = "tests/test_mdview.lua",
        description = "mdview — Terminal Markdown Viewer & Image Suite"
    },
    {
        file = "tests/test_mdview_gui.lua",
        description = "mdview — Win32 GUI Tree and Renderer Suite"
    },
    {
        file = "tests/test_ffi_thumbnailer.lua",
        description = "ffi_thumbnailer — TUI Image Thumbnail Browser Suite"
    },
    {
        file = "tests/test_ffi_midi_keyboard.lua",
        description = "ffi_midi_keyboard — Real-time Synthesizer & Piano Suite"
    },
    {
        file = "tests/test_ffi_elf_inspector.lua",
        description =
            "ffi_elf_inspector — Linux ELF Binary Analyzer & Symbol Disassembler Suite"
    },
    {
        file = "tests/test_ffi_binscope.lua",
        description = "ffi_binscope — Unknown-Binary Structure Explorer Suite"
    },
    {
        file = "tests/test_ffi_ssh_tunnel.lua",
        description = "ffi_ssh_tunnel — SSH Tunnel & ProxyJump Manager Suite"
    },
    {
        file = "tests/test_codefind.lua",
        description =
            "codefind — Local Code & Document Full-Text Search Engine Suite"
    },
    {
        file = "tests/test_ffi_dict.lua",
        description =
            "ffi_dict — Offline Vocabulary Trainer & SM-2 Dictionary Suite"
    },
    {
        file = "tests/test_person.lua",
        description =
            "person — Metatable OOP Class, Validation & Inheritance Suite"
    },
    {
        file = "tests/test_ffi_enigma.lua",
        description =
            "ffi_enigma — WWII Enigma Cipher Machine & Rotor Stepping Suite"
    },
    {
        file = "tests/test_lan_dashboard.lua",
        description =
            "lan_dashboard — High-Performance LAN Device Radar & Web Dashboard Suite"
    },
    {
        file = "tests/test_lan_inventory.lua",
        description = "LAN inventory persistence and scan merging"
    },
    {
        file = "tests/test_lan_inventory_features.lua",
        description = "LAN change timeline, trust, and tags"
    },
    {
        file = "tests/test_lan_ports.lua",
        description = "Complete TCP port range parsing"
    },
    {
        file = "tests/test_lan_scan_job.lua",
        description = "LAN background scan worker lifecycle"
    },
    {
        file = "tests/test_imgproc.lua",
        description = "imgproc - PPM gradient writer and error paths"
    },
    {
        file = "tests/test_luadbg.lua",
        description = "luadbg - debugger wrapper"
    },
    {
        file = "tests/test_luadbg_tui.lua",
        description = "luadbg --tui rendering"
    },
    { file = "tests/test_oop_todo.lua", description = "oop_todo index lookup" },
    { file = "tests/test_lua_highlight.lua", description = "Lua syntax spans" },
    {
        file = "sysmon_live/test_probe.lua",
        description = "sysmon_live probe parsers and sampler",
    },
    {
        file = "sysmon_live/test_facts.lua",
        description = "sysmon_live fastfetch-style system facts",
    },
    {
        file = "feeds/test_text.lua",
        description = "feeds dates, encodings and URLs",
    },
    {
        file = "feeds/test_parser.lua",
        description = "feeds RSS and Atom parser",
    },
    {
        file = "feeds/test_opml.lua",
        description = "feeds OPML lists",
    },
    {
        file = "feeds/test_store.lua",
        description = "feeds article store and refresh queue",
    },
    {
        file = "feeds/test_proxy.lua",
        description = "feeds proxy from Windows settings",
    },
    {
        file = "gitglance/test_status.lua",
        description = "gitglance git status and log parser",
    },
    {
        file = "gitglance/test_browser.lua",
        description = "gitglance source browser",
    },
    {
        file = "gitglance/test_auth.lua",
        description = "gitglance login and sessions",
    },
    {
        file = "gitglance/test_changes.lua",
        description = "gitglance diff parser",
    },
    {
        file = "gitglance/test_highlight.lua",
        description = "gitglance syntax highlighter",
    },
    {
        file = "dictionary_web/tests/test_app.lua",
        description = "Dictionary web app"
    },
    {
        file = "dictionary_web/tests/test_insights.lua",
        description = "Dictionary meanings and statistics"
    },
    {
        file = "dictionary_web/tests/test_learning.lua",
        description = "Dictionary learning and backup"
    },
    {
        file = "dictionary_web/tests/test_shared.lua",
        description = "Dictionary data shared with the TUI"
    },
    {
        file = "dictionary_web/tests/test_workers.lua",
        description = "Dictionary background workers"
    },
    {
        file = "defectscope/test_inspect.lua",
        description = "Defectscope image diff and defect detection"
    },
    {
        file = "dropnote/test_dropnote.lua",
        description = "dropnote note storage"
    },
    {
        file = "hookbin/test_hookbin.lua",
        description = "hookbin request buffer"
    },
    {
        file = "tests/test_download_dict.lua",
        description = "Dictionary download and import"
    },
    {
        file = "tests/test_ffi_duplicates_windows.lua",
        description = "Duplicate finder Windows backend (API double)"
    },
    {
        file = "tests/test_ffi_imagej.lua",
        description = "FFI ImageJ-style image analysis"
    },
    {
        file = "tests/test_windows_luvit_symbols.lua",
        description = "Web apps with luvit.exe's limited ffi.C"
    },
    {
        file = "tests/test_landrop_web.lua",
        description = "LAN Drop web server"
    },
    {
        file = "tests/test_oop_account.lua",
        description = "OOP account example"
    },
    {
        file = "tests/test_pix_web.lua",
        description = "pix web gallery"
    },
    {
        file = "tests/test_progressbar.lua",
        description = "Progress bar"
    },
    {
        file = "wiki_web/tests/test_host_check.lua",
        description = "Leaf Wiki host header check"
    },
    {
        file = "wiki_web/tests/test_notebook.lua",
        description = "Leaf Wiki notebook storage and backup"
    },
    {
        file = "wiki_web/tests/test_zim.lua",
        description = "Leaf Wiki Zim importer"
    }
}

local luajit_bin = "luajit"
if arg and arg[-1] and #arg[-1] > 0 then
    luajit_bin = arg[-1]
else
    local f_check = io.open("./LuaJIT/src/luajit", "rb")
    if f_check then
        f_check:close()
        luajit_bin = "./LuaJIT/src/luajit"
    end
end

print("=================================================================")
print("             LUALAB UNIFIED TEST SUITE RUNNER                    ")
print("=================================================================")
print(string.format("Using interpreter: %s\n", luajit_bin))

local total_suites = #test_suites
local passed_suites = 0
local failed_suites = {}
local t_start_total = os.clock()

for idx, suite in ipairs(test_suites) do
    io.write(
        string.format(
            "[%d/%d] Running %-32s (%s)...\n",
            idx, total_suites, suite.file, suite.description
        )
    )
    local t_start = os.clock()
    local tmpfile = "_test_suite_" .. idx .. ".tmp"
    local cmd = string.format(
        '"%s" %s > %s 2>&1', luajit_bin, suite.file, tmpfile
    )
    local ret = os.execute(cmd)

    local f = io.open(tmpfile, "r")
    local output = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(tmpfile)

    local elapsed = os.clock() - t_start
    local is_ok = (ret == 0 or ret == true)

    if is_ok then
        passed_suites = passed_suites + 1
        print(
            string.format(
                "      \27[32m✔ SUITE PASSED\27[0m (%.2fs)\n", elapsed
            )
        )
    else
        local exit_code = (type(ret) == "number") and ret or 1
        table.insert(failed_suites, { file = suite.file, output = output })
        print(
            string.format(
                "      \27[31m✘ SUITE FAILED\27[0m (exit code: %s, %.2fs)\n",
                tostring(exit_code), elapsed
            )
        )
        print("      --- Failure Output ---")
        for line in output:gmatch("[^\r\n]+") do
            print("      " .. line)
        end
        print("      ----------------------\n")
    end
end

local total_time = os.clock() - t_start_total
print("=================================================================")
print(
    string.format(
        "SUMMARY: %d / %d suites passed (Total time: %.2fs)",
        passed_suites, total_suites, total_time
    )
)
if #failed_suites == 0 then
    print("\27[1;32mALL TEST SUITES PASSED SUCCESSFULLY!\27[0m")
    print("=================================================================")
    os.exit(0)
else
    print(string.format("\27[1;31mFAILED SUITES (%d):\27[0m", #failed_suites))
    for _, f in ipairs(failed_suites) do
        print("  - " .. f.file)
    end
    print("=================================================================")
    os.exit(1)
end
