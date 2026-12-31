const assert=require('node:assert/strict');
(async()=>{
 const {mapWithdrawal,detectWithdrawalHeader,withdrawalProfile,applyWithdrawalProfile,normalizeWithdrawals,withdrawalBalanceRows}=await import('../src/ftz-withdrawal-import-model.js');
 const {prepareSheet}=await import('../src/ftz-import-workflow-model.js');
 const matrix=[['FTZ Withdrawal Report'],['Withdrawal #','Withdrawal date','214','Admission line','SKU','Qty out','UOM','7512','Consignee'],['WD-001','12/27/2026','000123','0001','0000123','5','EA','0007512','Destination'],['','','000124','0002','0000456','12','EA','','']];
 assert.equal(detectWithdrawalHeader(matrix),1);
 const {sheet}=prepareSheet(matrix,1),mapping=mapWithdrawal(sheet.headers),options={today:'2026-12-31',carry:true};
 const p=normalizeWithdrawals(sheet,mapping,options);assert.equal(p.errors.length,0);assert.equal(p.transactions,1);assert.equal(p.carried,1);assert.equal(p.rows[1].admission_number,'000124');assert.equal(p.rows[1].reference,'0007512');assert.equal(p.rows[0].source_line,'0001');assert.equal(p.rows[0].part_number,'0000123');assert.equal(p.rows[0].operation_date,'2026-12-27');
 const missing=structuredClone(sheet);missing.rows[1].cells[2]='';missing.rows[1].cells[6]='';const m=normalizeWithdrawals(missing,mapping,options);assert.equal(m.errors.length,1);assert.match(m.errors[0],/Admission number required/);assert.match(m.errors[0],/UOM required/);
 const changed=structuredClone(sheet);changed.rows[1].cells[7]='different';assert.equal(normalizeWithdrawals(changed,mapping,options).errors.length,2);
 const x=normalizeWithdrawals(sheet,mapping,{...options,context:{admission_number:'000123'}});assert.equal(x.errors.length,1);
 const corrected=normalizeWithdrawals(missing,mapping,{...options,overrides:new Map([[missing.rows[1].line,{admission_number:'000124',uom:'EA'}]])});assert.equal(corrected.errors.length,0);
 const profile=withdrawalProfile(sheet.headers,mapping,'dot',true);const reordered=[...sheet.headers].reverse();const applied=applyWithdrawalProfile(reordered,profile);assert.deepEqual(applied.mapping,[...mapping].reverse());assert.equal(applied.carry,true);
 assert.equal(mapWithdrawal(['Line','Withdrawal line','Admission line','Entry number'])[0],'');assert.deepEqual(mapWithdrawal(['Line','Withdrawal line','Admission line','Entry number']),['','','source_line','reference']);
 const balances=withdrawalBalanceRows({rows:[{line_id:'a',current_balance:'100',source_line:'',options:[{source_line:'001'}]},{line_id:'a',current_balance:'100'},{line_id:'b',current_balance:null}]});assert.equal(balances.length,1);assert.equal(balances[0].source_line,'001');
 console.log('PASS: header detection, safe grouped fields, leading zeros, corrections, UOM, context, saved mapping, source identity and unique balance rows')
})().catch(e=>{console.error(e);process.exit(1)})
