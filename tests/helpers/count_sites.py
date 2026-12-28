#!/usr/bin/env python3
"""count_sites.py -- the static leg of readme_test_count_matches_suite (#652).

Every row of tests/run_tests.sh must count on every host: a counting statement
(the canonical increment TOTAL=$((TOTAL + 1)), or a call to a counting helper)
may run only straight-line, so TOTAL is a constant of the source text. This
script parses run_tests.sh and every file it sources (". FILE" / "source FILE")
with a small bash parser and reports each site that breaks a rule:

  (i)    a counting statement inside an if/elif/else, case branch or
         while/until loop (a helper's own increment at the helper's top level
         is the helper itself, not a site)
  (ii)   a counting helper defined inside a conditional or loop, defined twice,
         or whose increment is not its first statement
  (iii)  a TOTAL write other than the one top-level init TOTAL=0 and the
         canonical increment
  (iv)   a for loop holding a counting statement whose word list has a
         parameter expansion, a command substitution or a glob character
  (vi)   TOTAL followed by a write operator inside a string, a heredoc or an
         eval argument
  (vii)  a counting statement in an && / || list
  (viii) a continue/break/return/exit before a counting statement in the same
         body (for/function), unless that statement is the body's first; at top
         level, a guarded exit after the first counting statement
  (ix)   a counting statement inside ( ), $( ), backticks, <( ) or a pipeline
  (x)    a counting helper's name used other than as a command (assigned,
         passed as an argument, inside eval), or a command word that is a
         parameter expansion assigned a helper's name
  (xi)   a row-level SKIP line (an echo/printf whose text has ': SKIP (',
         ': SKIP' at its end, a line ending SKIPPED, or one starting 'SKIP:')
         without one SKIP=$((SKIP + 1)) and one PASS=$((PASS + 1)) in the same
         branch; and a SKIP increment anywhere else
  (xii)  in a row that can SKIP (an if/case with a SKIP arm, or a counting
         helper with a SKIP branch, or the rest of a body after a SKIP arm that
         ends in continue/break/return/exit, up to the next counting
         statement), a PASS path that prints no ': PASS' line:
         a PASS + 1 with no ': PASS' echo in its branch, or a call to a
         resolving helper that does not print ': PASS' on every PASS path
  (xiii) a count that does not resolve exactly once on every path: per
         top-level row, per counting-helper body and per loop iteration,
         v = resolutions - counts must be 0 on every path that does not end
         in exit (resolutions: PASS + 1, FAIL + 1, a resolving helper call;
         a counting helper call balances itself); a partial resolver (its
         definition and every call); a resolution in a subshell, $( ),
         pipeline stage or && / || list; a PASS/FAIL/SKIP write other than
         the canonical + 1 and the top-level inits

Usage: count_sites.py FILE   prints "file:line: (rule) text"
lines, then "count_sites: N reports"; exit 0 when N == 0, 1 otherwise.
       count_sites.py --fixture FILE   checks the reports on FILE equal the set of
(line, rule) pairs marked "# REPORT(rule[,rule])" at line ends (exit 0/1, the
difference printed; an unused fixture-scope ALLOW entry is an EXTRA).
"""
import os
import re
import sys

# ALLOW entries: (rule, fixed text the reported line must contain, reason, scope).
# scope 'suite' applies to tests/run_tests.sh runs, 'fixture' to --fixture runs.
# An entry that matches no report within its own scope is itself a failure.
ALLOW = [
    ('i', 'done < <(MLRC="$MLRC" TMPDIR="$SUITE_TMP" bash "$DIR/nn/run_nn_tests.sh" 2>&1)',
     'the NN block counts one result per line tests/nn/run_nn_tests.sh prints; the producer prints exactly '
     'one PASS/FAIL/SKIP line per row on every host (its producer leg checks the name set)', 'suite'),
    ('xiii', 'if [ $((PASS + FAIL)) -ne "$TOTAL" ]; then',
     'suite_accounting: the row-less counter check before the Results line; its FAIL is not a row and is '
     'not in TOTAL (KernRift has the same check)', 'suite'),
    ('i', 'done < <(fixture_producer)',
     'the fixture twin of the NN block (B4): its while is analysed per iteration by (xiii)', 'fixture'),
]

CANON_RE = re.compile(r'^TOTAL=\$\(\(\s*TOTAL\s*\+\s*1\s*\)\)$')
SKIPINC_RE = re.compile(r'^SKIP=\$\(\(\s*SKIP\s*\+\s*1\s*\)\)$')
PASSINC_RE = re.compile(r'^PASS=\$\(\(\s*PASS\s*\+\s*1\s*\)\)$')
TOTAL_WRITE_TEXT_RE = re.compile(r'(?<![A-Za-z0-9_$])TOTAL\s*(\+\+|--|[-+*/%]?=(?!=))|(\(\(|\blet\s+)\s*TOTAL\b')
NAME_RE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*$')
ASSIGN_RE = re.compile(r'^([A-Za-z_][A-Za-z0-9_]*)(\[[^]]*\])?(\+?=)(.*)$', re.S)
KEYWORDS = {'if', 'then', 'elif', 'else', 'fi', 'while', 'until', 'for', 'do', 'done',
            'case', 'esac', 'in', 'function', '{', '}', '!', '[[', 'select', 'time'}


class ParseError(Exception):
    pass


class Word:
    def __init__(self, text, line):
        self.text = text          # raw text as written
        self.line = line
        self.param = False        # contains a $name / ${...} expansion
        self.cmdsub = False       # contains $( ), backticks or <( ) >( )
        self.glob = False         # unquoted * ? [
        self.quoted = False
        self.strings = []         # (literal string text, line) from quotes
        self.subs = []            # parsed command substitutions: (List, kind, line)

    def __repr__(self):
        return 'W(%r)' % self.text


class Node:
    def __init__(self, kind, line, **kw):
        self.kind = kind
        self.line = line
        self.__dict__.update(kw)


