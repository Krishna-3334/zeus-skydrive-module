// SCRIPTED TEST PLANNER. NOT AI. It streams a fixed reply that echoes the instruction, so the app,
// protocol, streaming, pause/resume and stop paths can be exercised without any AI provider or API key.
// Opt-in only: SKYDRIVE_BRAIN_PLANNER=scripted (the macOS app labels it "Scripted test planner, not AI").
//   "[hold]"    in the instruction: keep running until cancelled (to test stop/pause mid-instruction)
//   "[propose]" in the instruction: propose one click (the Swift app decides: skip, confirm, execute or deny)
//   "[withdraw]" with "[propose]": take the proposal back after a moment (as a live model may), then finish
//   "[frame]"   in the instruction: report the newest screen frame the brain has received (size only)
export const SCRIPTED_PLANNER_NAME = 'scripted';

export async function scriptedPlanner(ctx) {
  ctx.status('planning');
  ctx.text('Scripted fixture reply to: ');
  ctx.text(ctx.instruction.text.slice(0, 80));
  if (ctx.instruction.text.includes('[hold]')) {
    await new Promise((_, rej) => ctx.signal.addEventListener('abort', () => rej(ctx.signal.reason)));
  }
  if (ctx.instruction.text.includes('[frame]')) {
    const f = ctx.latestFrame();
    return { summary: f ? `fixture saw frame ${f.meta.width}x${f.meta.height}` : 'fixture saw no frame' };
  }
  if (ctx.instruction.text.includes('[propose]')) {
    const c = new AbortController();
    if (ctx.instruction.text.includes('[withdraw]')) setTimeout(() => c.abort(), 400);
    let r;
    try { r = await ctx.propose('click', { x: 100, y: 200, target_label: 'Send' }, { signal: c.signal }); }
    catch (e) { if (e.code !== 'action_withdrawn') throw e; await new Promise((res) => setTimeout(res, 300)); return { summary: 'fixture withdrew the action' }; }
    return { summary: `fixture finished; client reported ${r.status}` };
  }
  return { summary: 'fixture finished' };
}
