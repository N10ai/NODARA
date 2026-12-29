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
export function displayMeasures(c={},quantity=c.quantity,profile={}){
 const m=cargoMetrics(c,quantity);
 const wu=String(profile.weight_unit||c.metadata?.input_weight_unit||'LB').toUpperCase()==='KG'?'KG':'LB';
 const du=String(profile.dimension_unit||c.metadata?.input_dimension_unit||'IN').toUpperCase()==='CM'?'CM':'IN';
 const vu=String(profile.volume_unit||'CBM').toUpperCase(), ft=vu==='FT3'||vu==='CFT';
 const weight=v=>v==null?'—':formatNum(wu==='KG'?v/LB_PER_KG:v)+' '+wu.toLowerCase();
 return {dimensions:m.dims.every(x=>x!=null&&x>0)?m.dims.map(x=>formatNum(x*(du==='CM'?IN_TO_CM:1))).join(' × ')+' '+du.toLowerCase():'—',weight:weight(m.grossLb),volume:m.volumeM3==null?'—':formatNum(m.volumeM3*(ft?35.3146667215:1),3)+' '+(ft?'ft³':'m³'),volumetric:weight(m.volLb),chargeable:weight(m.chargeableLb)};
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
