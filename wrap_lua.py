#!/usr/bin/env python3
"""Wrap Lua lines longer than 80 columns without changing the code.

Usage:
  python3 wrap_lua.py FILE...           Wrap the files in place
  python3 wrap_lua.py --check FILE...   Report only, write nothing

Lua treats a line break between two tokens like a space, so long lines are
broken only there. Strings are never changed, so a line holding one long
string stays long; remaining long lines are listed for fixing by hand.

A file is written only if LuaJIT compiles it to the same bytecode as before
(line numbers aside). Exit status: 0 done, 1 a file failed (or, with --check,
a file would change).
"""

import argparse
import bisect
import collections
import dataclasses
import os
import re
import subprocess
import sys
import tempfile

MAX_COLUMNS = 80
INDENT = 4
# Bracket contents shorter than this gain nothing from their own line.
MIN_GROUP_CHARS = 12
# Lists of more short items than this are packed, not put one per line.
MAX_ITEMS_ONE_PER_LINE = 6
MAX_SHORT_ITEM_TOKENS = 3
# Call arguments up to this length share a row; longer ones get their own.
MAX_SHARED_ARGUMENT_CHARS = 26

OPENERS = {"(", "{", "["}
CLOSERS = {")", "}", "]"}
LOOPS = {"for", "while"}
BLOCK_STARTS = {"function", "if", "repeat", "do"} | LOOPS
BLOCK_ENDS = {"end", "until"}
CLAUSE_STARTS = {"then", "do", "else"}
COMPARISONS = {"==", "~=", "<", ">", "<=", ">="}

TOKEN_PATTERN = re.compile(
    r"(?P<long_comment>--\[(?P<level1>=*)\[.*?\](?P=level1)\])"
    r"|(?P<comment>--[^\n]*)"
    r"|(?P<long_string>\[(?P<level2>=*)\[.*?\](?P=level2)\])"
    r"|(?P<string>\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*')"
    r"|(?P<number>0[xX][0-9a-fA-F.pP]+[uUlLiI]*"
    r"|\.?\d(?:[eE][+-]?|[\w.])*)"
    r"|(?P<word>[^\W\d]\w*)"
    r"|(?P<symbol>\.\.\.|\.\.|==|~=|<=|>=|::|[^\s\w])",
    re.S,
)
TOKEN_KINDS = (
    "long_comment", "comment", "long_string", "string", "number", "word",
    "symbol",
)
COMMENT_PATTERN = re.compile(r"( *--+ )(\S.*)$")
# Tables, drawings and doc tags lose their meaning when they are re-wrapped.
FIXED_COMMENT_PATTERN = re.compile(
    r"\S\s{2,}\S|[\u2500-\u259f|]|^@|luacheck|\s\+-"
)

COMPARE_BYTECODE = """
local function dump_file(path)
    local chunk, err = loadfile(path)
    if not chunk then
        io.stderr:write(err, "\\n")
        os.exit(1)
    end
    return string.dump(chunk, "sd")
end

if dump_file(arg[1]) ~= dump_file(arg[2]) then
    io.stderr:write("bytecode differs\\n")
    os.exit(1)
end
"""


class WrapError(Exception):
    """A file that cannot be wrapped safely; the message says why."""


@dataclasses.dataclass(frozen=True)
class Token:
    kind: str
    text: str
    start: int
    end: int

    @property
    def code(self):
        """Keyword, name or symbol; None for strings and numbers."""
        return self.text if self.kind in ("word", "symbol") else None

    @property
    def is_comment(self):
        return self.kind in ("comment", "long_comment")


def tokenize(source):
    tokens = []
    for match in TOKEN_PATTERN.finditer(source):
        kind = next(name for name in TOKEN_KINDS if match[name] is not None)
        tokens.append(Token(kind, match[0], match.start(), match.end()))
    return tokens


