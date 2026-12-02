#!/usr/bin/env node
'use strict';

// TypeScript and JavaScript walker for scripts/test_signals.rb.
//
// Reads one JSON request on stdin: { root, tsRoot, files: [relative paths] }.
// Loads the `typescript` package from the target repo (tsRoot), never from cf
// and never added to the repo. Parses each test file with no type checker and
// prints one JSON record per line: a `test` record per test with its
// assertion state, `marker` records for focus and skip markers,
// `conditional_skip` and `mock` records, and `parse_error` for a file that does
// not parse. Always exits 0; a missing `typescript` prints one `unavailable`
// record instead.
//
// The walker never judges a call by its name. It resolves each call to its
// declaration and compares that with ASSERTION_APIS. A call it cannot resolve
// makes the test `unknown`, never `no_assertion`.
//
// It is a .cjs file because install.rb copies only rb, js and cjs files from
// scripts/ and the installed copy has no package.json to say "module".

const fs = require('node:fs');
const path = require('node:path');
const { createRequire } = require('node:module');

// Declared assertion APIs, keyed by the import source that declares them.
// Each entry was checked against the runner's own documentation:
// vitest (expect, and the chai-style assert export), jest (expect, also a
// global), node (the assert module called as a function and its methods, plus
// the strict and promise variants), Playwright (expect, including expect.soft
// and expect.poll, on a page or locator).
const ASSERTION_APIS = {
  vitest: { sources: ['vitest'], expect: ['expect'], assertExports: ['assert'] },
  jest: { sources: ['@jest/globals'], expect: ['expect'] },
  node: { sources: ['node:assert', 'node:assert/strict', 'assert', 'assert/strict'] },
  playwright: { sources: ['@playwright/test'], expect: ['expect'] },
};

const EXPECT_SOURCES = new Set(Object.values(ASSERTION_APIS).flatMap((api) => (api.expect ? api.sources : [])));
const NODE_ASSERT_SOURCES = new Set(ASSERTION_APIS.node.sources);
const VITEST_ASSERT = new Set(ASSERTION_APIS.vitest.assertExports);
// Sources whose exports are test-runner API. A call into one of them that is
// not an assertion is resolved and counted as a non-assertion.
const RUNNER_SOURCES = new Set([...EXPECT_SOURCES, 'node:test']);

const TEST_NAMES = new Set(['it', 'test', 'fit', 'xit', 'xtest', 'describe', 'fdescribe', 'xdescribe']);
const DESCRIBE_NAMES = new Set(['describe', 'fdescribe', 'xdescribe']);
const ALLOWED_MODS = new Set([
  'only', 'skip', 'todo', 'fixme', 'fail', 'slow', 'concurrent', 'sequential', 'serial', 'parallel', 'each',
  'skipIf', 'runIf', 'describe',
]);
const GLOBAL_RUNNER = new Set([
  'it', 'test', 'describe', 'fit', 'xit', 'xtest', 'fdescribe', 'xdescribe', 'expect', 'beforeEach', 'afterEach',
  'beforeAll', 'afterAll', 'jest', 'vi',
]);
const GLOBAL_BUILTIN = new Set([
  'console', 'Math', 'JSON', 'Object', 'Array', 'Promise', 'Number', 'String', 'Boolean', 'Date', 'Symbol', 'BigInt',
  'Reflect', 'Error', 'TypeError', 'RangeError', 'Map', 'Set', 'WeakMap', 'WeakSet', 'RegExp', 'URL', 'URLSearchParams',
  'Buffer', 'parseInt', 'parseFloat', 'isNaN', 'isFinite', 'setTimeout', 'clearTimeout', 'setInterval', 'clearInterval',
  'queueMicrotask', 'structuredClone', 'fetch', 'encodeURIComponent', 'decodeURIComponent', 'require',
]);
const EQ_MATCHERS = new Set(['toBe', 'toEqual', 'toStrictEqual']);
const ASSERT_EQ_METHODS = new Set(['equal', 'strictEqual', 'deepEqual', 'deepStrictEqual']);
const BARE_MOCK_MATCHERS = new Set([
  'toHaveBeenCalled', 'toBeCalled', 'toHaveBeenCalledTimes', 'toBeCalledTimes', 'toHaveBeenCalledOnce',
]);
const MOCK_CALLS = new Set(['mock', 'doMock', 'unstable_mockModule']);
const EXTENSIONS = ['.ts', '.tsx', '.mts', '.cts', '.js', '.jsx', '.mjs', '.cjs'];
const MAX_DEPTH = 3;
const MAX_HOPS = 6;

function emit(record) {
  process.stdout.write(`${JSON.stringify(record)}\n`);
}

