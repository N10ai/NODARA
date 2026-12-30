import {supabase} from './supabase-client.js';
import {BOOK_FIELDS,REPORT_FIELDS,mapBook,normalizeBook,bookDate,flatBook,csvText,parseDelimited,sheetAt} from './ftz-book-model.js?v=20261229-book1';
import {openExcel} from './wr-import-xlsx.js?v=20261229-bookdates1';

const today=()=>new Intl.DateTimeFormat('en-CA',{timeZone:'America/New_York',year:'numeric',month:'2-digit',day:'2-digit'}).format(new Date());
const checked=r=>{if(r.error)throw Error(r.error.message);return r.data};
const title=k=>BOOK_FIELDS.find(f=>f.key===k)?.label||k.replaceAll('_',' ');
const zoneChoices=[['UNKNOWN','Not confirmed'],['PF','PF · Privileged foreign'],['NPF','NPF · Nonprivileged foreign'],['ZR','ZR · Zone restricted'],['DOMESTIC','Domestic']];
const movementChoices=[['OUT','Withdrawal'],['ADJUST_IN','Positive adjustment'],['ADJUST_OUT','Negative adjustment'],['COUNT','Physical count / external tally']];
const movementName=k=>movementChoices.find(x=>x[0]===k)?.[1]||k;
const text=v=>String(v??'').trim();
const number=v=>Number(v??0).toLocaleString(undefined,{maximumFractionDigits:6});
const columns=keys=>keys.map(key=>({key,label:title(key)}));

