import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs/promises';
import assert from 'node:assert/strict';
const read=async path=>(await fs.readFile(new URL(path,import.meta.url),'utf8'))
  .replace(/^SELECT pg_catalog.pg_extension_config_dump.*$/gm,'')
  .replace(/^\\.*$/gm,'');
const db=new PGlite();
try {
 console.log((await db.query('select version()')).rows[0].version);
 await db.exec('CREATE SCHEMA cyrillic_segment;'+await read('../sql/cyrillic_segment--0.3.0.sql'));
 await db.exec("SELECT cyrillic_segment.confirm_segmentation('keep','храмъон',ARRAY['храмъ','он'],'demo');");
 const protectedBefore=await db.query("SELECT to_jsonb(d) AS row FROM cyrillic_segment.dictionary d WHERE profile='demo' ORDER BY surface_form");
 const correctionsBefore=await db.query('SELECT * FROM cyrillic_segment.corrections ORDER BY profile,document_key');
 const schema=await read('../experiments/schema.sql');
 const fixtures=await read('../experiments/fixtures.sql');
 const suite=await read('../experiments/suite.sql');
 await db.exec(schema+fixtures+suite);
 await db.exec('BEGIN');
 const batch=Number((await db.query('SELECT cyrillic_experiments.run_suite_v1() id')).rows[0].id);
 const b=(await db.query('SELECT * FROM cyrillic_experiments.batches WHERE batch_id=$1',[batch])).rows[0];
 assert.ok(b.completed_at);assert.equal(b.source_kind,'synthetic');
 const summaries=(await db.query('SELECT * FROM cyrillic_experiments.trial_summary WHERE batch_id=$1 ORDER BY split,config_priority',[batch])).rows;
 const dev=summaries.filter(x=>x.split==='dev'),test=summaries.filter(x=>x.split==='test');
 assert.equal(dev.length,7);assert.ok(dev.every(x=>Number(x.sample_count)===13));
 assert.equal(test.length,b.selected_config==='exact'?1:2);
 assert.ok(test.every(x=>['exact',b.selected_config].includes(x.config_name)));
 const ranked=[...dev].sort((a,b)=>b.boundary_f1-a.boundary_f1||b.exact_rate-a.exact_rate||Number(a.fuzzy_tokens)-Number(b.fuzzy_tokens)||a.config_priority-b.config_priority);
 assert.equal(b.selected_config,ranked[0].config_name);
 assert.ok(summaries.every(x=>JSON.stringify(x.dictionary_snapshot)===JSON.stringify(summaries[0].dictionary_snapshot)));
 assert.equal(Number((await db.query('SELECT count(*) n FROM cyrillic_experiments.cases WHERE batch_id=$1',[batch])).rows[0].n),26);
 assert.equal(Number((await db.query('SELECT count(DISTINCT input_text) n FROM cyrillic_experiments.cases WHERE batch_id=$1',[batch])).rows[0].n),26);
 const dictionary=(await db.query('SELECT surface_form,initial_frequency,learned_frequency FROM cyrillic_segment.dictionary WHERE profile=$1 ORDER BY surface_form',[b.profile])).rows;
 const seeds=(await db.query('SELECT surface_form,frequency FROM cyrillic_experiments.training_words_v1() ORDER BY surface_form')).rows;
 assert.deepEqual(dictionary.map(x=>[x.surface_form,Number(x.initial_frequency),Number(x.learned_frequency)]),seeds.map(x=>[x.surface_form,Number(x.frequency),0]));
 assert.equal(Number((await db.query('SELECT count(*) n FROM cyrillic_segment.corrections WHERE profile=$1',[b.profile])).rows[0].n),0);
 for(const s of summaries){
  const results=(await db.query('SELECT * FROM cyrillic_segment.evaluation_results WHERE run_id=$1',[s.run_id])).rows;
  let tp=0,fp=0,fn=0,exact=0,unknown=0,total=0,fuzzy=0;
  const boundaries=tokens=>{let p=0;return new Set(tokens.slice(0,-1).map(t=>p+=Array.from(t).length));};
  for(const r of results){
   const pred=boundaries(r.predicted_tokens),gold=boundaries(r.gold_tokens);
   tp+=[...pred].filter(p=>gold.has(p)).length;
   fp+=[...pred].filter(p=>!gold.has(p)).length;
   fn+=[...gold].filter(p=>!pred.has(p)).length;
   if(pred.size===gold.size&&[...pred].every(p=>gold.has(p)))exact++;
   total+=Array.from(r.input_text).length;
   for(const t of r.token_details){if(t.match_kind==='fuzzy')fuzzy++;if(t.match_kind==='unknown')unknown+=Array.from(t.token).length;}
   assert.equal(r.predicted_tokens.join(''),r.input_text);
  }
  assert.equal(Number(s.true_positive),tp);assert.equal(Number(s.false_positive),fp);assert.equal(Number(s.false_negative),fn);
  assert.equal(Number(s.exact_count),exact);assert.equal(Number(s.unknown_chars),unknown);assert.equal(Number(s.fuzzy_tokens),fuzzy);
  assert.equal(s.unknown_char_rate,total===0?0:unknown/total);
  assert.ok(Math.abs(s.boundary_f1-(2*tp+fp+fn===0?1:2*tp/(2*tp+fp+fn)))<1e-12);
 }
 // The exact psql report queries also execute on the stored batch.
 const report=(await read('../experiments/report.sql')).replaceAll(':batch_id',String(batch));
 await db.exec(report);
 console.log('DEV',JSON.stringify(dev.map(x=>({config:x.config_name,f1:x.boundary_f1,exact:x.exact_rate,fuzzy:Number(x.fuzzy_tokens)}))));
 console.log('SELECTED',b.selected_config);
 console.log('TEST',JSON.stringify(test.map(x=>({config:x.config_name,f1:x.boundary_f1,exact:x.exact_rate}))));
 // Repeat the same inputs; measurements/IDs change, predictions and ranking must not.
 await db.exec(schema+fixtures+suite);
 const second=Number((await db.query('SELECT cyrillic_experiments.run_suite_v1() id')).rows[0].id);
 const secondSummary=(await db.query('SELECT split,config_name,true_positive,false_positive,false_negative,exact_count,fuzzy_tokens,unknown_chars FROM cyrillic_experiments.trial_summary WHERE batch_id=$1 ORDER BY split,config_priority',[second])).rows;
 const firstSummary=(await db.query('SELECT split,config_name,true_positive,false_positive,false_negative,exact_count,fuzzy_tokens,unknown_chars FROM cyrillic_experiments.trial_summary WHERE batch_id=$1 ORDER BY split,config_priority',[batch])).rows;
 assert.deepEqual(secondSummary,firstSummary);
 assert.equal((await db.query('SELECT selected_config FROM cyrillic_experiments.batches WHERE batch_id=$1',[second])).rows[0].selected_config,b.selected_config);
 // Change ONLY test labels. This must not change dev scores or the chosen config.
 await db.exec(fixtures.replace('FUNCTION cyrillic_experiments.cases_v1()','FUNCTION cyrillic_experiments._original_cases_v1()'));
 await db.exec(`CREATE OR REPLACE FUNCTION cyrillic_experiments.cases_v1()
 RETURNS TABLE(split text,sample_key text,category text,input_text text,gold_tokens text[]) LANGUAGE sql IMMUTABLE
 AS $$ SELECT split,sample_key,category,input_text,
 CASE WHEN split='test' THEN ARRAY[input_text] ELSE gold_tokens END
 FROM cyrillic_experiments._original_cases_v1() $$;`);
 const changed=Number((await db.query('SELECT cyrillic_experiments.run_suite_v1() id')).rows[0].id);
 assert.equal((await db.query('SELECT selected_config FROM cyrillic_experiments.batches WHERE batch_id=$1',[changed])).rows[0].selected_config,b.selected_config);
 const changedDev=(await db.query("SELECT split,config_name,true_positive,false_positive,false_negative,exact_count,fuzzy_tokens,unknown_chars FROM cyrillic_experiments.trial_summary WHERE batch_id=$1 AND split='dev' ORDER BY config_priority",[changed])).rows;
 assert.deepEqual(changedDev,firstSummary.filter(x=>x.split==='dev'));
 const protectedAfter=await db.query("SELECT to_jsonb(d) AS row FROM cyrillic_segment.dictionary d WHERE profile='demo' ORDER BY surface_form");
 const correctionsAfter=await db.query('SELECT * FROM cyrillic_segment.corrections ORDER BY profile,document_key');
 assert.deepEqual(protectedAfter.rows,protectedBefore.rows);assert.deepEqual(correctionsAfter.rows,correctionsBefore.rows);
 await db.exec('ROLLBACK');
 console.log('EXPERIMENT CHECKS PASSED: independent metrics, isolation, repeatability, test-label independence, psql report');
} finally {await db.close();}