function readStdin() {
  return JSON.parse(fs.readFileSync(0, 'utf8'));
}

// createRequire needs an absolute path, so a relative repo is resolved first.
function loadTypeScript(tsRoot) {
  try {
    return { ts: createRequire(path.join(path.resolve(tsRoot), 'package.json'))('typescript') };
  } catch (error) {
    return { reason: `typescript not found in the repo (${String(error.code || error.message).slice(0, 80)})` };
  }
}

class Walker {
  constructor(ts, root) {
    this.ts = ts;
    this.root = root;
    this.sources = new Map();
    this.scopes = new WeakMap();
    this.exportCache = new WeakMap();
  }

  // ---- files and modules -------------------------------------------------

  load(abs) {
    if (this.sources.has(abs)) return this.sources.get(abs);
    let sf = null;
    try {
      const text = fs.readFileSync(abs, 'utf8');
      sf = this.ts.createSourceFile(abs, text, this.ts.ScriptTarget.Latest, true, this.scriptKind(abs));
    } catch (error) {
      sf = null;
    }
    this.sources.set(abs, sf);
    return sf;
  }

  scriptKind(abs) {
    const { ScriptKind } = this.ts;
    const ext = path.extname(abs);
    if (ext === '.tsx') return ScriptKind.TSX;
    if (ext === '.jsx') return ScriptKind.JSX;
    if (['.ts', '.mts', '.cts'].includes(ext)) return ScriptKind.TS;
    return ScriptKind.JS;
  }

  isFile(abs) {
    try {
      return fs.statSync(abs).isFile();
    } catch (error) {
      return false;
    }
  }

  resolveModule(fromSf, spec) {
    const base = path.resolve(path.dirname(fromSf.fileName), spec);
    const stem = base.replace(/\.(m|c)?jsx?$/, '');
    const candidates = [base];
    for (const ext of EXTENSIONS) candidates.push(`${base}${ext}`, `${stem}${ext}`);
    for (const ext of EXTENSIONS) candidates.push(path.join(base, `index${ext}`));
    const hit = candidates.find((candidate) => this.isFile(candidate));
    if (!hit) return null;
    const rel = path.relative(this.root, hit);
    if (rel.startsWith('..') || path.isAbsolute(rel)) return null;
    return this.load(hit);
  }

  rel(sf) {
    return path.relative(this.root, sf.fileName).split(path.sep).join('/');
  }

  // ---- syntax helpers ----------------------------------------------------

  unwrap(node) {
    const { SyntaxKind: S } = this.ts;
    let cur = node;
    while (
      cur &&
      [S.ParenthesizedExpression, S.AsExpression, S.NonNullExpression, S.TypeAssertionExpression, S.SatisfiesExpression,
        S.AwaitExpression].includes(cur.kind)
    ) {
      cur = cur.expression;
    }
    return cur;
  }

  isFunctionLike(node) {
    const { SyntaxKind: S } = this.ts;
    return !!node && [S.ArrowFunction, S.FunctionExpression, S.FunctionDeclaration, S.MethodDeclaration].includes(node.kind);
  }

  line(node) {
    const sf = node.getSourceFile();
    return sf.getLineAndCharacterOfPosition(node.getStart(sf)).line + 1;
  }

  endLine(node) {
    const sf = node.getSourceFile();
    return sf.getLineAndCharacterOfPosition(node.getEnd()).line + 1;
  }

  text(node) {
    return node.getText(node.getSourceFile()).replace(/\s+/g, ' ').trim();
  }

  isStringLike(node) {
    const { SyntaxKind: S } = this.ts;
    return !!node && [S.StringLiteral, S.NoSubstitutionTemplateLiteral, S.TemplateExpression].includes(node.kind);
  }

  titleOf(node) {
    const { SyntaxKind: S } = this.ts;
    if (!node) return '<dynamic>';
    if (node.kind === S.StringLiteral || node.kind === S.NoSubstitutionTemplateLiteral) return node.text;
    if (node.kind === S.TemplateExpression) return this.text(node).slice(1, -1);
    return '<dynamic>';
  }

  collectNames(pattern, out = []) {
    const { SyntaxKind: S } = this.ts;
    if (!pattern) return out;
    if (pattern.kind === S.Identifier) out.push({ local: pattern.text, imported: pattern.text });
    if (pattern.kind === S.ObjectBindingPattern) {
      for (const el of pattern.elements) {
        if (el.name.kind === S.Identifier) {
          out.push({ local: el.name.text, imported: (el.propertyName && el.propertyName.text) || el.name.text });
        } else {
          this.collectNames(el.name, out);
        }
      }
    }
    if (pattern.kind === S.ArrayBindingPattern) {
      for (const el of pattern.elements) if (el.name) this.collectNames(el.name, out);
    }
    return out;
  }

