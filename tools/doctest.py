#!/usr/bin/env python3
"""Compiles and runs every DDoc `---` example under -betterC, and reports public definitions missing documentation or an example.
Set DC to use a compiler other than ldc2.

Usage: tools/doctest.py
"""
import glob, os, re, subprocess, sys

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.join(root, 'bin', 'doctest')
compiler = os.environ.get('DC', 'ldc2')
executable = os.path.join(out, 'doctests' + ('.exe' if os.name == 'nt' else ''))


def describe(*flags):
	"""Runs `dub describe` with `flags` and returns its non-empty output lines; exits with dub's output if it fails."""
	result = subprocess.run(['dub', 'describe', *flags, '--compiler=' + compiler], cwd=root, capture_output=True, text=True)
	if result.returncode != 0:
		sys.exit(result.stdout + result.stderr)
	return [line.strip() for line in result.stdout.splitlines() if line.strip()]


# Conditions a public definition may sit under; `version(unittest)` holds test-only code, so it is not one.
conditional = re.compile(r'(?!version\s*\(\s*unittest\s*\))(?:(version|static\s+if)\s*\((?:[^()]|\([^()]*\))*\)|debug\b(?!\s*=))\s*')


def strip_conditions(declaration):
	"""Returns `declaration` without the `version`, `static if` and `debug` conditions in front of its declaration."""
	while (match := conditional.match(declaration)):
		declaration = declaration[match.end():]
	return declaration


def ddoc_blocks(lines):
	"""Yields, for each DDoc comment, the index of the line after it and its (line number, text) pairs."""
	i = 0
	while i < len(lines):
		stripped = lines[i].strip()
		if stripped.startswith('///'):
			body = []
			while i < len(lines) and lines[i].strip().startswith('///'):
				text = lines[i].strip()[3:]
				body.append((i + 1, text[1:] if text.startswith(' ') else text))
				i += 1
			yield i, body
		elif stripped.startswith('/**') and not stripped.startswith('/**/'):
			body = []
			first = stripped[3:]
			if first.endswith('*/'):
				yield i + 1, [(i + 1, first[:-2].strip())]
				i += 1
				continue
			if first.strip():
				body.append((i + 1, first.strip()))
			i += 1
			while i < len(lines) and '*/' not in lines[i]:
				body.append((i + 1, re.sub(r'^\s*\*\s?', '', lines[i])))
				i += 1
			yield i + 1, body
			i += 1
		else:
			i += 1


def is_function(declaration):
	"""Whether the declaration `declaration` starts a function or function template, which must have an example."""
	if declaration.startswith(('struct', 'enum', 'alias', 'module', 'package struct', 'package enum')):
		return declaration.startswith('struct') and '(' in declaration.split('{')[0]
	if '=' in declaration.split('(')[0]:
		return False
	return declaration.startswith(('mixin template', 'pragma(inline')) or bool(
		re.match(r'(package\s+|extern\s*\(C\)\s*)?[\w!().\[\]* ]+?\s+\w+(\([^)]*\))?\(', declaration))


