// Exact release instruction mapping; no matching or inventory mutation in the browser.
import {parseDelimited,sheetAt} from './wr-import-model.js?v=20261228-stockcore1';
export {parseDelimited,sheetAt};
export const fields=[['item','Item code (SKU or part)'],['sku','SKU'],['part_number','Part number'],['quantity','Quantity'],['uom','UOM'],['wr','Warehouse receipt'],['handling','Pallet / box / handling unit'],['lot','Lot / batch'],['serial','Serial'],['reference','Order / PO / line reference']];
const alias={
 item:['item','item code','item number','product code','product number','code','article','material','product id'],
 sku:['sku','item sku','product sku','stock keeping unit'],
 part_number:['part number','part no','part','pn','p n','mpn','manufacturer part number'],
 quantity:['quantity','qty','release quantity','qty to release','requested quantity','order qty','order quantity','quantity ordered','units','pieces','pcs','ship quantity','qty ordered'],
 uom:['uom','unit','unit of measure','base uom','stock uom','qty uom'],
 wr:['wr','wr number','wr no','warehouse receipt','warehouse receipt number','receipt number','receipt'],
 handling:['handling','handling unit','handling unit code','handling unit id','pallet','pallet id','pallet number','pallet no','box','box id','carton','carton id','uin','package id','container id'],
 lot:['lot','lot number','lot no','batch','batch number'],
 serial:['serial','serial number','serial no','sn'],
 reference:['reference','customer reference','order','order number','po','po number','so','so number','invoice','invoice number','line reference']
};
export const normHeader=v=>String(v??'').trim().toLowerCase().replace(/[^a-z0-9]+/g,' ').trim();
export function suggestMapping(headers,saved={}){
 const used=new Set();return headers.map(h=>{const n=normHeader(h),f=saved[n]||Object.keys(alias).find(k=>alias[k].includes(n));if(!fields.some(([k])=>k===f)||used.has(f))return '';used.add(f);return f})
}
export const mappingConfig=(headers,mapping)=>Object.fromEntries(headers.map((h,i)=>[normHeader(h),mapping[i]]).filter(([h,k])=>h&&k));
export const emptyDemand=()=>Object.fromEntries(fields.map(([k])=>[k,'']));
export function normalizedNumber(v,locale='dot'){
 const text=String(v??'').trim();if(!text)return '';
 const re=locale==='comma'?/^(?:\d+|\d{1,3}(?:\.\d{3})+)(?:,\d+)?$/:/^(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d+)?$/;
 return re.test(text)?(locale==='comma'?text.replaceAll('.','').replace(',','.'):text.replaceAll(',','')):text;
}
export function mapOrder(sheet,mapping,locale='dot'){
 if(sheet.rows.length>250)throw Error('Maximum 250 order lines per plan. Split large orders into smaller releases.');
 const rows=sheet.rows.map(r=>{const x=emptyDemand();mapping.forEach((k,i)=>{if(k)x[k]=String(r.cells[i]??'').trim()});x.quantity=normalizedNumber(x.quantity,locale);x.uom=x.uom.toUpperCase();return x});
 return {rows,errors:validateOrder(rows)}
}
export function validateOrder(rows){
 if(!rows.length)return [{row:0,message:'Add at least one order line.'}];
 if(rows.length>250)return [{row:0,message:'Maximum 250 order lines.'}];
 return rows.flatMap((r,i)=>{const missing=!['item','sku','part_number','wr','handling','lot','serial'].some(k=>String(r[k]||'').trim()),q=String(r.quantity??'').trim(),u=String(r.uom??'').trim().toUpperCase(),errors=[];
 if(missing)errors.push('Enter an exact item, WR, handling unit, lot or serial.');
 if(!/^\d+(?:\.\d{1,6})?$/.test(q)||!Number.isFinite(Number(q))||Number(q)<=0||Number(q)>1e9)errors.push('Enter a positive quantity with up to six decimals.');
 if(!/^[A-Z0-9][A-Z0-9 ._/-]{0,29}$/.test(u))errors.push('Enter the stock UOM; no implicit conversions.');
 return errors.map(message=>({row:i+1,message}))})
}
export function extractDemands(ex){
 const refs=ex?.references||[],v=[...new Set(refs.map(x=>String(x.value||'').trim()).filter(Boolean))],reference=v.length===1?v[0]:'';
 const rows=(ex?.cargo||[]).map(x=>({...emptyDemand(),sku:String(x.sku||''),part_number:String(x.part_number||''),quantity:x.quantity==null?'':String(x.quantity),uom:String(x.uom||'').toUpperCase(),lot:x.lot||'',serial:x.serial||'',reference}));
 return {rows,errors:validateOrder(rows),warnings:[...(ex?.warnings||[]),'AI suggestions are not a release instruction until you review every line and quantity.']}
}
export const safeCSV=v=>{let s=String(v??'');if(/^[=+\-@\t\r]/.test(s)&&!/^[-+]?\d+(?:\.\d+)?$/.test(s))s="'"+s;return '"'+s.replaceAll('"','""')+'"'}
