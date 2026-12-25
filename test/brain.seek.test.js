import { test } from 'node:test';
import assert from 'node:assert/strict';
import { seekTime, seekProposal, verifySeek } from '../src/brain/planners/seek.js';
import { visionPlanner } from '../src/brain/planners/vision.js';

const frame = { meta: { frame_id: 'frame001', width: 1200, height: 800 }, receivedAt: 1 };
const video = { player: 'youtube', duration: '20:00', bar: { left: 100, right: 700, y: 750 },
  url: 'https://www.youtube.com/watch?v=abcdefghijk&t=15s&list=discard' };

test('absolute spoken timestamps exclude relative and compound requests', () => {
  for (const text of ['jump to 10 minutes', 'Jump to ten minutes.', 'go to 10:00', 'seek to 600 seconds on YouTube']) assert.equal(seekTime(text), 600);
  assert.equal(seekTime('skip to 1:02:03'), 3723);
  assert.equal(seekTime('jump to 2 minutes and 5 seconds'), 125);
  for (const text of ['jump forward 10 minutes', 'jump to 1:90', 'jump to 10 minutes then pause', 'go to youtube']) assert.equal(seekTime(text), null);
});

async function run(observations, status = 'executed') {
  const actions = [];
  const provider = { decide: async ({system}) => {
    assert.match(system, /timeline/);
    return observations.shift();
  } };
  const ctx = { instruction: { text: 'jump to 10 minutes' }, signal: new AbortController().signal,
    latestFrame: () => actions.length ? { ...frame, receivedAt: Date.now()+100, meta: { ...frame.meta, frame_id: 'frame002' } } : frame,
    status() {}, text() {}, async propose(type, params, options) { actions.push({type,params,options}); return {status}; } };
  await visionPlanner(provider, { settleMs: 0, minStepMs: 0 })(ctx);
  return actions;
}

test('seek prefers one proportional timeline click even if a URL is visible', async () => {
  assert.deepEqual(await run([video]), [{ type: 'click', params: { x: 480, y: 600, target_label: 'YouTube seek slider' }, options: {frameId:'frame001'} }]);
  assert.deepEqual((await run([video], 'denied')).map(a=>a.type), ['click']);
});

test('reveal hidden controls once, then use the new frame', async () => {
  const actions = await run([{ player: 'youtube', hover: {x:400,y:450} },video]);
  assert.deepEqual(actions.map(a=>a.type), ['move_pointer','click']);
  assert.equal(actions[1].options.frameId, 'frame002');
});

test('a visible link never authorizes opening a tab', async () => {
  const actions = await run([{...video,bar:null}]);
  assert.deepEqual(actions, []);
  assert.equal(seekProposal({...video,bar:null,url:'https://example.org/watch?v=abcdefghijk'},600,frame,false),null);
  assert.deepEqual(await run([{...video,duration:'9:59'}]),[]);
  assert.deepEqual(await run([{action:{type:'type_text',text:'bad'}}]),[]);
});

test('local playback commands bypass Codex and issue a single in-player click', async () => {
  const slider = {role:'AXSlider',label:'YouTube seek: 300.0/1200.0',x:600,y:500,w:1000,h:10};
  for (const [text,x] of [['rewind',342], ['rewind 30 seconds',325], ['jump to 10 minutes',600],
      ['rewind to 1:00',150], ['fast forward 12 seconds',360], ['rewind 6 minutes',100]]) {
    const actions = [];
    const ctx = { instruction:{text}, signal:new AbortController().signal, latestFrame:()=>frame,
      latestElements:()=>({frameId:'frame001', appName:'Google Chrome', receivedAt:Date.now(), elements:[slider]}),
      status(){}, text(){}, async propose(type,params) { actions.push([type,params.x]); return {status:'executed'}; } };
    await visionPlanner({ prepareDecision(){assert.fail('unexpected login')}, decide(){assert.fail('unexpected AI')} })(ctx);
    assert.deepEqual(actions,[['click',x]],text);
  }
});

test('visual rewind requires elapsed time and ignores URL actions', () => {
  assert.equal(seekProposal(video, {delta:-10}, frame,false), null);
  assert.equal(seekProposal({...video,current:'1:10'}, {delta:-10}, frame,false).seconds,60);
  assert.equal(seekProposal({action:{type:'open_url',url:video.url}}, {delta:-10}, frame,false), null);
});

test('seek verification needs a new slider sample and detaches after confirmation or pause', async () => {
  let observer;
  const ctx = {signal:new AbortController().signal,status(){},latestFrame:()=>frame,
    observe(o){observer=o;return ()=>{observer=null;}}};
  const action={frameId:'oldframe',seconds:600,duration:1200};
  const check=verifySeek(ctx,action);
  const sample = {receivedAt:Date.now()+1,frameId:'oldframe',elements:[{role:'AXSlider',label:'YouTube seek: 600.5/1200',x:400,y:400,w:650}]};
  observer.onElements(sample);
  assert.ok(observer);
  observer.onElements({...sample,frameId:'newframe'});
  assert.equal(await check,true);
  assert.equal(observer,null);
  const stopped=verifySeek(ctx,action);
  observer.onState('paused');
  assert.equal(await stopped,false);
  assert.equal(observer,null);
});
