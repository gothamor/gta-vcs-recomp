#!/usr/bin/env python3
"""Make the recompiled game code fast: generated C++ in, the same functions as leaner C++ out.

    python tools/ee_opt.py IN_DIR OUT_DIR [--no-inline] [--no-direct] [--only NAME] [--jobs N]

tools/recompile.py runs it over the recompiler's output (VCS_EE_OPT=0: the code stays as the recompiler wrote it).
ps2xRecomp translates one MIPS instruction at a time: every register read and write goes to the R5900Context in memory,
every load and store tests its address, and every call goes through the runtime's table. Host compilers can't undo that
(anything may look at the context). This pass knows what the generated code means, so it can:

  registers    A guest register is a local variable between calls: loaded where a use can be reached without a call in
               between, written back before anything that can see the register file (a call, a checkpoint that is due, a
               return). 128-bit accesses work on the context, kept in step.
  memory       A base register is tested once, before the first access that uses its value (before the loop when it doesn't
               change in it): when it points into RAM, every access through it is a plain load or store. What they can reach
               behind the end of RAM (REACH) is host memory of its own (ps2writewatch::kGuardBytes). Otherwise the code
               continues in a second copy that uses the checked accesses (I/O registers, mirrors, the scratchpad, an armed
               debug watch) and comes back where no tested register is in use. The same accesses in the same order either
               way.
  calls        A direct call reads its target from a small table of the functions that are called (g_ps2CallTargets), which
               PS2Runtime::replaceFunction keeps up to date: hooks work as before.
  small leaves A function of a few instructions that calls nothing is copied into its callers. PS2_INLINE tests that no hook
               replaced it and charges the call to the EE clock; else the call is made as ever.

Nothing else changes: the same values are computed by the same operations, the same calls and checkpoints happen in the
same order with the same register file. tools/ee_opt_check.py runs both versions of every function on made-up inputs and
compares every access, call and register. Functions the pass doesn't understand stay as they are.

What it costs: in the middle of a function the context can be behind the locals, so the registers a debug watch or the crash
handler prints there may be old ones, and PS2X_STRICT_RETURN_DIAGNOSTICS has nothing to act on. VCS_EE_OPT=0 for those.
"""
import collections
import multiprocessing
import os
import re
import sys

LEAF_LIMIT = 24        # guest instructions of a function that is copied into its callers
INLINE_SLOTS = 3072    # PS2Runtime::GuestHot::inlineOk
REACH = 0x11000        # how far behind a tested base register accesses may go: ps2writewatch::kGuardBytes

F, S = 32, 64  # register numbers: 0-31 general, 32-63 float, 64.. the ones below
SPECIALS = ('fcr31', 'lo', 'hi', 'lo1', 'hi1', 'sa')
STYPE = {'fcr31': 'uint32_t', 'lo': 'uint64_t', 'hi': 'uint64_t', 'lo1': 'uint64_t', 'hi1': 'uint64_t', 'sa': 'uint32_t'}
GENERAL = 0xFFFFFFFE  # as a bit set, without $zero

R_HEAD = re.compile(r'^// Address: 0x([0-9a-f]+) - 0x([0-9a-f]+)$')
R_GET = re.compile(r'\bGPR_(U32|S32|U64|S64)\(ctx, (\d+)\)')
R_SET = re.compile(r'\bSET_GPR_(U32|S32|ZE32|U64|S64)\(ctx, (\d+), ')
R_VEC = re.compile(r'\bGPR_VEC\(ctx, (\d+)\)')
R_SETVEC = re.compile(r'\bSET_GPR_VEC\(ctx, (\d+), ')
R_MOV = re.compile(r'^if \(GPR_U64\(ctx, (\d+)\) (==|!=) 0\) SET_GPR_VEC\(ctx, (\d+), GPR_VEC\(ctx, (\d+)\)\);$')
R_FDEF = re.compile(r'ctx->f\[(\d+)\] = |std::memcpy\(&ctx->f\[(\d+)\], ')
R_F = re.compile(r'ctx->f\[(\d+)\]')
R_SPEC = re.compile(r'ctx->(fcr31|lo1|hi1|lo|hi|sa)\b(\s*(\|=|&=|=(?!=)))?')
R_LABEL = re.compile(r'^(label_\w+):$')
R_GOTO = re.compile(r'^goto (label_\w+);$')
R_CASE = re.compile(r'^case 0x([0-9A-Fa-f]+)u: goto (label_\w+);$')
R_PC_SCOPE = re.compile(r'^\{ constexpr uint32_t ps2AccessPc = (0x[0-9A-Fa-f]+)u;$')
R_PC_LINE = re.compile(r'^\{ constexpr uint32_t ps2AccessPc = (0x[0-9A-Fa-f]+)u; (.*) \}$')
R_BOOL = re.compile(r'^const bool (branch_taken_\w+) = (.*);$')
R_IF_BOOL = re.compile(r'^if \((branch_taken_\w+)\) \{$')
R_TARGET = re.compile(r'^const uint32_t jumpTarget = (.*);$')
R_DISPATCH = re.compile(r'^if \(!runtime->dispatchGuestBranch\(rdram, ctx, (\w+), 0x([0-9A-Fa-f]+)u, 0x([0-9A-Fa-f]+)u, '
                        r'PS2Runtime::GuestBranchKind::(\w+), ("[^"]*")\)\) \{$')
