'use strict';
const $ = id => document.getElementById(id);
const clone = value => structuredClone(value);
const fmt = seconds => `${Math.floor(Math.max(0,seconds)/60).toString().padStart(2,'0')}:${Math.floor(Math.max(0,seconds)%60).toString().padStart(2,'0')}`;
const round = x => Math.round(x*1000)/1000;
let recoveredDraft=null;
let rangeSelection=null;
let playbackStart=0;
let finalSpeechStarts=[];
const waveforms=new Map();
let data, state, current, queue=[], localKey, generation=0, savedGeneration=0, saveChain=Promise.resolve(), undo=[], busy=false, playbackEnd=null, boundRecording='', animation=null, pendingSeek=null, routeTimer, conflict=false;
const audio=$('audio');
const route=new URLSearchParams(location.search);
function node(tag,text,parent,cls){const n=document.createElement(tag);if(text!==null)n.textContent=text;if(cls)n.className=cls;if(parent)parent.append(n);return n;}
function button(text,parent,action,label){const n=node('button',text,parent);n.type='button';if(label)n.setAttribute('aria-label',label);n.onclick=action;return n;}
function error(message){$('error').hidden=!message;$('error').textContent=message;}
function status(message,dirty=false){$('save-status').textContent=message;$('save-status').classList.toggle('changed',dirty);}
function stash(){try{localStorage.setItem(localKey,JSON.stringify({revision:state.revision,generation,state}));}catch(e){error('Browser draft could not be stored. Save to disk or export your review before leaving.');}}
function checkpoint(){undo.push(clone({annotations:state.annotations,judgments:state.judgments}));if(undo.length>60)undo.shift();$('undo').disabled=false;}
function changed(){generation++;stash();status('Browser draft · not saved',true);updateProgress();}
function recordingDraft(recording){
 const existing=state.annotations[recording.id+':timeline'];if(existing)return existing;
 const legacy=Object.entries(state.annotations).filter(([id,a])=>a.recording===recording.id&&id!==recording.id+':timeline');
 return {recording:recording.id,start:0,end:recording.duration,status:'draft',notes:legacy.map(([,a])=>a.notes).filter(Boolean).join('\n'),segments:legacy.flatMap(([,a])=>clone(a.segments)).sort((a,b)=>a.start-b.start||a.end-b.end),verified_ranges:legacy.filter(([,a])=>a.status==='verified').map(([,a])=>[a.start,a.end]),legacy_backup:legacy.map(([id,annotation])=>({id,annotation:clone(annotation)}))};
}
function working(){if(!current)return null;if(!state.annotations[current.id]){const a=recordingDraft(current.recording);for(const [id,x] of Object.entries(state.annotations))if(x.recording===a.recording)delete state.annotations[id];state.annotations[current.id]=a;}return state.annotations[current.id];}
function edit(fn,rerender=true){if(!current)return;showRange(null);checkpoint();const a=working(),before=clone(a.segments);fn(a);a.status='draft';const oldSet=new Set(before.map(s=>JSON.stringify(s))),newSet=new Set(a.segments.map(s=>JSON.stringify(s)));const changes=[...before.filter(s=>!newSet.has(JSON.stringify(s))),...a.segments.filter(s=>!oldSet.has(JSON.stringify(s)))];a.verified_ranges=(a.verified_ranges||[]).filter(([lo,hi])=>!changes.some(s=>s.start<hi&&s.end>lo));changed();if(rerender)renderEditor();renderCases();renderTimeline();}
async function persist(){
 const run=async()=>{if(conflict)throw new Error('Another tab saved changes. Export your browser draft, then reload to load the saved version.');const snapshot=clone(state),version=generation;status('Saving…');
 const response=await fetch('/api/state',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({expected_revision:state.revision,state:{annotations:snapshot.annotations,judgments:snapshot.judgments}})});
 const result=await response.json();if(!response.ok){if(response.status===409)conflict=true;throw new Error(result.error||'Could not save review.');}
 state.revision=result.revision;savedGeneration=version;stash();status(generation===version?'Saved to disk':'New browser draft',generation!==version);error('');return result;};
 const task=saveChain.then(run,run);saveChain=task.catch(()=>{});try{return await task;}catch(e){status('Not saved',true);error(e.message);throw e;}
}
function annotationValid(a,verified=false){
 if(!a)return 'Copy a proposal or add segments to begin.';
 for(const s of a.segments){if(!Number.isFinite(s.start)||!Number.isFinite(s.end)||s.start<a.start||s.end>a.end||s.end<=s.start)return 'Each segment must have valid start/end times inside this recording.';if(verified&&s.clipped)return 'Check copied text at each clipped boundary before verifying.';if(verified&&(s.kind==='unclear'||s.kind==='speech'&&(!s.speaker.trim()||!s.text.trim())))return 'Resolve unclear audio and give each speech segment a speaker and text.';}
 if(verified){for(let i=0;i<a.segments.length;i++)for(let j=i+1;j<a.segments.length;j++){const x=a.segments[i],y=a.segments[j];if(Math.min(x.end,y.end)>Math.max(x.start,y.start)+1e-7&&(x.kind!=='speech'||y.kind!=='speech'||x.speaker===y.speaker))return 'Overlapping segments must describe different speaking voices.';}let end=a.start;for(const s of [...a.segments].sort((x,y)=>x.start-y.start)){if(s.start>end+1e-7)return `Unlabeled gap at ${fmt(end)}. Add speech or mark non-speech.`;end=Math.max(end,s.end);}if(end<a.end-1e-7)return `Unlabeled gap at ${fmt(end)}. Add speech or mark non-speech.`;}
 return '';
}
function seed(side){if(!current)return;edit(a=>{a.segments=ReviewRanges.apply(a.segments,0,a.end,'copy',{mode:'fill',segments:current.recording.providers[side]});});$('validation').textContent='Added missing source segments. Existing edits were kept.';document.body.classList.add('editing');$('toggle-editor').textContent='Hide Editor';updateURL();}
function selectedSegment(selection,duration){
 if(!selection||!Number.isFinite(selection.start)||!Number.isFinite(selection.end)||selection.start<0||selection.end>duration||selection.end<=selection.start)return null;
 return {start:selection.start,end:selection.end,speaker:'',text:'',kind:'speech'};
}
function addSelectedSegment(){
 if(!current)return;const segment=selectedSegment(rangeSelection,current.recording.duration);
 if(!segment){$('validation').textContent='Drag a range on the timeline, then choose + Segment.';return;}
 let index;edit(a=>{a.segments.push(segment);a.segments.sort((x,y)=>x.start-y.start||x.end-y.end);index=a.segments.indexOf(segment);});
 document.body.classList.add('editing');$('toggle-editor').textContent='Hide Editor';showRange({start:segment.start,end:segment.end,side:'Final',index});
 $('segments').children[index]?.querySelector('.speaker-fields input')?.focus({preventScroll:true});updateURL();
}
function fillGaps(){edit(a=>{let end=a.start;const gaps=[];for(const s of [...a.segments].sort((x,y)=>x.start-y.start)){if(s.start>end+1e-7)gaps.push({start:end,end:s.start,speaker:'',text:'',kind:'non_speech'});end=Math.max(end,s.end);}if(end<a.end-1e-7)gaps.push({start:end,end:a.end,speaker:'',text:'',kind:'non_speech'});a.segments.push(...gaps);a.segments.sort((x,y)=>x.start-y.start);});}
function mergedRanges(ranges){const result=[];for(const [lo,hi] of [...ranges].sort((a,b)=>a[0]-b[0])){if(result.length&&lo<=result.at(-1)[1])result.at(-1)[1]=Math.max(hi,result.at(-1)[1]);else result.push([lo,hi]);}return result;}
function verifiedRanges(recording){return mergedRanges(Object.values(state.annotations).filter(a=>a.recording===recording.id).flatMap(a=>a.verified_ranges||(a.status==='verified'?[[a.start,a.end]]:[])));}
function recordingComplete(recording){return verifiedRanges(recording).some(([start,end])=>start===0&&end===recording.duration);}
function snapReviewBoundaries(segments,duration,tolerance=.5){
 const result=segments.map(s=>({...s})).sort((a,b)=>a.start-b.start||a.end-b.end);
 if(!result.length)return result;
 const first=result[0];if(first.start>0&&first.start<=tolerance)first.start=0;
 let covered=first.end;
 for(let i=1;i<result.length;i++){
  const left=result[i-1],right=result[i],delta=right.start-left.end;
  const realOverlap=left.kind==='speech'&&right.kind==='speech'&&left.speaker.trim()!==right.speaker.trim();
  // Nested/overlapping third-party speech must not be shortened by adjacency repair.
  if(left.end>=covered&&delta!==0&&Math.abs(delta)<=tolerance&&(delta>0||!realOverlap)){
   const boundary=(left.end+right.start)/2;
   if(boundary>left.start&&boundary<right.end){left.end=boundary;right.start=boundary;}
  }
  covered=Math.max(covered,right.end);
 }
 const last=result.reduce((a,b)=>a.end>b.end?a:b);if(duration>last.end&&duration-last.end<=tolerance)last.end=duration;
 return result;
}
function completionIssue(a){
 for(const [index,s] of a.segments.entries()){
  let message='';
  if(!Number.isFinite(s.start)||!Number.isFinite(s.end)||s.start<0||s.end>a.end||s.end<=s.start)message='Correct this segment’s start and end times.';
  else if(s.kind==='unclear')message='Label this segment as speech or non-speech.';
  else if(s.kind==='speech'&&!s.speaker.trim())message='Choose a speaker for this segment.';
  else if(s.kind==='speech'&&!s.text.trim())message='Add the words spoken in this segment.';
  if(message)return {message,index,start:s.start,end:s.end};
 }
 for(let i=0;i<a.segments.length;i++)for(let j=i+1;j<a.segments.length;j++){const x=a.segments[i],y=a.segments[j];if(Math.min(x.end,y.end)>Math.max(x.start,y.start)&&(x.kind!=='speech'||y.kind!=='speech'||x.speaker.trim()===y.speaker.trim()))return {message:'Correct this overlap. Only different speaking voices can overlap.',index:i,start:x.start,end:x.end};}
 let end=0;for(const s of [...a.segments].sort((x,y)=>x.start-y.start)){if(s.start>end)return {message:'Label this gap as speech or non-speech.',start:end,end:s.start};end=Math.max(end,s.end);}
 if(end<a.end)return {message:'Label this gap as speech or non-speech.',start:end,end:a.end};
 return null;
}
async function finishReview(){
 if(!current||busy)return;audio.pause();const before=recordingDraft(current.recording),snapped=snapReviewBoundaries(before.segments,current.recording.duration);if(JSON.stringify(snapped)!==JSON.stringify(before.segments))edit(a=>a.segments=snapped);const a=recordingDraft(current.recording),issue=completionIssue(a);
 if(issue){document.body.classList.add('editing');$('toggle-editor').textContent='Hide Editor';showRange({start:issue.start,end:issue.end,side:'Final',...(issue.index===undefined?{}:{index:issue.index})});$('validation').textContent=issue.message+' '+fmt(issue.start)+'–'+fmt(issue.end);return;}
 checkpoint();const target=working();target.segments.forEach(s=>{if(s.clipped)s.clipped=false;});target.verified_ranges=[[0,current.recording.duration]];changed();renderEditor();renderCases();updateProgress();busy=true;$('verify').disabled=true;
 try{await persist();}catch{}finally{busy=false;$('verify').disabled=!current;}
}
function caseVerified(c){return verifiedRanges(c.recording).some(([lo,hi])=>lo<=c.start&&hi>=c.end);}
function allCases(){return data.recordings.flatMap(r=>r.cases.map(c=>({...c,recording:r})));}
function endTimePlan(a,index,time,recording){if(!Number.isFinite(time)||time<=a.segments[index].start||time>recording.duration)return {error:'Choose an end after the start and within the recording.'};return {end:recording.duration,time};}
function setSegmentEnd(index,time){const a=recordingDraft(current.recording),plan=endTimePlan(a,index,time,current.recording);if(plan.error){$('validation').textContent=plan.error;return;}edit(x=>{x.segments[index].end=time;if(x.segments[index].kind==='speech')x.segments[index].clipped=true;});}