class Parser:
    """A recursive-descent parser for the subset of bash the suite uses."""

    def __init__(self, text, line=1):
        self.s = text
        self.i = 0
        self.line = line
        self.pending = []         # heredocs waiting for the next newline
        self.peeked = None

    # ---- character level -------------------------------------------------
    def ch(self, k=0):
        j = self.i + k
        return self.s[j] if j < len(self.s) else ''

    def adv(self, n=1):
        for _ in range(n):
            if self.i < len(self.s):
                if self.s[self.i] == '\n':
                    self.line += 1
                self.i += 1

    def read_heredocs(self):
        for hd in self.pending:
            start_line = self.line
            body = []
            while self.i < len(self.s):
                j = self.s.find('\n', self.i)
                if j < 0:
                    j = len(self.s)
                ln = self.s[self.i:j]
                self.adv(j - self.i + (1 if j < len(self.s) else 0))
                test = ln.lstrip('\t') if hd['strip'] else ln
                if test == hd['delim']:
                    break
                body.append(ln)
            hd['body'] = '\n'.join(body)
            hd['body_line'] = start_line
        self.pending = []

    def skip_blank(self):
        while True:
            c = self.ch()
            if c in (' ', '\t'):
                self.adv()
            elif c == '\\' and self.ch(1) == '\n':
                self.adv(2)
            elif c == '#':
                while self.ch() not in ('\n', ''):
                    self.adv()
            else:
                return

    # ---- tokens ------------------------------------------------------------
    def peek(self, cmdpos=False):
        if self.peeked is None:
            self.peeked = self._tok(cmdpos)
        return self.peeked

    def take(self, cmdpos=False):
        t = self.peek(cmdpos)
        self.peeked = None
        return t

    def _tok(self, cmdpos):
        self.skip_blank()
        line = self.line
        c = self.ch()
        if c == '':
            return ('EOF', None, line)
        if c == '\n':
            self.adv()
            if self.pending:
                self.read_heredocs()
            return ('NL', None, line)
        for op in (';;&', ';;', ';&', '&&', '||', '|&', '&>>', '&>', '>>', '>|', '<<<', '<<-', '<<',
                   '<>', '<&', '>&'):
            if self.s.startswith(op, self.i):
                if op in ('<<', '<<-') and self.s.startswith('<<<', self.i):
                    continue
                self.adv(len(op))
                return ('OP', op, line)
        if c in ('<', '>') and self.ch(1) == '(':
            return ('WORD', self.word(), line)
        if c == '(' and self.ch(1) == '(' and cmdpos:
            # arithmetic command (( ... ))
            j = self.match_parens(self.i + 1)
            if j is not None and self.s.startswith('))', j):
                text = self.s[self.i:j + 2]
                self.adv(j + 2 - self.i)
                return ('ARITH', text, line)
        if c in ';&|()<>':
            self.adv()
            return ('OP', c, line)
        if c.isdigit():
            j = self.i
            while j < len(self.s) and self.s[j].isdigit():
                j += 1
            if j < len(self.s) and self.s[j] in '<>':
                self.adv(j - self.i)
                t = self._tok(False)
                return t
        return ('WORD', self.word(), line)

    def match_parens(self, j):
        """j at '(' ; return index of the matching ')' (quotes skipped)."""
        depth = 0
        s = self.s
        while j < len(s):
            c = s[j]
            if c == '\\':
                j += 2
                continue
            if c == "'":
                k = s.find("'", j + 1)
                if k < 0:
                    return None
                j = k + 1
                continue
            if c == '"':
                j = self.skip_dq(j)
                continue
            if c == '(':
                depth += 1
            elif c == ')':
                depth -= 1
                if depth == 0:
                    return j
            j += 1
        return None

    def skip_dq(self, j):
        s = self.s
        j += 1
        while j < len(s) and s[j] != '"':
            if s[j] == '\\':
                j += 2
                continue
            if s.startswith('$(', j) and not s.startswith('$((', j):
                k = self.match_parens(j + 1)
                j = (k + 1) if k is not None else len(s)
                continue
            if s[j] == '`':
                k = j + 1
                while k < len(s) and s[k] != '`':
                    k += 2 if s[k] == '\\' else 1
                j = k + 1
                continue
            j += 1
        return j + 1

    # ---- words -------------------------------------------------------------
    def word(self):
        w = Word('', self.line)
        start = self.i
        s = self.s
        while True:
            c = self.ch()
            if c == '' or c in ' \t\n;&|()<>':
                if c == '(' and (self.s[start:self.i].endswith('=') or self.s[start:self.i] == '') \
                        and ASSIGN_RE.match(self.s[start:self.i] + 'x'):
                    # array assignment a=( ... )
                    j = self.match_parens(self.i)
                    if j is None:
                        raise ParseError('unclosed array assignment at line %d' % self.line)
                    self.adv(j + 1 - self.i)
                    continue
                if c in '<>' and self.ch(1) == '(' and self.i == start:
                    self.adv(2)
                    sub = self.sub_parse(')')
                    w.subs.append((sub, 'procsub', w.line))
                    w.cmdsub = True
                    continue
                break
            if c == '\\':
                if self.ch(1) == '\n':
                    self.adv(2)
                    continue
                self.adv(2)
                w.quoted = True
                continue
            if c == "'":
                j = s.find("'", self.i + 1)
                if j < 0:
                    raise ParseError("unclosed ' at line %d" % self.line)
                w.strings.append((s[self.i + 1:j], self.line))
                w.quoted = True
                self.adv(j + 1 - self.i)
                continue
            if c == '$' and self.ch(1) == "'":
                j = self.i + 2
                while j < len(s) and s[j] != "'":
                    j += 2 if s[j] == '\\' else 1
                w.strings.append((s[self.i + 2:j], self.line))
                w.quoted = True
                self.adv(j + 1 - self.i)
                continue
            if c == '"' or (c == '$' and self.ch(1) == '"'):
                if c == '$':
                    self.adv()
                self.dquote(w)
                continue
            if c == '$':
                self.dollar(w)
                continue
            if c == '`':
                self.backtick(w)
                continue
            if c in '*?[':
                w.glob = True
            self.adv()
        w.text = s[start:self.i]
        return w

    def dquote(self, w):
        # at the opening "
        w.quoted = True
        self.adv()
        lit = []
        lit_line = self.line
        while True:
            c = self.ch()
            if c == '':
                raise ParseError('unclosed " (opened at line %d)' % lit_line)
            if c == '"':
                self.adv()
                break
            if c == '\\':
                lit.append(self.s[self.i:self.i + 2])
                self.adv(2)
                continue
            if c == '$':
                if lit:
                    w.strings.append((''.join(lit), lit_line))
                    lit = []
                self.dollar(w)
                lit_line = self.line
                continue
            if c == '`':
                self.backtick(w)
                continue
            lit.append(c)
            self.adv()
        if lit:
            w.strings.append((''.join(lit), lit_line))

    def dollar(self, w):
        s = self.s
        if s.startswith('$((', self.i):
            j = self.match_parens(self.i + 1)
            if j is None:
                raise ParseError('unclosed $(( at line %d' % self.line)
            w.param = True if re.search(r'\$', s[self.i + 3:j]) else w.param
            self.adv(j + 1 - self.i)
            return
        if s.startswith('$(', self.i):
            line = self.line
            self.adv(2)
            sub = self.sub_parse(')')
            w.subs.append((sub, 'cmdsub', line))
            w.cmdsub = True
            return
        if s.startswith('${', self.i):
            depth = 0
            j = self.i + 1
            while j < len(s):
                c = s[j]
                if c == '\\':
                    j += 2
                    continue
                if c == "'":
                    j = s.find("'", j + 1) + 1
                    continue
                if c == '"':
                    j = self.skip_dq(j)
                    continue
                if c == '{':
                    depth += 1
                elif c == '}':
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            w.param = True
            self.adv(j + 1 - self.i)
            return
        m = re.match(r'\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!-])', s[self.i:])
        if m:
            w.param = True
            self.adv(len(m.group(0)))
            return
        self.adv()

    def backtick(self, w):
        line = self.line
        j = self.i + 1
        s = self.s
        while j < len(s) and s[j] != '`':
            j += 2 if s[j] == '\\' else 1
        inner = s[self.i + 1:j].replace('\\`', '`').replace('\\\\', '\\')
        self.adv(j + 1 - self.i)
        w.subs.append((Parser(inner, line).parse_program(), 'backtick', line))
        w.cmdsub = True

    def sub_parse(self, close):
        """Parse a list up to the matching ')' of a $( or <( (we are just past the '(')."""
        saved = self.peeked
        self.peeked = None
        lst = self.parse_list(terms={')'})
        t = self.take()
        if t[0] != 'OP' or t[1] != ')':
            raise ParseError('unclosed $( at line %d' % t[2])
        self.peeked = saved
        return lst

    # ---- grammar -------------------------------------------------------------
    def parse_program(self):
        lst = self.parse_list(terms=set())
        t = self.peek()
        if t[0] != 'EOF':
            raise ParseError('unexpected %r at line %d' % (t[1], t[2]))
        return lst

    def skip_nl(self):
        while self.peek(True)[0] == 'NL':
            self.take(True)

    def at_term(self, terms):
        t = self.peek(True)
        if t[0] == 'EOF':
            return True
        if t[0] == 'OP' and t[1] in terms:
            return True
        if t[0] == 'WORD' and t[1].text in terms and not t[1].quoted:
            return True
        return False

    def parse_list(self, terms):
        items = []
        line = self.line
        while True:
            self.skip_nl()
            if self.at_term(terms):
                break
            t = self.peek(True)
            if t[0] == 'OP' and t[1] in (';', ';;', ';&', ';;&') and not (t[1] in terms):
                self.take(True)
                continue
            items.append(self.parse_andor(terms))
            t = self.peek(False)
            if t[0] == 'OP' and t[1] in (';', '&'):
                self.take(False)
            elif t[0] == 'NL':
                self.take(False)
        return Node('list', line, items=items)

    def parse_andor(self, terms):
        first = self.parse_pipeline(terms)
        parts = [first]
        ops = []
        while True:
            t = self.peek(False)
            if t[0] == 'OP' and t[1] in ('&&', '||'):
                self.take(False)
                ops.append(t[1])
                self.skip_nl()
                parts.append(self.parse_pipeline(terms))
            else:
                break
        if not ops:
            return first
        return Node('andor', first.line, parts=parts, ops=ops)

    def parse_pipeline(self, terms):
        t = self.peek(True)
        neg = False
        if t[0] == 'WORD' and t[1].text == '!' and not t[1].quoted:
            self.take(True)
            neg = True
        cmds = [self.parse_command(terms)]
        while True:
            t = self.peek(False)
            if t[0] == 'OP' and t[1] in ('|', '|&'):
                self.take(False)
                self.skip_nl()
                cmds.append(self.parse_command(terms))
            else:
                break
        if len(cmds) == 1 and not neg:
            return cmds[0]
        return Node('pipeline', cmds[0].line, cmds=cmds, neg=neg)

    def expect_word(self, text):
        self.skip_nl()
        t = self.take(True)
        if not (t[0] == 'WORD' and t[1].text == text):
            raise ParseError('expected %r at line %d, got %r' % (text, t[2], t[1].text if t[0] == 'WORD' else t[1]))

    def parse_redirs(self, node):
        while True:
            t = self.peek(False)
            if t[0] == 'OP' and t[1] in ('<', '>', '>>', '>|', '<>', '<&', '>&', '&>', '&>>', '<<<', '<<', '<<-'):
                self.take(False)
                tgt = self.take(False)
                if tgt[0] != 'WORD':
                    raise ParseError('redirection without a target at line %d' % t[2])
                node.redirs.append((t[1], tgt[1]))
                if t[1] in ('<<', '<<-'):
                    d = tgt[1]
                    delim = re.sub(r'''['"\\]''', '', d.text)
                    hd = {'delim': delim, 'strip': t[1] == '<<-', 'quoted': d.quoted, 'line': t[2]}
                    self.pending.append(hd)
                    node.heredocs.append(hd)
                for sub in tgt[1].subs:
                    node.subs_in_redirs.append(sub)
            else:
                break

    def parse_command(self, terms):
        t = self.peek(True)
        line = t[2]
        if t[0] == 'ARITH':
            self.take(True)
            n = Node('arith', line, text=t[1], redirs=[], heredocs=[], subs_in_redirs=[])
            self.parse_redirs(n)
            return n
        if t[0] == 'OP' and t[1] == '(':
            self.take(True)
            body = self.parse_list(terms={')'})
            c = self.take(True)
            if c[1] != ')':
                raise ParseError('unclosed ( at line %d' % line)
            n = Node('subshell', line, body=body, redirs=[], heredocs=[], subs_in_redirs=[])
            self.parse_redirs(n)
            return n
        if t[0] == 'WORD' and not t[1].quoted:
            kw = t[1].text
            if kw == 'if':
                return self.parse_if()
            if kw in ('while', 'until'):
                self.take(True)
                cond = self.parse_list(terms={'do'})
                self.expect_word('do')
                body = self.parse_list(terms={'done'})
                self.expect_word('done')
                n = Node('loop', line, loop=kw, cond=cond, body=body, redirs=[], heredocs=[], subs_in_redirs=[],
                         end=self.line)
                self.parse_redirs(n)
                return n
            if kw == 'for':
                return self.parse_for()
            if kw == 'case':
                return self.parse_case()
            if kw == '{':
                self.take(True)
                body = self.parse_list(terms={'}'})
                self.expect_word('}')
                n = Node('brace', line, body=body, redirs=[], heredocs=[], subs_in_redirs=[])
                self.parse_redirs(n)
                return n
            if kw == 'function':
                self.take(True)
                nm = self.take(False)[1].text
                nm = nm[:-2] if nm.endswith('()') else nm
                t2 = self.peek(False)
                if t2[0] == 'OP' and t2[1] == '(':
                    self.take(False)
                    self.take(False)
                self.skip_nl()
                body = self.parse_command(terms)
                return Node('func', line, name=nm, body=body)
            if kw == '[[':
                return self.parse_dbracket()
        return self.parse_simple(terms)

    def parse_dbracket(self):
        t = self.take(True)
        line = t[2]
        words = [t[1]]
        while True:
            t = self.take(False)
            if t[0] == 'EOF':
                raise ParseError('unclosed [[ at line %d' % line)
            if t[0] == 'WORD':
                words.append(t[1])
                if t[1].text == ']]':
                    break
            elif t[0] == 'OP':
                words.append(Word(t[1], t[2]))
        n = Node('simple', line, assigns=[], words=words, redirs=[], heredocs=[], subs_in_redirs=[])
        self.parse_redirs(n)
        return n

    def parse_if(self):
        t = self.take(True)
        line = t[2]
        arms = []
        cond = self.parse_list(terms={'then'})
        self.expect_word('then')
        body = self.parse_list(terms={'elif', 'else', 'fi'})
        arms.append((cond, body))
        els = None
        while True:
            self.skip_nl()
            t = self.take(True)
            if t[1].text == 'elif':
                cond = self.parse_list(terms={'then'})
                self.expect_word('then')
                body = self.parse_list(terms={'elif', 'else', 'fi'})
                arms.append((cond, body))
            elif t[1].text == 'else':
                els = self.parse_list(terms={'fi'})
                self.expect_word('fi')
                break
            elif t[1].text == 'fi':
                break
            else:
                raise ParseError('bad if at line %d' % line)
        n = Node('if', line, arms=arms, els=els, redirs=[], heredocs=[], subs_in_redirs=[])
        self.parse_redirs(n)
        return n

    def parse_for(self):
        t = self.take(True)
        line = t[2]
        t = self.peek(True)
        if t[0] == 'ARITH':
            self.take(True)
            var, words = None, None
        else:
            var = self.take(False)[1].text
            words = None
            self.skip_blank()
            t = self.peek(False)
            if t[0] == 'NL':
                self.take(False)
                self.skip_nl()
                t = self.peek(True)
            if t[0] == 'WORD' and t[1].text == 'in':
                self.take(False)
                words = []
                while True:
                    t = self.peek(False)
                    if t[0] == 'WORD':
                        words.append(self.take(False)[1])
                    else:
                        break
        t = self.peek(False)
        if t[0] == 'OP' and t[1] == ';':
            self.take(False)
        self.expect_word('do')
        body = self.parse_list(terms={'done'})
        self.expect_word('done')
        n = Node('for', line, var=var, words=words, body=body, redirs=[], heredocs=[], subs_in_redirs=[])
        self.parse_redirs(n)
        return n

    def parse_case(self):
        t = self.take(True)
        line = t[2]
        subj = self.take(False)[1]
        self.skip_nl()
        self.expect_word('in')
        branches = []
        while True:
            self.skip_nl()
            t = self.peek(True)
            if t[0] == 'WORD' and t[1].text == 'esac':
                self.take(True)
                break
            if t[0] == 'OP' and t[1] == '(':
                self.take(True)
            pats = []
            while True:
                t = self.take(False)
                if t[0] == 'WORD':
                    pats.append(t[1])
                elif t[0] == 'OP' and t[1] == '|':
                    continue
                elif t[0] == 'OP' and t[1] == ')':
                    break
                else:
                    raise ParseError('bad case pattern at line %d' % t[2])
            body = self.parse_list(terms={';;', ';&', ';;&', 'esac'})
            branches.append((pats, body))
            t = self.peek(True)
            if t[0] == 'OP' and t[1] in (';;', ';&', ';;&'):
                self.take(True)
        n = Node('case', line, subj=subj, branches=branches, redirs=[], heredocs=[], subs_in_redirs=[])
        self.parse_redirs(n)
        return n

    def parse_simple(self, terms):
        line = self.peek(True)[2]
        n = Node('simple', line, assigns=[], words=[], redirs=[], heredocs=[], subs_in_redirs=[])
        while True:
            t = self.peek(not n.words and True)
            if t[0] == 'WORD':
                if not n.words and t[1].text in terms and not t[1].quoted:
                    break
                w = self.take(False)[1]
                if not n.words and ASSIGN_RE.match(w.text) and not w.text.startswith('='):
                    n.assigns.append(w)
                else:
                    n.words.append(w)
                # function definition: name ( )
                if len(n.words) == 1 and not n.assigns:
                    t2 = self.peek(False)
                    if t2[0] == 'OP' and t2[1] == '(' and NAME_RE.match(w.text.replace('-', '_').replace(':', '_')):
                        save_i, save_line = self.i, self.line
                        self.take(False)
                        t3 = self.peek(False)
                        if t3[0] == 'OP' and t3[1] == ')':
                            self.take(False)
                            self.skip_nl()
                            body = self.parse_command(terms)
                            return Node('func', line, name=w.text, body=body)
                        raise ParseError('unexpected ( after %s at line %d' % (w.text, line))
            elif t[0] == 'OP' and t[1] in ('<', '>', '>>', '>|', '<>', '<&', '>&', '&>', '&>>', '<<<', '<<', '<<-'):
                self.parse_redirs(n)
            else:
                break
        return n


