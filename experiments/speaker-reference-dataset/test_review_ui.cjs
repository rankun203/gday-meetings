const {test}=require('node:test');
const assert=require('node:assert/strict');
const vm=require('node:vm');
const fs=require('node:fs');
const path=require('node:path');
function model(){
 const elements=new Map();
 const context=vm.createContext({structuredClone,URLSearchParams,location:{search:''},document:{getElementById(id){if(!elements.has(id))elements.set(id,{value:'',checked:false});return elements.get(id);}}});
 const source=fs.readFileSync(path.join(__dirname,'review.js'),'utf8').split("$('timeline-zoom').onchange=")[0];
 vm.runInContext(source,context);return expression=>vm.runInContext(expression,context);
}
const base={recording:'recording-1',start:30,end:60,segments:[{start:30,end:60,speaker:'Voice 1',text:'Example speech',kind:'speech'}]};
test('verified labels require all speech and gaps accounted for',()=>{
 const run=model();assert.equal(run(`annotationValid(${JSON.stringify(base)},true)`),'');
 const gap=structuredClone(base);gap.segments[0].start=35;assert.match(run(`annotationValid(${JSON.stringify(gap)},true)`),/gap/);
 const unresolved=structuredClone(base);unresolved.segments[0].speaker='';assert.match(run(`annotationValid(${JSON.stringify(unresolved)},true)`),/speaker/);
});
test('overlap allows different voices but rejects contradictory silence and duplicates',()=>{
 const run=model(),a=structuredClone(base);a.segments.push({...a.segments[0],speaker:'Voice 2'});assert.equal(run(`annotationValid(${JSON.stringify(a)},true)`),'');
 a.segments[1].kind='non_speech';assert.match(run(`annotationValid(${JSON.stringify(a)},true)`),/Overlapping/);
 a.segments[1]={...a.segments[0]};assert.match(run(`annotationValid(${JSON.stringify(a)},true)`),/Overlapping/);
});
test('fractional final boundaries remain exact and tiny gaps remain unverified',()=>{
 const run=model(),a={...structuredClone(base),end:60.123456};a.segments[0].end=a.end;
 assert.equal(run(`annotationValid(${JSON.stringify(a)},true)`),'');a.segments[0].end=60.123;
 assert.match(run(`annotationValid(${JSON.stringify(a)},true)`),/gap/);
 a.segments[0].end=60.124;assert.match(run(`annotationValid(${JSON.stringify(a)},true)`),/inside/);
});
test('clipped source text requires a separate check before verification',()=>{
 const run=model(),a=structuredClone(base);a.segments[0].clipped=true;
 assert.match(run(`annotationValid(${JSON.stringify(a)},true)`),/clipped/);
 assert.equal(run(`annotationValid(${JSON.stringify(a)},false)`),'');
});
test('starter queue reserves controls and spreads conflicts across recordings',()=>{
 const run=model();run(`data={recordings:Array.from({length:18},(_,i)=>({id:'recording-'+(i+1)}))}`);
 const result=run(`JSON.stringify(starter(data.recordings.flatMap((recording,i)=>[{id:recording.id+':0',recording,kind:'disagreement',speaker_disagree_sec:8,both_single_label_sec:25},{id:recording.id+':1',recording,kind:'disagreement',speaker_disagree_sec:0,unassigned_sec:8},{id:recording.id+':2',recording,kind:'disagreement',speaker_disagree_sec:0,both_single_label_sec:28}])))`);
 const cases=JSON.parse(result);assert.equal(cases.length,20);assert.equal(new Set(cases.map(c=>c.id)).size,20);assert.equal(new Set(cases.slice(0,12).map(c=>c.recording.id)).size,12);assert.equal(cases.slice(17).filter(c=>c.both_single_label_sec===28).length,3);
});
test('continuous end time is bounded by the recording rather than bookmarks',()=>{
 const run=model(),a={...structuredClone(base),start:0,end:30,segments:[{start:29,end:30}]};
 const r={id:'recording-1',duration:65,cases:[{end:30},{end:60},{end:65}]};
 const plan=(time,annotations={})=>JSON.parse(run(`JSON.stringify(endTimePlan(${JSON.stringify(a)},0,${time},${JSON.stringify(r)},${JSON.stringify(annotations)},'recording-1:0'))`));
 assert.deepEqual(plan(31.546),{end:65,time:31.546});
 assert.equal(plan(28).error.includes('after'),true);
 assert.equal(plan(66).error.includes('within'),true);
 assert.equal(plan(31.546,{'recording-1:1':{recording:'recording-1',start:30,end:60}}).time,31.546);
});
test('Space captures playback from timeline/buttons, respects typing and ignores repeats',()=>{
 let callback,clicks=0;const doc={addEventListener(name,fn,capture){assert.equal(capture,true);callback=fn;},querySelector(){return null;}};
 const code=fs.readFileSync(path.join(__dirname,'review.js'),'utf8').split('// Capture Space')[1];
 vm.runInNewContext('// Capture Space'+code,{document:doc,current:{},toggleFocusedPlayback(){clicks++;}});
 const event=(typing=false,repeat=false)=>({code:'Space',repeat,target:{closest(){return typing;}},preventDefault(){this.prevented=true;},stopImmediatePropagation(){this.stopped=true;}});
 const first=event();callback(first);assert.equal(clicks,1);assert.equal(first.prevented,true);assert.equal(first.stopped,true);
 callback(event(false,true));assert.equal(clicks,1);const typing=event(true);callback(typing);assert.equal(clicks,1);assert.equal(typing.prevented,undefined);
});
test('recording migration orders labels, retains recovery and verified ranges without mutation',()=>{
 const run=model();run(`state={annotations:{later:{recording:'recording-1',start:30,end:60,status:'draft',notes:'later',segments:[{start:30,end:60}]},early:{recording:'recording-1',start:0,end:30,status:'verified',notes:'earlier',segments:[{start:0,end:30}]}}}`);
 const draft=JSON.parse(run(`JSON.stringify(recordingDraft({id:'recording-1',duration:90}))`));
 assert.deepEqual(draft.segments.map(s=>s.start),[0,30]);assert.equal(draft.legacy_backup.length,2);assert.deepEqual(draft.verified_ranges,[[0,30]]);assert.equal(run('Object.keys(state.annotations).length'),2);
});
test('continuous verification merges repeats and marks covered bookmarks',()=>{
 const run=model();run(`state={annotations:{'recording-1:timeline':{recording:'recording-1',status:'draft',verified_ranges:[[0,30],[10,40],[0,30]]}}}`);
 assert.equal(run(`JSON.stringify(verifiedRanges({id:'recording-1'}))`),'[[0,40]]');
 assert.equal(run(`caseVerified({recording:{id:'recording-1'},start:0,end:30})`),true);
 assert.equal(run(`caseVerified({recording:{id:'recording-1'},start:30,end:60})`),false);
});
test('marker filtering preserves selected recording even when it has no matches',()=>{
 const run=model();run(`data={recordings:[{id:'a',cases:[{id:'a:0',start:0,end:30}]},{id:'b',cases:[{id:'b:0',start:0,end:30}]}]};state={judgments:{'a:0':{}},annotations:{}};let selected;selectCase=c=>{selected=c;current={recording:c.recording}};$('queue').value='reviewed';refreshQueue(null,'b');`);
 assert.equal(run('selected.recording.id'),'b');assert.equal(run('queue.length'),0);assert.equal(run('data.recordings.length'),2);
 run(`$('queue').value='all';refreshQueue();`);assert.equal(run('selected.recording.id'),'b');assert.equal(run('queue.length'),1);
 run(`refreshQueue('a:0','a')`);assert.equal(run('selected.recording.id'),'a');
});
test('speaker display names remain recording scoped and resolve to stable IDs',()=>{
 const run=model();run(`state={annotations:{'r:timeline':{speaker_names:{voice1:'Alex'},segments:[]}}};current={id:'r:timeline',recording:{id:'r',providers:{a:[{speaker:'voice1'},{speaker:'voice2'}],b:[]}}}`);
 assert.equal(run(`shortSpeaker('voice1')`),'Alex');assert.equal(run(`resolveSpeaker(' Alex ')`),'voice1');assert.equal(run(`resolveSpeaker('New Voice')`),'New Voice');
 run(`current={id:'other:timeline',recording:{id:'other',providers:{a:[],b:[]}}}`);assert.equal(run(`shortSpeaker('voice1')`),'voice1');
});
test('naming targets the current assignment and ambiguous aliases never create identities',()=>{
 const run=model();run(`let assigned='a',named;nameSpeaker=id=>named=id;let field={};namingAction(field,()=>assigned);assigned='b';field.ondblclick({preventDefault(){},stopPropagation(){}});`);assert.equal(run('named'),'b');
 run(`state={annotations:{'r:timeline':{speaker_names:{a:'Alex',b:'Alex',custom:'Casey'},segments:[]}}};current={id:'r:timeline',recording:{id:'r',providers:{a:[],b:[]}}}`);
 assert.equal(run(`resolveSpeaker('Alex')`),null);assert.equal(run(`resolveSpeaker('Casey')`),'custom');
});
test('reset name rejects collision before changing state',()=>{
 const run=model();run(`state={annotations:{'r:timeline':{speaker_names:{'recording-1-speaker-1':'Alex',b:'Speaker 1'},segments:[]}}};current={id:'r:timeline',recording:{id:'r',providers:{a:[],b:[]}}};namingSpeaker={id:'recording-1-speaker-1',recording:'r'};applySpeakerName(true);`);
 assert.match(run(`$('speaker-name-error').textContent`),/another speaker/);assert.equal(run(`state.annotations['r:timeline'].speaker_names['recording-1-speaker-1']`),'Alex');
});
test('naming commits pending speaker input before choosing rename target',()=>{
 const run=model();run(`state={annotations:{'r:timeline':{speaker_names:{a:'Alex',b:'Blair'},segments:[{speaker:'a'}]}}};current={id:'r:timeline',recording:{id:'r',providers:{a:[],b:[]}}};edit=fn=>fn(state.annotations[current.id]);let field={value:'Blair'},named;nameSpeaker=id=>named=id;namingAction(field,()=>commitSpeakerField(0,field));field.onkeydown({key:'F2',preventDefault(){},stopPropagation(){}});`);
 assert.equal(run('named'),'b');assert.equal(run(`state.annotations[current.id].segments[0].speaker`),'b');
});
test('middle labels preserve both ends and whole graphemes',()=>{
 const run=model();assert.equal(run(`middleLabel('Leslie',100,s=>s.length)`),'Leslie');assert.equal(run(`middleLabel('Leslie',3,s=>s.length)`),'L…e');assert.equal(run(`middleLabel('Leslie',1,s=>s.length)`),'L…e');assert.equal(run(`middleLabel('ÁbcdeZ',3,s=>[...new Intl.Segmenter(undefined,{granularity:'grapheme'}).segment(s)].length)`),'Á…Z');
});

