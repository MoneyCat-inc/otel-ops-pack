// A stand-in for docker and docker compose, for upgrade-path.test.mjs only.
// It keeps the images of signoz and the collector, the volumes and the SigNoz version the metastore
// belongs to in a JSON file, and writes down every call. It refuses what it does not know, so that a
// new docker call in a script shows up as a failure.
import fs from 'node:fs';
import path from 'node:path';

const file = process.env.STAND_IN_DOCKER_STATE;
const state = JSON.parse(fs.readFileSync(file, 'utf8'));
const argv = process.argv.slice(2);

const composeFiles = [];
const rest = [];
if (argv[0] === 'compose') {
  for (let i = 1; i < argv.length; i += 1) {
    if (argv[i] === '-f') {
      composeFiles.push(argv[(i += 1)]);
    } else {
      rest.push(argv[i]);
    }
  }
}
const call = argv[0] === 'compose' ? `compose ${rest.join(' ')}` : argv.join(' ');
state.calls.push(composeFiles.length > 1 ? `${call} [${path.basename(composeFiles.at(-1))}]` : call);

function finish(code, text) {
  fs.writeFileSync(file, JSON.stringify(state));
  if (text) {
    (code ? process.stderr : process.stdout).write(`${text}\n`);
  }
  process.exit(code);
}

// The image a compose call would use for a service: the last file that names one wins.
function image(service) {
  const pattern = new RegExp(`^  ${service}:\\r?\\n(?:(?!  \\S).*\\r?\\n)*?    image:\\s*(\\S+)`, 'm');
  return composeFiles
    .map((composeFile) => fs.readFileSync(composeFile, 'utf8').match(pattern)?.[1])
    .filter(Boolean)
    .at(-1);
}

const number = (text) => text.match(/(\d+)\.(\d+)\.(\d+)$/).slice(1).reduce((sum, part) => sum * 1000 + Number(part), 0);

// Like the real one, compose refuses every call without the signing key, except one that does not
// fill in variables. It looks in the environment first, then in the .env next to the compose file.
const folder = path.dirname(path.resolve(composeFiles[0] ?? 'docker-compose.yml'));
const envFile = path.join(folder, '.env');
const key = process.env.SIGNOZ_JWT_SECRET
  || (fs.existsSync(envFile) && fs.readFileSync(envFile, 'utf8').match(/^SIGNOZ_JWT_SECRET=(\S+)$/m)?.[1]);
if (argv[0] === 'compose' && !key && !argv.includes('--no-interpolate')) {
  finish(1, 'required variable SIGNOZ_JWT_SECRET is missing a value');
}

if ([state.failOn ?? []].flat().some((pattern) => new RegExp(pattern).test(call))) {
  finish(17, 'stand-in failure');
}

// `slow` names the image whose SigNoz is not healthy, `sick` the one whose collector is not: for good,
// or for as many looks as `slowFor` or `sickFor` says. The last of those finds it starting again.
function health(trouble) {
  const looks = `${trouble}For`;
  if (state.image !== state[trouble]) {
    return 'healthy';
  }
  if (state[looks] === 0) {
    state[trouble] = null;
    return 'healthy';
  }
  const answer = state[looks] === 1 ? 'starting' : 'unhealthy';
  if (state[looks]) {
    state[looks] -= 1;
  }
  return answer;
}

// Like the real one, compose starts the collector only after a healthy signoz, and fails otherwise.
function startCollector() {
  if (!state.running) {
    finish(1, 'dependency failed to start: container signoz exited (1)');
  }
  if (state.image === state.slow) {
    finish(1, 'dependency failed to start: container signoz is unhealthy');
  }
  state.neverStarted = false;
  finish(0);
}

const answers = [
  [/^(info|ps)$/, () => finish(0)],
  [/^compose config --no-interpolate --format json$/, () => {
    finish(0, JSON.stringify({ volumes: { signoz_data: { name: `${path.basename(folder)}_signoz_data` } } }, null, 2));
  }],
  // Like the real one, this filter also finds longer names.
  [/^volume ls -q --filter name=\S+$/, () => finish(0, state.volumes.filter((name) => name.includes(argv.at(-1).slice(5))).join('\n'))],
  [/^inspect --format \{\{\.Config\.Image\}\} signoz-id$/, () => finish(0, state.image)],
  [/^inspect --format \{\{\.Config\.Image\}\} collector-id$/, () => finish(0, state.collector)],
  [/^inspect --format \{\{if and \.State\.Running \.State\.Health\}\}\{\{\.State\.Health\.Status\}\}\{\{else\}\}\{\{\.State\.Status\}\}\{\{end\}\} (signoz|collector)-id$/, () => {
    if (call.endsWith(' signoz-id')) {
      finish(0, state.running ? health('slow') : 'exited');
    }
    finish(0, state.neverStarted ? 'created' : health('sick'));
  }],
  [/^ps --filter name=signoz --format \{\{\.Names\}\}$/, () => finish(0, state.running ? 'signoz' : '')],
  [/^exec signoz-clickhouse clickhouse-client /, () => finish(0, '1')],
  [/^cp signoz-id:\/var\/lib\/signoz /, () => {
    const target = path.join(argv[2], 'signoz');
    fs.mkdirSync(target, { recursive: true });
    if (!state.emptyCopy) {
      fs.writeFileSync(path.join(target, 'signoz.db'), state.metastore);
    }
    finish(0);
  }],
  [/^compose ps -a -q signoz$/, () => finish(0, state.image ? 'signoz-id' : '')],
  [/^compose ps -a -q signoz-otel-collector$/, () => finish(0, state.collector ? 'collector-id' : '')],
  [/^compose ps$/, () => finish(0)],
  [/^compose pull /, () => finish(0)],
  [/^compose create --no-recreate signoz$/, () => {
    state.image ??= image('signoz');
    finish(0);
  }],
  [/^compose stop /, () => {
    state.running = false;
    finish(0);
  }],
  [/^compose start\b/, () => {
    if (!state.image) {
      finish(1, 'service "signoz" has no container to start');
    }
    state.running = true;
    startCollector();
  }],
  [/^compose up -d .*signoz-zookeeper signoz-clickhouse$/, () => finish(0)],
  [/^compose run --rm signoz-telemetrystore-migrator/, () => {
    state.migrators.push(image('signoz-telemetrystore-migrator'));
    finish(0);
  }],
  [/^compose run --rm --no-deps --volume .+:\/copy:ro --entrypoint sh signoz -c cd \/var\/lib\/signoz && rm -rf back && mkdir back && cp \/copy\/signoz\.db\* back\/ && rm -f signoz\.db\* && mv back\/\* \. && rmdir back$/, () => {
    const copy = rest[rest.indexOf('--volume') + 1].replace(/:\/copy:ro$/, '');
    state.metastore = fs.readFileSync(path.join(copy, 'signoz.db'), 'utf8');
    finish(0);
  }],
  [/^compose up -d$/, () => {
    state.image = image('signoz');
    state.collector = image('signoz-otel-collector');
    state.volumes.push(`${path.basename(folder)}_signoz_data`);
    state.key = key;
    // A newer SigNoz migrates the metastore; an older one does not run on a newer metastore.
    state.running = !state.metastore || number(state.metastore) <= number(state.image);
    if (state.running) {
      state.metastore = state.image;
    }
    state.neverStarted = true;
    startCollector();
  }],
];
for (const [pattern, answer] of answers) {
  if (pattern.test(call)) {
    answer();
  }
}
finish(64, `the stand-in docker does not know: ${call}`);