  // The leftmost identifier of a property chain and the property names above it.
  peel(expr) {
    const { SyntaxKind: S } = this.ts;
    const mods = [];
    let cur = this.unwrap(expr);
    while (cur && cur.kind === S.PropertyAccessExpression) {
      mods.unshift(cur.name.text);
      cur = this.unwrap(cur.expression);
    }
    if (cur && cur.kind === S.Identifier) return { root: cur, mods };
    return { root: null, mods, tail: cur };
  }

  // ---- scopes and bindings -----------------------------------------------

  scopeMap(node) {
    const { SyntaxKind: S } = this.ts;
    const isScope = this.isFunctionLike(node) || [S.Block, S.SourceFile, S.ModuleBlock].includes(node.kind);
    if (!isScope) return null;
    if (this.scopes.has(node)) return this.scopes.get(node);
    const map = new Map();
    const add = (name, binding) => {
      if (!map.has(name)) map.set(name, binding);
    };
    if (this.isFunctionLike(node)) {
      for (const param of node.parameters) for (const n of this.collectNames(param.name)) add(n.local, { kind: 'param' });
    }
    for (const stmt of node.statements || []) this.scanStatement(stmt, add);
    this.scopes.set(node, map);
    return map;
  }

  requireSource(init) {
    const { SyntaxKind: S } = this.ts;
    const call = this.unwrap(init);
    if (
      call && call.kind === S.CallExpression && call.expression.kind === S.Identifier && call.expression.text === 'require' &&
      call.arguments.length === 1 && call.arguments[0].kind === S.StringLiteral
    ) {
      return call.arguments[0].text;
    }
    return null;
  }

  scanStatement(stmt, add) {
    const { SyntaxKind: S } = this.ts;
    if (stmt.kind === S.FunctionDeclaration && stmt.name) add(stmt.name.text, { kind: 'function', fn: stmt });
    if (stmt.kind === S.ClassDeclaration && stmt.name) add(stmt.name.text, { kind: 'class' });
    if (stmt.kind === S.ImportDeclaration && stmt.importClause && stmt.moduleSpecifier.kind === S.StringLiteral) {
      const source = stmt.moduleSpecifier.text;
      const clause = stmt.importClause;
      if (clause.name) add(clause.name.text, { kind: 'import', source, imported: 'default', from: stmt });
      const named = clause.namedBindings;
      if (named && named.kind === S.NamespaceImport) add(named.name.text, { kind: 'import', source, imported: '*', from: stmt });
      if (named && named.kind === S.NamedImports) {
        for (const el of named.elements) {
          add(el.name.text, { kind: 'import', source, imported: (el.propertyName || el.name).text, from: stmt });
        }
      }
    }
    if (stmt.kind === S.VariableStatement) {
      for (const decl of stmt.declarationList.declarations) {
        const required = decl.initializer && this.requireSource(decl.initializer);
        const init = decl.initializer && this.unwrap(decl.initializer);
        for (const n of this.collectNames(decl.name)) {
          if (required) {
            const whole = decl.name.kind === S.Identifier;
            add(n.local, { kind: 'import', source: required, imported: whole ? '*' : n.imported, from: stmt });
          } else if (decl.name.kind === S.Identifier && init && this.isFunctionLike(init)) {
            add(n.local, { kind: 'function', fn: init });
          } else {
            add(n.local, { kind: 'var', init: decl.name.kind === S.Identifier ? init : null, node: decl });
          }
        }
      }
    }
  }

  lookup(name, node) {
    for (let cur = node; cur; cur = cur.parent) {
      const map = this.scopeMap(cur);
      if (map && map.has(name)) return map.get(name);
    }
    return null;
  }

  // A binding reduced to what a call needs to know. null means a global.
  resolveBinding(name, node, hops = 0) {
    if (hops > MAX_HOPS) return { kind: 'opaque', why: 'import chain too long' };
    const { SyntaxKind: S } = this.ts;
    const b = this.lookup(name, node);
    if (!b) return null;
    if (b.kind === 'function') return { kind: 'fn', fn: b.fn };
    if (b.kind === 'class') return { kind: 'class' };
    if (b.kind === 'param') return { kind: 'opaque', why: `${name} is a parameter` };
    if (b.kind === 'var') {
      const init = b.init;
      if (!init) return { kind: 'opaque', why: `${name} has no traceable declaration` };
      const { root } = this.peel(this.chainRoot(init));
      if (root) {
        const rb = this.resolveBinding(root.text, init, hops + 1);
        if (rb && rb.kind === 'listed') {
          const top = this.unwrap(init);
          const imported = top.kind === S.PropertyAccessExpression ? top.name.text : rb.imported;
          return { kind: 'listed', source: rb.source, imported };
        }
      }
      return { kind: 'opaque', why: `${name} is a variable of unknown type` };
    }
    // import
    return this.resolveImport(node.getSourceFile(), b.source, b.imported, hops + 1);
  }

