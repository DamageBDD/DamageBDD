import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp, readFile, writeFile, rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {spawn, spawnSync} from 'node:child_process';
import {createServer} from 'node:http';
import {awsAdminCommands, shellQuote} from '../../priv/static/js/node-bunker.js';

const BASELINE = '10000000-0000-4000-8000-000000000001';
const TESTED = '20000000-0000-4000-8000-000000000002';
const OTHER = '30000000-0000-4000-8000-000000000003';
const ACCOUNT = '123456789012';
const ARN = `arn:aws:secretsmanager:ap-southeast-2:${ACCOUNT}:secret:/test/bunker-AbCdEf`;
const NOW = Math.floor(Date.now() / 1000);
const SECRET = 'test-only secret "quotes" \' $(not-executed) \\ backslash\r\nUnicode café 🔐\ntrailing newline\n';
const fixture = () => ({busy:false, last_error:null, health:{status:'passed', completed_at:NOW - 1, target:'target-hash', fingerprint:'fingerprint-hash',
  setup:{aws:{region:'ap-southeast-2', expected_account_id:ACCOUNT, expected_role_name:'bunker-runtime', secret_id:'/test/bunker'}}},
  evidence:{pending:{status:'passed', completed_at:NOW - 10, target:'target-hash', fingerprint:'fingerprint-hash',
    recovery:{secret_provenance:{baseline_version_id:BASELINE, version_id:TESTED}}}}});

