/* Pure packing projection regression: node tests/wr-packing-model.cjs */
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict');
(async()=>{
const {getPackingModel,packingConfigPreview,packingWarnings}=await import('data:text/javascript;base64,'+fs.readFileSync(path.resolve(__dirname,'../src/wr-packing-model.js')).toString('base64'));
const row=(id,parent,type,quantity,uom,role,extra={})=>({id,parent_id:parent,package_type:type,quantity,uom,processing_status:'processed',metadata:{inventory_control_level:role,wr_details:{}},...extra});
const cargo=[];for(let p=1;p<=2;p++){cargo.push(row('p'+p,null,'PALLET',1,'PLT','PACKAGING'));for(let b=1;b<=10;b++){const id='b'+p+'-'+b; cargo.push(row(id,'p'+p,'BOX',1,'BOX','PACKAGING'),row(id+'a',id,'PIECE',25,'EA','INVENTORY',{sku:'A'}),row(id+'b',id,'PIECE',3,'EA','INVENTORY',{sku:'B'}))}}
let m=getPackingModel(cargo);assert.equal(m.totals.packages.get('PALLET'),2);assert.equal(m.totals.packages.get('BOX'),20);assert.equal(m.totals.stock.get('EA'),560);assert.equal(m.groups.find(g=>g.sku==='A').quantity,500);assert.equal(m.groups.find(g=>g.sku==='B').quantity,60);assert.equal(m.groups.find(g=>g.sku==='A').packages.get('BOX'),20);assert.equal(m.groups.find(g=>g.sku==='B').packages.get('BOX'),20);assert.equal(m.rollups.get('p1').stock.get('EA'),280);assert.equal(m.rollups.get('b1-1').stock.get('EA'),28);assert.deepEqual(packingWarnings(m),[]);
cargo.push(row('sealed',null,'BOX',1,'BOX','INVENTORY',{sku:'SEALED',metadata:{inventory_control_level:'INVENTORY',wr_details:{packaging:{contents_quantity:25,contents_uom:'EA'}}}}));m=getPackingModel(cargo);assert.equal(m.totals.stock.get('BOX'),1);assert.equal(m.totals.stock.get('EA'),560);assert.equal(m.totals.equivalents.get('EA'),25);
cargo.push(row('draft','p1','PIECE',999,'EA','INVENTORY',{metadata:{editor_draft:true,inventory_control_level:'INVENTORY'}}),row('overlap','sealed','PIECE',25,'EA','INVENTORY',{sku:'SEALED'}),row('unknown',null,'BOX',2,'BOX','UNSPECIFIED'));m=getPackingModel(cargo);assert.equal(m.totals.stock.get('EA'),560);assert.equal(m.overlapping.length,1);assert.equal(m.unclassified.length,1);assert.equal(m.draftCount,1);
const conf={control:'items',levels:[{type:'PALLET',uom:'PLT',count:2},{type:'BOX',uom:'BOX',count:10}],items:[{sku:'A',quantity:25,uom:'EA'}]};
let p=packingConfigPreview(conf);assert.equal(p.records,42);assert.equal(p.stock.get('EA'),500);assert.deepEqual(p.errors,[]);p=packingConfigPreview({...conf,control:'package'});assert.equal(p.records,22);assert.equal(p.stock.get('BOX'),20);assert.equal(p.equivalents.get('EA'),500);assert.ok(!p.stock.has('EA'));
assert.ok(packingConfigPreview({...conf,levels:[{type:'PALLET',uom:'PLT',count:100},{type:'BOX',uom:'BOX',count:100}]}).errors.length);assert.ok(packingConfigPreview({...conf,levels:[{type:'PALLET',uom:'PLT',count:1.5}]}).errors.length);assert.ok(packingConfigPreview({...conf,items:[{sku:'X',quantity:0,uom:'EA'}]}).errors.length);
// One pallet with 5 boxes of A and 5 boxes of B.
const a={sku:'A',quantity:25,uom:'EA',placement:'per_parent',package_range:'1-5'},b={sku:'B',quantity:10,uom:'EA',placement:'per_parent',package_range:'6-10'};
const mixed={...conf,levels:[{...conf.levels[0],count:1},conf.levels[1]],items:[a,b]};
p=packingConfigPreview(mixed);assert.deepEqual(p.errors,[]);assert.equal(p.records,21);assert.equal(p.stock.get('EA'),175);assert.equal(p.unassigned,0);assert.deepEqual(p.placement[0].indices,[1,2,3,4,5]);assert.deepEqual(p.placement[1].indices,[6,7,8,9,10]);
p=packingConfigPreview({...conf,items:[a,b]});assert.equal(p.records,42);assert.equal(p.stock.get('EA'),350);assert.deepEqual(p.placement[0].indices,[1,2,3,4,5,11,12,13,14,15]);
p=packingConfigPreview({...conf,items:[{...a,placement:'global',package_range:'1-10'},{...b,placement:'global',package_range:'11-20'}]});assert.deepEqual(p.errors,[]);assert.equal(p.records,42);assert.equal(p.unassigned,0);
p=packingConfigPreview({...mixed,items:[{...a,package_range:'1,3,5'},{...b,package_range:'1,3,5'}]});assert.equal(p.records,17);assert.equal(p.unassigned,7);
assert.ok(packingConfigPreview({...mixed,items:[{...a,package_range:'1-11'}]}).errors.length);
assert.ok(packingConfigPreview({...mixed,items:[{...a,package_range:'5-1'}]}).errors.length);
console.log('PASS packing: 2 pallets / 20 mixed boxes, separate SKU counts, sealed conversions, draft & nested duplicate protection, creation bounds.');
})().catch(e=>{console.error(e);process.exitCode=1})