function starter(cases){
 const chosen=[],used=new Set();
 function pick(pool,count){let i=0;while(count>0){let found=false;for(const r of data.recordings){const candidates=pool.filter(c=>c.recording.id===r.id&&!used.has(c.id));const c=candidates[i]||candidates[0];if(c&&count>0){chosen.push(c);used.add(c.id);count--;found=true;}}if(!found)break;i++;}}
 pick(cases.filter(c=>(c.speaker_disagree_sec||0)>=1).sort((a,b)=>(b.speaker_disagree_sec||0)-(a.speaker_disagree_sec||0)),12);
 pick(cases.filter(c=>c.kind==='provider_only'||(c.unassigned_sec||0)>=3||((c.coverage_diff_sec||0)>=3&&(c.speaker_disagree_sec||0)<1)),5);
 pick(cases.filter(c=>(c.both_single_label_sec||0)>=15&&(c.speaker_disagree_sec||0)<.1),3);
 pick(cases,20-chosen.length);return chosen;
}
function refreshQueue(preferred,recordingId,push=false){const all=allCases(),wanted=all.find(c=>c.id===preferred),rec=recordingId||wanted?.recording.id||current?.recording.id||data.recordings[0]?.id,mode=$('queue').value;let list=all;if(mode==='starter')list=starter(list);else if(mode==='disagreement')list=list.filter(c=>c.kind!=='agreement');else if(mode==='unverified')list=list.filter(c=>!caseVerified(c));else if(mode==='reviewed')list=list.filter(c=>state.judgments[c.id]);queue=list.filter(c=>c.recording.id===rec);selectCase(queue.find(c=>c.id===preferred)||queue[0]||all.find(c=>c.recording.id===rec),push);}


function renderCases(){const scroll=$('cases').scrollTop;$('cases').replaceChildren();for(const r of data.recordings){const active=current?.recording.id===r.id;const n=button('', $('cases'),()=>{if(!active)refreshQueue(null,r.id,true);});n.className='case'+(active?' active':'');n.setAttribute('aria-current',active?'true':'false');const title=node('strong',r.title,n);if(recordingComplete(r)){const check=node('span',' ✓',title,'completed-check');check.setAttribute('aria-label','Review complete');}const verified=verifiedRanges(r).reduce((sum,[lo,hi])=>sum+hi-lo,0);node('small',`${fmt(r.duration)} · ${fmt(verified)} reviewed`,n);}$('cases').scrollTop=scroll;const markers=$('review-marker');markers.replaceChildren();for(const c of queue.filter(c=>c.recording.id===current?.recording.id)){const o=node('option',`${fmt(c.start)}–${fmt(c.end)} · ${c.kind==='agreement'?'Agreement':'Review'}`,markers);o.value=c.id;}if(!queue.length){const o=node('option','No matching markers',markers);o.value='';}markers.value=queue.length?current?.bookmarkId||'':'';markers.disabled=!queue.length;}