  // Strip call and property wrappers down to the head expression of a chain.
  chainRoot(expr) {
    const { SyntaxKind: S } = this.ts;
    let cur = this.unwrap(expr);
    while (cur && (cur.kind === S.CallExpression || cur.kind === S.PropertyAccessExpression)) {
      cur = this.unwrap(cur.expression);
    }
    return cur;
  }

  resolveImport(fromSf, source, imported, hops) {
    if (hops > MAX_HOPS) return { kind: 'opaque', why: 'import chain too long' };
    if (source.startsWith('.')) {
      const target = this.resolveModule(fromSf, source);
      if (!target) return { kind: 'opaque', why: `module ${source} not found in the repo` };
      if (imported === '*') return { kind: 'ns', sf: target };
      return this.resolveExport(target, imported, hops + 1);
    }
    if (RUNNER_SOURCES.has(source) || NODE_ASSERT_SOURCES.has(source)) return { kind: 'listed', source, imported };
    return { kind: 'pkg', source };
  }

  exportsOf(sf) {
    if (this.exportCache.has(sf)) return this.exportCache.get(sf);
    const { SyntaxKind: S } = this.ts;
    const map = new Map();
    const stars = [];
    const exported = (stmt) => (stmt.modifiers || []).some((m) => m.kind === S.ExportKeyword);
    const isDefault = (stmt) => (stmt.modifiers || []).some((m) => m.kind === S.DefaultKeyword);
    for (const stmt of sf.statements) {
      if ((stmt.kind === S.FunctionDeclaration || stmt.kind === S.ClassDeclaration) && exported(stmt)) {
        if (isDefault(stmt)) map.set('default', { fn: stmt, name: stmt.name && stmt.name.text });
        else if (stmt.name) map.set(stmt.name.text, { local: stmt.name.text });
      }
      if (stmt.kind === S.VariableStatement && exported(stmt)) {
        for (const decl of stmt.declarationList.declarations) {
          for (const n of this.collectNames(decl.name)) map.set(n.local, { local: n.local });
        }
      }
      if (stmt.kind === S.ExportDeclaration) {
        const spec = stmt.moduleSpecifier && stmt.moduleSpecifier.text;
        if (stmt.exportClause && stmt.exportClause.kind === S.NamedExports) {
          for (const el of stmt.exportClause.elements) {
            const exportedName = el.name.text;
            const original = (el.propertyName || el.name).text;
            map.set(exportedName, spec ? { reexport: spec, imported: original } : { local: original });
          }
        } else if (spec && !stmt.exportClause) {
          stars.push(spec);
        }
      }
      if (stmt.kind === S.ExportAssignment) map.set('default', { expr: stmt.expression });
    }
    const result = { map, stars };
    this.exportCache.set(sf, result);
    return result;
  }

  resolveExport(sf, name, hops) {
    if (hops > MAX_HOPS) return { kind: 'opaque', why: 'import chain too long' };
    const { map, stars } = this.exportsOf(sf);
    const hit = map.get(name);
    if (hit) {
      if (hit.fn) return { kind: 'fn', fn: hit.fn };
      if (hit.local) return this.resolveBinding(hit.local, sf, hops + 1) || { kind: 'opaque', why: `${name} is undeclared` };
      if (hit.reexport) return this.resolveImport(sf, hit.reexport, hit.imported, hops + 1);
      if (hit.expr) {
        const expr = this.unwrap(hit.expr);
        if (this.isFunctionLike(expr)) return { kind: 'fn', fn: expr };
        if (expr.kind === this.ts.SyntaxKind.Identifier) {
          return this.resolveBinding(expr.text, sf, hops + 1) || { kind: 'opaque', why: 'default export is undeclared' };
        }
      }
      return { kind: 'opaque', why: `export ${name} cannot be traced` };
    }
    for (const spec of stars) {
      const target = spec.startsWith('.') ? this.resolveModule(sf, spec) : null;
      if (target) {
        const found = this.resolveExport(target, name, hops + 1);
        if (found && found.kind !== 'opaque') return found;
      } else if (!spec.startsWith('.') && (RUNNER_SOURCES.has(spec) || NODE_ASSERT_SOURCES.has(spec))) {
        return { kind: 'listed', source: spec, imported: name };
      }
    }
    return { kind: 'opaque', why: `export ${name} not found` };
  }