// A strictly local AWS CLI substitute. Locking models independent commands in
// a shell pipeline without losing concurrent log/state writes. Secrets are
// deliberately fake; no environment credentials or network operations are used.
const MOCK_AWS = String.raw`#!/usr/bin/env python3
import fcntl, json, os, subprocess, sys
from pathlib import Path
root = Path(os.environ['BUNKER_MOCK_DIR'])
args = sys.argv[1:]
original = list(args)
for option in ('--profile', '--region'):
    if option in args:
        at = args.index(option)
        del args[at:at+2]
for option in ('--no-cli-pager', '--no-cli-auto-prompt'):
    if option in args:
        args.remove(option)
service, action = ('cli', 'version') if args == ['--version'] else args[:2]
def opt(name, fallback=None):
    return args[args.index(name)+1] if name in args else fallback
# AWS CLI v2 can resolve cli-input-json more than once. A pipe is consumed by
# the first read; a memory-backed regular file must be reopenable for both.
request = None
if (service, action) == ('secretsmanager', 'put-secret-value'):
    try:
        source = opt('--cli-input-json')
        assert source.startswith('file:///proc/self/fd/')
        path = Path(source[len('file://'):])
        first = path.read_bytes()
        second = path.read_bytes()
        assert first == second and len(first) > 0
        request = json.loads(second)
    except Exception:
        request = None
with (root/'lock').open('w') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    state = json.loads((root/'state.json').read_text())
    state['calls'].append(original)
    mode = state.get('mode', '')
    status, output = 0, None
    versions = state['versions']
    baseline, other = state['baseline'], state['other']
    def move(stage, target, remove=None):
        holders = [key for key, labels in versions.items() if stage in labels]
        if holders and (remove is None or holders != [remove]):
            return False
        if remove and remove not in holders:
            return False
        if target and target not in versions:
            return False
        for key in holders:
            versions[key].remove(stage)
        if target:
            versions[target].append(stage)
        return True
    if (service, action) == ('cli', 'version'):
        output = 'aws-cli/2.43.3 Python/3.13 Linux/test'
    elif (service, action) == ('configure', 'list-profiles'):
        output = 'default\ntest-admin'
    elif (service, action) == ('sts', 'get-caller-identity'):
        account = '999999999999' if mode == 'wrong-account' else state['account']
        output = account if opt('--query') == 'Account' else {'Account':account, 'Arn':'test-admin'}
    elif (service, action) == ('configure', 'set'):
        if args[2:] != ['cli_history', 'disabled']:
            status = 2
        else:
            state['history_disabled'] = True
    elif (service, action) == ('secretsmanager', 'describe-secret'):
        state['describes'] = state.get('describes', 0) + 1
        output = {'ARN':state['arn'], 'RotationEnabled':mode == 'rotation', 'VersionIdsToStages':versions}
    elif (service, action) == ('secretsmanager', 'get-secret-value'):
        state['get_calls'] = state.get('get_calls', 0) + 1
        if mode == 'current-before-get':
            versions[baseline].remove('AWSCURRENT')
            versions[other] = ['AWSCURRENT']
        version, stage = opt('--version-id'), opt('--version-stage')
        if mode == 'get-fails' or not state.get('history_disabled') or stage not in versions.get(version, []):
            status = 3
        else:
            output = {'VersionId':version, 'VersionStages':versions[version], 'SecretString':state['secret']}
            if mode == 'empty-secret':
                output['SecretString'] = ''
            if mode == 'binary-secret':
                del output['SecretString']
                output['SecretBinary'] = 'eA=='
            if mode == 'empty-response':
                output = ''
            if mode == 'malformed-response':
                output = '{invalid json'
    elif (service, action) == ('secretsmanager', 'put-secret-value'):
        if mode == 'put-fails' or request is None:
            status = 4
        elif not state.get('history_disabled') or request.get('SecretId') != state['arn']:
            status = 5
        else:
            if os.environ.get('BUNKER_REAL_AWS_CLI'):
                # Test-only bridge to the actual AWS CLI parser and a loopback
                # server. Preserve the inherited memfd across this extra hop.
                fd = int(opt('--cli-input-json').rsplit('/', 1)[1])
                actual = subprocess.run([os.environ['BUNKER_REAL_AWS_CLI']] + original +
                    ['--endpoint-url', os.environ['BUNKER_REAL_AWS_ENDPOINT'], '--no-sign-request'],
                    pass_fds=(fd,), stdin=subprocess.DEVNULL, capture_output=True, text=True)
                if actual.returncode:
                    print(actual.stderr, file=sys.stderr)
                    sys.exit(actual.returncode)
            token = request['ClientRequestToken']
            versions[token] = request['VersionStages']
            state['created'] = token
            # Save only fake test input for exact-byte assertions.
            (root/'captured-request.json').write_text(json.dumps(request))
            output = {'VersionId':token, 'Stages':versions[token]}
            if mode == 'current-after-put':
                versions[baseline].remove('AWSCURRENT')
                versions[other] = ['AWSCURRENT']
    elif (service, action) == ('secretsmanager', 'update-secret-version-stage'):
        stage = opt('--version-stage')
        target, remove = opt('--move-to-version-id'), opt('--remove-from-version-id')
        if stage == 'AWSPENDING' and mode == 'pending-race':
            versions[other] = ['AWSPENDING']
        if stage == 'AWSCURRENT' and mode == 'promotion-current-race':
            versions[baseline].remove('AWSCURRENT')
            versions[other] = ['AWSCURRENT']
        if not move(stage, target, remove):
            status = 6
        else:
            output = {'ARN':state['arn']}
    elif (service, action) == ('secretsmanager', 'list-secret-version-ids'):
        output = {'Versions':[{'VersionId':key,'VersionStages':labels} for key,labels in versions.items()]}
    elif service == 'iam' or (service, action) == ('secretsmanager', 'get-resource-policy'):
        output = {}
    else:
        status = 99
    (root/'state.json').write_text(json.dumps(state))
    if output is not None:
        print(output if isinstance(output, str) else json.dumps(output))
    if status:
        print('Simulated AWS failure', file=sys.stderr)
    sys.exit(status)
`;

