#!/usr/bin/env node
// Builds the generated inputs of the Nuntiare documentation site from the
// repository's own Markdown docs (README.md, docs/DESIGN.md, CHANGELOG.md).

import { existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { REPO_URL, withBase } from '../src/lib/site.mjs';

const SITE_DIR = path.resolve(fileURLToPath(new URL('../', import.meta.url)));
const ROOT = path.resolve(SITE_DIR, '../..');
const BLOB_URL = `${REPO_URL}/blob/main/`;
const TREE_URL = `${REPO_URL}/tree/main/`;
const VERBOSE = process.argv.includes('--verbose');

function fail(message) {
	throw new Error(message);
}

function assert(condition, message) {
	if (!condition) fail(message);
}

function readText(rel) {
	const abs = path.join(ROOT, rel);
	assert(existsSync(abs), `missing input file: ${rel}`);
	return readFileSync(abs, 'utf8').replace(/^\uFEFF/, '').replace(/\r\n?/g, '\n');
}

function ensureDir(abs) {
	mkdirSync(abs, { recursive: true });
}

function writeOut(abs, text) {
	ensureDir(path.dirname(abs));
	writeFileSync(abs, text.endsWith('\n') ? text : `${text}\n`);
}

function writeJson(rel, data) {
	writeOut(path.join(SITE_DIR, rel), JSON.stringify(data, null, 2));
}

const FENCE = /^(\s*(?:>\s?)*)(`{3,}|~{3,})(.*)$/;
const HEADING = /^ {0,3}(#{1,6})[ \t]+(.+?)[ \t]*$/;

function classify(lines) {
	const kinds = new Array(lines.length);
	let open = null;
	for (let i = 0; i < lines.length; i++) {
		const m = FENCE.exec(lines[i]);
		if (!open) {
			if (m && !(m[2][0] === '`' && m[3].includes('`'))) {
				open = { ch: m[2][0], len: m[2].length };
				kinds[i] = 'open';
			} else {
				kinds[i] = 'text';
			}
		} else if (m && m[2][0] === open.ch && m[2].length >= open.len && m[3].trim() === '') {
			open = null;
			kinds[i] = 'close';
		} else {
			kinds[i] = 'code';
		}
	}
	assert(open === null, 'unterminated code fence');
	return kinds;
}

function headingsOf(lines) {
	const kinds = classify(lines);
	const out = [];
	for (let i = 0; i < lines.length; i++) {
		if (kinds[i] !== 'text') continue;
		const m = HEADING.exec(lines[i]);
		if (m) out.push({ index: i, level: m[1].length, text: m[2].replace(/\s+#+\s*$/, '').trim() });
	}
	return out;
}

function headingPlainText(text) {
	return text
		.replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
		.replace(/\[([^\]]*)\]\([^)]*\)/g, '$1')
		.replace(/`/g, '')
		.replace(/[*]/g, '')
		.replace(/<[^>]+>/g, '');
}

function slugify(text) {
	return headingPlainText(text)
		.toLowerCase()
		.replace(/[^\p{L}\p{M}\p{N}\p{Pc}\- ]/gu, '')
		.replace(/ /g, '-');
}

function slugSetOf(markdown) {
	const seen = new Map();
	const slugs = new Set();
	for (const h of headingsOf(markdown.split('\n'))) {
		const base = slugify(h.text);
		const count = seen.get(base) ?? 0;
		seen.set(base, count + 1);
		slugs.add(count === 0 ? base : `${base}-${count}`);
	}
	return slugs;
}

function trimBlank(lines) {
	let a = 0;
	let b = lines.length;
	while (a < b && lines[a].trim() === '') a++;
	while (b > a && lines[b - 1].trim() === '') b--;
	return lines.slice(a, b);
}

function section(markdown, level, matcher, label) {
	const lines = markdown.split('\n');
	const heads = headingsOf(lines);
	const found = heads.filter((h) => h.level === level && (typeof matcher === 'string' ? h.text === matcher : matcher(h.text)));
	assert(found.length === 1, `expected exactly one ${'#'.repeat(level)} section "${label ?? matcher}", found ${found.length}`);
	const head = found[0];
	const next = heads.find((h) => h.index > head.index && h.level <= level);
	const end = next ? next.index : lines.length;
	return { title: head.text, level, body: trimBlank(lines.slice(head.index + 1, end)).join('\n') };
}