# ---- analysis ------------------------------------------------------------------
class Ctx:
    def __init__(self, frames=(), func=None):
        self.frames = list(frames)   # 'if','case','while','until','for','sub','pipe','andor','func','brace'
        self.func = func

    def push(self, f, func=None, node=None):
        c = Ctx(self.frames + [f], func if func is not None else self.func)
        c.nodes = getattr(self, 'nodes', []) + [node]
        return c


def walk_words(node):
    """Yield every Word a node holds directly (not in nested commands)."""
    if node.kind == 'simple':
        for w in node.assigns + node.words:
            yield w
    for op, w in getattr(node, 'redirs', []):
        yield w
    if node.kind == 'for' and node.words:
        for w in node.words:
            yield w
    if node.kind == 'case':
        yield node.subj
        for pats, _ in node.branches:
            for w in pats:
                yield w


def children(node):
    """(child list-or-node, frame label) pairs."""
    k = node.kind
    if k == 'list':
        return [(it, None) for it in node.items]
    if k == 'andor':
        return [(p, 'andor') for p in node.parts]
    if k == 'pipeline':
        return [(c, 'pipe' if len(node.cmds) > 1 else None) for c in node.cmds]
    if k == 'if':
        out = []
        for cond, body in node.arms:
            out.append((cond, 'if'))
            out.append((body, 'if'))
        if node.els is not None:
            out.append((node.els, 'if'))
        return out
    if k == 'loop':
        return [(node.cond, node.loop), (node.body, node.loop)]
    if k == 'for':
        return [(node.body, 'for')]
    if k == 'case':
        return [(b, 'case') for _, b in node.branches]
    if k in ('brace',):
        return [(node.body, None)]
    if k == 'subshell':
        return [(node.body, 'sub')]
    if k == 'func':
        return [(node.body, 'func')]
    return []


