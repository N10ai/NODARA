import {supabase} from './supabase-client.js';
export const DETAIL_GROUPS=[
 ['customs','Customs',['hts','hts_description','origin','manufacturer_id','manufacturer_name','manufacturer_address']],
 ['value','Commercial',['unit_value','line_value','currency','invoice','po','so','value_reference']],
 ['tracking','Traceability',['uin','lot_number','serial_number','tally_in_reference']],
 ['physical','Weight & packing',['unit_weight','weight_uom','weight_type','package_type']],
 ['references','References',['inbond','entry_number','bill_number','source_reference','cbp_reference','ptt','warehouse_receipt','history_ref','document_line']],
 ['notes','Other',['notes','source_line']]
];
export const DETAIL_KEYS=[...new Set(DETAIL_GROUPS.flatMap(g=>g[2]))].filter(k=>k!=='source_line');
export const LINE_KEYS=['source_line','part_number','description','quantity','uom'];
const clean=v=>String(v??'').trim();
export function reusableDetails(item,source){
 const m=item.metadata||{},c=m.wr_product_defaults?.customs||{},d=item.details||{};
 // Do not copy prior quantity, invoice, value, lot/UIN, serial or customs transaction references.
 return {part_number:item.part_number||item.sku||'',description:item.description||'',uom:source==='master'?(item.base_uom||'EA'):(item.uom||'EA'),hts:source==='master'?(m.hs_code||c.hts||c.hts_code||''):(d.hts||''),origin:source==='master'?(m.country_origin||c.origin||c.country_origin||''):(d.origin||''),manufacturer_id:source==='master'?(m.manufacturer_id||c.manufacturer||''):(d.manufacturer_id||''),hts_description:source==='master'?(m.hts_description||''):(d.hts_description||''),manufacturer_name:source==='master'?(m.manufacturer_name||''):(d.manufacturer_name||''),manufacturer_address:source==='master'?(m.manufacturer_address||''):(d.manufacturer_address||''),unit_weight:source==='master'?(m.unit_weight??''):(d.unit_weight??''),weight_uom:source==='master'?(m.weight_uom||''):(d.weight_uom||''),weight_type:source==='master'?(m.weight_type||''):(d.weight_type||'')};
}
export function mountQuickRows(host,{org,h,title,initial=[],next=1,editing=false,catalog=null}){
 const {esc}=h,rows=new Map();let serial=next;
 const nodeLabel=(key,label,value,attr='')=>`<label class="fc-field"><span>${esc(label)}</span><input data-field="${key}" value="${esc(value??'')}" ${attr}></label>`;
 function change(r,key,value){r.values[key]=value;if(key==='source_line')r.el.querySelector('[data-line-label]').textContent=value;const count=DETAIL_KEYS.filter(k=>clean(r.values[k])).length;r.el.querySelector('[data-filled]').textContent=count?count+' details':'Details'}
 function renderDetails(r,tab='customs'){
  const area=r.el.querySelector('[data-line-details]');r.tab=tab;const group=DETAIL_GROUPS.find(x=>x[0]===tab)||DETAIL_GROUPS[0];
  area.innerHTML=`<div class="fb-detail-tabs">${DETAIL_GROUPS.map(([id,l])=>'<button type="button" data-detail-tab="'+id+'" class="'+(id===tab?'active':'')+'">'+esc(l)+'</button>').join('')}</div><div class="fc-fields fb-more-grid">${group[2].map(k=>k==='notes'?`<label class="fc-field"><span>Notes</span><textarea rows="2" data-field="notes">${esc(r.values.notes||'')}</textarea></label>`:nodeLabel(k,k==='source_line'?'Admission line ID':title(k),r.values[k]??'',k==='source_line'&&editing?'readonly':'')).join('')}</div>`;
  area.querySelectorAll('[data-detail-tab]').forEach(b=>b.onclick=()=>renderDetails(r,b.dataset.detailTab));area.querySelectorAll('[data-field]').forEach(e=>e.oninput=()=>change(r,e.dataset.field,e.value));
  const set=(k,v)=>{if(v==null)return;change(r,k,v);const i=area.querySelector('[data-field="'+k+'"]');if(i)i.value=v};
  for(const [k,kind] of Object.entries({hts:'FTZ_HTS',origin:'FTZ_COUNTRY',manufacturer_id:'FTZ_MANUFACTURER',currency:'FTZ_CURRENCY',package_type:'FTZ_PACKAGE'})){
   const el=area.querySelector('[data-field="'+k+'"]');if(!el)continue;catalog?.picker(el,kind,{onSelect:x=>{if(k==='hts')set('hts_description',x.label!==x.code?x.label:'');if(k==='manufacturer_id'){set('manufacturer_name',x.label!==x.code?x.label:'');set('manufacturer_address',x.metadata?.address||'')}}});
  }
  for(const [k,opts] of [['weight_uom',['KG','LB','G','OZ']],['weight_type',['GROSS','NET','UNKNOWN']]]){const el=area.querySelector('[data-field="'+k+'"]');if(el){const id='fb-'+k+'-'+r.listId;el.setAttribute('list',id);if(!r.el.querySelector('#'+id)){const list=document.createElement('datalist');list.id=id;list.innerHTML=opts.map(x=>'<option value="'+x+'">').join('');area.append(list)}}}

 }
 async function lookup(r,term){
  const host=r.el.querySelector('[data-catalog-results]');if(term.length<2){host.hidden=true;return}const token=++r.lookupToken;const q=term.replace(/[^\p{L}\p{N}_.\- ]/gu,'').trim();if(q.length<2){host.hidden=true;return}host.hidden=false;host.innerHTML='<small>Searching saved parts and prior FTZ entries…</small>';
  try{
   const [master,prior]=await Promise.all([
    supabase.from('inventory_items').select('id,part_number,sku,description,base_uom,metadata').eq('organization_id',org).or('part_number.ilike.%'+q+'%,sku.ilike.%'+q+'%,description.ilike.%'+q+'%').order('updated_at',{ascending:false}).limit(12),
    supabase.from('ftz_book_lines').select('id,part_number,description,uom,details,customer').eq('organization_id',org).is('archived_at',null).or('part_number.ilike.%'+q+'%,description.ilike.%'+q+'%').order('created_at',{ascending:false}).limit(12)
   ]);if(token!==r.lookupToken||!r.el.isConnected)return;
   const choices=[],seen=new Set();for(const [res,source] of [[master,'master'],[prior,'prior']])for(const item of res.data||[]){const v=reusableDetails(item,source),key=JSON.stringify(v);if(seen.has(key))continue;seen.add(key);choices.push({v,source,customer:item.customer})}
   if(!choices.length){host.innerHTML='<small>No saved match. Keep typing to enter a new item.</small>';return}
   host.innerHTML=choices.map((x,i)=>`<button type="button" data-match="${i}"><div><b>${esc(x.v.part_number||x.v.description)}</b><small>${esc(x.v.description||'')}</small></div><small>${esc(x.source==='master'?'Part master':'Previous FTZ'+(x.customer?' · '+x.customer:''))}</small></button>`).join('');
   host.querySelectorAll('[data-match]').forEach(b=>b.onclick=()=>{const v=choices[+b.dataset.match].v;for(const [k,val] of Object.entries(v))if(k!=='uom'||!editing){change(r,k,val);const i=r.el.querySelector('[data-field="'+k+'"]');if(i)i.value=val}host.hidden=true;renderDetails(r,r.tab);r.el.querySelector('[data-field="quantity"]')?.focus()});
  }catch(e){if(r.el.isConnected&&token===r.lookupToken)host.innerHTML='<small>Saved records unavailable. Type the merchandise details manually.</small>'}
 }
 function add(seed={}){
  const values={source_line:seed.source_line||String(serial++).padStart(3,'0'),part_number:'',description:'',quantity:'',uom:'EA',...seed};const el=document.createElement('div');el.className='fb-line-card';const r={values,el,tab:'customs',lookupToken:0,timer:null,listId:crypto.randomUUID()};rows.set(el,r);
  el.innerHTML=`<div class="fb-line-top"><div class="fb-line-id"><span>LINE</span><b data-line-label>${esc(values.source_line)}</b></div><div class="fb-part-wrap">${nodeLabel('part_number','Part / SKU',values.part_number,'autocomplete="off" placeholder="Type or choose saved part"')}<div data-catalog-results class="fb-catalog" hidden></div></div>${nodeLabel('description','Description',values.description,'placeholder="Merchandise"')}${nodeLabel('quantity','Qty',values.quantity,'inputmode="decimal" '+(editing?'readonly':''))}${nodeLabel('uom','UOM',values.uom,(editing?'readonly':'list="fb-uom-list"'))}<div class="fb-line-tools"><button type="button" data-more aria-expanded="false"><span data-filled>Details</span> ▾</button>${editing?'':'<button type="button" data-dupe title="Duplicate line">⧉</button><button type="button" data-rm title="Remove line">×</button>'}</div></div><div data-line-details class="fb-line-details" hidden></div>`;
  host.append(el);const count=DETAIL_KEYS.filter(k=>clean(values[k])).length;el.querySelector('[data-filled]').textContent=count?count+' details':'Details';renderDetails(r);
  for(const e of el.querySelectorAll('.fb-line-top [data-field]'))e.oninput=()=>{change(r,e.dataset.field,e.value);if(e.dataset.field==='part_number'){++r.lookupToken;clearTimeout(r.timer);r.timer=setTimeout(()=>lookup(r,e.value.trim()),260)}};
  if(!editing)catalog?.picker(el.querySelector('[data-field="uom"]'),'FTZ_UOM');
  const part=el.querySelector('[data-field="part_number"]');part.onfocus=()=>{if(part.value.trim().length>=2)lookup(r,part.value.trim())};part.addEventListener('keydown',e=>{if(e.key==='Escape'){el.querySelector('[data-catalog-results]').hidden=true;e.stopPropagation()}if(e.key==='Enter'){e.preventDefault();el.querySelector('[data-catalog-results]').hidden=true;el.querySelector('[data-field="quantity"]').focus()}});
  // Keyboard-first receiving: Enter advances description → quantity → UOM → next line.
  if(!editing){
   const desc=el.querySelector('[data-field="description"]'),qty=el.querySelector('[data-field="quantity"]'),unit=el.querySelector('[data-field="uom"]');
   desc.addEventListener('keydown',e=>{if(e.key==='Enter'){e.preventDefault();qty.focus()}});
   qty.addEventListener('keydown',e=>{if(e.key==='Enter'){e.preventDefault();unit.focus()}});
   unit.addEventListener('keydown',e=>{if(e.key==='Enter'){e.preventDefault();if(!clean(r.values.quantity)||!(Number(r.values.quantity)>0)){qty.focus();return}const all=[...rows.keys()],nextEl=all[all.indexOf(el)+1]||add({uom:clean(r.values.uom)||'EA'});nextEl.querySelector('[data-field="part_number"]')?.focus()}});
  }
  el.querySelector('[data-more]').onclick=()=>{const area=el.querySelector('[data-line-details]'),open=area.hidden;area.hidden=!open;el.querySelector('[data-more]').setAttribute('aria-expanded',String(open))};
  el.querySelector('[data-dupe]')?.addEventListener('click',()=>{const copy={...r.values};for(const k of ['source_line','uin','serial_number','document_line'])delete copy[k];add(copy).querySelector('[data-field="quantity"]')?.focus()});el.querySelector('[data-rm]')?.addEventListener('click',()=>{if(rows.size<=1){alert('Keep at least one merchandise line.');return}rows.delete(el);el.remove()});
  return el
 }
 if(!editing){const datalist=document.createElement('datalist');datalist.id='fb-uom-list';datalist.innerHTML=['EA','PCS','CTN','BOX','PLT','KG','LB','SET','M','L','M2','M3'].map(x=>'<option value="'+x+'">').join('');host.before(datalist)}
 for(const v of initial.length?initial:[{}])add(v);
 return {add,read:()=>[...rows.values()].map(r=>({...r.values})),size:()=>rows.size}
}