def check(path, lines, problems, examples):
	"""Appends to `problems` each definition in `lines` missing documentation, or an example if it is a function, and to `examples` each `---` example as (first line, code lines, whether it documents a `package` definition)."""
	documented = set()
	for end, body in ddoc_blocks(lines):
		declaration_index = end
		while declaration_index < len(lines) and not lines[declaration_index].strip():
			declaration_index += 1
		documented.add(declaration_index)
		declaration = strip_conditions(lines[declaration_index].strip()) if declaration_index < len(lines) else ''
		after_pragmas = declaration_index
		while after_pragmas < len(lines) and lines[after_pragmas].strip().startswith('pragma('):
			after_pragmas += 1
		package = after_pragmas < len(lines) and strip_conditions(lines[after_pragmas].strip()).startswith('package')
		found = []
		code = None
		for line, text in body:
			if text.strip() == '---':
				if code is None:
					code = (line + 1, [], package)
				else:
					found.append(code)
					code = None
			elif code is not None:
				code[1].append(text)
		ditto = any(text.strip().lower().startswith('ditto') for _, text in body)
		if not package and is_function(declaration) and not found and not ditto:
			problems.append(f'{path}:{declaration_index + 1}: documented without an example: {declaration}')
		examples += found

	# Flags top-level declarations with no DDoc directly above; conditional blocks do not count as nesting, and helpers/tests sections are skipped.
	skip = ('mixin(', '//', '/*', '*', 'import', 'static import', 'public import', 'module', 'unittest', '}', '@nogc', 'version', 'debug',
		'private', 'else', '{', '~', '"', ')', ';', 'pragma(inline', 'shared static')
	opened = []
	previous = ''
	in_helpers = False
	for index, line in enumerate(lines):
		raw = line.strip()
		if raw.startswith('// ---'):
			in_helpers = raw.startswith('// --- helpers') or raw.startswith('// --- tests')
		declaration = re.sub(r'^extern\s*\(\w+\)\s*', '', strip_conditions(raw))
		depth = opened.count(False)
		continues = previous and not previous.endswith((';', '{', '}', ':', '*/')) and not previous.startswith('//')
		if not in_helpers and depth == 0 and declaration and not continues and not declaration.startswith(skip) and re.match(r'[\w(]', declaration) and index not in documented:
			above_index = index - 1
			while above_index >= 0 and lines[above_index].strip().startswith('pragma('):
				above_index -= 1
			above = lines[above_index].strip() if above_index >= 0 else ''
			if not (above.startswith('///') or above.endswith('*/')):
				problems.append(f'{path}:{index + 1}: undocumented: {declaration}')
		if line.strip():
			previous = line.strip() if strip_conditions(line.strip()) else ''
		head = line.strip().lstrip('}').strip()
		transparent = line.rstrip().endswith('{') and strip_conditions(head) == '{'
		braces = [brace for brace in line if brace in '{}']
		for position, brace in enumerate(braces):
			if brace == '{':
				opened.append(transparent and position == len(braces) - 1)
			elif opened:
				opened.pop()


def modules_in(sources):
	"""Returns the module name each file in `sources` declares."""
	return [re.search(r'^module\s+([\w.]+);', open(path, encoding='utf-8').read(), re.M).group(1) for path in sources]


def inside_root(path):
	"""Whether `path` lies inside this package's root; paths on different Windows drives do not."""
	try:
		return os.path.commonpath([root, os.path.abspath(path)]) == root
	except ValueError:
		# Windows raises this for paths on different drives, which cannot share a root.
		return False


def add_readme_examples(generated, reachable):
	"""Extracts fenced ```d blocks from README.md into generated test modules (running main() blocks and compiling module blocks)."""
	readme = os.path.join(root, 'README.md')
	if not os.path.isfile(readme):
		return
	text = open(readme, encoding='utf-8').read()
	main_re = re.compile(r'\bextern\s*\(\s*C\s*\)\s+int\s+main\s*\(\s*\)')
	module_re = re.compile(r'^\s*module\s+([\w.]+)\s*;', re.M)
	for block, match in enumerate(re.finditer(r'^```d\b[^\n]*\n(.*?)^```', text, re.M | re.S)):
		line = text[:match.start()].count('\n') + 2
		code = match.group(1)
		if module_re.search(code):
			lines = code.splitlines()
			module_line = next(index for index, text in enumerate(lines) if module_re.match(text))
			lines.insert(module_line + 1, f'#line {line + module_line + 1} "README.md"')
			open(os.path.join(out, f'doctest_readme_{block}.d'), 'w', encoding='utf-8').write('\n'.join(lines) + '\n')
		elif main_re.search(code):
			name = f'doctest_readme_{block}'
			generated.append(name)
			rewritten = main_re.sub('int doctest_readme_main()', code, count=1)
			body = [f'module {name};', f'#line {line} "README.md"', rewritten.rstrip(),
				f'#line {200000 + 1000 * block} "doctest"', 'unittest {', '\tassert(doctest_readme_main() == 0);', '}']
			open(os.path.join(out, name + '.d'), 'w', encoding='utf-8').write('\n'.join(body) + '\n')
		else:
			name = f'doctest_readme_{block}'
			generated.append(name)
			body = [f'module {name};'] + [f'static import {module};' for module in reachable]
			body += [f'#line {200000 + 1000 * block} "doctest"', 'unittest {', f'#line {line} "README.md"', code.rstrip(), '}']
			open(os.path.join(out, name + '.d'), 'w', encoding='utf-8').write('\n'.join(body) + '\n')


