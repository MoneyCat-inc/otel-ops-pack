// Run: node --test BRAV/SCPT/signoz-upgrade/upgrade-path.test.mjs   (needs pwsh on PATH)
// The pins against the upgrade path, the guard's decisions, and the start and upgrade scripts end
// to end on a copy of the files they use, with a stand-in docker and a stand-in SigNoz.
// No real container, volume or SigNoz is touched. What this cannot show: whether SigNoz's own
// migrations work on real data.
import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { stripVTControlCharacters } from 'node:util';

const REPO = fileURLToPath(new URL('../../..', import.meta.url));
const STAND_IN = fileURLToPath(new URL('./stand-in-docker.mjs', import.meta.url));
const PATH_FILE = 'DELT/CONF/signoz-upgrade-path.json';
const UPGRADE = 'scripts/windows/upgrade-signoz-stack.ps1';
const LOGON = 'scripts/windows/ensure-signoz-stack.ps1';
const HEALTH_CHECK = 'scripts/windows/health-check-otlp.ps1';
const FILES = [
  'docker-compose.yml',
  PATH_FILE,
  'DELT/CONF/otel-ports.json',
  'BRAV/SCPT/lib/SignozUpgradePath.psm1',
  'BRAV/SCPT/lib/OtelPorts.psm1',
  'BRAV/SCPT/security/ensure-signoz-signing-key.ps1',
  'start-signoz.ps1',
  'startup-observability.ps1',
  UPGRADE,
  LOGON,
  HEALTH_CHECK,
];

const read = (name) => fs.readFileSync(path.join(REPO, name), 'utf8');
const upgradePath = JSON.parse(read(PATH_FILE));
const target = upgradePath.steps.at(-1);
const signoz = (version) => `signoz/signoz:v${version}`;
const collector = (version) => `signoz/signoz-otel-collector:v${version}`;
const older = { image: signoz(upgradePath.from), collector: collector('0.144.8') };
const current = { image: signoz(target.signoz), collector: collector(target.collector) };
const number = (version) => version.split('.').reduce((sum, part) => sum * 1000 + Number(part), 0);

// What SigNoz answers on the two paths the scripts ask.
function answer(url, key, state) {
  if (url === '/api/v1/version') {
    return [200, { version: state.image.split(':')[1], ee: 'Y', setupCompleted: true }];
  }
  if (url === '/api/v5/query_range') {
    const results = [{ queryName: 'A', columns: [{}], data: [[7]] }];
    return key ? [200, { status: 'success', data: { type: 'scalar', data: { results } } }] : [401, { status: 'error' }];
  }
  return [404, { status: 'error' }];
}