function updateURL(push=false){if(!current)return;const p=new URLSearchParams();p.set('timeline',Math.round($('timeline').scrollLeft));p.set('zoom',$('timeline-zoom').value);p.set('case',current.bookmarkId);p.set('queue',$('queue').value);p.set('recording',current.recording.id);p.set('context',$('context').value);p.set('time',round(position())||0);p.set('speed',$('speed').value);p.set('follow',$('follow').checked?'1':'0');p.set('loop',$('loop').checked?'1':'0');p.set('advance',$('advance').checked?'1':'0');p.set('edit',document.body.classList.contains('editing')?'1':'0');p.set('sa',Math.round($('provider-a').scrollTop));p.set('sb',Math.round($('provider-b').scrollTop));p.set('list',Math.round($('cases').scrollTop));history[push?'pushState':'replaceState'](null,'','?'+p);}
function selectCase(c,push){rangeSelection=null;$('range-actions').hidden=true;audio.pause();playbackEnd=null;current=c?{...c,bookmarkId:c.id,id:c.recording.id+':timeline',markerStart:c.start,markerEnd:c.end,start:0,end:c.recording.duration}:null;renderCases();if(!c){$('case-title').textContent='No cases in this queue';$('timeline').replaceChildren();$('provider-a').replaceChildren();$('provider-b').replaceChildren();$('segments').replaceChildren();$('notes').value='';renderJudgment();for(const id of ['previous','next','copy-a','copy-b','add','silence','verify','play','save-draft','replay','notes'])$(id).disabled=true;return;}
 for(const id of ['copy-a','copy-b','add','silence','verify','play','save-draft','replay','notes'])$(id).disabled=false;
 const r=c.recording;if(boundRecording!==r.id){audio.src=r.audio_url;boundRecording=r.id;audio.load();}pendingSeek=c.start+(r.audio_offset||0);audio.currentTime=pendingSeek;audio.playbackRate=Number($('speed').value);$('seek').max=r.duration;$('seek').value=c.start;$('duration').textContent=fmt(r.duration);$('clock').textContent=fmt(c.start);
 $('case-title').textContent=`${r.title} · ${fmt(r.duration)}`;$('case-title').title=$('case-title').textContent;renderTranscripts();renderEditor();renderTimeline();renderJudgment();updateProgress();const canvas=$('timeline').querySelector('.timeline-canvas');if(canvas)$('timeline').scrollLeft=Math.max(0,c.start/r.duration*canvas.clientWidth-80);for(const id of ['provider-a','provider-b']){const parent=$(id),row=[...parent.querySelectorAll('.utterance')].find(n=>Number(n.dataset.end)>c.start);if(row)parent.scrollTop=row.offsetTop-parent.offsetTop;}updateURL(push);
}
function shortSpeaker(label){const names=current?state.annotations[current.id]?.speaker_names:null;return names?.[label]||(label||'').replace(/^recording-\d+-speaker-/, 'Speaker ');}
function speakerIDs(){return [...new Set([...current.recording.providers.a,...current.recording.providers.b,...recordingDraft(current.recording).segments].map(s=>s.speaker).filter(Boolean).concat(Object.keys(state.annotations[current.id]?.speaker_names||{})))];}
function resolveSpeaker(value){const text=value.trim(),matches=speakerIDs().filter(id=>shortSpeaker(id)===text);return matches.length===1?matches[0]:matches.length>1?null:text;}
let namingSpeaker=null;
function nameSpeaker(id){if(!current||!id)return;audio.pause();namingSpeaker={id,recording:current.recording.id};$('speaker-name').value=shortSpeaker(id);$('speaker-name-error').textContent='';$('speaker-name-title').textContent=`Name ${shortSpeaker(id)}`;$('speaker-name-dialog').showModal();$('speaker-name').focus();$('speaker-name').select();}
function applySpeakerName(reset=false){if(!namingSpeaker||namingSpeaker.recording!==current?.recording.id)return;const id=namingSpeaker.id,name=reset?id.replace(/^recording-\d+-speaker-/, 'Speaker '):$('speaker-name').value.trim();if(!reset&&(!name||name.length>120)){$('speaker-name-error').textContent='Enter a name of up to 120 characters.';return;}if(speakerIDs().some(other=>other!==id&&shortSpeaker(other)===name)){$('speaker-name-error').textContent='That name belongs to another speaker. Use a distinct name.';return;}checkpoint();const a=working();a.speaker_names={...a.speaker_names};if(reset)delete a.speaker_names[id];else a.speaker_names[id]=name;changed();$('speaker-name-dialog').close();const scrolls=[$('provider-a').scrollTop,$('provider-b').scrollTop];renderTranscripts();$('provider-a').scrollTop=scrolls[0];$('provider-b').scrollTop=scrolls[1];renderEditor();renderTimeline();tick();}
function commitSpeakerField(index,input){const id=resolveSpeaker(input.value);if(id===null){$('validation').textContent='Several speakers have that name. Give them distinct names before assigning.';return null;}if(recordingDraft(current.recording).segments[index]?.speaker!==id)edit(a=>a.segments[index].speaker=id,false);return id;}
function namingAction(element,id){if(!id)return;element.title='Double-click to name this speaker · F2';element.ondblclick=e=>{e.preventDefault();e.stopPropagation();nameSpeaker(typeof id==='function'?id():id);};element.onkeydown=e=>{if(e.key==='F2'){e.preventDefault();e.stopPropagation();nameSpeaker(typeof id==='function'?id():id);}};}

