// Entry point: `npm run brain` (manual, secret file) or spawned by the Swift app with `--secret-stdin`.
// SKYDRIVE_BRAIN_PLANNER selects the planner:
//   (unset)    none: instructions fail with `planner_not_configured`
//   scripted   scripted TEST planner (not AI)
//   vision     screenshot computer-use planner with a REAL provider; needs `--provider-stdin` (JSON line after the
//              secret: {"provider":"<id>","model":"...","api_key":"...","base_url"?,"assume_vision"?}; providers are
//              listed in providers/index.js). The key never touches argv, env or logs.
import { runBrain } from './run.js';
import { scriptedPlanner, SCRIPTED_PLANNER_NAME } from './planners/scripted.js';
import { visionPlanner, VISION_PLANNER_NAME } from './planners/vision.js';
import { createProvider } from './providers/index.js';

const mode = process.env.SKYDRIVE_BRAIN_PLANNER;
let options = {};
if (mode === SCRIPTED_PLANNER_NAME) options = { planner: scriptedPlanner, plannerName: SCRIPTED_PLANNER_NAME };
if (mode === VISION_PLANNER_NAME) {
  options = {
    makePlanner(cfg) {
      if (!cfg) throw new Error('vision planner needs a provider config on stdin');
      const provider = createProvider(cfg); // validates provider, key, endpoint and that the model reads images
      return { planner: visionPlanner(provider), plannerName: `vision:${provider.providerId}:${provider.model}` };
    },
  };
}
process.exitCode = await runBrain(options);
process.exit();