class Checker:
    def __init__(self):
        self.reports = []        # (file, line, rule, text)
        self.helpers = set()
        self.funcs = {}          # name -> list of (file, node, ctx frames)
        self.files = []          # (path, text, tree)
        self.anchors = {}        # report -> an extra line its ALLOW entry may match (a loop's done line)

    def rep(self, f, line, rule, why, anchor=None):
        self.reports.append((f, line, rule, why))
        if anchor:
            self.anchors[(f, line, rule, why)] = anchor

    # -- helper discovery: a fixpoint over the call graph --
    def collect_funcs(self, node, f, frames):
        if node.kind == 'func':
            self.funcs.setdefault(node.name, []).append((f, node, list(frames)))
        for ch, fr in children(node):
            self.collect_funcs(ch, f, frames + ([fr] if fr else []))
        for w in walk_words(node):
            for sub, kind, line in w.subs:
                self.collect_funcs(sub, f, frames + ['sub'])

    def body_counts(self, node, names):
        """True if the subtree has a canonical increment or a call to one of names."""
        if node.kind == 'simple':
            if self.is_canon_simple(node):
                return True
            if node.words and node.words[0].text in names:
                return True
        if node.kind == 'func':
            return False          # a nested definition is not a call
        for ch, _ in children(node):
            if self.body_counts(ch, names):
                return True
        for w in walk_words(node):
            for sub, kind, line in w.subs:
                if self.body_counts(sub, names):
                    return True
        return False

    @staticmethod
    def is_canon_simple(node):
        return node.kind == 'simple' and not node.words and len(node.assigns) == 1 \
            and CANON_RE.match(re.sub(r'\s+', ' ', node.assigns[0].text))

    def is_counting(self, node):
        if node.kind != 'simple':
            return False
        if self.is_canon_simple(node):
            return True
        return bool(node.words) and node.words[0].text in self.helpers

    def discover_helpers(self):
        changed = True
        while changed:
            changed = False
            for name, defs in self.funcs.items():
                if name in self.helpers:
                    continue
                if any(self.body_counts(n.body, self.helpers) for _, n, _ in defs):
                    self.helpers.add(name)
                    changed = True

    # -- the rules --
    def check(self):
        for f, text, tree in self.files:
            self.collect_funcs(tree, f, [])
        self.discover_helpers()
        for name in sorted(self.helpers):
            defs = self.funcs[name]
            if len(defs) > 1:
                for f, n, _ in defs[1:]:
                    self.rep(f, n.line, 'ii', 'counting helper %s defined %d times' % (name, len(defs)))
            for f, n, frames in defs:
                if any(fr in ('if', 'case', 'while', 'until', 'for', 'andor', 'pipe', 'sub') for fr in frames):
                    self.rep(f, n.line, 'ii', 'counting helper %s defined inside a conditional or loop' % name)
                body = n.body.body if n.body.kind in ('brace', 'subshell') else n.body
                items = body.items if body.kind == 'list' else [body]
                if not items or not self.is_counting(items[0]):
                    self.rep(f, n.line, 'ii', 'counting helper %s: its count is not its first statement' % name)
        self.init_seen = 0
        self.first_count_seen = False

        def hv(n):
            if n.kind == 'simple':
                for w in n.assigns:
                    m = ASSIGN_RE.match(w.text)
                    if m and m.group(4).strip('\'"') in self.helpers:
                        self.helper_vars.add(m.group(1))
            for ch, _ in children(n):
                hv(ch)
        for f, text, tree in self.files:
            hv(tree)
        for f, text, tree in self.files:
            self.visit(tree, f, Ctx(), top=True)
            self.check_strings(tree, f)
            self.check_skips(tree, f)
        self.check_xiii()
        self.check_xii()
        if self.init_seen == 0:
            self.rep(self.files[0][0], 1, 'iii', 'the top-level init TOTAL=0 appears %d times, want 1' % self.init_seen)

    def visit(self, node, f, ctx, top=False):
        k = node.kind
        if k == 'list':
            self.visit_body(node, f, ctx, top)
            return
        if k == 'func':
            self.visit(node.body, f, ctx.push('func', func=node.name), top=False)
            return
        if k == 'simple':
            self.check_simple(node, f, ctx, top)
        if k == 'arith':
            if re.search(r'\bTOTAL\b', node.text):
                self.rep(f, node.line, 'iii', 'a TOTAL write in an arithmetic command: %s' % node.text[:60])
        if k == 'for' and node.words is not None and self.body_counts(node.body, self.helpers):
            bad = [w.text for w in node.words if w.param or w.cmdsub or w.glob]
            if bad:
                self.rep(f, node.line, 'iv', 'a counting for loop over a non-literal word list: %s' % ' '.join(bad)[:80])
        for ch, fr in children(node):
            self.visit(ch, f, ctx.push(fr, node=node) if fr else ctx, top=(top and k in ('brace',)))
        for w in walk_words(node):
            for sub, kind, line in w.subs:
                self.visit(sub, f, ctx.push('sub'))
        for sub in getattr(node, 'subs_in_redirs', []):
            self.visit(sub[0], f, ctx.push('sub'))

    def visit_body(self, lst, f, ctx, top):
        # rule (viii): an early exit before a counting statement in the same body
        items = lst.items
        is_body = top or (ctx.frames and ctx.frames[-1] in ('for', 'func'))
        if is_body:
            exits = []
            for idx, it in enumerate(items):
                cnt = self.first_counting_line(it)
                if cnt is not None and idx > 0 and exits and not top:
                    self.rep(f, cnt, 'viii', 'a counting statement after a %s on line %d in the same body' % exits[0])
                if top and self.first_count_seen:
                    for ln, word in self.guarded_exits(it):
                        self.rep(f, ln, 'viii', 'a guarded %s at top level after the first counting statement' % word)
                if top and cnt is not None:
                    self.first_count_seen = True
                exits.extend((w, ln) for ln, w in self.exit_words(it) if not top)
        for it in items:
            self.visit(it, f, ctx, top)

    def first_counting_line(self, node):
        if self.is_counting(node):
            return node.line
        if node.kind == 'func':
            return None
        for ch, _ in children(node):
            r = self.first_counting_line(ch)
            if r is not None:
                return r
        return None

    def exit_words(self, node):
        out = []
        if node.kind == 'simple' and node.words and node.words[0].text in ('continue', 'break', 'return', 'exit') \
                and not node.words[0].quoted:
            out.append((node.line, node.words[0].text))
        if node.kind == 'func':
            return out
        for ch, _ in children(node):
            out.extend(self.exit_words(ch))
        return out

    def guarded_exits(self, node):
        out = []

        def rec(n, guarded):
            if n.kind == 'simple' and n.words and n.words[0].text == 'exit' and guarded:
                out.append((n.line, 'exit'))
            if n.kind in ('func', 'subshell'):
                return
            for ch, fr in children(n):
                rec(ch, guarded or fr in ('if', 'case', 'andor', 'while', 'until', 'for'))
        rec(node, False)
        return out

    def check_simple(self, node, f, ctx, top):
        frames = ctx.frames
        counting = self.is_counting(node)
        # TOTAL writes
        for w in node.assigns:
            m = ASSIGN_RE.match(w.text)
            if m and m.group(1) == 'TOTAL':
                norm = re.sub(r'\s+', ' ', w.text)
                if CANON_RE.match(norm) and not node.words:
                    continue
                if w.text == 'TOTAL=0' and top and not frames and not node.words:
                    self.init_seen += 1
                    if self.init_seen > 1:
                        self.rep(f, node.line, 'iii', 'a second top-level init TOTAL=0')
                    continue
                self.rep(f, node.line, 'iii', 'a TOTAL write that is not the canonical increment: %s' % w.text[:60])
        if node.words:
            cmd = node.words[0].text
            args = [w.text for w in node.words[1:]]
            if cmd in ('declare', 'typeset', 'export', 'local', 'readonly', 'read', 'let', 'unset') and \
                    any(re.match(r'^(-\S+\s*)*TOTAL\b', a) or re.match(r'^TOTAL\b', a) for a in args):
                self.rep(f, node.line, 'iii', 'a TOTAL write by %s' % cmd)
            if cmd == 'printf' and len(args) >= 2 and args[0] == '-v' and args[1] == 'TOTAL':
                self.rep(f, node.line, 'iii', 'a TOTAL write by printf -v')
            if cmd == ':' and any(re.search(r'\bTOTAL\s*([-+*/%]?=|\+\+|--)', a) for a in args):
                self.rep(f, node.line, 'iii', 'a TOTAL write in an arithmetic expansion')
            if cmd == 'eval':
                for a in node.words[1:]:
                    if TOTAL_WRITE_TEXT_RE.search(a.text):
                        self.rep(f, node.line, 'vi', 'TOTAL written inside an eval argument')
                    if any(re.search(r'(^|[^A-Za-z0-9_])%s([^A-Za-z0-9_]|$)' % re.escape(h), a.text) for h in self.helpers):
                        self.rep(f, node.line, 'x', 'a counting helper called through eval')
            # (x): a helper name as an argument or assignment value
            for a in node.words[1:]:
                if a.text in self.helpers and cmd not in ('eval', 'declare', 'typeset', 'unset', 'command', 'type'):
                    self.rep(f, node.line, 'x', 'counting helper %s passed as an argument to %s' % (a.text, cmd))
            if node.words[0].param and not node.words[0].quoted:
                if node.words[0].text.strip('${}') in self.helper_vars:
                    self.rep(f, node.line, 'x', 'a command word %s that names a counting helper' % node.words[0].text)
        for w in node.assigns:
            m = ASSIGN_RE.match(w.text)
            if m and m.group(4).strip('\'"') in self.helpers:
                self.rep(f, node.line, 'x', 'counting helper %s assigned to %s' % (m.group(4), m.group(1)))
        if not counting:
            return
        what = 'the canonical increment' if self.is_canon_simple(node) else 'a call to %s' % node.words[0].text
        own = ctx.func is not None and ctx.func in self.helpers and not any(
            fr in ('if', 'case', 'while', 'until', 'for', 'andor', 'pipe', 'sub') for fr in frames[frames.index('func') + 1:] if 'func' in frames)
        for fi, fr in enumerate(frames):
            if fr in ('if', 'case', 'while', 'until'):
                if own:
                    break
                anc = getattr(ctx, 'nodes', [None] * len(frames))[fi]
                self.rep(f, node.line, 'i', '%s inside %s' % (what, {'if': 'an if/elif/else', 'case': 'a case branch'}.get(fr, 'a %s loop' % fr)),
                         anchor=getattr(anc, 'end', None))
                break
        if 'andor' in frames:
            self.rep(f, node.line, 'vii', '%s in an && / || list' % what)
        if 'pipe' in frames or 'sub' in frames:
            self.rep(f, node.line, 'ix', '%s in a subshell, command substitution or pipeline' % what)

    # (vi): TOTAL written inside a string or heredoc
    def check_strings(self, tree, f):
        def rec(n):
            for w in walk_words(n):
                for s, line in w.strings:
                    if TOTAL_WRITE_TEXT_RE.search(s):
                        self.rep(f, line, 'vi', 'TOTAL written inside a string: %s' % s.strip()[:60])
                for sub, kind, line in w.subs:
                    rec(sub)
            for hd in getattr(n, 'heredocs', []):
                for k, ln in enumerate(hd.get('body', '').split('\n')):
                    if TOTAL_WRITE_TEXT_RE.search(ln):
                        self.rep(f, hd.get('body_line', hd['line']) + k, 'vi', 'TOTAL written inside a heredoc: %s' % ln.strip()[:60])
            for sub in getattr(n, 'subs_in_redirs', []):
                rec(sub[0])
            for ch, _ in children(n):
                rec(ch)
        rec(tree)

    # (xi): SKIP accounting, per branch (a list is one branch)
    SKIP_TEXT = re.compile(r': SKIP \(|: SKIP$|SKIPPED$|^SKIP:')

    def is_skip_echo(self, node):
        if node.kind != 'simple' or not node.words or node.words[0].text not in ('echo', 'printf'):
            return False
        text = ' '.join(w.text for w in node.words[1:])
        lit = re.sub(r'''^['"]|['"]$''', '', text.strip())
        if ': PASS' in lit:
            return False
        lit = lit.strip().strip('"\'')
        return bool(self.SKIP_TEXT.search(lit.split('\\n')[0].rstrip()) or re.search(r': SKIP \(', lit))

    def check_skips(self, tree, f):
        def rec(n):
            if n.kind == 'list':
                direct = [it for it in n.items]
                skips = [it for it in direct if self.is_skip_echo(it)]
                sk = [it for it in direct if it.kind == 'simple' and not it.words and len(it.assigns) == 1
                      and SKIPINC_RE.match(re.sub(r'\s+', ' ', it.assigns[0].text))]
                ps = [it for it in direct if it.kind == 'simple' and not it.words and len(it.assigns) == 1
                      and PASSINC_RE.match(re.sub(r'\s+', ' ', it.assigns[0].text))]
                if skips:
                    for s in skips:
                        if len(sk) != 1 or len(ps) < 1:
                            self.rep(f, s.line, 'xi', 'a SKIP line without one SKIP + 1 and a PASS + 1 in its branch '
                                     '(SKIP + 1: %d, PASS + 1: %d)' % (len(sk), len(ps)))
                elif sk:
                    for s in sk:
                        self.rep(f, s.line, 'xi', 'a SKIP + 1 in a branch with no SKIP line')
                # nested skip echos inside && lists are also SKIP lines
                for it in direct:
                    if it.kind == 'andor':
                        for p in it.parts:
                            if self.is_skip_echo(p):
                                self.rep(f, p.line, 'xi', 'a SKIP line in an && / || list')
            for ch, _ in children(n):
                rec(ch)
            for w in walk_words(n):
                for sub, kind, line in w.subs:
                    rec(sub)
        rec(tree)


    # ---- (xiii): exactly one result per count -------------------------------
    # An outcome is (v, end): v = resolutions - counts so far (clamped to [-3, 3]),
    # end in (None, 'ret', 'exit', 'brk').
    PASSFAIL_RE = re.compile(r'^(PASS|FAIL)=\$\(\(\s*(PASS|FAIL)\s*\+\s*1\s*\)\)$')

    def res_of_simple(self, node):
        """(delta set, kind) for one simple command."""
        if node.kind != 'simple':
            return {0}
        d = 0
        for w in node.assigns:
            norm = re.sub(r'\s+', ' ', w.text)
            m = self.PASSFAIL_RE.match(norm)
            if m and m.group(1) == m.group(2) and not node.words:
                d += 1
            elif CANON_RE.match(norm) and not node.words:
                d -= 1
        if node.words:
            cmd = node.words[0].text
            if cmd in self.helpers:
                return {d}
            summ = self.summ.get(cmd)
            if summ is not None:
                if getattr(self, 'partial', None) and cmd in self.partial:
                    return {d + 1}
                return {d + x for x in summ}
        return {d}

    @staticmethod
    def clamp(v):
        return max(-3, min(3, v))

    def seq(self, outs, deltas_or_outs, is_outs=False):
        r = set()
        for v, e in outs:
            if e is not None:
                r.add((v, e))
                continue
            if is_outs:
                for v2, e2 in deltas_or_outs:
                    r.add((self.clamp(v + v2), e2))
            else:
                for dv in deltas_or_outs:
                    r.add((self.clamp(v + dv), None))
        return r

    def flow(self, node, f, start, ctx):
        """Outcomes of running node from outcome set start."""
        k = node.kind
        if k == 'list':
            cur = start
            for it in node.items:
                cur = self.flow(it, f, cur, ctx)
            return cur
        if k == 'simple':
            sd = self.sub_resolutions(node, f)
            out = self.seq(start, {x + sd for x in self.res_of_simple(node)})
            if node.words and not node.words[0].quoted:
                w0 = node.words[0].text
                if w0 in ('return', 'exit', 'break', 'continue'):
                    e = {'return': 'ret', 'exit': 'exit'}.get(w0, 'brk')
                    out = {(v, e) if x is None else (v, x) for v, x in out}
            return out
        if k == 'func':
            return start
        if k in ('subshell', 'pipeline') and (k == 'subshell' or len(node.cmds) > 1):
            body = [node.body] if k == 'subshell' else node.cmds
            d = 0
            for b in body:
                if self.resolves_in(b):
                    self.rep(f, b.line, 'xiii', 'a resolution in a subshell or pipeline stage (it is lost)')
                    d += self.resolutions_only(b)
            return self.seq(start, {d})
        if k == 'pipeline':
            return self.flow(node.cmds[0], f, start, ctx)
        if k == 'andor':
            cur = self.flow(node.parts[0], f, start, ctx)
            for p in node.parts[1:]:
                if self.resolves_in(p):
                    self.rep(f, p.line, 'xiii', 'a resolution or a resolving/counting call in an && / || list')
                    cur = self.seq(cur, {self.resolutions_only(p)})
                elif not self.body_counts(p, self.helpers):
                    cur = cur | self.flow(p, f, cur, ctx)
            return cur
        if k == 'if':
            out = set()
            cur = start
            for cond, body in node.arms:
                cur = self.flow(cond, f, cur, ctx)
                out |= self.flow(body, f, cur, ctx)
            if node.els is not None:
                out |= self.flow(node.els, f, cur, ctx)
            else:
                out |= cur
            return out
        if k == 'case':
            out = set()
            star = False
            for pats, body in node.branches:
                if any(w.text == '*' for w in pats):
                    star = True
                out |= self.flow(body, f, start, ctx)
            if not star:
                out |= start
            return out
        if k in ('loop', 'for'):
            body = node.body
            pieces = [node.cond, body] if k == 'loop' else [body]
            it = {(0, None)}
            for pc in pieces:
                it = self.flow(pc, f, it, ctx)
            vals = {v for v, e in it if e in (None, 'brk')}
            if vals and vals != {0}:
                self.rep(f, node.line, 'xiii', 'one %s iteration resolves - counts in %s, want {0}' % (
                    node.loop if k == 'loop' else 'for', sorted(vals)), anchor=getattr(node, 'end', None))
            ex = {(self.clamp(v0 + v), e) for v0, e0 in start if e0 is None for v, e in it if e in ('ret', 'exit')}
            return {o for o in start} | ex
        if k == 'brace':
            return self.flow(node.body, f, start, ctx)
        return start

    def resolves_in(self, node, calls_only=False):
        if node.kind == 'simple':
            if node.words and (node.words[0].text in self.helpers or self.summ.get(node.words[0].text, {0}) != {0}):
                return True
            if not calls_only and any(self.PASSFAIL_RE.match(re.sub(r'\s+', ' ', w.text)) for w in node.assigns):
                return True
        if node.kind == 'func':
            return False
        return any(self.resolves_in(ch, calls_only) for ch, _ in children(node))

    def resolutions_only(self, node):
        """The resolutions a subtree would add if every part ran once (counts ignored)."""
        n = 0
        if node.kind == 'simple':
            n += sum(1 for w in node.assigns if self.PASSFAIL_RE.match(re.sub(r'\s+', ' ', w.text)))
            if node.words and node.words[0].text in self.resolvers_now():
                n += 1
        if node.kind == 'func':
            return 0
        return n + sum(self.resolutions_only(ch) for ch, _ in children(node))

    def resolvers_now(self):
        return {k for k, o in self.summ.items() if 1 in o}

    def sub_resolutions(self, node, f):
        d = 0
        for w in walk_words(node):
            for sub, kind, line in w.subs:
                if self.resolves_in(sub):
                    self.rep(f, line, 'xiii', 'a resolution inside a command substitution (it is lost)')
                    d += self.resolutions_only(sub)
        return d

    def func_outcomes(self, n):
        out = self.flow(n.body, None, {(0, None)}, None)
        return {v for v, e in out if e in (None, 'ret', 'brk')}

    def check_xiii(self):
        self.summ = {}
        saved = self.reports
        for _ in range(12):
            self.reports = []
            new = {}
            for name, defs in self.funcs.items():
                if name in self.helpers:
                    continue
                o = self.func_outcomes(defs[0][1])
                if o and o != {0}:
                    new[name] = o
            if new == self.summ:
                break
            self.summ = new
        self.reports = saved
        self.resolvers = {n for n, o in self.summ.items() if o == {1}}
        self.partial = {n for n, o in self.summ.items() if o != {1}}
        for name, defs in sorted(self.funcs.items()):
            for f, n, _ in defs:
                o = self.flow(n.body, f, {(0, None)}, None)
                vals = sorted({v for v, e in o if e in (None, 'ret', 'brk')})
                if name in self.helpers and vals != [0]:
                    self.rep(f, n.line, 'xiii', 'counting helper %s resolves - counts in %s, want [0]' % (name, vals))
                if name in self.partial:
                    self.rep(f, n.line, 'xiii', 'partial resolver %s: resolutions per path %s' % (name, vals))
        # calls to partial resolvers
        def rec(nd, f):
            if nd.kind == 'simple' and nd.words and nd.words[0].text in self.partial:
                self.rep(f, nd.line, 'xiii', 'a call to partial resolver %s' % nd.words[0].text)
            for ch, _ in children(nd):
                rec(ch, f)
            for w in walk_words(nd):
                for sub, kind, line in w.subs:
                    rec(sub, f)
        for f, text, tree in self.files:
            rec(tree, f)
            self.check_rows(tree, f)
            self.check_pf_writes(tree, f, top=True)

    def check_rows(self, tree, f):
        """Top-level rows: v must be 0 at every top-level canonical count and at the end."""
        cur = {(0, None)}
        row = None
        for it in tree.items:
            starts = self.is_canon_simple(it) or (
                it.kind == 'simple' and not it.words and any(CANON_RE.match(re.sub(r'\s+', ' ', w.text)) for w in it.assigns))
            if starts:
                self.row_close(f, row, cur)
                row = it.line
                cur = {(0, None)}
            cur = self.flow(it, f, cur, None)
            over = sorted({v for v, e in cur if e is None and v > 0})
            if over:
                self.rep(f, it.line, 'xiii', 'this top-level statement resolves with no count of its own (v=%s)' % over)
                cur = {(min(v, 0), e) for v, e in cur}
        self.row_close(f, row, cur)

    def row_close(self, f, row, cur):
        vals = sorted({v for v, e in cur if e is None})
        if vals and vals != [0]:
            if row is None:
                self.rep(f, 1, 'xiii', 'resolutions before the first counted row: %s' % vals)
            else:
                self.rep(f, row, 'xiii', 'the row counted here resolves - counts in %s on its paths, want [0]' % vals)

    def check_pf_writes(self, node, f, top=False, frames=()):
        if node.kind == 'simple':
            for w in node.assigns:
                m = ASSIGN_RE.match(w.text)
                if m and m.group(1) in ('PASS', 'FAIL', 'SKIP'):
                    norm = re.sub(r'\s+', ' ', w.text)
                    v = m.group(1)
                    ok = re.match(r'^%s=\$\(\(\s*%s\s*\+\s*1\s*\)\)$' % (v, v), norm) and not node.words
                    if w.text == v + '=0' and top and not frames and not node.words:
                        ok = True
                    if not ok:
                        self.rep(f, node.line, 'xiii', 'a non-canonical %s write: %s' % (v, w.text[:60]))
            if node.words and node.words[0].text in ('declare', 'typeset', 'export', 'local', 'readonly', 'read', 'let', 'unset') \
                    and any(re.match(r'^(PASS|FAIL|SKIP)\b', a.text) for a in node.words[1:]):
                self.rep(f, node.line, 'xiii', 'a PASS/FAIL/SKIP write by %s' % node.words[0].text)
        if node.kind == 'arith' and re.search(r'\b(PASS|FAIL|SKIP)\b\s*(\+\+|--|[-+*/%]?=(?!=))', node.text):
            self.rep(f, node.line, 'xiii', 'a PASS/FAIL/SKIP write in an arithmetic command')
        for ch, fr in children(node):
            self.check_pf_writes(ch, f, top=top and node.kind in ('list', 'brace'), frames=frames + ((fr,) if fr else ()))


    # ---- (xii): rows that can SKIP print a PASS line on their open path -------
    def is_pass_echo(self, node):
        return node.kind == 'simple' and node.words and node.words[0].text in ('echo', 'printf') \
            and ': PASS' in ' '.join(w.text for w in node.words[1:])

    def is_passinc(self, node):
        return node.kind == 'simple' and not node.words and len(node.assigns) == 1 \
            and PASSINC_RE.match(re.sub(r'\s+', ' ', node.assigns[0].text))

    def is_skip_arm(self, lst):
        return lst is not None and lst.kind == 'list' and any(self.is_skip_echo(it) for it in lst.items)

    def silent_sites(self, node, printing):
        """(line, why) for every PASS path in node that does not print, skipping SKIP arms."""
        out = []

        def rec(n):
            if n.kind == 'func':
                return
            if n.kind == 'list':
                if self.is_skip_arm(n):
                    return
                has_echo = any(self.is_pass_echo(it) for it in n.items)
                for it in n.items:
                    if self.is_passinc(it) and not has_echo:
                        out.append((it.line, 'a PASS + 1 with no ": PASS" line in its branch'))
                    if it.kind == 'simple' and it.words and it.words[0].text in self.resolvers \
                            and it.words[0].text not in printing:
                        out.append((it.line, 'a call to %s, which does not print ": PASS"' % it.words[0].text))
            for ch, _ in children(n):
                if ch.kind == 'list' or ch.kind in ('if', 'case', 'loop', 'for', 'brace', 'andor', 'pipeline', 'subshell'):
                    rec(ch)
                elif ch.kind == 'simple' and n.kind != 'list':
                    rec(Node('list', ch.line, items=[ch]))
        rec(node)
        return out

    @staticmethod
    def arms_of(n):
        if n.kind == 'if':
            return [b for _, b in n.arms] + ([n.els] if n.els is not None else [])
        return [b for _, b in n.branches]

    @staticmethod
    def ends_in_jump(lst):
        if lst.kind != 'list' or not lst.items:
            return False
        last = lst.items[-1]
        return last.kind == 'simple' and bool(last.words) and last.words[0].text in ('continue', 'break', 'return', 'exit')

    def check_xii(self):
        printing = set()
        changed = True
        while changed:
            changed = False
            for name in sorted(self.resolvers - printing):
                n = self.funcs[name][0][1]
                if not self.silent_sites(n.body, printing | {name}):
                    printing.add(name)
                    changed = True
        self.printing = printing

        def has_skip_arm(n):
            if n.kind == 'func':
                return False
            if n.kind == 'list' and self.is_skip_arm(n):
                return True
            return any(has_skip_arm(ch) for ch, _ in children(n))
        for name in sorted(self.helpers):
            for f, n, _ in self.funcs[name]:
                if has_skip_arm(n.body):
                    for ln, why in self.silent_sites(n.body, printing):
                        self.rep(f, ln, 'xii', 'in skip-capable helper %s: %s' % (name, why))

        def rec(n, f):
            if n.kind == 'func':
                rec(n.body, f)
                return
            arms = []
            if n.kind == 'if':
                arms = [b for _, b in n.arms] + ([n.els] if n.els is not None else [])
            elif n.kind == 'case':
                arms = [b for _, b in n.branches]
            if arms and any(self.is_skip_arm(a) for a in arms):
                for a in arms:
                    if not self.is_skip_arm(a):
                        for ln, why in self.silent_sites(a, printing):
                            self.rep(f, ln, 'xii', 'in a row that can SKIP: %s' % why)
            if n.kind == 'list':
                # a SKIP arm that leaves the body (continue/break/return/exit) makes the
                # rest of that body, up to the next counting statement, the open path
                for k, it in enumerate(n.items):
                    if it.kind in ('if', 'case') and any(self.is_skip_arm(a) and self.ends_in_jump(a) for a in self.arms_of(it)):
                        for nx in n.items[k + 1:]:
                            if self.first_counting_line(nx) is not None:
                                break
                            for ln, why in self.silent_sites(Node('list', nx.line, items=[nx]), printing):
                                self.rep(f, ln, 'xii', 'after a SKIP arm that leaves the body: %s' % why)
            for ch, _ in children(n):
                rec(ch, f)
        for f, text, tree in self.files:
            rec(tree, f)