export async function renderBook(s,org,h){
 const {esc,field,select,section,table,modal,dl,info,errorBox,empty,metric,pager,runButton,chip}=h;
 const rpc=async(name,args)=>checked(await supabase.rpc(name,args));
 const error=(host,e)=>host.innerHTML=errorBox(e.message||e);
 const call=(b,fn,host)=>b.onclick=runButton(b,fn,e=>error(host,e));
 const qty=(v,u)=>esc(number(v)+' '+u);
 const label=(k,v)=>'<div><small>'+esc(k)+'</small><b>'+esc(v||'—')+'</b></div>';
 s.body.innerHTML=`<div class="fc-banner"><div class="fc-banner-icon">▤</div><div><b>Documentary FTZ control</b><small>Maintain an independent record of admissions, withdrawals and counts. These balances do not change NODARA warehouse stock or the WR-linked ledger.</small></div></div>
 <article class="fc-panel">${section('Admission register','Search by admission, customer, part, lot, or document reference. Select a line to record a withdrawal, count, or correction.','<button data-manual>＋ Add line</button><button class="fc-primary" data-book-import>↑ Import admissions</button>')}
 <div class="fc-fields fc-report-fields">${field('book-from','Report period start',today().slice(0,4)+'-01-01','type="date"')}${field('book-end','Through date',today(),'type="date"')}${field('book-search','Search admissions / inventory','','placeholder="Admission, SKU, invoice, customer…"')}${select('book-scope','Show',[['all','All lines'],['open','Open balances only']],'all')}</div>
 <div class="fc-toolbar" style="margin-top:12px"><div class="fc-actions"><button data-book-run class="fc-primary">Run report</button><button data-book-export disabled>↓ Balance report CSV</button><button data-book-events disabled>↓ Movement history CSV</button></div><span class="fc-muted" data-filter-note></span></div><div data-book-error></div><div data-book-results>${empty('Loading documentary register…')}</div></article>`;
 const $=q=>s.body.querySelector(q),target=$('[data-book-results]'),err=$('[data-book-error]');let token=0,params=null,timer;
 function getParams(){const start=$('#book-from').value,end=$('#book-end').value;if(!start||!end||start>end)throw Error('Enter a valid report period.');return {p_organization_id:org,p_start:start,p_end:end,p_query:$('#book-search').value.trim(),p_open_only:$('#book-scope').value==='open'}}
 const fetch=(p,off=0,limit=100)=>rpc('nodara_ftz_book_report',{...p,p_offset:off,p_limit:limit});
 async function refresh(off=0,newQuery=true){
  const me=++token;err.innerHTML='';for(const b of [$('[data-book-export]'),$('[data-book-events]')])b.disabled=true;
  try{
   if(newQuery)params=getParams();const p=params;target.innerHTML=empty('Loading documentary balances…');const result=await fetch(p,off);
   if(!s.alive()||me!==token)return;const rows=result.rows||[];
   $('[data-filter-note]').textContent=p.p_start+' to '+p.p_end;
   target.innerHTML=`<div class="fc-metrics">${metric('Admissions',number(result.admissions))}${metric('Merchandise lines',number(result.total))}${metric('Data review',number(result.review_count),'Missing common fields')}${metric('Count differences',number(result.variance_count),'Latest recorded count')}</div>
   ${result.units?.length?section('Period reconciliation','Quantities remain separate by inventory UOM.')+table(columns(['uom','opening','receipts','removals','adjustment_plus','adjustment_minus','closing']),result.units):''}
   ${section('Merchandise detail','Opening + admissions − withdrawals ± adjustments = closing.')}
   ${table([{label:'Admission / line',render:r=>'<button class="fc-link" data-line="'+esc(r.id)+'">'+esc(r.admission_number)+'</button><small>'+esc(r.source_line+' · '+r.admission_date)+'</small>'},{label:'Customer / zone',render:r=>esc(r.customer||'Not recorded')+'<small>'+esc([r.zone_site,r.zone_status].filter(Boolean).join(' · '))+'</small>'},{label:'SKU / description',render:r=>'<b>'+esc(r.part_number||'—')+'</b><small>'+esc(r.description||'')+'</small>'},{label:'Admitted',render:r=>qty(r.quantity,r.uom)},{label:'Opening',render:r=>qty(r.opening,r.uom)},{label:'Out',render:r=>qty(r.removals,r.uom)},{label:'Closing',render:r=>'<b>'+qty(r.closing,r.uom)+'</b>'},{label:'Review',render:r=>(r.needs_review?chip('Missing fields','warn'):chip('Recorded','ok'))+(Number(r.count_variance)?'<small>Count difference: '+qty(r.count_variance,r.uom)+'</small>':'')}],rows,{rowAction:r=>'<button data-line="'+esc(r.id)+'" aria-label="Open admission line">›</button>',emptyText:'No lines match this report. Import a Magaya export or add your first admission line.'})}<footer data-page class="fc-pagination"></footer>`;
   target.querySelectorAll('[data-line]').forEach(b=>b.onclick=()=>openLine(rows.find(r=>r.id===b.dataset.line)));
   pager(target,off,result.total,100,x=>refresh(x,false));
   $('[data-book-export]').disabled=!result.total;$('[data-book-events]').disabled=!result.total;
  }catch(e){if(s.alive()&&me===token)error(target,e);}
 }
 async function allLines(p){
  let rows=[],off=0;while(true){const r=await fetch(p,off,500);rows.push(...r.rows);if(rows.length>=r.total||!r.rows.length)return rows;off+=r.rows.length;if(rows.length>=100000)throw Error('Filter the report to fewer than 100,000 lines.')}
 }
 call($('[data-book-export]'),async()=>{const p={...params},rows=await allLines(p);dl('FTZ-documentary-balances-'+p.p_start+'-'+p.p_end+'.csv',rows.map(r=>({...flatBook(r),period_start:p.p_start,period_end:p.p_end})),columns(['period_start','period_end',...REPORT_FIELDS]))},err);
 call($('[data-book-events]'),async()=>{
  const p={...params},lines=await allLines(p),byId=new Map(lines.map(r=>[r.id,r])),out=[];
  const ids=[...byId.keys()];for(let start=0;start<ids.length;start+=100){const chunk=ids.slice(start,start+100);let off=0;while(true){const r=checked(await supabase.from('ftz_book_events').select('id,line_id,event_date,kind,quantity,reference,notes,created_at,created_by').eq('organization_id',org).in('line_id',chunk).gte('event_date',p.p_start).lte('event_date',p.p_end).order('event_date').order('id').range(off,off+499))||[];out.push(...r.map(e=>({...e,admission_number:byId.get(e.line_id).admission_number,source_line:byId.get(e.line_id).source_line,part_number:byId.get(e.line_id).part_number,uom:byId.get(e.line_id).uom})));if(r.length<500)break;off+=r.length;}}
  // Include admission receipts in the movement file, alongside recorded removals and adjustments.
  for(const l of lines)if(l.admission_date>=p.p_start&&l.admission_date<=p.p_end)out.push({admission_number:l.admission_number,source_line:l.source_line,part_number:l.part_number,uom:l.uom,event_date:l.admission_date,kind:'ADMISSION',quantity:l.quantity,reference:l.details?.cbp_reference||l.admission_number,created_at:l.created_at,created_by:l.created_by,notes:l.details?.notes||''});
  out.sort((a,b)=>a.event_date.localeCompare(b.event_date)||a.admission_number.localeCompare(b.admission_number));
  dl('FTZ-documentary-movements-'+p.p_start+'-'+p.p_end+'.csv',out,columns(['event_date','admission_number','source_line','part_number','kind','quantity','uom','reference','notes','created_at','created_by']));
 },err);
 $('[data-book-run]').onclick=()=>refresh();$('#book-search').oninput=()=>{clearTimeout(timer);timer=setTimeout(()=>refresh(),260)};$('#book-scope').onchange=()=>refresh();
 $('[data-book-import]').onclick=()=>importDialog();$('[data-manual]').onclick=()=>manualDialog();
 async function imported(rows,source,d,close,host){
  const r=await rpc('nodara_ftz_book_import',{p_organization_id:org,p_rows:rows,p_source_file:source});close();$('#book-search').value='';$('#book-scope').value='all';const dates=rows.map(r=>r.admission_date).sort();if(dates[dates.length-1]>$('#book-end').value)$('#book-end').value=dates[dates.length-1];await refresh();err.innerHTML=info(number(r.added)+' line(s) saved · '+number(r.skipped)+' identical line(s) skipped.');
 }
 function importDialog(){
  const {d,$:q,close}=modal('Import FTZ admissions','MAGAYA / SPREADSHEET EXPORT',`
   <div class="fc-import-source"><label class="fc-field"><span>Paste merchandise table, including column headers</span><textarea data-paste rows="4" placeholder="Paste from Magaya or Excel…"></textarea></label><div class="fc-actions"><button data-read>Read table</button><label class="fc-file">↑ Upload CSV / XLSX<input data-file type="file" accept=".csv,.tsv,.txt,.xlsx"></label><button data-template>↓ Template</button></div><div data-sheet></div></div>
   <article class="fc-panel"><h3>Fill missing header information once</h3><p class="fc-muted">Mapped values in the file take priority. Date and stable line identification are required to calculate balances safely.</p><div class="fc-fields">${field('book-default-adm','Admission number (if one admission)')}${field('book-default-date','Admission date (if missing)','','type="date"')}${field('book-default-customer','Customer / owner')}${field('book-default-site','Zone site')}${select('book-default-status','Zone status',zoneChoices,'UNKNOWN')}${field('book-default-uom','Inventory UOM (if missing)','','placeholder="EA, CTN, KG…"')}</div><label class="fc-check"><input data-autoline type="checkbox"> Generate sequential IDs if no source line is available</label></article>
   <div data-mapping></div><div data-review></div><div data-error></div><footer class="fc-dialog-actions"><button data-cancel>Cancel</button><button data-save class="fc-primary" disabled>Import lines</button></footer>`);
  let matrix=[],sheet=null,mapping=[],parsed=null,book=null,source='Clipboard',warnings=[];
  const review=q('[data-review]'),errorHost=q('[data-error]'),save=q('[data-save]');
  function defaults(){return {admission_number:q('#book-default-adm').value,admission_date:q('#book-default-date').value,customer:q('#book-default-customer').value,zone_site:q('#book-default-site').value,zone_status:q('#book-default-status').value,uom:q('#book-default-uom').value,autoLine:q('[data-autoline]').checked,numberFormat:q('[data-num-format]')?.value||'dot'}}
  function preview(){
   if(!sheet)return;errorHost.innerHTML='';parsed=normalizeBook(sheet,mapping,defaults());save.disabled=!!parsed.errors.length||!parsed.rows.length;
   review.innerHTML=`${section('Review '+parsed.rows.length+' line(s) · '+parsed.admissions+' admission(s)','Only after confirmation are lines added. No physical cargo is created.')}${warnings.concat(parsed.warnings).map(info).join('')}${parsed.errors.length?errorBox(parsed.errors.slice(0,15).join('\n')+(parsed.errors.length>15?'\n…more errors':'')):''}${table([{label:'Admission / line',render:r=>esc(r.admission_number+' / '+r.source_line)},{label:'Date',key:'admission_date'},{label:'SKU',key:'part_number'},{label:'Qty',render:r=>esc(r.quantity+' '+r.uom)},{label:'Status',key:'zone_status'},{label:'HTS',render:r=>esc(r.details.hts||'—')}],parsed.rows.slice(0,12),{emptyText:'No valid lines yet.'})}${parsed.rows.length>12?'<p class="fc-muted">Showing the first 12 lines.</p>':''}`;
  }
  function mapControls(){
   const host=q('[data-mapping]');host.innerHTML=section('Map columns','Unrecognized columns may be retained as custom fields.')+'<div class="fc-map-grid">'+sheet.headers.map((head,i)=>`<div><span title="${esc(head)}">${esc(head)}</span><select data-map="${i}"><option value="">Skip</option>${BOOK_FIELDS.map(f=>'<option value="'+f.key+'" '+(mapping[i]===f.key?'selected':'')+'>'+esc(f.label)+'</option>').join('')}<option value="custom:${esc(head.slice(0,80))}" ${mapping[i]?.startsWith('custom:')?'selected':''}>Keep as custom field</option></select></div>`).join('')+'</div>';
   host.querySelectorAll('[data-map]').forEach(el=>el.onchange=()=>{mapping[+el.dataset.map]=el.value;preview()});
  }
  function loadMatrix(m,w=[]){matrix=m;warnings=w;q('[data-sheet]').innerHTML=`<div class="fc-fields">${book?select('book-sheet','Worksheet',book.names.map((n,i)=>[i,n]),'0'):''}<label class="fc-field"><span>Header row (1 = first row)</span><input data-header type="number" value="${Math.max(0,m.findIndex(r=>r.some(v=>text(v))))+1}" min="1" max="30"></label><label class="fc-field"><span>Number format</span><select data-num-format><option value="dot">1,234.56</option><option value="comma">1.234,56</option></select></label></div>`;
   // sheetAt uses zero-based indexes, while the visible input uses spreadsheet row numbers.
   const remap=()=>{sheet=sheetAt(matrix,Math.max(0,(+q('[data-header]').value||1)-1));mapping=mapBook(sheet.headers);mapControls();preview()};
   q('[data-header]').onchange=remap;q('[data-num-format]').onchange=preview;q('#book-sheet')?.addEventListener('change',async e=>{try{let r=await book.read(+e.target.value);matrix=r.matrix;warnings=r.warnings;q('[data-header]').value=Math.max(0,matrix.findIndex(v=>v.some(c=>text(c))))+1;remap()}catch(e){save.disabled=true;error(errorHost,e)}});remap();
  }
  q('[data-read]').onclick=()=>{try{book=null;source='Clipboard';loadMatrix(parseDelimited(q('[data-paste]').value))}catch(e){save.disabled=true;error(errorHost,e)}};
  q('[data-file]').onchange=async e=>{try{const f=e.target.files[0];if(!f)return;save.disabled=true;source=f.name;if(f.name.toLowerCase().endsWith('.xlsx')){book=await openExcel(f,{excelDates:true});const r=await book.read(0);loadMatrix(r.matrix,r.warnings)}else{book=null;if(f.size>8*1024*1024)throw Error('Maximum file size is 8 MB');loadMatrix(parseDelimited(await f.text()))}}catch(e){save.disabled=true;error(errorHost,e)}};
  q('[data-template]').onclick=()=>dl('FTZ-documentary-admission-template.csv',[],BOOK_FIELDS.filter(f=>f.key!=='unit_value'));
  for(const el of d.querySelectorAll('[id^="book-default-"],[data-autoline]'))el.addEventListener('change',preview);
  q('[data-cancel]').onclick=close;call(save,async()=>{if(!parsed||parsed.errors.length)throw Error('Resolve import errors first.');await imported(parsed.rows,source,d,close,errorHost)},errorHost);
 }
 const detailKeys=['lot_number','uin','hts','origin','manufacturer_id','unit_value','line_value','currency','value_reference','invoice','po','inbond','entry_number','bill_number','source_reference','cbp_reference','ptt','warehouse_receipt','history_ref','notes'];
 const lineKeys=['admission_number','source_line','admission_date','customer','zone_site','zone_status','part_number','description','quantity','uom'];
 function lineFields(keys,values){return keys.map(k=>k==='zone_status'?select('book-f-'+k,title(k),zoneChoices,values[k]||'UNKNOWN'):field('book-f-'+k,title(k),values[k]??'',k==='admission_date'?'type="date"':k==='quantity'?'inputmode="decimal"':'')).join('')}
 function manualDialog(){
  const {d,$:q,close}=modal('Add admission line','DOCUMENTARY CONTROL',`<div class="fc-fields">${lineFields(lineKeys,{source_line:'001',admission_date:'',uom:'EA'})}</div><details class="fc-panel" style="margin-top:16px"><summary>Customs, commercial and document references</summary><div class="fc-fields" style="margin-top:12px">${lineFields(detailKeys,{})}</div></details><div data-error></div><footer class="fc-dialog-actions"><button data-cancel>Cancel</button><button data-save class="fc-primary">Save line</button></footer>`);
  q('[data-cancel]').onclick=close;call(q('[data-save]'),async()=>{const keys=[...lineKeys,...detailKeys],cells=keys.map(k=>q('#book-f-'+k).value),p=normalizeBook({rows:[{line:1,cells}]},keys);if(p.errors.length)throw Error(p.errors.join('\n'));await imported(p.rows,'Manual entry',d,close,q('[data-error]'))},q('[data-error]'));
 }
 async function openLine(r){
  if(!r)return;const {d,$:q,close}=modal(r.admission_number+' · '+r.source_line,'DOCUMENTARY ADMISSION LINE',`<div class="fc-record-grid">${label('Customer',r.customer)}${label('Date',r.admission_date)}${label('SKU',r.part_number)}${label('Description',r.description)}${label('Zone status',r.zone_status)}${label('Admitted',number(r.quantity)+' '+r.uom)}${label('Report closing',number(r.closing)+' '+r.uom)}${label('Latest count difference',r.count_variance==null?'Not counted':number(r.count_variance)+' '+r.uom)}</div><div class="fc-actions" style="margin:14px 0"><button data-revise>Edit information</button><button data-move class="fc-primary">Record movement / count</button></div><details class="fc-panel"><summary>Customs, commercial and document details</summary><div class="fc-record-grid" style="margin-top:12px">${Object.entries(r.details||{}).map(([k,v])=>label(title(k),typeof v==='object'?JSON.stringify(v):v)).join('')}${label('Source file',r.source_file)}</div></details><div data-history>${empty('Loading movements…')}</div><div data-audit></div><div data-error></div><footer class="fc-dialog-actions"><button data-close-line>Done</button></footer>`);
  q('[data-close-line]').onclick=close;q('[data-revise]').onclick=()=>{close();editLine(r)};q('[data-move]').onclick=()=>{close();movementDialog(r)};
  async function loadHistory(off=0){try{const rr=await supabase.from('ftz_book_events').select('*',{count:'exact'}).eq('organization_id',org).eq('line_id',r.id).order('event_date',{ascending:false}).order('id').range(off,off+49);const rows=checked(rr)||[];if(!d.isConnected)return;q('[data-history]').innerHTML=section('Movement history','Counts are observations; they do not change balances.')+table([{label:'Date',key:'event_date'},{label:'Type',render:e=>esc(movementName(e.kind))},{label:'Quantity',render:e=>qty(e.quantity,r.uom)},{label:'Reference',key:'reference'},{label:'Notes',key:'notes'}],rows)+ '<footer data-page class="fc-pagination"></footer>';pager(q('[data-history]'),off,rr.count??rows.length,50,loadHistory);
  }catch(e){error(q('[data-history]'),e)}}
  await loadHistory();try{const audit=checked(await supabase.from('ftz_book_line_history').select('changed_at,changed_by,previous,revised').eq('organization_id',org).eq('line_id',r.id).order('changed_at',{ascending:false}).limit(50))||[];if(d.isConnected)q('[data-audit]').innerHTML='<details class="fc-panel"><summary>Information change history ('+audit.length+')</summary>'+audit.map(a=>'<div class="fc-info">'+esc(a.changed_at)+' · '+esc(Object.keys(a.revised).filter(k=>JSON.stringify(a.revised[k])!==JSON.stringify(a.previous[k])).map(title).join(', '))+'</div>').join('')+'</details>'}catch(e){if(d.isConnected)error(q('[data-audit]'),e)}
 }
 function editLine(r){
  const keys=['customer','zone_site','zone_status','part_number','description'];
  const {d,$:q,close}=modal('Edit admission information','AUDITED DETAILS',`<p class="fc-info">Admission identity, date, original quantity and UOM are preserved. Use adjustments for quantity differences.</p><div class="fc-fields">${lineFields(keys,r)}</div><div class="fc-fields" style="margin-top:14px">${lineFields(detailKeys,r.details||{})}</div><div data-error></div><footer class="fc-dialog-actions"><button data-cancel>Cancel</button><button data-save class="fc-primary">Save changes</button></footer>`);
  q('[data-cancel]').onclick=close;call(q('[data-save]'),async()=>{let next=Object.fromEntries(keys.map(k=>[k,text(q('#book-f-'+k).value)])),details={...r.details};for(const k of detailKeys){const v=text(q('#book-f-'+k).value);if(v)details[k]=v;else delete details[k]};const fields=[...keys,'admission_number','source_line','admission_date','quantity','uom',...detailKeys],cells=fields.map(k=>next[k]??details[k]??r[k]??'');const p=normalizeBook({rows:[{line:1,cells}]},fields);if(p.errors.length)throw Error(p.errors.join('\n'));const normalized=p.rows[0];next.details={...details,...normalized.details};checked(await supabase.from('ftz_book_lines').update(next).eq('organization_id',org).eq('id',r.id).select('id').single());close();await refresh()},q('[data-error]'));
 }
 function movementDialog(r){
  const {d,$:q,close}=modal('Record movement / count',r.admission_number+' · '+r.source_line,`<div class="fc-info">Original admitted: ${esc(number(r.quantity)+' '+r.uom)} · Closing for selected report: ${esc(number(r.closing)+' '+r.uom)}. A count does not change the balance.</div><div class="fc-fields">${select('book-m-kind','Movement type',movementChoices,'OUT')}${field('book-m-date','Effective date',today(),'type="date"')}${field('book-m-qty','Quantity ('+r.uom+')','','inputmode="decimal"')}${field('book-m-ref','Withdrawal / count / adjustment reference','','placeholder="7512, 7501, CR, count reference…"')}</div><label class="fc-field"><span>Notes / reason (required for adjustments)</span><textarea id="book-m-notes" rows="3"></textarea></label><div data-error></div><footer class="fc-dialog-actions"><button data-cancel>Cancel</button><button data-save class="fc-primary">Record</button></footer>`);
  q('[data-cancel]').onclick=close;call(q('[data-save]'),async()=>{const kind=q('#book-m-kind').value,day=bookDate(q('#book-m-date').value),v=text(q('#book-m-qty').value),ref=text(q('#book-m-ref').value),notes=text(q('#book-m-notes').value);if(!day||!ref||!/^\d+(?:\.\d{1,6})?$/.test(v)||!Number.isFinite(Number(v))||Number(v)<0||kind!=='COUNT'&&Number(v)===0)throw Error('Enter a valid date, positive quantity (zero allowed for counts), and reference.');if(kind.startsWith('ADJUST')&&!notes)throw Error('Enter the correction reason.');checked(await supabase.from('ftz_book_events').insert({organization_id:org,line_id:r.id,event_date:day,kind,quantity:v,reference:ref,notes}));close();await refresh()},q('[data-error]'));
 }
 await refresh();
}