test('Final navigation skips silence, unclear ranges and duplicate overlapping starts',()=>{
 const run=model();run(`finalSpeechStarts=speechStarts([{kind:'non_speech',start:0,end:8},{kind:'speech',start:12.25,end:18},{kind:'unclear',start:19,end:21},{kind:'speech',start:8,end:12},{kind:'speech',start:12.25,end:16}],60)`);
 assert.equal(run('JSON.stringify(finalSpeechStarts)'),'[8,12.25]');
 assert.equal(run('speechTarget(finalSpeechStarts,0,1)'),8);
 assert.equal(run('speechTarget(finalSpeechStarts,8,1)'),12.25);
 assert.equal(run('speechTarget(finalSpeechStarts,12.25,-1)'),8);
 assert.equal(run('speechTarget(finalSpeechStarts,15,-1)'),12.25);
 assert.equal(run('speechTarget(finalSpeechStarts,12.25,1)'),null);
 assert.equal(run('speechTarget([],0,1)'),null);
});
test('Final navigation preserves playback, marker and offset while revealing destination',()=>{
 const run=model();run(`current={bookmarkId:'marker',recording:{duration:90,audio_offset:100}};finalSpeechStarts=[8,12.25];audio.currentTime=108;audio.readyState=1;audio.paused=false;tick=()=>{};updateURL=push=>{globalThis.pushed=push};$('timeline').querySelector=()=>({clientWidth:900});for(const id of ['provider-a','provider-b','segments'])$(id).querySelectorAll=()=>[];move(1)`);
 assert.equal(run('audio.currentTime'),112.25);assert.equal(run('audio.paused'),false);assert.equal(run('current.bookmarkId'),'marker');assert.equal(run('playbackEnd'),90);assert.equal(run('pushed'),true);
 run('audio.paused=true;audio.readyState=0;move(-1)');assert.equal(run('pendingSeek'),108);assert.equal(run('position()'),8);assert.equal(run('audio.paused'),true);
});


