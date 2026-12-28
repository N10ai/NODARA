const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path');
(async()=>{
 const source=file=>fs.readFileSync(path.join(__dirname,'../src',file),'utf8');
 const uri=s=>'data:text/javascript;base64,'+Buffer.from(s).toString('base64');
 const model=await import(uri(source('ftz-import-model.js').replace('./wr-import-model.js?v=20261228-stockcore1',uri(source('wr-import-model.js')))));
 const {parseDelimited,sheetAt,mapFTZ,normalizeFTZ,csvText}=model;
 const check=(text,opts={},customs=[])=>{const s=sheetAt(parseDelimited(text));return normalizeFTZ(s,mapFTZ(s.headers,customs),opts)};
 let r=check('Admission number\tZone status\tSKU\tQty\tUOM\tHTS code\tLine value\tCurrency\tClient batch\nA-001\tPF\t000123\t25\tEA\t08517\t62.50\tUSD\t0009\nA-002\tNPF\t00456\t2\tBOX\t00101\t10\tUSD\t0020',{register:true},['Client batch']);
 assert.deepEqual(r.errors,[]);assert.equal(r.admissions,2);assert.equal(r.rows[0].part_number,'000123');assert.equal(r.rows[0].details.hts,'08517');assert.equal(r.rows[0].details.custom['Client batch'],'0009');assert.equal(r.rows[0].details.line_value,'62.50');assert.equal(r.totals.length,2);
 r=check('SKU;Qty;UOM;Line value;Currency\n001;1.234,50;KG;2.500,25;EUR',{numberFormat:'comma'});assert.deepEqual(r.errors,[]);assert.equal(r.rows[0].quantity,'1234.50');assert.equal(r.rows[0].details.line_value,'2500.25');
 assert.ok(check('SKU,Qty,UOM\nA,0,EA').errors.length);assert.ok(check('SKU,Qty,UOM,Unit value,Line value,Currency\nA,1,EA,2,2,USD').errors.length);assert.ok(check('Admission number,Zone status,SKU,Qty,UOM\nA,PF,X,1,EA\nA,NPF,X,1,EA',{register:true}).errors.length);
 assert.match(csvText([{key:'=HYPERLINK("x")'}],[{key:'key'}]),/'=HYPERLINK/);console.log('PASS FTZ import model: TSV, CSV, admission grouping, numeric culture, leading zeros, custom fields, validations, CSV formula protection');
})().catch(e=>{console.error(e);process.exit(1)});
