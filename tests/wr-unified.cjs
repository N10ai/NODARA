/* DOM regression: node tests/wr-unified.cjs (npm install --no-save jsdom@24.1.3).
Uses synthetic records only; no network, real warehouse records, or mail. */
const {JSDOM}=require('jsdom');
const assert=require('node:assert/strict'), fs=require('node:fs'), path=require('node:path'), vm=require('node:vm');
const root=path.resolve(__dirname,'..');
const mock=`
const now='2026-12-27T12:00:00Z';
const db=window.fixture={
 warehouse_receipts:[{id:'wr1',organization_id:'org1',job_id:'job1',receipt_number:'WR-001',status:'receiving',created_at:now}],
 jobs:[{id:'job1',organization_id:'org1',customer_id:'c1'}],warehouse_visits:[],
 cargo_units:[{id:'cargo1',job_id:'job1',organization_id:'org1',package_type:'PALLET',quantity:1,uom:'PLT',processing_status:'processed',current_location_id:'loc1',metadata:{},handling_unit_code:'HU-01'},{id:'cargo2',job_id:'job1',organization_id:'org1',package_type:'BOX',quantity:2,uom:'BOX',processing_status:'processed',current_location_id:'loc1',metadata:{},handling_unit_code:'HU-02'}],
 warehouse_receipt_parties:[{warehouse_receipt_id:'wr1',role:'shipper',display_name:'Shipper'},{warehouse_receipt_id:'wr1',role:'consignee',display_name:'Consignee'}],
 entities:[{id:'c1',organization_id:'org1',name:'Customer'}],warehouse_locations:[{id:'loc1',organization_id:'org1',active:true,code:'A-01'}],
 documents:[],operational_flags:[],receiving_controls:[{id:'ctl1',organization_id:'org1',warehouse_receipt_id:'wr1',control_type:'DG',status:'pending',verified:false,details:{reference:'fixture'}}],
 workflow_definitions:[],workflow_events:[],organization_unit_profiles:[],organization_reference_options:[],inventory_items:[],entity_contacts:[],entity_addresses:[],ftz_admission_receipt_workspace:[],ftz_admission_workspace:[],shipment_references:[]
};
window.writes=[];window.rpcCalls=[];
class Q{constructor(t){this.t=t;this.filters=[];this.kind='read';this.max=10000}select(){return this}eq(k,v){this.filters.push(x=>x[k]===v);return this}neq(k,v){this.filters.push(x=>x[k]!==v);return this}not(k,op,v){this.filters.push(x=>x[k]!=null);return this}in(k,v){this.filters.push(x=>v.includes(x[k]));return this}order(){return this}limit(n){this.max=n;return this}single(){this.one=true;return this}maybeSingle(){this.one=true;return this}update(p){this.kind='update';this.payload=p;return this}insert(p){this.kind='insert';this.payload=p;return this}upsert(p){this.kind='upsert';this.payload=p;return this}then(resolve,reject){try{let rows=db[this.t]||(db[this.t]=[]),matched=rows.filter(x=>this.filters.every(f=>f(x))).slice(0,this.max);if(this.kind!=='read'){window.writes.push([this.t,this.kind,this.payload]);if(this.kind==='update'){matched.forEach(x=>Object.assign(x,this.payload))}else if(this.kind==='insert'){matched=(Array.isArray(this.payload)?this.payload:[this.payload]).map(x=>({id:'id-'+Math.random(),...x}));rows.push(...matched)}else {matched=this.payload.map(x=>{let prior=rows.find(r=>r.warehouse_receipt_id===x.warehouse_receipt_id&&r.role===x.role);if(prior){Object.assign(prior,x);return prior}rows.push(x);return x})}}resolve({data:this.one?matched[0]||null:matched,error:null})}catch(e){reject(e)}}}
export const supabase={from:t=>new Q(t),auth:{getUser:async()=>({data:{user:{id:'u1'}}})},rpc:async(name,args)=>{window.rpcCalls.push([name,args]);if(name==='bootstrap_workspace')return {data:'org1'};if(name==='nodara_incoming_transport_orders')return {data:[{transport_order_id:'to1',order_number:'TO-1',receiving_state:'RECEIVING',customer_name:'Customer',pieces:2}]};if(name==='nodara_start_receiving'){await new Promise(r=>setTimeout(r,100));return {data:{warehouse_receipt_id:'wr1',existing:true}}}return {data:[],error:null}}};
`;

