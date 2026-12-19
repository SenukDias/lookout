#!/usr/bin/env python3
"""Token-aware JS compactor for first-party /* lookout: ... */ files.

Strips // line comments, /* ... */ block comments, blank lines, and redundant
indentation/horizontal whitespace while preserving strings, template literals
(including nested ${...} expressions), regex literals, and ASI-relevant newlines.
Third-party and generated scripts without the lookout header are left untouched.
"""
import sys

EXPR_AFTER = {
    "return", "case", "throw", "typeof", "void", "delete", "in",
    "instanceof", "of", "new", "yield", "await", "else", "do",
}


def compact_js(src: str) -> str:
    if not (src.startswith("/* lookout:") or src.startswith("/* lookout ")):
        return src
    n = len(src)
    i = 0
    out = []
    prev_tok = "START"
    tmpl_stack = []
    brace_depth = 0
    in_line_start = True

    while i < n:
        c = src[i]
        # Resume template literal after closing } of ${...}
        if tmpl_stack and c == "}" and brace_depth == tmpl_stack[-1]:
            tmpl_stack.pop()
            out.append("}")
            i += 1
            while i < n:
                ch = src[i]
                if ch == "\\":
                    out.append(src[i:i + 2])
                    i += 2
                elif ch == "`":
                    out.append("`")
                    i += 1
                    prev_tok = "EXPR_END"
                    break
                elif ch == "$" and i + 1 < n and src[i + 1] == "{":
                    out.append("${")
                    i += 2
                    tmpl_stack.append(brace_depth)
                    prev_tok = "START"
                    break
                else:
                    out.append(ch)
                    i += 1
            continue

        # Line comment //
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue

        # Block comment /* ... */
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            end = src.find("*/", i + 2)
            if end == -1:
                break
            has_nl = "\n" in src[i:end]
            i = end + 2
            if has_nl:
                while out and out[-1] in (" ", "\t"):
                    out.pop()
                if out and not out[-1].endswith("\n"):
                    out.append("\n")
                in_line_start = True
            elif out and not out[-1].endswith((" ", "\n", "\t", "(", "[", "{", ";", ",", ":")):
                out.append(" ")
            continue

        # Single / double quoted string
        if c == '"' or c == "'":
            q = c
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                elif src[j] == q:
                    j += 1
                    break
                else:
                    j += 1
            out.append(src[i:j])
            i = j
            prev_tok = "EXPR_END"
            in_line_start = False
            continue

        # Template literal start
        if c == "`":
            out.append("`")
            i += 1
            in_line_start = False
            while i < n:
                ch = src[i]
                if ch == "\\":
                    out.append(src[i:i + 2])
                    i += 2
                elif ch == "`":
                    out.append("`")
                    i += 1
                    prev_tok = "EXPR_END"
                    break
                elif ch == "$" and i + 1 < n and src[i + 1] == "{":
                    out.append("${")
                    i += 2
                    tmpl_stack.append(brace_depth)
                    prev_tok = "START"
                    break
                else:
                    out.append(ch)
                    i += 1
            continue

        # Regex literal vs division
        if c == "/" and prev_tok == "START":
            j = i + 1
            in_cc = False
            while j < n:
                ch = src[j]
                if ch == "\\":
                    j += 2
                elif ch == "[":
                    in_cc = True
                    j += 1
                elif ch == "]":
                    in_cc = False
                    j += 1
                elif ch == "/" and not in_cc:
                    j += 1
                    while j < n and src[j].isalpha():
                        j += 1
                    break
                elif ch == "\n":
                    j = i + 1
                    break
                else:
                    j += 1
            out.append(src[i:j])
            i = j
            prev_tok = "EXPR_END"
            in_line_start = False
            continue

        # Newlines (preserve single newline for ASI, drop blank lines)
        if c == "\n" or c == "\r":
            if c == "\r" and i + 1 < n and src[i + 1] == "\n":
                i += 2
            else:
                i += 1
            while out and out[-1] in (" ", "\t"):
                out.pop()
            if out and not out[-1].endswith("\n"):
                out.append("\n")
            in_line_start = True
            continue

        # Horizontal whitespace
        if c == " " or c == "\t":
            i += 1
            if not in_line_start and out and not out[-1].endswith((" ", "\t", "\n")):
                out.append(" ")
            continue

        # Identifiers / keywords
        if c.isalnum() or c in "_$":
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] in "_$"):
                j += 1
            word = src[i:j]
            out.append(word)
            i = j
            prev_tok = "START" if word in EXPR_AFTER else "EXPR_END"
            in_line_start = False
            continue

        # Braces & punctuation
        if c == "{":
            brace_depth += 1
            prev_tok = "START"
        elif c == "}":
            brace_depth -= 1
            prev_tok = "START"
        elif c in "([,;?:=!&|^~+-*%<>":
            prev_tok = "START"
        else:
            prev_tok = "EXPR_END"
        out.append(c)
        i += 1
        in_line_start = False

    res = "".join(out).strip()
    return (res + "\n") if res else ""


def main() -> int:
    for path in sys.argv[1:]:
        with open(path, "r", encoding="utf-8") as f:
            src = f.read()
        out = compact_js(src)
        if out != src:
            with open(path, "w", encoding="utf-8") as f:
                f.write(out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