function stripH1(markdown, file) {
	const lines = markdown.split('\n');
	let first = 0;
	while (first < lines.length && lines[first].trim() === '') first++;
	assert(/^# \S/.test(lines[first] ?? ''), `${file} does not start with a "# Title" line`);
	const rest = lines.slice(first + 1);
	const others = headingsOf(rest).filter((h) => h.level === 1);
	assert(others.length === 0, `${file} has a second level-1 heading: "${others[0]?.text}"`);
	return trimBlank(rest).join('\n');
}

function fencedBlocks(markdown) {
	const lines = markdown.split('\n');
	const kinds = classify(lines);
	const blocks = [];
	let current = null;
	for (let i = 0; i < lines.length; i++) {
		if (kinds[i] === 'open') {
			current = { info: FENCE.exec(lines[i])[3].trim(), lines: [], start: i };
		} else if (kinds[i] === 'code') {
			current.lines.push(lines[i]);
		} else if (kinds[i] === 'close') {
			blocks.push({ info: current.info, code: current.lines.join('\n'), start: current.start, end: i });
			current = null;
		}
	}
	return { blocks, lines };
}

const SITE_ROUTES = {
	'docs/DESIGN.md': '/design/',
	'CHANGELOG.md': '/changelog/',
};

const slugCache = new Map();
function slugsOfFile(rel) {
	if (!slugCache.has(rel)) slugCache.set(rel, slugSetOf(readText(rel)));
	return slugCache.get(rel);
}

const rewrittenLinks = [];

function rewriteTarget(raw, ctx) {
	if (/^(?:https?:|mailto:|tel:)/i.test(raw) || raw.startsWith('//')) return raw;

	if (raw.startsWith('#')) {
		const anchor = raw.slice(1);
		if (anchor) {
			assert(slugsOfFile(ctx.srcFile).has(anchor), `${ctx.srcFile}: link "${raw}" points at a heading that does not exist`);
		}
		return ctx.anchorBase ? `${withBase(ctx.anchorBase)}${raw}` : raw;
	}

	const hash = raw.indexOf('#');
	const rel = hash < 0 ? raw : raw.slice(0, hash);
	const anchor = hash < 0 ? '' : raw.slice(hash + 1);
	assert(rel !== '', `${ctx.srcFile}: empty link target "${raw}"`);
	assert(!/^[a-z][a-z0-9+.-]*:/i.test(rel), `${ctx.srcFile}: unsupported link scheme in "${raw}"`);

	const resolved = path.posix.normalize(path.posix.join(path.posix.dirname(ctx.srcFile), decodeURI(rel)));
	assert(!resolved.startsWith('..') && !path.posix.isAbsolute(resolved), `${ctx.srcFile}: link "${raw}" leaves the repository`);
	const abs = path.join(ROOT, resolved);
	assert(existsSync(abs), `${ctx.srcFile}: link "${raw}" points at ${resolved}, which does not exist`);

	const route = SITE_ROUTES[resolved];
	if (route) {
		if (anchor) assert(slugsOfFile(resolved).has(anchor), `${ctx.srcFile}: link "${raw}" points at "#${anchor}", which is not a heading of ${resolved}`);
		return anchor ? `${withBase(route)}#${anchor}` : withBase(route);
	}

	const isDir = statSync(abs).isDirectory();
	return `${isDir ? TREE_URL : BLOB_URL}${resolved}${anchor ? `#${anchor}` : ''}`;
}

const LINK = /(!?)\[((?:[^\[\]]|\[[^\]]*\])*)\]\(\s*(<[^>]*>|[^)\s]*)(\s+(?:"[^"]*"|'[^']*'))?\s*\)/g;

function maskCode(line) {
	const spans = [];
	let out = '';
	let i = 0;
	while (i < line.length) {
		if (line[i] !== '`') {
			out += line[i++];
			continue;
		}
		let n = 0;
		while (line[i + n] === '`') n++;
		let found = -1;
		let j = i + n;
		while (j < line.length) {
			const k = line.indexOf('`', j);
			if (k < 0) break;
			let m = 0;
			while (line[k + m] === '`') m++;
			if (m === n) {
				found = k;
				break;
			}
			j = k + m;
		}
		if (found < 0) {
			out += line.slice(i, i + n);
			i += n;
		} else {
			spans.push(line.slice(i, found + n));
			out += `\u0000${spans.length - 1}\u0000`;
			i = found + n;
		}
	}
	return { out, spans };
}

function unmask(text, spans) {
	return text.replace(/\u0000(\d+)\u0000/g, (_, k) => spans[Number(k)]);
}

function rewriteLinksInLine(line, ctx) {
	const { out, spans } = maskCode(line);
	const replaced = out.replace(LINK, (match, bang, label, rawTarget, title) => {
		let target = rawTarget;
		if (target.startsWith('<')) target = target.slice(1, -1);
		if (bang) return match;
		const next = rewriteTarget(target, ctx);
		if (next === target) return match;
		rewrittenLinks.push(`${ctx.srcFile}: ${target} -> ${next}`);
		return `[${unmask(label, spans)}](${next}${title ?? ''})`;
	});
	return unmask(replaced, spans);
}

function transform(markdown, ctx) {
	const lines = markdown.split('\n');
	const kinds = classify(lines);
	const shift = ctx.shift ?? 0;
	for (let i = 0; i < lines.length; i++) {
		if (kinds[i] === 'open') {
			const m = FENCE.exec(lines[i]);
			const words = m[3].trim().split(/\s+/);
			if (words[0] === 'lua') {
				words[0] = 'luau';
				lines[i] = `${m[1]}${m[2]}${words.join(' ')}`;
			}
		} else if (kinds[i] === 'text') {
			const h = HEADING.exec(lines[i]);
			if (h && shift !== 0) {
				const level = h[1].length + shift;
				assert(level >= 1 && level <= 6, `${ctx.srcFile}: heading "${h[2]}" would move to level ${level}`);
				lines[i] = `${'#'.repeat(level)} ${h[2]}`;
			}
			lines[i] = rewriteLinksInLine(lines[i], ctx);
		}
	}
	return lines.join('\n');
}

function frontmatter({ title, description, template, toc }) {
	const lines = ['---', `title: ${JSON.stringify(title)}`, `description: ${JSON.stringify(description)}`];
	if (template) lines.push(`template: ${template}`);
	lines.push('editUrl: false');
	if (toc) lines.push(`tableOfContents: { minHeadingLevel: ${toc.min}, maxHeadingLevel: ${toc.max} }`);
	lines.push('---', '');
	return lines.join('\n');
}

function assertMdxSafe(name, text) {
	const lines = text.replace(/^---\n[\s\S]*?\n---\n/, '').split('\n');
	const kinds = classify(lines);
	lines.forEach((line, i) => {
		if (kinds[i] !== 'text') return;
		if (/^\s*(?:import\s|<\/?[A-Z][A-Za-z]*[\s/>])/.test(line)) return;
		const prose = maskCode(line).out;
		assert(!/[{}<]/.test(prose), `${name}:${i + 1}: raw "{", "}" or "<" in MDX prose: ${line.trim()}`);
	});
}

function readVersion() {
	const m = /\bVERSION\s*=\s*"([^"]+)"/.exec(readText('src/init.luau'));
	if (m) return m[1];
	const rm = /releases\/tag\/v(\d+\.\d+\.\d+)/.exec(readText('README.md'));
	assert(rm, 'Could not detect Nuntiare version');
	return rm[1];
}

