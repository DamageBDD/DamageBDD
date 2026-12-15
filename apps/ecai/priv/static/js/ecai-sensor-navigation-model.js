import {canonical,digest,replayReceipt} from './ecai-sensor-fusion-model.js';

export const GRID = Object.freeze({width:32,height:20,cellCm:200});
export const START = Object.freeze({x:500,y:3300});
export const GOAL = Object.freeze({col:29,row:3});
export const NAV_POLICY = Object.freeze({maxSlopePct:35,maxRoughness:85,clearanceCells:1,objective:'balanced'});
export const TERRAIN_MODES = Object.freeze({
  normal:{name:'Mixed terrain',description:'A known synthetic elevation map with gravel, a ridge, water and fixed obstacles.'},
  rockfall:{name:'Rockfall',description:'A new rock barrier closes the southern passage. Replan from the current fused pose.'},
  flood:{name:'Flooded crossing',description:'The southern crossing floods. Water cells and their clearance margin are impassable.'},
  blocked:{name:'No safe corridor',description:'A barrier spans the map. The planner must report no route, without inventing a crossing.'},
});
export function makeTerrain(mode='normal') {
  if (!TERRAIN_MODES[mode]) throw new Error('Unknown terrain mode');
  const cells=[];
  for (let row=0;row<GRID.height;row++) for (let col=0;col<GRID.width;col++) {
    const ridge=Math.max(0,4-Math.abs(col-16))*Math.max(0,8-Math.abs(row-7))*19;
    const gravel=col>=6&&col<=12&&row>=5&&row<=15;
    const water=col>=21&&col<=24&&row>=7&&row<=11;
    const rock=(col>=8&&col<=10&&row>=8&&row<=10)||(col>=17&&col<=18&&row>=14&&row<=16);
    const hazard=(mode==='rockfall'&&col===15&&row>=12)||(mode==='flood'&&col>=21&&col<=24&&row>=12&&row<=18)||(mode==='blocked'&&col===16);
    cells.push({col,row,elevationCm:ridge,roughness:gravel?68:ridge>0?34:8,blocked:water||rock||hazard,kind:water||mode==='flood'&&hazard?'water':rock||hazard?'rock':gravel?'gravel':ridge>0?'ridge':'clear'});
  }
  return {schema:'ecai-terrain-grid-v1',mode,...GRID,cells};
}
export const cellAt=(terrain,col,row)=>col>=0&&row>=0&&col<terrain.width&&row<terrain.height?terrain.cells[row*terrain.width+col]:null;
export const poseCell=(pose)=>pose?{col:Math.floor(pose.x/GRID.cellCm),row:Math.floor(pose.y/GRID.cellCm)}:null;
export const center=c=>({x:c.col*GRID.cellCm+GRID.cellCm/2,y:c.row*GRID.cellCm+GRID.cellCm/2});
export function validateTerrain(terrain) {
  if (terrain?.schema!=='ecai-terrain-grid-v1'||terrain.width!==32||terrain.height!==20||terrain.cellCm!==200||!Array.isArray(terrain.cells)||terrain.cells.length!==640) throw new Error('Invalid terrain grid');
  for (const [i,c] of terrain.cells.entries()) if (c.col!==i%32||c.row!==Math.floor(i/32)||!Number.isSafeInteger(c.elevationCm)||c.elevationCm<0||c.elevationCm>10000||!Number.isSafeInteger(c.roughness)||c.roughness<0||c.roughness>100||typeof c.blocked!=='boolean') throw new Error('Invalid terrain cell');
}
export function validateNavPolicy(policy) {
  if (!Number.isSafeInteger(policy.maxSlopePct)||policy.maxSlopePct<5||policy.maxSlopePct>70||!Number.isSafeInteger(policy.maxRoughness)||policy.maxRoughness<20||policy.maxRoughness>100||![0,1].includes(policy.clearanceCells)||!['balanced','smooth','shortest'].includes(policy.objective)) throw new Error('Invalid navigation policy');
}
export function traversable(terrain,col,row,policy=NAV_POLICY) {
  const c=cellAt(terrain,col,row);
  if (!c||c.blocked||c.roughness>policy.maxRoughness) return false;
  for (let dy=-policy.clearanceCells;dy<=policy.clearanceCells;dy++) for(let dx=-policy.clearanceCells;dx<=policy.clearanceCells;dx++) {
    const n=cellAt(terrain,col+dx,row+dy);
    if (!n||n.blocked) return false;
  }
  return true;
}
export function edgeCost(terrain,a,b,policy=NAV_POLICY) {
  if (Math.abs(a.col-b.col)+Math.abs(a.row-b.row)!==1||!traversable(terrain,b.col,b.row,policy)||!traversable(terrain,a.col,a.row,policy)) return null;
  const ac=cellAt(terrain,a.col,a.row),bc=cellAt(terrain,b.col,b.row),delta=Math.abs(ac.elevationCm-bc.elevationCm);
  if (delta*100>policy.maxSlopePct*terrain.cellCm) return null;
  return policy.objective==='shortest'?100:100+bc.roughness*(policy.objective==='smooth'?5:2)+Math.max(0,bc.elevationCm-ac.elevationCm);
}
export function planRoute(terrain,position,goal=GOAL,policy=NAV_POLICY) {
  validateTerrain(terrain);validateNavPolicy(policy);
  const start=poseCell(position);
  const empty=status=>({status,start,goal:{...goal},path:[],cost:0,distanceCm:0,expanded:0});
  if (!position) return empty('no_pose');
  if (![goal.col,goal.row].every(Number.isSafeInteger)||!traversable(terrain,goal.col,goal.row,policy)) return empty('goal_blocked');
  if (!traversable(terrain,start.col,start.row,policy)) return empty('pose_blocked');
  const id=c=>c.row*terrain.width+c.col,startId=id(start),goalId=id(goal),size=terrain.cells.length;
  const costs=Array(size).fill(Infinity),prev=Array(size).fill(-1),closed=new Set(),open=new Set([startId]);
  costs[startId]=0;let expanded=0;
  while (open.size) {
    // Dijkstra with row-major tie breaking. Bounded to one visit per grid cell.
    let best=-1;
    for (const i of open) if (best<0||costs[i]<costs[best]||costs[i]===costs[best]&&i<best) best=i;
    open.delete(best);closed.add(best);expanded++;
    if (best===goalId) {
      const path=[];for(let at=best;at!==-1;at=prev[at])path.push({col:at%terrain.width,row:Math.floor(at/terrain.width)});path.reverse();
      return {status:path.length===1?'arrived':'planned',start,goal:{...goal},path,cost:costs[best],distanceCm:(path.length-1)*terrain.cellCm,expanded};
    }
    const a={col:best%terrain.width,row:Math.floor(best/terrain.width)};
    for (const [dx,dy] of [[0,-1],[-1,0],[1,0],[0,1]]) {
      const b={col:a.col+dx,row:a.row+dy},cost=edgeCost(terrain,a,b,policy);if(cost===null)continue;
      const index=id(b);if(closed.has(index))continue;
      if (costs[best]+cost<costs[index]) {costs[index]=costs[best]+cost;prev[index]=best;open.add(index);}
    }
  }
  return {...empty('no_route'),expanded};
}
// Independent structural check, separate from the search and its predecessor map.
export function checkRoute(terrain,route,position,goal,policy=NAV_POLICY) {
  if (!['planned','arrived'].includes(route.status)) return {ok:false,reason:route.status};
  const p=route.path,start=poseCell(position);
  if (!start||!Array.isArray(p)||!p.length||p.length>terrain.cells.length||canonical(p[0])!==canonical(start)||canonical(p.at(-1))!==canonical(goal)) return {ok:false,reason:'endpoints'};
  if (!p.every(c=>Number.isSafeInteger(c.col)&&Number.isSafeInteger(c.row)&&traversable(terrain,c.col,c.row,policy))) return {ok:false,reason:'clearance'};
  let total=0;
  for(let i=1;i<p.length;i++){const cost=edgeCost(terrain,p[i-1],p[i],policy);if(cost===null)return {ok:false,reason:'edge'};total+=cost;}
  if (total!==route.cost||(p.length-1)*terrain.cellCm!==route.distanceCm) return {ok:false,reason:'cost'};
  return {ok:true,reason:'valid'};
}
export function advanceRover(pose,route,terrain,policy=NAV_POLICY) {
  if (!['planned','arrived'].includes(route?.status)||!route.path.length) return {...pose};
  const here=poseCell(pose),targetCell=route.path.find(c=>c.col!==here.col||c.row!==here.row)||route.path.at(-1),target=center(targetCell);
  const dx=target.x-pose.x,dy=target.y-pose.y,distance=Math.hypot(dx,dy);
  if (distance<1) return {...pose};
  const ground=cellAt(terrain,here.col,here.row);
  const speed=ground?.roughness>50?28:50;
  const next={x:Math.round(pose.x+dx*Math.min(1,speed/distance)),y:Math.round(pose.y+dy*Math.min(1,speed/distance))},cell=poseCell(next);
  if (!traversable(terrain,cell.col,cell.row,policy)) return {...pose};
  if ((cell.col!==here.col||cell.row!==here.row)&&edgeCost(terrain,here,cell,policy)===null) return {...pose};
  return next;
}
export async function navigationReceipt(fusion,terrain,goal,policy,route) {
  const body={schema:'ecai-fusion-navigation-v1',fusion,terrain,goal:{...goal},navPolicy:{...policy},route};
  return {...body,sha256:await digest(body)};
}
export async function replayNavigation(receipt) {
  if (receipt.schema!=='ecai-fusion-navigation-v1') throw new Error('Unsupported evidence schema');
  const {sha256,...body}=receipt,hashMatches=await digest(body)===sha256;
  const fusion=await replayReceipt(receipt.fusion);
  const route=planRoute(receipt.terrain,fusion.result.position,receipt.goal,receipt.navPolicy);
  const routeMatches=canonical(route)===canonical(receipt.route);
  const structuralCheck=checkRoute(receipt.terrain,route,fusion.result.position,receipt.goal,receipt.navPolicy);
  const outcomeValid=route.path.length?structuralCheck.ok:!['planned','arrived'].includes(route.status);
  return {ok:hashMatches&&fusion.ok&&routeMatches&&outcomeValid,hashMatches,fusionMatches:fusion.ok,routeMatches,outcomeValid,route};
}
