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
const fresh=await read('../sql/cyrillic_segment--0.2.0.sql');
if(fresh.trim() !== (old+'\n'+migration).trim()) throw Error('Fresh installation diverges from migration');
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
   console.log('Existing dictionary and corrections preserved');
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
  // The demonstration is repeatable, retaining earlier evaluation snapshots.
  await db.exec(await read('../sql/quality_demo.sql'));
  console.log(mode.toUpperCase()+' CHECKS PASSED');
 } finally { await db.close(); }
}
