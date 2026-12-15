// TEST FIXTURE: the real brain runner (src/brain/run.js) with the SCRIPTED planner. Not AI.
// Used by the Swift integration tests (via BrainSupervisor) and test/brain.lifecycle.test.js.
// Same secret/lock/ready-line behaviour as src/brain/main.js.
import { runBrain } from '../../src/brain/run.js';
import { scriptedPlanner, SCRIPTED_PLANNER_NAME } from '../../src/brain/planners/scripted.js';

process.exitCode = await runBrain({ planner: scriptedPlanner, plannerName: SCRIPTED_PLANNER_NAME });
process.exit();
