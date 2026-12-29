const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const encoder = new TextEncoder();
const maxJPEG = 500 * 1024;
const maxRequest = 1024 * 1024;
const base = '/v1/feedback';

function respond(status, data = { error: 'Feedback unavailable' }) {
  return Response.json(data, { status, headers: { 'Cache-Control': 'no-store' } });
}

// Keep 503 retryable for Build 154. Only send fixed codes, never GitHub
// response bodies, repository identifiers, tokens or exception messages.
function unavailable(code = 'service_unavailable') {
  console.warn('feedback delivery:', code);
  return respond(503, { error: 'Feedback unavailable', code });
}

function githubFailure(response, fallback = 'github_unavailable') {
  if (response.status === 401) return unavailable('github_auth');
  if (response.status === 429 || (response.status === 403 &&
      (response.headers.get('x-ratelimit-remaining') === '0' || response.headers.has('retry-after')))) {
    return unavailable('github_rate_limit');
  }
  if (response.status === 403) return unavailable('github_access');
  if (response.status >= 500) return unavailable('github_unavailable');
  return unavailable(fallback);
}

async function hash(text) {
  const digest = await crypto.subtle.digest('SHA-256', encoder.encode(text));
  return Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, '0')).join('');
}

async function readReport(request) {
  if (!request.headers.get('content-type')?.match(/^application\/json(?:\s*;|$)/i)) throw respond(415);
  if (!request.body) throw respond(400);
  if (Number(request.headers.get('content-length')) > maxRequest) throw respond(413);
  const reader = request.body.getReader();
  const bytes = new Uint8Array(maxRequest);
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    if (value.length > maxRequest - size) {
      void reader.cancel();
      throw respond(413);
    }
    bytes.set(value, size);
    size += value.length;
  }

  try {
    const data = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes.subarray(0, size)));
    const { id, kind, screen, summary, screenshot = null, diagnostics = null } = data;
    const report = { id, kind, screen, summary, screenshot, diagnostics };
    if (Object.keys(data).some(key => !Object.hasOwn(report, key)) ||
        typeof id !== 'string' || !uuid.test(id) || !['Bug', 'Idea', 'Other'].includes(kind) ||
        typeof screen !== 'string' || !screen.trim() || [...screen].length > 128 ||
        typeof summary !== 'string' || !summary.trim() || [...summary].length > 6000 ||
        (diagnostics !== null && (typeof diagnostics !== 'string' || encoder.encode(diagnostics).length > 16000))) {
      throw new Error();
    }
    if (screenshot !== null) {
      if (typeof screenshot !== 'string' || screenshot.length > 4 * Math.ceil(maxJPEG / 3)) throw new Error();
      const jpeg = atob(screenshot);
      if (jpeg.length > maxJPEG || !jpeg.startsWith('\xff\xd8\xff') || !jpeg.endsWith('\xff\xd9') ||
          btoa(jpeg) !== screenshot) throw new Error();
    }
    report.id = id.toLowerCase();
    return report;
  } catch {
    throw respond(400);
  }
}

export default {
  async fetch(request, env) {
    try {
      const url = new URL(request.url);
      const post = request.method === 'POST' && url.pathname === base;
      const lookup = request.method === 'GET' && url.pathname.startsWith(base + '/')
        && url.pathname.slice(base.length + 1).toLowerCase();
      if (url.protocol !== 'https:' || url.search || (!post && !uuid.test(lookup))) return respond(404);
      const key = request.headers.get('CF-Connecting-IP') || 'unknown';
      if (!(await env.FEEDBACK_LIMIT.limit({ key })).success) return respond(429);
      const token = request.headers.get('authorization')?.match(/^Bearer (\S+)$/i)?.[1].toLowerCase();
      if (!token || !uuid.test(token)) return respond(401);
      if (post && !(await env.SUBMISSION_LIMIT.limit({ key })).success) return respond(429);
      const report = post ? await readReport(request) : null;
      const id = report?.id ?? lookup;
      if (id === token) return respond(400);
      const stub = env.RECEIPTS.get(env.RECEIPTS.idFromName(id));
      return await stub.fetch('https://receipt.internal/', {
        method: 'POST',
        body: JSON.stringify({ id, report, owner: await hash(token) })
      });
    } catch (error) {
      return error instanceof Response ? error : unavailable();
    }
  }
};

// The report and diagnostic text are literal fenced blocks. Only the worker
// supplies Markdown, repository paths and attachment links.
function literal(text) {
  const clean = text.replace(/[\u0000-\u0008\u000b-\u001f\u007f\u202a-\u202e\u2066-\u2069]/g, '')
    .replaceAll('@', '＠').replaceAll('`', 'ˋ').replaceAll('<', '＜').replaceAll('>', '＞');
  return '\n\n```text\n' + clean + '\n```\n';
}

async function github(env, path, method = 'GET', data) {
  // workerd only accepts "manual" or "follow". Never forward the bearer
  // to a redirect target. Each call below requires a successful GitHub status.
  try {
    return await fetch('https://api.github.com' + path, {
      method, redirect: 'manual', signal: AbortSignal.timeout(5000),
      headers: {
        'User-Agent': 'PokeDen-Feedback', Accept: 'application/vnd.github+json',
        Authorization: 'Bearer ' + env.GITHUB_TOKEN.trim(), 'Content-Type': 'application/json'
      },
      body: data && JSON.stringify(data)
    });
  } catch {
    throw unavailable(method === 'POST' ? 'receipt_pending' : 'github_unavailable');
  }
}

