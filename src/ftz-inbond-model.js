export const INBOND_TYPES=[['UNKNOWN','Not confirmed'],['IT','61 · Immediate transportation (IT)'],['TE','62 · Transportation & exportation (T&E)'],['IE','63 · Immediate exportation (IE)'],['OTHER','Other / local procedure']];
export const INBOND_DATES=[['filed_on','7512 / electronic filing'],['accepted_on','Accepted'],['departure_on','Departed'],['arrived_on','Arrived at destination port'],['zone_arrival_on','Arrived at zone site'],['last_port_arrival_on','Last portion at export port']];
export const DEADLINE_RULES=[
 ['manual','Enter verified deadline',''],
 ['it','IT: arrival at destination port + 15 calendar days','19 CFR 18.12'],
 ['te','T&E: last portion at export port + 15 calendar days','19 CFR 18.20(f)'],
 ['direct','Direct delivery: arrival at zone site + 15 calendar days','19 CFR 146.40(c)(3)']
];
const clean=v=>String(v??'').trim();
export const isoDay=v=>{const s=clean(v);if(!/^\d{4}-\d{2}-\d{2}$/.test(s))return '';const d=new Date(s+'T00:00:00Z');return Number.isFinite(+d)&&d.toISOString().slice(0,10)===s?s:''};
export function suggestDeadline(rule,record){
 const field={it:'arrived_on',te:'last_port_arrival_on',direct:'zone_arrival_on'}[rule],base=isoDay(record[field]);
 if(!field||!base)return null;
 if(rule==='it'&&(record.entry_type!=='IT'||record.direction!=='INBOUND'))return null;
 if(rule==='te'&&(record.entry_type!=='TE'||record.direction!=='OUTBOUND'))return null;
 if(rule==='direct'&&record.direction!=='INBOUND')return null;
 const d=new Date(base+'T00:00:00Z');d.setUTCDate(d.getUTCDate()+15);
 return {date:d.toISOString().slice(0,10),basis:DEADLINE_RULES.find(x=>x[0]===rule)[2]+' · '+base+' + 15 calendar days; operator-selected procedure'};
}
export function normalizeInbond(raw){
 const row={inbond_number:clean(raw.inbond_number).toUpperCase(),entry_type:clean(raw.entry_type)||'UNKNOWN',direction:clean(raw.direction)||'INBOUND'};
 if(!row.inbond_number||row.inbond_number.length>100)throw Error('Enter an in-bond number (up to 100 characters).');
 if(!INBOND_TYPES.some(x=>x[0]===row.entry_type)||!['INBOUND','OUTBOUND'].includes(row.direction))throw Error('Select an entry type and direction.');
 for(const [k,max] of Object.entries({customer:300,carrier:300,origin_port:150,destination_port:150,reference:300,deadline_basis:500,deadline_evidence:1000,closure_evidence:1000,notes:10000})){
  row[k]=clean(raw[k]);if(row[k].length>max)throw Error(k.replaceAll('_',' ')+' is too long.');
 }
 for(const k of [...INBOND_DATES.map(x=>x[0]),'deadline_date','deadline_satisfied_on','follow_up_on','closed_on']){
  const v=clean(raw[k]);if(v&&!isoDay(v))throw Error('Invalid '+k.replaceAll('_',' ')+' date.');row[k]=v||null;
 }
 if(row.deadline_date&&!row.deadline_basis)throw Error('Record the applicable deadline basis or verified source.');
 if(row.deadline_satisfied_on&&!row.deadline_evidence)throw Error('Record evidence or reference for the resolved deadline.');
 if(row.closed_on&&!row.closure_evidence)throw Error('Record the closure confirmation / evidence.');
 return row;
}
export function riskLabel(risk){return {overdue:['Past recorded deadline','danger'],due:['Due within 3 days','warn'],followup:['Follow-up due','warn'],unverified:['Deadline not verified','warn'],closed:['Closure recorded','ok'],removed:['Removed',''],open:['Open','']}[risk]||['Open','']}
