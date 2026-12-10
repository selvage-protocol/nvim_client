/**
 * What the front-end draws and says about the room, worked out by the editor host: the seats and
 * their colours, the session's identity, the host's absence counted down, and the fixed words.
 */

import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { join, resolve } from 'node:path';
import test from 'node:test';

import { NvimEditorHost } from '../companion/editor.ts';
import type { Clock } from '../companion/editor.ts';
import type { Notification } from '../companion/ipc.ts';
import { SEAT_PALETTE, peerColour } from '../vendor/bridge/index.ts';
import type { Cursor } from '../vendor/bridge/index.ts';
import type { PeerInfo } from '../vendor/engine/index.ts';

interface Seat extends PeerInfo {
  roster: string;
  initials: string;
  colour: string;
}

interface RoomReport {
  kind: 'peers';
  peers: Seat[];
  self?: Seat;
  identity: string;
}

/** A clock a test moves by hand: `every` hands its tick to the test rather than to a timer. */
class HandClock implements Clock {
  time = 0;
  ticks: Array<() => void> = [];
  now = (): number => this.time;
  every = (_ms: number, tick: () => void): (() => void) => {
    this.ticks.push(tick);
    return () => {
      this.ticks = this.ticks.filter((one) => one !== tick);
    };
  };
  advance(ms: number): void {
    this.time += ms;
    for (const tick of [...this.ticks]) {
      tick();
    }
  }
}

function editor(self: PeerInfo, folder?: string): {
  host: NvimEditorHost;
  sent: Notification[];
  clock: HandClock;
  reports: () => Array<Record<string, unknown>>;
} {
  const sent: Notification[] = [];
  const clock = new HandClock();
  const host = new NvimEditorHost({ send: (notification) => sent.push(notification), clock });
  host.seated(() => self, folder);
  return {
    host,
    sent,
    clock,
    reports: () =>
      sent.flatMap((notification) =>
        notification.type === 'report' ? [notification.report as Record<string, unknown>] : [],
      ),
  };
}

function lastRoom(reports: Array<Record<string, unknown>>): RoomReport {
  const room = reports.filter((report) => report.kind === 'peers').at(-1);
  assert.ok(room !== undefined, 'no peers report was sent');
  return room as unknown as RoomReport;
}

const guest = (id: string, name: string): PeerInfo => ({ peer_id: id, display_name: name, role: 'guest' });

test('a seat past the thirteenth keeps the colour the peer id gives it', () => {
  const it = editor({ peer_id: 'p-host', display_name: 'Hana', role: 'host' });
  const others = Array.from({ length: 13 }, (_, index) => guest(`p-${index}`, `G${index}`));
  it.host.report({ kind: 'peers', peers: others });
  const room = lastRoom(it.reports());
  assert.equal(room.self?.colour, '#cba6f7');
  assert.equal(room.peers[11]?.colour, SEAT_PALETTE[12]);
  assert.equal(room.peers[12]?.colour, peerColour('p-12'));
});

test('two people with one name are told apart', () => {
  const it = editor(guest('p-me-0001', 'Ada Lovelace'));
  it.host.report({ kind: 'peers', peers: [guest('p-other-0002', 'Ada Lovelace'), guest('p-cy', '')] });
  const room = lastRoom(it.reports());
  assert.equal(room.self?.roster, 'Ada Lovelace · 0001');
  assert.equal(room.peers[0]?.roster, 'Ada Lovelace · 0002');
  assert.equal(room.peers[1]?.roster, 'p-cy', 'a peer with no name is known by its id');
});

test("a guest's session is named after the host, once known", () => {
  const joined = editor(guest('p-me', 'Me'));
  joined.host.report({ kind: 'peers', peers: [] });
  assert.equal(lastRoom(joined.reports()).identity, 'In a shared session');
  joined.host.report({ kind: 'peers', peers: [{ peer_id: 'p-host', display_name: 'Hana', role: 'host' }] });
  assert.equal(lastRoom(joined.reports()).identity, 'In Hana’s session');
  joined.host.report({ kind: 'peers', peers: [] });
  assert.equal(lastRoom(joined.reports()).identity, 'In Hana’s session', 'the host is still named once away');
});