function color(label){let h=0;for(const c of label||'')h=(h*31+c.charCodeAt(0))|0;return `hsl(${Math.abs(h)%360} 45% 88%)`;}
function renderTranscripts(){if(!current)return;const pad=Number($('context').value);for(const side of ['a','b']){const parent=$('provider-'+side);parent.replaceChildren();const segments=current.recording.providers[side];if(!segments.length){node('p','No output in this range.',parent,'empty');continue;}for(const s of segments){const n=button('',parent,()=>{showRange({start:s.start,end:s.end,side:side.toUpperCase()},true,'provider-'+side);play(s.start);});n.className='utterance '+(s.end>current.start&&s.start<current.end?'in-case':'context');n.dataset.start=s.start;n.dataset.end=s.end;n.dataset.index=segments.indexOf(s);const meta=node('span',null,n,'meta');node('span',`${fmt(s.start)}–${fmt(s.end)}`,meta,'stamp');const label=node('span',shortSpeaker(s.speaker)||'No speaker label',meta,'badge');label.style.background=color(s.speaker);namingAction(label,s.speaker);n.onkeydown=e=>{if(e.key==='F2'&&s.speaker){e.preventDefault();nameSpeaker(s.speaker);}};node('span',s.text,n);}}}
function renderEditor(){const parent=$('segments');parent.replaceChildren();if(!current)return;const a=recordingDraft(current.recording);$('notes').value=a?.notes||'';$('case-state').textContent=recordingComplete(current.recording)?'Complete':'Draft';$('validation').textContent=annotationValid(a);$('undo').disabled=!undo.length;
 const names=new Set([...current.recording.providers.a,...current.recording.providers.b].map(s=>s.speaker).filter(Boolean));for(const item of Object.values(state.annotations))if(item.recording===current.recording.id)for(const s of item.segments)if(s.speaker)names.add(s.speaker);$('speaker-list').replaceChildren();for(const name of [...names].sort()){const o=node('option',null,$('speaker-list'));o.value=shortSpeaker(name);}
 if(!a?.segments.length){node('p','Copy A or B, or add a segment. Corrected labels stay separate from both proposals.',parent,'empty');return;}
 a.segments.forEach((s,i)=>{const box=node('div',null,parent,'segment');box.dataset.start=s.start;box.dataset.end=s.end;box.dataset.index=i;box.setAttribute('role','group');box.setAttribute('aria-label',`Final segment ${i+1}`);box.tabIndex=0;const select=()=>{if(!box.isConnected)return;if(rangeSelection?.side==='Final'&&rangeSelection.index===i)return;showRange({start:s.start,end:s.end,side:'Final',index:i},true,'segments');};box.onclick=select;box.onfocusin=select;const top=node('div',null,box,'segment-top');for(const key of ['start','end']){const label=node('label',key==='start'?'Start (sec)':'End (sec)',top);const input=node('input',null,label);input.type='number';input.step='.01';input.min=a.start;input.max=a.end;input.value=s[key];input.setAttribute('aria-label',`${key} segment ${i+1}`);input.onchange=()=>key==='end'?setSegmentEnd(i,input.value===''?s[key]:Number(input.value)):edit(x=>x.segments[i][key]=input.value===''?s[key]:Number(input.value));if(key==='end'){input.max=current.recording.duration;const use=button('Use Playback Time',label,()=>setSegmentEnd(i,round(position())),`Use playback time for end of segment ${i+1}`);use.className='end-at-playback';}}button('▶',top,()=>play(s.start),`Play segment ${i+1}`);
 const names=node('div',null,box,'speaker-fields');const kind=node('select',null,names);kind.setAttribute('aria-label',`Kind segment ${i+1}`);for(const [v,t] of [['speech','Speech'],['non_speech','Non-speech'],['unclear','Unclear']]){const o=node('option',t,kind);o.value=v;}kind.value=s.kind;kind.onchange=()=>edit(x=>{x.segments[i].kind=kind.value;if(kind.value==='non_speech'){x.segments[i].speaker='';x.segments[i].text='';}});const speaker=node('input',null,names);speaker.setAttribute('list','speaker-list');speaker.setAttribute('aria-label',`Speaker segment ${i+1}`);speaker.placeholder='Speaker / temporary name';speaker.value=shortSpeaker(s.speaker);namingAction(speaker,()=>commitSpeakerField(i,speaker));speaker.disabled=s.kind==='non_speech';speaker.onchange=()=>commitSpeakerField(i,speaker);
 const text=node('textarea',null,box);text.rows=2;text.value=s.text;text.setAttribute('aria-label',`Text segment ${i+1}`);text.disabled=s.kind==='non_speech';text.oninput=()=>edit(x=>{x.segments[i].text=text.value;x.segments[i].clipped=false;},false);
 if(s.clipped){const warning=node('div','Timing changed. Trim the text or confirm it fits.',box,'speaker-note');button('Text Fits Range',warning,()=>edit(x=>x.segments[i].clipped=false));}const actions=node('div',null,box,'segment-actions');button('Start Here',actions,()=>edit(x=>x.segments[i].start=Math.max(x.start,Math.min(x.end,round(position())))));button('Split Here',actions,()=>{const t=round(position());if(t<=s.start||t>=s.end){$('validation').textContent='Move playback inside this segment to split it.';return;}edit(x=>{const old=x.segments[i];x.segments.splice(i,1,{...old,end:t},{...old,start:t,text:''});});$('validation').textContent='Split created. Move the words after the split into the second segment.';});button('Overlap',actions,()=>edit(x=>x.segments.splice(i+1,0,{...s,speaker:'',text:''})));const merge=button('Merge Next',actions,()=>edit(x=>{const next=x.segments[i+1];x.segments.splice(i,2,{...s,end:Math.max(s.end,next.end),text:[s.text,next.text].filter(Boolean).join(' ')});}));merge.disabled=i===a.segments.length-1||a.segments[i+1]?.speaker!==s.speaker||a.segments[i+1]?.kind!==s.kind;button('Delete',actions,()=>edit(x=>x.segments.splice(i,1)));});
 syncEditorSelection(true);
}
function selectionMatches(selection,start,end,side,index){
 if(!selection)return false;
 if(selection.side===side&&Number.isInteger(selection.index))return index===selection.index;
 return start<selection.end-1e-7&&end>selection.start+1e-7;
}
function syncEditorSelection(reveal=false,origin){
 for(const [id,selector,side] of [['segments','.segment','Final'],['provider-a','.utterance','A'],['provider-b','.utterance','B'],['timeline','.lane-block',null]]){
  const parent=$(id);let first;
  for(const box of parent.querySelectorAll(selector)){const lane=side||box.closest('.time-lane').dataset.side;const on=selectionMatches(rangeSelection,Number(box.dataset.start),Number(box.dataset.end),lane,Number(box.dataset.index));box.classList.toggle('selected',on);if(on){box.setAttribute('aria-current','true');first??=box;}else box.removeAttribute('aria-current');}
  if(reveal&&first&&id!==origin&&id!=='timeline')parent.scrollTop+=first.getBoundingClientRect().top-parent.getBoundingClientRect().top-8;
 }
 if(reveal&&rangeSelection&&origin!=='timeline'){const parent=$('timeline'),canvas=parent.querySelector('.timeline-canvas');if(canvas){const x=rangeSelection.start/current.recording.duration*canvas.clientWidth;if(x<parent.scrollLeft+40||x>parent.scrollLeft+parent.clientWidth-80)parent.scrollLeft=Math.max(0,x-80);}}
}
function showRange(selection,reveal=true,origin){
 rangeSelection=selection;syncEditorSelection(reveal,origin);$('range-actions').hidden=!selection;
 for(const n of $('timeline').querySelectorAll('.range-selection'))n.remove();
 if(!selection)return;
 const lo=Number($('timeline').dataset.start),hi=Number($('timeline').dataset.end);for(const track of $('timeline').querySelectorAll('.lane-track')){const mark=node('span',null,track,'range-selection');mark.style.left=(selection.start-lo)/(hi-lo)*100+'%';mark.style.width=(selection.end-selection.start)/(hi-lo)*100+'%';}
 document.querySelector('[data-range=speech]').textContent=selection.side==='Final'&&selection.index!==undefined?'Assign Speaker':'Replace with Speech';
 $('range-label').textContent=`${selection.side} · ${selection.start.toFixed(2)}–${selection.end.toFixed(2)} sec → Final`;
 if(selection.side!=='Final')$('range-source').value=selection.side;
}
function applyRange(action,mode){
 const r=rangeSelection;if(!current||!r)return;if(!Number.isFinite(r.start)||!Number.isFinite(r.end)||r.start<0||r.end>current.recording.duration||r.end<=r.start){error('Choose a nonempty range within the recording.');return;}
 if(r.start<current.start){error('Select a range starting within this case. Open the earlier case to edit preceding audio.');return;}
 const speaker=resolveSpeaker($('range-speaker').value);if(action==='speech'&&speaker===null){error('Several speakers have that name. Give them distinct names before assigning.');return;}if(action==='speech'&&!speaker){$('range-speaker').focus();return;}
 if(action==='speech'&&r.side==='Final'&&r.index!==undefined){edit(a=>{a.segments[r.index].speaker=speaker;a.segments[r.index].kind='speech';});showRange(null);return;}
 const a=recordingDraft(current.recording),end=current.recording.duration;
  const source=$('range-source').value==='A'?current.recording.providers.a:current.recording.providers.b;
 const next=ReviewRanges.apply(a.segments,r.start,r.end,action,{speaker,mode,segments:source});
 edit(x=>{x.end=end;x.segments=next;});tick();document.body.classList.add('editing');$('toggle-editor').textContent='Hide Editor';updateURL();error('');
}
function middleLabel(text,width,measure){
 const chars=[...new Intl.Segmenter(undefined,{granularity:'grapheme'}).segment(text)].map(x=>x.segment);
 if(measure(text)<=width||chars.length<=2)return text;
 for(let keep=chars.length-1;keep>=2;keep--){const left=Math.ceil(keep/2),candidate=chars.slice(0,left).join('')+'…'+chars.slice(-(keep-left)).join('');if(measure(candidate)<=width||keep===2)return candidate;}
 return text;
}
function fitTimelineLabels(){
 const ctx=document.createElement('canvas').getContext('2d');
 for(const label of $('timeline').querySelectorAll('.lane-label')){ctx.font=getComputedStyle(label).font;const width=Math.max(1,label.parentElement.clientWidth-4),full=label.dataset.full,text=middleLabel(full,width,t=>ctx.measureText(t).width);label.textContent=text;const measured=ctx.measureText(text).width;label.style.transform=`translateX(-50%) scaleX(${Math.min(1,width/Math.max(1,measured))})`;}
}
function clampZoom(value){return Math.max(.5,Math.min(8,Math.round(value*4)/4));}
function changeZoom(value){
 const tl=$('timeline'),track=tl.querySelector('.lane-track');if(!current||!track)return;
 const old=track.getBoundingClientRect(),viewport=tl.getBoundingClientRect(),playX=old.left+position()/current.recording.duration*old.width;
 const x=Math.max(viewport.left+40,Math.min(viewport.right-40,playX)),time=Math.max(0,Math.min(current.recording.duration,(x-old.left)/old.width*current.recording.duration));
 $('timeline-zoom').value=clampZoom(value);renderTimeline();const next=tl.querySelector('.lane-track').getBoundingClientRect();tl.scrollLeft+=next.left+time/current.recording.duration*next.width-x;updateURL();
}
function renderTimeline(){
 finalSpeechStarts=current?speechStarts(recordingDraft(current.recording).segments,current.recording.duration):[];
 $('zoom-value').textContent=Number($('timeline-zoom').value)+'×';const parent=$('timeline');const scroll=parent.scrollLeft;parent.replaceChildren();if(!current)return;
 const start=0,end=current.recording.duration,length=end;parent.dataset.start=start;parent.dataset.end=end;
 const canvas=node('div',null,parent,'timeline-canvas');canvas.style.width=Math.max(parent.clientWidth-20,length*Number($('timeline-zoom').value||1)*12)+'px';
 for(const [name,segments] of [['A',current.recording.providers.a],['B',current.recording.providers.b],['Final',recordingDraft(current.recording).segments]]){
  const row=node('div',null,canvas,'time-lane'+(name==='Final'?' final-lane':''));row.dataset.side=name;node('span',name,row);const track=node('div',null,row,'lane-track');track.tabIndex=0;track.setAttribute('role','slider');track.setAttribute('aria-label',name+' timeline position');track.setAttribute('aria-valuemin',start);track.setAttribute('aria-valuemax',end);
  const timeAt=e=>Math.max(start,Math.min(end,round(start+Math.max(0,Math.min(1,(e.clientX-track.getBoundingClientRect().left)/track.getBoundingClientRect().width))*length)));
  for(const [index,s] of segments.entries()){if(s.end<=start||s.start>=end)continue;
   const fullLabel=shortSpeaker(s.speaker)||(s.kind==='non_speech'?'Non-speech':'Unassigned'),block=node('span',null,track,'lane-block'),label=node('span',fullLabel,block,'lane-label');label.dataset.full=fullLabel;block.dataset.index=index;block.dataset.start=s.start;block.dataset.end=s.end;block.style.left=((Math.max(start,s.start)-start)/length*100)+'%';block.style.width=((Math.min(end,s.end)-Math.max(start,s.start))/length*100)+'%';block.style.background=color(s.speaker);block.title=`${s.start.toFixed(3)}–${s.end.toFixed(3)} · ${s.speaker||s.kind||'No speaker'}`;
   namingAction(block,s.speaker);block.title=`${fullLabel} · ${s.start.toFixed(3)}–${s.end.toFixed(3)}${s.speaker?' · Double-click to rename':''}`;if(name==='Final'){block.tabIndex=0;block.setAttribute('role','button');block.setAttribute('aria-label',`Select segment ${index+1}`);for(const edge of ['start','end']){const handle=node('span',null,block,'resize-handle '+edge);handle.dataset.edge=edge;}block.onkeydown=e=>{if(e.key==='F2'&&s.speaker){e.preventDefault();e.stopPropagation();nameSpeaker(s.speaker);return;}if(e.key==='Enter'){e.preventDefault();showRange({start:s.start,end:s.end,side:name,index});document.body.classList.add('editing');renderEditor();}if(e.key==='Delete'||e.key==='Backspace'){e.preventDefault();e.stopPropagation();edit(a=>a.segments.splice(index,1));showRange(null);}};}
  }
  node('span',null,track,'playhead');
  let gesture=null;
  const cancel=()=>{if(gesture){gesture.preview.remove();gesture=null;}};
  track.onpointerdown=e=>{if(e.button!==0)return;audio.pause();const tile=e.target.closest('.lane-block'),edge=e.target.dataset.edge,index=tile?Number(tile.dataset.index):null;gesture={x:e.clientX,time:timeAt(e),index,edge,preview:node('span',null,track,'range-preview')};track.setPointerCapture(e.pointerId);(name==='Final'&&tile?tile:track).focus();e.preventDefault();};
  track.onpointermove=e=>{if(!gesture)return;const g=gesture,t=timeAt(e),original=g.index!==null?segments[g.index]:null;let lo=Math.min(g.time,t),hi=Math.max(g.time,t);if(g.edge&&original){lo=g.edge==='start'?Math.min(t,original.end-.01):original.start;hi=g.edge==='end'?Math.max(t,original.start+.01):original.end;}g.preview.style.left=(lo-start)/length*100+'%';g.preview.style.width=(hi-lo)/length*100+'%';g.preview.textContent=`${lo.toFixed(2)}–${hi.toFixed(2)}`;};
  track.onpointerup=e=>{if(!gesture)return;const g=gesture,t=timeAt(e),dragged=Math.abs(e.clientX-g.x)>4;cancel();if(track.hasPointerCapture(e.pointerId))track.releasePointerCapture(e.pointerId);
   if(g.edge&&g.index!==null&&dragged){const s=segments[g.index];if(g.edge==='end')setSegmentEnd(g.index,Math.max(s.start+.01,t));else if(t>=current.start&&t<s.end)edit(a=>{a.segments[g.index].start=t;a.segments[g.index].clipped=a.segments[g.index].kind==='speech';});return;}
   if(dragged){showRange({start:Math.min(g.time,t),end:Math.max(g.time,t),side:name});return;}
   if(name==='Final'&&g.index!==null){const s=segments[g.index];showRange({start:s.start,end:s.end,side:name,index:g.index});document.body.classList.add('editing');$('toggle-editor').textContent='Hide Editor';renderEditor();updateURL();}else {if(g.index!==null){const s=segments[g.index];showRange({start:s.start,end:s.end,side:name,index:g.index});}play(t);}
  };
  track.ondblclick=e=>{const tile=e.target.closest('.lane-block');const segment=tile?segments[Number(tile.dataset.index)]:segments.find(s=>s.start<=timeAt(e)&&s.end>timeAt(e));if(segment?.speaker){cancel();nameSpeaker(segment.speaker);}};
  track.onpointercancel=cancel;track.onlostpointercapture=cancel;
  track.onkeydown=e=>{e.stopPropagation();if(e.key==='Escape'){cancel();showRange(null);}else if(e.target===track&&['ArrowLeft','ArrowRight'].includes(e.key)){e.preventDefault();play(Math.max(start,Math.min(end,position()+(e.key==='ArrowLeft'?-1:1))),end);}};
 }
 const waveRow=node('div',null,canvas,'time-lane waveform-lane');node('span','Audio',waveRow);const wave=node('div',null,waveRow,'waveform');wave.id='waveform';wave.title='Audio amplitude';wave.onclick=e=>{const rect=wave.getBoundingClientRect();play(start+(e.clientX-rect.left)/rect.width*length);};drawWaveform();
 const scale=node('div',null,canvas,'timeline-scale');for(let t=0;t<=end;t+=10){const mark=node('span',fmt(t),scale);mark.style.left=(t/end*100)+'%';}parent.scrollLeft=scroll;fitTimelineLabels();showRange(rangeSelection,false);tick();
}
function drawWaveform(){
 if(!current||!$('waveform'))return;const rid=current.recording.id,host=$('waveform');
 const cached=waveforms.get(rid);
 if(!cached){host.textContent='Loading waveform…';waveforms.set(rid,{loading:true});fetch('/api/waveform?recording='+encodeURIComponent(rid)).then(async r=>{const value=await r.json();if(!r.ok)throw Error(value.error||'Waveform unavailable');waveforms.set(rid,value);}).catch(e=>waveforms.set(rid,{error:e.message})).finally(()=>{if(current?.recording.id===rid)drawWaveform();});return;}
 if(cached.loading){host.textContent='Loading waveform…';return;}
 host.replaceChildren();if(cached.error){button('Retry Waveform',host,()=>{waveforms.delete(rid);drawWaveform();});host.title=cached.error;return;}
 const lo=Number($('timeline').dataset.start),hi=Number($('timeline').dataset.end),svg=document.createElementNS('http://www.w3.org/2000/svg','svg');svg.setAttribute('viewBox','0 0 1000 32');svg.setAttribute('preserveAspectRatio','none');svg.setAttribute('aria-label','Audio amplitude waveform');
 let path='';const from=Math.max(0,Math.floor(lo/cached.step_sec)),to=Math.min(cached.peaks.length,Math.ceil(hi/cached.step_sec));
 const stride=Math.max(1,Math.ceil((to-from)/(host.clientWidth/2)));
 for(let i=from;i<to;i+=stride){let peak=0;for(let j=i;j<Math.min(to,i+stride);j++)peak=Math.max(peak,cached.peaks[j]);const x=(i*cached.step_sec-lo)/(hi-lo)*1000,h=Math.max(.3,peak*15);path+=`M${x.toFixed(2)},${(16-h).toFixed(2)}v${(h*2).toFixed(2)}`;}
 const line=document.createElementNS('http://www.w3.org/2000/svg','path');line.setAttribute('d',path);line.setAttribute('stroke','#57758f');line.setAttribute('stroke-width','1');line.setAttribute('vector-effect','non-scaling-stroke');svg.append(line);host.append(svg);node('span',null,host,'playhead');tick();
}
function verdictLabel(v){return {a:'A better',b:'B better',both:'Both correct',neither:'Both wrong',unsure:'Unsure'}[v]||'';}
function renderJudgment(){const hasMarker=queue.some(c=>c.id===current?.bookmarkId);$('judgment-scope').textContent=current&&hasMarker?`Marker ${fmt(current.markerStart)}–${fmt(current.markerEnd)}`:'No matching markers';for(const b of document.querySelectorAll('[data-verdict]')){b.disabled=!current||!hasMarker;b.classList.toggle('chosen',state.judgments[current?.bookmarkId]?.verdict===b.dataset.verdict);}}
async function judge(verdict){if(!current||busy||!queue.some(c=>c.id===current.bookmarkId))return;checkpoint();state.judgments[current.bookmarkId]={recording:current.recording.id,start:current.markerStart,end:current.markerEnd,verdict,notes:$('notes').value};changed();renderJudgment();renderCases();busy=true;try{await persist();if($('advance').checked)moveMarker(1);}catch{}finally{busy=false;}if(verdict==='neither'){document.body.classList.add('editing');$('notes').focus();}}
function moveMarker(delta){if(!current)return;const next=queue[queue.findIndex(c=>c.id===current.bookmarkId)+delta];if(next)selectCase(next,true);}
function speechStarts(segments,duration){return [...new Set(segments.filter(s=>s.kind==='speech'&&Number.isFinite(s.start)&&s.start>=0&&s.end>s.start&&s.start<duration).map(s=>s.start))].sort((a,b)=>a-b);}
function speechTarget(starts,time,delta){return (delta>0?starts.find(t=>t>time+.001):starts.findLast(t=>t<time-.001))??null;}
function updateSpeechNavigation(time){for(const [id,delta] of [['previous',-1],['next',1]]){const target=speechTarget(finalSpeechStarts,time,delta);$(id).disabled=target===null;$(id).title=target===null?'No '+(delta>0?'next':'previous')+' speech in Final':(delta>0?'Next':'Previous')+' speech in Final · '+fmt(target);}}
function move(delta){
 if(!current)return;const target=speechTarget(finalSpeechStarts,position(),delta);if(target===null)return;
 playbackStart=target;playbackEnd=current.recording.duration;pendingSeek=target+(current.recording.audio_offset||0);audio.currentTime=pendingSeek;
 tick();const tl=$('timeline'),canvas=tl.querySelector('.timeline-canvas');if(canvas)tl.scrollLeft=Math.max(0,target/current.recording.duration*canvas.clientWidth-80);
 for(const [id,selector] of [['provider-a','.utterance'],['provider-b','.utterance'],['segments','.segment']]){const parent=$(id),rows=[...parent.querySelectorAll(selector)],row=rows.find(n=>Number(n.dataset.start)<=target&&Number(n.dataset.end)>target)||rows.find(n=>Number(n.dataset.start)>=target);if(row)parent.scrollTop+=row.getBoundingClientRect().top-parent.getBoundingClientRect().top;}
 updateURL(true);
}
function toggleFocusedPlayback(target){
 if(!audio.paused){audio.pause();return;}
 const segment=target.closest('.lane-block,.utterance,.segment');
 const start=Number(segment?.dataset.start),end=Number(segment?.dataset.end);
 if(segment&&Number.isFinite(start)&&Number.isFinite(end)&&end>start)play(start,end);
 else $('play').click();
}
function position(){return Math.max(0,Math.min(current?.recording.duration||0,(audio.readyState===0&&pendingSeek!==null?pendingSeek:audio.currentTime)-(current?.recording.audio_offset||0)));}
async function play(start,end){if(!current)return;audio.pause();playbackStart=start;playbackEnd=Math.min(current.recording.duration,end??current.recording.duration);audio.currentTime=Math.max(0,start)+(current.recording.audio_offset||0);try{await audio.play();}catch(e){if(e.name==='AbortError')return;error(`Audio could not play: ${e.message}. Try Play again.`);}}
function followFinalPlayback(time){
 const parent=$('segments');let active;
 for(const card of parent.querySelectorAll('.segment')){const playing=time>=Number(card.dataset.start)&&time<Number(card.dataset.end);card.classList.toggle('playing',playing);if(playing&&!active)active=card;}
 if(!active||!$('follow').checked||audio.paused||!document.body.classList.contains('editing'))return;
 // Keep a field being edited in place while audio continues.
 if(parent.contains(document.activeElement)&&document.activeElement.matches('input,textarea,select'))return;
 const card=active.getBoundingClientRect(),viewport=parent.getBoundingClientRect();
 if(card.top<viewport.top||card.top>=viewport.bottom||(card.height<=viewport.height&&card.bottom>viewport.bottom))parent.scrollTop+=card.top-viewport.top-8;
}
function tick(){if(!current)return;const t=position();updateSpeechNavigation(t);$('clock').textContent=fmt(t);$('seek').value=t;for(const parent of [$('provider-a'),$('provider-b')]){let active;for(const n of parent.querySelectorAll('.utterance')){const on=t>=Number(n.dataset.start)&&t<Number(n.dataset.end);n.classList.toggle('playing',on);n.style.setProperty('--played',Math.max(0,Math.min(100,(t-Number(n.dataset.start))/(Number(n.dataset.end)-Number(n.dataset.start))*100))+'%');if(on&&!active)active=n;}if(active&&$('follow').checked&&!audio.paused){const a=active.getBoundingClientRect(),p=parent.getBoundingClientRect();if(a.top<p.top||a.bottom>p.bottom)parent.scrollTop+=a.top-p.top-20;}}
 const tl=$('timeline'),lo=Number(tl.dataset.start),hi=Number(tl.dataset.end);for(const cursor of tl.querySelectorAll('.playhead')){cursor.style.left=Math.max(0,Math.min(100,(t-lo)/(hi-lo)*100))+'%';cursor.hidden=t<lo||t>hi;}for(const slider of tl.querySelectorAll('[role=slider]'))slider.setAttribute('aria-valuenow',t);if($('follow').checked&&!audio.paused){const canvas=tl.querySelector('.timeline-canvas');if(canvas){const x=t/current.recording.duration*canvas.clientWidth;if(x<tl.scrollLeft+40||x>tl.scrollLeft+tl.clientWidth-40)tl.scrollLeft=Math.max(0,x-tl.clientWidth*.25);}}followFinalPlayback(t);if(playbackEnd!==null&&t>=playbackEnd){if($('loop').checked)audio.currentTime=playbackStart+(current.recording.audio_offset||0);else{audio.pause();playbackEnd=null;}}
 clearTimeout(routeTimer);routeTimer=setTimeout(()=>updateURL(),300);
}
function updateProgress(){if(!state)return;const ranges=data.recordings.flatMap(r=>verifiedRanges(r));const sec=ranges.reduce((sum,[lo,hi])=>sum+hi-lo,0);$('progress').textContent=`${Object.keys(state.judgments).length} judged · ${fmt(sec)} reviewed / ${fmt(data.metrics.duration)}`;if(current)$('case-state').textContent=recordingComplete(current.recording)?'Complete':state.annotations[current.id]?'Draft':'Not Started';}
function download(value,name){const url=URL.createObjectURL(new Blob([JSON.stringify(value,null,2)],{type:'application/json'}));const a=document.createElement('a');a.href=url;a.download=name;a.click();setTimeout(()=>URL.revokeObjectURL(url),1000);}
async function overview(){const parent=$('overview-content');parent.replaceChildren();const metrics=data.metrics.aggregate||data.metrics;const cards=node('div',null,parent,'metrics');for(const [value,label] of [[metrics.speaker_agreement_pct,'Speaker agreement¹'],[metrics.segment_coverage_iou_pct,'Transcript coverage overlap']]){const card=node('div',null,cards);node('strong',Number.isFinite(value)?value.toFixed(1)+'%':'Not available',card);node('small',label,card);}node('p','¹ After matching local speaker labels, only where both systems assign one speaker. Missing labels are excluded. Agreement does not establish correctness.',parent,'notice');
 try{const r=await fetch('/api/export');if(!r.ok)throw Error('Could not load review coverage');const ex=await r.json();node('p',`${fmt(ex.coverage.verified_seconds)} of ${fmt(ex.coverage.total_seconds)} verified on disk · ${ex.conflicts.length} conflicting reviewed ranges.`,parent);}catch(e){node('p',e.message,parent);}
 const table=node('table',null,parent),head=node('tr',null,table);for(const t of ['Recording','Duration','A / B speakers','Agreement','Reviewed'])node('th',t,head);for(const r of data.recordings){const tr=node('tr',null,table);const title=node('td',null,tr);button(r.title,title,()=>{$('queue').value='all';refreshQueue(null,r.id,true);$('overview').close();});node('td',fmt(r.duration),tr);node('td',`${new Set(r.providers.a.map(s=>s.speaker).filter(Boolean)).size} / ${new Set(r.providers.b.map(s=>s.speaker).filter(Boolean)).size}`,tr);const m=r.metrics||data.metrics.recordings_detail?.find(x=>x.recording===r.id);node('td',Number.isFinite(m?.speaker_agreement_pct)?m.speaker_agreement_pct.toFixed(1)+'%':'—',tr);node('td',`${r.cases.filter(c=>caseVerified({...c,recording:r})).length}/${r.cases.length}`,tr);}$('overview').showModal();}
