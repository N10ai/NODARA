import {BOOK_FIELDS,mapBook,sheetAt} from './ftz-book-model.js?v=20261230-ftzimport2';
const clean=v=>String(v??'').trim();
const norm=v=>clean(v).toLowerCase().replace(/[^\p{L}\p{N}]+/gu,' ').trim();
const fields=new Set(BOOK_FIELDS.map(x=>x.key));
const validMapping=k=>!k||fields.has(k)||k.startsWith('custom:')&&k.length<=87&&k.length>7;
const identities=headers=>{const seen=new Map();return headers.map(h=>{const k=norm(h),i=(seen.get(k)||0)+1;seen.set(k,i);return k+'#'+i})};
export function makeProfile(headers,mapping,numberFormat='dot',carryHeaders=false){
 if(headers.length!==mapping.length||headers.length>120||!mapping.every(validMapping))throw Error('Invalid mapping profile.');
 return {version:1,columns:identities(headers).map((header,i)=>({header,field:mapping[i]})),numberFormat:numberFormat==='comma'?'comma':'dot',carryHeaders:!!carryHeaders};
}
export function applyProfile(headers,profile){
 if(profile?.version!==1||!Array.isArray(profile.columns))throw Error('Unsupported mapping profile.');
 const saved=new Map(profile.columns.filter(c=>typeof c.header==='string'&&typeof c.field==='string'&&validMapping(c.field)).map(c=>[c.header,c.field]));
 const ids=identities(headers),guessed=mapBook(headers),seen=new Set(),matched=ids.filter(k=>saved.has(k)).length;
 // Reserve all explicit saved mappings before proposing any mappings for new columns.
 for(const id of ids){const k=saved.get(id);if(k)seen.add(k)}
 const used=new Set();
 const mapping=ids.map((id,i)=>{if(saved.has(id)){const k=saved.get(id);if(k&&used.has(k))return '';if(k)used.add(k);return k}const k=guessed[i];if(!k||seen.has(k)||used.has(k))return '';used.add(k);return k});
 return {mapping,matched,missing:profile.columns.length-matched,numberFormat:profile.numberFormat==='comma'?'comma':'dot',carryHeaders:!!profile.carryHeaders};
}
// Explicit grouped spreadsheet option: only carry admission-level fields down inside an admission.
// Never carry SKU, quantity, line value, UOM, status, invoice or other per-item data.
export function carryAdmissionHeaders(sheet,mapping){
 const idx=mapping.indexOf('admission_number'),allowed=['admission_date','customer','zone_site'].map(k=>mapping.indexOf(k)).filter(i=>i>=0);
 if(idx<0)return {sheet,count:0};
 let last='',known=new Map(),count=0;
 const rows=sheet.rows.map(item=>{const cells=[...item.cells],current=clean(cells[idx]);if(current&&current!==last){last=current;known=new Map()}let filled=false;
  if(!current&&last){cells[idx]=last;filled=true}
  if(last)for(const i of allowed){const v=clean(cells[i]);if(v)known.set(i,v);else if(known.has(i)){cells[i]=known.get(i);filled=true}}
  if(filled)count++;return {...item,cells};
 });
 return {sheet:{...sheet,rows},count};
}
export function exactUnitTotals(rows){
 const totals=new Map(),scale=1000000n;
 for(const r of rows){const s=String(r.quantity),m=s.match(/^(\d+)(?:\.(\d{1,6}))?$/);if(!m)continue;const n=BigInt(m[1])*scale+BigInt((m[2]||'').padEnd(6,'0'));totals.set(r.uom,(totals.get(r.uom)||0n)+n)}
 return [...totals].sort(([a],[b])=>a.localeCompare(b)).map(([uom,n])=>({uom,quantity:String(n/scale)+(n%scale?'.'+String(n%scale).padStart(6,'0').replace(/0+$/,''):'')}));
}
export function suspectBalanceHeaders(headers){return headers.filter(h=>/\b(on hand|remaining|closing|balance|available stock|current stock|current qty|current quantity)\b/i.test(norm(h)))}
export function assertContext(rows,ctx){return ctx&&rows.some(r=>r.admission_number!==ctx.admission_number)?'This admission is open. Import only lines for '+ctx.admission_number+', or open the main FTZ register to import multiple admissions.':''}

// Excel exports often start with report titles; look for a credible header, not simply the first nonempty row.
export function detectHeader(matrix){
 let best=-1,score=0;const first=Math.max(0,matrix.findIndex(r=>r.some(text=>clean(text))));
 for(let i=0;i<Math.min(matrix.length,30);i++){const m=mapBook(matrix[i]||[]),keys=new Set(m.filter(Boolean));if(!keys.has('quantity')||!keys.has('part_number')&&!keys.has('description'))continue;const n=keys.size+(keys.has('uom')?3:0)+(keys.has('admission_number')?3:0)+(keys.has('admission_date')?2:0);if(n>score){best=i;score=n}}
 return best>=0?best:first;
}
export function prepareSheet(matrix,index){
 const sheet=sheetAt(matrix,index);let max=sheet.headers.length;for(const row of sheet.rows)for(let i=row.cells.length-1;i>=max;i--)if(clean(row.cells[i])){max=i+1;break}
 const extra=Math.max(0,max-sheet.headers.length);while(sheet.headers.length<max)sheet.headers.push('Column '+(sheet.headers.length+1));
 return {sheet,extra};
}
