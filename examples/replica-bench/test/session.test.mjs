import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { BenchRun } from '../run.mjs';

test('the session stop reason survives the cancelled prompt result', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'bench-stop-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const run = new BenchRun({
    async newSession({ on }) {
      return {
        id: 'task', configOptions: [], sandbox: 'contained',
        async prompt() {
          on.ended({ reason: 'stopped', stoppedBy: 'reach', detail: 'The tool socket closed.' });
          return { stopReason: 'cancelled' };
        }
      };
    }
  }, root, null, { account: 'provider', engine: 'goose', sandbox: 'contained' });
  try {
    assert.equal(await run.start(), true);
    await run.prompt('hello');
    assert.equal(run.phase, 'ended');
    assert.match(run.status, /The tool socket closed/);
  } finally {
    await run.close();
  }
});

test('validated artwork appears in the transcript, without image data in evidence or reports', async (t) => {
  const { encodePNG } = await import('../png.mjs');
  const bytes = encodePNG(1, 1, Buffer.from([20, 40, 60]));
  const data = bytes.toString('base64');
  const root = await mkdtemp(join(tmpdir(), 'bench-artwork-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const run = new BenchRun({
    async newSession({ on }) {
      return {
        id: 'task', configOptions: [], sandbox: 'contained',
        async prompt() {
          on.update({ sessionUpdate: 'tool_call_update', toolCallId: 'plot', title: 'plot_residual', status: 'completed',
            rawOutput: { content: [{ type: 'image', data, mimeType: 'image/png' }] } });
          return { stopReason: 'end_turn', artwork: [
            { source: 'tool', data, mimeType: 'image/png' },
            { source: 'agent', data, mimeType: 'image/jpeg' },
            { source: 'agent', data: 'invalid', mimeType: 'image/png' }
          ] };
        },
        async close() {}
      };
    }
  }, root, null, { account: 'provider', engine: 'goose', sandbox: 'contained' });
  const log = [];
  run.on('log', line => log.push(line));
  try {
    assert.equal(await run.start(), true);
    await run.prompt('Plot it');
    const images = run.transcript.filter(({ role }) => role === 'artwork');
    assert.deepEqual(images.map(({ text, imageURL }) => [text, imageURL]), [['Tool artwork', `data:image/png;base64,${data}`]]);
    assert.ok(!JSON.stringify(run.evidence).includes(data));
    assert.ok(!JSON.stringify(run.record()).includes(data));
    assert.ok(!log.join('\n').includes(data));
  } finally { await run.close(); }
});