def resolve_sources(path, tree, base_dir):
    out = []

    def rec(n):
        if n.kind == 'simple' and n.words and n.words[0].text in ('.', 'source') and len(n.words) >= 2:
            raw = n.words[1].text.strip('"\'')
            p = raw.replace('${DIR}', base_dir).replace('$DIR', base_dir)
            out.append((n.line, raw, p if '$' not in p else None))
        for ch, _ in children(n):
            rec(ch)
    rec(tree)
    return out


def run(path, scope='suite'):
    ck = Checker()
    ck.helper_vars = set()
    base_dir = os.path.dirname(os.path.abspath(path))
    todo = [path]
    seen = set()
    while todo:
        p = todo.pop(0)
        if p in seen:
            continue
        seen.add(p)
        text = open(p, encoding='utf-8', errors='replace').read()
        try:
            tree = Parser(text).parse_program()
        except ParseError as e:
            ck.rep(p, 0, 'parse', str(e))
            continue
        ck.files.append((p, text, tree))
        for line, raw, res in resolve_sources(p, tree, base_dir):
            if res is None or not os.path.isfile(res):
                ck.rep(p, line, 'source', 'cannot resolve the sourced file %s' % raw)
            else:
                todo.append(res)
    if ck.files:
        # (x) variables assigned a helper name (any file)
        ck.check()
    # ALLOW
    used = [0] * len(ALLOW)
    kept = []
    texts = {p: t.split('\n') for p, t, _ in ck.files}
    for r in ck.reports:
        f, line, rule, why = r
        src = texts.get(f, [''])[line - 1] if 0 < line <= len(texts.get(f, [])) else ''
        an = ck.anchors.get(r)
        if an and 0 < an <= len(texts.get(f, [])):
            src = src + '\n' + texts[f][an - 1]
        hit = [k for k, (ar, at, _, sc) in enumerate(ALLOW) if sc == scope and ar == rule and at in src]
        if hit:
            for k in hit:
                used[k] += 1
        else:
            kept.append(r)
    for k, u in enumerate(used):
        if not u and ALLOW[k][3] == scope and (scope == 'fixture' or os.path.basename(path) == 'run_tests.sh'):
            kept.append((path, 0, 'allow', 'ALLOW entry matches no report: (%s) %r' % (ALLOW[k][0], ALLOW[k][1])))
    kept = sorted(set(kept), key=lambda r: (r[0], r[1], r[2], r[3]))
    return kept


