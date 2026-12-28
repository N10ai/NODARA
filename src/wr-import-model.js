// Shared, deterministic spreadsheet normalization. No network or mutation.
export const IMPORT_LIMIT=1000;
const MAX_COLS=120, MAX_INPUT_ROWS=IMPORT_LIMIT+30;
const field=(key,label,aliases=[],group='Cargo')=>({key,label,aliases,group});
export const IMPORT_FIELDS=[
 field('source_id','Cargo / package ID',['line id','row id','cargo id','handling unit code','handling unit id','package id','cargo code','external id','id'],'Hierarchy'),
 field('external_source','Original imported source ID',['imported source id','original source id'],'Hierarchy'),
 field('source_code','Source handling unit code',['code','original code','source code','original handling unit code'],'Hierarchy'),
 field('parent_id','Parent cargo ID',['parent id','parent cargo','parent package','parent','parent handling unit','parent handling unit code'],'Hierarchy'),
 field('pallet_id','Pallet ID',['pallet','pallet no','pallet number','pallet #','plt id','pallet ref'],'Hierarchy'),
 field('box_id','Box / carton ID',['box','carton','box no','carton no','carton number','box number','case id','case number','box #'],'Hierarchy'),
 field('package_type','Package type',['type','packing type','packaging type','package','handling unit type']),
 field('role','Inventory role',['inventory control level','inventory control','cargo role','inventory role','level role']),
 field('quantity','Quantity',['qty','units','pieces','pcs','quantity received','received quantity','current quantity','on hand','on hand qty','item qty','count','item quantity']),
 field('uom','Unit of measure',['uom','unit','unit of measure','qty uom','stock uom','base uom']),
 field('sku','SKU',['item sku','product sku','stock keeping unit','product code','item code','item number']),
 field('part_number','Part number',['part','part no','part #','pn','p/n','manufacturer part number','partnumber','item part number','mpn']),
 field('description','Description',['item description','cargo description','product description','commodity','product','item name','name']),
 field('lot','Lot / batch',['lot number','lot no','batch','batch number','batch no','lot #']),
 field('serial','Serial number',['serial','serial no','serial #','sn','s/n']),
 field('uin','UIN / inventory identifier',['uin','unique inventory number','inventory identifier']),
 field('weight_lb','Gross weight (lb)',['weight lb','weight lbs','gross weight lb','gross weight lbs','lb','lbs','weight_lb'],'Measurements'),
 field('weight_basis','Weight basis',['gross weight basis','weight basis'],'Measurements'),
 field('dimension_basis','Dimension basis',['dimension basis','dimensions basis'],'Measurements'),
 field('weight_kg','Gross weight (kg)',['weight kg','gross weight kg','kg','weight_kg'],'Measurements'),
 field('length_in','Length (in)',['length in','l in','length inches','length_in'],'Measurements'),
 field('width_in','Width (in)',['width in','w in','width inches','width_in'],'Measurements'),
 field('height_in','Height (in)',['height in','h in','height inches','height_in'],'Measurements'),
 field('length_cm','Length (cm)',['length cm','l cm','length_cm'],'Measurements'),
 field('width_cm','Width (cm)',['width cm','w cm','width_cm'],'Measurements'),
 field('height_cm','Height (cm)',['height cm','h cm','height_cm'],'Measurements'),
 field('po','PO',['purchase order','po number','purchase order number','customer po','po #'],'Commercial'),
 field('so','SO',['sales order','so number','sales order number','so #'],'Commercial'),
 field('invoice','Invoice',['invoice no','invoice number','commercial invoice','invoice #'],'Commercial'),
 field('unit_value','Declared value per unit',['unit value','unit price','price per unit','value per unit','unit cost','declared unit value'],'Commercial'),
 field('line_value','Declared line total',['line value','total value','extended value','total price','line total','declared total','total declared value'],'Commercial'),
 field('declared_value','Declared value (with basis column)',['commercial value','declared value','value'],'Commercial'),
 field('value_basis','Value basis',['commercial value basis','value basis'],'Commercial'),
 field('currency','Currency',['currency code','curr','ccy'],'Commercial'),
 field('hts','HTS code',['hts','hs','hs code','tariff code','harmonized code','harmonized tariff code','hts number'],'Customs'),
 field('origin','Country of origin',['coo','country origin','origin country','country of origin'],'Customs'),
 field('manufacturer','Manufacturer ID (MID)',['mid','manufacturer id','manufacturer code'],'Customs'),
 field('entry','Customs entry',['entry','entry no','entry number','customs entry number'],'Customs'),
 field('inbond','In-bond / 7512',['in bond','inbond','7512','in bond number','it number'],'Customs'),
 field('admission','FTZ admission / 214',['admission','214','admission number','ftz admission','cbp 214'],'Customs'),
 field('zone_status','Zone status',['zone status','ftz status','status zone'],'Customs'),
 field('customs_notes','Customs notes',[],'Customs'),
 field('schedule_b','Schedule B',['schedule b code','schedule b number'],'Export / AES'),
 field('itn','AES ITN / exemption',['itn','aes','aes itn','aes exemption'],'Export / AES'),
 field('eccn','ECCN',[],'Export / AES'),
 field('license','Export license',['license','license exception'],'Export / AES'),
 field('export_notes','Export notes',[],'Export / AES'),
 field('un','UN / NA number',['un number','un','na number','un id','hazmat un'],'DG / Hazmat'),
 field('shipping_name','Proper shipping name',['proper shipping name','shipping name','psn'],'DG / Hazmat'),
 field('hazard_class','Hazard class',['hazmat class','dg class','class','hazard class division'],'DG / Hazmat'),
 field('packing_group','Packing group',['pg','packing group'],'DG / Hazmat'),
 field('emergency_phone','Emergency contact',['emergency phone','emergency telephone'],'DG / Hazmat'),
 field('dg_notes','DG notes',['hazmat notes','dangerous goods notes'],'DG / Hazmat'),
 field('manufactured_on','Manufacturing date',['manufactured on','manufacture date','mfg date','production date'],'Lot & stock'),
 field('expires_on','Expiration date',['expires on','expiry','expiry date','expiration','use by','best before'],'Lot & stock'),
 field('supplier_lot','Supplier lot',['supplier batch','manufacturer lot'],'Lot & stock'),
 field('condition','Condition',['quality condition','cargo condition'],'Lot & stock'),
 field('storage_instructions','Storage instructions',['handling instructions','storage instructions'],'Lot & stock'),
 field('temperature_min','Minimum temperature',['min temp'],'Lot & stock'),
 field('temperature_max','Maximum temperature',['max temp'],'Lot & stock'),
 field('temperature_unit','Temperature unit',['temp unit'],'Lot & stock'),
 field('inventory_reference','Customer inventory reference',['inventory ref'],'Lot & stock'),
 field('regime','Cargo control regime',['regulatory regime','customs regime','control regime'],'FTZ / Bonded'),
 field('bond_entry','Bonded warehouse entry',['bond entry','bonded entry','warehouse entry'],'FTZ / Bonded'),
 field('admission_line','Admission / entry line',['admission line','entry line'],'FTZ / Bonded'),
 field('inbond_type','In-bond type',['in bond type','inbond type'],'FTZ / Bonded'),
 field('origin_port','Origin port',['port of origin','origin port code'],'FTZ / Bonded'),
 field('destination_port','Destination port',['port of destination','destination port code'],'FTZ / Bonded'),
 field('bond_carrier','Bonded carrier reference',['bond carrier','bonded carrier'],'FTZ / Bonded'),
 field('control_reference','Authorization / permit reference',['permit reference','authorization reference'],'FTZ / Bonded'),
 field('control_due_on','Control follow-up date',['control due date','follow up date'],'FTZ / Bonded'),
 field('customs_value','Customs value',['customs valuation'],'FTZ / Bonded'),
 field('customs_currency','Customs value currency',['customs currency'],'FTZ / Bonded'),
 field('control_notes','Control notes',['regulatory notes','bonded notes'],'FTZ / Bonded'),
 field('notes','Cargo notes',['notes','remarks','comments','cargo note'],'Cargo')
];
const norm=s=>String(s??'').trim().toLowerCase().replace(/[^a-z0-9]+/g,' ').trim();
const alias=new Map();for(const f of IMPORT_FIELDS)for(const a of [f.key,f.label,...f.aliases]){const n=norm(a);if(!alias.has(n))alias.set(n,f.key)}
for(const [group,keys] of Object.entries({commercial:['po','so','invoice','currency','value_basis'],customs:['hts','origin','manufacturer','entry','inbond','admission','zone_status','customs_notes'],export:['schedule_b','itn','eccn','license','export_notes'],hazmat:['un','shipping_name','packing_group','emergency_phone','dg_notes'],stock:['manufactured_on','expires_on','supplier_lot','condition','storage_instructions','temperature_min','temperature_max','temperature_unit','inventory_reference'],regulatory:['regime','bond_entry','admission_line','inbond_type','origin_port','destination_port','bond_carrier','control_reference','control_due_on','customs_value','customs_currency','control_notes'],notes:['text']}))for(const k of keys)alias.set(norm(group+' '+k),group==='notes'?'notes':k);
alias.set('commercial value','declared_value');alias.set('hazmat class','hazard_class');
export function autoMap(headers){const used=new Set();return headers.map(h=>{const k=alias.get(norm(h))||'';if(!k||used.has(k))return '';used.add(k);return k})}
export function parseDelimited(text,delimiter=null){
 text=String(text??'').replace(/^\uFEFF/,'');if(text.length>8*1024*1024)throw Error('Spreadsheet text exceeds 8 MB.');
 const parse=(sep,probe=false)=>{const rows=[];let row=[],cell='',quote=false,afterQuote=false,started=false;const push=()=>{row.push(cell);cell='';afterQuote=false;started=false;if(row.length>MAX_COLS)throw Error('Maximum 120 columns per import.')};const finish=()=>{push();rows.push(row);row=[];if(!probe&&rows.length>MAX_INPUT_ROWS)throw Error('Maximum 1,000 data rows per import. Split larger sheets.');};
 for(let i=0;i<text.length;i++){const c=text[i];if(quote){if(c==='"'){if(text[i+1]==='"'){cell+='"';i++}else{quote=false;afterQuote=true}}else cell+=c;continue}if(c===sep){push();continue}if(c==='\r'||c==='\n'){if(c==='\r'&&text[i+1]==='\n')i++;finish();if(probe&&rows.length>=5)break;continue}if(c==='"'&&!started&&!afterQuote){quote=true;started=true;continue}if(afterQuote&&c!==' '&&c!=='\t')throw Error('Unexpected text after a quoted cell. Check the delimiter or source file.');if(!afterQuote){cell+=c;started=true}}if(quote&&!probe)throw Error('An open quoted cell was not closed. Check the copied data.');if(cell||row.length||started||afterQuote)finish();return rows};
 if(!delimiter){let best=-1;for(const d of ['\t',',',';']){try{const r=parse(d,true).filter(x=>x.some(v=>v.trim()));const widths=new Map();for(const row of r)if(row.length>1)widths.set(row.length,(widths.get(row.length)||0)+1);const score=Math.max(0,...[...widths].map(([n,count])=>count*100+n));if(score>best){best=score;delimiter=d}}catch{}}delimiter=delimiter||'\t'}
 return parse(delimiter).map(row=>row.map(v=>v.trim()));
}
export function sheetAt(matrix,headerIndex=0){const headers=(matrix[headerIndex]||[]).map((x,i)=>String(x??'').trim()||'Column '+(i+1));const rows=matrix.slice(headerIndex+1).map((cells,i)=>({line:i+headerIndex+2,cells})).filter(x=>x.cells.some(v=>String(v??'').trim()));return{headers,rows}}
const types={PALLET:'PLT',SKID:'SKD',CRATE:'CRT',CARTON:'CTN',BOX:'BOX',DRUM:'DRM',BAG:'BAG',PIECE:'EA',CASE:'CASE',BUNDLE:'BDL',ROLL:'ROLL'};
const aliases={PLT:'PALLET',PALLETS:'PALLET',SKD:'SKID',SKIDS:'SKID',CRT:'CRATE',CRATES:'CRATE',CTN:'CARTON',CARTONS:'CARTON',BOXES:'BOX',CASES:'CASE',EA:'PIECE',EACH:'PIECE',PCS:'PIECE',PC:'PIECE',PIECES:'PIECE',UNIT:'PIECE',UNITS:'PIECE',ITEM:'PIECE',ITEMS:'PIECE'};
const unitAlias={EACH:'EA',PIECES:'EA',PIECE:'EA',UNIT:'EA',UNITS:'EA',PALLET:'PLT',PALLETS:'PLT',CARTON:'CTN',CARTONS:'CTN',BOXES:'BOX',SKID:'SKD',CRATE:'CRT',KILOGRAM:'KG',KILOGRAMS:'KG',POUNDS:'LB',LBS:'LB'};
function num(s,fmt,optional=false){if(s===''||s==null)return optional?null:NaN;let v=String(s).trim();if(fmt==='comma'){if(!/^[+-]?(?:\d+|\d{1,3}(?:\.\d{3})+)(?:,\d+)?$/.test(v))return NaN;v=v.replaceAll('.','').replace(',','.')}else{if(!/^[+-]?(?:\d+|\d{1,3}(?:,\d{3})+)(?:\.\d+)?$/.test(v))return NaN;v=v.replaceAll(',','')}return Number(v)}
const str=x=>String(x??'').trim();
const add=(map,k,n)=>map.set(k,(map.get(k)||0)+n);
const upper=s=>str(s).toUpperCase();
export function normalizeRows(sheet,mapping,{numberFormat='dot',hierarchy='auto',packageTypes=[],fillDown=false}={}){
 const errors=[],warnings=[],output=[],byId=new Map(),pack=new Map(),stock=new Map();let grouped=0;const issue=(line,msg)=>errors.push({line,message:msg});
 if(!sheet.rows.length)issue(0,'No data rows beneath the selected header.');
 if(sheet.rows.length>IMPORT_LIMIT)issue(0,'Maximum 1,000 source rows per import.');
 if(mapping.filter(Boolean).length!==new Set(mapping.filter(Boolean)).size)issue(0,'Each NODARA field can be mapped only once.');
 if(!mapping.includes('quantity'))issue(0,'Map a Quantity column before importing.');
 const groupMode=hierarchy==='auto'?(mapping.includes('pallet_id')||mapping.includes('box_id')?'packing':mapping.includes('source_id')||mapping.includes('parent_id')?'explicit':'flat'):hierarchy;
 if(groupMode==='packing'&&mapping.includes('parent_id'))issue(0,'Choose either pallet/box columns or explicit parent IDs, not both.');
 if(groupMode==='explicit'&&!mapping.includes('source_id'))issue(0,'Explicit hierarchy requires a Cargo ID column.');
 const available={...types,...Object.fromEntries(packageTypes)},max=(v,n,line,key)=>{if(str(v).length>n)issue(line,key+' exceeds '+n+' characters.')};
 const insert=x=>{if(byId.has(x.key)){issue(x.source_row,'Duplicate cargo ID “'+(x.source_id||x.key)+'”.');return}byId.set(x.key,x);output.push(x)};
 const packageRow=(key,parent,type,label,line)=>{if(!byId.has(key)){insert({key,parent_key:parent,source_id:label,source_row:line,package_type:type,role:'PACKAGING',quantity:1,uom:available[type]||types[type],description:(type==='PALLET'?'Pallet ':'Box ')+label,details:{}});grouped++}return key};
 const seenSerial=new Set();let lastPallet='',lastBox='';
 for(const {line,cells} of sheet.rows){
  const v={};mapping.forEach((k,i)=>{if(k)v[k]=str(cells[i])});if(Object.values(v).some(x=>/^\[Excel error:/.test(x)))issue(line,'An Excel error cell is mapped. Fix the source spreadsheet.');if(cells.slice(mapping.length).some(x=>str(x)))issue(line,'Extra cells beyond the header; select the correct header or delimiter.');
  if(!Object.values(v).some(Boolean)){warnings.push({line,message:'Row has no mapped values and will be skipped.'});continue}
  let parent=null,key='row:'+line,source=v.source_id||'';
  if(groupMode==='packing'){if(fillDown){if(v.pallet_id&&v.pallet_id!==lastPallet)lastBox='';v.pallet_id=v.pallet_id||lastPallet;v.box_id=v.box_id||lastBox;lastPallet=v.pallet_id||'';lastBox=v.box_id||''}let p=null;if(v.pallet_id)p=packageRow('pallet:'+JSON.stringify(v.pallet_id),null,'PALLET',v.pallet_id,line);if(v.box_id)p=packageRow('box:'+JSON.stringify([v.pallet_id||'',v.box_id]),p,'BOX',v.box_id,line);parent=p}
  if(groupMode==='explicit'){if(!source)issue(line,'Cargo ID is required.');else key='id:'+source;parent=v.parent_id?'id:'+v.parent_id:null}
  let qt=num(v.quantity,numberFormat);if(!Number.isFinite(qt)||qt<=0||qt>1e9)issue(line,'Quantity must be a positive number (up to 1 billion).');
  const rawType=upper(v.package_type),type=aliases[rawType]||rawType||'PIECE';if(!available[type])issue(line,'Unknown package type “'+type+'”. Map a configured package type.');
  let role=upper(v.role);if(['PACKAGING ONLY','PACKAGE','CONTAINER','PACK'].includes(role))role='PACKAGING';if(['STOCK','ITEM','INVENTORY CONTROL','INVENTORY CONTROLLED'].includes(role))role='INVENTORY';if(role==='UNSPECIFIED'){role='';warnings.push({line,message:'Unspecified inventory role will be inferred from the packing structure.'})}if(role&&!['PACKAGING','INVENTORY'].includes(role))issue(line,'Inventory role must be Packaging or Inventory.');
  const rawUnit=upper(v.uom),uom=unitAlias[rawUnit]||rawUnit||available[type]||'EA';if(!/^[A-Z0-9][A-Z0-9 ._/-]{0,29}$/.test(uom))issue(line,'Invalid unit of measure.');
  for(const k of ['manufactured_on','expires_on','control_due_on'])if(v[k]){const d=new Date(v[k]+'T00:00:00Z');if(!/^\d{4}-\d{2}-\d{2}$/.test(v[k])||!Number.isFinite(+d)||d.toISOString().slice(0,10)!==v[k])issue(line,k.replaceAll('_',' ')+' must use YYYY-MM-DD.')}
  if(v.manufactured_on&&v.expires_on&&v.expires_on<v.manufactured_on)issue(line,'Expiration date precedes manufacturing date.');
  if(v.regime){v.regime=upper(v.regime).replace(/[ -]+/g,'_');if(!['UNSPECIFIED','DOMESTIC','FTZ','BONDED','IN_BOND','CUSTOMS_HOLD','REGULATORY_REVIEW'].includes(v.regime))issue(line,'Select a valid cargo control regime (DOMESTIC, FTZ, BONDED, IN_BOND, CUSTOMS_HOLD or REGULATORY_REVIEW).')}
  if(v.condition){v.condition=upper(v.condition).replace(/[ -]+/g,'_');if(!['GOOD','DAMAGED','QUARANTINE','QC_HOLD'].includes(v.condition))issue(line,'Condition must be GOOD, DAMAGED, QUARANTINE or QC_HOLD.')}
  if(v.temperature_unit){v.temperature_unit=upper(v.temperature_unit).replace('°','');if(!['C','F'].includes(v.temperature_unit))issue(line,'Temperature unit must be C or F.')}
  if(v.customs_value){const n=num(v.customs_value,numberFormat);if(!Number.isFinite(n)||n<0||n>1e12)issue(line,'Customs value must be a valid nonnegative amount.');else v.customs_value=String(n)}
  const details={};const put=(g,k,value)=>{if(value!==undefined&&value!==null&&value!==''){(details[g]??={})[k]=value;max(value,2000,line,k)}};
  for(const [g,keys] of Object.entries({commercial:['po','so','invoice','currency'],customs:['hts','origin','manufacturer','entry','inbond','admission','zone_status','customs_notes'],export:['schedule_b','itn','eccn','license','export_notes'],hazmat:['un','shipping_name','packing_group','emergency_phone','dg_notes'],stock:['manufactured_on','expires_on','supplier_lot','condition','storage_instructions','temperature_min','temperature_max','temperature_unit','inventory_reference'],regulatory:['regime','bond_entry','admission_line','inbond_type','origin_port','destination_port','bond_carrier','control_reference','control_due_on','customs_value','customs_currency','control_notes']}))for(const k of keys)put(g,k,v[k]);
  put('hazmat','class',v.hazard_class);put('notes','text',v.notes);
  if([v.unit_value,v.line_value,v.declared_value].filter(Boolean).length>1)issue(line,'Provide only one declared value column.');
  let basis=v.line_value?'line':'unit';if(v.declared_value){const b=norm(v.value_basis);if(['line','line total','total','total for line'].includes(b))basis='line';else if(['unit','per unit','each','unit value'].includes(b))basis='unit';else issue(line,'Declared value requires an explicit value basis (line or unit), or map it to the unit/line value field.')}
  const value=v.unit_value||v.line_value||v.declared_value;if(value){const val=num(value,numberFormat);if(!Number.isFinite(val)||val<0||val>1e12)issue(line,'Declared value must be a nonnegative number.');else{put('commercial','value',val.toLocaleString('en-US',{useGrouping:false,maximumFractionDigits:12}));put('commercial','value_basis',basis)}}
  const measure=(a,b,factor)=>{if(v[a]&&v[b])issue(line,'Use only one measurement unit for '+a.split('_')[0]+'.');const x=v[a]||v[b];if(!x)return null;const n=num(x,numberFormat);if(!Number.isFinite(n)||n<0||n>1e9){issue(line,'Invalid '+a.split('_')[0]+' measurement.');return null}return v[b]?Math.round(n*factor*1e6)/1e6:n};
  const w=measure('weight_lb','weight_kg',2.2046226218),l=measure('length_in','length_cm',1/2.54),wid=measure('width_in','width_cm',1/2.54),h=measure('height_in','height_cm',1/2.54);
  for(const k of ['sku','part_number','lot','serial','uin','source_id','source_code','external_source','parent_id','pallet_id','box_id'])max(v[k],200,line,k);
  max(v.description,1000,line,'Description');
  if(v.serial){const serialKey=JSON.stringify([v.sku||v.part_number||'',v.serial]);if(seenSerial.has(serialKey))issue(line,'Duplicate serial number for the same product.');seenSerial.add(serialKey);if(qt!==1)issue(line,'A serial number must correspond to a quantity of 1.')}
  const basisCode=(v,defaultValue)=>{const k=norm(v);return !k?defaultValue:['line','line total','total','total for line'].includes(k)?'LINE_TOTAL':['per unit','unit','each'].includes(k)?'PER_UNIT':['measured object','object'].includes(k)?'MEASURED_OBJECT':null};const weightBasis=basisCode(v.weight_basis,'LINE_TOTAL'),dimensionBasis=basisCode(v.dimension_basis,'PER_UNIT');if(!weightBasis||!dimensionBasis)issue(line,'Measurement basis must be Line total, Per unit, or Measured object.');
  insert({key,parent_key:parent,source_id:v.external_source||v.source_code||source||null,source_row:line,package_type:type,role:role||null,quantity:qt,uom,sku:v.sku||null,part_number:v.part_number||null,description:v.description||null,lot:v.lot||null,serial:v.serial||null,uin:v.uin||null,weight_lb:w,length_in:l,width_in:wid,height_in:h,gross_weight_basis:weightBasis,dimension_basis:dimensionBasis,details});
 }
 const children=new Map();for(const x of output){if(x.parent_key){if(!byId.has(x.parent_key))issue(x.source_row,'Parent cargo ID was not found in the sheet.');else add(children,x.parent_key,1)}}
 for(const x of output){const hasChildren=children.has(x.key);x.role=x.role||(hasChildren?'PACKAGING':'INVENTORY');if(hasChildren&&x.quantity!==1)issue(x.source_row,'A parent package must have quantity 1. Use one row per physical package.');if(hasChildren&&x.package_type==='PIECE')issue(x.source_row,'A parent package needs a packaging type such as PALLET, BOX or CARTON.');if(hasChildren&&x.role==='INVENTORY')issue(x.source_row,'A parent with contents must be Packaging, not Inventory.');if(x.role==='PACKAGING'&&x.package_type==='PIECE')issue(x.source_row,'Packaging lines cannot use package type PIECE.');if(x.role==='INVENTORY'&&!x.sku&&!x.part_number&&!x.description)issue(x.source_row,'Inventory needs a SKU, part number or description.');if(x.role==='PACKAGING'&&(x.sku||x.part_number||x.serial||x.uin))issue(x.source_row,'Packaging-only rows cannot carry inventory identifiers. Set the role to Inventory for a sealed stock package.');if(x.role==='PACKAGING'&&Object.keys(x.details||{}).some(k=>k!=='notes'))issue(x.source_row,'Product commercial/compliance details must be on inventory rows, not packaging.');
  let depth=0,p=x,seen=new Set();while(p){if(seen.has(p.key)){issue(x.source_row,'Circular parent relationship.');break}seen.add(p.key);if(++depth>24){issue(x.source_row,'Nesting exceeds 24 levels.');break}p=p.parent_key?byId.get(p.parent_key):null}x.depth=depth;
  if(x.package_type!=='PIECE')add(pack,x.package_type,x.quantity||0);if(x.role==='INVENTORY')add(stock,x.uom,x.quantity||0)
 }
 if(output.length>IMPORT_LIMIT)issue(0,'Import creates '+output.length+' cargo records including packaging. Maximum 1,000; split at whole pallet/box boundaries.');
 if(!output.length)issue(0,'No cargo records to import.');
 return {rows:output.sort((a,b)=>a.depth-b.depth||a.source_row-b.source_row),errors,warnings,stock,packages:pack,grouped,sourceCount:sheet.rows.length,mode:groupMode};
}
export const templateHeaders=['Pallet ID','Box ID','SKU','Part number','Description','Quantity','UOM','Lot','HTS code','Country of origin','Manufacturer ID (MID)','PO','SO','Invoice','Declared value per unit','Currency','Notes'];
