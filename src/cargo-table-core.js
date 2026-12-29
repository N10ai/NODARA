// Shared cargo measurement and table preferences; stored weights remain lb and dimensions in.
export const LB_PER_KG=2.2046226218487757, IN_TO_CM=2.54, AIR_DIVISOR_CM3=6000;
const number=v=>v==null||v===''?null:(Number.isFinite(Number(v))&&Number(v)>=0?Number(v):null);
export const formatNum=(v,d=2)=>v==null?'—':Number(v).toLocaleString(undefined,{maximumFractionDigits:d});
export function cargoMetrics(c={},quantity=c.quantity){
 const q=number(quantity)??0, full=number(c.quantity)??q, fraction=full>0?Math.min(1,q/full):0;
 const entered=number(c.weight_lb), dims=[c.length_in,c.width_in,c.height_in].map(number);
 const wb=c.gross_weight_basis||(c.metadata?.weight_basis==='EACH'?'PER_UNIT':'LINE_TOTAL');
 const db=c.dimension_basis||'PER_UNIT';
 const grossLb=entered==null?null:entered*(wb==='PER_UNIT'?q:fraction);
 const in3=dims.every(x=>x!=null&&x>0)?dims.reduce((a,v)=>a*v,1)*(db==='PER_UNIT'?q:fraction):null;
 const volumeM3=in3==null?null:in3*IN_TO_CM**3/1e6;
 const volKg=volumeM3==null?null:volumeM3*1e6/AIR_DIVISOR_CM3;
 const grossKg=grossLb==null?null:grossLb/LB_PER_KG;
 const chargeableKg=grossKg==null?volKg:volKg==null?grossKg:Math.max(grossKg,volKg);
 return {grossLb,grossKg,volumeM3,volKg,volLb:volKg==null?null:volKg*LB_PER_KG,chargeableKg,chargeableLb:chargeableKg==null?null:chargeableKg*LB_PER_KG,dims,wb,db};
}
export const FT3_PER_M3=35.31466672148859;
const valid=(v,options,otherwise)=>options.includes(String(v||'').toUpperCase())?String(v).toUpperCase():otherwise;
const unitVolume=v=>['FT3','CFT','FT³'].includes(String(v||'').toUpperCase())?'FT3':'CBM';
export function resolveUnitProfile(system={},choice={}){
 const sys={weight_unit:valid(system.weight_unit,['KG','LB'],'LB'),dimension_unit:valid(system.dimension_unit,['CM','IN'],'IN'),volume_unit:unitVolume(system.volume_unit),chargeable_unit:valid(system.chargeable_unit||system.weight_unit,['KG','LB'],'LB'),rounding:system.rounding||{}};
 const mode=valid(choice.mode,['SYSTEM','METRIC','IMPERIAL','BOTH','CUSTOM'],'SYSTEM');
 if(mode==='METRIC')return {...sys,mode,weight_unit:'KG',dimension_unit:'CM',volume_unit:'CBM',chargeable_unit:'KG'};
 if(mode==='IMPERIAL')return {...sys,mode,weight_unit:'LB',dimension_unit:'IN',volume_unit:'FT3',chargeable_unit:'LB'};
 if(mode==='BOTH')return {...sys,mode,weight_unit:'BOTH',dimension_unit:'BOTH',volume_unit:'BOTH',chargeable_unit:'BOTH'};
 if(mode==='CUSTOM')return {...sys,mode,weight_unit:valid(choice.weight_unit,['KG','LB','BOTH'],sys.weight_unit),dimension_unit:valid(choice.dimension_unit,['CM','IN','BOTH'],sys.dimension_unit),volume_unit:valid(choice.volume_unit,['CBM','FT3','BOTH'],sys.volume_unit),chargeable_unit:valid(choice.chargeable_unit,['KG','LB','BOTH'],sys.chargeable_unit)};
 return {...sys,mode};
}
export function inputUnits(profile={},system={}){return {weight_unit:profile.weight_unit==='BOTH'?valid(system.weight_unit,['KG','LB'],'LB'):valid(profile.weight_unit,['KG','LB'],'LB'),dimension_unit:profile.dimension_unit==='BOTH'?valid(system.dimension_unit,['CM','IN'],'IN'):valid(profile.dimension_unit,['CM','IN'],'IN')}}
const precision=(p,k,f)=>Number.isInteger(p?.rounding?.[k])?Math.min(6,Math.max(0,p.rounding[k])):f;
export function formatWeight(lb,unit='LB',d=2){if(lb==null)return '—';const kg=formatNum(lb/LB_PER_KG,d)+' kg',imp=formatNum(lb,d)+' lb';return unit==='BOTH'?kg+' / '+imp:unit==='KG'?kg:imp}
export function formatVolume(m3,unit='CBM',d=3){if(m3==null)return '—';const m=formatNum(m3,d)+' m³',f=formatNum(m3*FT3_PER_M3,d)+' ft³';return unit==='BOTH'?m+' / '+f:unitVolume(unit)==='FT3'?f:m}
export function formatDimensions(dims,unit='IN',d=2){if(!dims?.every(x=>x!=null&&x>0))return '—';const cm=dims.map(x=>formatNum(x*IN_TO_CM,d)).join(' × ')+' cm',ins=dims.map(x=>formatNum(x,d)).join(' × ')+' in';return unit==='BOTH'?cm+' / '+ins:unit==='CM'?cm:ins}
export function displayMeasures(c={},quantity=c.quantity,profile={}){
 const m=cargoMetrics(c,quantity),wu=valid(profile.weight_unit||c.metadata?.input_weight_unit,['KG','LB','BOTH'],'LB'),du=valid(profile.dimension_unit||c.metadata?.input_dimension_unit,['CM','IN','BOTH'],'IN'),vu=valid(profile.volume_unit,['CBM','FT3','CFT','BOTH'],'CBM'),cu=valid(profile.chargeable_unit,['KG','LB','BOTH'],wu),wd=precision(profile,'weight',2);
 return {dimensions:formatDimensions(m.dims,du,precision(profile,'dimension',2)),weight:formatWeight(m.grossLb,wu,wd),volume:formatVolume(m.volumeM3,vu,precision(profile,'volume',3)),volumetric:formatWeight(m.volLb,cu,wd),chargeable:formatWeight(m.chargeableLb,cu,wd)};
}
// Rows must represent one physical level (outer cargo or explicitly allocated stock) to avoid packaging double counts.
export function aggregateMeasures(rows,profile={},rowOf=x=>x,quantityOf=x=>rowOf(x).quantity){
 const m=rows.map(x=>cargoMetrics(rowOf(x),quantityOf(x))),sum=k=>{const vals=m.map(v=>v[k]).filter(v=>v!=null);return vals.length?vals.reduce((a,b)=>a+b,0):null},gross=sum('grossLb'),volume=sum('volumeM3'),vol=sum('volLb'),chg=gross==null?vol:vol==null?gross:Math.max(gross,vol),wu=valid(profile.weight_unit,['LB','KG','BOTH'],'LB'),cu=valid(profile.chargeable_unit,['LB','KG','BOTH'],wu),wd=precision(profile,'weight',2);
 return {weight:formatWeight(gross,wu,wd),volume:formatVolume(volume,profile.volume_unit||'CBM',precision(profile,'volume',3)),volumetric:formatWeight(vol,cu,wd),chargeable:formatWeight(chg,cu,wd),missingWeight:m.filter(x=>x.grossLb==null).length,missingDimensions:m.filter(x=>x.volumeM3==null).length,count:m.length};
}
const key=scope=>'nodara:cargo-columns:v1:'+scope;
export function getColumns(scope,defs,storage=globalThis.localStorage){
 let saved;try{saved=JSON.parse(storage?.getItem(key(scope))||'null')}catch{}
 const existing=new Set(defs.map(c=>c.key)),order=[...new Set([...(Array.isArray(saved?.order)?saved.order:[]),...defs.map(c=>c.key)].filter(k=>existing.has(k)))];
 const hidden=new Set(Array.isArray(saved?.hidden)?saved.hidden:defs.filter(c=>c.default===false).map(c=>c.key));
 return order.map(k=>({...defs.find(c=>c.key===k),visible:!hidden.has(k)||!!defs.find(c=>c.key===k)?.required}));
}
export function changeColumns(scope,defs,action,storage=globalThis.localStorage){
 let cols=getColumns(scope,defs,storage);
 if(action.kind==='reset'){try{storage?.removeItem(key(scope))}catch{}return getColumns(scope,defs,storage)}
 const i=cols.findIndex(c=>c.key===action.key);if(i<0)return cols;
 if(action.kind==='toggle'&&!cols[i].required)cols[i].visible=!!action.visible;
 if(action.kind==='move'){const j=i+action.direction;if(j>=0&&j<cols.length)[cols[i],cols[j]]=[cols[j],cols[i]]}
 try{storage?.setItem(key(scope),JSON.stringify({order:cols.map(c=>c.key),hidden:cols.filter(c=>!c.visible).map(c=>c.key)}))}catch{}
 return cols;
}
const escape=s=>String(s??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
export function columnPicker(scope,defs){
 const columns=getColumns(scope,defs);return `<details class="cargo-column-picker" data-column-scope="${escape(scope)}"><summary aria-label="Customize cargo columns">☷ Columns</summary><div class="cargo-column-options"><b>Visible columns</b>${columns.map((c,i)=>`<div><label><input data-column-toggle="${escape(c.key)}" type="checkbox" ${c.visible?'checked':''} ${c.required?'disabled':''}> ${escape(c.label)}</label><button data-column-up="${escape(c.key)}" aria-label="Move ${escape(c.label)} up" ${i===0?'disabled':''}>↑</button><button data-column-down="${escape(c.key)}" aria-label="Move ${escape(c.label)} down" ${i===columns.length-1?'disabled':''}>↓</button></div>`).join('')}<button data-column-reset>Reset columns</button></div></details>`;
}
export function bindColumnPicker(host,scope,defs,onChange){
 const node=host.querySelector('[data-column-scope="'+scope+'"]');if(!node)return;
 const apply=async action=>{changeColumns(scope,defs,action);await onChange();const next=host.querySelector('[data-column-scope="'+scope+'"]');if(next)next.open=true};
 node.querySelectorAll('[data-column-toggle]').forEach(e=>e.onchange=()=>apply({kind:'toggle',key:e.dataset.columnToggle,visible:e.checked}));
 node.querySelectorAll('[data-column-up]').forEach(e=>e.onclick=()=>apply({kind:'move',key:e.dataset.columnUp,direction:-1}));
 node.querySelectorAll('[data-column-down]').forEach(e=>e.onclick=()=>apply({kind:'move',key:e.dataset.columnDown,direction:1}));
 node.querySelector('[data-column-reset]').onclick=()=>apply({kind:'reset'});
}
export const measurementColumns=[{key:'dimensions',label:'L × W × H'},{key:'weight',label:'Gross weight'},{key:'volume',label:'Volume'},{key:'chargeable',label:'Air chargeable',default:false},{key:'volumetric',label:'Volumetric weight',default:false}];
export function productKey(x){return x.product_key||((x.inventory_item_id||String(x.part_number||x.sku||x.cargo_id||x.id).trim().toLowerCase())+':'+String(x.uom||'EA').toUpperCase())}
export function reserveQuantity(rows,desired,selected=new Map()){
 let remaining=Number(desired);if(!Number.isFinite(remaining)||remaining<=0)throw Error('Enter a positive quantity.');
 const plan=[];for(const row of rows){if(remaining<=1e-8)break;const available=Math.max(0,Number(row.allocatable||0)),already=Number(selected.get(row.cargo_id)?.qty||0),take=Math.min(remaining,Math.max(0,available-already));if(take>0){plan.push({row,qty:already+take});remaining-=take}}
 return {plan,remaining:Math.max(0,remaining)};
}