test('Space plays the focused segment from its start, pauses active audio and otherwise resumes',()=>{
 const run=model();run(`current={};audio.paused=true;globalThis.calls=[];play=(...range)=>calls.push(range);$('play').click=()=>calls.push('resume');audio.pause=()=>calls.push('pause');globalThis.target={closest:()=>({dataset:{start:'12.25',end:'18.5'}})};toggleFocusedPlayback(target)`);
 assert.equal(run('JSON.stringify(calls)'), '[[12.25,18.5]]');
 run('audio.paused=false;toggleFocusedPlayback(target)');assert.equal(run('calls.at(-1)'), 'pause');
 run('audio.paused=true;toggleFocusedPlayback({closest:()=>null})');assert.equal(run('calls.at(-1)'), 'resume');
});

test('shared selection matches overlapping ranges across datasets and exact Final tiles',()=>{
 const run=model();const selected={side:'Final',index:2,start:10,end:15};
 const match=(start,end,side,index)=>run(`selectionMatches(${JSON.stringify(selected)},${start},${end},'${side}',${index})`);
 assert.equal(match(9,12,'A',0),true);assert.equal(match(12,18,'B',1),true);
 assert.equal(match(0,10,'A',0),false);assert.equal(match(15,20,'B',0),false);
 assert.equal(match(10,15,'Final',2),true);assert.equal(match(10,15,'Final',3),false);
 assert.equal(run(`selectionMatches({side:'A',start:9,end:18},10,15,'Final',2)`),true);
 assert.equal(run(`selectionMatches(null,10,15,'Final',2)`),false);
});

