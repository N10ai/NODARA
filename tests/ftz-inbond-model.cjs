const assert=require('node:assert/strict');
(async()=>{
 const {suggestDeadline,normalizeInbond,isoDay,riskLabel}=await import('../src/ftz-inbond-model.js');
 assert.equal(isoDay('2026-02-30'),'');
 assert.equal(suggestDeadline('it',{entry_type:'IT',direction:'INBOUND',filed_on:'2026-12-01'}),null);
 assert.equal(suggestDeadline('it',{entry_type:'IT',direction:'INBOUND',arrived_on:'2026-12-24'}).date,'2027-01-08');
 assert.equal(suggestDeadline('te',{entry_type:'TE',direction:'OUTBOUND',last_port_arrival_on:'2028-02-20'}).date,'2028-03-06');
 assert.equal(suggestDeadline('direct',{entry_type:'IT',direction:'OUTBOUND',zone_arrival_on:'2026-12-24'}),null);
 assert.equal(suggestDeadline('it',{entry_type:'IE',direction:'INBOUND',arrived_on:'2026-12-24'}),null);
 const r=normalizeInbond({inbond_number:' 000abc ',entry_type:'IT',filed_on:'2026-12-24'});
 assert.equal(r.inbond_number,'000ABC');assert.equal(r.deadline_date,null);assert.equal(r.closed_on,null);
 assert.throws(()=>normalizeInbond({...r,deadline_date:'2027-01-08'}),/basis/);
 assert.throws(()=>normalizeInbond({...r,closed_on:'2027-01-08'}),/closure/);
 assert.throws(()=>normalizeInbond({...r,deadline_satisfied_on:'2027-01-08'}),/evidence/);
 assert.equal(normalizeInbond({...r,closed_on:'2027-01-08',closure_evidence:'Verified external confirmation'}).closed_on,'2027-01-08');
 assert.equal(riskLabel('overdue')[0],'Past recorded deadline');
 console.log('PASS: dates, procedure-specific suggestions, no filing-date assumptions, evidence checks and leading zero preservation');
})().catch(e=>{console.error(e);process.exit(1)});