def find_nesting(tokens):
    """Return ({opener: closer} for pairs on this line, depth per token).

    Clause words (then, do, else, elseif) get the depth of their block.
    """
    closer_of, depths, open_stack = {}, [], []
    depth, awaiting_do = 0, False
    for index, token in enumerate(tokens):
        code = token.code
        is_loop_do = code == "do" and awaiting_do
        if code in CLOSERS or code in BLOCK_ENDS:
            depth -= 1
            depths.append(depth)
            if open_stack:
                closer_of[open_stack.pop()] = index
        elif is_loop_do or code in ("then", "else", "elseif"):
            depths.append(depth - 1)
            awaiting_do = awaiting_do and not is_loop_do
        else:
            depths.append(depth)
            if code in OPENERS or code in BLOCK_STARTS:
                open_stack.append(index)
                depth += 1
                awaiting_do = awaiting_do or code in LOOPS
    return closer_of, depths


def split_at(tokens, cuts):
    """Split `tokens` before each index in `cuts`, dropping empty parts."""
    edges = [0, *cuts, len(tokens)]
    return [tokens[a:b] for a, b in zip(edges, edges[1:]) if b > a]


class Statement:
    """Tokens of one code line plus the nesting needed to split them."""

    def __init__(self, tokens):
        self.tokens = tokens
        self.closer_of, self.depths = find_nesting(tokens)
        self.base = min(self.depths)
        self.level = self._operator_level()

    def _operator_level(self):
        """Depth of the operators that belong to the statement itself."""
        first = self.tokens[0].code
        if first in ("if", "elseif", "while") and len(self.tokens) > 2:
            return min(self.depths[1:-1])
        second = self.tokens[1].code if len(self.tokens) > 1 else None
        if first in ("for", "function") or (first, second) == (
                "local", "function"):
            return self.base + 1
        return min(self.depths[:self._closing_tail()])

    def _closing_tail(self):
        """Index where trailing closers of earlier lines begin."""
        own_closers = set(self.closer_of.values())
        index = len(self.tokens)
        while index > 1 and index - 1 not in own_closers and (
                self.tokens[index - 1].code in CLOSERS | {"then", "do", ","}):
            index -= 1
        return index

    def find(self, codes, level=None):
        """Indexes after the first of tokens in `codes` at `level`."""
        level = self.level if level is None else level
        return [
            index for index in range(1, len(self.tokens))
            if self.depths[index] == level
            and self.tokens[index].code in codes
        ]

    def find_binary(self, codes):
        """Like find, but skips unary minus."""
        return [
            index for index in self.find(codes)
            if self.tokens[index - 1].kind != "symbol"
            or self.tokens[index - 1].code in CLOSERS
        ]

    def find_method_calls(self):
        return [
            index for index in self.find({":"})
            if index + 2 < len(self.tokens)
            and self.tokens[index + 2].code == "("
        ]

    def find_block(self):
        """Index of the first block that starts and ends here, or None."""
        for index, token in enumerate(self.tokens):
            if (self.depths[index] in (self.base, self.level)
                    and token.code in BLOCK_STARTS
                    and index in self.closer_of):
                return index
        return None

    def body_start(self, opener):
        """Index of the first body token of the block at `opener`."""
        code = self.tokens[opener].code
        if code in ("repeat", "do"):
            return opener + 1
        if code == "function":
            index = opener + 1
            while self.tokens[index].code != "(":
                index += 1
            return self.closer_of[index] + 1
        clause = "then" if code == "if" else "do"
        return next(
            index + 1 for index in range(opener + 1, len(self.tokens))
            if self.tokens[index].code == clause
            and self.depths[index] == self.depths[opener]
        )