test('adding a segment uses exact selected bounds and requires a valid range',()=>{
 const run=model();assert.equal(run(`JSON.stringify(selectedSegment({start:14.125,end:15.875},600))`),' {"start":14.125,"end":15.875,"speaker":"","text":"","kind":"speech"}'.trim());
 for(const selection of [null,{start:10,end:10},{start:-1,end:2},{start:10,end:601}])assert.equal(run(`selectedSegment(${JSON.stringify(selection)},600)`),null);
});

test('Final playback reveals offscreen active cards and respects follow, pause and editing',()=>{
 const run=model();run(`globalThis.top=400;globalThis.highlight=false;globalThis.typing=false;globalThis.card={dataset:{start:'10',end:'20'},classList:{toggle(k,v){highlight=v}},getBoundingClientRect:()=>({top,bottom:top+100,height:100})};$('segments').querySelectorAll=()=>[card];$('segments').scrollTop=0;$('segments').getBoundingClientRect=()=>({top:100,bottom:300,height:200});$('segments').contains=()=>typing;document.activeElement={matches:()=>true};document.body={classList:{contains:()=>true}};$('follow').checked=true;audio.paused=false;followFinalPlayback(12)`);
 assert.equal(run('highlight'),true);assert.equal(run("$('segments').scrollTop"),292);
 run(`$('segments').scrollTop=0;top=120;followFinalPlayback(12)`);assert.equal(run("$('segments').scrollTop"),0);
 run('top=400;audio.paused=true;followFinalPlayback(12)');assert.equal(run("$('segments').scrollTop"),0);
 run("audio.paused=false;$('follow').checked=false;followFinalPlayback(12)");assert.equal(run("$('segments').scrollTop"),0);
 run("$('follow').checked=true;typing=true;followFinalPlayback(12)");assert.equal(run("$('segments').scrollTop"),0);
 run('typing=false;followFinalPlayback(21)');assert.equal(run('highlight'),false);assert.equal(run("$('segments').scrollTop"),0);
});

test('Finish Review checks the whole meeting and directs each issue to its interval',()=>{
 const run=model();const full={start:0,end:10,segments:[{start:0,end:10,kind:'speech',speaker:'voice-a',text:'Example',clipped:true}]};
 assert.equal(run(`completionIssue(${JSON.stringify(full)})`),null);
 const check=a=>JSON.parse(run(`JSON.stringify(completionIssue(${JSON.stringify(a)}))`));
 const missing=structuredClone(full);missing.segments[0].text='';assert.equal(check(missing).index,0);assert.match(check(missing).message,/words/);
 const gap=structuredClone(full);gap.segments[0].end=9.999;assert.equal(check(gap).start,9.999);assert.equal(check(gap).end,10);
 const overlap=structuredClone(full);overlap.segments.push({...overlap.segments[0],start:5});assert.match(check(overlap).message,/overlap/);
 overlap.segments[1].speaker='voice-b';assert.equal(check(overlap),null);
});
test('completion badge requires full recording coverage and clears after coverage invalidation',()=>{
 const run=model();run(`state={annotations:{a:{recording:'r',verified_ranges:[[0,10]]}}}`);
 assert.equal(run(`recordingComplete({id:'r',duration:10})`),true);
 run('state.annotations.a.verified_ranges=[[0,5]]');assert.equal(run(`recordingComplete({id:'r',duration:10})`),false);
});

test('Finish Review snaps small gaps and conflicting overlaps without merging real overlapping voices',()=>{
 const run=model();const snap=ss=>JSON.parse(run(`JSON.stringify(snapReviewBoundaries(${JSON.stringify(ss)},20))`));
 const speech=(start,end,speaker='a')=>({start,end,kind:'speech',speaker,text:'Example'});
 let result=snap([speech(.2,10.2),speech(10,19.8)]);assert.equal(result[0].start,0);assert.equal(result[0].end,10.1);assert.equal(result[1].start,10.1);assert.equal(result[1].end,20);
 result=snap([speech(0,10),speech(10.5,20,'b')]);assert.equal(result[0].end,10.25);assert.equal(result[1].start,10.25);
 const overlap=[speech(0,10.2),speech(10,20,'b')];assert.deepEqual(snap(overlap),overlap);
 const large=[speech(0,10),speech(10.6,20)];assert.deepEqual(snap(large),large);
 const nested=[speech(0,20),speech(10,10.2)];assert.deepEqual(snap(nested),nested);
 assert.deepEqual(snap(result),result);
});
