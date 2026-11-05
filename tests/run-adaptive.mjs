import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs/promises';
import assert from 'node:assert/strict';
const read=async path=>(await fs.readFile(new URL(path,import.meta.url),'utf8'))
 .replace(/^SELECT pg_catalog.pg_extension_config_dump.*$/gm,'').replace(/^\\.*$/gm,'');
const db=new PGlite();
try {
 console.log((await db.query('SELECT version()')).rows[0].version);
 await db.exec('CREATE SCHEMA cyrillic_segment;'+await read('../sql/cyrillic_segment--0.3.0.sql'));
 await db.exec("SELECT cyrillic_segment.confirm_segmentation('keep','храмъон',ARRAY['храмъ','он'],'demo');");
 const protectedBefore=await db.query("SELECT * FROM cyrillic_segment.dictionary WHERE profile='demo' ORDER BY surface_form");
 const protectedCorrections=await db.query("SELECT * FROM cyrillic_segment.corrections WHERE profile='demo'");
 const schema=await read('../adaptive/schema.sql'),fixtures=await read('../adaptive/fixtures.sql'),suite=await read('../adaptive/suite.sql');
 await db.exec(schema+fixtures+suite);
 await db.exec('BEGIN');
 const id=Number((await db.query('SELECT cyrillic_adaptive.run_suite_v1() id')).rows[0].id);
 const batch=(await db.query('SELECT * FROM cyrillic_adaptive.batches WHERE batch_id=$1',[id])).rows[0];
 assert.ok(batch.completed_at);assert.equal(batch.parameters.mode,'exact');assert.equal(batch.parameters.max_distance,0);
 const pages=(await db.query('SELECT * FROM cyrillic_adaptive.pages WHERE batch_id=$1 ORDER BY page_no',[id])).rows;
 assert.equal(pages.length,7);assert.equal(new Set(pages.map(p=>p.input_text)).size,7);
 const steps=(await db.query(`SELECT s.*,f.dictionary_snapshot fixed_before,a.dictionary_snapshot adaptive_before
  FROM cyrillic_adaptive.steps s JOIN cyrillic_segment.evaluation_runs f ON f.run_id=s.fixed_run_id
  JOIN cyrillic_segment.evaluation_runs a ON a.run_id=s.adaptive_run_id
  WHERE s.batch_id=$1 ORDER BY s.page_no`,[id])).rows;
 const expected=new Map(batch.initial_dictionary.map(d=>[d.surface_form,{...d}]));
 const snapshot=()=>[...expected.values()].sort((a,b)=>a.surface_form<b.surface_form?-1:a.surface_form>b.surface_form?1:0);
 for(let i=0;i<pages.length;i++){
  assert.deepEqual(steps[i].fixed_before,batch.initial_dictionary);
  assert.deepEqual(steps[i].adaptive_before,snapshot()); // absolutely no current/future gold frequencies
  for(const form of pages[i].gold_tokens){
   if(!expected.has(form))expected.set(form,{surface_form:form,initial_frequency:0,learned_frequency:0});
   expected.get(form).learned_frequency++;
  }
  assert.deepEqual(steps[i].after_adaptive_dictionary,snapshot());
 }
 const events=(await db.query('SELECT event_no,page_no,phase FROM cyrillic_adaptive.events WHERE batch_id=$1 ORDER BY event_no',[id])).rows;
 assert.equal(events.length,21);
 for(let i=0;i<events.length;i++)assert.deepEqual(events[i],{event_no:i+1,page_no:Math.floor(i/3)+1,phase:['evaluate_fixed','evaluate_adaptive','confirm_adaptive'][i%3]});
 const fixed=(await db.query('SELECT surface_form,initial_frequency,learned_frequency FROM cyrillic_segment.dictionary WHERE profile=$1 ORDER BY surface_form COLLATE "C"',[batch.fixed_profile])).rows;
 assert.deepEqual(fixed.map(x=>({...x,initial_frequency:Number(x.initial_frequency),learned_frequency:Number(x.learned_frequency)})),batch.initial_dictionary);
 assert.equal(Number((await db.query('SELECT count(*) n FROM cyrillic_segment.corrections WHERE profile=$1',[batch.fixed_profile])).rows[0].n),0);
 assert.equal(Number((await db.query('SELECT count(*) n FROM cyrillic_segment.corrections WHERE profile=$1',[batch.adaptive_profile])).rows[0].n),7);
 const results=(await db.query(`SELECT s.page_no,x.arm,e.* FROM cyrillic_adaptive.steps s
  CROSS JOIN LATERAL(VALUES('fixed',s.fixed_run_id),('adaptive',s.adaptive_run_id)) x(arm,run_id)
  JOIN cyrillic_segment.evaluation_results e ON e.run_id=x.run_id WHERE s.batch_id=$1 ORDER BY s.page_no,x.arm`,[id])).rows;
 const perPage=(await db.query('SELECT * FROM cyrillic_adaptive.page_summary WHERE batch_id=$1 ORDER BY page_no,arm',[id])).rows;
 const cumulative=(await db.query('SELECT * FROM cyrillic_adaptive.cumulative_summary WHERE batch_id=$1 ORDER BY page_no,arm',[id])).rows;
 const sums={fixed:{tp:0,fp:0,fn:0,exact:0,unknown:0},adaptive:{tp:0,fp:0,fn:0,exact:0,unknown:0}};
 const boundaries=tokens=>{let pos=0;return new Set(tokens.slice(0,-1).map(t=>pos+=Array.from(t).length));};
 for(let i=0;i<results.length;i++){
  const r=results[i],summary=perPage[i],c=cumulative[i];
  assert.equal(r.arm,summary.arm);assert.equal(r.page_no,summary.page_no);
  assert.equal(r.predicted_tokens.join(''),r.input_text);
  const p=boundaries(r.predicted_tokens),g=boundaries(r.gold_tokens);
  const tp=[...p].filter(x=>g.has(x)).length,fp=p.size-tp,fn=g.size-tp;
  const unknown=r.token_details.filter(t=>t.match_kind==='unknown').reduce((n,t)=>n+Array.from(t.token).length,0);
  assert.equal(Number(summary.true_positive),tp);assert.equal(Number(summary.false_positive),fp);assert.equal(Number(summary.false_negative),fn);
  assert.equal(Number(summary.unknown_chars),unknown);assert.equal(Number(summary.fuzzy_tokens),0);
  const a=sums[r.arm];a.tp+=tp;a.fp+=fp;a.fn+=fn;a.exact+=fp+fn===0?1:0;a.unknown+=unknown;
  assert.equal(Number(c.tp),a.tp);assert.equal(Number(c.fp),a.fp);assert.equal(Number(c.fn),a.fn);assert.equal(Number(c.exact_count),a.exact);
  assert.equal(Number(c.unknown_chars),a.unknown);
  assert.ok(Math.abs(Number(c.boundary_f1)-(2*a.tp+a.fp+a.fn===0?1:2*a.tp/(2*a.tp+a.fp+a.fn)))<1e-12);
 }
 assert.deepEqual(results.filter(r=>r.page_no===1).map(r=>r.predicted_tokens),[['мостърѣка'],['мостърѣка']]);
 assert.deepEqual(sums.fixed.tp,4);assert.equal(sums.fixed.fn,8);assert.equal(sums.fixed.fp,0);
 assert.equal(sums.adaptive.tp,9);assert.equal(sums.adaptive.fn,3);assert.equal(sums.adaptive.fp,0);
 const report=(await read('../adaptive/report.sql')).replaceAll(':batch_id',String(id));await db.exec(report);
 console.log('CUMULATIVE',JSON.stringify(cumulative.filter(r=>r.page_no===7).map(r=>({arm:r.arm,tp:Number(r.tp),fp:Number(r.fp),fn:Number(r.fn),f1:Number(r.boundary_f1),exact:Number(r.exact_count)}))));
 console.log('PAGES',JSON.stringify(perPage.map(r=>({page:r.page_no,arm:r.arm,f1:r.boundary_f1,unknown:Number(r.unknown_chars)}))));
 // Rerun originals; different IDs and profiles, identical predictions and per-page metrics.
 await db.exec(schema+fixtures+suite);
 const second=Number((await db.query('SELECT cyrillic_adaptive.run_suite_v1() id')).rows[0].id);
 const simple=async batchId=>(await db.query(`SELECT s.page_no,x.arm,e.predicted_tokens,e.gold_tokens,e.true_positive,e.false_positive,e.false_negative
  FROM cyrillic_adaptive.steps s CROSS JOIN LATERAL(VALUES('fixed',s.fixed_run_id),('adaptive',s.adaptive_run_id)) x(arm,run_id)
  JOIN cyrillic_segment.evaluation_results e ON e.run_id=x.run_id WHERE s.batch_id=$1 ORDER BY s.page_no,x.arm`,[batchId])).rows;
 const original=await simple(id);assert.deepEqual(await simple(second),original);
 // Change only page 3's expert answer. It cannot change pages 1/2 or page 3 predictions.
 await db.exec(fixtures.replace('FUNCTION cyrillic_adaptive.pages_v1()','FUNCTION cyrillic_adaptive._original_pages_v1()'));
 await db.exec(`CREATE OR REPLACE FUNCTION cyrillic_adaptive.pages_v1()
 RETURNS TABLE(page_no integer,page_key text,input_text text,gold_tokens text[]) LANGUAGE sql IMMUTABLE
 AS $$ SELECT page_no,page_key,input_text,CASE WHEN page_no=3 THEN ARRAY[input_text] ELSE gold_tokens END
 FROM cyrillic_adaptive._original_pages_v1() $$;`);
 const altered=Number((await db.query('SELECT cyrillic_adaptive.run_suite_v1() id')).rows[0].id);
 const changed=await simple(altered);
 assert.deepEqual(changed.filter(r=>r.page_no<3),original.filter(r=>r.page_no<3));
 assert.deepEqual(changed.filter(r=>r.page_no===3).map(r=>r.predicted_tokens),original.filter(r=>r.page_no===3).map(r=>r.predicted_tokens));
 assert.deepEqual(changed.filter(r=>r.arm==='fixed').map(r=>r.predicted_tokens),original.filter(r=>r.arm==='fixed').map(r=>r.predicted_tokens));
 assert.notDeepEqual(changed.find(r=>r.arm==='adaptive'&&r.page_no===4).predicted_tokens,original.find(r=>r.arm==='adaptive'&&r.page_no===4).predicted_tokens);
 assert.deepEqual((await db.query("SELECT * FROM cyrillic_segment.dictionary WHERE profile='demo' ORDER BY surface_form")).rows,protectedBefore.rows);
 assert.deepEqual((await db.query("SELECT * FROM cyrillic_segment.corrections WHERE profile='demo'")).rows,protectedCorrections.rows);
 await db.exec('ROLLBACK');
 console.log('ADAPTIVE CHECKS PASSED: snapshot prefix, event order, independent metrics, repeatability, changed-current-label causality, isolation, report');
} finally {await db.close();}