class LineWrapper:
    """Wraps the tokens of one source line into (indent, text) rows."""

    def __init__(self, source):
        self.source = source

    def text(self, tokens):
        if not tokens:
            return ""
        return self.source[tokens[0].start:tokens[-1].end]

    def fits(self, tokens, indent):
        return indent + len(self.text(tokens)) <= MAX_COLUMNS

    def wrap(self, tokens, indent):
        if not tokens:
            return []
        if len(tokens) == 1 or self.fits(tokens, indent):
            return [(indent, self.text(tokens))]
        statement = Statement(tokens)
        for split in (
            self.split_semicolons, self.split_block, self.split_clause,
            self.split_fields, self.split_logic, self.split_concat,
            self.split_comparison, self.split_method_chain,
            self.split_values, self.split_open_function, self.split_group,
            self.split_list, self.split_arithmetic, self.split_assignment,
        ):
            rows = split(statement, indent)
            if rows:
                return rows
        return [(indent, self.text(tokens))]

    def pack(self, parts, indent, next_indent):
        """Fill rows with as many parts as fit."""
        rows, current = [], parts[0]
        for part in parts[1:]:
            if self.fits(current + part, indent):
                current = current + part
            else:
                rows += self.wrap(current, indent)
                current, indent = part, next_indent
        return rows + self.wrap(current, indent)

    def split_semicolons(self, statement, indent):
        tokens = statement.tokens
        cuts = statement.find({";"}, statement.base)
        rows = []
        for part in split_at(tokens, [cut + 1 for cut in cuts]):
            if not cuts:
                return None
            following = tokens[tokens.index(part[-1]) + 1:][:1]
            # Without the ";", a following "(" would read as a call.
            needed = following and following[0].code == "("
            if part[-1].code == ";" and not needed:
                part = part[:-1]
            rows += self.wrap(part, indent)
        return rows

    def split_block(self, statement, indent):
        opener = statement.find_block()
        if opener is None:
            return None
        return self.expand_block(statement, indent, opener)

    def expand_block(self, statement, indent, opener):
        """Put the header, body and end of a one-line block on own rows."""
        body = statement.body_start(opener)
        closer = statement.closer_of[opener]
        depth = statement.depths[opener]
        return (
            self.wrap(statement.tokens[:body], indent)
            + self.wrap_clauses(statement, indent, body, closer, depth)
            + self.wrap(statement.tokens[closer:], indent)
        )

    def wrap_clauses(self, statement, indent, start, stop, depth):
        """Wrap a block body, giving else and elseif their own rows."""
        tokens, rows, index = statement.tokens, [], start
        while index < stop:
            if tokens[index].code == "else" and (
                    statement.depths[index] == depth):
                rows.append((indent, "else"))
                index += 1
                continue
            is_header = tokens[index].code == "elseif" and (
                statement.depths[index] == depth)
            edge = {"then"} if is_header else {"else", "elseif"}
            after = next(
                (i for i in range(index + 1, stop)
                 if tokens[i].code in edge
                 and statement.depths[i] == depth),
                stop,
            )
            after = min(after + 1, stop) if is_header else after
            body_indent = indent if is_header else indent + INDENT
            rows += self.wrap(tokens[index:after], body_indent)
            index = after
        return rows

    def split_clause(self, statement, indent):
        """Split `if x then y` whose `end` is on a later line."""
        tokens, base = statement.tokens, statement.base
        if tokens[0].code == "else" and len(tokens) > 1:
            body = 1
        elif tokens[0].code in ({"if", "elseif"} | LOOPS):
            cuts = statement.find(CLAUSE_STARTS, base)
            body = cuts[0] + 1 if cuts else len(tokens)
        else:
            return None
        if body >= len(tokens) or tokens[body].code in BLOCK_ENDS:
            return None
        ends = [i for i in statement.find(BLOCK_ENDS, base) if i >= body]
        stop = ends[0] if ends else len(tokens)
        return (
            self.wrap(tokens[:body], indent)
            + self.wrap_clauses(statement, indent, body, stop, base)
            + self.wrap(tokens[stop:], indent)
        )

    def split_fields(self, statement, indent):
        """Split a line of table fields or arguments, not a statement."""
        commas = statement.find({","})
        equals = statement.find({"="})
        if statement.tokens[0].code in ("for", "return", "local"):
            return None
        if not commas or len(equals) == 1:
            return None
        if equals and commas[0] < equals[0]:
            return None
        parts = split_at(statement.tokens, [comma + 1 for comma in commas])
        return self.pack(parts, indent, indent) if len(parts) > 1 else None

    def split_logic(self, statement, indent):
        cuts = statement.find({"or"}) or statement.find({"and"})
        if not cuts:
            return None
        first, *rest = split_at(statement.tokens, cuts)
        rows = self.wrap(first, indent)
        for part in rest:
            rows += self.wrap(part, indent + INDENT)
        return rows

    def pack_at(self, statement, indent, cuts):
        if not cuts:
            return None
        parts = split_at(statement.tokens, cuts)
        return self.pack(parts, indent, indent + INDENT)

    def split_concat(self, statement, indent):
        return self.pack_at(statement, indent, statement.find({".."}))

    def split_comparison(self, statement, indent):
        cuts = statement.find(COMPARISONS)
        if len(cuts) == 1:
            left = statement.tokens[:cuts[0]]
            # A call that must be split anyway reads better as `) ~= 0`.
            if left[-1].code == ")" and not self.fits(left, indent):
                return None
        return self.pack_at(statement, indent, cuts)

    def split_method_chain(self, statement, indent):
        calls = statement.find_method_calls()
        if len(calls) < 2 or statement.find({","}):
            return None
        return self.pack_at(statement, indent, calls)

    def split_values(self, statement, indent):
        """Split `a, b = x, y` and `return x, y` between the values."""
        equals = statement.find({"="})
        if statement.tokens[0].code != "return" and len(equals) != 1:
            return None
        first_value = equals[0] if equals else 0
        cuts = [comma + 1 for comma in statement.find({","})
                if comma > first_value and comma + 1 < len(statement.tokens)]
        parts = split_at(statement.tokens, cuts)
        if not all(self.fits(part, indent + INDENT) for part in parts):
            return None
        return self.pack_at(statement, indent, cuts)

    def split_open_function(self, statement, indent):
        """Split the parameters of `x = function(...)`, body on later lines."""
        tokens = statement.tokens
        starts = [index for index in statement.find({"function"})
                  if index not in statement.closer_of]
        if not starts or tokens[starts[0] - 1].code != "=":
            return None
        start = starts[0] + 1
        stop = statement.closer_of.get(start)
        if stop != len(tokens) - 1 or stop == start + 1:
            return None
        return (
            self.wrap(tokens[:start + 1], indent)
            + self.wrap_items(tokens[start + 1:stop], indent + INDENT, "(")
            + [(indent, ")")]
        )

    def split_group(self, statement, indent):
        """Move the contents of the longest bracket pair to own rows."""
        tokens, count = statement.tokens, len(statement.tokens)
        groups = [
            (index, statement.closer_of.get(index, count))
            for index in range(count - 1)
            if statement.depths[index] == statement.level
            and tokens[index].code in OPENERS
            and statement.closer_of.get(index) != index + 1
        ]
        if not groups:
            return None
        start, stop = max(
            groups, key=lambda group: len(self.text(tokens[slice(*group)])))
        inner = tokens[start + 1:stop]
        if len(self.text(inner)) <= MIN_GROUP_CHARS:
            return None
        if len(inner) == 1 and not self.fits(inner, indent + INDENT):
            return None
        callback = self.find_callback(statement, start, inner, indent)
        if callback is not None:
            return self.expand_block(statement, indent, callback)
        return (
            self.wrap(tokens[:start + 1], indent)
            + self.wrap_items(inner, indent + INDENT, tokens[start].code)
            + self.wrap(tokens[stop:], indent)
        )

    def find_callback(self, statement, start, inner, indent):
        """Index of a function that is the last argument, or None."""
        nested = Statement(inner)
        functions = [
            index for index, closer in nested.closer_of.items()
            if inner[index].code == "function"
            and nested.depths[index] == nested.base
        ]
        if len(functions) != 1:
            return None
        if nested.closer_of[functions[0]] != len(inner) - 1:
            return None
        opener = start + 1 + functions[0]
        header = statement.tokens[:statement.body_start(opener)]
        return opener if self.fits(header, indent) else None

    def wrap_items(self, tokens, indent, bracket):
        """Wrap bracket contents: one row, packed, or one item per row."""
        nested = Statement(tokens)
        has_named_fields = bracket == "{" and nested.find({"="}, nested.base)
        if self.fits(tokens, indent) and not has_named_fields:
            return [(indent, self.text(tokens))]
        cuts = nested.find({",", ";"}, nested.base)
        items = split_at(tokens, [cut + 1 for cut in cuts])
        is_short = all(len(item) <= MAX_SHORT_ITEM_TOKENS for item in items)
        if is_short and len(items) > MAX_ITEMS_ONE_PER_LINE:
            return self.pack(items, indent, indent)
        if bracket == "(":
            items = self.join_short_arguments(items, indent)
        return [row for item in items for row in self.wrap(item, indent)]

    def join_short_arguments(self, items, indent):
        """Join neighbouring short arguments that fit on one row."""
        joined, previous_is_short = [], False
        for item in items:
            is_short = len(self.text(item)) <= MAX_SHARED_ARGUMENT_CHARS
            if (is_short and previous_is_short
                    and self.fits(joined[-1] + item, indent)):
                joined[-1] = joined[-1] + item
            else:
                joined.append(item)
            previous_is_short = is_short
        return joined

    def split_list(self, statement, indent):
        cuts = [comma + 1 for comma in statement.find({","})]
        if len(split_at(statement.tokens, cuts)) < 2:
            return None
        return self.pack_at(statement, indent, cuts)

    def split_arithmetic(self, statement, indent):
        cuts = (statement.find_binary({"+", "-"})
                or statement.find_binary({"*", "/", "%"}))
        return self.pack_at(statement, indent, cuts)

    def split_assignment(self, statement, indent):
        equals = statement.find({"="})
        if not equals or equals[0] + 1 == len(statement.tokens):
            return None
        value = statement.tokens[equals[0] + 1:]
        name = statement.tokens[:equals[0] + 1]
        if len(self.text(name)) < INDENT:
            return None
        return ([(indent, self.text(name))]
                + self.wrap(value, indent + INDENT))