// A copy of FILES in a folder of its own, a stand-in docker first on PATH, a stand-in SigNoz.
// `start` changes the host it finds: fresh by default, a running SigNoz with its key in .env when it
// names an image.
async function sandbox(t, start = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'signoz-upgrade-'));
  const root = path.join(dir, 'demo');
  const bin = path.join(dir, 'bin');
  const stateFile = path.join(dir, 'state.json');
  const state = () => JSON.parse(fs.readFileSync(stateFile, 'utf8'));
  const change = (values) => fs.writeFileSync(stateFile, JSON.stringify({ ...state(), ...values }));
  fs.writeFileSync(stateFile, JSON.stringify({
    // Volumes of other projects and an old copy are on the host too: none of them is this project's.
    volumes: ['signoz_data', 'other_signoz_data', 'demo_signoz_data_old', ...(start.image || start.data ? ['demo_signoz_data'] : [])],
    metastore: start.image,
    running: Boolean(start.image),
    calls: [],
    migrators: [],
    ...start,
  }));
  for (const name of FILES) {
    fs.mkdirSync(path.dirname(path.join(root, name)), { recursive: true });
    fs.copyFileSync(path.join(REPO, name), path.join(root, name));
  }
  if (start.image && !start.keyCleared) {
    fs.writeFileSync(path.join(root, '.env'), 'SIGNOZ_JWT_SECRET=test-key-of-this-host\n');
  }

  fs.mkdirSync(bin);
  for (const [name, first] of [['docker', ''], ['docker-compose', 'compose ']]) {
    if (process.platform === 'win32') {
      fs.writeFileSync(path.join(bin, `${name}.cmd`), `@"${process.execPath}" "${STAND_IN}" ${first}%*\r\n`);
    } else {
      fs.writeFileSync(path.join(bin, name), `#!/bin/sh\nexec "${process.execPath}" "${STAND_IN}" ${first}"$@"\n`, { mode: 0o755 });
    }
  }

  const requests = [];
  const server = http.createServer((request, response) => {
    let body = '';
    request.on('data', (chunk) => {
      body += chunk;
    });
    request.on('end', () => {
      const key = request.headers['signoz-api-key'];
      requests.push({ url: request.url, key, body });
      const now = state();
      if (!now.running || now.silent || now.image === now.slow) {
        response.destroy();
        return;
      }
      const [code, value] = answer(request.url, key, now);
      response.writeHead(code, { 'content-type': 'application/json' }).end(JSON.stringify(value));
    });
  });
  await new Promise((resolve) => {
    server.listen(0, '127.0.0.1', resolve);
  });
  const { port } = server.address();
  const portsFile = path.join(root, 'DELT/CONF/otel-ports.json');
  const ports = JSON.parse(fs.readFileSync(portsFile, 'utf8'));
  ports.signoz_ui.http = port;
  fs.writeFileSync(portsFile, JSON.stringify(ports));

  // No docker, compose or SigNoz setting of this machine reaches the scripts.
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) => !/^(path$|signoz|docker|compose)/i.test(key)));
  const folders = (process.env.PATH ?? '').split(path.delimiter).filter((folder) => !/docker/i.test(folder));
  env.PATH = [bin, ...folders].join(path.delimiter);
  env.STAND_IN_DOCKER_STATE = stateFile;

  t.after(() => {
    server.closeAllConnections();
    server.close();
    fs.rmSync(dir, { recursive: true, force: true });
  });

  const run = (args, extra = {}) => new Promise((resolve, reject) => {
    // The signal ends a script that hangs when its test runs into the time limit.
    const child = spawn('pwsh', ['-NoProfile', '-NonInteractive', ...args], { cwd: root, env: { ...env, ...extra }, signal: t.signal });
    let text = '';
    for (const stream of [child.stdout, child.stderr]) {
      stream.on('data', (chunk) => {
        text += chunk;
      });
    }
    child.on('error', reject);
    // Without colour codes and line wraps, so that a sentence can be looked up in one piece.
    child.on('close', (code) => resolve({ code, text: stripVTControlCharacters(text).replace(/\s+/g, ' ') }));
  });
  const script = (name, ...args) => run(['-File', path.join(root, name), ...args]);
  const markerFile = path.join(root, 'logs/signoz-last-version.txt');
  const backups = path.join(root, 'backups/signoz-upgrade');
  return {
    root, port, state, change, requests, run, script,
    // The time limit only matters when something is broken: a stop that works is seen at once.
    apply: () => script(UPGRADE, '-Apply', '-TimeoutSeconds', '10'),
    restore: (folder) => script(UPGRADE, '-Restore', folder, '-TimeoutSeconds', '10'),
    writes: () => state().calls
      .filter((call) => /^(cp |compose (up|run|start|stop|pull|down|create))/.test(call))
      .map((call) => call.replace(/ \S*backups\S*?(:\/copy:ro|$)/, ' <copy>$1')),
    marker: () => fs.readFileSync(markerFile, 'utf8').trim(),
    setMarker: (version) => {
      fs.mkdirSync(path.dirname(markerFile), { recursive: true });
      fs.writeFileSync(markerFile, `${version}\n`);
    },
    folderFrom: (version) => path.join(backups, fs.readdirSync(backups).find((name) => name.endsWith(`-from-${version}`))),
    addCopy: (name, file) => {
      fs.mkdirSync(path.join(backups, name, 'signoz'), { recursive: true });
      fs.writeFileSync(path.join(backups, name, 'signoz', file), 'copy');
    },
  };
}

