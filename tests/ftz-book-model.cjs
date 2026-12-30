const assert=require('node:assert/strict');
(async()=>{
 const {normalizeBook,mapBook,sheetAt,parseDelimited,bookDate,csvText,flatBook}=await import('../src/ftz-book-model.js');
 const read=(s,defaults={},mapping)=>{const sheet=sheetAt(parseDelimited(s));return normalizeBook(sheet,mapping||mapBook(sheet.headers),defaults)};
 const good=read('FTZ Admission No,Line No,Date Admitted,SKU,Qty,UOM,FTZ Status,Customer,HTS code,Country of Origin,Line value,Currency,Custom: Supplier Lot\nA-001,0001,12/29/2026,000123,50,EA,PF,Acme,08517,CN,100.25,USD,0009');
 assert.equal(good.errors.length,0);assert.equal(good.rows[0].part_number,'000123');assert.equal(good.rows[0].source_line,'0001');assert.equal(good.rows[0].details.hts,'08517');assert.equal(good.rows[0].details.custom['Supplier Lot'],'0009');assert.equal(good.rows[0].admission_date,'2026-12-29');assert.equal(flatBook(good.rows[0]).line_value,'100.25');
 const expanded=read('Admission,Line,Date,SKU,Qty,UOM,Manufacturer name,Manufacturer address,MID,HTS description,Unit weight,Weight UOM,Weight type,SO,Tally-in reference\nA-012,1,2026-12-28,X,12,EA,Maker,123 Fake Rd,MID123,Tariff,0.5,KGS,GROSS,SO-1,TIN-1');assert.equal(expanded.errors.length,0);assert.equal(expanded.rows[0].details.unit_weight,'0.5');assert.equal(expanded.rows[0].details.weight_uom,'KG');assert.equal(expanded.rows[0].details.manufacturer_name,'Maker');assert.equal(expanded.rows[0].details.so,'SO-1');assert.equal(expanded.rows[0].details.tally_in_reference,'TIN-1');
 const incomplete=read('SKU\tQty\tUOM\nA\t12\tEA',{admission_number:'A02',admission_date:'2026-12-28'});assert.equal(incomplete.errors.length,0);assert.equal(incomplete.rows[0].source_line,'001');assert.equal(incomplete.rows[0].zone_status,'UNKNOWN');assert.ok(incomplete.warnings.length);
 assert.ok(read('SKU,Qty,UOM\nA,12,EA\nB,3,EA',{admission_number:'A02',admission_date:'2026-12-28'}).errors.length);
 const generated=read('SKU,Qty,UOM\nA,12,EA\nB,3,EA',{admission_number:'A02',admission_date:'2026-12-28',autoLine:true});assert.equal(generated.errors.length,0);assert.deepEqual(generated.rows.map(r=>r.source_line),['ROW-0001','ROW-0002']);
 assert.ok(read('Admission,Line,Date,SKU,Qty,UOM\nA,1,2026-12-28,A,1,EA\nA,1,2026-12-28,B,2,EA').errors.length);
 assert.ok(read('Admission,Line,Date,SKU,Qty,UOM\nA,1,2026-02-30,A,1,EA').errors.length);
 assert.ok(read('Admission,Line,Date,SKU,Qty,UOM\nA,1,2026-12-28,A,-1,EA').errors.length);
 assert.ok(read('Admission,Line,Date,SKU,Qty,UOM\nA,1,2026-12-28,A,1.0000001,EA').errors.length);
 assert.equal(bookDate('2026-02-29'),'');assert.equal(bookDate('2/29/2024'),'2024-02-29');
 assert.ok(csvText([{a:'=evil'}],[{key:'a',label:'A'}]).includes("'=evil"));
 console.log('PASS FTZ documentary import: Magaya-style headers, stable IDs, date validation, partial data review, metadata and duplicate protection');
})().catch(e=>{console.error(e);process.exit(1)});
