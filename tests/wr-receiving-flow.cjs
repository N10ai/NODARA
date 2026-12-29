/* Isolated receiving-editor DOM regression. npm install --no-save jsdom */
const {JSDOM}=require('jsdom'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm'),assert=require('node:assert/strict');
const root=path.resolve(__dirname,'..');
const read=f=>fs.readFileSync(path.join(root,'src',f),'utf8');
(async()=>{
 const dom=new JSDOM('<html><head></head><body><main id="main"></main></body></html>',{url:'https://nodara.test',runScripts:'outside-only',pretendToBeVisual:true}),w=dom.window,d=w.document,ctx=dom.getInternalVMContext(),alerts=[],calls=[];
 w.alert=m=>alerts.push(String(m));w.confirm=()=>true;w.__nodaraRoute='wr';
 w.fakeSupabase={rpc:async(name,args)=>{calls.push([name,args]);if(name==='nodara_wr_search_products')return {data:[]};if(name==='nodara_wr_save_new_item')return {data:{...args.p_data,id:'saved-'+calls.length,organization_id:'org',job_id:'job',metadata:{...args.p_data.metadata,editor_draft:false},current_location_id:args.p_location}};throw Error('Unexpected RPC '+name)}};
 vm.runInContext('const supabase=window.fakeSupabase',ctx);
 const tableExports='LB_PER_KG,cargoMetrics,displayMeasures,measurementColumns,getColumns,columnPicker,bindColumnPicker,resolveUnitProfile';
 vm.runInContext('const {'+tableExports+'}=(()=>{'+read('cargo-table-core.js').replace(/export /g,'')+';return {'+tableExports+'}})()',ctx);
 const packExports='getPackingModel,packingOrder,packingNumber,formatPackageCounts,formatStockCounts,packagingTypeLabel,packingWarnings,packingConfigPreview';
 vm.runInContext('const {'+packExports+'}=(()=>{'+read('wr-packing-model.js').replace(/export /g,'')+';return {'+packExports+'}})()',ctx);
 vm.runInContext(read('wr-canonical-v22.js').replace(/^import .*;$/gm,'').replace(/export async function/g,'async function'),ctx);
 vm.runInContext("S={wr:{id:'wr1',organization_id:'org',job_id:'job',status:'receiving'},job:{customer_id:'customer'},cargo:[],items:[],options:[],locations:[{id:'loc',code:'A-01',active:true}],units:{weight_unit:'LB',dimension_unit:'IN'},unitView:{profile:resolveUnitProfile({}, {})}};wrId='wr1';rerender=async()=>{};",ctx);
 const q=s=>d.querySelector(s),click=s=>{assert.ok(q(s),s);q(s).click()},fill=(s,v)=>{q(s).value=v;q(s).dispatchEvent(new w.Event('input',{bubbles:true}))};
 const until=async fn=>{for(let i=0;i<80;i++){if(fn())return;await new Promise(r=>setTimeout(r,10))}throw Error('Timed out: '+alerts.join('; '))};
 vm.runInContext('addCargoMenu()',ctx);
 assert.equal(d.querySelectorAll('[data-add-kind]').length,4);
 click('[data-add-kind=single]');await until(()=>q('#c-qty'));
 assert.equal(calls.filter(x=>x[0]==='nodara_wr_save_new_item').length,0);
 click('.wr22-modal [data-x]');await until(()=>!q('.wr22-modal'));
 assert.equal(calls.filter(x=>x[0]==='nodara_wr_save_new_item').length,0);
 vm.runInContext('addCargoMenu()',ctx);click('[data-add-kind=single]');await until(()=>q('#c-qty'));
 fill('#c-qty','5');fill('#c-desc','Mixed test box');fill('#c-l','20');q('#c-l').focus();q('#c-l').dispatchEvent(new w.KeyboardEvent('keydown',{key:'Enter',bubbles:true,cancelable:true}));assert.equal(d.activeElement.id,'c-w');
 fill('#c-w','10');fill('#c-h','8');fill('#c-location-input','A-01');
 click('#c-done');await until(()=>!q('.wr22-modal'));
 const saves=calls.filter(x=>x[0]==='nodara_wr_save_new_item');assert.equal(saves.length,1);assert.equal(saves[0][1].p_data.quantity,5);assert.equal(saves[0][1].p_data.length_in,20);assert.equal(saves[0][1].p_location,'loc');
 vm.runInContext('addCargoMenu()',ctx);click('[data-add-kind=single]');await until(()=>q('#c-qty'));assert.equal(q('#c-repeat-dims').hidden,false);click('#c-repeat-dims');assert.equal(q('#c-l').value,'20');assert.equal(q('#c-w').value,'10');assert.equal(q('#c-h').value,'8');click('.wr22-modal [data-x]');
 assert.deepEqual(alerts,[]);dom.window.close();console.log('PASS unified add menu, no phantom draft, dimension progression, repeat measurements, atomic cargo creation with location.');
})().catch(e=>{console.error(e);process.exitCode=1})