async function execute(command, {mode = '', promotion = false, versions, arn = ARN,
    shell = 'bash', realCli, endpoint} = {}) {
  const directory = await mkdtemp(join(tmpdir(), 'bunker-aws-cli-'));
  try {
    const initial = {mode, account:ACCOUNT, arn, baseline:BASELINE, other:OTHER, secret:SECRET, calls:[],
      versions:versions || {[BASELINE]:['AWSCURRENT'], ...(promotion ? {[TESTED]:['AWSPENDING']} : {})}};
    if (mode === 'existing-pending') initial.versions[OTHER] = ['AWSPENDING'];
    await writeFile(join(directory, 'state.json'), JSON.stringify(initial));
    await writeFile(join(directory, 'aws'), MOCK_AWS, {mode:0o700});
    await writeFile(join(directory, 'aws-config'), '[profile test-admin]\nregion = ap-southeast-2\ncli_history = disabled\n');
    await writeFile(join(directory, 'aws-credentials'), '');
    const options = {encoding:'utf8', timeout:15000,
      env:{PATH:`${directory}:${process.env.PATH}`, BUNKER_MOCK_DIR:directory, BUNKER_ADMIN_PROFILE:'test-admin',
        AWS_CONFIG_FILE:join(directory, 'aws-config'), AWS_SHARED_CREDENTIALS_FILE:join(directory, 'aws-credentials'),
        AWS_EC2_METADATA_DISABLED:'true',
        ...(realCli ? {BUNKER_REAL_AWS_CLI:realCli, BUNKER_REAL_AWS_ENDPOINT:endpoint} : {})}};
    const args = shell === 'bash' ? ['--noprofile', '--norc', '-c', command] : ['-f', '-c', command];
    const result = realCli ? await runAsync(shell, args, options) : spawnSync(shell, args, options);
    assert.equal(result.error, undefined, result.error?.message);
    const state = JSON.parse(await readFile(join(directory, 'state.json'), 'utf8'));
    let request = null;
    try { request = JSON.parse(await readFile(join(directory, 'captured-request.json'), 'utf8')); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
    assert.ok(!(result.stdout + result.stderr + JSON.stringify(state.calls)).includes('test-only secret'),
      'Secret marker must stay out of argv and terminal output, including JSON-escaped forms');
    return {...result, state, request};
  } finally { await rm(directory, {recursive:true, force:true}); }
}
function runAsync(command, args, options) {
  return new Promise(resolve => {
    const child = spawn(command, args, options);
    let stdout = '', stderr = '', error;
    child.stdout.on('data', chunk => { stdout += chunk; });
    child.stderr.on('data', chunk => { stderr += chunk; });
    child.on('error', reason => { error = reason; });
    child.on('close', status => resolve({status, stdout, stderr, error}));
  });
}
const operation = (call, name) => call.includes('secretsmanager') && call.includes(name);
const writes = state => state.calls.filter(call => operation(call,'put-secret-value') || operation(call,'update-secret-version-stage'));

// Require syntax validity independently of fake-AWS behavior.
test('admin blocks are valid Bash and shell quoting preserves literal adversarial text', () => {
  const commands = awsAdminCommands(fixture(), NOW);
  for (const name of ['access','inspect','pending','promote']) {
    assert.ok(commands[name]);
    const result = spawnSync('bash', ['-n'], {input:commands[name], encoding:'utf8'});
    assert.equal(result.status, 0, `${name}: ${result.stderr}`);
  }
  const text = "quote' dollars $(printf wrong) `printf wrong`\nsecond line";
  const quoted = spawnSync('bash', ['--noprofile','--norc','-c', `printf '%s' ${shellQuote(text)}`], {encoding:'utf8'});
  assert.equal(quoted.status, 0);
  assert.equal(quoted.stdout, text);
  const invalid = fixture(); invalid.health.setup.aws.secret_id = '/test/$(touch wrong)';
  assert.equal(awsAdminCommands(invalid, NOW).pending, '');
});

test('promotion template requires fresh passing evidence bound to this deployment and distinct valid IDs', () => {
  const reject = mutate => { const data = fixture(); mutate(data); assert.equal(awsAdminCommands(data, NOW).promote, ''); };
  reject(data => { data.evidence = {}; });
  reject(data => { data.health.status = 'failed'; });
  reject(data => { data.health.completed_at = NOW - 3601; });
  reject(data => { data.health.completed_at = NOW + 1; });
  reject(data => { data.evidence.pending.status = 'failed'; });
  reject(data => { data.evidence.pending.completed_at = NOW - 86401; });
  reject(data => { data.evidence.pending.completed_at = NOW + 1; });
  reject(data => { data.evidence.pending.target = 'different'; });
  reject(data => { data.health.fingerprint = 'different'; });
  reject(data => { data.evidence.pending.recovery.secret_provenance.version_id = BASELINE; });
  reject(data => { data.evidence.pending.recovery.secret_provenance.version_id = "';exit 0;#"; });
  reject(data => { data.busy = true; });
  reject(data => { data.last_error = 'storage unavailable'; });
});

test('inspection reads identity, versions and policy references without secret retrieval or AWS writes', async () => {
  const result = await execute(awsAdminCommands(fixture(), NOW).inspect);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(writes(result.state).length, 0);
  assert.equal(result.state.get_calls || 0, 0);
  assert.ok(result.state.calls.some(call => call.includes('get-role')));
});

test('login check works with stale health and failed pending evidence using metadata only', async () => {
  const data = fixture();
  data.health.status = 'failed';
  data.health.completed_at = NOW - 3601;
  data.evidence.pending = {status:'failed', reason:'aws_retrieval_failed', completed_at:NOW - 90000};
  const commands = awsAdminCommands(data, NOW, 'default');
  assert.ok(commands.access, 'A failed dashboard test must not hide the terminal diagnosis');
  assert.equal(commands.promote, '', 'Diagnostic access cannot make promotion eligible');
  const versions = {[BASELINE]:['AWSCURRENT'], [TESTED]:['AWSPENDING'], [OTHER]:[]};
  const result = await execute(commands.access, {versions});
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /aws-cli\/2/);
  assert.match(result.stdout, /default/);
  assert.match(result.stdout, new RegExp(ACCOUNT));
  for (const id of Object.keys(versions)) assert.ok(result.stdout.includes(id));
  assert.match(result.stdout, /Account matched/);
  assert.equal(writes(result.state).length, 0);
  assert.equal(result.state.get_calls || 0, 0);
  assert.equal(result.state.history_disabled, undefined, 'Read-only checks must not alter CLI settings');
  assert.equal(result.state.calls.some(call => call.includes('iam')), false, 'Login checks do not require IAM inspection access');
  const list = result.state.calls.find(call => operation(call, 'list-secret-version-ids'));
  assert.ok(list.includes('--include-deprecated'), 'Partial attempts may leave an unlabelled version');
  assert.deepEqual(result.state.versions, versions);
});

