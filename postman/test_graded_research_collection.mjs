import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const collection = JSON.parse(readFileSync(new URL('./Graded-Research.postman_collection.json', import.meta.url), 'utf8'));
const scripts = new Map(collection.event.map(({listen, script}) => [
    listen, new vm.Script(`(function () {\n${script.exec.join('\n')}\n}())`, {filename: `graded-research-${listen}.js`}),
]));
const credentials = {tcgt_shipper_id: '20', tcgt_beta_key: 'fixture-key-never-export'};
const base = 'https://beta.tcgtracking.com';
const generated = '2026-12-11T12:34:56Z';

function harness() {
    const values = new Map(collection.variable.map(variable => [variable.key, variable.value]));
    function run(number, body, {code = 200, raw, url, contentType = 'application/json'} = {}) {
        const item = collection.item[number - 1];
        const local = new Map();
        const requestURL = url ?? item.request.url;
        const responseText = raw ?? JSON.stringify(body);
        const headers = new Map((item.request.header ?? []).map(header => [header.key.toLowerCase(), header.value]));
        const output = {tests: [], logs: [], skipped: false, headers};
        const variables = {
            get(key) { return local.get(key) ?? credentials[key] ?? values.get(key); },
            set(key, value) { local.set(key, value); },
            replaceIn(text) { return text.replace(/\{\{([^}]+)\}\}/g, (match, key) => this.get(key) ?? match); },
        };
        const pm = {
            info: {requestName: item.name}, variables,
            environment: {get: key => credentials[key]},
            collectionVariables: {get: key => values.get(key), set: (key, value) => values.set(key, value)},
            request: {
                method: item.request.method, url: {toString: () => requestURL},
                headers: {remove: key => headers.delete(key.toLowerCase()), upsert: ({key, value}) => headers.set(key.toLowerCase(), value)},
            },
            response: {
                code,
                headers: {get: key => key.toLowerCase() === 'content-type' ? contentType : undefined},
                text: () => responseText,
                json: () => JSON.parse(responseText),
            },
            execution: {setNextRequest: value => { output.next = value; }, skipRequest: () => { output.skipped = true; }},
            test(name, callback) {
                try { callback(); output.tests.push({name, passed: true}); }
                catch (error) { output.tests.push({name, passed: false, error: error.message}); }
            },
            visualizer: {set: (template, data) => { output.visualizer = {template, data}; }},
        };
        const context = vm.createContext({pm, console: {log: (...args) => output.logs.push(args)}});
        try { scripts.get('prerequest').runInContext(context, {timeout: 1000}); }
        catch (error) { output.preError = error.message; }
        output.url = variables.replaceIn(requestURL);
        if (!output.preError && !output.skipped) scripts.get('test').runInContext(context, {timeout: 1000});
        output.summary = values.get('graded_december_summary') ? JSON.parse(values.get('graded_december_summary')) : null;
        return output;
    }
    return {run, values};
}

function set(category, group, {products = 1, grades = 25} = {}) {
    return {category_id: category, group_id: group, set_name: 'Synthetic set', product_count: products, grade_row_count: grades};
}

const index = {
    schema_version: '2.0-testing', status: 'in_testing', generated_at: generated,
    categories: {
        '3': {category_id: 3, game_name: 'Pokemon', sets: {'22872': set(3, 22872)}},
        '68': {category_id: 68, game_name: 'One Piece', sets: {'1234': set(68, 1234, {products: 3, grades: 4})}},
    },
};

function control({productID = 512035, groupID = 22872, variantKey = 'EN:Holofoil', grades = [
    {grader: 'PSA', grade: '9', pop: 0, sales: 0, guide_value: 0, market_value: null, synced_on: '2026-12-10'},
]} = {}) {
    return {
        meta: {category_id: 3, group_id: groupID, generated_at: generated},
        products: {[productID]: {
            product_id: productID,
            name: 'Charmander',
            variants: {[variantKey]: {language: 'EN', finish: variantKey.split(':')[1], grades}},
        }},
    };
}

function assertPrivateOutput(result) {
    assert(!JSON.stringify([result.summary, result.tests, result.logs, result.visualizer]).includes(credentials.tcgt_beta_key));
}

function assertSkipped(result) {
    assert(result.skipped);
    assert(!result.headers.has('x-api-key'));
    assert(!result.headers.has('x-shipper-id'));
    assertPrivateOutput(result);
}

