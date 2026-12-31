const assert=require('node:assert/strict');
(async()=>{
 const {normalizeBook,mapBook,sheetAt,parseDelimited}=await import('../src/ftz-book-model.js');
 const {makeProfile,applyProfile,carryAdmissionHeaders,exactUnitTotals,suspectBalanceHeaders,assertContext,detectHeader,prepareSheet}=await import('../src/ftz-import-workflow-model.js');
 const sheet=sheetAt(parseDelimited('Admission,Line,Date,Customer,SKU,Qty,UOM,Zone status\nADM-A,001,2026-12-01,Acme,00001,10,EA,PF\n,002,,,00002,4,EA,\nADM-B,001,2026-12-03,,00003,5,BOX,NPF\n,002,,,00004,2,BOX,'));
 const mapping=mapBook(sheet.headers),filled=carryAdmissionHeaders(sheet,mapping);
 assert.equal(filled.count,2);assert.equal(filled.sheet.rows[1].cells[0],'ADM-A');assert.equal(filled.sheet.rows[1].cells[2],'2026-12-01');assert.equal(filled.sheet.rows[1].cells[7],'');assert.equal(filled.sheet.rows[3].cells[3],'');assert.equal(sheet.rows[1].cells[0],'');
 const p=normalizeBook(filled.sheet,mapping);assert.equal(p.errors.length,0);assert.equal(p.entries.length,4);assert.deepEqual(exactUnitTotals(p.rows),[{uom:'BOX',quantity:'7'},{uom:'EA',quantity:'14'}]);assert.ok(assertContext(p.rows,{admission_number:'ADM-A'}));
 const profile=makeProfile(['SKU','QTY','Custom: X','X','X'],['part_number','quantity','custom:X','','notes'],'comma',true);
 const re=applyProfile(['QTY','SKU','X','X','Custom: X','Date'],profile);assert.deepEqual(re.mapping,['quantity','part_number','','notes','custom:X','admission_date']);assert.equal(re.matched,5);assert.equal(re.numberFormat,'comma');assert.equal(re.carryHeaders,true);
 assert.equal(exactUnitTotals([{uom:'EA',quantity:'999999999999.999999'},{uom:'EA',quantity:'0.000001'}])[0].quantity,'1000000000000');
 assert.deepEqual(suspectBalanceHeaders(['Closing Balance','On Hand Qty','Admitted quantity']),['Closing Balance','On Hand Qty']);
 const bad=normalizeBook(sheetAt(parseDelimited('Admission,Line,Date,SKU,Qty,UOM\nA,1,2026-12-01,A,-3,EA')),mapBook(['Admission','Line','Date','SKU','Qty','UOM']));assert.equal(bad.rows.length,0);assert.equal(bad.entries[0].sourceRow,2);assert.ok(bad.entries[0].errors.length);
 assert.equal(detectHeader([['Report title'],['Generated 2026-12-30'],['SKU','Qty','UOM'],['ABC','5','EA']]),2);assert.equal(prepareSheet([['SKU','Qty'],['ABC','5','EA']],0).sheet.headers[2],'Column 3');
 console.log('PASS: grouped header carry-down, no item field propagation, profile reordering and duplicate headers, exact UOM totals, context restriction, source-row validation');
})().catch(e=>{console.error(e);process.exit(1)})
