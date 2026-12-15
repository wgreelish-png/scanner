const assert = require('node:assert/strict');
const fs = require('node:fs');
const { isBuiltin } = require('node:module');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const resources = path.resolve(__dirname, '../../CardShowScanner/Resources');
const runtime = path.join(resources, 'ScannerRuntime');
const assets = '/newscanplus/assets/js/';
const origin = 'http://127.0.0.1';
const manifest = JSON.parse(fs.readFileSync(path.join(runtime, 'manifest.json'), 'utf8'));
const pinned = manifest.files.map(file => file.path);
const features = fs.readdirSync(path.join(runtime, 'features')).filter(file => file.endsWith('.js'))
    .map(file => `/features/${file}`);
const bundledPaths = new Set([...pinned, ...features]);
const modulePaths = [...pinned.filter(file => file.startsWith(assets) && /\.m?js$/.test(file)), ...features];
const runtimeFile = file => path.join(runtime, file.slice(1));

function resolveBundlePath(specifier, importer) {
    const url = new URL(specifier, origin + importer);
    const description = `${importer} imports ${specifier}`;
    assert.equal(url.origin, origin, `Nonlocal scanner dependency: ${description}`);
    assert.ok(bundledPaths.has(url.pathname) && fs.existsSync(runtimeFile(url.pathname)),
        `Unbundled scanner dependency: ${description}`);
    return url.pathname;
}

test('scanner modules link with the named exports used by the app and worker', async () => {
    // These names are consumed through module namespaces or dynamic imports.
    // Regular static imports, including vendor hooks in features, link below.
    const hooks = {
        '/features/review.js': ['recommend'],
        '/features/collector.js': ['supportsCollector', 'refineCollector'],
        '/features/variants.js': ['supportsVariants', 'refineVariants'],
        [assets + 'core/pack.js']: ['loadPack', 'prepareCachedPackUpdate'],
        [assets + 'core/cv.js']: ['cv', 'cvReady', 'setCv', 'settle'],
        [assets + 'core/overlay.js']: ['createOverlay'],
        [assets + 'app/shared.js']: ['useScope'],
        [assets + 'app/scan-backends.js']: ['createBackend'],
        [assets + 'app/module-graph.js']: ['createModuleLoader'],
        [assets + 'app/scan-engine.js']: ['createScanEngine'],
        [assets + 'app/quickscan.js']: ['startQuickScan'],
        [assets + 'app/image-scan.js']: ['createImageScanner', 'scanImagePasses'],
        [assets + 'app/image-ocr.js']: ['refineWithOcr'],
        [assets + 'app/desk-results.js']: ['candidatesFrom', 'printingOptions', 'defaultPrinting'],
    };
    const entry = [
        ...modulePaths.map(file => `import ${JSON.stringify(file)};`),
        ...Object.entries(hooks).flatMap(([file, names], i) =>
            names.map((name, j) => `import { ${name} as hook${i}_${j} } from ${JSON.stringify(file)};`)),
    ].join('\n');
    const root = new vm.SourceTextModule(entry, { identifier: '/contract.js' });
    const loaded = new Map();
    await root.link((specifier, importer) => {
        const file = resolveBundlePath(specifier, importer.identifier);
        if (!loaded.has(file)) {
            loaded.set(file, new vm.SourceTextModule(fs.readFileSync(runtimeFile(file), 'utf8'), { identifier: file }));
        }
        return loaded.get(file);
    });
    // Linking checks names and transitive dependencies without running scanner code.
    assert.equal(root.status, 'linked');
});

test('literal dynamic scanner imports resolve to the local bundle', () => {
    const files = [
        ...modulePaths.map(file => [file, runtimeFile(file)]),
        ...['TCGTrackingBridge.js', 'DatabaseUpdater.js'].map(file => [`/${file}`, path.join(resources, file)]),
    ];
    for (const [importer, file] of files) {
        const source = fs.readFileSync(file, 'utf8').replace(/\/\*[\s\S]*?\*\/|^\s*\/\/[^\r\n]*/gm, '');
        for (const [, quote, specifier] of source.matchAll(/\bimport\s*\(\s*(["'`])([^"'`\r\n]+)\1\s*\)/g)) {
            if (specifier.startsWith('node:') && isBuiltin(specifier)) continue;
            if (quote === '`' && specifier.includes('${')) continue;
            resolveBundlePath(specifier, importer);
        }
    }
});