test('login check stops on account mismatch before inspecting secret metadata', async () => {
  const result = await execute(awsAdminCommands(fixture(), NOW, 'default').access, {mode:'wrong-account'});
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Wrong AWS account/);
  assert.equal(result.state.calls.some(call => call.includes('secretsmanager')), false);
  assert.equal(writes(result.state).length, 0);
  assert.equal(result.state.get_calls || 0, 0);
});

test('selected profile overrides the environment and reaches every scoped command including the memory-file writer', async () => {
  const profile = 'bunker ops+admin@example.test';
  const commands = awsAdminCommands(fixture(), NOW, profile);
  for (const action of ['access', 'inspect', 'pending', 'promote']) {
    const result = await execute(commands[action], {promotion:action === 'promote'});
    assert.equal(result.status, 0, `${action}: ${result.stderr}`);
    const scoped = result.state.calls.filter(call => call.includes('--profile'));
    assert.ok(scoped.length > 0);
    for (const call of scoped) assert.equal(call[call.indexOf('--profile') + 1], profile, action);
    if (action === 'pending') {
      const put = result.state.calls.find(call => operation(call, 'put-secret-value'));
      assert.equal(put[put.indexOf('--profile') + 1], profile);
      assert.equal(result.request.SecretString, SECRET);
    }
  }
});

test('invalid profile names cannot produce executable command blocks', () => {
  for (const profile of ['', ' default', 'default ', 'x'.repeat(129), 'name\nnext', '$(touch wrong)', "x';exit 0;#", '`id`', '--debug', null, 3]) {
    const commands = awsAdminCommands(fixture(), NOW, profile);
    for (const action of ['access', 'inspect', 'pending', 'promote']) assert.equal(commands[action], '', String(profile));
    assert.match(commands.reason, /Enter an AWS CLI profile/);
  }
});

test('prepare preserves the exact SecretString in reopenable memory and conditionally attaches AWSPENDING', async () => {
  const result = await execute(awsAdminCommands(fixture(), NOW).pending);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.request.SecretString, SECRET);
  assert.equal(result.request.SecretId, ARN);
  assert.match(result.request.ClientRequestToken, /^[0-9a-f-]{36}$/);
  assert.deepEqual(result.request.VersionStages, [`HANDOFF-${result.state.created}`]);
  assert.deepEqual(result.state.versions[BASELINE], ['AWSCURRENT']);
  assert.deepEqual(result.state.versions[result.state.created], ['AWSPENDING']);
  const attach = result.state.calls.find(call => operation(call,'update-secret-version-stage') && call.includes('AWSPENDING'));
  assert.ok(attach);
  assert.ok(!attach.includes('--remove-from-version-id'), 'A competing AWSPENDING holder must not be displaced');
  const put = result.state.calls.find(call => operation(call,'put-secret-value'));
  assert.match(put[put.indexOf('--cli-input-json') + 1], /^file:\/\/\/proc\/self\/fd\/\d+$/);
  assert.ok(result.state.calls.findIndex(call => call.includes('cli_history')) < result.state.calls.findIndex(call => operation(call,'get-secret-value')));
  assert.match(result.stdout, /Next: run Check pending version/);
});

