import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
const base=fileURLToPath(new URL('../', import.meta.url));
const strip = sql => sql.replace(/^\\.*$/gm,'')
 .replace(/^SELECT pg_catalog.pg_extension_config_dump.*$/gm,'')
 .replace('CREATE EXTENSION IF NOT EXISTS cyrillic_segment;','');
const read=async name=>strip(await fs.readFile(new URL(name,import.meta.url),'utf8'));
const old=await read('../sql/cyrillic_segment--0.1.0.sql');
const migration=await read('../sql/cyrillic_segment--0.1.0--0.2.0.sql');
const fresh020=await read('../sql/cyrillic_segment--0.2.0.sql');
const migration030=await read('../sql/cyrillic_segment--0.2.0--0.3.0.sql');
const fresh=await read('../sql/cyrillic_segment--0.3.0.sql');
if(fresh020.trim() !== (old+'\n'+migration).trim() || fresh.trim() !== (fresh020+'\n'+migration030).trim()) throw Error('Fresh installation diverges from migration');
for(const mode of ['upgrade','fresh']) {
 const db=new PGlite();
 try {
  console.log(mode,(await db.query('select version()')).rows[0].version);
  await db.exec('CREATE SCHEMA cyrillic_segment;');
  if(mode==='upgrade') {
   await db.exec(old);
   await db.exec("SELECT cyrillic_segment.confirm_segmentation('keep','храмъон',ARRAY['храмъ','он'],'preserved');");
   const before=await db.query("select * from cyrillic_segment.dictionary order by profile,surface_form");
   const corrections=await db.query('select * from cyrillic_segment.corrections');
   await db.exec('BEGIN;'+migration+'COMMIT;');
   const after=await db.query("select * from cyrillic_segment.dictionary order by profile,surface_form");
   const afterCorrections=await db.query('select * from cyrillic_segment.corrections');
   if(JSON.stringify(before.rows)!==JSON.stringify(after.rows)||JSON.stringify(corrections.rows)!==JSON.stringify(afterCorrections.rows))
     throw Error('Migration changed existing data');
   console.log('Existing dictionary and corrections preserved through 0.2');
   await db.exec(await read('../sql/quality_demo.sql'));
   const oldRuns=await db.query('select run_id,dataset,profile,label,algorithm_version,dictionary_snapshot from cyrillic_segment.evaluation_runs order by run_id');
   const oldResults=await db.query('select run_id,sample_key,predicted_tokens,gold_tokens,boundary_f1 from cyrillic_segment.evaluation_results order by run_id,sample_key');
   await db.exec('BEGIN;'+migration030+'COMMIT;');
   const newRuns=await db.query('select run_id,dataset,profile,label,algorithm_version,dictionary_snapshot from cyrillic_segment.evaluation_runs order by run_id');
   const newResults=await db.query('select run_id,sample_key,predicted_tokens,gold_tokens,boundary_f1 from cyrillic_segment.evaluation_results order by run_id,sample_key');
   if(JSON.stringify(oldRuns.rows)!==JSON.stringify(newRuns.rows)||JSON.stringify(oldResults.rows)!==JSON.stringify(newResults.rows))
     throw Error('0.3 migration changed old evaluation history');
   const preserved=await db.query("select * from cyrillic_segment.dictionary where profile='preserved' order by profile,surface_form");
   if(JSON.stringify(before.rows)!==JSON.stringify(preserved.rows))throw Error('0.3 migration changed original dictionary');
   console.log('0.3 migration preserves existing dictionary and evaluation history');
  } else await db.exec(fresh);
  await db.exec(await read('./check.sql'));
  await db.exec(await read('./quality.sql'));
  // Independent oracle: all 256 pairs of segmentations of a five-character string.
  const text='ѣꙗабв';
  const split=mask=>{const out=[];let start=0;for(let i=1;i<text.length;i++)if(mask&(1<<(i-1))){out.push(text.slice(start,i));start=i;}out.push(text.slice(start));return out;};
  const cases=[];
  for(let p=0;p<16;p++)for(let g=0;g<16;g++)cases.push({p,g,pred:split(p),gold:split(g)});
  const evaluated=await db.query(`select (x->>'p')::int as p,(x->>'g')::int as g,m.*
    from jsonb_array_elements($1::jsonb) x cross join lateral cyrillic_segment.compare_tokens(
      $2,array(select jsonb_array_elements_text(x->'pred')),
      array(select jsonb_array_elements_text(x->'gold'))) m`,[JSON.stringify(cases),text]);
  const bits=n=>n.toString(2).replace(/0/g,'').length;
  for(const r of evaluated.rows){
    const tp=bits(r.p&r.g),fp=bits(r.p&~r.g),fn=bits(r.g&~r.p);
    const f1=(2*tp+fp+fn)===0?1:2*tp/(2*tp+fp+fn);
    if(r.true_positive!==tp||r.false_positive!==fp||r.false_negative!==fn||Math.abs(r.boundary_f1-f1)>1e-12)
      throw Error('Independent boundary oracle disagrees');
  }
  console.log('256 independent boundary comparisons passed');
  const results=await db.exec(await read('../sql/quality_demo.sql'));
  for(const result of results) if(result.rows?.[0]?.boundary_f1!==undefined || result.rows?.[0]?.extra_boundaries!==undefined)
    console.log(JSON.stringify(result.rows));
  await db.exec(await read('./fuzzy.sql'));
  const fuzzyDemo=await db.exec(await read('../sql/fuzzy_demo.sql'));
  for(const result of fuzzyDemo)if(result.rows?.[0]?.boundary_f1!==undefined||result.rows?.[0]?.match_kind!==undefined)
    console.log(JSON.stringify(result.rows));
  await db.exec(await read('../sql/fuzzy_demo.sql'));
  // Independent full-matrix Levenshtein oracle; SQL uses a band and early cutoff.
  const alphabet=['а','ѣ']; const words=[''];
  for(let len=1;len<=4;len++)for(let mask=0;mask<2**len;mask++)words.push(Array.from({length:len},(_,i)=>alphabet[(mask>>i)&1]).join(''));
  const distance=(a,b)=>{let row=Array.from({length:b.length+1},(_,i)=>i);for(let i=1;i<=a.length;i++){const next=[i];for(let j=1;j<=b.length;j++)next[j]=Math.min(row[j]+1,next[j-1]+1,row[j-1]+(a[i-1]===b[j-1]?0:1));row=next;}return row[b.length];};
  const pairs=[];for(const a of words)for(const b of words)for(let k=0;k<=2;k++)pairs.push({a,b,k,want:Math.min(distance(a,b),k+1)});
  const got=await db.query(`select x->>'a' a,x->>'b' b,(x->>'k')::int k,(x->>'want')::int want,
    cyrillic_segment.edit_distance_with_limit(x->>'a',x->>'b',(x->>'k')::int) actual
    from jsonb_array_elements($1::jsonb) x`,[JSON.stringify(pairs)]);
  for(const r of got.rows)if(r.want!==r.actual)throw Error('Distance oracle: '+JSON.stringify(r));
  console.log(pairs.length+' independent distance comparisons passed');
  // The demonstration is repeatable, retaining earlier evaluation snapshots.
  await db.exec(await read('../sql/quality_demo.sql'));
  console.log(mode.toUpperCase()+' CHECKS PASSED');
 } finally { await db.close(); }
}