test('normal index selects only known and returned sets; historical sample reuses the exact control', () => {
    const session = harness();
    const result = session.run(1, index);
    assert.equal(result.url, `${base}/v1/research/meta`);
    assert.equal(result.summary.index.status, 'indexed');
    assert.equal(result.summary.index.generated_at, generated);
    assert.equal(result.summary.categories.find(category => category.category_id === 3).summed_set_grade_row_count, 25);
    assert.equal(result.summary.samples['3'].group_id, 22872);
    assert.equal(result.summary.samples['68'].group_id, 1234);
    assert.equal(result.summary.samples['1'].status, 'category_not_indexed');
    assert.equal(result.summary.samples.example.status, 'not_selected');
    assert(result.tests.length > 0 && result.tests.every(test => test.passed));
    assertSkipped(session.run(2, null));
    assertSkipped(session.run(3, null));
    const target = session.run(4, control());
    assert.equal(target.url, `${base}/v1/3/sets/22872/research`);
    assert.equal(target.headers.get('x-api-key'), credentials.tcgt_beta_key);
    assert.equal(target.headers.get('x-shipper-id'), credentials.tcgt_shipper_id);
    const evidence = target.summary.samples['3'].exact_control;
    assert.equal(evidence.status, 'found');
    assert.equal(evidence.sample.product_id, 512035);
    assert.equal(evidence.sample.variant_key, 'EN:Holofoil');
    assert.equal(evidence.sample.grade, '9');
    assert.equal(evidence.sample.guide_value, 0);
    assert.equal(evidence.sample.market_value, null);
    assert.equal(evidence.sample.dates['grade.synced_on'], '2026-12-10');
    assertPrivateOutput(target);
    const duplicate = session.run(6, null);
    assertSkipped(duplicate);
    assert.equal(duplicate.summary.samples.control.reused_from, '3');
});

test('index authorization failure retires an earlier plan and the next request does not send', () => {
    const session = harness();
    session.run(1, index);
    const result = session.run(1, {error: credentials.tcgt_beta_key}, {code: 403});
    assert.equal(result.summary.index.http_status, 403);
    assert.equal(result.summary.index.status, 'http_error');
    assert.equal(result.summary.status, 'stopped');
    assert.equal(result.next, null);
    assert(!result.summary.samples['3'].group_id);
    assertPrivateOutput(result);
    assertSkipped(session.run(4, control()));
});

test('a different set cannot substitute for the historical control or an unindexed optional ID', () => {
    const session = harness();
    session.values.set('graded_example_category_id', '3');
    session.values.set('graded_example_set_id', '9988');
    const current = {categories: {'3': {category_id: 3, sets: {'5678': set(3, 5678)}}}};
    const result = session.run(1, current);
    assert.equal(result.summary.samples['3'].group_id, 5678);
    assert.equal(result.summary.samples.control.status, 'set_not_indexed');
    assert.equal(result.summary.samples.example.status, 'set_not_indexed');
    assertSkipped(session.run(6, control()));
    assertSkipped(session.run(7, null));
});

test('an altered host or historical path stops before credentials are attached', () => {
    const session = harness();
    session.run(1, index);
    const result = session.run(6, control(), {url: `${base}/v1/3/sets/9999/research`});
    assertSkipped(result);
    assert.equal(result.summary.samples.control.status, 'unsafe_request');
    const alteredHost = harness().run(1, index, {url: 'https://other.invalid/v1/research/meta'});
    assertSkipped(alteredHost);
    assert.equal(alteredHost.summary.index.status, 'unsafe_request');
});

test('invalid JSON and unsupported index payloads give actionable paths without copying the response', () => {
    const payloads = [
        {body: null, options: {raw: `<html>${credentials.tcgt_beta_key}</html>`, contentType: 'text/html'}, path: 'body'},
        {body: {error: credentials.tcgt_beta_key}, options: {}, path: 'categories'},
        {body: {categories: credentials.tcgt_beta_key}, options: {}, path: 'categories'},
        {body: {categories: {[credentials.tcgt_beta_key]: {sets: {}}}}, options: {}, path: 'categories.key'},
    ];
    for (const {body, options, path} of payloads) {
        const session = harness();
        session.run(1, index);
        const result = session.run(1, body, options);
        assert.equal(result.summary.index.http_status, 200);
        assert.equal(result.summary.index.status, 'schema_error');
        assert.equal(result.summary.stop_reason, 'schema_error');
        assert.equal(result.summary.index.issue?.path, path);
        assert.equal(typeof result.summary.index.issue.expected, 'string');
        assert.equal(typeof result.summary.index.issue.observed, 'string');
        assert.equal(result.next, null);
        assert(result.tests.some(entry => !entry.passed && entry.name.includes(path)));
        assert.deepEqual(JSON.parse(result.visualizer.data.summary), result.summary);
        assertPrivateOutput(result);
        assertSkipped(session.run(4, control()));
    }
});

