import './document-intelligence.js?v=20260912-ocr1';
import './document-intelligence-bridge.js?v=20260912-ocr1';
import './wr-v23-operator-fixes.js?v=20261227-unified2';
import './wr-photo-tag-config.js?v=20260912-v28';
import './wr-cargo-metrics-v29.js?v=20260912-v29';
import './output-template-settings.js?v=20260912-v30';

if(!document.querySelector('link[data-wr30-desktop]')){
  const l=document.createElement('link');
  l.rel='stylesheet';
  l.href='./wr-cargo-desktop-v30.css?v=20260912-v30';
  l.dataset.wr30Desktop='1';
  document.head.appendChild(l);
}

const main=document.getElementById('main');
let opening=false,bundlePromise=null;
function captureWRReturn(){
 const ftz=sessionStorage.getItem('nodara:ftz-return-admission');
 if(ftz)return {type:'FTZ_ADMISSION',id:ftz,label:'FTZ Admission'};
 const active=document.querySelector('[data-route].active,[data-view].active,[data-go].active');
 return {type:'PREVIOUS',label:active?.textContent?.trim()||'Back'};
}
function setWRReturn(ctx){if(ctx)sessionStorage.setItem('nodara:wr-return-context',JSON.stringify(ctx))}
function getWRReturn(){try{return JSON.parse(sessionStorage.getItem('nodara:wr-return-context')||'null')}catch{return null}}
function showLoadError(err){if(window.__nodaraRoute!=='wr')return;document.body.classList.remove('wr-canonical-loading');main.style.visibility='visible';console.error('NODARA Receiving failed to load',err);main.innerHTML=`<div style="max-width:760px;margin:30px auto;padding:20px"><div class="eyebrow">WAREHOUSE RECEIVING</div><h1 class="title">Receiving could not start</h1><div class="notice warning" style="margin-top:16px">${String(err?.message||err||'Unknown module error').replace(/[&<>\"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;'}[c]))}</div><button class="primary wide" style="margin-top:16px" onclick="location.reload()">Reload NODARA</button></div>`}
async function loadBundle(){if(!bundlePromise)bundlePromise=Promise.all([import('./wr-canonical-v22.js?v=20261227-unified3'),import('./wr-output-v30.js?v=20260919-labels3').catch(e=>{console.warn('WR output studio unavailable',e);return null}),import('./wr-media-components-v9.js?v=20260912-v25').catch(e=>{console.warn('WR media component unavailable',e);return null}),import('./wr-document-scanner-v10.js?v=20260912-v25').catch(e=>{console.warn('WR scanner unavailable',e);return null}),import('./wr-signature-v10.js?v=20261227-unified1').catch(e=>{console.warn('WR signature unavailable',e);return null})]).then(([canonical])=>({canonical})).catch(e=>{bundlePromise=null;throw e});return bundlePromise}
function begin(){document.body.classList.add('wr-canonical-loading');main.style.visibility='visible';main.innerHTML='<div class="card"><p class="muted">Opening warehouse receiving…</p></div>'}
async function openEditor(){if(opening)return;setWRReturn(captureWRReturn());opening=true;begin();try{window.nodaraSetActive?.('wr');const{canonical}=await loadBundle();if(typeof canonical?.openNewReceivingV22!=='function')throw new Error('Canonical New Receiving is missing.');await canonical.openNewReceivingV22();document.body.classList.remove('wr-canonical-loading');main.style.visibility='visible'}catch(e){showLoadError(e)}finally{document.body.classList.remove('wr-canonical-loading');main.style.visibility='visible';opening=false}}
async function openExisting(id,view='record'){if(opening)return;setWRReturn(captureWRReturn());opening=true;begin();try{window.nodaraSetActive?.('wr');const{canonical}=await loadBundle();if(typeof canonical?.mountWarehouseReceiptV22!=='function')throw new Error('Canonical WR workspace is missing.');await canonical.mountWarehouseReceiptV22(id,{view})}catch(e){showLoadError(e)}finally{document.body.classList.remove('wr-canonical-loading');main.style.visibility='visible';opening=false}}
window.nodaraWRReturnContext=getWRReturn;window.nodaraReceive=openEditor;window.nodaraNewReceipt=openEditor;window.nodaraOpenNewWR=openEditor;window.nodaraOpenCanonicalWR=openExisting;
document.addEventListener('click',e=>{const b=e.target.closest?.('[data-go="receive"],[data-new-wr],[data-action="new-wr"]');if(!b)return;e.preventDefault();e.stopPropagation();e.stopImmediatePropagation();openEditor()},true);

