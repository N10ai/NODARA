/* Browser regression against a deterministic in-memory Supabase fixture.
   Run: npm install --no-save playwright && npx playwright install chromium
   PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH=/usr/bin/chromium node tests/wr-unified-browser.cjs
   Never connects to a real organization or sends email. */
const assert=require('node:assert/strict');
const {chromium}=require('playwright');
const http=require('node:http'),fs=require('node:fs'),path=require('node:path');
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
const server=http.createServer((req,res)=>{
 const url=new URL(req.url,'http://localhost'),p=url.pathname;
 if(p==='/'){res.setHeader('Content-Type','text/html');return res.end('<!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1"></head><body style="background:#0b111b"><main id="main"></main><script type="module">import * as wr from "/src/wr-canonical-v22.js";window.wr=wr;window.__nodaraRoute="wr";window.nodaraSetActive=x=>window.__nodaraRoute=x;window.NodaraDocuments={open:()=>window.docOpened=true};window.nodaraWRList=()=>{document.querySelector("#main").textContent="Receipt register"};await wr.mountWarehouseReceiptV22("wr1");window.ready=true</script></body></html>')}
 if(p==='/src/supabase-client.js'){res.setHeader('Content-Type','text/javascript');return res.end(mock)}
 if(p==='/src/workflow-studio.js'){res.setHeader('Content-Type','text/javascript');return res.end('')}
 const file=path.join(root,p);if(!fs.existsSync(file)){res.statusCode=404;return res.end('missing')}res.setHeader('Content-Type',p.endsWith('.css')?'text/css':'text/javascript');res.end(fs.readFileSync(file));
});
(async()=>{await new Promise(r=>server.listen(0,'127.0.0.1',r));const browser=await chromium.launch({headless:true,executablePath:process.env.PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH||undefined,args:['--no-sandbox']});try{
 const page=await browser.newPage({viewport:{width:1280,height:900}});const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('dialog',d=>d.accept());
 await page.goto('http://127.0.0.1:'+server.address().port);await page.waitForFunction(()=>window.ready);
 assert.equal(await page.locator('[data-mode]').count(),0);assert.equal(await page.locator('.wr22-tabs button').count(),7);
 await page.locator('.wr22-tabs [data-tab=arrival]').click();await page.locator('#g-carrier').fill('Carrier A');await page.locator('#g-driver').fill('Driver A');await page.locator('#g-ref').fill('BOL1');await page.locator('[data-checkin]').click();await page.locator('#g-verify').waitFor();
 await page.locator('#g-verify').check();await page.locator('[data-verify]').click();await page.locator('[data-start-unload]').waitFor();await page.locator('[data-start-unload]').click();await page.locator('#g-act').waitFor();await page.locator('#g-act').fill('0');await page.locator('[data-finish-unload]').click();await page.locator('[data-release]').waitFor();assert.equal(await page.evaluate(()=>fixture.warehouse_visits[0].unload_actual_qty),0);
 await page.locator('.wr22-tabs [data-tab=parties]').click();await page.locator('#g-shipper').fill('New shipper');await page.locator('[data-save-parties]').click();await page.waitForFunction(()=>fixture.warehouse_receipt_parties.find(x=>x.role==='shipper').display_name==='New shipper');assert.equal(await page.evaluate(()=>writes.some(x=>x[0]==='warehouse_receipt_parties'&&x[1]==='upsert')),true);
 await page.locator('.wr22-tabs [data-tab=cargo]').click();await page.locator('#cargo-q').fill('HU-01');await page.waitForTimeout(250);assert.equal(await page.locator('[data-cargo-select]').count(),1);await page.locator('[data-cargo-all]').check();assert.equal(await page.locator('[data-delete-selected]').textContent(),'Delete selected (1)');
 await page.locator('.wr22-tabs [data-tab=documents]').click();await page.locator('[data-open-document-manager]').click();assert.equal(await page.evaluate(()=>window.docOpened),true);
 await page.locator('.wr22-tabs [data-tab=compliance]').click();await page.locator('[data-edit-control]').click();await page.locator('#ct-status').selectOption('verified');await page.locator('#ct-save').click();await page.waitForFunction(()=>fixture.receiving_controls[0].verified===true);await page.locator('.wr22-modal').waitFor({state:'detached'});
 await page.setViewportSize({width:390,height:844});await page.locator('.wr22-tabs [data-tab=overview]').click();assert.equal(await page.locator('[data-mode]').count(),0);assert.equal(await page.locator('.wr22-screen-nav').count(),1);await page.screenshot({path:'/tmp/nodara-wr-mobile.png',fullPage:true});
 await page.evaluate(()=>wr.openNewReceivingV22());await page.locator('[data-receive-to]').waitFor();await page.evaluate(()=>{const b=document.querySelector('[data-receive-to]');b.click();b.click();document.querySelector('#nr-unidentified').click()});await page.locator('.wr22-unified').waitFor();assert.equal(await page.evaluate(()=>rpcCalls.filter(x=>x[0]==='nodara_start_receiving').length),1);
 assert.deepEqual(errors,[]);console.log('PASS unified WR: 7 tabs, check-in, verification, zero tally, party upsert, filtered cargo selection, document access, control update, mobile and single-flight incoming creation.');
 }finally{await browser.close();server.close()}})().catch(e=>{console.error(e);server.close();process.exitCode=1});
