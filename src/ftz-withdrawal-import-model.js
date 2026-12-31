import {bookDate,sheetAt} from './ftz-book-model.js?v=20261230-ftzimport2';
import {decimal} from './ftz-import-model.js?v=20261228-ftzcore1';
const clean=v=>String(v??'').trim();
const norm=v=>clean(v).toLowerCase().replace(/[^a-z0-9]+/g,' ').trim();
const f=(key,label,aliases)=>({key,label,aliases});
export const WITHDRAWAL_FIELDS=[
 f('operation_number','Withdrawal number',['withdrawal','withdrawal no','withdrawal #','withdrawal id','withdrawal nbr','release number','release no','release #','cargo release','cr number','cr #','transaction number','transaction no','withdrawal reference']),
 f('operation_date','Withdrawal date',['withdrawal dt','withdrawn date','date withdrawn','release date','departure date','transaction date','movement date','date']),
 f('admission_number','Admission number',['admission','admission no','admission #','ftz admission number','zone admission number','214','214 #','cbp admission number','admission nbr']),
 f('source_line','Admission line ID',['admission line','admission line number','admission line no','admission line #','214 line','source line','admission detail line','original line']),
 f('part_number','Part number / SKU',['sku','item number','item no','part no','part #','part number','product code','item code']),
 f('uin','UIN',['unique identification number','unique identifier','unique inventory number']),
 f('lot_number','Lot number',['lot','lot no','lot #','batch number']),
 f('quantity','Withdrawn quantity',['withdrawal quantity','withdrawal qty','withdrawn qty','withdrawn quantity','released quantity','released qty','qty out','quantity out','quantity withdrawn','qty','quantity']),
 f('uom','Inventory UOM',['unit','uom','unit of measure','inventory unit','quantity uom','base uom']),
 f('reference','External authorization / reference',['reference','entry number','entry no','7512','7512 number','7501','7501 number','inbond','in bond','inbond number','authorization','authorization number','withdrawal entry doc number']),
 f('destination','Destination / consignee',['destination','destination name','consignee','recipient','ship to']),
 f('notes','Withdrawal notes',['transaction notes','withdrawal notes','header notes']),
 f('line_notes','Line notes',['notes','remarks','line comments','line notes','comments'])
];
const keys=new Set(WITHDRAWAL_FIELDS.map(f=>f.key));
const aliases=new Map();for(const f of WITHDRAWAL_FIELDS)for(const a of [f.key,f.label,...f.aliases])if(!aliases.has(norm(a)))aliases.set(norm(a),f.key);
export function mapWithdrawal(headers){
 const seen=new Set();return headers.map(h=>{const k=aliases.get(norm(h))||'';if(!k||seen.has(k))return '';seen.add(k);return k});
}
export function detectWithdrawalHeader(matrix){
 const first=Math.max(0,matrix.findIndex(r=>r.some(clean)));let best=first,score=0;
 for(let i=0;i<Math.min(30,matrix.length);i++){const m=new Set(mapWithdrawal(matrix[i]).filter(Boolean));if(!m.has('quantity')||!m.has('admission_number')&&!m.has('operation_number'))continue;const n=m.size+3*Number(m.has('operation_number'))+3*Number(m.has('admission_number'))+3*Number(m.has('operation_date'));if(n>score){best=i;score=n}}
 return best;
}
const ids=headers=>{const counts=new Map();return headers.map(h=>{const k=norm(h),n=(counts.get(k)||0)+1;counts.set(k,n);return k+'#'+n})};
export function withdrawalProfile(headers,mapping,format,carry){
 if(headers.length!==mapping.length||headers.length>120||mapping.some(k=>k&&!keys.has(k)))throw Error('Invalid column mapping.');
 return {version:1,columns:ids(headers).map((header,i)=>({header,field:mapping[i]})),numberFormat:format==='comma'?'comma':'dot',carry:!!carry};
}
export function applyWithdrawalProfile(headers,profile){
 if(profile?.version!==1||!Array.isArray(profile.columns))throw Error('Unsupported saved mapping.');
 const saved=new Map(profile.columns.filter(x=>typeof x.header==='string'&&(keys.has(x.field)||x.field==='')).map(x=>[x.header,x.field]));
 const names=ids(headers),reserved=new Set(names.map(x=>saved.get(x)).filter(Boolean)),used=new Set(),guessed=mapWithdrawal(headers);
 return {mapping:names.map((name,i)=>{const k=saved.has(name)?saved.get(name):reserved.has(guessed[i])?'':guessed[i];if(!k||used.has(k))return '';used.add(k);return k}),matched:names.filter(name=>saved.has(name)).length,numberFormat:profile.numberFormat==='comma'?'comma':'dot',carry:!!profile.carry};
}
const unitAliases={EACH:'EA',PIECES:'EA',PIECE:'EA',PCS:'EA',PC:'EA',UNITS:'EA',UNIT:'EA',CARTON:'CTN',CARTONS:'CTN',PALLET:'PLT',PALLETS:'PLT',BOXES:'BOX',KILOGRAMS:'KG',POUNDS:'LB'};
const lengths={operation_number:200,admission_number:200,source_line:200,part_number:300,uin:300,lot_number:300,reference:300,destination:300,notes:4000,line_notes:2000};
const headers=['operation_date','reference','destination','notes'];
export function normalizeWithdrawals(sheet,mapping,{defaults={},carry=false,numberFormat='dot',overrides=new Map(),today='',context=null}={}){
 const errors=[],entries=[],seen=new Set(),groups=new Map();let previous='',known={},carried=0;
 if(!sheet.rows.length||sheet.rows.length>1000)errors.push('Import 1–1,000 withdrawal lines. Split larger files by complete withdrawal.');
 for(const k of mapping){if(k&&seen.has(k))errors.push('Field mapped more than once: '+k);if(k)seen.add(k)}
 for(const item of sheet.rows){
  const raw=Object.fromEntries(WITHDRAWAL_FIELDS.map(f=>[f.key,'']));mapping.forEach((k,i)=>{if(keys.has(k))raw[k]=clean(item.cells[i])});
  let inherited=false;if(carry){const current=raw.operation_number;if(current&&current!==previous){previous=current;known={}}if(previous){if(!current){raw.operation_number=previous;inherited=true}for(const k of headers){if(raw[k])known[k]=raw[k];else if(known[k]){raw[k]=known[k];inherited=true}}}}
  if(inherited)carried++;
  for(const [k,v] of Object.entries(defaults))if(keys.has(k)&&!raw[k])raw[k]=clean(v);
  Object.assign(raw,overrides.get(item.line)||{});
  const row={...raw};row.operation_date=bookDate(row.operation_date);row.quantity=decimal(row.quantity,numberFormat);
  row.uom=unitAliases[clean(row.uom).toUpperCase()]||clean(row.uom).toUpperCase();
  const problems=[];
  if(!row.operation_number)problems.push('Withdrawal number required');
  if(!row.operation_date||today&&row.operation_date>today)problems.push('Valid non-future withdrawal date required');
  if(!row.admission_number)problems.push('Admission number required');
  if(context&&row.admission_number!==context.admission_number)problems.push('Use only admission '+context.admission_number+' in this case');
  if(!row.source_line&&!row.part_number&&!row.uin&&!row.lot_number)problems.push('Admission line ID, SKU, UIN or lot required');
  if(!row.quantity||!/^\d{1,13}(?:\.\d{1,6})?$/.test(row.quantity)||Number(row.quantity)<=0||Number(row.quantity)>1e12)problems.push('Valid positive quantity (up to 6 decimals) required');
  if(!/^[A-Z0-9][A-Z0-9 ._-]{0,15}$/.test(row.uom))problems.push('Inventory UOM required');
  for(const [k,n] of Object.entries(lengths))if(clean(row[k]).length>n)problems.push(k.replaceAll('_',' ')+' exceeds '+n+' characters');
  const entry={sourceRow:item.line,raw,row,errors:problems};entries.push(entry);
  if(row.operation_number){const group=groups.get(row.operation_number)||[];group.push(entry);groups.set(row.operation_number,group)}
 }
 for(const group of groups.values()){const header=r=>JSON.stringify([r.operation_date,r.reference,r.destination,r.notes]),original=header(group[0].row);if(group.some(e=>header(e.row)!==original))group.forEach(e=>e.errors.push('Rows of the same withdrawal must share date, reference, destination and header notes'))}
 for(const entry of entries)if(entry.errors.length)errors.push('Row '+entry.sourceRow+': '+entry.errors.join('; '));
 return {entries,rows:entries.filter(e=>!e.errors.length).map(e=>e.row),errors,carried,transactions:groups.size};
}
export function withdrawalBalanceRows(preview){
 const seen=new Set(),rows=[];
 for(const r of preview?.rows||[])if(r.line_id&&r.current_balance!==null&&r.current_balance!==undefined&&!seen.has(r.line_id)){
  seen.add(r.line_id);rows.push({...r,source_line:r.options?.[0]?.source_line||r.source_line})
 }
 return rows;
}
