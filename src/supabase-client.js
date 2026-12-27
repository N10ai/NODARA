import { SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY } from './supabase-config.js';

if (!window.supabase?.createClient) {
  throw new Error('Supabase browser library did not load');
}

const client = window.supabase.createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, {
  auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true }
});

// Workspace identity is requested by many independent modules. Share a short-lived,
// authenticated-user-scoped cache and coalesce concurrent bootstrap requests.
const nativeRpc = client.rpc.bind(client);
let identity=null, identityEpoch=0;
const workspaceLookups=new Map();
const normalizeWorkspace=result=>{const id=result.data&&typeof result.data==='object'?(result.data.organization_id||result.data.organizationId||result.data.id):result.data;return !result.error&&id?{...result,data:id}:result;};
function changeIdentity(userId){
 if(identity!==userId){identity=userId;identityEpoch++;workspaceLookups.clear();}
}
client.auth.onAuthStateChange((event,session)=>{
 changeIdentity(session?.user?.id||null);
 if(event==='SIGNED_OUT'){identityEpoch++;workspaceLookups.clear();}
});
client.rpc = async (fn, args, options) => {
 if(fn!=='bootstrap_workspace')return nativeRpc(fn,args,options);
 const {data:{session},error}=await client.auth.getSession();
 if(error||!session?.user?.id)return normalizeWorkspace(await nativeRpc(fn,args,options));
 changeIdentity(session.user.id);
 const key=JSON.stringify(args||{}),epoch=identityEpoch,existing=workspaceLookups.get(key);
 if(existing&&(existing.pending||existing.expires>Date.now()))return existing.promise;
 const entry={pending:true,expires:0,promise:null};
 entry.promise=(async()=>{
  try{
   const result=await nativeRpc(fn,args,options);
   const id=typeof result.data==='object'&&result.data?(result.data.organization_id||result.data.organizationId||result.data.id):result.data;
   if(!result.error&&id&&epoch===identityEpoch){entry.expires=Date.now()+30000;return {...result,data:id};}
   if(workspaceLookups.get(key)===entry)workspaceLookups.delete(key);
   return !result.error&&id?{...result,data:id}:result;
  }catch(e){if(workspaceLookups.get(key)===entry)workspaceLookups.delete(key);throw e;}
  finally{entry.pending=false;}
 })();
 workspaceLookups.set(key,entry);
 return entry.promise;
};

export const supabase = client;
