import {FTZ_FIELDS,mapFTZ,validateFTZRow,zone,decimal,csvText,parseDelimited,sheetAt} from './ftz-import-model.js?v=20261228-ftzcore1';
export {csvText,parseDelimited,sheetAt};
const clean=v=>String(v??'').trim();
const norm=v=>clean(v).toLowerCase().replace(/[^a-z0-9]+/g,' ').trim();
export const BOOK_FIELDS=[
 {key:'admission_number',label:'Admission number',aliases:['ftz admission no','admission no','zone admission number','214 #','214','ftz admission number','cbp admission number','admission reference','admission id','ftz admission #','admission nbr','zone admission #']},
 {key:'source_line',label:'Admission line / unique source ID',aliases:['line','line #','line no','line number','admission line','admission line number','214 line','item line','line id','source line','detail line','line item','line item number','line nbr','item sequence']},
 {key:'admission_date',label:'Admission date',aliases:['date','admitted date','date admitted','date of admission','admission dt','214 date','receipt date','admission dt','admit date','admitted on']},
 {key:'customer',label:'Customer / owner',aliases:['customer name','customer','owner','client','consignee','account']},
 {key:'zone_site',label:'Zone site',aliases:['site','ftz site','zone','zone number','zone id','zone site number']},
 ...FTZ_FIELDS.filter(f=>f.key!=='admission_number'),
 {key:'cbp_reference',label:'CBP / e214 reference',aliases:['e214','cbp 214','cbp reference','cbp number']},
 {key:'ptt',label:'PTT reference',aliases:['ptt','ptt number','ptt #','permit to transfer']},
 {key:'warehouse_receipt',label:'External warehouse receipt',aliases:['wr','wr number','warehouse receipt','receipt number']},
 {key:'history_ref',label:'Prior history / tally reference',aliases:['history','history reference','tally reference']},
 {key:'hts_description',label:'HTS description',aliases:['tariff description','classification description']},
 {key:'manufacturer_name',label:'Manufacturer name',aliases:['supplier manufacturer','manufacturer name']},
 {key:'manufacturer_address',label:'Manufacturer address',aliases:['manufacturer address']},
 {key:'so',label:'Sales order / SO',aliases:['so','sales order','sales order number']},
 {key:'unit_weight',label:'Weight per inventory unit',aliases:['unit weight','weight per unit','weight each','unit mass']},
 {key:'weight_uom',label:'Unit weight UOM',aliases:['weight uom','weight unit','mass unit','weight units']},
 {key:'weight_type',label:'Unit weight basis',aliases:['weight type','weight basis','gross or net']},
 {key:'tally_in_reference',label:'Tally-in reference',aliases:['tally in','tally in reference','tally-in number']},

];
const alias=new Map();for(const f of BOOK_FIELDS)for(const val of [f.key,f.label,...(f.aliases||[])])if(!alias.has(norm(val)))alias.set(norm(val),f.key);
export function mapBook(headers){
 const base=mapFTZ(headers),seen=new Set();
 return headers.map((h,i)=>{const k=alias.get(norm(h))||base[i]||'';if(!k||seen.has(k))return '';seen.add(k);return k});
}
export function bookDate(value){
 let s=clean(value);if(!s)return '';
 // Native XLSX cells can contain serial-day numbers; require an explicit date string rather than guessing workbook date system.
 let m=s.match(/^(\d{4})-(\d{2})-(\d{2})(?:T\d{2}:\d{2}.*)?$/);
 if(!m){const us=s.match(/^(\d{1,2})\/(\d{1,2})\/(\d{4})$/);if(us)m=[us[0],us[3],us[1].padStart(2,'0'),us[2].padStart(2,'0')];}
 if(!m)return '';
 const iso=m.slice(1,4).join('-'),d=new Date(iso+'T00:00:00Z');
 return Number.isFinite(+d)&&d.toISOString().slice(0,10)===iso?iso:'';
}
export function normalizeBook(sheet,mapping,defaults={}){
 const rows=[],errors=[],warnings=[],seen=new Set(),keys=new Set(),counts=new Map();
 if(sheet.rows.length<1||sheet.rows.length>1000)errors.push('Import 1–1,000 merchandise lines.');
 mapping.forEach(k=>{if(k&&keys.has(k))errors.push('A field is mapped more than once: '+k);if(k)keys.add(k)});
 let seq=new Map();
 for(const item of sheet.rows){
  const raw=Object.create(null);mapping.forEach((k,i)=>{if(k)raw[k]=clean(item.cells[i])});
  for(const [k,v] of Object.entries(defaults))if(!raw[k])raw[k]=v;
  const a=clean(raw.admission_number);counts.set(a,(counts.get(a)||0)+1);
  const source=clean(raw.source_line);
  const zoneRaw=clean(raw.zone_status);
  const validated=validateFTZRow({...raw,zone_status:''},{numberFormat:defaults.numberFormat||'dot',sourceRow:item.line});
  const row={...validated.row,admission_number:a,source_line:source,admission_date:bookDate(raw.admission_date),customer:clean(raw.customer),zone_site:clean(raw.zone_site),zone_status:zone(zoneRaw)||'UNKNOWN'};
  delete row.source_row;delete row.package_type;
  for(const k of ['package_type','source_reference','cbp_reference','ptt','warehouse_receipt','history_ref','hts_description','manufacturer_name','manufacturer_address','so','tally_in_reference'])if(clean(raw[k]))row.details[k]=clean(raw[k]);
  if(clean(raw.unit_weight)){const w=decimal(raw.unit_weight,defaults.numberFormat||'dot');if(w===null||!Number.isFinite(Number(w))||Number(w)<0||Number(w)>1e12)validated.errors.push('Invalid unit weight');else row.details.unit_weight=w;}
  if(clean(raw.weight_uom)){const u=clean(raw.weight_uom).toUpperCase();const aliases={KGS:'KG',LBS:'LB',KILOGRAMS:'KG',POUNDS:'LB',GRAMS:'G',OUNCES:'OZ'};row.details.weight_uom=aliases[u]||u;if(!['KG','LB','G','OZ'].includes(row.details.weight_uom))validated.errors.push('Weight UOM must be KG, LB, G or OZ');}
  if(clean(raw.weight_type)){const w=clean(raw.weight_type).toUpperCase();if(!['GROSS','NET','UNKNOWN'].includes(w))validated.errors.push('Weight basis must be Gross, Net or Unknown');else row.details.weight_type=w;}
  if(!a)validated.errors.push('Admission number required');
  if(!row.admission_date)validated.errors.push('Valid admission date required (YYYY-MM-DD or US M/D/YYYY)');
  if(zoneRaw&&zoneRaw.toUpperCase()!=='UNKNOWN'&&!zone(zoneRaw))validated.errors.push('Unrecognized zone status');
  if(row.quantity&&String(row.quantity).split('.')[1]?.length>6)validated.errors.push('Quantity supports up to six decimal places');
  if(a.length>200||source.length>200||row.customer.length>300||row.zone_site.length>150||row.part_number.length>300||row.description.length>1000)validated.errors.push('One or more values exceed field length');
  if(defaults.autoLine&&!source){const i=(seq.get(a)||0)+1;seq.set(a,i);row.source_line='ROW-'+String(i).padStart(4,'0')}
  rows.push({row,sourceRow:item.line,errors:validated.errors});
 }
 for(const item of rows){
  const r=item.row;if(!r.source_line){if(counts.get(r.admission_number)===1)r.source_line='001';else item.errors.push('Map a stable admission line ID or explicitly generate sequential line IDs');}
  const key=JSON.stringify([r.admission_number,r.source_line]);
  if(seen.has(key))item.errors.push('Duplicate admission + line in this file');seen.add(key);
  if(item.errors.length)errors.push('Row '+item.sourceRow+': '+item.errors.join('; '));
 }
 const valid=rows.filter(x=>!x.errors.length).map(x=>x.row),review=valid.filter(r=>r.zone_status==='UNKNOWN'||!r.customer||!r.details.hts||!r.details.origin||!r.details.manufacturer_id||(!('unit_value'in r.details)&&!('line_value'in r.details)&&!r.details.value_reference)).length;
 if(review)warnings.push(review+' line(s) are missing common customs or customer information. They can be recorded now and reviewed later.');
 if(defaults.autoLine&&rows.some(x=>x.row.source_line.startsWith('ROW-')))warnings.push('Generated line IDs depend on row order. Reimport the original order or use stable source line IDs.');
 return {rows:valid,entries:rows,errors,warnings,admissions:new Set(valid.map(r=>r.admission_number)).size};
}
export const REPORT_FIELDS=['admission_number','source_line','admission_date','customer','zone_site','zone_status','part_number','description','quantity','uom','opening','receipts','removals','adjustment_plus','adjustment_minus','closing','last_count_date','last_count_quantity','count_variance','needs_review','lot_number','uin','hts','origin','manufacturer_id','unit_value','line_value','currency','value_reference','invoice','po','inbond','entry_number','bill_number','source_reference','cbp_reference','ptt','warehouse_receipt','history_ref','hts_description','manufacturer_name','manufacturer_address','so','unit_weight','weight_uom','weight_type','tally_in_reference','serial_number','package_type','document_line','notes','source_file','custom'];
export const flatBook=r=>({...r.details,...r,custom:r.details?.custom||{}});
