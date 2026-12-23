-- Gestionale pasticceria: tabelle, permessi e scarico automatico del magazzino.
-- Da incollare nell'SQL Editor di Supabase DOPO aver creato gli utenti in Authentication > Users.
-- Si può rieseguire senza perdere dati.

-- ---------- chi può entrare ----------
-- Avere un account non basta: legge e scrive solo chi è in questa tabella.
create table if not exists public.staff (
  user_id uuid primary key references auth.users(id) on delete cascade
);

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = '' as
$$ select exists (select 1 from public.staff where user_id = (select auth.uid())) $$;

-- ---------- dati ----------
create table if not exists public.ingredienti (
  id text primary key,
  nome text not null check (nome <> ''),
  unita text not null check (unita in ('g','ml','pz')),
  scorta numeric not null default 0,
  minimo numeric not null default 0 check (minimo >= 0),
  scadenza date -- non più usata: le scadenze stanno in lotti
);
create unique index if not exists ingredienti_nome on public.ingredienti (lower(nome));

create table if not exists public.prodotti (
  id text primary key,
  nome text not null check (nome <> ''),
  prezzo numeric not null default 0 check (prezzo >= 0),
  resa numeric not null check (resa > 0),
  note text not null default '',
  esempio boolean not null default false,
  ingredienti jsonb not null default '[]' check (jsonb_typeof(ingredienti) = 'array') -- [{ing, qta}]
);

create table if not exists public.ordini (
  id text primary key,
  cliente text not null default '',
  telefono text not null default '',
  fonte text not null check (fonte in ('shop','whatsapp','manuale')),
  data date,
  ora text not null default '' check (ora ~ '^([0-2][0-9]:[0-5][0-9])?$'),
  righe jsonb not null default '[]' check (jsonb_typeof(righe) = 'array'), -- [{prod, qta}]
  allergie text not null default '',
  note text not null default '',
  originale text not null default '',
  stato text not null default 'bozza' check (stato in ('bozza','confermato','pronto','ritirato','annullato')),
  scarico jsonb, -- ingredienti tolti dal magazzino; lo gestisce solo il trigger
  creato_il timestamptz not null default now(),
  check (stato in ('bozza','annullato') or data is not null)
);
create index if not exists ordini_data on public.ordini (data);
alter table public.ordini add column if not exists lotti jsonb; -- [{lotto, codice, ing, qta}] usati; lo gestisce solo il trigger

-- ingredienti.scorta è la giacenza totale: somma dei lotti più l'eventuale quantità senza lotto.
create table if not exists public.lotti (
  id text primary key,
  ing text not null references public.ingredienti(id) on delete cascade,
  codice text not null default '',
  qta numeric not null check (qta >= 0),
  scadenza date,
  caricato date not null default current_date
);
create index if not exists lotti_ing on public.lotti (ing, scadenza);

-- Passaggio dalla scadenza unica ai lotti: la giacenza totale non cambia (trigger spento durante la copia).
drop trigger if exists lotti_giacenza on public.lotti;
insert into public.lotti (id, ing, qta, scadenza)
  select gen_random_uuid()::text, t.id, t.resto, t.scadenza from (
    select i.id, i.scadenza, i.scorta - coalesce((select sum(l.qta) from public.lotti l where l.ing = i.id), 0) as resto
    from public.ingredienti i where i.scadenza is not null
  ) t where t.resto > 0;
update public.ingredienti set scadenza = null where scadenza is not null;

-- ---------- magazzino ----------
create or replace function public.consumo(righe jsonb) returns jsonb
language sql stable set search_path = '' as $$
  select coalesce(jsonb_object_agg(t.ing, t.q), '{}'::jsonb) from (
    select i->>'ing' as ing, sum((i->>'qta')::numeric / p.resa * (r->>'qta')::numeric) as q
    from jsonb_array_elements(righe) r
    join public.prodotti p on p.id = r->>'prod'
    cross join lateral jsonb_array_elements(p.ingredienti) i
    group by 1
  ) t
$$;

-- Ogni modifica a un lotto aggiorna la giacenza totale dell'articolo.
create or replace function public.lotti_giacenza() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op <> 'INSERT' then update public.ingredienti set scorta = scorta - old.qta where id = old.ing; end if;
  if tg_op <> 'DELETE' then update public.ingredienti set scorta = scorta + new.qta where id = new.ing; end if;
  return null;
end $$;
create trigger lotti_giacenza after insert or delete or update of qta, ing on public.lotti
  for each row execute function public.lotti_giacenza();

-- Preleva partendo dal lotto che scade prima, saltando gli scaduti. Se i lotti non bastano,
-- il resto va sulla quantità senza lotto, che può diventare negativa. Restituisce i lotti usati.
create or replace function public.preleva(ingrediente text, quantita numeric) returns jsonb
language plpgsql set search_path = '' as $$
declare
  resto numeric := quantita;
  q numeric;
  l record;
  usati jsonb := '[]';
