// Receipt packing projection. Physical counts and controlled stock are separate.
// Stored quantities are absolute for their row; never multiply by an ancestor.
const pieceTypes=new Set(['PIECE','PIECES','EA','PCS','PC','UNIT','UNITS','ITEM','EACH']);
const qty=x=>Number.isFinite(Number(x))&&Number(x)>0?Number(x):0;
const uom=x=>String(x||'EA').trim().toUpperCase();
const role=x=>String(x.metadata?.inventory_control_level||'UNSPECIFIED').toUpperCase();
const packageType=x=>String(x.package_type||'UNSPECIFIED').trim().toUpperCase();
const isFinal=x=>x.metadata?.editor_draft!==true&&(String(x.processing_status||'').toLowerCase()==='processed'||String(x.status||'').toLowerCase()==='received');
const add=(mapping,key,value)=>mapping.set(key,(mapping.get(key)||0)+value);
const merge=(into,from)=>{for(const [key,value] of from)add(into,key,value)};
const order=new Intl.Collator(undefined,{numeric:true,sensitivity:'base'});
export function packingOrder(a,b){if(a.metadata?.entry_mode==='PACKING_BUILDER'&&b.metadata?.entry_mode==='PACKING_BUILDER'){const d=order.compare(a.description||'',b.description||'');if(d)return d}return String(a.created_at||'').localeCompare(String(b.created_at||''))||order.compare(a.handling_unit_code||a.id,b.handling_unit_code||b.id)}
export const packingNumber=n=>Number(n||0).toLocaleString(undefined,{maximumFractionDigits:6});
export function packagingTypeLabel(type,count=2){const key=String(type||'Package').toUpperCase();const labels={PALLET:['pallet','pallets'],BOX:['box','boxes'],CARTON:['carton','cartons'],CRATE:['crate','crates'],CASE:['case','cases'],BAG:['bag','bags'],DRUM:['drum','drums'],BUNDLE:['bundle','bundles'],ROLL:['roll','rolls'],UNSPECIFIED:['package','packages']};const labelsFor=labels[key];if(labelsFor)return labelsFor[count===1?0:1];const v=key.toLowerCase().replaceAll('_',' ');return count===1?v:v.endsWith('s')?v:v+'s'}
export function formatPackageCounts(counts){return [...counts].filter(([,v])=>v>0).map(([k,v])=>packingNumber(v)+' '+packagingTypeLabel(k,v)).join(' · ')}
export function formatStockCounts(counts,words=false){return [...counts].filter(([,v])=>v>0).map(([k,v])=>packingNumber(v)+' '+(words&&pieceTypes.has(k)?(v===1?'piece':'pieces'):k)).join(' · ')}
export function getPackingModel(rows){
 const visible=rows.filter(isFinal),byId=new Map(visible.map(x=>[x.id,x])),children=new Map(),rollups=new Map(),packageRows=new Map(),stockRows=[],groups=new Map(),unclassified=[],overlapping=[],orphans=[],cycles=[],groupedParents=[],ordered=[],visited=new Set();
 for(const x of visible){const p=x.parent_id&&byId.has(x.parent_id)?x.parent_id:null;if(x.parent_id&&!p)orphans.push(x);if(!children.has(p))children.set(p,[]);children.get(p).push(x)}
 for(const list of children.values())list.sort(packingOrder);
 const pack=x=>role(x)==='PACKAGING'||!pieceTypes.has(packageType(x))&&packageType(x)!=='UNSPECIFIED'||(children.get(x.id)||[]).length>0;
 const totals={packages:new Map(),rootPackages:new Map(),stock:new Map(),equivalents:new Map(),rootHandling:new Map()};
 const walk=(x,path=[],controlled=false)=>{
  if(visited.has(x.id)){cycles.push(x);return {packages:new Map(),stock:new Map(),equivalents:new Map()}}
  visited.add(x.id);const isPackage=pack(x),q=qty(x.quantity),stockRole=role(x),r={packages:new Map(),stock:new Map(),equivalents:new Map(),descendantPackages:new Map(),isPackage,stockRole,rootId:path[0]?.id||x.id};
  ordered.push({row:x,depth:path.length,path:[...path,x]});
  if(isPackage){add(r.packages,packageType(x),q);add(totals.packages,packageType(x),q);packageRows.set(x.id,x);if(!path.length)add(totals.rootPackages,packageType(x),q)}
  if(!path.length)add(totals.rootHandling,uom(x.uom),q);
  if(stockRole==='UNSPECIFIED')unclassified.push(x);if((children.get(x.id)||[]).length&&q!==1)groupedParents.push(x);
  if(stockRole==='INVENTORY'){
   if(controlled)overlapping.push(x);
   else{
    const unit=uom(x.uom),conversion=x.metadata?.wr_details?.packaging,convQty=qty(conversion?.contents_quantity),convUnit=conversion?.contents_uom?uom(conversion.contents_uom):null;
    add(r.stock,unit,q);add(totals.stock,unit,q);if(convQty&&convUnit){add(r.equivalents,convUnit,convQty*q);add(totals.equivalents,convUnit,convQty*q)}
    const sku=String(x.sku||'').trim(),part=String(x.part_number||'').trim(),identifier=sku||part,display=conversion?.contents_description||x.description||identifier||'Unidentified item';
    // Group SKU/part + stock UOM, but preserve lot and compliance distinctions below.
    const key=JSON.stringify([identifier?sku?'sku':'part':'unidentified',identifier||x.id,unit]);
    let g=groups.get(key);if(!g){g={key,sku,part,description:display,uom:unit,quantity:0,packages:new Map(),packageIds:new Set(),palletIds:new Set(),boxIds:new Set(),equivalents:new Map(),variants:new Map(),lines:[]};groups.set(key,g)}
    g.quantity+=q;g.lines.push(x.id);if(convQty&&convUnit)add(g.equivalents,convUnit,convQty*q);
    for(const p of [...path,x])if(pack(p)&&!g.packageIds.has(p.id)){g.packageIds.add(p.id);add(g.packages,packageType(p),qty(p.quantity));if(packageType(p)==='PALLET')g.palletIds.add(p.id);if(['BOX','CARTON','CASE'].includes(packageType(p)))g.boxIds.add(p.id)}
    const d=x.metadata?.wr_details||{},custom=d.customs||{},commercial=d.commercial||{},hazmat=d.hazmat||{},exp=d.export||{};
    const detail={lot:x.lot_number||'',origin:custom.origin||'',hts:custom.hts||'',manufacturer:custom.manufacturer||'',entry:custom.entry||'',admission:custom.admission||'',zone_status:custom.zone_status||'',po:commercial.po||'',invoice:commercial.invoice||'',hazmat:hazmat.un||'',itn:exp.itn||''};
    const vk=JSON.stringify(detail);if(!g.variants.has(vk))g.variants.set(vk,{...detail,quantity:0});g.variants.get(vk).quantity+=q;
    stockRows.push({row:x,group:g,path:[...path,x]});
   }
  }
  for(const child of children.get(x.id)||[]){const sub=walk(child,[...path,x],controlled||stockRole==='INVENTORY');merge(r.packages,sub.packages);merge(r.descendantPackages,sub.packages);merge(r.stock,sub.stock);merge(r.equivalents,sub.equivalents)}
  rollups.set(x.id,r);return r;
 };
 for(const x of children.get(null)||[])walk(x);
 // Invalid cyclic structures are not included in totals. Surface the issue instead.
 for(const x of visible)if(!visited.has(x.id))cycles.push(x);
 return {totals,groups:[...groups.values()].sort((a,b)=>order.compare(a.sku||a.part||a.description,b.sku||b.part||b.description)),rollups,ordered,stockRows,packageRows,children,unclassified,overlapping,orphans,cycles,groupedParents,visibleCount:visible.length,draftCount:rows.length-visible.length,roots:children.get(null)||[]};
}
export function packingWarnings(m){return [m.unclassified.length?m.unclassified.length+' finalized line(s) not assigned an inventory role; excluded from inventory totals.':'',m.overlapping.length?m.overlapping.length+' nested stock line(s) excluded because an ancestor controls inventory.':'',m.orphans.length?m.orphans.length+' line(s) have a missing/unfinalized parent.':'',m.cycles.length?m.cycles.length+' line(s) have invalid circular packaging; excluded.':'',m.groupedParents.length?m.groupedParents.length+' grouped package line(s) have contents recorded as line totals; individual package allocation is not specified.':'',m.draftCount?m.draftCount+' unfinished line(s) excluded from totals.':''].filter(Boolean)}
export function packingConfigPreview(config){const levels=config.levels||[],items=config.items||[],control=config.control||'items',errors=[],packages=new Map(),stock=new Map(),equivalents=new Map();let multiplier=1,records=0;if(levels.length>6||!items.length||items.length>20)errors.push('Use up to 6 packaging levels and 1–20 product lines.');if(control==='package'&&(!levels.length||items.length!==1))errors.push('Sealed package control needs a packaging level and one product.');for(const l of levels){const n=Number(l.count);if(!Number.isInteger(n)||n<1||n>100||!l.type||pieceTypes.has(l.type)||!l.uom){errors.push('Enter 1–100 packages per level and choose a package type.');continue}multiplier*=n;records+=multiplier;add(packages,l.type,multiplier)}for(const item of items){const n=Number(item.quantity);if(!Number.isFinite(n)||n<=0||n>1e9||!item.uom){errors.push('Each inventory line needs a positive quantity and UOM.');continue}if(!String(item.sku||item.part_number||item.description||'').trim())errors.push('Enter a SKU, part number or description for each product.');if(control==='package'){if(levels.length){add(stock,levels.at(-1).uom,multiplier);add(equivalents,uom(item.uom),multiplier*n)}}else add(stock,uom(item.uom),multiplier*n)}if(control!=='package')records+=multiplier*items.length;if(records>500)errors.push('Maximum 500 actual records per build. Add more in another build.');return {packages,stock,equivalents,records,errors:[...new Set(errors)]}}