  // ---- classification ----------------------------------------------------

  isRunnerExpect(ident) {
    const rb = this.resolveBinding(ident.text, ident);
    if (rb === null) return ident.text === 'expect';
    return rb.kind === 'listed' && EXPECT_SOURCES.has(rb.source) && rb.imported === 'expect';
  }

  // expect(x).matcher(...), expect(x).not.matcher(...), expect.soft(x).matcher(...)
  matcherOf(call) {
    const { SyntaxKind: S } = this.ts;
    const callee = call.expression;
    if (callee.kind !== S.PropertyAccessExpression) return null;
    let negated = false;
    let cur = callee.expression;
    while (cur && (cur.kind === S.PropertyAccessExpression || cur.kind === S.NonNullExpression)) {
      if (cur.kind === S.PropertyAccessExpression && cur.name.text === 'not') negated = true;
      cur = cur.expression;
    }
    if (!cur || cur.kind !== S.CallExpression) return null;
    const head = cur.expression;
    let ident = null;
    if (head.kind === S.Identifier) ident = head;
    if (head.kind === S.PropertyAccessExpression && head.expression.kind === S.Identifier && ['soft', 'poll'].includes(head.name.text)) {
      ident = head.expression;
    }
    if (!ident || !this.isRunnerExpect(ident)) return null;
    return { name: callee.name.text, negated, subject: cur.arguments[0], args: call.arguments, node: call, via: 'expect' };
  }

  // The test or describe declaration a call makes, or null.
  testInfo(call) {
    const { SyntaxKind: S } = this.ts;
    let target = call.expression;
    let viaCall = false;
    if (this.unwrap(target) && this.unwrap(target).kind === S.CallExpression) {
      target = this.unwrap(target).expression;
      viaCall = true;
    }
    const { root, mods: rawMods } = this.peel(target);
    if (!root) return null;
    const rb = this.resolveBinding(root.text, root);
    let base = null;
    if (rb === null) base = GLOBAL_RUNNER.has(root.text) && TEST_NAMES.has(root.text) ? root.text : null;
    else if (rb.kind === 'listed' && RUNNER_SOURCES.has(rb.source)) {
      if (TEST_NAMES.has(rb.imported)) base = rb.imported;
      else if (rb.imported === 'default' && rb.source === 'node:test') base = 'test';
    }
    if (!base) return null;
    if (rawMods.some((m) => !ALLOWED_MODS.has(m))) return null;
    let mods = rawMods;
    let kind = DESCRIBE_NAMES.has(base) ? 'describe' : 'test';
    if (base === 'test' && mods[0] === 'describe') {
      kind = 'describe';
      mods = mods.slice(1);
    }
    if (viaCall && !mods.some((m) => ['each', 'skipIf', 'runIf'].includes(m))) return null;
    if (!viaCall && mods.some((m) => ['each', 'skipIf', 'runIf'].includes(m))) return null;
    const focused = ['fit', 'fdescribe'].includes(base) || mods.includes('only');
    const skipMods = mods.filter((m) => ['skip', 'todo', 'fixme'].includes(m));
    const skipped = ['xit', 'xtest', 'xdescribe'].includes(base) || skipMods.length > 0;
    const first = call.arguments[0];
    const fn = [...call.arguments].reverse().find((a) => this.isFunctionLike(this.unwrap(a)));
    // A title followed by anything is a declaration, so a named callback
    // (test('x', body)) is a test; test.skip(condition, reason) has no title.
    const declaration = this.isStringLike(first) && (mods.includes('todo') || mods.includes('fixme') || call.arguments.length >= 2 || viaCall);
    const bareSkip = skipMods.length > 0 && !declaration && ['skip', 'fixme'].includes(skipMods[0]);
    const form = [root.text, ...rawMods].join('.');
    return { kind, mods, focused, skipped, declaration, bareSkip, form, fn, first, markerNode: this.markerNode(target, root) };
  }

  markerNode(target, root) {
    const { SyntaxKind: S } = this.ts;
    const t = this.unwrap(target);
    return t.kind === S.PropertyAccessExpression ? t.name : root;
  }

  // ---- body analysis -----------------------------------------------------

