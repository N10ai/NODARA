// Pure conversion helpers for documentary reports. No ledger mutation, implicit FX or HTS classification.
const txt=v=>String(v??'').trim();
const present=v=>v!==null&&v!==undefined&&txt(v)!=='';
const numeric=v=>present(v)&&Number.isFinite(Number(v))&&Number(v)>=0?Number(v):null;
const round=(v,n=6)=>v==null||!Number.isFinite(v)?null:Number(v.toFixed(n));
export const REPORT_TYPES={TRANSFER:'FTZ transfer tally-out',DISCREPANCY:'FTZ discrepancy report',INBOND_WORKSHEET:'7512 / in-bond preparation worksheet'};
export const REPORT_HEADER_GROUPS=[
 ['parties','Parties & facilities',[['own_site','Our FTZ facility'],['own_address','FTZ address'],['own_firms','FIRMS code'],['own_zone','Zone / subzone / site code'],['shipper','Shipper'],['shipper_address','Shipper address'],['consignee','Consignee'],['consignee_address','Consignee address'],['destination_site','Receiving FTZ facility'],['destination_address','Receiving FTZ address'],['destination_firms','Receiving FIRMS code'],['destination_zone','Receiving zone / site code']]],
 ['references','References',[['entry_type','Withdrawal document type (7512 / 7501 / PTT / other)'],['entry_number','Withdrawal document number'],['reference','Customer / transfer reference'],['invoice','Invoice reference'],['po','PO reference'],['so','SO / order reference'],['bill_number','AWB / BOL reference'],['tally_reference','Tally-in reference (fallback)']]],
 ['transport','In-bond details',[['entry_class','Class / type of in-bond entry'],['entry_port','Port of origin / code'],['destination_port','Destination / exit port code'],['first_us_port','First US port of unlading'],['carrier','Bonded carrier'],['scac','SCAC'],['bond_reference','Bond reference'],['importer','Importer / entered by'],['importer_id','Importer / IRS number'],['goods_location','Goods now at'],['vessel','Vessel / vehicle / flight'],['foreign_port','Foreign port of lading'],['final_destination','Final foreign destination'],['container','Container / equipment number'],['seal','Seal number']]],
 ['notes','Report notes',[['prepared_by','Prepared by'],['reviewed_by','Reviewed by'],['reported_to','Reported to (if applicable)'],['report_date','Report date'],['report_notes','Notes / explanation / follow-up']]]
];
export const HEADER_FIELDS=REPORT_HEADER_GROUPS.flatMap(x=>x[2].map(f=>f[0]));
export const LINE_OVERRIDE_FIELDS=[
 ['entry_type','Withdrawal document type'],['entry_number','Withdrawal document number'],['tally_in_reference','Tally-in reference'],
 ['hts','HTS code'],['hts_description','HTS description'],['origin','COO'],['manufacturer_id','MID'],['manufacturer_name','Manufacturer name'],
 ['unit_weight','Weight per unit'],['weight_uom','Unit weight UOM'],['weight_type','Weight basis (GROSS / NET / UNKNOWN)'],
 ['unit_value','Value per inventory unit'],['currency','Currency'],['invoice','Invoice'],['po','PO'],['so','SO'],
 ['packages','Number of packages'],['package_type','Kind of packages'],['marks','Marks / package numbers'],['gross_weight_lb','Actual gross weight (lb)'],['value_usd','Verified value in USD (7512)'],['rate','Duty rate (if applicable)'],['duty','Duty (if applicable)']
];
const unitLb={LB:1,KG:2.2046226218487757,G:0.0022046226218487757,OZ:0.0625};
export function fillReportLine(item,current={},review={},header={},override={}){
 const s=item.snapshot||{},historical=s.snapshot_version===2;
 const d=historical?(s.details||{}):(current.details||{});
 const meta=key=>present(override[key])?override[key]:d[key]??'';
 const base=key=>s[key]??current[key]??'';
 const q=numeric(item.observed_quantity),expected=numeric(item.expected_quantity),admitted=numeric(s.admitted_quantity??current.quantity),unit=numeric(meta('unit_value')),admittedValue=numeric(d.line_value),currency=txt(meta('currency')).toUpperCase();
 let value=null,basis='';
 if(unit!=null&&q!=null){value=round(unit*q,6);basis=present(override.unit_value)?'Report unit value × quantity':'Unit value × quantity';}
 else if(admittedValue!=null&&admitted>0&&q!=null){value=round(admittedValue*q/admitted,6);basis='Prorated original line value';}
 const unitWeight=numeric(meta('unit_weight')),weightUom=txt(meta('weight_uom')).toUpperCase(),weightType=txt(meta('weight_type')).toUpperCase()||'UNKNOWN';
 const actualGross=numeric(override.gross_weight_lb);
 const calculatedGross=weightType==='GROSS'&&unitWeight!=null&&q!=null&&unitLb[weightUom]?round(unitWeight*q*unitLb[weightUom],6):null;
 const usdOverride=numeric(override.value_usd),valueUSD=usdOverride??(currency==='USD'?value:null);
 const tally=txt(override.tally_in_reference||s.tally_in_reference||d.tally_in_reference||header.tally_reference);
 return {operation_line_id:item.id||'',line_id:item.line_id||'',admission_number:base('admission_number'),source_line:base('source_line'),admission_date:base('admission_date'),zone_site:base('zone_site'),zone_status:base('zone_status'),customer:base('customer'),part_number:base('part_number'),description:base('description'),hts:meta('hts'),hts_description:meta('hts_description'),origin:meta('origin'),manufacturer_id:meta('manufacturer_id'),manufacturer_name:meta('manufacturer_name'),manufacturer_address:d.manufacturer_address||'',lot_number:s.lot??d.lot_number??'',uin:s.uin??d.uin??'',quantity:q,expected_quantity:expected,variance:expected==null||q==null?null:round(q-expected),uom:item.uom||current.uom||'',unit_weight:unitWeight,weight_uom:weightUom,weight_type:weightType,total_weight:unitWeight!=null&&q!=null&&weightUom?round(unitWeight*q):null,unit_value:unit??(admittedValue!=null&&admitted>0?round(admittedValue/admitted):null),line_value:value,currency,value_basis:basis,value_reference:d.value_reference||'',entry_type:txt(override.entry_type||header.entry_type),entry_number:txt(override.entry_number||header.entry_number),tally_in_reference:tally,invoice:txt(override.invoice||d.invoice||header.invoice),po:txt(override.po||d.po||header.po),so:txt(override.so||d.so||header.so),
  packages:present(override.packages)?numeric(override.packages):null,package_type:override.package_type||d.package_type||'',marks:override.marks||'',gross_weight_lb:actualGross??calculatedGross,gross_weight_basis:actualGross!=null?'Entered actual gross weight':calculatedGross!=null?'Calculated from gross unit weight':'',value_usd:valueUSD,value_usd_basis:usdOverride!=null?'Entered verified USD amount':valueUSD!=null?'Recorded USD amount':'',rate:override.rate||'',duty:override.duty||'',
  snapshot_source:historical?(s.snapshot_source||'ADMISSION_AT_POST'):'LEGACY_CURRENT_ADMISSION_DETAILS',notes:item.notes||'',resolution:review.resolution||'OPEN',resolution_notes:review.notes||'',resolution_date:review.created_at||'',overrides:{...override}};
}
export const TRANSFER_COLUMNS=[
 ['admission_number','Admission'],['source_line','Line'],['zone_status','Zone status'],['part_number','Part / SKU'],['hts','HTS'],['description','Description'],['quantity','Qty'],['uom','UOM'],['expected_quantity','Expected'],['variance','Difference'],['unit_weight','Unit weight'],['weight_uom','Weight UOM'],['weight_type','Weight basis'],['unit_value','Unit value'],['line_value','Total value'],['currency','Currency'],['origin','COO'],['manufacturer_id','MID'],['entry_type','Withdrawal document'],['entry_number','Withdrawal doc #'],['tally_in_reference','Tally-in reference'],['invoice','Invoice'],['po','PO'],['so','SO'],['lot_number','Lot'],['uin','UIN'],['value_basis','Value basis'],['snapshot_source','Data source'],['notes','Line notes']
];
export const DISCREPANCY_COLUMNS=[['admission_number','Admission'],['source_line','Line'],['zone_status','Zone status'],['part_number','Part / SKU'],['description','Description'],['invoice','Invoice'],['po','PO'],['so','SO'],['expected_quantity','Expected'],['quantity','Counted'],['variance','Difference'],['uom','UOM'],['tally_in_reference','Tally-in ref'],['resolution','Review status'],['resolution_notes','Explanation'],['notes','Line notes'],['resolution_date','Reviewed date']];
export const INBOND_COLUMNS=[['admission_number','Admission'],['source_line','Line'],['zone_status','Zone status'],['part_number','Part / SKU'],['hts','HTS'],['description','Description'],['quantity','Quantity'],['uom','UOM'],['packages','Number of packages'],['package_type','Kind of packages'],['marks','Marks / numbers'],['gross_weight_lb','Gross weight (lb)'],['gross_weight_basis','Weight basis'],['value_usd','Value (USD)'],['value_usd_basis','USD value basis'],['rate','Rate'],['duty','Duty'],['origin','COO'],['manufacturer_id','MID'],['entry_number','Withdrawal doc #']];
export const columnsFor=kind=>(kind==='DISCREPANCY'?DISCREPANCY_COLUMNS:kind==='INBOND_WORKSHEET'?INBOND_COLUMNS:TRANSFER_COLUMNS).map(([key,label])=>({key,label}));
export function reportTotals(rows){
 const qty=new Map(),weight=new Map(),values=new Map();let gross=0,grossKnown=0,usd=0,usdKnown=0;
 for(const r of rows){
  if(r.quantity!=null&&r.uom)qty.set(r.uom,(qty.get(r.uom)||0)+r.quantity);
  if(r.total_weight!=null&&r.weight_uom)weight.set(r.weight_uom+' ('+r.weight_type.toLowerCase()+')',(weight.get(r.weight_uom+' ('+r.weight_type.toLowerCase()+')')||0)+r.total_weight);
  if(r.line_value!=null&&r.currency)values.set(r.currency,(values.get(r.currency)||0)+r.line_value);
  if(r.gross_weight_lb!=null){gross+=r.gross_weight_lb;grossKnown++}if(r.value_usd!=null){usd+=r.value_usd;usdKnown++}
 }
 return {quantities:[...qty].map(([unit,value])=>({unit,value:round(value)})),weights:[...weight].map(([unit,value])=>({unit,value:round(value)})),values:[...values].map(([unit,value])=>({unit,value:round(value,6)})),gross_lb:round(gross),grossKnown,usd:round(usd,6),usdKnown,count:rows.length};
}
export function reportWarnings(kind,h,rows){
 const missing=[];
 const headers=kind==='DISCREPANCY'?['own_site','own_address','own_firms','own_zone']:kind==='INBOND_WORKSHEET'?['own_site','own_address','own_firms','own_zone','consignee','carrier','entry_class','entry_port','destination_port','goods_location']:['own_site','own_address','own_firms','own_zone','shipper','consignee','destination_site','destination_firms','destination_zone'];
 for(const k of headers)if(!txt(h[k]))missing.push('Missing '+(REPORT_HEADER_GROUPS.flatMap(g=>g[2]).find(f=>f[0]===k)?.[1]||k));
 const requirements=kind==='DISCREPANCY'?[]:kind==='INBOND_WORKSHEET'?['hts','gross_weight_lb','value_usd','packages','package_type','marks']:['hts','origin','manufacturer_id','unit_weight','weight_uom','line_value','currency','entry_type','entry_number','tally_in_reference'];
 for(const k of requirements){const n=rows.filter(r=>!present(r[k])).length;if(n)missing.push(n+' line(s): missing '+k.replaceAll('_',' '));}
 const unknownZone=rows.filter(r=>!['PF','NPF','ZR','DOMESTIC'].includes(r.zone_status)).length;if(unknownZone)missing.push(unknownZone+' line(s): zone status is not confirmed.');
 if(kind!=='DISCREPANCY'){const unknownOrigin=rows.filter(r=>present(r.origin)&&!/^\p{L}{2}$/u.test(r.origin)).length;if(unknownOrigin)missing.push(unknownOrigin+' line(s): review country-of-origin code.');const unknownWeight=rows.filter(r=>r.unit_weight!=null&&r.weight_type==='UNKNOWN').length;if(unknownWeight)missing.push(unknownWeight+' line(s): unit weight basis is not confirmed.');}
 const legacy=rows.filter(r=>r.snapshot_source.includes('LEGACY')).length;if(legacy)missing.push(legacy+' legacy line(s) use current admission information; verify against original records.');
 const differences=rows.filter(r=>r.variance!==0&&r.variance!=null).length;if(differences&&kind!=='DISCREPANCY')missing.push(differences+' line(s) differ from expected quantity; review before release.');
 return missing;
}
