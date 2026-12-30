// Read ordinary .xlsx workbooks in the browser using the app's existing pinned JSZip.
// Values only: formula text, macros, external references, and rich HTML are never executed.
const MAX_XML=20*1024*1024,MAX_ROWS=1030,MAX_COLS=120;
const nodes=(root,name)=>Array.from(root.getElementsByTagNameNS('*',name));
const one=(root,name)=>nodes(root,name)[0];
const parse=(xml,label)=>{if(/<!DOCTYPE|<!ENTITY/i.test(xml))throw Error('Unsupported XML in '+label+'.');const doc=new DOMParser().parseFromString(xml,'application/xml');if(doc.querySelector('parsererror'))throw Error('Invalid '+label+' in this workbook.');return doc};
const zipPath=(base,path)=>{if(!path||/^[a-z]+:|\\|[?#]/i.test(path))throw Error('Unsupported workbook relationship.');const parts=path.startsWith('/')?[]:base.split('/').slice(0,-1);for(const p of path.replace(/^\//,'').split('/')){if(p==='..'){if(!parts.length)throw Error('Invalid workbook path.');parts.pop()}else if(p&&p!=='.')parts.push(p)}return parts.join('/')};
const richText=node=>nodes(node,'t').filter(x=>!x.closest?.('rPh')).map(x=>x.textContent||'').join('');
const colIndex=ref=>{const letters=String(ref||'').match(/^[A-Z]+/i)?.[0]||'';let idx=0;for(const c of letters.toUpperCase())idx=idx*26+c.charCodeAt(0)-64;return idx-1};
const rowIndex=ref=>Number(String(ref||'').match(/\d+$/)?.[0]||0);
const zeroFormat=fmt=>/^0{2,30}$/.test(fmt||'')?fmt.length:0;
export async function openExcel(file,{Zip=globalThis.JSZip,excelDates=false}={}){
 if(!Zip)throw Error('Excel reader is still loading. Try again or export the sheet as CSV.');
 if(file.size>8*1024*1024)throw Error('Maximum Excel file size is 8 MB. Export the relevant sheet as CSV or split the workbook.');
 const zip=await Zip.loadAsync(await file.arrayBuffer());let total=0;
 for(const entry of Object.values(zip.files)){const size=entry._data?.uncompressedSize;if(Number.isFinite(size)){total+=size;if(total>80*1024*1024)throw Error('Workbook is too large after decompression. Split it into smaller files.')}if(entry.unsafeOriginalName&&entry.unsafeOriginalName!==entry.name)throw Error('Workbook contains an unsafe path.')}
 const xml=async path=>{const entry=zip.file(path);if(!entry)throw Error('Workbook component is missing: '+path);const size=entry._data?.uncompressedSize;if(!Number.isFinite(size)||size>MAX_XML)throw Error('Workbook component is too large. Split the file.');const value=await entry.async('string');if(value.length>MAX_XML)throw Error('Workbook component is too large.');return parse(value,path)};
 const book=await xml('xl/workbook.xml'),rels=await xml('xl/_rels/workbook.xml.rels'),byId=new Map(nodes(rels,'Relationship').filter(r=>r.getAttribute('TargetMode')!=='External').map(x=>[x.getAttribute('Id'),x.getAttribute('Target')]));
 const sheets=nodes(book,'sheet').map(x=>{const id=x.getAttributeNS('http://schemas.openxmlformats.org/officeDocument/2006/relationships','id')||x.getAttribute('r:id');return {name:x.getAttribute('name')||'Sheet',path:byId.has(id)?zipPath('xl/workbook.xml',byId.get(id)):null,hidden:x.getAttribute('state')==='hidden'||x.getAttribute('state')==='veryHidden'}}).filter(x=>x.path&&!x.hidden);
 if(!sheets.length)throw Error('No readable worksheets found.');
 const sharedPath=[...byId.values()].find(x=>/sharedStrings\.xml$/i.test(x)),stylesPath=[...byId.values()].find(x=>/styles\.xml$/i.test(x));
 const shared=sharedPath?nodes(await xml(zipPath('xl/workbook.xml',sharedPath)),'si').map(richText):[];
 const date1904=['1','true'].includes(one(book,'workbookPr')?.getAttribute('date1904'));let styleWidths=[],dateStyles=[];if(stylesPath){const styles=await xml(zipPath('xl/workbook.xml',stylesPath));const fmts=new Map(nodes(styles,'numFmt').map(x=>[x.getAttribute('numFmtId'),x.getAttribute('formatCode')]));const xfs=nodes(one(styles,'cellXfs')||styles,'xf');styleWidths=xfs.map(x=>zeroFormat(fmts.get(x.getAttribute('numFmtId'))));dateStyles=xfs.map(x=>{const id=Number(x.getAttribute('numFmtId'));const raw=fmts.get(String(id))||'';return [14,15,16,17,22,27,28,29,30,31,34,35,36,50,51,52,53,54,55,56,57,58].includes(id)||/(?:y{2,4}|d{1,4})/i.test(raw.replace(/"[^"]*"|\\.|\[[^\]]*\]/g,''))})}
 return{names:sheets.map(x=>x.name),async read(index=0){const sh=sheets[index];if(!sh)throw Error('Choose a worksheet.');const doc=await xml(sh.path),matrix=[],warnings=[];let formulas=0,uncached=0,cellErrors=0;
  const rows=nodes(one(doc,'sheetData')||doc,'row');let previous=0;
  for(const row of rows){const position=Number(row.getAttribute('r'))||previous+1;previous=position;const vals=[];let next=0;
   for(const cell of nodes(row,'c')){const ref=cell.getAttribute('r'),idx=ref?colIndex(ref):next;next=idx+1;const kind=cell.getAttribute('t')||'n',v=one(cell,'v')?.textContent||'',f=one(cell,'f');let value='';
    if(f){formulas++;if(!v&&kind!=='inlineStr')uncached++}
    if(kind==='s'){const i=Number(v);if(!Number.isInteger(i)||i<0||i>=shared.length)throw Error('Invalid shared string in cell '+ref+'.');value=shared[i]}
    else if(kind==='inlineStr')value=richText(one(cell,'is')||cell);
    else if(kind==='e'){cellErrors++;value='[Excel error: '+v+']'}
    else if(kind==='b')value=v==='1'?'TRUE':'FALSE';
    else{value=v;const width=styleWidths[Number(cell.getAttribute('s')||0)]||0;if(excelDates&&kind==='n'&&dateStyles[Number(cell.getAttribute('s')||0)]&&/^\d+(?:\.\d+)?$/.test(v)&&Number(v)>60&&Number(v)<100000){const epoch=Date.UTC(date1904?1904:1899,date1904?0:11,date1904?1:30);value=new Date(epoch+Math.floor(Number(v))*86400000).toISOString().slice(0,10)}else if(width&&/^\d+$/.test(v))value=v.padStart(width,'0')}
    if(value!==''){if(idx<0||idx>=MAX_COLS)throw Error('Worksheet contains data beyond 120 columns. Copy the relevant columns only.');if(position>MAX_ROWS)throw Error('Worksheet exceeds 1,000 data rows. Split it or copy the relevant rows.');vals[idx]=value}
   }
   if(vals.some(x=>String(x??'').trim())){while(matrix.length<position-1)matrix.push([]);matrix[position-1]=Array.from({length:vals.length},(_,i)=>vals[i]??'')}
  }
  if(formulas)warnings.push(formulas+' formula cell(s) use the last values saved by Excel; formulas are not evaluated.');
  if(uncached)warnings.push(uncached+' formula cell(s) had no saved value. Review these rows before importing.');
  if(cellErrors)warnings.push(cellErrors+' Excel error cell(s) detected. Correct them in the source file.');
  return {matrix,warnings}}
 };
}
