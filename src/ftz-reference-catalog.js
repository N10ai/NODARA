import {supabase} from './supabase-client.js';
import {COUNTRY_CODES} from './ftz-reference-countries.js?v=20261230-ftzrefs1';
const clean=v=>String(v??'').trim(),checked=r=>{if(r.error)throw Error(r.error.message);return r.data};
export const REFERENCE_GROUPS=[
 ['FTZ_MANUFACTURER','Manufacturers','Manufacturer ID (MID)','Manufacturer name',['address','country']],
 ['FTZ_HTS','HTS codes','HTS code','Tariff description',[]],
 ['FTZ_COUNTRY','Countries of origin','Country code','Country name',[]],
 ['FTZ_OWN_SITE','Our FTZ facilities','Site identifier','Facility name',['address','firms_code','zone_code','port_code']],
 ['FTZ_SITE','Other FTZ facilities','Site identifier','Facility name',['address','firms_code','zone_code','port_code']],
 ['FTZ_PARTY','Shippers / consignees','Reference / name','Party name',['address','contact','email','phone']],
 ['FTZ_CARRIER','Carriers','Carrier code / SCAC','Carrier name',['address','contact','email','phone','scac','bond_reference']],
 ['FTZ_UOM','Units of measure','UOM code','Description',[]],
 ['FTZ_CURRENCY','Currencies','Currency code','Description',[]],
 ['FTZ_PACKAGE','Packaging','Package code','Description',[]],
 ['FTZ_PORT','CBP ports','Port code','Port name',[]],
 ['FTZ_DOCUMENT_TYPE','Withdrawal documents','Document type','Description',[]],
 ['FTZ_ENTRY_CLASS','In-bond entry classes','Class / entry type','Description',[]]
];
const fields={address:'Full address',country:'Country',firms_code:'FIRMS code',zone_code:'FTZ zone / subzone / site code',port_code:'CBP port code',contact:'Contact',email:'Email',phone:'Phone',scac:'SCAC',bond_reference:'Carrier bond reference'};
const config=k=>REFERENCE_GROUPS.find(g=>g[0]===k);
const common={
 FTZ_UOM:[['EA','Each'],['CTN','Carton'],['BOX','Box'],['PLT','Pallet'],['KG','Kilogram'],['LB','Pound'],['SET','Set'],['M','Meter'],['L','Liter'],['M2','Square meter'],['M3','Cubic meter']],
 FTZ_CURRENCY:[['USD','US dollar'],['EUR','Euro'],['CAD','Canadian dollar'],['MXN','Mexican peso'],['CNY','Chinese yuan'],['GBP','British pound'],['JPY','Japanese yen']],
 FTZ_DOCUMENT_TYPE:[['7512','In-bond transportation'],['7501','Entry summary'],['PTT','Permit to transfer'],['OTHER','Other document']],
 FTZ_PACKAGE:[['CTN','Carton'],['BOX','Box'],['PLT','Pallet'],['CRATE','Crate'],['BAG','Bag'],['DRUM','Drum'],['LOOSE','Loose']]
};
let displayNames;
try{displayNames=new Intl.DisplayNames(['en'],{type:'region'})}catch{}
export const countryName=code=>{try{return displayNames?.of(code)||code}catch{return code}};
export const normalizeCode=(kind,code)=>['FTZ_MANUFACTURER','FTZ_COUNTRY','FTZ_UOM','FTZ_CURRENCY','FTZ_PACKAGE','FTZ_CARRIER'].includes(kind)?clean(code).toUpperCase():clean(code);
const standard=kind=>(kind==='FTZ_COUNTRY'?COUNTRY_CODES.map(c=>[c,countryName(c)]):common[kind]||[]).map(([code,label])=>({code,label,metadata:{},standard:true}));
const fmtAddress=a=>[a.line1,a.line2,[a.city,a.state_region,a.postal_code].filter(Boolean).join(' '),a.country_code].filter(Boolean).join(', ');
export function createReferenceCatalog({org,h}){
 const {esc,field,section,table,modal,info,errorBox,empty,pager,runButton,chip}=h;
 const call=(b,fn,host)=>b.onclick=runButton(b,fn,e=>host.innerHTML=errorBox(e));
 const base=k=>supabase.from('organization_reference_options').select('*',{count:'exact'}).eq('organization_id',org).eq('option_group',k).eq('active',true);
 const queryTerm=s=>clean(s).replace(/[^\p{L}\p{N}_.\- /&@]/gu,'').slice(0,120);
 const lookupCache=new Map();
 async function saved(kind,term='',off=0,limit=24){
  const q=queryTerm(term);let x=base(kind);if(q)x=x.or('code.ilike.%'+q+'%,label.ilike.%'+q+'%');
  const res=await x.order('sort_order').order('label').order('id').range(off,off+limit-1);return {rows:checked(res)||[],count:res.count||0}
 }
 async function lookup(kind,term){
  const q=queryTerm(term),key=kind+'|'+q.toLowerCase(),now=Date.now(),pre=lookupCache.get(key);
  if(pre&&now-pre.at<20000)return pre.rows;
  const [rs,own]=await Promise.all([saved(kind,q,0,20),kind==='FTZ_SITE'?saved('FTZ_OWN_SITE',q,0,12):Promise.resolve({rows:[]})]),rows=[...rs.rows,...own.rows];
  const baseChoices=standard(kind).filter(x=>!q||(x.code+' '+x.label).toLowerCase().includes(q.toLowerCase()));
  const found=rows.map(r=>kind==='FTZ_COUNTRY'&&r.label===r.code&&COUNTRY_CODES.includes(r.code)?{...r,label:countryName(r.code)}:r);
  const seen=new Set(found.map(x=>x.code.toUpperCase()));for(const r of baseChoices)if(found.length<24&&!seen.has(r.code.toUpperCase())){found.push(r);seen.add(r.code.toUpperCase())}
  if(['FTZ_PARTY','FTZ_CARRIER'].includes(kind)&&q){
   const e=await supabase.from('entities').select('id,name,code,roles,email,phone').eq('organization_id',org).or('name.ilike.%'+q+'%,code.ilike.%'+q+'%').limit(12);
   for(const x of checked(e)||[])if(!found.some(y=>y.label.toLowerCase()===x.name.toLowerCase()))found.push({code:x.code||x.name,label:x.name,entity_id:x.id,metadata:{email:x.email||'',phone:x.phone||''},entity:true});
  }
  lookupCache.set(key,{at:now,rows:found});return found
 }
 async function entityAddress(row){
  if(!row.entity_id)return row;
  const r=await supabase.from('entity_addresses').select('id,name,line1,line2,city,state_region,postal_code,country_code,is_primary,formatted_address').eq('organization_id',org).eq('entity_id',row.entity_id).eq('active',true).order('is_primary',{ascending:false}).limit(25);
  const addresses=checked(r)||[];
  if(!addresses.length)return row;
  if(addresses.length===1)return {...row,metadata:{...row.metadata,address:addresses[0].formatted_address||fmtAddress(addresses[0])}};
  return new Promise(resolve=>{
   const {d,$:q,close}=modal('Choose address',row.label,'<div class="fb-reference-list">'+addresses.map((a,i)=>'<button data-addr="'+i+'"><b>'+esc(a.name||'Address')+'</b><small>'+esc(a.formatted_address||fmtAddress(a))+'</small></button>').join('')+'</div><footer class="fc-dialog-actions"><button data-skip>Use name only</button></footer>');
   const finish=x=>{resolve(x);close()};d.querySelector('[data-close]').onclick=()=>finish(row);d.addEventListener('cancel',()=>resolve(row),{once:true});q('[data-skip]').onclick=()=>finish(row);d.querySelectorAll('[data-addr]').forEach(b=>b.onclick=()=>{const a=addresses[+b.dataset.addr];finish({...row,metadata:{...row.metadata,address:a.formatted_address||fmtAddress(a)}})})
  })
 }
 function edit(kind,seed={},done=()=>{}){
  const g=config(kind);if(!g)return;const existing=!!seed.id,m=seed.metadata||{};
  const {d,$:q,close}=modal(existing?'Edit saved record':'Save new reference',g[1],`<div class="fc-fields">${field('fb-ref-code',g[2],seed.code||'',existing?'readonly':'autocomplete="off"')}${field('fb-ref-label',g[3],seed.label===seed.code?'':seed.label||'')}${g[4].map(k=>field('fb-ref-'+k,fields[k],m[k]||'')).join('')}</div>${kind==='FTZ_OWN_SITE'?'<label class="fc-check"><input type="checkbox" data-default '+(seed.sort_order===0?'checked':'')+'> Preferred facility for new reports</label>':''}${kind==='FTZ_HTS'||kind==='FTZ_MANUFACTURER'?info('Save the code and verified description or identity from your records. NODARA does not assign a tariff classification or calculate a MID for you.'):''}<div data-error></div><footer class="fc-dialog-actions"><button data-cancel>Cancel</button><button data-save class="fc-primary">Save & use</button></footer>`);
  q('[data-cancel]').onclick=close;call(q('[data-save]'),async()=>{
   const code=normalizeCode(kind,q('#fb-ref-code').value),label=clean(q('#fb-ref-label').value)||code;if(!code||code.length>200||label.length>500)throw Error('Enter a code or reference (up to 200 characters).');if(kind==='FTZ_COUNTRY'&&!/^[A-Z]{2}$/.test(code))throw Error('Use a two-letter country code.');if(kind==='FTZ_CURRENCY'&&!/^[A-Z]{3}$/.test(code))throw Error('Use a three-letter currency code.');
   const metadata={...m,source:'USER_SAVED'};for(const k of g[4])metadata[k]=clean(q('#fb-ref-'+k).value);const payload={organization_id:org,option_group:kind,code,label,metadata,active:true,updated_at:new Date().toISOString(),sort_order:q('[data-default]')?.checked?0:100};
   if(existing){delete payload.code;delete payload.organization_id;delete payload.option_group}
   const res=existing?await supabase.from('organization_reference_options').update(payload).eq('organization_id',org).eq('option_group',kind).eq('id',seed.id).select('*').single():await supabase.from('organization_reference_options').insert(payload).select('*').single();
   if(res.error?.code==='23505')throw Error('This code is already saved. Choose it from the list or edit the saved record.');const record=checked(res);lookupCache.clear();close();await done(record)
  },q('[data-error]'));
 }
 function picker(input,kind,{onSelect=()=>{},valueFor=r=>r.code,resolveAddress=false}={}){
  if(!input||input.readOnly||!config(kind))return;const label=input.closest('label')||input;const wrapper=document.createElement('div');wrapper.className='fb-ref-wrap';label.before(wrapper);wrapper.append(label);const pop=document.createElement('div');pop.className='fb-ref-pop';pop.hidden=true;wrapper.append(pop);input.autocomplete='off';let seq=0,timer;
  const hide=()=>{++seq;pop.hidden=true};
  const selected=async r=>{try{const row=resolveAddress?await entityAddress(r):r;input.value=valueFor(row);input.dispatchEvent(new Event('input',{bubbles:true}));clearTimeout(timer);onSelect(row);input.dispatchEvent(new Event('change',{bubbles:true}));hide()}catch(e){pop.innerHTML=errorBox(e.message)}};
  async function load(){
   const me=++seq,term=input.value;pop.hidden=false;pop.innerHTML='<small>Looking up saved records…</small>';
   try{const rows=await lookup(kind,term);if(seq!==me||!input.isConnected)return;
    pop.innerHTML=(rows.length?rows.map((r,i)=>`<button type="button" data-ref-match="${i}"><div><b>${esc(r.label||r.code)}</b><small>${esc(r.code!==r.label?r.code:'' )}${r.metadata?.firms_code?' · FIRMS '+esc(r.metadata.firms_code):''}</small></div><small>${r.entity?'Entity':r.standard?'Standard':r.metadata?.source==='FTZ_OBSERVED'?'From admission':'Saved'}</small></button>`).join(''):'<small>No matching saved records. You can type or create one.</small>')+'<button type="button" data-new-ref class="fb-ref-new">＋ Create / save new</button>';
    pop.querySelectorAll('[data-ref-match]').forEach(b=>b.onclick=()=>selected(rows[+b.dataset.refMatch]));pop.querySelector('[data-new-ref]').onclick=()=>{hide();edit(kind,{code:normalizeCode(kind,term),label:term},selected)};
   }catch(e){if(seq===me&&input.isConnected)pop.innerHTML='<small>Saved records unavailable. You can still enter the value manually.</small>'}
  }
  input.addEventListener('focus',load);input.addEventListener('input',()=>{clearTimeout(timer);timer=setTimeout(load,220)});input.addEventListener('blur',()=>setTimeout(()=>{if(!wrapper.contains(document.activeElement))hide()},170));
  pop.addEventListener('pointerdown',e=>e.preventDefault());input.addEventListener('keydown',e=>{if(e.key==='Escape'){hide();e.stopPropagation()}});
  return {hide}
 }
 function manager(initial='FTZ_MANUFACTURER'){
  const {d,$:q,close}=modal('Saved FTZ data','REFERENCE LIBRARY',`<div class="fb-ref-nav">${REFERENCE_GROUPS.map(([k,l])=>'<button data-kind="'+k+'">'+esc(l)+'</button>').join('')}</div><div class="fc-actions" style="margin:10px 0">${field('fb-ref-search','Search saved data','','placeholder="Name, code, MID…"')}<button data-add-ref class="fc-primary">＋ New record</button></div><div data-reference-results>${empty('Loading saved references…')}</div><div data-error></div><footer class="fc-dialog-actions"><button data-done>Done</button></footer>`);d.classList.add('fb-wide-dialog');let kind=initial,seq=0,timer;const host=q('[data-reference-results]');
  async function load(off=0){const me=++seq;d.querySelectorAll('[data-kind]').forEach(b=>b.classList.toggle('active',b.dataset.kind===kind));try{const r=await saved(kind,q('#fb-ref-search').value,off,50);if(!d.isConnected||seq!==me)return;host.innerHTML=section(config(kind)[1],'Records learned from admissions remain suggestions until you verify or edit them.','')+table([{label:'Code',key:'code'},{label:'Name / description',key:'label'},{label:'Additional information',render:x=>esc([x.metadata?.address,x.metadata?.firms_code?'FIRMS '+x.metadata.firms_code:'',x.metadata?.zone_code].filter(Boolean).join(' · '))},{label:'Source',render:x=>chip(x.metadata?.source==='FTZ_OBSERVED'?'Observed':x.sort_order===0?'Preferred':'Saved',x.metadata?.source==='FTZ_OBSERVED'?'warn':'ok')}],r.rows,{rowAction:x=>'<button data-ref-edit="'+esc(x.id)+'">Edit</button>',emptyText:'No saved records yet.'})+'<footer data-page class="fc-pagination"></footer>';host.querySelectorAll('[data-ref-edit]').forEach(b=>b.onclick=()=>edit(kind,r.rows.find(x=>x.id===b.dataset.refEdit),()=>load(off)));pager(host,off,r.count,50,load)}catch(e){if(d.isConnected)host.innerHTML=errorBox(e.message)}}
  d.querySelectorAll('[data-kind]').forEach(b=>b.onclick=()=>{kind=b.dataset.kind;q('#fb-ref-search').value='';load()});q('#fb-ref-search').oninput=()=>{clearTimeout(timer);timer=setTimeout(load,200)};q('[data-add-ref]').onclick=()=>edit(kind,{},()=>load());q('[data-done]').onclick=close;load()
 }
 async function preferredSite(){const r=checked(await base('FTZ_OWN_SITE').order('sort_order').order('updated_at',{ascending:false}).limit(1));return r?.[0]||null}
 return {picker,manager,edit,lookup,saved,preferredSite,entityAddress}
}
