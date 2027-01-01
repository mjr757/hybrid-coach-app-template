insert into public.injury_rules (injury_id, region, name, status, onset, phase, gates, mindful, training, red_flags, see_pt, updated_at) values

on conflict (injury_id) do update set region = excluded.region, name = excluded.name, status = excluded.status, onset = excluded.onset, phase = excluded.phase, gates = excluded.gates, mindful = excluded.mindful, training = excluded.training, red_flags = excluded.red_flags, see_pt = excluded.see_pt, updated_at = now();