(async()=>{
 const dom=new JSDOM('<html><head></head><body><main id="main"></main></body></html>',{url:'https://nodara.test',runScripts:'outside-only',pretendToBeVisual:true});
 const ctx=dom.getInternalVMContext(),w=dom.window,d=w.document,alerts=[];
 w.alert=x=>alerts.push(String(x));w.confirm=()=>true;w.__nodaraRoute='wr';w.nodaraSetActive=x=>w.__nodaraRoute=x;w.NodaraDocuments={open:()=>w.docOpened=true};w.nodaraWRList=()=>d.querySelector('#main').textContent='Receipt register';
 vm.runInContext(mock.replace('export const supabase','const supabase'),ctx);
 const source=fs.readFileSync(path.join(root,'src/wr-canonical-v22.js'),'utf8').replace(/^import .*;$/gm,'').replace(/export async function/g,'async function');
 vm.runInContext(source,ctx);
 const wait=ms=>new Promise(r=>setTimeout(r,ms)),until=async(fn)=>{for(let i=0;i<100;i++){if(fn())return;await wait(10)}throw Error('Timed out waiting for DOM. Alerts: '+alerts.join('; '))};
 const q=s=>d.querySelector(s),click=s=>{const x=q(s);assert.ok(x,s);x.click()},fill=(s,v)=>{q(s).value=v;q(s).dispatchEvent(new w.Event('input',{bubbles:true}))},change=(s,v)=>{q(s).value=v;q(s).dispatchEvent(new w.Event('change',{bubbles:true}))};
 await vm.runInContext('mountWarehouseReceiptV22("wr1")',ctx);
 assert.equal(d.querySelectorAll('[data-mode]').length,0);
 assert.equal(d.querySelectorAll('.wr22-tabs button').length,7);
 click('.wr22-tabs [data-tab=arrival]');fill('#g-carrier','Carrier A');fill('#g-driver','Driver A');fill('#g-ref','BOL1');click('[data-checkin]');await until(()=>q('#g-verify'));
 q('#g-verify').checked=true;click('[data-verify]');await until(()=>q('[data-start-unload]'));click('[data-start-unload]');await until(()=>q('#g-act'));fill('#g-act','0');click('[data-finish-unload]');await until(()=>q('[data-release]'));assert.equal(w.fixture.warehouse_visits[0].unload_actual_qty,0);assert.equal(q('[data-overage]'),null,'mixed package types cannot be compared to a pallet tally');
 click('.wr22-tabs [data-tab=parties]');fill('#g-shipper','New shipper');click('[data-save-parties]');await until(()=>w.fixture.warehouse_receipt_parties.find(x=>x.role==='shipper').display_name==='New shipper');await wait(30);assert.ok(w.writes.some(x=>x[0]==='warehouse_receipt_parties'&&x[1]==='upsert'));
 click('.wr22-tabs [data-tab=cargo]');fill('#cargo-q','HU-01');await wait(230);assert.equal(d.querySelectorAll('[data-cargo-select]').length,1);q('[data-cargo-all]').checked=true;q('[data-cargo-all]').dispatchEvent(new w.Event('change',{bubbles:true}));assert.equal(q('[data-delete-selected]').textContent,'Delete selected (1)');assert.equal(q('[data-cargo-all]').checked,true);
 click('.wr22-tabs [data-tab=documents]');click('[data-open-document-manager]');assert.equal(w.docOpened,true);
 click('.wr22-tabs [data-tab=compliance]');click('[data-edit-control]');change('#ct-status','verified');click('#ct-save');await until(()=>w.fixture.receiving_controls[0].verified===true&&!q('.wr22-modal'));await wait(30);
 click('.wr22-tabs [data-tab=overview]');assert.ok(q('.wr22-screen-nav'));assert.equal(d.querySelectorAll('[data-mode]').length,0);
 await vm.runInContext('openNewReceivingV22()',ctx);click('[data-receive-to]');click('[data-receive-to]');click('#nr-unidentified');await until(()=>q('.wr22-unified'));assert.equal(w.rpcCalls.filter(x=>x[0]==='nodara_start_receiving').length,1);
 assert.deepEqual(alerts,[]);console.log('PASS unified WR: 7 sections, check-in, verification, zero tally, party upsert, filtered selection, document routing, compliance editing, single-flight incoming creation.');w.close();
})().catch(e=>{console.error(e);process.exitCode=1});
