begin;
delete from public.rehab_drill_map;
insert into public.rehab_drill_map (injury_id, drill_id, name, focus, area, phases, dose)
select x->>'injury_id', x->>'drill_id', x->>'name', x->>'focus', x->>'area', array(select jsonb_array_elements_text(x->'phases'))::smallint[], x->>'dose'
from jsonb_array_elements($dm$[]$dm$::jsonb) x;
commit;