def main():
	"""Generates a unittest module per documented module, builds them with the sources under -betterC and runs them, then reports the documentation problems; returns the exit status."""
	os.makedirs(out, exist_ok=True)
	for old in glob.glob(os.path.join(out, '*.d')):
		os.remove(old)

	sources = sorted(glob.glob(os.path.join(root, 'source', 'bc', '**', '*.d'), recursive=True))
	# Import paths outside the root are libfp's, whose modules must be compiled in too, or they would not link.
	import_paths = describe('--import-paths')
	libraries = describe('--data=libs', '--data-list')
	dependencies = sorted(dependency for path in import_paths if not inside_root(path)
		for dependency in glob.glob(os.path.join(path, '**', '*.d'), recursive=True))
	# A root package such as `bc` only re-exports; a package like `bc.http` is a module of its own.
	reachable = [module_name for path, module_name in zip(sources + dependencies, modules_in(sources + dependencies))
		if os.path.basename(path) != 'package.d' or '.' in module_name]
	problems = []
	generated = []
	for path in sources:
		text = open(path, encoding='utf-8').read()
		module = re.search(r'^module\s+([\w.]+);', text, re.M).group(1)
		relative = os.path.relpath(path, root).replace(os.sep, '/')
		examples = []
		check(relative, text.split('\n'), problems, examples)
		for package, prefix in ((False, 'doctest_'), (True, 'bc.doctest_')):
			chosen = [(line, code) for line, code, inside in examples if inside == package]
			if not chosen:
				continue
			name = prefix + module.replace('.', '_')
			generated.append(name)
			body = [f'module {name};', f'import {module};']
			body += [f'static import {other};' for other in reachable if other != module]
			for index, (line, code) in enumerate(chosen):
				# A distinct line per unittest keeps their generated names apart.
				body.append(f'#line {100000 + 1000 * index} "doctest"')
				body.append('unittest {')
				body.append(f'#line {line} "{relative}"')
				body += code
				body.append('}')
			open(os.path.join(out, name.replace('.', '_') + '.d'), 'w', encoding='utf-8').write('\n'.join(body) + '\n')

	add_readme_examples(generated, reachable)
	runner = ['module doctest_runner;', 'import core.stdc.stdio : printf;']
	runner += [f'static import {name};' for name in generated]
	runner += ['extern(C) int main() {', '\tint total = 0;']
	runner += [f'\tforeach (test; __traits(getUnitTests, {name})) {{ test(); ++total; }}' for name in generated]
	runner += ['\tprintf("doctest: all %d examples passed.\\n", total);', '\treturn 0;', '}']
	open(os.path.join(out, 'doctest_runner.d'), 'w', encoding='utf-8').write('\n'.join(runner) + '\n')

	for problem in problems:
		print(problem)

	debug_flag = '-debug' if 'dmd' in os.path.basename(compiler) else '-d-debug'
	command = [compiler, '-betterC', '-checkaction=C', '-unittest', debug_flag, *('-I' + path for path in import_paths), '-I' + out,
		'-of=' + executable, *('-L-l' + library for library in libraries)] + sources + dependencies + sorted(glob.glob(os.path.join(out, '*.d')))
	if subprocess.run(command, cwd=root).returncode != 0:
		return 1
	if subprocess.run([executable], cwd=root).returncode != 0:
		return 1
	if problems:
		print(f'doctest: {len(problems)} documentation problems')
		return 1
	return 0


if __name__ == '__main__':
	sys.exit(main())
