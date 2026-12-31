const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),{JSDOM}=require('jsdom');
(async()=>{
 const dom=new JSDOM('<main></main>',{url:'http://localhost'});global.document=dom.window.document;global.Option=dom.window.Option;
 const models={...await import('../src/ftz-book-model.js'),...await import('../src/ftz-import-workflow-model.js'),...await import('../src/ftz-withdrawal-import-model.js')};
 let checks=0,commitCalls=0;const profiles=[],completed=[];const lineId='00000000-0000-4000-8000-000000000001';
 class Q{select(){return this}eq(k,v){if(k==='id')this.id=v;return this}order(){return this}limit(){return this}single(){this.one=true;return this}insert(v){this.created={...v,id:'p'+profiles.length};profiles.push(this.created);return this}update(v){this.patch=v;return this}then(ok,bad){if(this.patch){this.created=profiles.find(p=>p.id===this.id);Object.assign(this.created,this.patch)}return Promise.resolve({data:this.one?this.created:profiles.filter(p=>p.active)}).then(ok,bad)}}
 const supabase={from:()=>new Q(),rpc:async(n,a)=>{
  assert.equal(a.p_organization_id,'O1');
  if(n==='nodara_ftz_book_import_withdrawals'){commitCalls++;assert.equal(a.p_rows[0].matched_line_id,lineId);assert.equal(a.p_rows[0].source_line,'001');assert.equal(a.p_rows[0].quantity,'5');assert.equal(a.p_source_file,'Clipboard');if(commitCalls===1)return {error:{message:'Balance changed since review'}};return {data:{transactions:1,added:1,skipped:0}}}
  assert.equal(n,'nodara_ftz_book_withdrawal_preview');checks++;
  const rows=a.p_rows.map((r,i)=>({row_index:i+1,status:!r.source_line?'INVALID':r.quantity==='99'?'BALANCE_CONFLICT':'NEW',issue:!r.source_line?'Multiple matches':r.quantity==='99'?'Projected balance is negative':'',operation_number:r.operation_number,admission_number:r.admission_number,line_id:r.source_line?lineId:null,source_line:r.source_line,part_number:r.part_number,uom:r.uom,options:r.source_line?[{source_line:r.source_line,id:lineId,part_number:r.part_number,uom:r.uom}]:[{source_line:'001',id:lineId,part_number:r.part_number,uom:r.uom},{source_line:'002',id:'other',part_number:r.part_number,uom:r.uom}],current_balance:r.source_line?'10':null,batch_withdrawals:r.quantity,projected_balance:String(10-Number(r.quantity)),lowest_balance:String(10-Number(r.quantity))}));
  return {data:{rows,transactions:rows.some(r=>r.status==='NEW')?1:0,new:rows.filter(r=>r.status==='NEW').length,identical:0,problems:rows.filter(r=>r.status!=='NEW').length}}
 }};
 global.__mock={...models,supabase,openExcel:()=>{throw Error('Not tested')}};
 const src=fs.readFileSync(path.resolve(__dirname,'../src/ftz-withdrawal-import.js'),'utf8').replace(/^import .*$/gm,'');
 const {openWithdrawalImport}=await import('data:text/javascript;base64,'+Buffer.from('const {supabase,parseDelimited,prepareSheet,exactUnitTotals,WITHDRAWAL_FIELDS,mapWithdrawal,detectWithdrawalHeader,withdrawalProfile,applyWithdrawalProfile,normalizeWithdrawals,withdrawalBalanceRows,openExcel}=globalThis.__mock;\n'+src).toString('base64'));
 const esc=v=>String(v??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
 const field=(id,l,v='',attrs='')=>'<label><span>'+esc(l)+'</span><input id="'+id+'" value="'+esc(v)+'" '+attrs+'></label>';
 const select=(id,l,opts,v)=>'<label>'+esc(l)+'<select id="'+id+'">'+opts.map(([k,n])=>'<option value="'+esc(k)+'" '+(String(v)===String(k)?'selected':'')+'>'+esc(n)+'</option>').join('')+'</select></label>';
 const modal=(t,s,body)=>{const d=document.createElement('dialog');d.open=true;d.innerHTML=body;document.body.append(d);return {d,$:q=>d.querySelector(q),close:()=>d.remove()}};
 const table=(cols,rs,opt={})=>'<table><tbody>'+rs.map(r=>'<tr>'+cols.map(c=>'<td>'+(c.render?c.render(r):esc(r[c.key]))+'</td>').join('')+(opt.rowAction?'<td>'+opt.rowAction(r)+'</td>':'')+'</tr>').join('')+'</tbody></table>';
 const h={esc,field,select,modal,table,section:(a,b)=>'<h3>'+esc(a)+'</h3><p>'+esc(b)+'</p>',info:x=>'<p>'+esc(x)+'</p>',empty:esc,errorBox:x=>'<p role="alert">'+esc(x)+'</p>',metric:(a,b)=>'<span>'+esc(a)+': '+esc(b)+'</span>',chip:esc,dl:()=>{},runButton:(b,fn,err)=>async()=>{if(b.disabled)return;b.disabled=true;try{await fn()}catch(e){err(e)}finally{if(b.isConnected)b.disabled=false}}};
 openWithdrawalImport({org:'O1',h,context:null,onImported:async(result,rows)=>completed.push({result,rows})});
 const q=s=>document.querySelector(s),fill=(s,v)=>{assert.ok(q(s),s);q(s).value=v},click=async(s,delay=20)=>{assert.ok(q(s),s);q(s).click();await new Promise(r=>setTimeout(r,delay))};
 fill('[data-wd-paste]','Withdrawal #,Withdrawal date,Admission,SKU,Qty,UOM\nWD-001,2026-12-01,000123,00099,99,EA');await click('[data-wd-read]');
 assert.equal(q('[data-wd-panel="mapping"]').hidden,false);
 fill('#wd-profile-name','Withdrawal worksheet');await click('[data-wd-save-profile]');assert.equal(profiles.length,1);assert.ok(profiles[0].metadata.mapping_profile);
 await click('[data-wd-remove-profile]');await click('[data-remove]');assert.equal(profiles[0].active,false);
 await click('[data-wd-next]',240);assert.match(q('[data-wd-rows]').textContent,/Multiple matches/);assert.equal(q('[data-wd-commit]').disabled,true);
 await click('[data-wd-edit="2"]');fill('#wd-candidate','001');q('#wd-candidate').dispatchEvent(new dom.window.Event('change'));assert.equal(q('#wd-edit-source_line').value,'001');await click('[data-correct]',240);
 assert.match(q('[data-wd-rows]').textContent,/Insufficient balance/);assert.match(q('[data-wd-balances]').textContent,/-89 EA/);assert.equal(q('[data-wd-commit]').disabled,true);
 await click('[data-wd-edit="2"]');fill('#wd-edit-quantity','5');await click('[data-correct]',240);assert.match(q('[data-wd-balances]').textContent,/5 EA/);assert.equal(q('[data-wd-commit]').disabled,true);
 await click('[data-wd-confirm]');assert.equal(q('[data-wd-commit]').disabled,false);await click('[data-wd-commit]');assert.equal(completed.length,0);assert.equal(q('[data-wd-commit]').disabled,true);assert.match(q('[data-wd-error]').textContent,/Balance changed/);
 await click('[data-wd-retry]',240);assert.equal(q('[data-wd-commit]').disabled,true);await click('[data-wd-confirm]');await click('[data-wd-commit]');assert.equal(completed.length,1);assert.equal(completed[0].rows[0].admission_number,'000123');assert.equal(checks,4);assert.equal(commitCalls,2);
 console.log('PASS: withdrawal staged import, saved mapping, ambiguous match selection, balance review, explicit confirmation, stale commit recovery and import');
})().catch(e=>{console.error(e);process.exit(1)});