function restoreRoute(){const p=new URLSearchParams(location.search);if(p.has('zoom')&&Number.isFinite(Number(p.get('zoom'))))$('timeline-zoom').value=clampZoom(Number(p.get('zoom')));for(const id of ['queue','context','speed'])if(p.has(id)&&[...$(id).options].some(o=>o.value===p.get(id)))$(id).value=p.get(id);for(const id of ['follow','loop','advance'])if(p.has(id))$(id).checked=p.get(id)==='1';document.body.classList.toggle('editing',p.get('edit')==='1');$('toggle-editor').textContent=p.get('edit')==='1'?'Hide Editor':'Edit Labels';const t=p.has('time')?Number(p.get('time')):null;refreshQueue(p.get('case'),p.get('recording'));if(current&&t!==null&&Number.isFinite(t)&&t>=0&&t<=current.recording.duration){pendingSeek=t+(current.recording.audio_offset||0);audio.currentTime=pendingSeek;tick();}if(p.has('timeline'))$('timeline').scrollLeft=Math.max(0,Number(p.get('timeline'))||0);for(const [key,id] of [['sa','provider-a'],['sb','provider-b'],['list','cases']])if(p.has(key))$(id).scrollTop=Math.max(0,Number(p.get(key))||0);}
async function init(){const showOverview=!location.search.includes('case=');try{const responses=await Promise.all([fetch('/api/data'),fetch('/api/state')]);if(responses.some(r=>!r.ok))throw Error('Could not load review data. Reload to retry.');[data,state]=await Promise.all(responses.map(r=>r.json()));localKey='speech-reference-review:'+data.dataset_hash;const recoveryKeys=Object.keys(localStorage).filter(k=>k.startsWith(localKey+':recovery:'));if(recoveryKeys.length){recoveredDraft=recoveryKeys.map(k=>JSON.parse(localStorage.getItem(k)));error('Earlier drafts are preserved. Export Review includes them.');}const local=JSON.parse(localStorage.getItem(localKey)||'null');if(local&&JSON.stringify(local.state.annotations)!==JSON.stringify(state.annotations)||local&&JSON.stringify(local.state.judgments)!==JSON.stringify(state.judgments)){if(local.revision===state.revision){state=local.state;generation=1;status('Restored browser draft',true);}else{recoveredDraft=local;localStorage.setItem(localKey+':recovery:'+Date.now(),JSON.stringify(local));error('An earlier browser draft was preserved separately. Download it to inspect earlier edits.');const b=button('Download Earlier Draft',$('error'),()=>download(recoveredDraft,'recovered-reference-review.json'));b.style.marginLeft='10px';}}else status('Saved to disk');restoreRoute();updateProgress();if(showOverview)await overview();}catch(e){error(e.message);status('Load failed');}}
$('timeline-zoom').onchange=()=>changeZoom(Number($('timeline-zoom').value));
$('timeline-zoom').oninput=$('timeline-zoom').onchange;
let zoomWheel=0,zoomFrame=null;
$('zoom-control').addEventListener('wheel',e=>{if(!current||e.ctrlKey||e.metaKey)return;e.preventDefault();zoomWheel-=e.deltaY*(e.deltaMode===1?16:e.deltaMode===2?200:1);if(zoomFrame!==null)return;zoomFrame=requestAnimationFrame(()=>{zoomFrame=null;const steps=Math.trunc(zoomWheel/40);if(steps){zoomWheel-=steps*40;changeZoom(Number($('timeline-zoom').value)+steps*.25);}});},{passive:false});
$('zoom-control').addEventListener('mouseleave',()=>{zoomWheel=0;});
new ResizeObserver(()=>fitTimelineLabels()).observe($('timeline'));
for(const b of document.querySelectorAll('[data-range]'))b.onclick=()=>applyRange(b.dataset.range);
$('range-play').onclick=()=>rangeSelection&&play(rangeSelection.start,rangeSelection.end);
$('range-fill').onclick=()=>applyRange('copy','fill');$('range-replace').onclick=()=>applyRange('copy','replace');$('range-cancel').onclick=()=>showRange(null);
$('close-editor').onclick=()=>{$('toggle-editor').click();};
$('toggle-editor').onclick=()=>{document.body.classList.toggle('editing');$('toggle-editor').textContent=document.body.classList.contains('editing')?'Hide Editor':'Edit Labels';updateURL();};for(const id of ['provider-a','provider-b','cases','timeline'])$(id).onscroll=()=>{clearTimeout(routeTimer);routeTimer=setTimeout(()=>updateURL(),200);};
$('review-marker').onchange=()=>selectCase(queue.find(c=>c.id===$('review-marker').value),true);$('speaker-name-form').onsubmit=e=>{e.preventDefault();applySpeakerName();};$('speaker-name-cancel').onclick=()=>$('speaker-name-dialog').close();$('speaker-name-reset').onclick=()=>applySpeakerName(true);
$('queue').onchange=()=>refreshQueue();$('context').onchange=()=>{renderTranscripts();renderTimeline();updateURL();};$('copy-a').onclick=()=>seed('a');$('copy-b').onclick=()=>seed('b');$('previous').onclick=()=>move(-1);$('next').onclick=()=>move(1);$('add').onclick=addSelectedSegment;$('silence').onclick=fillGaps;
$('notes').oninput=()=>edit(a=>a.notes=$('notes').value,false);$('undo').onclick=()=>{const previous=undo.pop();if(!previous)return;state.annotations=previous.annotations;state.judgments=previous.judgments;changed();const id=current?.bookmarkId,t=position();refreshQueue(id);if(current){audio.currentTime=t+(current.recording.audio_offset||0);tick();}};
$('save-draft').onclick=async()=>{const a=working();const issue=annotationValid(a);if(issue){$('validation').textContent=issue;return;}try{await persist();}catch{}};
$('verify').onclick=finishReview;
$('retry').onclick=()=>persist().catch(()=>{});$('export').onclick=async()=>{try{if(generation!==savedGeneration){download({draft:state,recovered_drafts:recoveredDraft},'speech-review-browser-draft.json');return;}const r=await fetch('/api/export');if(!r.ok)throw Error('Export failed.');const result=await r.json();if(recoveredDraft)result.recovered_drafts=recoveredDraft;download(result,'speech-reference-reviewed.json');}catch(e){error(e.message);}};
for(const b of document.querySelectorAll('[data-verdict]'))b.onclick=()=>judge(b.dataset.verdict);
$('play').onclick=()=>!current?undefined:audio.paused?play(position()>=current.recording.duration?0:position()):audio.pause();$('replay').onclick=()=>current&&play(current.markerStart);$('back').onclick=()=>{audio.currentTime=Math.max(0,position()-2)+(current?.recording.audio_offset||0);tick();};$('seek').oninput=()=>{if(!current)return;playbackEnd=current.recording.duration;playbackStart=0;audio.currentTime=Number($('seek').value)+(current.recording.audio_offset||0);tick();};$('speed').onchange=()=>{audio.playbackRate=Number($('speed').value);updateURL();};for(const id of ['follow','loop','advance'])$(id).onchange=()=>updateURL();audio.onloadedmetadata=()=>{if(pendingSeek!==null){audio.currentTime=pendingSeek;pendingSeek=null;tick();}};audio.ontimeupdate=tick;audio.onplay=()=>{$('play').textContent='Pause';const frame=()=>{tick();if(!audio.paused)animation=requestAnimationFrame(frame);};animation=requestAnimationFrame(frame);};audio.onpause=()=>{cancelAnimationFrame(animation);$('play').textContent='Play';updateURL();};audio.onerror=()=>error('Audio could not load. Check that the dataset audio is available, then reload.');
$('overview-button').onclick=overview;$('overview-close').onclick=()=>$('overview').close();$('help-button').onclick=()=>$('help').showModal();$('help-close').onclick=()=>$('help').close();window.onpopstate=restoreRoute;window.addEventListener('beforeunload',e=>{if(generation!==savedGeneration){e.preventDefault();e.returnValue='';}});
document.addEventListener('keydown',e=>{if(!current||e.target.closest('input,textarea,select,button')||document.querySelector('dialog[open]'))return;if(e.code==='Space'){e.preventDefault();$('play').click();}else if(e.key==='ArrowLeft'||e.key==='ArrowRight'){e.preventDefault();audio.currentTime=Math.max(0,Math.min(current.recording.duration,position()+(e.key==='ArrowLeft'?-2:2)))+(current.recording.audio_offset||0);tick();}else if(e.key.toLowerCase()==='n')move(1);else if(e.key.toLowerCase()==='p')move(-1);else if(/^[1-5]$/.test(e.key))judge(['a','b','both','neither','unsure'][Number(e.key)-1]);});
init();

// Capture Space before timeline handlers and native button activation. Typing keeps Space.
document.addEventListener('keydown',e=>{if(e.code!=='Space'||!current||e.target.closest('input,textarea,select,[contenteditable=true]')||document.querySelector('dialog[open]'))return;e.preventDefault();e.stopImmediatePropagation();if(!e.repeat)toggleFocusedPlayback(e.target);},true);