async function read(response, code) {
  if (!response.ok) throw githubFailure(response, code);
  return response.json();
}

async function upload(env, repo, branch, report) {
  if (typeof branch !== 'string' || !/^[a-zA-Z0-9_-]+$/.test(branch)) throw unavailable('github_screenshot');
  const file = 'feedback-screenshots/' + report.id + '.jpg';
  const path = repo + '/contents/' + file;
  const response = await github(env, path, 'PUT', {
    message: 'Attach feedback screenshot ' + report.id, content: report.screenshot, branch
  });
  if (response.status === 409 || response.status === 422) {
    // A lost successful PUT can be retried without overwriting a different file.
    const previous = await read(await github(env, path + '?ref=' + branch), 'github_screenshot');
    if (previous.type !== 'file' || previous.content?.replace(/\s/g, '') !== report.screenshot) throw unavailable('github_screenshot');
  } else if (response.status !== 201) {
    throw githubFailure(response, 'github_screenshot');
  }
  return '\n[View private screenshot](https://github.com/' + env.GITHUB_REPOSITORY + '/blob/' + branch + '/' + file + ')';
}

// One Durable Object per UUID. Keep a receipt, never the raw bearer, prose,
// image or log. The only public binding is the validating Worker above.
export class FeedbackReceipt {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }

  async fetch(request) {
    const input = await request.json();
    return this.ctx.blockConcurrencyWhile(async () => {
      try {
        return await this.process(input);
      } catch (error) {
        return error instanceof Response ? error : unavailable();
      }
    });
  }

  async process({ id, owner, report }) {
    const { env, ctx: { storage } } = this;
    let receipt = await storage.get('receipt');
    if (receipt ? receipt.owner !== owner : !report) return respond(404);
    const fingerprint = report && await hash(JSON.stringify(report));
    if (receipt && report && receipt.fingerprint !== fingerprint) return respond(409);

    const name = env.GITHUB_REPOSITORY?.trim();
    if (!env.GITHUB_TOKEN?.trim() || !/^[a-zA-Z0-9-]+\/[a-zA-Z0-9_-]+$/.test(name)) return unavailable('configuration');
    const repo = '/repos/' + name;
    const details = await read(await github(env, repo), 'github_repository');
    if (details.private !== true || details.visibility !== 'private' || !details.has_issues || details.archived ||
        details.full_name !== name || !Number.isSafeInteger(details.id) ||
        (receipt && receipt.repository !== details.id)) return unavailable('github_repository');

    const marker = 'PokeDenFeedback' + id.replaceAll('-', '');
    const hasMarker = item => item?.body?.split(/\r?\n/, 1)[0] === marker;
    const issues = repo + '/issues';
    let issue;
    if (receipt?.number) {
      issue = await read(await github(env, issues + '/' + receipt.number), 'github_issue');
    } else if (receipt?.creating) {
      // A timeout or crash after starting a create is ambiguous. Never POST
      // again, even while GitHub search is still indexing the new issue.
      const q = encodeURIComponent('repo:' + name + ' is:issue in:body ' + marker);
      const search = await read(await github(env, '/search/issues?per_page=5&q=' + q));
      issue = search.items.find(hasMarker);
      if (!issue) return unavailable('receipt_pending');
    } else {
      if (!report) return unavailable('receipt_pending');
      receipt = { owner, fingerprint, repository: details.id };
      await storage.put('receipt', receipt);
      const screen = report.screen.replace(/[^\p{L}\p{N} ]/gu, ' ').trim().replace(/ +/g, ' ');
      const firstLine = report.summary.split('\nWhat happened\n')[1]?.split('\n')[0] ?? '';
      const note = firstLine.replace(/[^\p{L}\p{N} ,?!'-]/gu, ' ').replace(/ +/g, ' ').trim();
      const title = '[' + report.kind + '] ' + (screen || 'App feedback')
        + (note ? ' — ' + [...note].slice(0, 80).join('') : '');
      let body = marker + '\n' + literal(report.summary);
      if (report.diagnostics) body += '\nDiagnostics' + literal(report.diagnostics);
      if (report.screenshot) body += await upload(env, repo, details.default_branch, report);
      receipt.creating = true;
      await storage.put('receipt', receipt);
      const response = await github(env, issues, 'POST', { title, body });
      if ([400, 401, 403, 404, 422, 429].includes(response.status)) {
        // An explicit rejection confirms there was no issue to deduplicate.
        receipt.creating = false;
        await storage.put('receipt', receipt);
      }
      if (response.status !== 201) return githubFailure(response, 'github_issue');
      issue = await response.json();
    }

    if (!issue || issue.pull_request || issue.repository_url !== 'https://api.github.com' + repo ||
        !Number.isSafeInteger(issue.number) || issue.number <= 0 ||
        (receipt.number && issue.number !== receipt.number) ||
        !hasMarker(issue) || !['open', 'closed'].includes(issue.state)) return unavailable('github_issue');
    const created = !receipt.number;
    if (created) {
      receipt.number = issue.number;
      receipt.creating = false;
      await storage.put('receipt', receipt);
    }
    return respond(created && report ? 201 : 200, { number: issue.number, state: issue.state });
  }
}