  resolveCallee(expr, node) {
    const { SyntaxKind: S } = this.ts;
    const callee = this.unwrap(expr);
    if (!callee) return { state: 'unknown', why: 'empty callee' };
    if (callee.kind === S.ImportKeyword) return { state: 'unknown', why: 'dynamic import' };
    if (this.isFunctionLike(callee)) return { state: 'trace', fn: callee };
    if (callee.kind === S.ElementAccessExpression) return { state: 'unknown', why: 'computed callee' };
    if (callee.kind === S.Identifier) return this.classify(callee.text, callee, null);
    if (callee.kind === S.PropertyAccessExpression) {
      const { root, mods, tail } = this.peel(callee);
      if (!root) {
        const lit = tail && [S.ArrayLiteralExpression, S.StringLiteral, S.NumericLiteral, S.ObjectLiteralExpression].includes(tail.kind);
        return lit ? { state: 'nonassert' } : { state: 'unknown', why: `method ${callee.name.text} on a value of unknown type` };
      }
      return this.classify(root.text, root, mods);
    }
    return { state: 'unknown', why: 'callee is not a name' };
  }

  // Classify a call whose head identifier is `name` and whose property path is `mods`.
  classify(name, ident, mods) {
    const rb = this.resolveBinding(name, ident);
    const path = mods || [];
    if (rb === null) {
      if (GLOBAL_RUNNER.has(name) || GLOBAL_BUILTIN.has(name)) return { state: 'nonassert' };
      return { state: 'unknown', why: `${name} is not declared in the file` };
    }
    switch (rb.kind) {
      case 'listed':
        return this.classifyListed(rb, path);
      case 'fn':
        if (path.length === 0) return { state: 'trace', fn: rb.fn };
        return { state: 'unknown', why: `member of function ${name}` };
      case 'ns': {
        if (path.length !== 1) return { state: 'unknown', why: `${name} namespace path is too deep` };
        const target = this.resolveExport(rb.sf, path[0], 1);
        if (target.kind === 'fn') return { state: 'trace', fn: target.fn };
        if (target.kind === 'listed') return this.classifyListed(target, []);
        return { state: 'unknown', why: `${name}.${path[0]} cannot be traced` };
      }
      case 'pkg':
        return { state: 'unknown', why: `${rb.source} is outside the repo and not on the assertion list` };
      default:
        return { state: 'unknown', why: rb.why || `${name} cannot be resolved` };
    }
  }

  classifyListed(rb, path) {
    if (NODE_ASSERT_SOURCES.has(rb.source) || (rb.source === 'vitest' && VITEST_ASSERT.has(rb.imported))) {
      return { state: 'assertion', matcher: path.length ? path[path.length - 1] : '', via: 'assert' };
    }
    return { state: 'nonassert' };
  }

  classifyNew(expr) {
    const { SyntaxKind: S } = this.ts;
    const callee = this.unwrap(expr);
    if (callee.kind !== S.Identifier) return { state: 'unknown', why: 'constructor is not a name' };
    const rb = this.resolveBinding(callee.text, callee);
    if (rb === null) {
      return GLOBAL_BUILTIN.has(callee.text) ? { state: 'nonassert' } : { state: 'unknown', why: `${callee.text} is not declared in the file` };
    }
    if (['class', 'fn', 'listed'].includes(rb.kind)) return { state: 'nonassert' };
    if (rb.kind === 'pkg') return { state: 'unknown', why: `${rb.source} is outside the repo and not on the assertion list` };
    return { state: 'unknown', why: rb.why || `${callee.text} cannot be resolved` };
  }

  analyze(fn, depth, active) {
    const { SyntaxKind: S } = this.ts;
    const out = { assertions: [], calls: 0, unresolved: [] };
    if (active.has(fn)) return out;
    const next = new Set(active).add(fn);
    const visit = (node) => {
      // A declared helper runs only when called; calls are traced, so its
      // definition is not part of this body.
      if (node.kind === S.FunctionDeclaration) return;
      if (node.kind === S.VariableDeclaration && node.initializer && this.isFunctionLike(this.unwrap(node.initializer))) return;
      if (node.kind === S.CallExpression) this.handleCall(node, depth, next, out);
      if (node.kind === S.NewExpression) {
        out.calls += 1;
        const r = this.classifyNew(node.expression);
        if (r.state === 'unknown') out.unresolved.push(r.why);
      }
      this.ts.forEachChild(node, visit);
    };
    const body = fn.body || fn;
    visit(body);
    return out;
  }

