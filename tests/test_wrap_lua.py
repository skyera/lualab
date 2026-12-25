#!/usr/bin/env python3
"""Tests for wrap_lua.py: layout, safety checks and failure messages."""

import contextlib
import io
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import wrap_lua

LONG = "a_rather_long_variable_name"


def wrap(*lines):
    return wrap_lua.wrap_source("\n".join(lines)).split("\n")


def run_main(*arguments):
    """Return (exit status, stdout, stderr)."""
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        status = wrap_lua.main([str(argument) for argument in arguments])
    return status, out.getvalue(), err.getvalue()


class WrapCode(unittest.TestCase):
    def test_short_line_is_untouched(self):
        self.assertEqual(wrap("local a=1;b=2"), ["local a=1;b=2"])

    def test_line_of_exactly_80_is_untouched(self):
        line = "x = " + "a" * 76
        self.assertEqual(wrap(line), [line])

    def test_one_line_if_is_expanded(self):
        self.assertEqual(
            wrap(f"    if {LONG} == 1 and {LONG} then return 'PAGE_UP' end"),
            [f"    if {LONG} == 1 and {LONG} then",
             "        return 'PAGE_UP'",
             "    end"])

    def test_else_clauses_get_their_own_rows(self):
        self.assertEqual(
            wrap(f"if {LONG} then a() elseif {LONG} then b() else c() end"),
            [f"if {LONG} then", "    a()", f"elseif {LONG} then", "    b()",
             "else", "    c()", "end"])

    def test_if_that_ends_on_a_later_line(self):
        self.assertEqual(
            wrap(f'if {LONG} == "gif" then {LONG} = {LONG}(path)', "end"),
            [f'if {LONG} == "gif" then', f"    {LONG} = {LONG}(path)", "end"])

    def test_conditions_go_one_per_row(self):
        self.assertEqual(
            wrap(f"return {LONG} or {LONG} or {LONG}"),
            [f"return {LONG}", f"    or {LONG}", f"    or {LONG}"])

    def test_call_arguments_move_to_their_own_row(self):
        self.assertEqual(
            wrap(f"local x = call({LONG}, {LONG}, {LONG})"),
            ["local x = call(", f"    {LONG},", f"    {LONG},",
             f"    {LONG}", ")"])

    def test_short_arguments_share_a_row(self):
        text = '"%s: ' + "some words " * 5 + '"'
        self.assertEqual(
            wrap(f"local x = string.format({text}, name, pid, count or 0)"),
            ["local x = string.format(", f"    {text},",
             "    name, pid, count or 0", ")"])

    def test_table_fields_go_one_per_row(self):
        self.assertEqual(
            wrap(f"local x = {{ first = {LONG}, second = 2, third = {LONG} }}"),
            ["local x = {", f"    first = {LONG},", "    second = 2,",
             f"    third = {LONG}", "}"])

    def test_comparison_follows_the_closing_bracket(self):
        self.assertEqual(
            wrap(f"if call({LONG}, {LONG}, {LONG}) ~= 0 then"),
            ["if call(", f"    {LONG},", f"    {LONG},", f"    {LONG}",
             ") ~= 0 then"])

    def test_comparison_moves_down_when_the_call_fits(self):
        self.assertEqual(
            wrap(f"return {LONG}({LONG}) ~= {LONG}({LONG})"),
            [f"return {LONG}({LONG})", f"    ~= {LONG}({LONG})"])

    def test_assigned_function_keeps_its_header_above_the_body(self):
        self.assertEqual(
            wrap(f"draw = function({LONG}, {LONG}, {LONG})", "    a()", "end"),
            ["draw = function(", f"    {LONG},", f"    {LONG},",
             f"    {LONG}", ")", "    a()", "end"])

    def test_several_values_split_between_values(self):
        self.assertEqual(
            wrap(f"a, b, c = tonumber({LONG}), tonumber({LONG}), os.time()"),
            [f"a, b, c = tonumber({LONG}),",
             f"    tonumber({LONG}), os.time()"])

    def test_table_value_keeps_the_next_value_after_its_bracket(self):
        self.assertEqual(
            wrap(f"return {{ first = {LONG}, second = {LONG} }}, 400"),
            ["return {", f"    first = {LONG},", f"    second = {LONG}",
             "}, 400"])

    def test_callback_before_brackets_of_earlier_lines(self):
        body = f"{LONG}({LONG})"
        self.assertEqual(
            wrap("run({", f"    done = function() {body} end}})"),
            ["run({", "    done = function()", f"        {body}", "    end})"])

    def test_several_names_stay_with_their_call(self):
        self.assertEqual(
            wrap(f"local ok, result = pcall({LONG}, {LONG}, value)"),
            ["local ok, result = pcall(", f"    {LONG}, {LONG}, value", ")"])

    def test_method_chain_breaks_before_a_call(self):
        line = "text = text" + ':gsub("some pattern", "x")' * 3
        self.assertEqual(
            wrap(line),
            ["text = text" + ':gsub("some pattern", "x")' * 2,
             '    :gsub("some pattern", "x")'])

    def test_callback_body_is_expanded(self):
        self.assertEqual(
            wrap(f"run({LONG}, function(a) return a + {LONG} + {LONG} end)"),
            [f"run({LONG}, function(a)", f"    return a + {LONG} + {LONG}",
             "end)"])

    def test_semicolons_become_rows(self):
        self.assertEqual(
            wrap(f"{LONG} = 1; {LONG} = 2; {LONG} = 3"),
            [f"{LONG} = 1", f"{LONG} = 2", f"{LONG} = 3"])

    def test_semicolon_before_parenthesis_is_kept(self):
        self.assertEqual(
            wrap(f"{LONG} = {LONG}; (print or {LONG})(1)"),
            [f"{LONG} = {LONG};", f"(print or {LONG})(1)"])

    def test_rows_with_extra_closing_brackets(self):
        rows = wrap("print(format(x,", f"    {LONG}, {LONG}, {LONG}))")
        self.assertLessEqual(max(map(len, rows)), 80)

    def test_wrapping_twice_changes_nothing(self):
        once = wrap(f"local x = {LONG}({LONG}, {LONG}) or {LONG}.{LONG}")
        self.assertEqual(wrap(*once), once)