begin
  if quantita is null or quantita < 0 then raise exception 'Quantità non valida'; end if;
  perform 1 from public.ingredienti where id = ingrediente for update;
  for l in select id, codice, qta from public.lotti
    where ing = ingrediente and qta > 0
      and (scadenza is null or scadenza >= (now() at time zone 'Europe/Rome')::date)
    order by scadenza nulls last, caricato, id for update
  loop
    exit when resto <= 0;
    q := least(l.qta, resto);
    update public.lotti set qta = qta - q where id = l.id;
    usati := usati || jsonb_build_object('lotto', l.id, 'codice', l.codice, 'ing', ingrediente, 'qta', q);
    resto := resto - q;
  end loop;
  if resto > 0 then update public.ingredienti set scorta = scorta - resto where id = ingrediente; end if;
  return usati;
end $$;

-- Preleva da un lotto preciso (uso, scarto, scaduto).
create or replace function public.scarica_lotto(lotto text, quantita numeric) returns numeric
language plpgsql set search_path = '' as $$
declare resto numeric;
begin
  update public.lotti set qta = qta - quantita where id = lotto and quantita > 0 and qta >= quantita returning qta into resto;
  if not found then raise exception 'Nel lotto non c''è abbastanza quantità'; end if;
  return resto;
end $$;

-- Le scorte scendono quando un ordine diventa pronto e risalgono, sugli stessi lotti, se torna indietro o viene eliminato.
-- Sugli ordini usare insert e update, mai upsert: un upsert farebbe scattare anche il ramo insert.
create or replace function public.allinea_scorte() returns trigger
language plpgsql set search_path = '' as $$
declare
  era boolean := false;
  sara boolean := false;
  x record;
  u jsonb;
  resto numeric;
begin
  if tg_op <> 'INSERT' then era := old.stato in ('pronto','ritirato'); end if;
  if tg_op <> 'DELETE' then sara := new.stato in ('pronto','ritirato'); end if;

  if tg_op = 'INSERT' then
    new.scarico := null;
    new.lotti := null;
  elsif tg_op = 'UPDATE' then
    new.scarico := old.scarico;
    new.lotti := old.lotti;
    if era = sara and new.righe = old.righe then return new; end if;
  end if;

  if era and old.scarico is not null then
    for x in select key, value::numeric as q from jsonb_each_text(old.scarico) order by key loop
      resto := x.q;
      for u in select e from jsonb_array_elements(coalesce(old.lotti, '[]')) e where e->>'ing' = x.key loop
        update public.lotti set qta = qta + (u->>'qta')::numeric where id = u->>'lotto';
        if found then resto := resto - (u->>'qta')::numeric; end if;
      end loop;
      update public.ingredienti set scorta = scorta + resto where id = x.key and resto <> 0;
    end loop;
  end if;
  if tg_op = 'DELETE' then return old; end if;

  new.scarico := null;
  new.lotti := null;
  if sara then
    new.scarico := public.consumo(new.righe);
    new.lotti := '[]';
    for x in select key, value::numeric as q from jsonb_each_text(new.scarico) order by key loop
      new.lotti := new.lotti || public.preleva(x.key, x.q);
    end loop;
  end if;
  return new;
end $$;

drop trigger if exists ordini_scorte on public.ordini;
create trigger ordini_scorte before insert or update or delete on public.ordini
  for each row execute function public.allinea_scorte();

-- Sostituita da lotti e preleva().
drop function if exists public.movimento(text, numeric);

-- ---------- permessi ----------
alter table public.staff enable row level security;
alter table public.ingredienti enable row level security;
alter table public.prodotti enable row level security;
alter table public.ordini enable row level security;
alter table public.lotti enable row level security;

revoke all on public.staff, public.ingredienti, public.prodotti, public.ordini, public.lotti from anon, authenticated;
grant select, insert, update, delete on public.ingredienti, public.prodotti, public.ordini, public.lotti to authenticated;
grant all on public.staff, public.ingredienti, public.prodotti, public.ordini, public.lotti to service_role;

revoke execute on function public.is_staff(), public.consumo(jsonb), public.allinea_scorte(), public.lotti_giacenza(), public.preleva(text, numeric), public.scarica_lotto(text, numeric) from public, anon;
grant execute on function public.is_staff(), public.consumo(jsonb), public.preleva(text, numeric), public.scarica_lotto(text, numeric) to authenticated, service_role;

drop policy if exists "solo staff" on public.ingredienti;
create policy "solo staff" on public.ingredienti for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));
drop policy if exists "solo staff" on public.prodotti;
create policy "solo staff" on public.prodotti for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));
drop policy if exists "solo staff" on public.ordini;
create policy "solo staff" on public.ordini for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));

drop policy if exists "solo staff" on public.lotti;
create policy "solo staff" on public.lotti for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));

-- ---------- primi utenti autorizzati ----------
-- Solo la prima volta (staff vuota) autorizza gli utenti già creati. Per aggiungerne altri in seguito:
--   insert into public.staff select id from auth.users where email = 'nome@esempio.it';
insert into public.staff (user_id)
  select id from auth.users where not exists (select 1 from public.staff);

-- Risultato: devono comparire solo le email di chi può entrare.
select u.email as autorizzati from public.staff s join auth.users u on u.id = s.user_id;
