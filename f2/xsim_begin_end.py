#!/usr/bin/env python3
"""xsim_begin_end.py <file.v>: wrap every bare if/else body in begin/end, in place.

XSIM 2025.1 miscompiles a 1-bit variable in a combinational block when a
top-level `if (c) v = ...;` with no begin/end overrides it and a constant is
assigned to it under a case or if elsewhere in the block: the generated code
saves v on entry and writes the saved value back on exit, so v never leaves
its initial X.  The same if with begin/end compiles correctly.  The RTL always
writes begin/end, but sv2v drops it around single statements, so this runs on
sv2v's output.  Only procedural code (always/initial blocks, functions,
tasks) is touched; generate-if at module level is left alone.  The token
stream is checked afterwards: it must differ only by the inserted begin/end."""
import re
import sys

TOK = re.compile(r"//[^\n]*|/\*.*?\*/|`\w+|\"(?:\\.|[^\"\\])*\"|\\\S+|"
                 r"[A-Za-z_][\w$]*|\d[\w']*|'[sS]?[bBoOdDhH]?[\w?]+|'\{|"
                 r"<<<|>>>|<=|>=|==|!=|&&|\|\||<<|>>|\S", re.S)

def tokens(src):
    """(text, start, end) for every token that is not a comment"""
    out = []
    for m in TOK.finditer(src):
        t = m.group(0)
        if not (t.startswith("//") or t.startswith("/*")):
            out.append((t, m.start(), m.end()))
    return out

def match_paren(ts, i):
    d = 0
    for j in range(i, len(ts)):
        if ts[j][0] == "(":
            d += 1
        elif ts[j][0] == ")":
            d -= 1
            if d == 0:
                return j
    raise ValueError("unbalanced ( at offset %d" % ts[i][1])

def match_kw(ts, i, opens, close):
    d = 0
    for j in range(i, len(ts)):
        if ts[j][0] in opens:
            d += 1
        elif ts[j][0] == close:
            d -= 1
            if d == 0:
                return j
    raise ValueError("no %s for offset %d" % (close, ts[i][1]))

def stmt_end(ts, i):
    """index of the last token of the statement that starts at ts[i]"""
    t = ts[i][0]
    if t in ("unique", "unique0", "priority"):
        return stmt_end(ts, i + 1)
    if t == "begin":
        return match_kw(ts, i, ("begin",), "end")
    if t in ("case", "casez", "casex"):
        return match_kw(ts, i, ("case", "casez", "casex"), "endcase")
    if t == "fork":
        return match_kw(ts, i, ("fork",), "join")
    if t == "if":
        e = stmt_end(ts, match_paren(ts, i + 1) + 1)
        if e + 1 < len(ts) and ts[e + 1][0] == "else":
            return stmt_end(ts, e + 2)
        return e
    if t in ("for", "while", "repeat", "foreach"):
        return stmt_end(ts, match_paren(ts, i + 1) + 1)
    if t == "forever":
        return stmt_end(ts, i + 1)
    if t in ("@", "#"):
        # an event or delay control, then the statement it guards
        j = i + 1
        if ts[j][0] == "(":
            j = match_paren(ts, j) + 1
        else:
            j += 1
        return stmt_end(ts, j)
    for j in range(i, len(ts)):
        if ts[j][0] == ";":
            return j
    raise ValueError("no ; after offset %d" % ts[i][1])

# procedural regions: where an `if` is a statement, not a generate construct
PROC_START = {"always": None, "always_comb": None, "always_ff": None, "always_latch": None,
              "initial": None, "final": None, "function": "endfunction", "task": "endtask"}

def proc_regions(ts):
    regions = []
    i = 0
    while i < len(ts):
        t = ts[i][0]
        if t in PROC_START:
            close = PROC_START[t]
            if close:
                e = match_kw(ts, i, (t,), close)
            else:
                e = stmt_end(ts, i + 1)
            regions.append((i, e))
            i = e + 1
        else:
            i += 1
    return regions

def wrap(src):
    ts = tokens(src)
    ins = []   # (offset, text)
    for (a, b) in proc_regions(ts):
        for i in range(a, b + 1):
            t = ts[i][0]
            if t == "if":
                body = match_paren(ts, i + 1) + 1
                bodies = [body]
                e = stmt_end(ts, body)
                if e + 1 < len(ts) and ts[e + 1][0] == "else":
                    nb = e + 2
                    # `else if` stays a chain: its own if is wrapped when visited
                    if ts[nb][0] != "if":
                        bodies.append(nb)
                for s in bodies:
                    if ts[s][0] != "begin":
                        se = stmt_end(ts, s)
                        ins.append((ts[s][1], "begin "))
                        ins.append((ts[se][2], " end"))
    # apply back to front; at one offset an end must go before a begin
    ins.sort(key=lambda x: (x[0], 0 if x[1] == " end" else 1), reverse=True)
    out = src
    for (off, text) in ins:
        out = out[:off] + text + out[off:]
    return out, len(ins) // 2

def check(before, after):
    a = [t[0] for t in tokens(before)]
    b = [t[0] for t in tokens(after) if t[0] not in ("begin", "end")]
    a = [t for t in a if t not in ("begin", "end")]
    if a != b:
        raise ValueError("token streams differ beyond the inserted begin/end")

def main():
    path = sys.argv[1]
    src = open(path).read()
    out, n = wrap(src)
    check(src, out)
    open(path, "w").write(out)
    print("xsim_begin_end: wrapped %d bare if/else bodies in %s" % (n, path))

if __name__ == "__main__":
    main()
