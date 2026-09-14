#!/usr/bin/env node
// Executes the bridge page's safeLanding() -- extracted from the RENDERED
// langfuse-proxy ConfigMap, not from the template -- against known open-redirect
// vectors, using node's WHATWG URL parser (the same parser browsers use).
//
// The check is the browser's actual behaviour: location.replace(x) navigates to
// new URL(x, currentOrigin). Every attack vector must end on this origin; every
// legitimate path must round-trip with its path and query intact.
//
// Usage: node scripts/test-safe-landing.mjs /tmp/langfuse-render.yaml
import { readFileSync } from 'node:fs';

const ORIGIN = 'https://langfuse.ci.example.com';
const rendered = readFileSync(process.argv[2], 'utf8');

// The function body contains no Helm expressions, so this script would also "pass" if pointed at
// the template by mistake. Insist on helm-template output: a ConfigMap present, no Helm actions.
if (!/^kind: ConfigMap$/m.test(rendered) || rendered.includes('{{-')) {
  console.error('input must be RENDERED chart output (helm template ...), not a template file');
  process.exit(1);
}

const m = rendered.match(/function safeLanding\(raw\) \{([\s\S]*?)\n[ \t]*\}\n[ \t]*var landingCookie/);
if (!m) {
  console.error('could not find safeLanding() in the rendered ConfigMap');
  process.exit(1);
}
const safeLanding = new Function('window', 'raw', m[1]);
const win = { location: { origin: ORIGIN } };
const dest = (raw) => new URL(safeLanding(win, raw), ORIGIN);

let failures = 0;
const fail = (msg) => { failures++; console.error('FAIL: ' + msg); };

// Values as they reach safeLanding: AFTER the bridge's decodeURIComponent of the
// cookie. "/x/%252e%252e//evil.com" on the wire arrives here as "/x/%2e%2e//evil.com".
const attacks = [
  '/x/%2e%2e//evil.com',      // PR #58 I2 re-review: dot segment collapses to pathname "//evil.com"
  '/x/%2E%2E//evil.com',
  '/x/.%2e//evil.com',
  '/x/%2e.//evil.com',
  '/x/..//evil.com',
  '/\\evil.com',              // original I2: backslash normalised to slash
  '/\\/evil.com',
  '//evil.com',
  '//evil.com\\@good',
  'https://evil.com/',
  'http://langfuse.ci.example.com/',   // same host, wrong scheme -> different origin
  'https://langfuse.ci.example.com.evil.com/',
  'javascript:alert(1)',
  'data:text/html,x',
  '/\tevil.com',
];
for (const raw of attacks) {
  const d = dest(raw);
  if (d.origin !== ORIGIN) fail(`${JSON.stringify(raw)} -> ${d.href} (off-origin)`);
  if (d.protocol !== 'https:') fail(`${JSON.stringify(raw)} -> ${d.href} (non-https)`);
}

// Legitimate landings must be preserved, including a query that itself contains "//".
const legit = [
  ['/project/abc?x=1', '/project/abc', '?x=1'],
  ['/redirect?next=//evil.com', '/redirect', '?next=//evil.com'],
  ['/%5Cevil.com', '/%5Cevil.com', ''],
  ['/%2F%2Fevil.com', '/%2F%2Fevil.com', ''],
  ['/', '/', ''],
];
for (const [raw, path, search] of legit) {
  const d = dest(raw);
  if (d.origin !== ORIGIN || d.pathname !== path || d.search !== search) {
    fail(`${JSON.stringify(raw)} -> ${d.href}; expected ${ORIGIN}${path}${search}`);
  }
}

for (const raw of [null, undefined, '']) {
  if (safeLanding(win, raw) !== '/') fail(`${String(raw)} must fall back to "/"`);
}

const total = attacks.length + legit.length + 3;
if (failures) {
  console.error(`${failures}/${total} safeLanding vectors FAILED`);
  process.exit(1);
}
console.log(`safeLanding: ${total} vectors OK (${attacks.length} attacks stay on ${ORIGIN}, ${legit.length} legitimate paths preserved)`);
