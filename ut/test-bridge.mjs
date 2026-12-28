// Host-only smoke test of the shipped QML bridge against a real loopback
// socket and a mock Rust backend. Does not load Qt, contacts or real data.
// Run after `cargo build --release --locked -p ut` with Node 18+.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { setTimeout as delay } from 'node:timers/promises';
import { mkdtempSync, readFileSync, rmSync, statSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const root = fileURLToPath(new URL('../', import.meta.url));
const dir = mkdtempSync(join(tmpdir(), 'airsim mock #'));
const backend = spawn(join(root, 'target/release/airsim-ut'), ['--mock-server', '--no-ui', '--port', '0', '--data-dir', dir], {
    env: { ...process.env, AIRSIM_REPORT_SESSION: '1' }, stdio: ['ignore', 'pipe', 'inherit']
});
const timer = setTimeout(() => backend.kill(), 15000);
try {
    const lines = createInterface({input:backend.stdout});
    const [line] = await Promise.race([once(lines, 'line'), once(backend, 'exit').then(() => { throw Error('backend stopped'); })]);
    const file = JSON.parse(line);
    assert.equal(statSync(file).mode & 0o777, 0o600);
    class XHR {
        static DONE = 4;
        headers = {};
        open(method, url) { this.method = method; this.url = new URL(url); }
        setRequestHeader(k, v) { this.headers[k] = v; }
        async send(body) {
            if (this.url.protocol === 'file:') {
                this.status = 0;
                this.responseText = readFileSync(this.url, 'utf8');
            } else {
                assert.equal(this.url.hostname, '127.0.0.1');
                const r = await fetch(this.url, {method:this.method, headers:this.headers, body:body || undefined});
                this.status = r.status;
                this.responseText = await r.text();
            }
            this.readyState = XHR.DONE;
            this.onreadystatechange();
        }
    }
    const api = vm.createContext({XMLHttpRequest:XHR});
    vm.runInContext(readFileSync(join(root, 'crates/ut/qml/api.js'), 'utf8').replace(/^\.pragma library/, ''), api);
    const configure = argv => new Promise(done => api.configureFromArguments(argv, done));
    assert.equal(await configure(['--airsim-api-port=48340']), false);
    assert.equal(await configure(['--airsim-session=' + file]), true);
    assert.equal((await fetch(api.baseUrl + '/state')).status, 401);
    assert.equal((await fetch(api.baseUrl + '/state', {headers:{Authorization:'Bearer incorrect'}})).status, 401);
    const request = (path, body, expected = 200) => new Promise((resolve, reject) => {
        api.request(body ? 'POST' : 'GET', path, body, (status, reply) => {
            if (status !== expected || !reply) reject(Error(path + ' unexpected HTTP response: ' + status));
            else resolve(reply);
        });
    });
    assert.equal((await request('/state')).mock, true);
    await request('/ui/ready', {});
    for (let i = 0; existsSync(file) && i < 40; ++i) await delay(25);
    assert.ok(!existsSync(file), 'backend must remove the private session on readiness');
    await request('/dial', {number:'12345'});
    const first = (await request('/state')).call.id;
    await request('/dtmf', {callId:first, digit:'#'});
    await request('/hangup', {callId:first});
    await request('/mock/incoming', {number:'67890'});
    const second = (await request('/state')).call.id;
    assert.notEqual(first, second);
    await request('/hangup', {callId:first}, 400);
    await request('/answer', {callId:second});
    await request('/mute', {callId:second, value:true});
    assert.equal((await request('/state')).callMuted, true);
    await request('/hangup', {callId:second});
    await request('/sms/send', {number:'12345', body:'offline fixture'});
    await request('/dial', {number:'12345', simAccount:'missing'}, 400);
    await request('/sms/send', {number:'12345', body:'bad', simAccount:'missing'}, 400);
    const final = await request('/state');
    assert.equal(final.call, null);
    assert.equal(final.callMuted, false);
    assert.ok(Array.isArray(final.simSlots));
    assert.ok(final.sms.some(item => item.content === '演示消息' && item.simLabel === 'SIM 1'));
    assert.ok(final.sms.some(item => item.content === 'offline fixture'));
    assert.ok(!existsSync(join(dir, 'store.json')));
    console.log('PASS: private UI handoff, authorization, calls, stale hangup, DTMF, mute, SMS, SIM validation and mock isolation');
} finally {
    clearTimeout(timer);
    if (backend.pid && backend.exitCode === null && !backend.signalCode) {
        const stopped = once(backend, 'exit');
        backend.kill();
        await stopped;
    }
    rmSync(dir, {recursive:true, force:true});
}