test('a malformed optional generation time warns without blocking a valid set lookup', () => {
    const session = harness();
    const result = session.run(1, {...index, generated_at: {unexpected: credentials.tcgt_beta_key}});
    assert.equal(result.summary.index.status, 'indexed');
    assert.equal(result.summary.index.generated_at ?? null, null);
    assert(result.summary.index.warnings?.some(warning => warning.path === 'generated_at' || warning.path?.endsWith('.generated_at')));
    assertPrivateOutput(result);
    const target = session.run(6, control());
    assert.equal(target.summary.samples.control.exact_control.status, 'found');
});

test('a malformed optional grade sync date preserves the exact historical grade with a warning', () => {
    const session = harness();
    session.run(1, index);
    const result = session.run(6, control({grades: [{
        grader: 'PSA', grade: '9', guide_value: 0, synced_on: credentials.tcgt_beta_key,
    }]}));
    const sample = result.summary.samples.control;
    assert.equal(sample.exact_control?.status, 'found');
    assert.equal(sample.exact_control.sample.variant_key, 'EN:Holofoil');
    assert.equal(sample.exact_control.sample.grade, '9');
    assert.equal(sample.exact_control.sample.dates['grade.synced_on'] ?? null, null);
    assert(sample.warnings?.some(warning => warning.path?.endsWith('synced_on')));
    assertPrivateOutput(result);
});

test('unaddressable index keys warn without stopping valid lookups', () => {
    const session = harness();
    const body = structuredClone(index);
    body.categories['tcgt:6'] = {category_id: 6, game_name: credentials.tcgt_beta_key, sets: {'123': set(6, 123)}};
    session.values.set('graded_example_category_id', '6');
    session.values.set('graded_example_set_id', '123');
    const result = session.run(1, body);
    assert.equal(result.summary.index.status, 'indexed');
    assert(result.summary.index.warnings?.some(warning => warning.path?.startsWith('categories')));
    assert(!result.summary.categories.some(category => category.category_id === 6));
    assert.equal(result.summary.samples.example.status, 'category_not_indexed');
    assertPrivateOutput(result);
    assertSkipped(session.run(7, null));
    assert.equal(session.run(6, control()).summary.samples.control.exact_control.status, 'found');
});

test('a contradictory set identity never authorizes a historical control request', () => {
    const session = harness();
    const body = {categories: {'3': {category_id: 3, sets: {'22872': set(3, 55555)}}}};
    const result = session.run(1, body);
    assert.equal(result.summary.samples.control.status, 'identity_mismatch');
    assertSkipped(session.run(6, control()));
});

test('an unset optional example uses the first populated Pokémon Japan set when reported', () => {
    const session = harness();
    const body = structuredClone(index);
    body.categories['85'] = {category_id: 85, game_name: 'Pokemon Japan', sets: {
        '811': set(85, 811, {products: 0, grades: 0}),
        '812': set(85, 812),
        '813': set(85, 813),
    }};
    const result = session.run(1, body);
    assert.equal(result.summary.samples.example.category_id, 85);
    assert.equal(result.summary.samples.example.group_id, 812);
    const sample = session.run(7, {
        meta: {category_id: 85, group_id: 812, generated_at: generated},
        products: {'814': {product_id: 814, variants: {
            'JP:Holofoil': {language: 'JP', finish: 'Holofoil', grades: [{grader: 'PSA', grade: '9'}]},
        }}},
    });
    assert.equal(sample.url, `${base}/v1/85/sets/812/research`);
    assert.equal(sample.summary.samples.example.sample.variant_key, 'JP:Holofoil');
    assert.deepEqual(sample.summary.samples.example.language_codes, ['JP']);
});
