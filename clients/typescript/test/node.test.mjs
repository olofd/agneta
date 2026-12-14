// The Node environment on a real Mac: LaunchServices through osascript, bundles through plutil, the Mac's architecture.
// Skipped elsewhere (the package's Linux CI).
import assert from 'node:assert/strict';
import test from 'node:test';
import { AgnetaClient } from '../dist/index.js';
import { electronEnvironment, findInFolders, isReadOnly, macArchitecture, nodeEnvironment, readBundle } from '../dist/node.js';

const mac = process.platform === 'darwin';

// A lookup's only bound is its own: `osascript` is given 5 s, past which it finds nothing and the match below fails.
// How fast it is (about a tenth of a second, measured) isn't asserted: a fresh, loaded runner's first one took 1.1 s.
test('nodeEnvironment finds the app for a scheme, with its bundle, and nothing for an unknown one', { skip: !mac && 'macOS only' }, async () => {
  const environment = nodeEnvironment();
  const mail = await environment.findHandler('mailto:someone@example.com');
  assert.match(mail.path, /\.app$/);
  assert.equal(typeof mail.identifier, 'string');
  assert.equal(await environment.findHandler('agneta-test-no-such-scheme-7f3a://open'), null);
  const bundle = await readBundle(mail.path);
  assert.equal(bundle.identifier, mail.identifier);
  assert.equal(await readBundle('/nonexistent/Nothing.app'), null);
  assert.ok(['arm64', 'x86_64'].includes(await macArchitecture()));
});

test('a known build is found by its name in the Applications folders given, read-only or not', { skip: !mac && 'macOS only' }, async (t) => {
  const { mkdtemp, mkdir, rm } = await import('node:fs/promises');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const folder = await mkdtemp(join(tmpdir(), 'agneta-client-apps-'));
  t.after(() => rm(folder, { recursive: true, force: true }));
  assert.equal(await findInFolders('agneta-dev://open', [folder]), null);
  await mkdir(join(folder, 'Agneta Dev.app', 'Contents'), { recursive: true });
  assert.deepEqual(await findInFolders('agneta-dev://open', [folder]), { path: join(folder, 'Agneta Dev.app'), readOnly: false });
  // Only the builds' own URLs are looked for by name.
  assert.equal(await findInFolders('mailto:someone@example.com', [folder]), null);
  assert.equal(await isReadOnly(folder), false);
  // The sealed system volume is read-only, as a disk image is. Its root, not a folder in it: since macOS 27, a path SIP
  // protects (`/System`, `/usr`) answers EPERM before the volume answers EROFS, as an app App Management protects in
  // /Applications does (`/Applications/Safari.app`), and those aren't read-only volumes.
  assert.equal(await isReadOnly('/'), true);
});

test('off macOS the environments know nothing and open nothing', async (t) => {
  const real = Object.getOwnPropertyDescriptor(process, 'platform');
  Object.defineProperty(process, 'platform', { value: 'linux' });
  t.after(() => Object.defineProperty(process, 'platform', real));
  const shell = { openExternal: async () => { throw new Error('opened'); }, openPath: async () => { throw new Error('opened'); } };
  const app = { getApplicationInfoForProtocol: async () => { throw new Error('asked'); } };
  for (const environment of [nodeEnvironment(), electronEnvironment({ app, shell })]) {
    await assert.rejects(environment.findHandler('agneta://open'));
    assert.equal(await environment.openURL('agneta://open'), false);
    assert.equal(await environment.openURL('https://agneta.dahlbom.io/get/'), false);
    assert.equal(await environment.architecture(), null);
  }
  const { createServer } = await import('node:net');
  const server = createServer().listen(0, '127.0.0.1');
  await new Promise((resolve) => server.once('listening', resolve));
  const { port } = server.address();
  await new Promise((resolve) => server.close(resolve));
  const client = new AgnetaClient({ name: 'Example', port, openURL: 'agneta://open', environment: nodeEnvironment() });
  assert.deepEqual(await client.presence(), { state: 'unknown' });
});

test('token stores replace symlinks, tighten permissions and support concurrent saves', async (t) => {
  const { fileTokenStore, safeStorageTokenStore } = await import('../dist/node.js');
  const { mkdtemp, readFile, readdir, rm, stat, symlink, writeFile } = await import('node:fs/promises');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const folder = await mkdtemp(join(tmpdir(), 'agneta-client-tokens-'));
  t.after(() => rm(folder, { recursive: true, force: true }));
  const victim = join(folder, 'other');
  await writeFile(victim, 'untouched');
  const plain = join(folder, 'plain'), encrypted = join(folder, 'encrypted');
  for (const path of [plain, encrypted]) await symlink(victim, path);
  const storage = { isEncryptionAvailable: () => true, encryptString: (text) => Buffer.from(`encrypted:${text}`), decryptString: (bytes) => bytes.toString().slice(10) };
  for (const store of [fileTokenStore(plain), safeStorageTokenStore(storage, encrypted)]) {
    await Promise.all(Array.from({ length: 20 }, (_, index) => store.save(`token-${index}`)));
    assert.match(await store.load(), /^token-\d+$/);
  }
  assert.equal(await readFile(victim, 'utf8'), 'untouched');
  for (const path of [plain, encrypted]) assert.equal((await stat(path)).mode & 0o777, 0o600);
  assert.deepEqual((await readdir(folder)).sort(), ['encrypted', 'other', 'plain']);
});

test('a matching plist alone cannot authorize unattended release launch', { skip: !mac && 'macOS only' }, async (t) => {
  const { mkdtemp, mkdir, writeFile, rm } = await import('node:fs/promises');
  const { tmpdir } = await import('node:os');
  const { join } = await import('node:path');
  const root = await mkdtemp(join(tmpdir(), 'agneta-unsigned-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const path = join(root, 'Agneta.app');
  await mkdir(join(path, 'Contents'), { recursive: true });
  await writeFile(join(path, 'Contents', 'Info.plist'),
    '<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.objectivecoder.agneta</string></dict></plist>');
  assert.equal((await readBundle(path)).identifier, 'com.objectivecoder.agneta');
  const env = nodeEnvironment();
  env.findHandler = async () => ({ path });
  assert.equal(await env.openInBackground('release'), false);
});