def fill_words(words, prefix):
    """Join words into rows of at most MAX_COLUMNS, each with `prefix`."""
    rows, current = [], prefix
    for word in words:
        separator = "" if current == prefix else " "
        if separator and len(current) + 1 + len(word) > MAX_COLUMNS:
            rows.append(current)
            current = prefix + word
        else:
            current += separator + word
    return rows + [current]


class FileWrapper:
    """Wraps every long line of one Lua source text."""

    def __init__(self, source):
        self.lines = source.split("\n")
        self.wrapper = LineWrapper(source)
        self.tokens_on = collections.defaultdict(list)
        self.multiline = set()
        self.output = []
        self.overflow = None
        self._index_tokens(source)

    def _index_tokens(self, source):
        starts = [0]
        for line in self.lines:
            starts.append(starts[-1] + len(line) + 1)
        for token in tokenize(source):
            first = bisect.bisect_right(starts, token.start) - 1
            last = bisect.bisect_right(starts, token.end - 1) - 1
            self.tokens_on[first].append(token)
            if first != last:
                self.multiline.update(range(first, last + 1))

    def wrap(self):
        for number, line in enumerate(self.lines):
            tokens = self.tokens_on[number]
            is_code = tokens and number not in self.multiline
            is_comment = is_code and tokens[0].kind == "comment"
            if self.overflow and self.join_overflow(line, is_comment):
                continue
            if len(line) <= MAX_COLUMNS or not is_code:
                self.output.append(line)
            elif is_comment:
                self.wrap_comment(line)
            else:
                self.wrap_code(line, tokens)
        self.flush_overflow()
        return "\n".join(self.output)

    def wrap_comment(self, line):
        match = COMMENT_PATTERN.match(line)
        if not match or FIXED_COMMENT_PATTERN.search(match[2]):
            self.output.append(line)
            return
        self.fill_comment(match[2].split(), match[1])

    def fill_comment(self, words, prefix):
        """Emit full rows; keep the last to join with the next line."""
        *full, last = fill_words(words, prefix)
        self.output += full
        self.overflow = (prefix, last[len(prefix):].split()) if full else None
        if not full:
            self.output.append(last)

    def join_overflow(self, line, is_comment):
        """Continue a wrapped comment into `line` if it is the same text."""
        prefix, words = self.overflow
        match = COMMENT_PATTERN.match(line) if is_comment else None
        if (match and match[1] == prefix
                and re.match(r"[a-z(`\"]", match[2])
                and not FIXED_COMMENT_PATTERN.search(match[2])):
            self.fill_comment(words + match[2].split(), prefix)
            return True
        self.flush_overflow()
        return False

    def flush_overflow(self):
        if self.overflow:
            prefix, words = self.overflow
            self.output += fill_words(words, prefix)
            self.overflow = None

    def wrap_code(self, line, tokens):
        indent = len(line) - len(line.lstrip(" "))
        trailing = tokens[-1] if tokens[-1].is_comment else None
        code = tokens[:-1] if trailing else tokens
        if any(token.is_comment for token in code) or (
                trailing and "luacheck" in trailing.text):
            self.output.append(line)
            return
        rows = [
            " " * columns + text
            for columns, text in self.wrapper.wrap(code, indent)
        ]
        if trailing:
            rows = self.place_comment(line, code, trailing, rows, indent)
        self.output += rows

    def place_comment(self, line, code, trailing, rows, indent):
        """Move a trailing comment above its code, or below a header."""
        first, last = code[0].code, code[-1].code
        closes = first in CLOSERS | BLOCK_ENDS | {"else", "elseif"}
        if closes and last not in CLAUSE_STARTS:
            return [line]
        dashes, words = re.match(r"(--+) ?(.*)$", trailing.text).groups()
        columns = indent + INDENT if closes else indent
        comment = fill_words(words.split(), " " * columns + dashes + " ")
        return rows + comment if closes else comment + rows


