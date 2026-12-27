// Small mailbox index for list and task linking, complete message data only for an opened thread.
export const MAIL_PAGE_SIZE=75;
export function mailGroupKey(m){return m.mailbox_connection_id&&m.source_thread_id?m.mailbox_connection_id+':'+m.source_thread_id:m.id;}
export function indexThreads(messages){const groups=new Map();for(const m of messages){const key=mailGroupKey(m);if(!groups.has(key))groups.set(key,[]);groups.get(key).push(m);}return groups;}
async function checked(q){const {data,error}=await q;if(error)throw error;return data;}
export async function loadMessageIndex(client,org,ids=null){
 if(Array.isArray(ids)&&!ids.length)return [];
 const data=await checked(client.rpc('nodara_inbox_message_index',{p_org:org,p_ids:ids}));
 if(!Array.isArray(data))throw Error('Invalid mailbox index response.');
 return data;
}
export async function loadUnreviewedCount(client,org){return Number(await checked(client.rpc('nodara_inbox_unreviewed_count',{p_org:org})))||0;}
export async function searchMessageIds(client,org,query,trash){if(!query)return null;return new Set(await checked(client.rpc('nodara_inbox_search_message_ids',{p_org:org,p_query:query.slice(0,500),p_trash:trash})));}
export async function loadFullThread(client,org,id){
 const first=await checked(client.from('operations_messages').select('*').eq('organization_id',org).eq('id',id).maybeSingle());
 if(!first)throw Error('This email is no longer available.');
 if(!first.mailbox_connection_id||!first.source_thread_id)return [first];
 const result=[];
 for(let start=0;;start+=500){
  const page=await checked(client.from('operations_messages').select('*').eq('organization_id',org).eq('mailbox_connection_id',first.mailbox_connection_id).eq('source_thread_id',first.source_thread_id).order('received_at',{ascending:true}).order('id').range(start,start+499));
  result.push(...page);if(page.length<500)break;
 }
 if(!result.some(m=>m.id===id))throw Error('This email is no longer available.');
 return result;
}