R_PC_STORE = re.compile(r'^ctx->pc = (0x[0-9A-Fa-f]+)u;$')
R_ACCESS = re.compile(r'\b(READ|WRITE)(8|16|32|64)\(ADD32\(GPR_U32\(ctx, (\d+)\), (\d+)\)')
R_CONST_WRITE = re.compile(r'^do \{ (uint\d+_t) _value = static_cast<\1>\((.*)\); ps2TraceGuestWrite\(rdram, (0x[0-9A-Fa-f]+)u, '
                           r'\d+u, (?:static_cast<uint64_t>\()?_value\)?, 0u, "WRITE(8|16|32|64)", ctx\); FAST_WRITE\4\(\3u, _value\); \} while \(0\);$')
R_CTX_ARG = re.compile(r'\b([A-Za-z_]\w*)\((?:rdram, )?ctx\b(?!->)')
# things in the runtime that see or change the whole register file
OUTSIDE = ('handleBreak', 'handleTrap', 'handleSyscall', 'SignalException', 'executeVU0Microprogram', 'vu0StartMicroProgram')
KNOWN = {'Load8', 'Load16', 'Load32', 'Load64', 'Load128', 'Store8', 'Store16', 'Store32', 'Store64', 'Store128'}


class Skip(Exception):
    """The function has something this pass doesn't handle: it stays as the recompiler wrote it."""


class Node:
    """One statement. kind: stmt, label, br (goes to `other` when the flag is false), goto, switch, call, jump, due (a loop's
    checkpoint), ret, outside, throw, end, inline (goes to `other` when the callee can't run in place)."""
    __slots__ = ('kind', 'text', 'pc', 'succ', 'other', 'use', 'dfn', 'vuse', 'vdef', 'acc', 'arg', 'name')

    def __init__(self, kind, text='', pc=None):
        self.kind, self.text, self.pc = kind, text, pc
        self.succ, self.other = [], None
        self.use = self.dfn = self.vuse = self.vdef = 0
        self.acc = None   # (base, offset, bytes, is a write)
        self.arg = None
        self.name = None  # the label


class Function:
    __slots__ = ('name', 'start', 'end', 'head', 'entries', 'nodes', 'bools', 'target', 'signature')


def regs_of(node):
    """What a statement reads and writes, from its text."""
    s = node.text
    m = R_MOV.match(s)
    if m:  # movz / movn: all 128 bits, or nothing
        for x in (1, 3, 4):
            if int(m.group(x)):
                node.use |= 1 << int(m.group(x))
        if int(m.group(3)):
            node.dfn |= 1 << int(m.group(3))
        return
    if 'VEC(ctx' in s:
        for x in R_VEC.findall(s):
            node.vuse |= (1 << int(x)) & GENERAL
        for x in R_SETVEC.findall(s):
            node.vdef |= (1 << int(x)) & GENERAL
        if node.vdef and re.search(r'\bif\b', s):
            raise Skip('conditional vector')
    for _, x in R_GET.findall(s):
        node.use |= (1 << int(x)) & GENERAL
    for _, x in R_SET.findall(s):
        node.dfn |= (1 << int(x)) & GENERAL
    count = collections.Counter(int(x) for x in R_F.findall(s))
    for a, b in R_FDEF.findall(s):
        x = int(a or b)
        node.dfn |= 1 << (F + x)
        count[x] -= 1
    for x, c in count.items():
        if c > 0:
            node.use |= 1 << (F + x)
    for name, _, op in R_SPEC.findall(s):
        b = 1 << (S + SPECIALS.index(name))
        if op:
            node.dfn |= b
        if op != '=':
            node.use |= b
    # written on one path only: the old value is needed
    if node.dfn and re.search(r'\b(if|else)\b|\?', s) and not s.startswith('ctx->fcr31 = '):
        node.use |= node.dfn
    # nothing else may look at the registers in the context
    rest = re.sub(r'ctx->(f\[\d+\]|\w+)', '', s)
    rest = re.sub(r'\b(SET_)?GPR_\w+\(ctx, \d+', '', rest)
    for f in R_CTX_ARG.findall(rest):
        if f not in KNOWN:
            raise Skip('ctx passed to ' + re.sub(r'_0x\w+', '', f))
    if 'getReg' in s or 'ctx->r[' in s:
        raise Skip('register file')


