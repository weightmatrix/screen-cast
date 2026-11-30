'use strict';
const fs = require('node:fs'), vm = require('node:vm'), assert = require('node:assert/strict');
const source = fs.readFileSync('Server/Web/receiver.js', 'utf8');
let now = 0, attempts = 0, blocked = true;
const video = {
  paused: true, srcObject: {}, muted: false, volume: 0.7,
  play() {
    attempts++;
    if (blocked) return Promise.reject({name: 'NotAllowedError'});
    this.paused = false;
    return Promise.resolve();
  }
};
const button = {hidden: true};
const track = {readyState: 'live'};
const session = {picture: true, connected: true, pc: {connectionState: 'connected'},
  stream: {getVideoTracks: () => [track]}};
const sandbox = {
  current: session, $: id => id === 'video' ? video : button,
  document: {visibilityState: 'visible'}, performance: {now: () => now},
  mediaStatus: s => sandbox.updateResumeButton(s)
};
for (const [start, end] of [['  function viewingDiagnosis', '  function mediaDescription'], ['  function playVideo', '  async function sampleMedia']]) {
  vm.runInNewContext(source.slice(source.indexOf(start), source.indexOf(end)), sandbox);
}
const tick = () => new Promise(setImmediate);
(async () => {
  sandbox.document.visibilityState = 'hidden';
  sandbox.resumeWatching();
  assert.equal(attempts, 0);
  sandbox.document.visibilityState = 'visible';
  sandbox.resumeWatching();
  sandbox.resumeWatching();
  await tick();
  assert.equal(attempts, 1);
  assert.equal(button.hidden, false);
  assert.match(sandbox.viewingDiagnosis(session), /需要点击/);
  sandbox.resumeWatching();
  assert.equal(attempts, 1);

  blocked = false;
  sandbox.playVideo(session, true);
  await tick();
  assert.equal(attempts, 2);
  assert.equal(button.hidden, true);
  assert.equal(video.muted, false);
  assert.equal(video.volume, 0.7);

  function sample(bytes, decoded, presented, received = bytes, lost = 0, id = 'video') {
    now += 2000;
    sandbox.assessVideo(session, {id, bytesReceived: bytes, framesDecoded: decoded, packetsReceived: received, packetsLost: lost}, presented);
    return sandbox.viewingDiagnosis(session);
  }
  assert.match(sample(0, 0, 0), /暂无法判断/);
  assert.match(sample(10, 2, 2), /正在更新/);
  assert.match(sample(20, 4, 4, 20, 3), /网络波动/);
  assert.match(sample(20, 4, 4, 20, 3), /静止画面/);
  assert.match(sample(30, 4, 4, 30, 3), /暂无法判断/);
  assert.match(sample(40, 4, 4, 40, 3), /解码暂未推进/);
  assert.match(sample(50, 6, 4, 50, 3), /画面暂未更新/);
  assert.match(sample(60, 8, 8, 60, 3), /正在更新/);
  assert.match(sample(1, 1, 1, 1, 0, 'replacement'), /暂无法判断/);
  session.pc.connectionState = 'disconnected';
  video.paused = true;
  sandbox.resumeWatching();
  assert.equal(attempts, 2);
  assert.match(sandbox.viewingDiagnosis(session), /连接已中断/);
  console.log('PASS bounded foreground recovery, click fallback, sound preferences, recent video diagnosis and ICE interruption');
})().catch(error => {console.error(error);process.exitCode = 1;});