  handleCall(node, depth, active, out) {
    out.calls += 1;
    const matcher = this.matcherOf(node);
    if (matcher) {
      out.assertions.push({ ...matcher, depth });
      return;
    }
    const r = this.resolveCallee(node.expression, node);
    if (r.state === 'assertion') {
      const callee = this.unwrap(node.expression);
      out.assertions.push({
        name: r.matcher, negated: false, subject: node.arguments[0], args: node.arguments, node, via: 'assert', depth,
        method: callee.kind === this.ts.SyntaxKind.PropertyAccessExpression ? callee.name.text : '',
      });
    } else if (r.state === 'trace') {
      if (depth >= MAX_DEPTH) {
        out.unresolved.push('helper chain deeper than 3 calls');
      } else {
        const sub = this.analyze(r.fn, depth + 1, active);
        out.assertions.push(...sub.assertions);
        out.calls += sub.calls;
        out.unresolved.push(...sub.unresolved);
      }
    } else if (r.state === 'unknown') {
      out.unresolved.push(r.why);
    }
  }

  // ---- literal and tautology checks --------------------------------------

  literalish(node) {
    const { SyntaxKind: S } = this.ts;
    const n = this.unwrap(node);
    if (!n) return false;
    if ([S.StringLiteral, S.NumericLiteral, S.NoSubstitutionTemplateLiteral, S.TrueKeyword, S.FalseKeyword, S.NullKeyword, S.BigIntLiteral].includes(n.kind)) return true;
    if (n.kind === S.Identifier) return n.text === 'undefined';
    if (n.kind === S.PrefixUnaryExpression) return this.literalish(n.operand);
    if (n.kind === S.ArrayLiteralExpression) return n.elements.every((el) => this.literalish(el));
    if (n.kind === S.ObjectLiteralExpression) {
      return n.properties.every((p) => p.kind === S.PropertyAssignment && !p.name.expression && this.literalish(p.initializer));
    }
    return false;
  }

  pure(node) {
    const { SyntaxKind: S } = this.ts;
    const n = this.unwrap(node);
    if (!n) return false;
    if (this.literalish(n) || n.kind === S.Identifier || n.kind === S.ThisKeyword) return true;
    if (n.kind === S.PropertyAccessExpression) return this.pure(n.expression);
    if (n.kind === S.ElementAccessExpression) return this.pure(n.expression) && this.literalish(n.argumentExpression);
    return false;
  }

  tautology(a) {
    const { SyntaxKind: S } = this.ts;
    if (a.negated) return null;
    const subject = a.subject;
    const arg = a.args[0];
    if (a.via === 'expect') {
      if (EQ_MATCHERS.has(a.name) && subject && arg) {
        if (this.literalish(subject) && this.literalish(arg)) return 'a literal compared to a literal';
        if (this.pure(subject) && this.pure(arg) && this.text(subject) === this.text(arg)) return 'an expression compared to itself';
      }
      const lit = subject && this.unwrap(subject);
      if (lit && a.name === 'toBeTruthy' && lit.kind === S.TrueKeyword) return 'true asserted truthy';
      if (lit && a.name === 'toBeFalsy' && lit.kind === S.FalseKeyword) return 'false asserted falsy';
      if (lit && a.name === 'toBeDefined' && this.literalish(lit) && lit.kind !== S.Identifier) return 'a literal asserted defined';
      return null;
    }
    const first = a.args[0];
    const second = a.args[1];
    if (ASSERT_EQ_METHODS.has(a.method) && first && second) {
      if (this.literalish(first) && this.literalish(second)) return 'a literal compared to a literal';
      if (this.pure(first) && this.pure(second) && this.text(first) === this.text(second)) return 'an expression compared to itself';
    }
    const target = first && this.unwrap(first);
    if ((a.method === 'ok' || a.method === '') && target && target.kind === S.TrueKeyword) return 'true asserted';
    return null;
  }

  expectedOf(a) {
    const arg = a.via === 'expect' ? a.args[0] : (ASSERT_EQ_METHODS.has(a.method) ? a.args[1] : null);
    if (!arg || !this.literalish(arg)) return null;
    return this.text(arg);
  }

  isBareMock(a) {
    return a.via === 'expect' && !a.negated && BARE_MOCK_MATCHERS.has(a.name);
  }

  // ---- file scan ---------------------------------------------------------

  scan(rel) {
    const abs = path.join(this.root, rel);
    const sf = this.load(abs);
    if (!sf) {
      emit({ kind: 'parse_error', file: rel, reason: 'unreadable' });
      return;
    }
    if (sf.parseDiagnostics && sf.parseDiagnostics.length > 0) {
      emit({ kind: 'parse_error', file: rel, reason: 'does not parse' });
      return;
    }
    this.walk(sf, rel, [], null);
  }

  walk(node, rel, stack, test) {
    const { SyntaxKind: S } = this.ts;
    if (node.kind === S.CallExpression) {
      const info = this.testInfo(node);
      if (info) {
        this.declaration(node, info, rel, stack, test);
        return;
      }
      this.mockRecord(node, rel);
    }
    this.ts.forEachChild(node, (child) => this.walk(child, rel, stack, test));
  }

