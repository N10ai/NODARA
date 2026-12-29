const assert=require('node:assert/strict');
(async()=>{
 const m=await import('../src/operations-report-model.js');
 const s=m.sheetAt(m.parseDelimited('SKU\tDescription\tQuantity\tUOM\tPO\tSO\tInvoice\tPallet\n001\tPhones\t25\tEA\tPO1\tSO1\tI1\tP1\n002\tCases\t10\tEA\tPO1\tSO1\tI1\tP1'));
 const map=m.suggest(s.headers),r=m.normalizeSchedule(s,map);console.log('mapping',map);assert.deepEqual(r.issues,[]);assert.equal(r.rows[0].sku,'001');assert.equal(r.rows[0].po,'PO1');assert.equal(r.rows[0].so,'SO1');assert.equal(r.rows[0].invoice,'I1');assert.equal(r.rows[0].pallet,'P1');
 const a=r.rows.map(x=>({...x,quantity:''}));assert.equal(m.previewComparison(r.rows,a,['item']),null);a[0].quantity='20';a[1].quantity='0';a.push({...r.rows[0],sku:'OTHER',quantity:'2'});assert.ok(m.validRows(a));const c=m.previewComparison(r.rows,a,['item','po']);assert.deepEqual(c.map(x=>x.status),['SHORTAGE','SHORTAGE','OVERAGE']);assert.deepEqual(c.map(x=>x.variance),[-5,-10,2]);
 const miss=m.previewComparison([{...r.rows[0],po:''}],[{...a[0],po:''}],['item','po']);assert.equal(miss.length,2);assert.ok(miss.every(x=>x.status==='UNMAPPED'));assert.equal(m.previewComparison([r.rows[0]],[{...r.rows[0],uom:'BOX'}],['item']).length,2);
 const comma=m.sheetAt(m.parseDelimited('SKU;Qty;UOM\n0001;1.234,56;EA'));assert.equal(m.normalizeSchedule(comma,m.suggest(comma.headers),{numberFormat:'comma'}).rows[0].quantity,'1234.56');
 const o=m.fromExtraction({document_type:'COMMERCIAL_INVOICE',document_number:'I-1',cargo:[{sku:'001',quantity:null,uom:'EA'}],references:[{type:'PO',value:'A'},{type:'PO',value:'B'}]});assert.equal(o.rows[0].quantity,'');assert.equal(o.rows[0].po,'');assert.equal(o.rows[0].invoice,'I-1');assert.equal(m.csvCell('=HYPERLINK("bad")'),'"\'=HYPERLINK(""bad"")"');
 console.log('PASS operations report model: references, leading zeros, zero counts, shortages, overages, missing grouping, UOM, locale, OCR ambiguity, safe CSV');
})().catch(e=>{console.error(e);process.exitCode=1});