def wrap_source(source):
    """Return `source` with its long lines wrapped."""
    return FileWrapper(source).wrap()


def require_same_bytecode(path, wrapped):
    """Raise WrapError unless `wrapped` compiles like the file at `path`."""
    with tempfile.TemporaryDirectory() as folder:
        script = os.path.join(folder, "compare.lua")
        candidate = os.path.join(folder, "wrapped.lua")
        write_text(script, COMPARE_BYTECODE)
        write_text(candidate, wrapped)
        result = subprocess.run(
            ["luajit", script, path, candidate],
            capture_output=True, text=True, check=False,
        )
    if result.returncode != 0:
        raise WrapError(f"not written: {result.stderr.strip()}")


def read_text(path):
    with open(path, encoding="utf-8", newline="") as file:
        return file.read()


def write_text(path, text):
    with open(path, "w", encoding="utf-8", newline="") as file:
        file.write(text)


def wrap_file(path, check_only):
    """Wrap one file; return True if its text changes."""
    source = read_text(path)
    if "\r" in source:
        raise WrapError("not written: CRLF line endings are not supported")
    wrapped = wrap_source(source)
    changed = wrapped != source
    if changed:
        require_same_bytecode(path, wrapped)
    if changed and not check_only:
        write_text(path, wrapped)
        if read_text(path) != wrapped:
            raise WrapError("written text does not match; restore from git")
    report(path, source, wrapped, check_only)
    return changed


def report(path, source, wrapped, check_only):
    before = sum(len(line) > MAX_COLUMNS for line in source.split("\n"))
    remaining = [
        (number, line) for number, line in enumerate(wrapped.split("\n"), 1)
        if len(line) > MAX_COLUMNS
    ]
    verb = "would leave" if check_only else "left"
    print(f"{path}: {before} long lines, {verb} {len(remaining)}")
    if not check_only:
        for number, line in remaining:
            print(f"  {path}:{number}: ({len(line)}) {line.strip()}")


def main(arguments):
    parser = argparse.ArgumentParser(
        description="Wrap Lua lines longer than 80 columns.")
    parser.add_argument("--check", action="store_true",
                        help="report only, write nothing")
    parser.add_argument("files", nargs="+", metavar="FILE")
    options = parser.parse_args(arguments)
    failed = changed = False
    for path in options.files:
        try:
            changed = wrap_file(path, options.check) or changed
        except (OSError, UnicodeDecodeError, WrapError) as error:
            print(f"wrap_lua: {path}: {error}", file=sys.stderr)
            failed = True
    return 1 if failed or (options.check and changed) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