class KeepText(unittest.TestCase):
    def assert_untouched(self, *lines):
        self.assertEqual(wrap(*lines), list(lines))

    def test_long_string(self):
        self.assert_untouched('"' + "word " * 30 + '"')

    def test_call_whose_only_argument_can_not_fit(self):
        self.assert_untouched('print("' + "=" * 80 + '")')

    def test_lines_inside_a_long_string(self):
        self.assert_untouched("x = [[", f"{LONG} = {LONG}, " * 3, "]]")

    def test_comment_marker_inside_a_string(self):
        rows = wrap(f'local x = call("-- no comment", {LONG}, {LONG})')
        self.assertIn('"-- no comment"', "".join(rows))

    def test_luacheck_directive_stays_on_its_line(self):
        self.assert_untouched(f"{LONG} = {LONG} + {LONG} -- luacheck: ignore")

    def test_table_in_a_comment(self):
        self.assert_untouched("-- name    " + "meaning " * 12)


class WrapComments(unittest.TestCase):
    def test_overflow_joins_the_next_comment_row(self):
        self.assertEqual(
            wrap("-- " + "word " * 16 + "last", "-- and more"),
            ["-- " + " ".join(["word"] * 15), "-- word last and more"])

    def test_trailing_comment_moves_above_the_code(self):
        self.assertEqual(
            wrap(f"local x = {LONG} + {LONG} -- why this is needed"),
            ["-- why this is needed", f"local x = {LONG} + {LONG}"])


@unittest.skipUnless(shutil.which("luajit"), "LuaJIT is required")
class WrapFiles(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="wrap lua ")
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "sample.lua"
        self.source = f"local x = {LONG} or {LONG} or {LONG}\n"
        self.path.write_text(self.source)

    def test_file_is_wrapped_in_place(self):
        status, out, _ = run_main(self.path)
        self.assertEqual(status, 0)
        self.assertIn("1 long lines, left 0", out)
        self.assertEqual(len(self.path.read_text().splitlines()), 3)

    def test_check_writes_nothing(self):
        status, _, _ = run_main("--check", self.path)
        self.assertEqual(status, 1)
        self.assertEqual(self.path.read_text(), self.source)

    def test_changed_code_is_refused(self):
        with mock.patch.object(wrap_lua, "wrap_source",
                               return_value="local x = 1\n"):
            status, _, err = run_main(self.path)
        self.assertEqual(status, 1)
        self.assertIn("not written: bytecode differs", err)
        self.assertEqual(self.path.read_text(), self.source)

    def test_syntax_error_is_reported(self):
        self.path.write_text("local = " + self.source)
        status, _, err = run_main(self.path)
        self.assertEqual(status, 1)
        self.assertIn("sample.lua:1:", err)
        self.assertNotIn("traceback", err)

    def test_missing_file_does_not_stop_the_rest(self):
        status, out, err = run_main(self.path.with_name("no.lua"), self.path)
        self.assertEqual(status, 1)
        self.assertIn("No such file", err)
        self.assertIn("left 0", out)

    def test_crlf_file_is_refused(self):
        self.path.write_bytes(b"x = 1\r\n")
        status, _, err = run_main(self.path)
        self.assertEqual(status, 1)
        self.assertIn("CRLF", err)


if __name__ == "__main__":
    unittest.main()