def main(argv):
    if len(argv) >= 2 and argv[0] == '--fixture':
        fx = argv[1]
        reps = run(fx, scope='fixture')
        lines = open(fx).read().split('\n')
        want = set()
        for i, l in enumerate(lines):
            m = re.search(r'# REPORT\(([a-z,]+)\)\s*$', l)
            if m:
                for rule in m.group(1).split(','):
                    want.add((i + 1, rule))
        got = {(r[1], r[2]) for r in reps}
        ok = True
        for ln, rule in sorted(want - got):
            print('MISSING %d (%s): %s' % (ln, rule, lines[ln - 1].strip()[:100]))
            ok = False
        for r in sorted(reps, key=lambda r: (r[1], r[2])):
            if (r[1], r[2]) not in want:
                print('EXTRA %d (%s) %s: %s' % (r[1], r[2], r[3], lines[r[1] - 1].strip()[:80] if r[1] else ''))
                ok = False
        print('count_sites fixture: %d REPORT marks, %d reports, %s' % (len(want), len(got), 'exact' if ok else 'DIFFERS'))
        return 0 if ok else 1
    path = argv[0]
    reps = run(path)
    base = os.path.dirname(os.path.dirname(os.path.abspath(path)))
    for f, line, rule, why in reps:
        print('%s:%d: (%s) %s' % (os.path.relpath(f, base), line, rule, why))
    print('count_sites: %d reports' % len(reps))
    return 0 if not reps else 1


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
