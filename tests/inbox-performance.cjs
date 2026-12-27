const assert=require('node:assert/strict'),fs=require('node:fs'),path=require('node:path'),vm=require('node:vm');
const {JSDOM}=process.env.NODARA_QA_NODE_MODULES?require(process.env.NODARA_QA_NODE_MODULES+'/jsdom'):require('jsdom');
const root=path.resolve(__dirname,'..');
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
(async()=>{
 const dom=new JSDOM('<main id="main"></main>',{url:'https://nodara.test/',pretendToBeVisual:true});
 const w=dom.window;w.__nodaraAuthenticated=true;w.nodaraSetActive=r=>w.__nodaraRoute=r;
 const mail=Array.from({length:160},(_,i)=>({id:'m'+i,organization_id:'org',subject:'Email '+i,sender:'sender@example.test',body:'Message '+i+' '+('x'.repeat(500))+(i===151?' deep-needle':''),source:'GMAIL',received_at:new Date(1700000000000-i*1000).toISOString(),reviewed_at:null,deleted_at:null,mailbox_connection_id:'box',source_thread_id:'thread'+i,source_metadata:{reply_to:'sender@example.test'},source_url:'https://example.test'}));
 const summaries=items=>items.map(({source_metadata,source_url,organization_id,body,...m})=>({...m,body:body.slice(0,240)}));
 const calls=[];let failMail=false,lastTaskSource;
 const client={
  rpc:async(name,args)=>{calls.push({name,args});
   if(name==='nodara_inbox_team')return {data:[]};
   if(failMail&&name.startsWith('nodara_inbox_'))return {error:{message:'Mail unavailable'}};
   if(name==='nodara_inbox_message_index')return {data:summaries(args.p_ids?mail.filter(x=>args.p_ids.includes(x.id)):mail)};
   if(name==='nodara_inbox_unreviewed_count')return {data:mail.length};
   if(name==='nodara_inbox_search_message_ids')return {data:mail.filter(x=>[x.subject,x.sender,x.body].join(' ').includes(args.p_query)).map(x=>x.id)};
   throw Error('Unexpected RPC '+name);
  },
  from(table){let filters=[],range=null;const query={select(cols){calls.push({table,cols});return this},eq(k,v){filters.push([k,v]);return this},order(){return this},range(a,b){range=[a,b];return this},maybeSingle(){return this.then(r=>({data:r.data[0]||null}))},then(resolve,reject){let rows=table==='operations_messages'?mail:table==='operations_request_messages'?[{request_id:'r1',message_id:'m0'}]:[];if(table==='operations_messages')rows=rows.filter(r=>filters.every(([k,v])=>r[k]===v));if(range)rows=rows.slice(range[0],range[1]+1);return Promise.resolve({data:rows,error:null}).then(resolve,reject)}};return query;}
 };
 const ctx=vm.createContext({window:w,document:w.document,AbortController:w.AbortController,URL,console,setTimeout,clearTimeout,setInterval:()=>1,clearInterval,alert:msg=>{throw Error(msg)},crypto:globalThis.crypto,__client:client,__source:args=>lastTaskSource=args});
 const stubs={
  'supabase-client.js':'export const supabase=globalThis.__client',
  'live-data.js':'export async function getCurrentOrganizationId(){return "org"}',
  'operations-inbox-ui.js':'export const icon=()=>""',
  'operations-inbox-drag.js':'export const bindBoardDrag=()=>()=>{}',
  'operations-inbox-types.js':'export const requestTypes={OTHER:"Other"},requestCategories={},requestCategory=()=>"",requestTypeOptions=()=>""',
  'operations-inbox-fast.js':'export function chooseTaskSource(args){globalThis.__source(args)} export const drawer=()=>{},pickTaskEmail=()=>{},quickCreate=()=>{},quickTask=()=>{},quickReminder=()=>{},undoToast=()=>{},bindSwipe=()=>{};'
 };
 const modules=new Map();
 async function load(file){if(modules.has(file))return modules.get(file);const source=stubs[path.basename(file)]??fs.readFileSync(file,'utf8');const m=new vm.SourceTextModule(source,{context:ctx,identifier:file});modules.set(file,m);await m.link(spec=>load(path.resolve(path.dirname(file),spec.split('?')[0])));return m;}
 try{
  const mod=await load(root+'/src/operations-inbox.js');await mod.evaluate();
  await mod.namespace.open();
  assert(w.document.querySelector('.oi-board'),'board is visible');
  assert.equal(calls.filter(c=>c.table==='operations_messages').length,0,'board must not download full emails');
  assert.deepEqual(Array.from(calls.find(c=>c.name==='nodara_inbox_message_index').args.p_ids),['m0'],'board loads only linked email metadata');
  w.document.querySelector('#oi-new').click();assert(lastTaskSource.loadMessages,'manual task source does not require all email data');
  assert.equal(calls.filter(c=>c.name==='nodara_inbox_message_index').length,1);
  w.document.querySelector('[data-view="unreviewed"]').click();await sleep(40);
  assert.equal(w.document.querySelectorAll('[data-select-message]').length,75);
  assert.equal(calls.filter(c=>c.name==='nodara_inbox_message_index').at(-1).args.p_ids,null);
  assert.equal(calls.filter(c=>c.table==='operations_messages').length,0);
  w.document.querySelector('#oi-more-mail').click();assert.equal(w.document.querySelectorAll('[data-select-message]').length,150);
  w.document.querySelector('#oi-select-all').click();assert.match(w.document.querySelector('#oi-selected-count').textContent,/150 selected/);
  const input=w.document.querySelector('#oi-search');input.value='deep-needle';input.dispatchEvent(new w.Event('input',{bubbles:true}));await sleep(400);
  assert.equal(w.document.querySelectorAll('[data-select-message]').length,1,'search finds content beyond preview');
  w.document.querySelector('[data-message="m151"]').click();await sleep(40);
  assert.match(w.document.querySelector('.oi-email-body').textContent,/deep-needle/,'detail opens full body');
  assert(calls.some(c=>c.table==='operations_messages'&&c.cols==='*'));
  w.document.querySelector('#oi-back').click();w.document.querySelector('[data-view="board"]').click();failMail=true;await mod.namespace.open();
  assert(w.document.querySelector('.oi-board'),'mail index outage does not prevent use of board');
  console.log('PASS: linked-only board, lazy mailbox index, 75-row UI, visible selection, full-body search, full thread on demand, mail failure isolation.');
 }finally{dom.window.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