  mockRecord(node, rel) {
    const { SyntaxKind: S } = this.ts;
    const { root, mods } = this.peel(node.expression);
    if (!root || mods.length !== 1 || !MOCK_CALLS.has(mods[0]) || !['vi', 'jest'].includes(root.text)) return;
    const rb = this.resolveBinding(root.text, root);
    const listed = rb === null || (rb.kind === 'listed' && RUNNER_SOURCES.has(rb.source));
    const spec = node.arguments[0];
    if (!listed || !spec || ![S.StringLiteral, S.NoSubstitutionTemplateLiteral].includes(spec.kind)) return;
    emit({ kind: 'mock', file: rel, line: this.line(node), spec: spec.text, own: spec.text.startsWith('.') });
  }

  declaration(node, info, rel, stack, test) {
    const title = this.titleOf(info.first);
    const marker = info.focused ? 'focused' : (info.declaration && info.skipped ? 'skipped' : null);
    if (info.bareSkip) {
      emit({
        kind: 'conditional_skip', file: rel, line: this.line(node), test: [...stack, ...(test ? [test] : [])].join(' > '),
        detail: `${info.form}(...) skips at run time`,
      });
    }
    if (marker) {
      emit({
        kind: 'marker', marker, form: info.form, file: rel, line: this.line(info.markerNode), title: [...stack, title].join(' > '),
      });
    }
    const path = [...stack, title];
    const fnArg = info.fn ? this.unwrap(info.fn) : null;
    if (info.kind === 'describe') {
      if (fnArg) this.ts.forEachChild(fnArg, (child) => this.walk(child, rel, path, test));
      return;
    }
    // a test: walk the body for nested skip calls, then analyze it
    if (fnArg) this.ts.forEachChild(fnArg, (child) => this.walk(child, rel, stack, title));
    for (const arg of node.arguments) if (!this.isFunctionLike(this.unwrap(arg))) this.walk(arg, rel, stack, test);
    if (info.bareSkip || (info.skipped && info.declaration) || !info.declaration) return;
    this.testRecord(node, info, rel, path, fnArg);
  }

  testRecord(node, info, rel, path, fnArg) {
    let fn = fnArg;
    let why = null;
    if (!fn) {
      const arg = node.arguments[node.arguments.length - 1];
      const target = arg && this.unwrap(arg);
      const { SyntaxKind: S } = this.ts;
      if (target && target.kind === S.Identifier) {
        const rb = this.resolveBinding(target.text, target);
        if (rb && rb.kind === 'fn') fn = rb.fn;
      }
      if (!fn) why = 'test body is not an inline function';
    }
    const record = { kind: 'test', file: rel, line: this.line(node), end_line: this.endLine(node), title: path.join(' > ') };
    if (why) {
      emit({ ...record, state: 'unknown', assertions: 0, calls: 0, unresolved: [why], tautologies: [], mock_only: false, expected: [] });
      return;
    }
    const result = this.analyze(fn, 0, new Set());
    const direct = result.assertions.filter((a) => a.depth === 0);
    const state = result.assertions.length > 0 ? 'has_assertion' : (result.unresolved.length > 0 ? 'unknown' : 'no_assertion');
    const tautologies = direct
      .map((a) => ({ line: this.line(a.node), detail: this.tautology(a) }))
      .filter((t) => t.detail);
    const mockOnly = direct.length > 0 && direct.length === result.assertions.length && direct.every((a) => this.isBareMock(a));
    const expected = direct.map((a) => this.expectedOf(a)).filter((x) => x !== null);
    emit({
      ...record, state, assertions: result.assertions.length, calls: result.calls,
      unresolved: [...new Set(result.unresolved)].slice(0, 3), tautologies, mock_only: mockOnly, expected,
    });
  }
}

function main() {
  const request = readStdin();
  const { ts, reason } = loadTypeScript(request.tsRoot);
  if (!ts) {
    emit({ kind: 'unavailable', reason });
    return;
  }
  const walker = new Walker(ts, path.resolve(request.root));
  for (const rel of request.files) {
    try {
      walker.scan(rel);
    } catch (error) {
      emit({ kind: 'parse_error', file: rel, reason: `walker error: ${String(error.message).slice(0, 120)}` });
    }
  }
}

if (require.main === module) {
  try {
    main();
  } catch (error) {
    emit({ kind: 'unavailable', reason: `walker error: ${String(error.message).slice(0, 120)}` });
  }
}
