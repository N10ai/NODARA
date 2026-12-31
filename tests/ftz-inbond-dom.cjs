// Requires jsdom. Uses the actual component with an in-memory Supabase mock.
const assert=require('node:assert/strict'),fs=require('fs'),path=require('path'),{JSDOM}=require('jsdom');
(async()=>{
 const dom=new JSDOM('<main id="host"></main>',{url:'http://localhost'});
 global.document=dom.window.document;global.alert=()=>{throw Error('Unexpected alert')};
 const {normalizeInbond,suggestDeadline,riskLabel,INBOND_DATES,INBOND_TYPES,DEADLINE_RULES}=await import('../src/ftz-inbond-model.js');
 const rows=[],links=[],exports=[],navigations=[];
 class Q{
  constructor(table){this.table=table;this.f={}}
  select(){return this}eq(k,v){this.f[k]=v;return this}is(k,v){this.f[k]=v;return this}limit(){return this}order(){return this}single(){this.one=true;return this}maybeSingle(){this.one=true;return this}
  insert(v){this.add=v;return this}update(v){this.edit=v;return this}
  then(resolve,reject){const data=this.table==='ftz_book_inbonds'?rows:this.table==='ftz_book_inbond_cases'?links:[];let sel=data.filter(r=>Object.entries(this.f).every(([k,v])=>r[k]===v));
   if(this.add){const r={...this.add,id:'r'+(rows.length+1),updated_at:'v1',archived_at:null,cases:[]};data.push(r);sel=[r]}
   if(this.edit){sel.forEach(r=>Object.assign(r,this.edit,{updated_at:'v2'}))}
   return Promise.resolve({data:this.one?sel[0]||null:sel}).then(resolve,reject);
  }
 }
 const supabase={from:t=>new Q(t),rpc:async(n,a)=>{const selected=rows.filter(r=>(!a.p_case_id||links.some(k=>k.case_id===a.p_case_id&&k.inbond_id===r.id))&&(a.p_scope==='all'||a.p_scope==='removed'&&r.archived_at||a.p_scope!=='removed'&&!r.archived_at));return {data:{rows:selected.map(r=>({...r,risk:r.archived_at?'removed':r.closed_on?'closed':'due',cases:links.filter(k=>k.inbond_id===r.id).map(k=>({case_id:k.case_id,admission_number:'A-001'}))})),total:selected.length,open:selected.length,due:selected.length}}}};
 global.__mock={supabase,normalizeInbond,suggestDeadline,riskLabel,INBOND_DATES,INBOND_TYPES,DEADLINE_RULES};
 const src=fs.readFileSync(path.resolve(__dirname,'../src/ftz-book-inbonds.js'),'utf8').replace(/^import .*$/gm,'')+'\n';
 const {createInbondWorkspace}=await import('data:text/javascript;base64,'+Buffer.from('const {supabase,normalizeInbond,suggestDeadline,riskLabel,INBOND_DATES,INBOND_TYPES,DEADLINE_RULES}=globalThis.__mock;\n'+src).toString('base64'));
 const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
 const field=(id,l,v='',attrs='')=>'<label><span>'+esc(l)+'</span><input id="'+id+'" value="'+esc(v)+'" '+attrs+'></label>';
 const select=(id,l,opts,v)=>'<label>'+esc(l)+'<select id="'+id+'">'+opts.map(([k,n])=>'<option value="'+esc(k)+'" '+(v===k?'selected':'')+'>'+esc(n)+'</option>').join('')+'</select></label>';
 const modal=(t,s,body)=>{const d=document.createElement('dialog');d.open=true;d.innerHTML=body;document.body.append(d);return {d,$:q=>d.querySelector(q),close:()=>d.remove()}};
 const table=(cols,rs)=>'<table><tbody>'+rs.map(r=>'<tr>'+cols.map(c=>'<td>'+(c.render?c.render(r):esc(r[c.key]))+'</td>').join('')+'</tr>').join('')+'</tbody></table>';
 const h={esc,field,select,modal,table,metric:(a,b)=>'<span>'+esc(a)+': '+esc(b)+'</span>',empty:esc,errorBox:e=>'<p role="alert">'+esc(e)+'</p>',pager:()=>{},runButton:(b,fn,err)=>async()=>{try{await fn()}catch(e){err(e)}},chip:esc,dl:(...a)=>exports.push(a)};
 const ui=createInbondWorkspace({org:'o1',h,caseId:async()=> 'case1',onNavigate:(...a)=>navigations.push(a)});
 const host=document.querySelector('#host'),q=s=>document.querySelector(s),fill=(s,v)=>q(s).value=v,click=async s=>{assert.ok(q(s),s);q(s).click();await new Promise(r=>setTimeout(r,15))};
 await ui.display(host,null,()=>true);
 await click('[data-ib-add]');fill('#ib-inbond_number','000123');fill('#ib-entry_type','IT');fill('#ib-filed_on','2026-12-01');fill('#ib-arrived_on','2026-12-15');fill('#ib-rule','it');await click('[data-ib-suggest]');assert.equal(q('#ib-deadline_date').value,'2026-12-30');
 await click('[data-ib-save]');assert.equal(rows[0].inbond_number,'000123');assert.ok(q('[data-ib-open]'));
 await click('[data-ib-export]');assert.equal(exports[0][0],'FTZ-inbonds.csv');
 await ui.display(host,{admission_number:'A-001'},()=>true);await click('[data-ib-link-existing]');fill('#ib-find','000123');await click('[data-ib-link]');assert.equal(links[0].case_id,'case1');assert.ok(q('[data-ib-case]'));await click('[data-ib-case]');assert.equal(navigations[0][0],'summary');
 await click('[data-ib-open]');fill('#ib-closed_on','2026-12-30');await click('[data-ib-save]');assert.match(q('dialog [data-ib-error]').textContent,/closure confirmation/);
 fill('#ib-closure_evidence','ACE status confirmation');await click('[data-ib-save]');assert.equal(rows[0].closure_evidence,'ACE status confirmation');
 await click('[data-ib-open]');await click('[data-ib-archive]');fill('#ib-archive-reason','Test cleanup');await click('[data-ib-confirm]');assert.ok(rows[0].archived_at);
 fill('#ib-scope','removed');q('#ib-scope').dispatchEvent(new dom.window.Event('change'));await new Promise(r=>setTimeout(r,15));await click('[data-ib-open]');assert.equal(q('#ib-inbond_number').disabled,true);
 await click('[data-ib-archive]');fill('#ib-archive-reason','Restore test');await click('[data-ib-confirm]');assert.equal(rows[0].archived_at,null);
 console.log('PASS FTZ in-bond DOM: create, date suggestion, export, linked admission, closure validation, archive/restore');
})().catch(e=>{console.error(e);process.exit(1)});
