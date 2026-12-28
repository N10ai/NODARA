import {parseDelimited,sheetAt} from './wr-import-model.js?v=20261228-stockcore1';
export {parseDelimited,sheetAt};
const field=(key,label,aliases=[],group='Merchandise')=>({key,label,aliases,group});
export const FTZ_FIELDS=[
 field('admission_number','Admission number',['admission','214 number','ftz admission','zone admission','admission #'],'Admission'),
 field('source_reference','Admission source reference',['source ref','reference','bol','awb','master reference'],'Admission'),
 field('zone_status','Zone status',['ftz status','requested ftz status','status'],'Admission'),
 field('part_number','Part / SKU',['part number','part no','part #','pn','p/n','sku','item number','product code','item code']),
 field('description','Description',['commodity','product description','item description','cargo description','merchandise']),
 field('quantity','Inventory quantity',['qty','quantity','expected quantity','admitted quantity','pieces','units','qty received']),
 field('uom','Inventory UOM',['unit','unit of measure','quantity uom','base uom']),
 field('package_type','Package type',['package','packing type','package type']),
 field('lot_number','Lot / batch',['lot','lot no','lot #','batch','batch number'],'Traceability'),
 field('serial_number','Serial number',['serial','serial no','sn'],'Traceability'),
 field('uin','Supplier UIN / identifier',['uin','unique id','zone lot','unique identifier'],'Traceability'),
 field('hts','HTS / tariff classification',['hts code','htsus','hs code','tariff code','tariff'],'Customs'),
 field('origin','Country of origin',['coo','country of origin','origin country'],'Customs'),
 field('manufacturer_id','Manufacturer ID',['mid','manufacturer','manufacturer id'],'Customs'),
 field('unit_value','Customs value per inventory unit',['unit value','unit cost','unit price','customs unit value','price per unit'],'Value'),
 field('line_value','Total customs line value',['extended value','line total','total value','invoice total','line value','total customs value'],'Value'),
 field('currency','Currency',['currency code','ccy'],'Value'),
 field('value_reference','External value record reference',['value reference','valuation reference','financial record'],'Value'),
 field('invoice','Invoice #',['invoice number','invoice no','commercial invoice'],'Documents'),
 field('po','PO / order #',['purchase order','purchase order number','po number','po no','order number'],'Documents'),
 field('inbond','In-bond / 7512 #',['inbond number','in bond','in bond number','it number','7512','7512 number'],'Documents'),
 field('entry_number','Entry number',['7501','entry','customs entry'],'Documents'),
 field('bill_number','AWB / BOL #',['bill number','air waybill','bill of lading','hawb','hbl'],'Documents'),
 field('document_line','Supporting document line',['invoice line','214 line','source line'],'Documents'),
 field('notes','Notes',['remarks','comments'],'Documents')
];
const clean=v=>String(v??'').trim(),norm=v=>clean(v).toLowerCase().replace(/[^a-z0-9]+/g,' ').trim();
const lookup=new Map();for(const f of FTZ_FIELDS)for(const a of [f.key,f.label,...f.aliases])if(!lookup.has(norm(a)))lookup.set(norm(a),f.key);
const statuses={'PF':'PF','PRIVILEGED FOREIGN':'PF','NPF':'NPF','NONPRIVILEGED FOREIGN':'NPF','NON PRIVILEGED FOREIGN':'NPF','ZR':'ZR','ZONE RESTRICTED':'ZR','DOMESTIC':'DOMESTIC','D':'DOMESTIC'};
export const zone=v=>statuses[clean(v).toUpperCase().replace(/[-_]/g,' ')]||'';
const unitAliases={EACH:'EA',PIECES:'EA',PIECE:'EA',PCS:'EA',PC:'EA',UNITS:'EA',UNIT:'EA',CARTON:'CTN',CARTONS:'CTN',PALLET:'PLT',PALLETS:'PLT',BOXES:'BOX',KILOGRAMS:'KG',POUNDS:'LB'};
export function mapFTZ(headers,customFields=[]){const seen=new Set(),custom=new Map(customFields.map(k=>[norm(k),k]));return headers.map(h=>{let k=lookup.get(norm(h))||(custom.has(norm(h))?'custom:'+custom.get(norm(h)):clean(h).toLowerCase().startsWith('custom:')?'custom:'+clean(h).slice(7).trim():'');if(!k||seen.has(k))return '';seen.add(k);return k})}
export function decimal(v,format='dot'){const s=clean(v);if(!s)return '';const re=format==='comma'?/^\+?(?:\d+|\d{1,3}(?:\.\d{3})+)(?:,\d+)?$/:/^\+?(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d+)?$/;if(!re.test(s))return null;return (format==='comma'?s.replaceAll('.','').replace(',','.'):s.replaceAll(',','')).replace(/^\+/,'')}
export function validateFTZRow(raw,{register=false,numberFormat='dot',sourceRow=null,zoneStatus=null}={}){
 const errors=[],r={source_row:sourceRow,description:clean(raw.description),part_number:clean(raw.part_number),package_type:clean(raw.package_type).toUpperCase(),quantity:decimal(raw.quantity,numberFormat),uom:unitAliases[clean(raw.uom).toUpperCase()]||clean(raw.uom).toUpperCase(),details:{}};
 if(!r.description&&!r.part_number)errors.push('Part or description is required');
 if(r.quantity===null||!r.quantity||Number(r.quantity)<=0||!Number.isFinite(Number(r.quantity))||Number(r.quantity)>1e12)errors.push('Enter a positive quantity');
 if(!/^[A-Z0-9][A-Z0-9 ._-]{0,15}$/.test(r.uom))errors.push('Inventory UOM is required');
 if(register){r.admission_number=clean(raw.admission_number);r.source_reference=clean(raw.source_reference);r.zone_status=zone(raw.zone_status);if(!r.admission_number)errors.push('Admission number is required');if(!r.zone_status)errors.push('Select PF, NPF, ZR or Domestic')}
 else if(clean(raw.zone_status)){r.details.zone_status=zone(raw.zone_status);if(!r.details.zone_status)errors.push('Invalid zone status');else if(zoneStatus&&zoneStatus!==r.details.zone_status)errors.push('Zone status differs from the admission')}
 for(const k of ['lot_number','serial_number','uin','hts','origin','manufacturer_id','invoice','po','inbond','entry_number','bill_number','document_line','value_reference','notes'])if(clean(raw[k]))r.details[k]=clean(raw[k]);
 if(r.details.origin)r.details.origin=r.details.origin.toUpperCase();
 for(const k of ['unit_value','line_value'])if(clean(raw[k])){const v=decimal(raw[k],numberFormat);if(v===null||!Number.isFinite(Number(v))||Number(v)<0)errors.push('Invalid customs value');else r.details[k]=v}
 if(r.details.unit_value!==undefined&&r.details.line_value!==undefined)errors.push('Map either unit value or line total, not both');
 if(r.details.unit_value!==undefined||r.details.line_value!==undefined){r.details.currency=clean(raw.currency).toUpperCase();if(!/^[A-Z]{3}$/.test(r.details.currency))errors.push('Value needs a 3-letter currency')}
 const custom={};for(const [k,v] of Object.entries(raw))if(k.startsWith('custom:')&&clean(v)){const name=k.slice(7).trim();if(name&&name.length<=80&&!['__proto__','prototype','constructor'].includes(name))custom[name]=clean(v)}
 if(Object.keys(custom).length)r.details.custom=custom;
 if(Object.entries(r).some(([k,v])=>typeof v==='string'&&v.length>500)||JSON.stringify(r).length>18000)errors.push('One or more fields are too long');
 return {row:r,errors};
}
export function normalizeFTZ(sheet,mapping,options={}){
 const rows=[],errors=[],warnings=[],seenHeaders=new Set();for(const [i,k] of mapping.entries())if(k){if(seenHeaders.has(k))errors.push('Column '+(i+1)+': duplicate mapped field '+k);seenHeaders.add(k)}
 if(!seenHeaders.has('quantity')||!seenHeaders.has('uom')||!seenHeaders.has('part_number')&&!seenHeaders.has('description'))errors.push('Map quantity, UOM and part/description');
 if(options.register&&(!seenHeaders.has('admission_number')||!seenHeaders.has('zone_status')))errors.push('Map admission number and zone status');
 if(sheet.rows.length<1||sheet.rows.length>1000)errors.push('Import 1–1,000 merchandise rows');
 const groups=new Map(),totals=new Map();let missingValue=0;
 for(const item of sheet.rows){const raw=Object.create(null);mapping.forEach((key,i)=>{if(key)raw[key]=item.cells[i]??''});const result=validateFTZRow(raw,{...options,sourceRow:item.line});if(result.errors.length){errors.push('Row '+item.line+': '+result.errors.join('; '));continue}const r=result.row;rows.push(r);totals.set(r.uom,(totals.get(r.uom)||0)+Number(r.quantity));if(!r.details.unit_value&&!r.details.line_value&&!r.details.value_reference)missingValue++;
  if(options.register){const prev=groups.get(r.admission_number);if(prev&&(prev.zone_status!==r.zone_status||prev.source_reference&&r.source_reference&&prev.source_reference!==r.source_reference))errors.push('Row '+item.line+': inconsistent header for '+r.admission_number);else if(!prev)groups.set(r.admission_number,r)}
 }
 if(missingValue)warnings.push(missingValue+' line(s) lack customs value or external financial-record reference; resolve before posting.');
 return{rows,errors,warnings,totals:[...totals].map(([uom,quantity])=>({uom,quantity})),admissions:groups.size}
}
export function csvText(rows,columns){const safe=v=>{let t=v==null?'':typeof v==='object'?JSON.stringify(v):String(v);if(/^[=+@\-\t\r]/.test(t)&&!/^[-+]?\d+(\.\d+)?$/.test(t))t="'"+t;return '"'+t.replaceAll('"','""')+'"'};return '\uFEFF'+[columns.map(c=>safe(c.label||c.key)).join(','),...rows.map(r=>columns.map(c=>safe(typeof c.value==='function'?c.value(r):r[c.key])).join(','))].join('\r\n')}
