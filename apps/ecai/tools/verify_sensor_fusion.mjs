#!/usr/bin/env node
import {readFile,stat} from 'node:fs/promises';
import {replayNavigation} from '../priv/static/js/ecai-sensor-navigation-model.js';
try {
  if(process.argv.length!==3)throw new Error('Usage: node apps/ecai/tools/verify_sensor_fusion.mjs EVIDENCE.json');
  const path=process.argv[2];if((await stat(path)).size>2*1024*1024)throw new Error('Evidence exceeds 2 MB');
  const receipt=JSON.parse(await readFile(path,'utf8'));
  const checked=await replayNavigation(receipt);
  console.log(JSON.stringify({verified:checked.ok,frame:receipt.fusion.frame.tick,sha256:receipt.sha256,hash_matches:checked.hashMatches,fusion_matches:checked.fusionMatches,route_matches:checked.routeMatches,route_constraints:checked.outcomeValid,navigation_state:checked.route.status},null,2));
  if(!checked.ok)process.exitCode=1;
} catch(error) {console.error(error.message);process.exitCode=1;}
