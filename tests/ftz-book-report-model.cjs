const assert=require('node:assert/strict');
(async()=>{
 const {fillReportLine,reportTotals,reportWarnings,columnsFor}=await import('../src/ftz-book-report-model.js');
 const item={id:'a',line_id:'l',observed_quantity:24,expected_quantity:25,uom:'EA',notes:'Short 1',snapshot:{snapshot_version:2,snapshot_source:'WITHDRAWAL_SNAPSHOT',admission_number:'A001',source_line:'001',zone_status:'PF',part_number:'000123',description:'Phone cases',admitted_quantity:100,tally_in_reference:'TIN-1',details:{hts:'3926.90',manufacturer_id:'MID1',origin:'CN',unit_weight:'0.5',weight_uom:'KG',weight_type:'GROSS',unit_value:'2.50',currency:'USD',invoice:'INV-1',po:'PO-1'}}};
 const header={entry_type:'7512',entry_number:'OUT-123'};
 const r=fillReportLine(item,{details:{hts:'WRONG',unit_value:999}}, {resolution:'EXPLAINED',notes:'Shortage investigated'},header);
 assert.equal(r.hts,'3926.90');assert.equal(r.quantity,24);assert.equal(r.variance,-1);assert.equal(r.line_value,60);assert.equal(r.total_weight,12);assert.equal(r.gross_weight_lb,26.455471);assert.equal(r.entry_number,'OUT-123');assert.equal(r.tally_in_reference,'TIN-1');assert.equal(r.resolution,'EXPLAINED');
 const manual=fillReportLine(item,{}, {},header,{entry_number:'OTHER',gross_weight_lb:'10',value_usd:'123',packages:'2',package_type:'CTN'});assert.equal(manual.gross_weight_lb,10);assert.equal(manual.entry_number,'OTHER');assert.equal(manual.value_usd,123);
 const prorated=fillReportLine({...item,snapshot:{...item.snapshot,details:{line_value:250,currency:'EUR',unit_weight:1,weight_uom:'KG',weight_type:'NET'}}});assert.equal(prorated.line_value,60);assert.equal(prorated.value_usd,null);assert.equal(prorated.gross_weight_lb,null);assert.equal(prorated.value_basis,'Prorated original line value');
 const legacy=fillReportLine({...item,snapshot:{admission_number:'A001'}},{quantity:100,details:{hts:'CURRENT'}});assert.equal(legacy.snapshot_source,'LEGACY_CURRENT_ADMISSION_DETAILS');assert.ok(reportWarnings('TRANSFER',{},[legacy]).some(x=>x.includes('legacy')));
 const sums=reportTotals([r,prorated]);assert.deepEqual(sums.values,[{unit:'USD',value:60},{unit:'EUR',value:60}]);assert.equal(sums.quantities[0].value,48);assert.equal(sums.grossKnown,1);assert.ok(columnsFor('TRANSFER').some(c=>c.key==='tally_in_reference'));
 console.log('PASS FTZ report math: actual tally quantity, immutable recorded customs details, unit and prorated values, currency separation, gross-only conversion, legacy review, document overrides');
})().catch(e=>{console.error(e);process.exit(1)});