test('empty or malformed secret responses abort before any write', async () => {
  for (const mode of ['get-fails', 'empty-response', 'malformed-response', 'empty-secret', 'binary-secret']) {
    const result = await execute(awsAdminCommands(fixture(), NOW).pending, {mode});
    assert.notEqual(result.status, 0, mode);
    assert.equal(writes(result.state).length, 0, `${mode}: invalid input must not reach PutSecretValue`);
    assert.deepEqual(result.state.versions, {[BASELINE]:['AWSCURRENT']});
    assert.ok(!result.stderr.includes('Traceback'), 'Input errors must use a redacted message');
  }
});

test('copied prepare block runs through Bash when pasted into zsh', {
  skip:spawnSync('zsh', ['--version']).status !== 0
}, async () => {
  const result = await execute(awsAdminCommands(fixture(), NOW).pending, {shell:'zsh'});
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.request.SecretString, SECRET);
  assert.deepEqual(result.state.versions[BASELINE], ['AWSCURRENT']);
});

test('real AWS CLI v2 reads generated memory-backed input and sends only the intended request', {
  skip:!process.env.BUNKER_TEST_AWS_CLI
}, async () => {
  const requests = [];
  const server = createServer((request, response) => {
    const chunks = [];
    request.on('data', chunk => chunks.push(chunk));
    request.on('end', () => {
      try {
        const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
        requests.push({body, target:request.headers['x-amz-target'], authorization:request.headers.authorization});
        response.writeHead(200, {'content-type':'application/x-amz-json-1.1'});
        response.end(JSON.stringify({ARN, Name:'/test/bunker', VersionId:body.ClientRequestToken,
          VersionStages:body.VersionStages}));
      } catch {
        response.writeHead(400); response.end('{}');
      }
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  try {
    const endpoint = `http://127.0.0.1:${server.address().port}`;
    const result = await execute(awsAdminCommands(fixture(), NOW).pending,
      {realCli:process.env.BUNKER_TEST_AWS_CLI, endpoint});
    assert.equal(result.status, 0, result.stderr);
    assert.equal(requests.length, 1, 'Only the local fake service receives a PutSecretValue request');
    assert.match(requests[0].target, /PutSecretValue$/);
    assert.equal(requests[0].authorization, undefined, 'No AWS credentials are used by this test');
    assert.deepEqual(requests[0].body, result.request);
    assert.equal(requests[0].body.SecretString, SECRET);
    assert.deepEqual(result.state.versions[BASELINE], ['AWSCURRENT']);
    assert.deepEqual(result.state.versions[result.state.created], ['AWSPENDING']);
  } finally {
    await new Promise(resolve => server.close(resolve));
  }
});

test('prepare stops before retrieval/writes for wrong account, mismatched ARN, rotation or existing pending', async () => {
  const command = awsAdminCommands(fixture(), NOW).pending;
  for (const options of [{mode:'wrong-account'}, {mode:'rotation'}, {mode:'existing-pending'},
    {arn:ARN.replace(ACCOUNT, '999999999999')}, {arn:ARN.replace('ap-southeast-2', 'eu-west-1')}]) {
    const result = await execute(command, options);
    assert.notEqual(result.status, 0, JSON.stringify(options));
    assert.equal(writes(result.state).length, 0, JSON.stringify(options));
    assert.equal(result.state.get_calls || 0, 0, JSON.stringify(options));
  }
});

test('prepare does not attach pending or change current after retrieval, value-validation or creation failure', async () => {
  for (const mode of ['get-fails', 'empty-secret', 'binary-secret', 'put-fails', 'current-before-get']) {
    const result = await execute(awsAdminCommands(fixture(), NOW).pending, {mode});
    assert.notEqual(result.status, 0, mode);
    assert.equal(result.state.created, undefined, mode);
    assert.equal(result.state.calls.filter(call => operation(call,'update-secret-version-stage')).length, 0, mode);
    assert.ok(!result.stdout.includes('Next: run Check pending version'), mode);
  }
});

test('prepare detects concurrent pending/current changes and never steals an existing pending label', async () => {
  const command = awsAdminCommands(fixture(), NOW).pending;
  const pending = await execute(command, {mode:'pending-race'});
  assert.notEqual(pending.status, 0);
  assert.deepEqual(pending.state.versions[OTHER], ['AWSPENDING']);
  assert.deepEqual(pending.state.versions[pending.state.created], [`HANDOFF-${pending.state.created}`]);
  assert.deepEqual(pending.state.versions[BASELINE], ['AWSCURRENT']);
  const current = await execute(command, {mode:'current-after-put'});
  assert.notEqual(current.status, 0);
  assert.deepEqual(current.state.versions[OTHER], ['AWSCURRENT']);
  assert.ok(!current.stdout.includes('Next: run Check pending version'));
});

test('promotion moves AWSCURRENT using exact tested and baseline IDs, never retrieving the secret', async () => {
  const result = await execute(awsAdminCommands(fixture(), NOW).promote, {promotion:true});
  assert.equal(result.status, 0, result.stderr);
  const write = writes(result.state);
  assert.equal(write.length, 1);
  assert.equal(write[0][write[0].indexOf('--move-to-version-id') + 1], TESTED);
  assert.equal(write[0][write[0].indexOf('--remove-from-version-id') + 1], BASELINE);
  assert.ok(result.state.versions[TESTED].includes('AWSCURRENT'));
  assert.equal(result.state.get_calls || 0, 0);
  assert.match(result.stdout, /Verify current version & restore, then Restart & verify/);
});

test('promotion refuses changed current/pending labels and a concurrent current-version replacement', async () => {
  const command = awsAdminCommands(fixture(), NOW).promote;
  for (const versions of [
    {[BASELINE]:[],[TESTED]:['AWSPENDING'],[OTHER]:['AWSCURRENT']},
    {[BASELINE]:['AWSCURRENT'],[TESTED]:[],[OTHER]:['AWSPENDING']}
  ]) {
    const result = await execute(command, {promotion:true, versions});
    assert.notEqual(result.status, 0);
    assert.equal(writes(result.state).length, 0);
  }
  const race = await execute(command, {promotion:true, mode:'promotion-current-race'});
  assert.notEqual(race.status, 0);
  assert.deepEqual(race.state.versions[OTHER], ['AWSCURRENT']);
  assert.ok(!race.state.versions[TESTED].includes('AWSCURRENT'));
});

// A block can be copied while valid and executed after the rehearsal expires.
test('copied promotion commands refuse expired or future rehearsal timestamps before calling AWS', async () => {
  for (const generatedAt of [NOW - 86410, NOW + 600]) {
    const data = fixture();
    data.health.completed_at = generatedAt - 1;
    data.evidence.pending.completed_at = generatedAt - 10;
    const command = awsAdminCommands(data, generatedAt).promote;
    assert.ok(command, 'The command was eligible when generated');
    const result = await execute(command, {promotion:true});
    assert.notEqual(result.status, 0);
    assert.equal(result.state.calls.length, 0, 'Expired/future evidence must stop before any AWS call');
    assert.deepEqual(result.state.versions[BASELINE], ['AWSCURRENT']);
    assert.deepEqual(result.state.versions[TESTED], ['AWSPENDING']);
  }
});


test('promotion remains available through the one-hour health boundary without changing pending proof', () => {
  const data = fixture();
  data.health.completed_at = NOW - 3600;
  const before = JSON.stringify(data.evidence.pending);
  assert.ok(awsAdminCommands(data, NOW).promote, 'One-hour-old passing health is eligible');
  assert.equal(awsAdminCommands(data, NOW + 1).promote, '', 'Expired health requires a new observation');
  assert.equal(JSON.stringify(data.evidence.pending), before, 'Expiry and command generation retain pending evidence');
});


test('copied promotion commands stop when their health observation expires', async () => {
  const generatedAt = NOW - 3610, data = fixture();
  data.health.completed_at = generatedAt;
  data.evidence.pending.completed_at = generatedAt - 10;
  const command = awsAdminCommands(data, generatedAt).promote;
  assert.ok(command, 'Health and pending evidence were eligible when copied');
  const result = await execute(command, {promotion:true});
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Health evidence expired/);
  assert.equal(result.state.calls.length, 0, 'No AWS operation occurs after the copied health window expires');
});