function categoryOf(id) {
	if (id.startsWith('deferred_')) return 'deferred';
	if (id.startsWith('churn_') || id.startsWith('once_') || id.startsWith('wait_')) return 'lifecycle';
	if (id.startsWith('spawn_') || id.startsWith('run_')) return 'helpers';
	return 'immediate';
}

function parseDesignBenchmarks(design, version) {
	const sec = section(design, 2, (t) => t.startsWith('Benchmark Results'), 'DESIGN.md Benchmark Results').body;
	const rows = [];
	for (const line of sec.split('\n')) {
		if (!line.startsWith('| `')) continue;
		const cells = line.split('|').slice(1, -1).map((c) => c.trim());
		assert(cells.length === 7, `unexpected benchmark row: ${line}`);
		const m = /^`([^`]+)`\s*(.*)$/.exec(cells[0]);
		assert(m, `could not parse workload cell: ${cells[0]}`);
		const id = m[1];
		const detail = m[2].replace(/^\((.*)\)$/, '$1');
		const label = detail ? `${id} (${detail})` : id;
		const num = (s) => Number(s.replace(/\*\*/g, '').replace(/×/g, '').trim());
		rows.push({
			id,
			label,
			category: categoryOf(id),
			interpBefore: num(cells[1]),
			interpAfter: num(cells[2]),
			interpSpeedup: num(cells[3]),
			nativeBefore: num(cells[4]),
			nativeAfter: num(cells[5]),
			nativeSpeedup: num(cells[6]),
		});
	}
	assert(rows.length >= 20, `expected >= 20 benchmark rows in docs/DESIGN.md, found ${rows.length}`);

	// Emit downloadable CSV for the Benchmarks page
	const csvLines = [
		'workload,category,interp_v010_ms,interp_current_ms,interp_speedup,native_v010_ms,native_current_ms,native_speedup',
		...rows.map((r) =>
			`${r.id},${r.category},${r.interpBefore.toFixed(3)},${r.interpAfter.toFixed(3)},${r.interpSpeedup.toFixed(2)},${r.nativeBefore.toFixed(3)},${r.nativeAfter.toFixed(3)},${r.nativeSpeedup.toFixed(2)}`
		),
	];
	const csvPath = path.join(SITE_DIR, 'public/data/benchmarks.csv');
	writeOut(csvPath, csvLines.join('\n'));
	const csvStat = statSync(csvPath);

	return {
		version,
		repoUrl: REPO_URL,
		rounds: 11,
		rows,
		downloads: [
			{
				filename: 'benchmarks.csv',
				href: withBase('/data/benchmarks.csv'),
				label: 'Nuntiare 25-workload paired benchmark (v0.1.0 vs current)',
				description: 'P-core pinned median milliseconds across 11 alternating rounds in both Interpreted and @native Luau.',
				rows: rows.length,
				bytes: csvStat.size,
			},
		],
	};
}

function buildQuickStart(readme) {
	const topEnd = readme.indexOf('\n## ');
	const intro = topEnd >= 0 ? readme.slice(0, topEnd) : readme;
	const introBlocks = fencedBlocks(intro).blocks;
	const exSec = section(readme, 2, 'Examples', 'README Examples').body;
	const exBlocks = fencedBlocks(exSec).blocks;
	assert(introBlocks.length >= 1 && exBlocks.length >= 2, 'Expected intro + example code blocks in README.md');
	return {
		tabs: [
			{ id: 'basic-signal', label: 'Basic signal', title: 'signal.luau', code: introBlocks[0].code },
			{ id: 'fire-immediate', label: 'FireImmediate', title: 'bridge.luau', code: exBlocks[0].code },
			{ id: 'run-owned', label: 'Module-owned threads', title: 'owned.luau', code: exBlocks[1].code },
		],
		lead: 'Every listener runs on its own pooled thread, follows the place SignalBehavior, and passes tables by reference without copying.',
	};
}

function main() {
	for (const rel of ['src/content/docs', 'src/content/fragments', 'public/data']) {
		rmSync(path.join(SITE_DIR, rel), { recursive: true, force: true });
	}

	const version = readVersion();
	const readme = readText('README.md');
	const design = readText('docs/DESIGN.md');
	const changelog = readText('CHANGELOG.md');

	const benchmarks = parseDesignBenchmarks(design, version);
	const quickstart = buildQuickStart(readme);
	writeJson('src/data/benchmarks.json', benchmarks);
	writeJson('src/data/quickstart.json', quickstart);

	const changelogHeads = headingsOf(changelog.split('\n')).filter((h) => h.level === 2);
	assert(changelogHeads.length >= 1, 'CHANGELOG must have at least one ## section');
	const latestSection = section(changelog, 2, changelogHeads[0].text, 'CHANGELOG latest').body;
	writeOut(
		path.join(SITE_DIR, 'src/content/fragments/whats-new.md'),
		transform(latestSection, { srcFile: 'CHANGELOG.md', anchorBase: '/changelog/' })
	);

	// 1. Home page
	const indexMdx = [
		frontmatter({
			title: 'RBXScriptSignal-faithful Luau signals',
			description: 'Fast, strictly typed signals for Roblox matching engine SignalBehavior and BindableEvent semantics.',
			template: 'splash',
		}),
		"import HomeLanding from '../../components/HomeLanding.astro';",
		"import MdFragment from '../../components/MdFragment.astro';",
		"import benchmarks from '../../data/benchmarks.json';",
		"import quickstart from '../../data/quickstart.json';",
		'',
		'<HomeLanding data={benchmarks} quickstart={quickstart}>',
		'\t<MdFragment slot="whats-new" id="whats-new" />',
		'</HomeLanding>',
	].join('\n');
	assertMdxSafe('index.mdx', indexMdx);
	writeOut(path.join(SITE_DIR, 'src/content/docs/index.mdx'), indexMdx);

	// 2. Getting started
	const whyBody = section(readme, 2, 'Why Nuntiare', 'README Why Nuntiare').body;
	const installBody = section(readme, 2, 'Install', 'README Install').body;
	const examplesBody = section(readme, 2, 'Examples', 'README Examples').body;
	const gettingStartedMd = [
		frontmatter({
			title: 'Getting started',
			description: 'Install Nuntiare, create strictly typed signals, and pass engine events without double-deferring.',
		}),
		'## Install\n\n' + transform(installBody, { srcFile: 'README.md' }),
		'\n## Why Nuntiare\n\n' + transform(whyBody, { srcFile: 'README.md' }),
		'\n## Examples\n\n' + transform(examplesBody, { srcFile: 'README.md' }),
		`\n## Next steps\n\n- Read [the API & behaviour reference](${withBase('/api/')}) for every method and dispatch rule.\n- Explore [the 25-workload benchmarks](${withBase('/benchmarks/')}) or [the design notes](${withBase('/design/')}).`,
	].join('\n');
	writeOut(path.join(SITE_DIR, 'src/content/docs/getting-started.md'), gettingStartedMd);

	// 3. API & behaviour
	const behaviourBody = section(readme, 2, 'Behaviour', 'README Behaviour').body;
	const apiBody = section(readme, 2, 'API', 'README API').body;
	const devBody = section(readme, 2, 'Development', 'README Development').body;
	const apiMd = [
		frontmatter({
			title: 'API & behaviour',
			description: 'Every method, type, dispatch rule, and threading guarantee in Nuntiare.',
		}),
		'## API\n\n' + transform(apiBody, { srcFile: 'README.md' }),
		'\n## Behaviour\n\n' + transform(behaviourBody, { srcFile: 'README.md' }),
		'\n## Development\n\n' + transform(devBody, { srcFile: 'README.md' }),
	].join('\n');
	writeOut(path.join(SITE_DIR, 'src/content/docs/api.md'), apiMd);

	// 4. Benchmarks
	const benchmarksMdx = [
		frontmatter({
			title: 'Benchmarks',
			description: '25-workload P-core pinned paired benchmarks comparing v0.1.0 against the current Nuntiare engine.',
		}),
		"import BenchmarkExplorer from '../../components/BenchmarkExplorer.astro';",
		"import CsvDownloads from '../../components/CsvDownloads.astro';",
		"import benchmarks from '../../data/benchmarks.json';",
		'',
		'Measured with `benchmarks/bench.luau` pinned to performance cores over 11 alternating rounds in both `@native` (Roblox Server) and Interpreted (Roblox Client) Luau, verifying exact delivery counts and checksums on every workload.',
		'',
		'## Interactive comparison',
		'',
		'<BenchmarkExplorer data={benchmarks} />',
		'',
		'## Raw benchmark data',
		'',
		'<CsvDownloads data={benchmarks} />',
		'',
		'## Reproducing locally',
		'',
		'```powershell',
		'powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 lune run benchmarks/bench.luau <before> src/init.luau --mode interpreted --rounds 11',
		'powershell -NoProfile -ExecutionPolicy Bypass -File benchmarks/pinned.ps1 luneblox run benchmarks/bench.luau <before> src/init.luau --mode native --rounds 11',
		'```',
	].join('\n');
	assertMdxSafe('benchmarks.mdx', benchmarksMdx);
	writeOut(path.join(SITE_DIR, 'src/content/docs/benchmarks.mdx'), benchmarksMdx);

	// 5. Design
	writeOut(
		path.join(SITE_DIR, 'src/content/docs/design.md'),
		frontmatter({
			title: 'Design',
			description: '7-field false-sentinel layout, shared-thread flat-array batch dispatch, bounded worker pool, and O(1) deferred one-shots.',
		}) + transform(stripH1(design, 'docs/DESIGN.md'), { srcFile: 'docs/DESIGN.md' })
	);

	// 6. Changelog
	writeOut(
		path.join(SITE_DIR, 'src/content/docs/changelog.md'),
		frontmatter({
			title: 'Changelog',
			description: 'Release history for Nuntiare.',
		}) + transform(stripH1(changelog, 'CHANGELOG.md'), { srcFile: 'CHANGELOG.md' })
	);

	if (VERBOSE && rewrittenLinks.length) {
		for (const l of rewrittenLinks) console.log(`  link: ${l}`);
	}
	console.log(`sync-docs: v${version}, 6 pages, ${benchmarks.rows.length} benchmark rows, ${rewrittenLinks.length} rewritten link(s)`);
}

main();