// Every way back that the upgrade script names: the version and the folder.
const waysBack = (text) => [...text.matchAll(/The way back to (\S+): .*? -Restore "[^"]*?([^"\\/]+)"/g)].map((match) => match.slice(1));

test('docker-compose.yml pins the end of the upgrade path', () => {
  const pins = (image) => [...read('docker-compose.yml').matchAll(new RegExp(`image:\\s*signoz/${image}:(\\S+)`, 'g'))].map((m) => m[1]);
  assert.deepEqual(pins('signoz'), [`v${target.signoz}`]);
  assert.deepEqual(pins('signoz-otel-collector'), [`v${target.collector}`, `v${target.collector}`]);
  const versions = [upgradePath.from, ...upgradePath.steps.map((step) => step.signoz)].map(number);
  assert.deepEqual(versions, [...new Set(versions)].sort((a, b) => a - b));
  assert.ok(upgradePath.steps.slice(0, -1).every((step) => step.requiredStop === true));
});

test('docker-compose.yml hands the stop signal to the collector', () => {
  assert.match(read('docker-compose.yml'), /&&\s+exec \/signoz-otel-collector --config=/);
});

test('the four start scripts ask the guard before they start anything', () => {
  for (const name of ['start-signoz.ps1', 'startup-observability.ps1', 'BRAV/SCPT/setup.ps1', LOGON]) {
    const code = read(name).replace(/<#[\s\S]*?#>/g, '').replace(/^\s*#.*$/gm, '');
    const guard = code.indexOf('Confirm-SignozStart -ComposeFile');
    const start = code.search(/docker[- ]compose -f \S+ (up|@composeArgs)/);
    assert.ok(guard > 0 && start > guard, `${name}: guard at ${guard}, first start at ${start}`);
  }
});

describe('with a stand-in docker', { concurrency: 4, timeout: 300_000 }, () => {
  test('the scripts reach the stand-in docker, not a real one', async (t) => {
    const box = await sandbox(t);
    const { text } = await box.run(['-Command', '(Get-Command docker).Source; (Get-Command docker-compose).Source']);
    assert.equal(text.match(/signoz-upgrade-\w+[\\/]bin[\\/]docker/g)?.length, 2, text);
  });

  test('the pinned version may start without data, or on data that it used last', async (t) => {
    const box = await sandbox(t);
    const cases = [
      ['', ''],
      [target.signoz, ''],
      ['0.156.0', 'next version on the way is 0.157.2'],
      ['0.156.1', 'next version on the way is 0.157.2'],
      ['0.145.2', 'next version on the way is 0.150.0'],
      ['0.143.0', 'next version on the way is 0.150.0'],
      [upgradePath.from, 'next version on the way is 0.143.0'],
      ['0.137.0', 'goes from 0.138.0 to 0.157.2'],
      ['0.158.0', 'An older SigNoz cannot use newer data'],
    ];
    const { text } = await box.run(['-Command', `
      Import-Module ./BRAV/SCPT/lib/SignozUpgradePath.psm1
      $path = Get-SignozUpgradePath -RepoRoot .
      foreach ($version in '${cases.map(([version]) => version).join('\',\'')}') {
        $data = if ($version) { [version]$version }
        "[$(Get-SignozRefusal -DataVersion $data -Pin '${target.signoz}' -Path $path)]"
      }`]);
    const answers = [...text.matchAll(/\[(.*?)\]/g)].map((m) => m[1]);
    assert.equal(answers.length, cases.length, text);
    for (const [i, [version, expected]] of cases.entries()) {
      assert.ok(expected ? answers[i].includes(expected) : answers[i] === '', `${version}: ${answers[i]}`);
    }
  });

  for (const version of [upgradePath.from, '0.156.0']) {
    const data = { ...older, image: signoz(version) };
    for (const [name, ...args] of [['start-signoz.ps1'], ['startup-observability.ps1', '-SkipCollector']]) {
      test(`${name} refuses data of ${version} and starts nothing`, async (t) => {
        const box = await sandbox(t, data);
        const { code, text } = await box.script(name, ...args);
        assert.equal(code, 1, text);
        assert.ok(text.includes(`last used by ${version}; docker-compose.yml pins ${target.signoz}. The next version on the way is`), text);
        assert.deepEqual(box.writes(), []);
      });
    }

    test(`the logon script starts the containers of ${version} unchanged`, async (t) => {
      const box = await sandbox(t, { ...data, running: false });
      const { code, text } = await box.script(LOGON);
      assert.equal(code, 0, text);
      assert.match(text, /WARN: .* next version on the way/);
      assert.deepEqual(box.writes(), ['compose start']);
      assert.equal(box.state().image, data.image);
      assert.equal(box.marker(), version);
    });
  }

  for (const [name, what, start] of [
    ['start-signoz.ps1', 'on a host without data', {}],
    ['start-signoz.ps1', 'on its own data', current],
    [LOGON, 'on its own data', current],
  ]) {
    test(`${path.basename(name)} starts the pinned version ${what}`, async (t) => {
      const box = await sandbox(t, start);
      const { code, text } = await box.script(name);
      assert.equal(code, 0, text);
      assert.doesNotMatch(text, /WARN/);
      assert.equal(box.writes().at(-1), 'compose up -d');
      assert.equal(box.state().image, signoz(target.signoz));
      assert.equal(box.marker(), target.signoz);
    });
  }

  test('start-signoz.ps1 does not call a failed first start ready, and can start again after docker compose down', async (t) => {
    const box = await sandbox(t, { slow: signoz(target.signoz) });
    const failed = await box.script('start-signoz.ps1');
    assert.equal(failed.code, 1, failed.text);
    assert.doesNotMatch(failed.text, /SigNoz stack is ready!/);
    box.change({ image: null, collector: null, running: false, slow: null });
    const again = await box.script('start-signoz.ps1');
    assert.equal(again.code, 0, again.text);
    assert.match(again.text, /SigNoz stack is ready!/);
  });

  test('without a container the last version comes from the marker file, never from a guess', async (t) => {
    const box = await sandbox(t, { data: true });
    const unknown = await box.script('start-signoz.ps1');
    assert.equal(unknown.code, 1, unknown.text);
    assert.match(unknown.text, /version that last used it is unknown/);
    box.setMarker('0.138.0');
    const known = await box.script('start-signoz.ps1');
    assert.equal(known.code, 1, known.text);
    assert.match(known.text, /last used by 0\.138\.0/);
    assert.deepEqual(box.writes(), []);
  });

  test('a docker that does not answer is not taken for a fresh host', async (t) => {
    const box = await sandbox(t, { failOn: 'ps -a -q signoz' });
    const { code, text } = await box.script('start-signoz.ps1');
    assert.equal(code, 1, text);
    assert.match(text, /failed \(exit 17\): stand-in failure/);
    assert.deepEqual(box.writes(), []);
  });

  test('the upgrade goes from stop to stop, one per run, and changes nothing without -Apply', async (t) => {
    // At one of the stops the collector is not healthy at the first look.
    const box = await sandbox(t, { ...older, sick: signoz('0.150.0'), sickFor: 1 });
    const plan = await box.script(UPGRADE);
    assert.equal(plan.code, 0, plan.text);
    for (const step of upgradePath.steps) {
      assert.ok(plan.text.includes(`${step.signoz} with collector ${step.collector}`), step.signoz);
    }
    assert.match(plan.text, /Right now: SigNoz 0\.138\.0, collector healthy/);
    assert.deepEqual(box.writes(), []);

    let before = upgradePath.from;
    for (const step of upgradePath.steps) {
      box.change({ calls: [], migrators: [] });
      const { code, text } = await box.apply();
      assert.equal(code, 0, text);
      assert.equal(box.state().image, signoz(step.signoz));
      assert.equal(box.state().collector, collector(step.collector));
      assert.deepEqual(box.state().migrators, Array(2).fill(collector(step.collector)));
      assert.equal(box.state().key, 'test-key-of-this-host');
      assert.equal(box.marker(), step.signoz);
      assert.equal(fs.readFileSync(path.join(box.folderFrom(before), 'signoz/signoz.db'), 'utf8'), signoz(before));
      const file = step === target ? '' : ` [docker-compose.${step.signoz}.yml]`;
      assert.deepEqual(box.writes(), [
        `compose pull signoz signoz-telemetrystore-migrator signoz-otel-collector${file}`,
        `compose stop signoz-otel-collector signoz${file}`,
        'cp signoz-id:/var/lib/signoz <copy>',
        `compose up -d --wait --wait-timeout 10 signoz-zookeeper signoz-clickhouse${file}`,
        `compose run --rm signoz-telemetrystore-migrator${file}`,
        `compose run --rm signoz-telemetrystore-migrator /signoz-otel-collector migrate sync check && /signoz-otel-collector migrate async check${file}`,
        `compose up -d${file}`,
      ]);
      before = step.signoz;
    }
    box.change({ calls: [] });
    const done = await box.apply();
    assert.equal(done.code, 0, done.text);
    assert.match(done.text, /no stop is left/);
    assert.deepEqual(box.writes(), []);
  });

  test('a cleared signing key stops neither the plan nor the upgrade, which writes a new one first', async (t) => {
    const box = await sandbox(t, { ...older, keyCleared: true });
    const envFile = path.join(box.root, '.env');
    const plan = await box.script(UPGRADE);
    assert.equal(plan.code, 0, plan.text);
    assert.equal(fs.existsSync(envFile), false);
    const { code, text } = await box.apply();
    assert.equal(code, 0, text);
    const [, key] = fs.readFileSync(envFile, 'utf8').match(/^SIGNOZ_JWT_SECRET=([0-9a-f]{64})$/m);
    assert.equal(box.state().key, key);
  });

  for (const [what, start] of [
    ['a failed migration', { failOn: 'run --rm signoz-telemetrystore-migrator' }],
    ['an empty copy of the metastore', { emptyCopy: true }],
  ]) {
    test(`${what} brings the previous version back`, async (t) => {
      const box = await sandbox(t, { ...older, ...start });
      const { code, text } = await box.apply();
      assert.equal(code, 1, text);
      assert.match(text, /STOP: /);
      assert.equal(box.writes().at(-1), 'compose start signoz signoz-otel-collector');
      assert.equal(box.marker(), upgradePath.from);
      assert.ok(!box.writes().some((call) => /^compose up -d( \[|$)/.test(call)), box.writes().join('\n'));
      assert.equal(box.state().running, true);
      assert.doesNotMatch(text, /did not start either/);
    });
  }

  test('a previous version that does not start again is not reported as started', async (t) => {
    const box = await sandbox(t, { ...older, failOn: ['run --rm signoz-telemetrystore-migrator', 'compose start'] });
    const { code, text } = await box.apply();
    assert.equal(code, 1, text);
    assert.match(text, /0\.138\.0 did not start either \(exit 17\)/);
  });

  for (const [version, last] of [['0.143.0', upgradePath.from], [target.signoz, '0.156.0']]) {
    test(`when ${version} needs longer than compose waits, the upgrade waits on and then starts the collector`, async (t) => {
      // SigNoz is unhealthy at the first look and starting at the second, the collector starting at its first.
      const trouble = { slow: signoz(version), slowFor: 2, sick: signoz(version), sickFor: 1 };
      const box = await sandbox(t, { ...older, image: signoz(last), ...trouble });
      const { code, text } = await box.apply();
      assert.equal(code, 0, text);
      assert.equal(text.match(/Leave this window open/g)?.length, 1, text);
      const start = `compose up -d${version === target.signoz ? '' : ` [docker-compose.${version}.yml]`}`;
      assert.deepEqual(box.writes().slice(-2), [start, start]);
    });

    test(`when ${version} is not healthy in time, the next run asks for docker compose start`, async (t) => {
      const box = await sandbox(t, { ...older, image: signoz(last), slow: signoz(version) });
      const failed = await box.script(UPGRADE, '-Apply', '-TimeoutSeconds', '1');
      assert.equal(failed.code, 1, failed.text);
      assert.match(failed.text, /If SigNoz is healthy after all: docker compose start/);
      assert.match(failed.text, /STOP: .* SigNoz is unhealthy\./);
      const start = () => box.run(['-Command', 'docker compose start; exit $LASTEXITCODE']);
      assert.equal((await start()).code, 1);
      const early = await box.apply();
      assert.equal(early.code, 1, early.text);
      assert.match(early.text, new RegExp(`The stack does not work as ${version}`));
      box.change({ slow: null });
      assert.equal((await start()).code, 0);
      const next = await box.apply();
      assert.equal(next.code, 0, next.text);
      assert.match(next.text, version === target.signoz ? /no stop is left/ : /SigNoz 0\.150\.0 runs/);
    });
  }

  test('a start that fails while SigNoz does not even run is not waited for', async (t) => {
    const box = await sandbox(t, { ...older, failOn: 'compose up -d$' });
    const { code, text } = await box.apply();
    assert.equal(code, 1, text);
    assert.match(text, /STOP: .*failed \(exit 17\)\. SigNoz is exited\./);
    assert.equal(box.state().calls.filter((call) => /^inspect .*Health.* signoz-id$/.test(call)).length, 1);
  });

  test('the plan names the way back to the newest copy from before the present version', async (t) => {
    const box = await sandbox(t, { ...older, image: signoz('0.143.0') });
    for (const [name, file] of [
      ['20260101-000000-from-0.138.0', 'signoz.db'],
      ['20260102-000000-from-0.138.0', 'signoz.db'],
      ['20260103-000000-from-0.138.0', 'no-copy'],
      ['20260104-000000-from-0.143.0', 'signoz.db'],
    ]) {
      box.addCopy(name, file);
    }
    const { code, text } = await box.script(UPGRADE);
    assert.equal(code, 0, text);
    assert.deepEqual(waysBack(text), [['0.138.0', '20260102-000000-from-0.138.0']]);
    // Once 0.150.0 has changed the tables, that way needs more than the folder, so the same plan has to say it.
    assert.match(text, / Before 0\.150\.0: .* 0\.138\.0 cannot .* copy of the ClickHouse and ZooKeeper volumes/);
    assert.deepEqual(box.writes(), []);
  });

  test('a failed run names one way back, the one to its own copy', async (t) => {
    const box = await sandbox(t, { ...older, image: signoz('0.143.0'), sick: signoz('0.150.0') });
    box.addCopy('20260101-000000-from-0.138.0', 'signoz.db');
    const { code, text } = await box.script(UPGRADE, '-Apply', '-TimeoutSeconds', '1');
    assert.equal(code, 1, text);
    assert.deepEqual(waysBack(text), [['0.143.0', path.basename(box.folderFrom('0.143.0'))]]);
  });

  for (const [what, start, expected] of [
    ['is silent', { silent: true }, /SigNoz silent, collector healthy/],
    ['has an unhealthy collector', { sick: older.image }, /SigNoz 0\.138\.0, collector unhealthy/],
    ['has a collector that never started', { neverStarted: true }, /SigNoz 0\.138\.0, collector created/],
  ]) {
    test(`the upgrade does not build on a stack that ${what}`, async (t) => {
      const box = await sandbox(t, { ...older, ...start });
      const { code, text } = await box.apply();
      assert.equal(code, 1, text);
      assert.match(text, expected);
      assert.deepEqual(box.writes(), []);
    });
  }

  for (const [version, its] of [[upgradePath.from, older.collector], ['0.143.0', collector('0.144.11')]]) {
    test(`after docker compose down at ${version}, the upgrade starts that version again and nothing newer`, async (t) => {
      const box = await sandbox(t, { data: true, metastore: signoz(version) });
      box.setMarker(version);
      const { code, text } = await box.apply();
      assert.equal(code, 0, text);
      assert.match(text, /run the same command once more/);
      assert.deepEqual(box.writes(), [`compose up -d [docker-compose.${version}.yml]`]);
      const { image, collector: started } = box.state();
      assert.deepEqual([image, started], [signoz(version), its]);
    });
  }

  for (const [what, change] of [
    ['', {}],
    [' after docker compose down', { image: null, collector: null, running: false }],
    [' after a -Restore that was cut off', { emptyCopy: true, metastore: null, running: false }],
  ]) {
    test(`a stop that does not get healthy names the way back, and -Restore goes it${what}`, async (t) => {
      const box = await sandbox(t, { ...older, sick: signoz('0.143.0') });
      const failed = await box.script(UPGRADE, '-Apply', '-TimeoutSeconds', '1');
      assert.equal(failed.code, 1, failed.text);
      assert.match(failed.text, /After 1 s: SigNoz 0\.143\.0, collector unhealthy/);
      assert.match(failed.text, /The way back to 0\.138\.0: .* -Restore "\S+-from-0\.138\.0"/);
      // The data may belong to the new version now, whatever happens to the containers.
      assert.equal(box.marker(), '0.143.0');

      const folder = box.folderFrom('0.138.0');
      box.change({ calls: [], ...change });
      const back = await box.restore(path.relative(box.root, folder));
      assert.equal(back.code, 0, back.text);
      assert.deepEqual(box.writes(), [
        'compose create --no-recreate signoz [docker-compose.before.yml]',
        'compose stop signoz-otel-collector signoz [docker-compose.before.yml]',
        'cp signoz-id:/var/lib/signoz <copy>',
        'compose run --rm --no-deps --volume <copy>:/copy:ro --entrypoint sh signoz -c cd /var/lib/signoz && rm -rf back && mkdir back && cp /copy/signoz.db* back/ && rm -f signoz.db* && mv back/* . && rmdir back [docker-compose.before.yml]',
        'compose up -d [docker-compose.before.yml]',
      ]);
      const { image, collector: started, metastore, running } = box.state();
      assert.deepEqual({ image, collector: started, metastore, running }, { ...older, metastore: older.image, running: true });
      assert.equal(box.marker(), '0.138.0');
      const replaced = path.join(folder, fs.readdirSync(folder).find((name) => name.startsWith('replaced-')), 'signoz/signoz.db');
      assert.equal(fs.existsSync(replaced) && fs.readFileSync(replaced, 'utf8'), !change.emptyCopy && signoz('0.143.0'));
    });
  }

  test('-Restore refuses a folder without a copy and stops nothing', async (t) => {
    const box = await sandbox(t, older);
    fs.mkdirSync(path.join(box.root, 'backups/signoz-upgrade/empty'), { recursive: true });
    const { code, text } = await box.restore('backups/signoz-upgrade/empty');
    assert.equal(code, 1, text);
    assert.match(text, /docker-compose\.before\.yml is missing/);
    assert.deepEqual(box.writes(), []);
  });

  test('health-check-otlp.ps1 counts spans through the v5 API with the key', async (t) => {
    const box = await sandbox(t, { ...older, image: signoz(target.signoz) });
    // The collector's port is not part of this test, and Test-NetConnection exists only on Windows.
    const command = `function Test-NetConnection { $true }; & ./${HEALTH_CHECK} -ServiceName demo -SigNozUrl http://127.0.0.1:${box.port}; exit $LASTEXITCODE`;
    const [withKey, withoutKey] = await Promise.all([
      box.run(['-Command', command], { SIGNOZ_API_KEY: 'test-key' }),
      box.run(['-Command', command]),
    ]);
    assert.equal(withKey.code, 0, withKey.text);
    assert.match(withKey.text, /"traces_found":7/);
    assert.equal(withoutKey.code, 21, withoutKey.text);
    assert.deepEqual(box.requests.map(({ url, key }) => [url, key]), [['/api/v5/query_range', 'test-key']]);
    assert.match(JSON.stringify(JSON.parse(box.requests[0].body)), /serviceName = 'demo'/);
  });
});
