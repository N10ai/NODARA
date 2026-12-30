const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
(async()=>{
 const source=fs.readFileSync(path.resolve(__dirname,'../src/ftz-book-line-editor.js'),'utf8').replace(/import \{supabase\}[^\n]+/,'');
 const {reusableDetails,DETAIL_GROUPS,DETAIL_KEYS,LINE_KEYS}=await import('data:text/javascript;base64,'+Buffer.from(source).toString('base64'));
 const prior={part_number:'000123',description:'Phone case',uom:'EA',quantity:30,details:{hts:'3926.90',origin:'CN',manufacturer_id:'MID',invoice:'OLD',uin:'OLD-UIN',unit_value:3,lot_number:'OLD-LOT'}};
 const reuse=reusableDetails(prior,'prior');assert.equal(reuse.part_number,'000123');assert.equal(reuse.hts,'3926.90');assert.equal(reuse.manufacturer_id,'MID');for(const k of ['quantity','invoice','uin','lot_number','unit_value'])assert.ok(!(k in reuse),k+' must not be reused');
 const master=reusableDetails({sku:'ABC',description:'Cable',base_uom:'EA',metadata:{hs_code:'8544',country_origin:'MX',manufacturer_id:'MXMID'}},'master');assert.equal(master.hts,'8544');assert.equal(master.origin,'MX');
 assert.equal(new Set([...DETAIL_KEYS,...LINE_KEYS]).size,DETAIL_KEYS.length+LINE_KEYS.length);assert.equal(DETAIL_GROUPS.length,6);
 console.log('PASS FTZ case entry: stable master/prior defaults; no copied transactional quantities, invoice, lot, value or UIN; distinct field mappings');
})().catch(e=>{console.error(e);process.exit(1)});
