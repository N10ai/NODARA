const assert=require('node:assert/strict'),fs=require('node:fs'),vm=require('node:vm'),path=require('node:path');
(async()=>{
 let user='alice',calls=0,fail=false,authChange;
 const client={auth:{onAuthStateChange(cb){authChange=cb;return {data:{subscription:{unsubscribe(){}}}}},async getSession(){return {data:{session:user?{user:{id:user}}:null}}}},async rpc(fn){if(fn!=='bootstrap_workspace')return {data:'ordinary'};calls++;const id=user;await new Promise(r=>setTimeout(r,5));return fail?{data:null,error:{message:'temporary'}}:{data:{organization_id:id+'-org'},error:null}}};
 const context=vm.createContext({window:{supabase:{createClient:()=>client}},Date,Map,JSON});
 const file=path.resolve(__dirname,'../src/supabase-client.js');
 const mod=new vm.SourceTextModule(fs.readFileSync(file,'utf8'),{context});
 await mod.link(()=>new vm.SourceTextModule('export const SUPABASE_URL="https://test.invalid",SUPABASE_PUBLISHABLE_KEY="test"',{context}));
 await mod.evaluate();const s=mod.namespace.supabase;
 const r=await Promise.all(Array.from({length:12},()=>s.rpc('bootstrap_workspace',{p_name:'NODARA Workspace'})));
 assert(r.every(v=>v.data==='alice-org'));assert.equal(calls,1);
 assert.equal((await s.rpc('ordinary')).data,'ordinary');assert.equal(calls,1);
 user='bob';authChange('SIGNED_IN',{user:{id:user}});assert.equal((await s.rpc('bootstrap_workspace',{p_name:'NODARA Workspace'})).data,'bob-org');assert.equal(calls,2);
 user=null;authChange('SIGNED_OUT',null);user='carol';authChange('SIGNED_IN',{user:{id:user}});fail=true;assert((await s.rpc('bootstrap_workspace')).error);fail=false;assert.equal((await s.rpc('bootstrap_workspace')).data,'carol-org');assert.equal(calls,4);
 console.log('PASS: concurrent workspace lookups, identity isolation, no cache for errors, ordinary RPCs unchanged.');
})().catch(e=>{console.error(e);process.exitCode=1});