def statement(s, pc):
    node = Node('stmt', s, pc)
    regs_of(node)
    acc = R_ACCESS.findall(s)
    if len(acc) == 1 and int(acc[0][2]):
        op, bits, base, off = acc[0]
        off = int(off)
        node.acc = (int(base), off - (1 << 32) if off >= 1 << 31 else off, int(bits) // 8, op == 'WRITE')
    elif len(acc) > 1:
        raise Skip('two accesses')
    return node


def parse(text):
    """The function as a list of nodes: comments, scopes and the strict-return diagnostics dropped, the control flow explicit."""
    lines = re.sub(r'\b((?:SET_)?GPR_\w+)\(ctx,(\d)', r'\1(ctx, \2', text).split('\n')
    heads = [i for i, l in enumerate(lines) if l.startswith('PS2_GUEST_CC void ')]
    if len(heads) != 1:
        return None
    h = heads[0]
    m = R_HEAD.match(lines[h - 1])
    if not m:
        return None
    fn = Function()
    fn.start, fn.end, fn.head, fn.signature = int(m.group(1), 16), int(m.group(2), 16), lines[:h], lines[h]
    fn.name = re.match(r'PS2_GUEST_CC void (\w+)\(', lines[h]).group(1)
    last = max(i for i, l in enumerate(lines) if l == '}')
    i = h + 1
    while not lines[i].startswith('    if (ctx->pc != 0x'):
        i += 1
    entries = []
    i += 1
    while lines[i] != '    ctx->pc = 0x%xu;' % fn.start:
        c = R_CASE.match(lines[i].strip())
        if c:
            entries.append((int(c.group(1), 16), c.group(2)))
        i += 1
    if lines[i + 1] != '    }':
        raise Skip('prologue')
    i += 2
    fn.entries = entries
    nodes, stack, bools = [], [], []
    pc = None
    uses_target = False
    src = []
    while i < last:
        s = lines[i].strip()
        i += 1
        if not s or s.startswith('//'):
            continue
        if s.startswith('#if defined(PS2X_STRICT_RETURN_DIAGNOSTICS)'):
            while lines[i].strip() != '#else':
                i += 1
            i += 1
            continue
        if s == '#endif':
            continue
        if s.startswith('#'):
            raise Skip('preprocessor')
        if '//' in s and '"' not in s:
            s = re.sub(r'\s*//.*$', '', s)
        src.append(s)
    k = 0
    while k < len(src):
        s = src[k]
        k += 1
        if s == '{':
            stack.append(('scope',))
            continue
        if s == '}':
            top = stack.pop()
            if top[0] == 'pc':
                pc = top[1]
            elif top[0] == 'if':
                nodes[top[1]].other = len(nodes)
            elif top[0] == 'switch':
                nodes[top[1]].other = len(nodes)
            continue
        m = R_PC_SCOPE.match(s)
        if m:
            stack.append(('pc', pc))
            pc = m.group(1)
            continue
        m = R_PC_LINE.match(s)
        if m:
            nodes.append(statement(m.group(2), m.group(1)))
            continue
        m = R_LABEL.match(s)
        if m:
            n = Node('label')
            n.name = m.group(1)
            nodes.append(n)
            continue
        m = R_GOTO.match(s)
        if m:
            n = Node('goto')
            n.arg = m.group(1)
            nodes.append(n)
            continue
        m = R_BOOL.match(s)
        if m:
            bools.append(m.group(1))
            nodes.append(statement('%s = %s;' % m.groups(), pc))
            continue
        m = R_IF_BOOL.match(s)
        if m:
            n = Node('br')
            n.arg = m.group(1)
            stack.append(('if', len(nodes)))
            nodes.append(n)
            continue
        m = R_TARGET.match(s)
        if m:
            uses_target = True
            nodes.append(statement('jumpTarget = %s;' % m.group(1), pc))
            continue
        m = R_DISPATCH.match(s)
        if m:
            if src[k:k + 2] != ['return;', '}']:
                raise Skip('call block')
            k += 2
            target, source, fall, kind, name = m.groups()
            n = Node('call' if kind.endswith('Call') else 'jump')
            n.arg = (target, int(source, 16), int(fall, 16), kind, name)
            nodes.append(n)
            continue
        if s == 'if (runtime->eeCheckpointDue()) {':
            if src[k:k + 2] != ['return;', '}']:
                raise Skip('checkpoint block')
            k += 2
            p = nodes[-1] if nodes else None
            m = R_PC_STORE.match(p.text) if p and p.kind == 'stmt' else None
            if not m:
                raise Skip('checkpoint without a pc')
            nodes.pop()
            if any(x.other == len(nodes) + 1 for x in nodes):
                raise Skip('checkpoint after a join')
            n = Node('due')
            n.arg = m.group(1)
            nodes.append(n)
            continue
        if s == 'switch (jumpTarget) {':
            n = Node('switch')
            n.arg = []
            while src[k] != '}':
                c = R_CASE.match(src[k])
                if c:
                    n.arg.append((int(c.group(1), 16), c.group(2)))
                elif src[k] != 'default: break;':
                    raise Skip('switch')
                k += 1
            stack.append(('switch', len(nodes)))
            nodes.append(n)
            continue
        if s == 'return;':
            nodes.append(Node('ret'))
            continue
        if s.startswith('throw '):
            nodes.append(Node('throw', s))
            continue
        m = re.match(r'^(\w+)\(rdram, ctx, runtime\); return;$', s)
        if m:  # a host function in the function's place
            nodes.append(Node('ret', '%s(rdram, ctx, runtime);' % m.group(1)))
            continue
        if any(x in s for x in OUTSIDE):
            if s.count('{') != s.count('}'):
                raise Skip('outside block')
            nodes.append(Node('outside', s, pc))
            continue
        if s.count('{') != s.count('}'):  # a statement over several lines
            depth = s.count('{') - s.count('}')
            while depth > 0:
                s += ' ' + src[k]
                depth += src[k].count('{') - src[k].count('}')
                k += 1
            if depth:
                raise Skip('braces')
        if re.search(r'\b(goto|return|break|continue|switch|while|for)\b', s) and not re.match(r'^(\{.*)?do \{.*\} while \(0\);( \})?$', s):
            raise Skip('control')
        nodes.append(statement(s, pc))
    if stack:
        raise Skip('scopes')
    nodes.append(Node('end'))
    fn.nodes, fn.bools, fn.target = nodes, bools, uses_target
    link(fn)
    return fn


def link(fn):
    at = {}
    for i, n in enumerate(fn.nodes):
        if n.kind == 'label':
            at[n.name] = i
    for i, n in enumerate(fn.nodes):
        k = n.kind
        if k in ('stmt', 'label', 'call', 'jump', 'due', 'outside'):
            n.succ = [i + 1]
        elif k in ('br', 'inline'):
            n.succ = [i + 1, n.other]
        elif k == 'goto':
            n.succ = [at[n.arg] if isinstance(n.arg, str) else n.arg]
        elif k == 'switch':
            n.succ = [at[x] for _, x in n.arg] + [n.other]
        else:
            n.succ = []


def reachable(nodes, first):
    seen = [False] * len(nodes)
    work = list(first)
    for i in work:
        seen[i] = True
    while work:
        for t in nodes[work.pop()].succ:
            if not seen[t]:
                seen[t] = True
                work.append(t)
    return seen


def leaf(fn):
    """The nodes to copy into callers, or None: small, calls nothing, no loop, returns to the $ra it was given."""
    if (fn.end - fn.start) // 4 > LEAF_LIMIT or fn.name.startswith('thunk_'):
        return None
    seen = reachable(fn.nodes, [0])
    if seen[-1]:
        return None  # runs into the next function
    out, new = [], {}
    for i, n in enumerate(fn.nodes):
        if not seen[i]:
            continue
        if n.kind not in ('stmt', 'label', 'br', 'goto', 'ret') or (n.kind == 'ret' and n.text):
            return None
        if n.dfn >> 31 & 1 or n.vdef >> 31 & 1 or any(t <= i for t in n.succ):
            return None
        if n.text in ('ctx->pc = jumpTarget;', 'jumpTarget = GPR_U32(ctx, 31);'):
            continue  # back to the caller: nothing to do
        if ('jumpTarget' in n.text or 'ctx->pc' in n.text or 'ctx->in_delay_slot' in n.text) and not R_PC_STORE.match(n.text):
            return None
        new[i] = len(out)
        out.append((i, n))
    # targets: the next kept node at or after the old one
    kept = sorted(new)

    def to(t):
        for x in kept:
            if x >= t:
                return new[x]
        return None
    body = []
    for i, n in out:
        if n.kind == 'label':
            body.append(('nop', '', None, None, None))
        elif n.kind == 'stmt':
            body.append(('stmt', n.text, n.pc, None, None))
        elif n.kind == 'br':
            body.append(('br', '', None, n.arg, to(n.other)))
        elif n.kind == 'goto':
            body.append(('goto', '', None, None, to(n.succ[0])))
        else:
            body.append(('ret', '', None, None, None))
    if any(b[0] in ('br', 'goto') and b[4] is None for b in body):
        return None
    return body, fn.bools


def splice(fn, leaves, calls):
    """Copy small leaves in where they are called."""
    nodes, moved, out = fn.nodes, {}, []
    fix = []  # (node, old index it points to)
    for i, n in enumerate(nodes):
        moved[i] = len(out)
        t = n.arg if n.kind == 'call' and n.arg[3] == 'DirectCall' else None
        a = int(t[0][:-1], 16) if t else None
        if a in leaves and a != fn.start:
            slot, (body, bools) = leaves[a]
            fn.bools += [b for b in bools if b not in fn.bools]
            test = Node('inline')
            test.arg = (slot, a)
            out.append(test)
            base = len(out)
            for kind, text, pc, arg, other in body:
                if kind == 'stmt':
                    x = statement(text, pc)
                elif kind == 'nop':
                    x = Node('stmt', '')
                elif kind == 'ret':
                    x = Node('goto')
                    fix.append((x, i + 1))
                else:
                    x = Node(kind)
                    x.arg = arg if kind == 'br' else base + other
                    x.other = base + other
                out.append(x)
            test.other = len(out)
        out.append(n)
    for i, n in enumerate(nodes):
        if n.other is not None:
            n.other = moved[n.other]
    for x, t in fix:
        x.arg = moved[t]
    fn.nodes = out
    link(fn)


def names(mask):
    out = []
    while mask:
        low = mask & -mask
        out.append(low.bit_length() - 1)
        mask ^= low
    return out


def moves(mask, op, indent='    '):
    items = ['PS2_%s_R(%d);' % (op, x) if x < F else 'PS2_%s_F(%d);' % (op, x - F) if x < S else 'PS2_%s_S(%s);' % (op, SPECIALS[x - S])
             for x in names(mask)]
    return [indent + ' '.join(items[a:a + 8]) for a in range(0, len(items), 8)]


def flow(nodes, order, pred, init, transfer, meet_or=True):
    """Values at the start of every node: forward, joined with OR."""
    value = [0] * len(nodes)
    for i, v in init.items():
        value[i] |= v
    work, queued = collections.deque(order), [False] * len(nodes)
    for i in order:
        queued[i] = True
    while work:
        i = work.popleft()
        queued[i] = False
        out = transfer(i, value[i])
        for t in nodes[i].succ:
            if out & ~value[t]:
                value[t] |= out
                if not queued[t]:
                    queued[t] = True
                    work.append(t)
    return value


def backward(nodes, order, pred, transfer):
    """Values at the start of every node: backward, joined with OR."""
    value = [0] * len(nodes)
    work, queued = collections.deque(reversed(order)), [False] * len(nodes)
    for i in order:
        queued[i] = True
    while work:
        i = work.popleft()
        queued[i] = False
        v = 0
        for t in nodes[i].succ:
            v |= value[t]
        v = transfer(i, v)
        if v != value[i]:
            value[i] = v
            for p in pred[i]:
                if not queued[p]:
                    queued[p] = True
                    work.append(p)
    return value


def generate(fn, calls, leaves, inline=True, direct=True):
    if inline and leaves:
        splice(fn, leaves, calls)
    nodes = fn.nodes
    N = len(nodes)
    at = {n.name: i for i, n in enumerate(nodes) if n.kind == 'label'}
    entry = {a: at[l] for a, l in fn.entries}
    live_nodes = reachable(nodes, [0] + list(entry.values()))
    order = [i for i in range(N) if live_nodes[i]]
    pred = [[] for _ in range(N)]
    for i in order:
        for t in nodes[i].succ:
            pred[t].append(i)
    opaque = [n.kind in ('call', 'jump', 'outside') for n in nodes]  # sees and changes every register
    exits = [n.kind in ('ret', 'end', 'throw') for n in nodes]

    # --- stores to ctx->pc nobody can see: overwritten before a return, a trap or a host function
    def pc_live(i, v):
        n = nodes[i]
        if exits[i] or n.kind == 'outside' or 'runtime->' in n.text:  # (an I/O register's access reports it)
            return 1
        if n.kind in ('call', 'jump') or n.text.startswith('ctx->pc = '):
            return 0
        return v
    want_pc = backward(nodes, order, pred, pc_live)
    drop = [False] * N
    for i in order:
        n = nodes[i]
        if n.text.startswith('ctx->pc = ') and not any(want_pc[t] for t in n.succ):
            drop[i] = True
            n.use = 0

    # --- registers: what may differ from the context (forward), what is needed (backward)
    dirty = flow(nodes, order, pred, {}, lambda i, v: 0 if opaque[i] else (v & ~nodes[i].vuse & ~nodes[i].vdef) | nodes[i].dfn)
    save = [0] * N
    for i in order:
        n = nodes[i]
        save[i] = dirty[i] if opaque[i] or exits[i] or n.kind == 'due' else dirty[i] & n.vuse

    def needed(i, v):
        n = nodes[i]
        if opaque[i]:
            v = 0
        keep = save[i] if n.kind != 'due' else dirty[i]
        return (v & ~n.dfn & ~n.vdef) | n.use | keep
    live = backward(nodes, order, pred, needed)

    # --- memory: which base registers are tested, and where
    basis = {}
    accesses = [i for i in order if nodes[i].acc] if direct else []
    for i in accesses:
        b, off, size, write = nodes[i].acc
        basis[b] = min(basis.get(b, 0), off)
    for b in basis:
        basis[b] = basis[b] & ~15 if basis[b] < -256 else 0 if basis[b] >= 0 else -256
    plain = set(accesses)
    if any(nodes[i].acc[1] + nodes[i].acc[2] - basis[nodes[i].acc[0]] > REACH for i in accesses):
        raise Skip('reach')

    # accesses through b reachable before b changes
    def wanted(i, v):
        n = nodes[i]
        if opaque[i] or exits[i]:
            return 0
        v &= ~(n.dfn | n.vdef)
        if i in plain:
            v |= 1 << n.acc[0]
        return v
    need = backward(nodes, order, pred, wanted) if accesses else [0] * N
    # loops: a base that keeps its value is tested once, on the way in
    loops = {}
    for i in order:
        for t in nodes[i].succ:
            if t <= i:
                loops.setdefault(t, set()).add(i)
    before = {h: need[h] for h in loops if need[h]} if accesses else {}
    ALL = (1 << 32) - 1

    def after(i, v):
        n = nodes[i]
        if opaque[i]:
            return 0
        if i in plain:
            v |= 1 << n.acc[0]
        return v & ~(n.dfn | n.vdef)
    tested = [ALL] * N    # at the start of a node, on every path; the entry's side of a loop in `arriving`
    arriving = {}
    first = {0} | set(entry.values())
    while accesses:
        tested = [ALL] * N
        work, queued = collections.deque(order), [live_nodes[i] for i in range(N)]
        while work:
            i = work.popleft()
            queued[i] = False
            v = 0 if i in first else ALL
            for p in pred[i]:
                if i in loops and p in loops[i]:
                    continue
                v &= after(p, tested[p])
            if i in loops:
                arriving[i] = v
                v |= before.get(i, 0)
                for p in loops[i]:
                    v &= after(p, tested[p])
            if v != tested[i]:
                tested[i] = v
                for t in nodes[i].succ:
                    if not queued[t]:
                        queued[t] = True
                        work.append(t)
        again = False
        for h in before:
            keep = before[h] & tested[h] & ~arriving[h]
            if keep != before[h]:
                again = again or bool(before[h] & ~keep & ~arriving[h])
                before[h] = keep
        if not again:
            break
    checks = {}  # node: base registers tested in front of it
    if accesses:
        for i in accesses:
            b = nodes[i].acc[0]
            if not tested[i] >> b & 1:
                checks[i] = 1 << b

    def joins(i):
        """The checked copy may go on in the fast one at i: nothing there relies on an earlier test."""
        return not (arriving[i] if i in loops else tested[i]) & need[i]
    slow, work = set(), [i for i in checks] + [h for h in before if before[h]]
    slow.update(work)
    while work:
        for t in nodes[work.pop()].succ:
            if t not in slow and not joins(t):
                slow.add(t)
                work.append(t)

    # --- text
    def base_of(b):
        return 'PS2_LU32(r%d)' % b + (' - %du' % -basis[b] if basis[b] else '')

    def rewrite(i, fast):
        n = nodes[i]
        t = n.text
        m = R_MOV.match(t)
        if m:
            c, op, d, r = int(m.group(1)), m.group(2), int(m.group(3)), int(m.group(4))
            if d == 0:
                return ''
            low = lambda x: 'r%d' % x if x else '0ull'
            return 'if (%s %s 0) { r%d = %s; PS2_HIGH(%d) = %s; }' % (low(c), op, d, low(r), d, 'PS2_HIGH(%d)' % r if r else '0ull')
        m = R_CONST_WRITE.match(t)
        if m:
            t = 'PS2_PUT%s(%su, %s);' % (m.group(4), m.group(3), m.group(2))
        if n.acc:
            b, off, size, write = n.acc
            m = R_ACCESS.search(t)
            if i in plain:
                op = '%s%d' % ('WR' if write else 'RD', size * 8)
                if fast:
                    call = 'PS2_%s(%s, %d, %su' % (op, base_of(b), off - basis[b], n.pc)
                else:
                    call = 'PS2_SLOW_%s(PS2_LU32(r%d)%s, %su' % (op, b, ' + %du' % off if off > 0 else ' - %du' % -off if off else '', n.pc)
                t = t[:m.start()] + call + t[m.end():]
                pc = None
            else:
                pc = n.pc
        else:
            pc = n.pc if re.search(r'\b(READ|WRITE)(8|16|32|64|128)\(', t) else None
        zero = {'U32': '0u', 'S32': '0', 'U64': '0ull', 'S64': '0ll'}
        t = R_GET.sub(lambda g: 'PS2_L%s(r%s)' % g.groups() if int(g.group(2)) else zero[g.group(1)], t)
        t = R_SET.sub(lambda g: 'PS2_SET_L%s(r%s, ' % g.groups() if int(g.group(2)) else g.group(0), t)
        t = R_F.sub(lambda g: 'f' + g.group(1), t)
        t = t.replace('std::min(', 'ps2_fmin(').replace('std::max(', 'ps2_fmax(')
        t = R_SPEC.sub(lambda g: 's_' + g.group(1) + (g.group(2) or ''), t)
        if pc:
            t = '{ constexpr uint32_t ps2AccessPc = %su; %s }' % (pc, t)
        return t

    def reload(i):
        """128-bit writes went to the context: the locals follow."""
        o = 0
        for t in nodes[i].succ:
            o |= live[t]
        return moves(o & nodes[i].vdef, 'LOAD')
    targets = set(entry.values())
    slow_targets = set()

    def F_(t, back=False):
        targets.add(t)
        return ('loop_%d' if back and before.get(t) else 'at_%d') % t

    def S_(t):
        if t in slow:
            slow_targets.add(t)
            return 'slow_%d' % t
        return F_(t)

    def test(i, bases, label):
        return ['    PS2_CHECK(%s, %s);' % (base_of(b), label) for b in names(bases)]

    def body(i, fast):
        """(lines, whether it can run on into the next node)"""
        n, k = nodes[i], nodes[i].kind
        go = (lambda t: F_(t, t <= i)) if fast else S_
        out = moves(save[i], 'SAVE') if k != 'due' else []
        if k == 'label':
            return [], [i + 1]
        if k == 'stmt':
            if n.text and not drop[i]:
                t = rewrite(i, fast)
                if t:
                    out.append('    ' + t)
                out += reload(i)
            return out, [i + 1]
        if k == 'br':
            return ['    if (!%s) goto %s;' % (n.arg, go(n.other))], [i + 1]
        if k == 'goto':
            return ['    goto %s;' % go(n.succ[0])], []
        if k == 'switch':
            out.append('    switch (jumpTarget) {')
            out += ['        case 0x%Xu: goto %s;' % (a, go(at[l])) for a, l in n.arg]
            return out + ['        default: break;', '    }'], [n.other]
        if k == 'due':
            keep = moves(dirty[i], 'SAVE', '        ')
            pc = ['    ctx->pc = %su;' % n.arg] if any(want_pc[t] for t in n.succ) else []
            return pc + ['    if (PS2_LOOP_DUE(%su)) {' % n.arg] + keep + ['        return;', '    }'], [i + 1]
        if k == 'ret':
            return out + (['    ' + n.text] if n.text else []) + ['    return;'], []
        if k == 'end':
            return out + ['    return;'], []
        if k == 'throw':
            return out + ['    ' + n.text], []
        if k == 'inline':
            return ['    if (!PS2_INLINE(%d, 0x%xu)) goto %s;' % (n.arg[0], n.arg[1], go(n.other))], [i + 1]
        if k == 'outside':
            t = n.text if not n.pc else '{ constexpr uint32_t ps2AccessPc = %su; %s }' % (n.pc, n.text)
            return out + ['    ' + t] + moves(live[i + 1], 'LOAD'), [i + 1]
        target, source, fall, kind, name = n.arg
        slot = calls.get(int(target[:-1], 16)) if kind == 'DirectCall' else None
        if slot is not None:
            out.append('    if (!PS2_CALL(%d, %s, 0x%Xu, 0x%Xu)) return;' % (slot, target, source, fall))
        else:
            out.append('    if (!runtime->dispatchGuestBranch(rdram, ctx, %s, 0x%Xu, 0x%Xu, PS2Runtime::GuestBranchKind::%s, %s)) return;' % (target, source, fall, kind, name))
        r = sorted(a for a, x in entry.items() if x == i + 1)
        for a in r:
            out.append('resume_%x:' % a)
            resumed.add(a)
        return out + moves(live[i + 1], 'LOAD'), [i + 1]

    resumed = set()
    fast_text = {}
    for i in order:
        lines, on = body(i, True)
        pre = []
        if before.get(i):
            pre = test(i, before[i], 'slow_%d' % i)
            slow_targets.add(i)
        if i in checks:
            lines = test(i, checks[i], 'slow_%d' % i) + lines
            slow_targets.add(i)
        fast_text[i] = (pre, lines, on)
    slow_text = {}
    for i in sorted(slow):
        slow_text[i] = body(i, False)
    # where the next node in the text isn't the one that follows
    out = []
    for x, i in enumerate(order):
        pre, lines, on = fast_text[i]
        nxt = order[x + 1] if x + 1 < len(order) else None
        if on and on[0] != nxt:
            lines = lines + ['    goto %s;' % F_(on[0], on[0] <= i)]
        fast_text[i] = (pre, lines, on)
    s_order = sorted(slow)
    for x, i in enumerate(s_order):
        lines, on = slow_text[i]
        nxt = s_order[x + 1] if x + 1 < len(s_order) else None
        if on and (on[0] != nxt):
            lines = lines + ['    goto %s;' % S_(on[0])]
        slow_text[i] = (lines, on)
    for i in order:
        pre, lines, on = fast_text[i]
        if i in targets:
            out.append('at_%d:%s' % (i, ' // %s' % nodes[i].name if nodes[i].kind == 'label' else ''))
        out += pre
        if pre:
            out.append('loop_%d:' % i)
        out += lines
    if slow:
        out.append('    // --- a base register that failed its test: the same code with checked accesses')
    for i in s_order:
        lines, on = slow_text[i]
        if i in slow_targets:
            out.append('slow_%d:' % i)
        out += lines
    tail = []
    for a in sorted(entry):
        if a not in resumed:
            tail += ['resume_%x:' % a] + moves(live[entry[a]], 'LOAD') + ['    goto at_%d;' % entry[a]]
    if tail:
        out += tail
    # labels right before the closing brace or a declaration need a statement
    used = 0
    for i in order:
        n = nodes[i]
        used |= n.use | n.dfn | n.vuse | n.vdef | live[i] | save[i]
    decl = []
    gp, fp, sp = [x for x in names(used) if x < F], [x - F for x in names(used) if F <= x < S], [SPECIALS[x - S] for x in names(used) if x >= S]
    if gp:
        decl.append('    [[maybe_unused]] uint64_t %s;' % ', '.join('r%d' % x for x in gp))
    if fp:
        decl.append('    [[maybe_unused]] float %s;' % ', '.join('f%d' % x for x in fp))
    decl += ['    [[maybe_unused]] %s s_%s;' % (STYPE[x], x) for x in sp]
    if fn.bools:
        decl.append('    [[maybe_unused]] bool %s;' % ', '.join(fn.bools))
    if fn.target:
        decl.append('    [[maybe_unused]] uint32_t jumpTarget;')
    top = ['    if (__builtin_expect(ctx->pc != 0x%xu, 0)) {' % fn.start]
    if entry:
        top += ['        switch (ctx->pc) {'] + ['            case 0x%xu: goto resume_%x;' % (a, a) for a in sorted(entry)] + ['            default: break;', '        }']
    top += ['        if (ctx->pc - 0x%xu < 0x%xu) ps2ReportUnlistedResume(ctx, 0x%xu);' % (fn.start, fn.end - fn.start, fn.start), '        ctx->pc = 0x%xu;' % fn.start, '    }']
    top += moves(live[0], 'LOAD')
    sig = fn.signature.replace('R5900Context* __restrict ctx, PS2Runtime *runtime', 'R5900Context *__restrict__ ctx, PS2Runtime *__restrict__ runtime')
    head = '\n'.join(fn.head)
    head = head.replace('#include "ps2_runtime_macros.h"', '#include "ps2_runtime_macros.h"\n#include "ps2_guest_code.h"', 1)
    return '\n'.join([head, sig] + decl + top + out + ['}', ''])


# --- the whole program ------------------------------------------------------------------------------------------------------

def read(path):
    # any line ending: the recompiler writes CRLF on Windows, where no pattern in here (they end in $) matched a line and
    # every function was left as it was, without a word (until 2026-12-27)
    with open(path, encoding='utf-8', errors='surrogateescape') as f:
        return f.read()


def write(path, text):
    if os.path.exists(path) and read(path) == text:
        return
    with open(path, 'w', encoding='utf-8', errors='surrogateescape', newline='\n') as f:
        f.write(text)


def survey(path):
    """First pass over a file: the direct calls it makes, and itself when it is a small leaf."""
    text = read(path)
    if 'PS2_GUEST_CC void ' not in text:
        return None
    targets = collections.Counter(int(x, 16) for x in re.findall(r'dispatchGuestBranch\(rdram, ctx, 0x([0-9A-Fa-f]+)u, \w+, \w+, PS2Runtime::GuestBranchKind::DirectCall', text))
    small = None
    m = re.search(r'^// Address: 0x([0-9a-f]+) - 0x([0-9a-f]+)$', text, re.M)
    if m and (int(m.group(2), 16) - int(m.group(1), 16)) // 4 <= LEAF_LIMIT:
        try:
            fn = parse(text)
            small = leaf(fn) if fn else None
        except Skip:
            pass
    return targets, int(m.group(1), 16) if m else None, small


_shared = {}


def share(calls, leaves, options):
    _shared.update(calls=calls, leaves=leaves, options=options)


def convert(job):
    src, dst = job
    text = read(src)
    why = 'not a function'
    try:
        fn = parse(text)
        if fn:
            text = generate(fn, _shared['calls'], _shared['leaves'], **_shared['options'])
            why = None
    except Skip as e:
        why = str(e)
    write(dst, text)
    return why


def main(argv):
    import argparse
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('src')
    ap.add_argument('dst')
    ap.add_argument('--no-inline', action='store_true', help='no small functions copied into their callers')
    ap.add_argument('--no-direct', action='store_true', help='every memory access tested on its own')
    ap.add_argument('--only', help='only files with this in their name')
    ap.add_argument('--jobs', type=int, default=0)
    ap.add_argument('--verbose', action='store_true')
    a = ap.parse_args(argv)
    os.makedirs(a.dst, exist_ok=True)
    names_ = sorted(f for f in os.listdir(a.src) if os.path.isfile(os.path.join(a.src, f)))
    code = [f for f in names_ if f.endswith('.cpp') and f != 'register_functions.cpp']
    table = read(os.path.join(a.src, 'register_functions.cpp'))
    known = {int(x, 16): f for f, x in re.findall(r'g_ps2RecompiledFunctionTable\[\d+\] = (\w+); // 0x([0-9a-f]+)', table)}
    workers = a.jobs or min(os.cpu_count() or 1, 32)  # (Windows: at most 61)
    with multiprocessing.Pool(workers) as pool:
        found = pool.map(survey, [os.path.join(a.src, f) for f in code], chunksize=64)
    called, small = collections.Counter(), {}
    for x in found:
        if x:
            called.update(x[0])
            if x[2]:
                small[x[1]] = x[2]
    targets = sorted(t for t in called if t in known)
    calls = {t: i for i, t in enumerate(targets)}
    popular = sorted((t for t in small if called[t] and t in known), key=lambda t: (-called[t], t))[:INLINE_SLOTS]
    leaves = {t: (i, small[t]) for i, t in enumerate(popular)} if not a.no_inline else {}
    jobs = [(os.path.join(a.src, f), os.path.join(a.dst, f)) for f in code if not a.only or a.only in f]
    with multiprocessing.Pool(workers, share, (calls, leaves, {'inline': not a.no_inline, 'direct': not a.no_direct})) as pool:
        reasons = collections.Counter(pool.map(convert, jobs, chunksize=32))
    # the tables the generated code and PS2Runtime::replaceFunction use
    extra = ['', '// The functions that are called directly, in one small table (tools/ee_opt.py): what a call site loads.',
             '#include "ps2_guest_code.h"',
             'PS2Runtime::RecompiledFunction g_ps2CallTargets[] = {'] + ['    %s, // 0x%x' % (known[t], t) for t in targets] + ['    nullptr};',
             'static const uint32_t s_callTargets[] = {' + ', '.join('0x%xu' % t for t in targets) + (', ' if targets else '') + '0u};',
             'static const uint32_t s_inlined[] = {' + ', '.join('0x%xu' % t for t in (popular if leaves else [])) + (', ' if leaves else '') + '0u};',
             'static const bool s_callTargetsSet = (ps2SetCallTargets(g_ps2CallTargets, s_callTargets, %du, s_inlined, %du), true);' % (len(targets), len(leaves)), '']
    for f in names_:
        if f == 'register_functions.cpp':
            write(os.path.join(a.dst, f), table.rstrip('\n') + '\n' + '\n'.join(extra))
        elif not f.endswith('.cpp'):
            write(os.path.join(a.dst, f), read(os.path.join(a.src, f)))
    if not a.only:
        for f in os.listdir(a.dst):
            if f not in names_ and os.path.isfile(os.path.join(a.dst, f)):
                os.remove(os.path.join(a.dst, f))
    done = reasons.pop(None, 0)
    left = sum(v for k, v in reasons.items() if k != 'not a function')
    print('[ee-opt] %d functions made lean, %d left as they were; %d call targets, %d small functions copied into their callers' % (done, left, len(targets), len(leaves)))
    if a.verbose or os.environ.get('VCS_EE_OPT_LOG'):
        for k, v in reasons.most_common():
            print('[ee-opt]   %6d  %s' % (v, k))
    if not done and targets and not a.only:
        print('[ee-opt] error: not one function was understood - the recompiler\'s output looks different from what this reads')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
