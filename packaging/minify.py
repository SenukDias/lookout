#!/usr/bin/env python3
"""Safe comment/whitespace minifier for staged JS and CSS assets."""
import os
import sys

REGEX_PREV_KW = frozenset({
    "return", "throw", "case", "delete", "typeof", "void",
    "in", "instanceof", "new", "else", "await", "yield", "of",
})
REGEX_PREV_CH = set("([{,;:=!&|?~^+-*%<>")


def strip_js(src: str) -> str:
    n = len(src)
    i = 0
    out = []
    # Track expression brace stack for template literals: entries are ('tpl_brace', depth)
    brace_stack = []
    # Track whether '(' opened a control-flow header (if/while/for/with) so closing ')' allows regex
    paren_stack = []
    prev_tok_type = "op"  # 'op' | 'id' | 'num' | 'close' | 'ctrl_close'
    prev_kw = ""
    pending_ws = ""

    def flush_ws() -> None:
        nonlocal pending_ws
        if out and pending_ws:
            out.append(pending_ws)
        pending_ws = ""

    def can_regex() -> bool:
        if prev_tok_type in ("op", "ctrl_close"):
            return True
        if prev_tok_type == "kw":
            return prev_kw in REGEX_PREV_KW
        return False

    while i < n:
        c = src[i]
        # Whitespace: compress only between tokens (never inside strings/regexes/template literals)
        if c in " \t\r\n":
            j = i + 1
            has_nl = c == "\n"
            while j < n and src[j] in " \t\r\n":
                if src[j] == "\n":
                    has_nl = True
                j += 1
            if has_nl:
                pending_ws = "\n"
            elif not pending_ws:
                pending_ws = " "
            i = j
            continue
        # Comments
        if c == "/" and i + 1 < n:
            nxt = src[i + 1]
            if nxt == "/":
                i += 2
                while i < n and src[i] != "\n":
                    i += 1
                continue
            if nxt == "*":
                i += 2
                has_nl = False
                while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                    if src[i] == "\n":
                        has_nl = True
                    i += 1
                i += 2
                if has_nl:
                    pending_ws = "\n"
                elif not pending_ws:
                    pending_ws = " "
                continue
            if can_regex():
                # Regex literal
                flush_ws()
                j = i + 1
                in_cls = False
                while j < n:
                    rc = src[j]
                    if rc == "\\":
                        j += 2
                        continue
                    if rc == "[":
                        in_cls = True
                    elif rc == "]":
                        in_cls = False
                    elif rc == "/" and not in_cls:
                        j += 1
                        while j < n and src[j].isalpha():
                            j += 1
                        break
                    elif rc == "\n":
                        break
                    j += 1
                out.append(src[i:j])
                i = j
                prev_tok_type = "close"
                prev_kw = ""
                continue
        # Strings
        if c in "'\"":
            flush_ws()
            q = c
            j = i + 1
            while j < n:
                sc = src[j]
                if sc == "\\":
                    j += 2
                    continue
                if sc == q:
                    j += 1
                    break
                j += 1
            out.append(src[i:j])
            i = j
            prev_tok_type = "close"
            prev_kw = ""
            continue
        # Template literal start
        if c == "`":
            flush_ws()
            j = i + 1
            while j < n:
                tc = src[j]
                if tc == "\\":
                    j += 2
                    continue
                if tc == "`":
                    j += 1
                    out.append(src[i:j])
                    i = j
                    prev_tok_type = "close"
                    prev_kw = ""
                    break
                if tc == "$" and j + 1 < n and src[j + 1] == "{":
                    j += 2
                    out.append(src[i:j])
                    i = j
                    brace_stack.append(("tpl", 1))
                    prev_tok_type = "op"
                    prev_kw = ""
                    break
                j += 1
            else:
                out.append(src[i:])
                i = n
            continue
        # Braces inside template interpolation
        if c == "{" and brace_stack:
            flush_ws()
            kind, depth = brace_stack[-1]
            brace_stack[-1] = (kind, depth + 1)
            out.append(c)
            i += 1
            prev_tok_type = "op"
            prev_kw = ""
            continue
        if c == "}" and brace_stack:
            flush_ws()
            kind, depth = brace_stack[-1]
            if depth > 1:
                brace_stack[-1] = (kind, depth - 1)
                out.append(c)
                i += 1
                prev_tok_type = "close"
                prev_kw = ""
                continue
            # Closing ${...} returns to template literal body
            brace_stack.pop()
            out.append("}")
            j = i + 1
            while j < n:
                tc = src[j]
                if tc == "\\":
                    j += 2
                    continue
                if tc == "`":
                    j += 1
                    out.append(src[i + 1:j])
                    i = j
                    prev_tok_type = "close"
                    prev_kw = ""
                    break
                if tc == "$" and j + 1 < n and src[j + 1] == "{":
                    j += 2
                    out.append(src[i + 1:j])
                    i = j
                    brace_stack.append(("tpl", 1))
                    prev_tok_type = "op"
                    prev_kw = ""
                    break
                j += 1
            else:
                out.append(src[i + 1:])
                i = n
            continue
        # Identifiers / keywords
        if c.isalpha() or c in "_$":
            flush_ws()
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] in "_$"):
                j += 1
            word = src[i:j]
            out.append(word)
            i = j
            if word in REGEX_PREV_KW:
                prev_tok_type = "kw"
                prev_kw = word
            else:
                prev_tok_type = "id"
                prev_kw = ""
            continue
        # Numbers
        if c.isdigit():
            flush_ws()
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] in "._"):
                j += 1
            out.append(src[i:j])
            i = j
            prev_tok_type = "num"
            prev_kw = ""
            continue
        # ++ / -- postfix vs operators
        if c in "+-" and i + 1 < n and src[i + 1] == c:
            flush_ws()
            out.append(c + c)
            i += 2
            prev_tok_type = "close" if prev_tok_type in ("id", "close") else "op"
            prev_kw = ""
            continue
        if c == "(":
            flush_ws()
            out.append(c)
            i += 1
            paren_stack.append(prev_tok_type == "kw" and prev_kw in ("if", "while", "for", "with"))
            prev_tok_type = "op"
            prev_kw = ""
            continue
        if c in ")]":
            flush_ws()
            out.append(c)
            i += 1
            if c == ")" and paren_stack:
                prev_tok_type = "ctrl_close" if paren_stack.pop() else "close"
            else:
                prev_tok_type = "close"
            prev_kw = ""
            continue
        flush_ws()
        out.append(c)
        i += 1
        prev_tok_type = "op" if c in REGEX_PREV_CH or c == "/" else "close"
        prev_kw = ""

    if out and not out[-1].endswith("\n"):
        out.append("\n")
    return "".join(out)


def strip_css(src: str) -> str:
    n = len(src)
    i = 0
    out = []
    while i < n:
        c = src[i]
        if c in "'\"":
            q = c
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == q:
                    j += 1
                    break
                j += 1
            out.append(src[i:j])
            i = j
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(c)
        i += 1
    lines = [ln.strip() for ln in "".join(out).splitlines() if ln.strip()]
    return "\n".join(lines) + "\n"


def main() -> int:
    for d in sys.argv[1:]:
        for root, dirs, files in os.walk(d):
            dirs.sort()
            for name in sorted(files):
                p = os.path.join(root, name)
                if name.endswith(".min.js"):
                    continue
                if name.endswith(".js"):
                    fn = strip_js
                elif name.endswith(".css"):
                    fn = strip_css
                else:
                    continue
                with open(p, "r", encoding="utf-8") as f:
                    orig = f.read()
                mini = fn(orig)
                if len(mini) < len(orig):
                    with open(p, "w", encoding="utf-8") as f:
                        f.write(mini)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
