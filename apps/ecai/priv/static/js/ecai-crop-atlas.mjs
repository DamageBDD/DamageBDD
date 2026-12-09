// Source-linked world atlas, curated 2026-12-09. Coordinates are authored
// schematic motifs, never surveyed land coordinates. No runtime third-party requests.
const UNESCO='https://whc.unesco.org/en/list/700';
const NASA='https://science.nasa.gov/earth/earth-observatory/nazca-lines-peru-5848/';
const NASCA_ART='https://www.nationalgeographic.com/history/article/nasca-lines';
export const ATLAS_DATE='2026-12-09';
export const ASTRONOMY='https://www.seti.org/research/seti-101/project-phoenix/arecibo/';
// Publicly documented 1974 message, binary transcription as published at
// https://en.wikipedia.org/wiki/Arecibo_message#Message_as_binary_string
// Cross-reference: OEIS A248747; dimensions and context: SETI and Icarus 26 (1975).
export const ARECIBO_BITS=`00000010101010000000000
00101000001010000000100
10001000100010010110010
10101010101010100100100
00000000000000000000000
00000000000011000000000
00000000001101000000000
00000000001101000000000
00000000010101000000000
00000000011111000000000
00000000000000000000000
11000011100011000011000
10000000000000110010000
11010001100011000011010
11111011111011111011111
00000000000000000000000
00010000000000000000010
00000000000000000000000
00001000000000000000001
11111000000000000011111
00000000000000000000000
11000011000011100011000
10000000100000000010000
11010000110001110011010
11111011111011111011111
00000000000000000000000
00010000001100000000010
00000000001100000000000
00001000001100000000001
11111000001100000011111
00000000001100000000000
00100000000100000000100
00010000001100000001000
00001100001100000010000
00000011000100001100000
00000000001100110000000
00000011000100001100000
00001100001100000010000
00010000001000000001000
00100000001100000000100
01000000001100000000100
01000000000100000001000
00100000001000000010000
00010000000000001100000
00001100000000110000000
00100011101011000000000
00100000001000000000000
00100000111110000000000
00100001011101001011011
00000010011100100111111
10111000011100000110111
00000000010100000111011
00100000010100000111111
00100000010100000110000
00100000110110000000000
00000000000000000000000
00111000001000000000000
00111010100010101010101
00111000000000101010100
00000000000000101000000
00000000111110000000000
00000011111111100000000
00001110000000111000000
00011000000000001100000
00110100000000010110000
01100110000000110011000
01000101000001010001000
01000100100010010001000
00000100010100010000000
00000100001000010000000
00000100000000010000000
00000001001010000000000
01111001111101001111000`.replace(/\s/g,'');
export const PI_DIGITS='3141592654';
export const POIRINO_GROUPS='01000101 01100001 01000101 01101110 01101011 01101001 00100000';
export const CRABWOOD_GROUP='10101010110'; // reported ambiguous 11-bit group only
export const BRAILLE_GROUPS='3456 1 24 12'; // conventional reconstruction, not a transcription
const make=(id,title,place,category,model,source,note,extra={})=>({id,title,place,category,model,source,note,status:category==='Archaeology'?'Archaeological motif / schematic':category==='Known encoding'?'Human-authored encoding / reference':category==='Reported codes'?'Reported interpretation / schematic':'Reported formation / schematic',date:null,...extra});
export const WORLD_CASES=[
 make('nasca-spiral','Nazca · desert spiral','Peru','Archaeology','spiral:3',NASA,'NASA satellite imagery documents a spiral and spider. Three turns and the pitch here are illustrative; no ancient cipher is claimed.',{era:'Ancient Nasca',study:'https://doi.org/10.1073/pnas.2407652121'}),
 make('nasca-trapezoid','Nazca · trapezoid and rays','Peru','Archaeology','trapezoid:3',UNESCO,'A schematic of the long straight lines and trapezoidal figures documented at Nasca and Palpa. Ray count and dimensions are invented for the experiment.',{era:'Ancient Nasca',study:'https://doi.org/10.1073/pnas.2407652121'}),
 make('nasca-hummingbird','Nazca · hummingbird','Peru','Archaeology','glyph:bird',NASCA_ART,'A stylized long-beaked bird silhouette testing line topology and branching. Not a survey trace.',{era:'Ancient Nasca',study:UNESCO}),
 make('nasca-monkey','Nazca · monkey','Peru','Archaeology','glyph:monkey',NASCA_ART,'Coiled tail, head and limbs are schematic. Compare a compound trajectory with a plain spiral; no cipher is asserted.',{era:'Ancient Nasca',study:UNESCO}),
 make('nasca-spider','Nazca · spider','Peru','Archaeology','glyph:spider',NASA,'An eight-limbed schematic inspired by the documented spider; not digitized from the NASA/Maxar photograph.',{era:'Ancient Nasca'}),
 make('pintados-rhombus','Pintados · stepped rhombus','Chile','Archaeology','rhombus:3','https://whc.unesco.org/en/tentativelists/6885/','UNESCO tentative-list description records stepped rhombuses among many motifs. This repeated lattice is illustrative.',{era:'Pre-Hispanic'}),
 make('acre-enclosures','Acre · connected enclosures','Brazil','Archaeology','enclosure:2','https://whc.unesco.org/en/tentativelists/5999','Ancient Amazonian square and circular enclosures linked by paths. Layout is a candidate motif, not an excavated site plan.',{era:'Pre-colonial'}),
 make('torgay-square','Ushtogay · 101 mounds','Kazakhstan','Archaeology','mounds:101','https://e-history.kz/en/e-resources/show/13156','Archaeological survey reports a square with diagonals and 101 mounds. The 18-per-side lattice plus central mound is a proposed arrangement, not measured positions.',{era:'Surveyed 2007–08'}),
 make('jordan-wheel','Wisad · desert wheel','Jordan','Archaeology','wheel:7','https://www.cambridge.org/core/journals/antiquity/article/abs/first-chronometric-results-for-works-of-the-old-men-late-prehistoric-wheels-near-wisad-pools-black-desert-jordan/E26D1FABBABAD9BC713C1A4DAD77F7D8','Prehistoric stone wheels have irregular internal sections. Seven regular spokes are an idealized baseline, not evidence of an actual seven-state code.',{era:'Late prehistoric'}),
 make('thar-spiral','Boha · spiral and serpent','India','Archaeology','serpent:4','https://doi.org/10.1016/j.ara.2021.100290','A 2021 study reports a large spiral alongside serpentine lines in Rajasthan. This candidate is not a measured trace; age and purpose are not assumed.',{era:'Reported 2021'}),
 make('marree-man','Marree Man · human figure','Australia','Other geoglyphs','glyph:human','https://science.nasa.gov/earth/earth-observatory/marree-man-146061/','NASA documents a 3.5 km human figure noticed in 1998. This simplified outline is only a shape-search experiment; creator and purpose are not established.',{era:'First reported 1998'}),
 make('swiss-double','Zürcher Weinland · double spiral','Switzerland','Recent crop reports','double:3','https://temporarytemples.co.uk/project/zurcher-weinland-2026','Archive reports a two-way spiral with hexagonal geometry. The pitch and curves here are illustrative; the farmer withheld exact location.',{date:'2026-06-23'}),
 make('journet-rings','Journet · partial rings','France','Recent crop reports','rings:3','https://temporarytemples.co.uk/project/crop-circles-2026-season-info','Reportedly made for an exhibition. Three partial rings here are a schematic control, not measurements.',{date:'2026-06-28',status:'Reported human-made / schematic'}),
 make('ipuacu-braid','Ipuaçu · braided circle','Brazil','Recent crop reports','braid:8','https://rco.com.br/noticias/curiosidade/ets-ou-alguem-criativo-novo-desenho-no-trigo-aparece-em-ipuacu','Local reporting describes a circle with a braided surrounding line. Eight waves are a chosen hypothesis, not a measured count.',{date:'2025-11-03'}),
 make('stonehenge-julia','Stonehenge · Julia-like spiral','UK','Historical crop reports','galaxy:1:24','https://cropdecoder.com/formation/1996-07-07-stonehenge-wiltshire/','Archive describes a spiral of 151 circles resembling a Julia set. The 24-circle approximation tests spiral composition, not exact fractal identity.',{date:'1996-07-07'}),
 make('milk-hill-galaxy','Milk Hill · galaxy spiral','UK','Historical crop reports','galaxy:6:12','https://temporarytemples.co.uk/crop-circles/2001-crop-circles','Photographic archive reports six arms and 409 circles. The 72-circle candidate is a reduced schematic, not the original 409-circle arrangement.',{date:'2001-08-12'}),
 make('barbury-pi','Barbury Castle · π interpretation','UK','Reported codes','pi:10','https://www.cropcirclearchives.co.uk/archives/2008/barbury/barbury2008a.html','Reported interpretation assigns angular spans in 36° units to rounded digits of pi. The geometry is reconstructed from that reading, not measured independently.',{date:'2008-06-01',decoder:'pi',status:'Reported mathematical reading / schematic'}),
 make('crabwood-disc','Crabwood · binary disc','UK','Reported codes','disc:5','https://www.vigay.com/cropcircles/articles/alienface.html','A field report describes ASCII-like spiral data and an ambiguous 11-bit group. The disc is schematic; the decoder preserves that published anomalous group rather than silently fixing it.',{date:'2002-08-15',decoder:'crabwood',study:'https://www.cropcirclearchives.co.uk/archives/2002/Crabwood/crabwood2002a.html'}),
 make('poirino-ascii','Poirino · seven ASCII rays','Italy','Reported codes','rays:7','https://www.cropcirclearchives.co.uk/archives/inter2011/italy/Poirino2011a.html','Archive contributor transcribed seven eight-bit groups. The rays are schematic; only the published groups are decoded. The attribution to a mythological being is unsupported.',{date:'2011-06-20',decoder:'poirino'}),
 make('chilbolton-grid','Chilbolton · Arecibo-like grid','UK','Reported codes','grid:reply','https://www.cropcirclearchives.co.uk/archives/2001/chilbolton2/chilbolton2001b.html','A field formation resembles the 1974 Arecibo message. The grid here contains artificial edits to the reference, NOT a Chilbolton transcription. It is not a verified extraterrestrial reply.',{date:'2001-08-19',decoder:'chilbolton',study:'https://www.wired.com/2002/08/crop-2/'}),
 make('chualar-braille','Chualar · Braille 192','USA','Known encoding','braille:192','https://www.fox13now.com/2014/01/06/crop-circle-no-it-wasnt-aliens-it-was-marketers','NVIDIA acknowledged a promotional crop circle. The reported 192 is reconstructed in conventional numeric Braille; the dot layout is not an aerial transcription.',{date:'2013-12-30',decoder:'braille',study:'https://www.boston.com/news/technology/2014/01/07/whats-new-at-2014-ces/'}),
 make('arecibo-reference','Arecibo · 1679-bit reference','Puerto Rico','Known encoding','grid:arecibo',ASTRONOMY,'Known human transmission: 1679 bits form a 23-column by 73-row raster. The reference is the published bit transcription, not recorded radio samples or a crop circle.',{date:'1974-11-16',decoder:'arecibo',study:'https://doi.org/10.1016/0019-1035%2875%2990116-5',dataSource:'https://en.wikipedia.org/wiki/Arecibo_message#Message_as_binary_string',status:'Published reference bits / known human origin'})
];
const TAU=2*Math.PI;
const polar=(r,a)=>[r*Math.cos(a),r*Math.sin(a)];
const arc=(r,x=0,y=0,a=0,b=TAU,n=80)=>Array.from({length:n+1},(_,i)=>[x+r*Math.cos(a+(b-a)*i/n),y+r*Math.sin(a+(b-a)*i/n)]);
const spiral=(turns,x=0,y=0,r0=.035,r1=.88,offset=0)=>Array.from({length:turns*100+1},(_,i)=>{const t=i/(turns*100),[u,v]=polar(r0+(r1-r0)*t,TAU*turns*t+offset);return [x+u,y+v];});
const polygon=p=>[...p,p[0]];
const square=(r,x=0,y=0)=>polygon([[-r+x,-r+y],[r+x,-r+y],[r+x,r+y],[-r+x,r+y]]);
const line=(...p)=>p;
export function moundCenters(){const a=[];for(let i=0;i<18;i++){const t=-.83+1.66*i/17;a.push([t,-.83],[t,.83]);if(i>0&&i<17)a.push([-.83,t],[.83,t],[t,t],[t,-t]);}return [...a,[0,0]];}
export function referenceBits(kind='arecibo'){if(kind==='arecibo')return ARECIBO_BITS;if(kind==='chilbolton')return Array.from(ARECIBO_BITS,(b,i)=>i>=46*23&&i<55*23&&i%7===0?(b==='1'?'0':'1'):b).join('');throw new Error('Unknown reference grid');}
function gridPaths(bits){const out=[],w=23,h=73,step=1.84/h;for(let y=0;y<h;y++){let start=-1;for(let x=0;x<=w;x++){const on=x<w&&bits[y*w+x]==='1';if(on&&start<0)start=x;if(!on&&start>=0){out.push([[(start-w/2)*step,(y-h/2+.5)*step],[(x-w/2)*step,(y-h/2+.5)*step]]);start=-1;}}}return out;}
export function atlasPaths(id){const [f,a,b]=id.split(':'),n=Number(a);switch(f){
 case 'spiral':return [spiral(n)];
 case 'double':return [spiral(n,0,0,.035,.88,0),spiral(n,0,0,.035,.88,Math.PI)];
 case 'trapezoid':return [polygon([[-.85,-.64],[.85,-.64],[.29,.72],[-.29,.72]]),...Array.from({length:n},(_,i)=>line([-.72+i*1.44/(n-1),-.94],[0,.91]))];
 case 'glyph':switch(a){
  case 'bird':return [polygon([[-.98,-.12],[-.28,-.16],[-.14,-.28],[-.1,-.88],[.04,-.94],[.17,-.34],[.31,-.18],[.81,-.53],[.89,-.39],[.54,.02],[.68,.15],[.93,.47],[.81,.57],[.4,.23],[.27,.66],[.16,.84],[.01,.68],[-.02,.24],[-.18,.12],[-.28,-.04],[-.98,-.08]])];
  case 'monkey':return [spiral(2,-.46,-.39,.018,.39),line([-.07,-.39],[.04,-.14],[.55,-.19],[.76,-.02],[.73,.21],[.54,.25],[.46,.07],[.15,.13],[-.03,.48],[-.28,.7],[-.39,.6],[-.19,.26],[-.02,-.1]),line([.15,.13],[.42,.52],[.72,.61],[.76,.74],[.49,.76],[.22,.53],[.06,.34])];
  case 'spider':return [arc(.17,0,-.15),arc(.27,0,.29),...Array.from({length:4},(_,i)=>[-1,1].map(s=>line([s*.14,-.2+i*.14],[s*(.43+i*.07),-.66+i*.34],[s*(.85+i*.015),-.84+i*.55]))).flat()];
  case 'human':return [polygon([[-.14,-.85],[.03,-.94],[.17,-.84],[.2,-.65],[.08,-.54],[.17,-.33],[.65,-.44],[.9,-.23],[.73,-.12],[.38,-.1],[.14,.12],[.26,.38],[.56,.88],[.39,.95],[.03,.52],[-.27,.93],[-.45,.85],[-.13,.27],[-.27,-.12],[-.57,-.5],[-.45,-.6],[-.22,-.4],[-.15,-.57],[-.22,-.67]]),line([-.57,-.5],[-.8,-.86],[-.72,-.94])];
  default:throw new Error('Unknown glyph');}
 case 'rhombus':return Array.from({length:n},(_,j)=>{const r=.95*(j+1)/n,p=[];for(let i=0;i<4;i++)for(let k=0;k<5;k++){const v=k/5,xy=[r*(1-v),r*v];p.push([xy[0]*Math.cos(i*Math.PI/2)-xy[1]*Math.sin(i*Math.PI/2),xy[0]*Math.sin(i*Math.PI/2)+xy[1]*Math.cos(i*Math.PI/2)]);p.push([p.at(-1)[0]-r*.035*Math.cos(i*Math.PI/2),p.at(-1)[1]-r*.035*Math.sin(i*Math.PI/2)]);}return polygon(p);});
 case 'enclosure':return [square(.39,-.48,0),arc(.39,.48,0),line([-.09,0],[.09,0]),line([-.48,.39],[-.48,.76]),line([.48,-.39],[.48,-.76]),...(n===3?[arc(.22,.48,0)]:[])];
 case 'mounds':return moundCenters().map(([x,y])=>arc(.019,x,y,0,TAU,8));
 case 'wheel':return [arc(.89),...Array.from({length:n},(_,i)=>line([0,0],polar(.89,TAU*i/n)))];
 case 'serpent':return [spiral(n,-.42,-.04,.025,.47),Array.from({length:151},(_,i)=>[.46+.26*Math.sin(TAU*i/75),-.87+1.74*i/150])];
 case 'rings':return Array.from({length:n},(_,i)=>arc(.28+.6*i/(n-1),0,0,.45*i,TAU-.7+.25*i,100));
 case 'braid':return [arc(.65),...[-1,1].map(s=>Array.from({length:401},(_,i)=>{const t=TAU*i/400;return polar(.82+s*.085*Math.cos(n*t),t);} ))];
 case 'galaxy':{const count=Number(b);return Array.from({length:n},(_,j)=>Array.from({length:count},(_,i)=>{const t=(i+1)/count,[x,y]=polar(.1+.77*t,TAU*j/n+TAU*t*.8);return arc(.012+.049*(1-t),x,y,0,TAU,16);})).flat();}
 case 'pi':{let start=-Math.PI/2,r=.14;const out=[];for(const d of PI_DIGITS){const end=start+Number(d)*TAU/10;out.push(arc(r,0,0,start,end,Math.max(8,Number(d)*12)));out.push(line(polar(r,end),polar(r+.077,end)));r+=.077;start=end;}return [...out,arc(.1)];}
 case 'disc':return [spiral(n),arc(.94),...Array.from({length:60},(_,i)=>{const t=(i+1)/60,angle=TAU*n*t,r=.035+.845*t;return line(polar(r-.012,angle),polar(r+.027,angle));})];
 case 'rays':return [arc(.92),...POIRINO_GROUPS.split(' ').flatMap((bits,i)=>[line([0,0],polar(.87,TAU*i/7)),...Array.from(bits,(bit,j)=>bit==='1'?arc(.025,...polar(.16+j*.087,TAU*i/7),0,TAU,10):null).filter(Boolean)])];
 case 'braille':return [square(.88),...BRAILLE_GROUPS.split(' ').flatMap((cell,i)=>Array.from(cell,d=>{const j=Number(d)-1;return arc(.065,-.7+i*.42+(j>=3?.13:0),-.22+(j%3)*.22,0,TAU,24);} ))];
 case 'grid':return gridPaths(referenceBits(a==='reply'?'chilbolton':'arecibo'));
 default:throw new Error('Unknown atlas model '+id);
}}
export const ATLAS_CANDIDATES=[...new Set([...WORLD_CASES.map(c=>c.model),'spiral:2','spiral:4','spiral:5','double:2','double:4','trapezoid:2','trapezoid:5','rhombus:2','rhombus:4','enclosure:3','wheel:5','wheel:6','wheel:8','rings:2','rings:4','braid:6','braid:10','galaxy:3:12','galaxy:4:12','galaxy:6:8'])];
export function atlasLabel(id){const c=WORLD_CASES.find(c=>c.model===id);if(c)return c.title+' · motif';const [f,a,b]=id.split(':');return f==='galaxy'?`Spiral arms ${a} × ${b}`:`${f[0].toUpperCase()+f.slice(1)} · ${a}`;}
export const DECODERS={
 pi:{title:'Angular digits · reported π reading',mode:'pi',input:[...PI_DIGITS].map(d=>Number(d)*36).join(' '),note:'Spans are reconstructed from the reported rounded digits, not measured angles. 36° per digit; tolerance ±3°.'},
 crabwood:{title:'ASCII · ambiguous field-report group',mode:'ascii',input:CRABWOOD_GROUP,note:'Published ambiguous 11-bit group only. Strict 8-bit decoder refuses it; no modulo reduction or silent correction.'},
 poirino:{title:'ASCII · published seven groups',mode:'ascii',input:POIRINO_GROUPS,note:'Archive contributor transcription; decoding bytes is not proof of authorship or the contributor’s interpretation.'},
 braille:{title:'Numeric Braille · known human control',mode:'braille',input:BRAILLE_GROUPS,note:'Conventional numeric cells reconstructed from the reported 192, not read from the field image.'},
 arecibo:{title:'Binary raster · published reference',mode:'matrix',input:ARECIBO_BITS,note:'23 × 73 human-authored message. Binary transcription from Wikipedia, independently documented length and dimensions by SETI.'},
 chilbolton:{title:'Binary raster · synthetic differential control',mode:'matrix',input:referenceBits('chilbolton'),note:'Artificially edited Arecibo reference, not Chilbolton data. Paste a digitized bitstream to compare it with the reference.'}
};
export function factorPairs(n){if(!Number.isSafeInteger(n)||n<1||n>20000)throw new Error('Invalid bit length');const out=[];for(let i=1;i*i<=n;i++)if(n%i===0)out.push([i,n/i]);return out;}
export function decode(mode,input,width=23){if(typeof input!=='string'||input.length>30000)throw new Error('Input exceeds bounds');const tokens=input.trim().split(/\s+/).filter(Boolean);if(!tokens.length)throw new Error('Enter a transcription');
 if(mode==='pi'){const parts=tokens.map(t=>{if(!/^\d+(?:\.\d+)?$/.test(t))throw new Error('Angles must be nonnegative decimals separated by spaces');const a=Number(t),d=Math.round(a/36);return d<=9&&Math.abs(a-36*d)<=3?String(d):'?';});const text=parts.join(''),complete=!text.includes('?');return {text:parts[0]+'.'+parts.slice(1).join(''),complete,detail:`${parts.length} angular spans; ${complete&&text===PI_DIGITS?'matches reported rounded π digits': 'not an exact match to reference'}`};}
 if(mode==='ascii'){const groups=tokens.map(t=>/^[01]{8}$/.test(t)?parseInt(t,2):null);const text=groups.map(n=>n===null||n<32||n>126?'?':String.fromCharCode(n)).join('');const invalid=groups.filter(n=>n===null||n<32||n>126).length;return {text,complete:invalid===0,detail:`${tokens.length} groups · ${invalid} invalid or nonprintable · strict 8-bit printable ASCII`};}
 if(mode==='braille'){const digits={'1':'1','12':'2','14':'3','145':'4','15':'5','124':'6','1245':'7','125':'8','24':'9','245':'0'};const prefix=tokens[0]==='3456';const text=tokens.slice(1).map(t=>digits[t]??'?').join('');return {text:prefix?text:'?',complete:prefix&&text.length>0&&!text.includes('?'),detail:'Requires numeric indicator dots 3456 and conventional digit cells.'};}
 if(mode==='matrix'){const bits=input.replace(/\s/g,'');if(!/^[01]+$/.test(bits)||bits.length>20000)throw new Error('Use 1–20000 binary digits only');const pairs=factorPairs(bits.length);if(!Number.isInteger(width)||width<1||width>bits.length||bits.length%width)throw new Error('Columns must divide the bit length');const diff=bits.length===ARECIBO_BITS.length?[...bits].filter((v,i)=>v!==ARECIBO_BITS[i]).length:null;return {text:`${width} × ${bits.length/width}`,complete:true,detail:`${bits.length} bits · factors ${pairs.map(p=>p.join(' × ')).join('; ')}${diff===null?'':` · ${diff} differing bits vs published Arecibo reference`}`,bits,width,height:bits.length/width,diff};}
 throw new Error('Unknown decoder');}