test('a host sharing no named folder is in a shared session, as in VS Code', () => {
  // Neovim started in `/` sends the root as '' once its trailing slash is dropped.
  for (const folder of [undefined, '', '/']) {
    const hosting = editor({ peer_id: 'p-host', display_name: 'Hana', role: 'host' }, folder);
    hosting.host.report({ kind: 'peers', peers: [] });
    assert.equal(lastRoom(hosting.reports()).identity, 'In a shared session', `for ${String(folder)}`);
  }
});

test("a caret is drawn in its seat's colour", () => {
  const it = editor({ peer_id: 'p-host', display_name: 'Hana', role: 'host' });
  it.host.report({ kind: 'peers', peers: [guest('p-ann', 'Ann')] });
  const cursor: Cursor = {
    peerId: 'p-ann',
    label: 'Ann',
    role: 'guest',
    path: 'a.txt',
    anchor: 0,
    head: 0,
    colour: '#000000',
    fill: '#00000040',
  };
  it.host.renderCursors([cursor]);
  const presence = it.sent.findLast((notification) => notification.type === 'presence');
  assert.equal(presence?.type === 'presence' && presence.cursors[0]?.colour, SEAT_PALETTE[1]);
});

test("the host's absence is said once and counted down until the host is back", () => {
  const it = editor(guest('p-me', 'Me'));
  it.host.report({ kind: 'peers', peers: [{ peer_id: 'p-host', display_name: 'Hana', role: 'host' }] });
  it.host.report({ kind: 'hostDetached', graceMs: 30_000 });

  it.clock.advance(1000);
  it.clock.advance(1000);
  assert.equal(it.reports().at(-1)?.kind, 'hostAway');

  it.host.report({ kind: 'hostAttached', peer: { peer_id: 'p-host', display_name: 'Hana', role: 'host' } });
  const count = it.sent.length;
  it.clock.advance(1000);
  assert.equal(it.sent.length, count, 'the countdown stops when the host is back');
});

test('the countdown stops when the room names its host again', () => {
  const it = editor(guest('p-me', 'Me'));
  it.host.report({ kind: 'hostDetached', graceMs: 30_000 });
  it.host.report({ kind: 'peers', peers: [{ peer_id: 'p-host', display_name: 'Hana', role: 'host' }] });
  const count = it.sent.length;
  it.clock.advance(1000);
  assert.equal(it.sent.length, count);
});

test('the countdown stops when the room is gone', () => {
  const it = editor(guest('p-me', 'Me'));
  it.host.report({ kind: 'hostDetached', graceMs: 30_000 });
  it.host.report({ kind: 'roomGone', reason: 'the host has been away past its window' });
  const count = it.sent.length;
  it.clock.advance(1000);
  assert.equal(it.sent.length, count);
});

test('a rename is shown in the roster until the room has it too', () => {
  const self = guest('p-me', 'Me');
  const it = editor(self);
  it.host.report({ kind: 'peers', peers: [guest('p-ann', 'Ann')] });
  it.host.renamed('Grace');
  assert.equal(lastRoom(it.reports()).self?.roster, 'Grace');
  assert.equal(lastRoom(it.reports()).peers[0]?.roster, 'Ann');
});

test('the companion says its words first', async () => {
  // The startup write is the one message the Lua side cannot ask for: a companion that stopped
  // sending it leaves `notify_words` a silent no-op. What is pinned is that the first line out
  // is that message, not the wording it carries.
  const child = spawn(process.execPath, [join(resolve(import.meta.dirname, '..'), 'companion', 'main.ts')], {
    stdio: ['pipe', 'pipe', 'ignore'],
  });
  try {
    child.stdout.setEncoding('utf8');
    const first = await new Promise<string>((done, fail) => {
      let read = '';
      const deadline = setTimeout(() => fail(new Error('no line within 5 seconds')), 5000);
      child.stdout.on('data', (chunk: string) => {
        read += chunk;
        const newline = read.indexOf('\n');
        if (newline !== -1) {
          clearTimeout(deadline);
          done(read.slice(0, newline));
        }
      });
    });
    const parsed = JSON.parse(first) as { type?: unknown; words?: unknown };
    assert.equal(parsed.type, 'words', 'the first line the companion writes is not its words');
    assert.ok(
      typeof parsed.words === 'object' && parsed.words !== null && Object.keys(parsed.words).length > 0,
      'the words message carries no words',
    );
  } finally {
    child.kill('SIGKILL');
  }
});

