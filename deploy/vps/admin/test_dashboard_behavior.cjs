// Dependency-free regression tests for the dashboard's refresh and link behavior.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

const scriptPath = process.argv[2];
const script = fs.readFileSync(scriptPath, "utf8").replace(/^init\(\);$/m, "");
const html = fs.readFileSync(__dirname + "/index.html", "utf8");
class Element {
  constructor() {
    this.value = ""; this.textContent = ""; this.writes = 0;
    const classes = new Set();
    this.classList = {add: c => classes.add(c), remove: c => classes.delete(c),
      contains: c => classes.has(c), toggle: (c, v) => v ? classes.add(c) : classes.delete(c)};
  }
  set innerHTML(value) { this.markup = value; this.writes++; }
  get innerHTML() { return this.markup || ""; }
  querySelector() { return null; }
  querySelectorAll() { return []; }
  contains() { return false; }
  addEventListener() {}
}
const elements = new Map();
function element(id) {
  if (!elements.has(id)) elements.set(id, new Element());
  return elements.get(id);
}
element("accountFilter").value = "all";
element("accountSort").value = "recent";
element("pageSize").value = "20";
const document = {hidden: false, activeElement: null, getElementById: element, querySelectorAll: () => []};
const id = "00000000-0000-4000-8000-000000000001";
const account = {uuid: id, name: "Test", enabled: true, deviceLimit: 1, hwidLimit: 0,
  clientIpLimit: 1, clientIps: ["192.0.2.10"], usedBytes: 0, createdAt: "2026-12-01"};
const settings = {vpnAddress: "104.18.36.89", sniHost: "worker.kh-host.site", maxConnections: 3200};
let interval, calls = 0, pending = [], delayed = false, failed = false;
const response = data => ({ok: true, json: async () => data});
const context = vm.createContext({document, sessionStorage: {getItem: () => "test"},
  setInterval: callback => { interval = callback; }, setTimeout, clearTimeout, AbortController,
  fetch: async path => {
    calls++;
    if (failed) throw new Error("offline");
    const data = path === "/api/accounts" ? {accounts: [{...account}], online: [{uuid: id}, {uuid: id}]} : settings;
    if (delayed) return new Promise(resolve => pending.push(() => resolve(response(data))));
    return response(data);
  }
});
vm.runInContext(script, context);
const run = expression => vm.runInContext(expression, context);
const tick = () => new Promise(resolve => setImmediate(resolve));

(async () => {
  // The compact mobile CSS must not hide fields in the separate device table.
  assert.match(html, /#accountRows td:nth-child\(2\),#accountRows td:nth-child\(6\)/);
  assert.match(html, /#accountRows td:nth-child\(5\),#accountRows td:nth-child\(8\)/);
  assert.doesNotMatch(html, /\.table-wrap tbody td:nth-child\(2\),\.table-wrap tbody td:nth-child\(5\)/);

  await run("load()");
  assert.equal(element("vpnAddressValue").textContent, settings.vpnAddress);
  assert.doesNotMatch(html, /id="deviceLimit"|data-action="limit"/);
  assert.match(element("accountRows").innerHTML, /<td><b>2<\/b><\/td>/);
  assert.doesNotMatch(element("accountRows").innerHTML, /<b>2 \/ 1<\/b>/);
  assert.match(element("accountRows").innerHTML, /<b>1 \/ 1<\/b>/);
  assert.equal(element("onlineStat").textContent, 2);
  assert.match(run('vlessLink("' + id + '","Test")'), /@104\.18\.36\.89:443\?.*sni=worker\.kh-host\.site.*host=worker\.kh-host\.site.*path=%2Fws/);
  const rowWrites = element("accountRows").writes, pageWrites = element("accountPagination").writes;
  await run("load()");
  assert.equal(element("accountRows").writes, rowWrites);
  assert.equal(element("accountPagination").writes, pageWrites);

  // A slow background refresh must not pile up more account/settings requests.
  delayed = true;
  const before = calls;
  interval(); interval(); interval();
  assert.equal(calls - before, 2);
  pending.splice(0).forEach(f => f()); await tick();
  assert.equal(run("loadsInFlight"), 0);
  delayed = false;
  document.hidden = true;
  const hiddenCalls = calls; interval(); assert.equal(calls, hiddenCalls);
  document.hidden = false;

  // Failed refresh remains failed when filtering; the next successful one recovers.
  failed = true;
  await assert.rejects(run("load()"), /offline/);
  assert.equal(element("trackingBadge").textContent, "Refresh failed");
  run("renderAccounts()");
  assert.equal(element("trackingBadge").textContent, "Refresh failed");
  failed = false; await run("load()");
  assert.equal(element("trackingBadge").textContent, "Gateway active");
  assert(element("trackingBadge").classList.contains("on"));
  assert(!element("trackingBadge").classList.contains("off"));

  // A slow older response cannot overwrite a newer manual refresh.
  delayed = true;
  const previous = run("load()");
  const old = pending.splice(0);
  delayed = false;
  account.name = "Updated";
  await run("load()");
  const currentWrites = element("accountRows").writes;
  old.forEach(f => f()); await previous;
  assert.equal(element("accountRows").writes, currentWrites);
  assert.match(element("accountRows").innerHTML, /Updated/);

  console.log("VPS dashboard behavior tests passed");
})().catch(error => { console.error(error); process.exitCode = 1; });
