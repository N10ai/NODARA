import {supabase} from './supabase-client.js';
import {resolveUnitProfile,inputUnits,aggregateMeasures} from './cargo-table-core.js?v=20261228-unitprefs1';
const esc=x=>String(x??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const defaults={weight_unit:'LB',dimension_unit:'IN',volume_unit:'CBM'};
export async function loadUnitView(org,knownSystem=null){
 const session=await supabase.auth?.getSession?.().catch(()=>null),user=session?.data?.session?.user?.id||'workspace';
 const key='nodara:measurement-view:v1:'+org+':'+user;let choice={};
 try{choice=JSON.parse(localStorage.getItem(key)||'{}')||{}}catch{}
 let system=knownSystem;
 if(!system&&org)try{const r=await supabase.from('organization_unit_profiles').select('*').eq('organization_id',org).eq('is_default',true).maybeSingle();system=r.data||defaults}catch{}
 const profile=resolveUnitProfile(system||defaults,choice);
 return {key,system:system||defaults,choice,profile,input:inputUnits(profile,system||defaults)};
}
export function unitPicker(view){
 const v=view||{profile:resolveUnitProfile(defaults,{})},p=v.profile,label={SYSTEM:'System',METRIC:'Metric',IMPERIAL:'Imperial',BOTH:'Both',CUSTOM:'Custom'}[p.mode];
 const opts=(values,current)=>values.map(([k,l])=>'<option value="'+k+'" '+(k===current?'selected':'')+'>'+esc(l)+'</option>').join('');
 return '<details class="cargo-unit-picker" data-unit-picker><summary aria-label="Measurement units">↔ Units · '+label+'</summary><div class="cargo-unit-options"><label>Display system<select data-unit-mode>'+opts([['SYSTEM','Organization default'],['METRIC','Metric (kg, cm, m³)'],['IMPERIAL','Imperial (lb, in, ft³)'],['BOTH','Metric + imperial'],['CUSTOM','Custom']],p.mode)+'</select></label><div data-unit-custom '+(p.mode==='CUSTOM'?'':'hidden')+'><label>Gross weight<select data-unit-field="weight_unit">'+opts([['KG','kg'],['LB','lb'],['BOTH','Both']],p.weight_unit)+'</select></label><label>Dimensions<select data-unit-field="dimension_unit">'+opts([['CM','cm'],['IN','in'],['BOTH','Both']],p.dimension_unit)+'</select></label><label>Volume<select data-unit-field="volume_unit">'+opts([['CBM','m³'],['FT3','ft³'],['BOTH','Both']],p.volume_unit)+'</select></label><label>Volumetric & chargeable<select data-unit-field="chargeable_unit">'+opts([['KG','kg'],['LB','lb'],['BOTH','Both']],p.chargeable_unit)+'</select></label></div><small>Changes display only; saved cargo measurements are not modified. Preferences apply to your browser and workspace.</small><button type="button" data-unit-save>Apply units</button></div></details>';
}
export function bindUnitPicker(host,view,onChange){
 const picker=host.querySelector('[data-unit-picker]');if(!picker)return;
 const mode=picker.querySelector('[data-unit-mode]');mode.onchange=()=>picker.querySelector('[data-unit-custom]').hidden=mode.value!=='CUSTOM';
 picker.querySelector('[data-unit-save]').onclick=async()=>{const choice={mode:mode.value};for(const e of picker.querySelectorAll('[data-unit-field]'))choice[e.dataset.unitField]=e.value;
 try{localStorage.setItem(view.key,JSON.stringify(choice))}catch{}
 view.choice=choice;view.profile=resolveUnitProfile(view.system,choice);view.input=inputUnits(view.profile,view.system);await onChange(view)};
}
export function measureTotals(rows,view,rowOf,quantityOf,label='Cargo totals'){
 if(!rows.length)return '';const t=aggregateMeasures(rows,view?.profile||{},rowOf,quantityOf);
 return '<div class="cargo-measure-total" aria-label="'+esc(label)+'"><div><small>Gross weight</small><b>'+esc(t.weight)+'</b></div><div><small>Volume</small><b>'+esc(t.volume)+'</b></div><div><small>Volumetric weight</small><b>'+esc(t.volumetric)+'</b></div><div><small>Air chargeable</small><b>'+esc(t.chargeable)+'</b></div>'+(t.missingWeight||t.missingDimensions?'<small class="cargo-measure-warning">Partial totals · '+t.missingWeight+' missing weight · '+t.missingDimensions+' missing dimensions</small>':'')+'</div>';
}
