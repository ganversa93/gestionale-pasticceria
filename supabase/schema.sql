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

-- Semilavorati e prodotti finiti sono articoli di magazzino come le materie prime.
-- semilavorato: ricetta e resa qui (resa nella sua unità). finito: legato a un prodotto, di cui usa la ricetta.
alter table public.ingredienti
  add column if not exists tipo text not null default 'materia' check (tipo in ('materia','semilavorato','finito')),
  add column if not exists resa numeric check (resa > 0),
  add column if not exists ricetta jsonb not null default '[]' check (jsonb_typeof(ricetta) = 'array'), -- [{ing, qta}]
  add column if not exists note text not null default '',
  add column if not exists esempio boolean not null default false,
  add column if not exists prodotto text references public.prodotti(id) on delete cascade;
create unique index if not exists ingredienti_prodotto on public.ingredienti (prodotto);
alter table public.lotti
  add column if not exists prodotta numeric, -- quantità prodotta in laboratorio (null se acquistato)
  add column if not exists origine jsonb;    -- [{lotto, codice, ing, qta}] usati per produrlo

-- Passaggio dalla scadenza unica ai lotti: la giacenza totale non cambia (trigger spento durante la copia).
drop trigger if exists lotti_giacenza on public.lotti;
insert into public.lotti (id, ing, qta, scadenza)
  select gen_random_uuid()::text, t.id, t.resto, t.scadenza from (
    select i.id, i.scadenza, i.scorta - coalesce((select sum(l.qta) from public.lotti l where l.ing = i.id), 0) as resto
    from public.ingredienti i where i.scadenza is not null
  ) t where t.resto > 0;
update public.ingredienti set scadenza = null where scadenza is not null;

-- ---------- magazzino ----------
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

-- Preleva partendo dal lotto che scade prima e saltando gli scaduti, poi dalla quantità senza lotto.
-- dal: usa solo lotti ancora validi in quella data. forza: se non basta va comunque in negativo;
-- senza forza prende solo quello che c'è. Restituisce quanto preso: [{lotto, codice, ing, qta}].
create or replace function public.prendi(articolo text, quantita numeric, dal date, forza boolean) returns jsonb
language plpgsql set search_path = '' as $$
declare
  oggi date := (now() at time zone 'Europe/Rome')::date;
  resto numeric := quantita;
  senza numeric;
  q numeric;
  l record;
  usati jsonb := '[]';
begin
  select scorta into senza from public.ingredienti where id = articolo for update;
  if not found then return usati; end if;
  select senza - coalesce(sum(qta), 0) into senza from public.lotti where ing = articolo;
  for l in select id, codice, qta from public.lotti
    where ing = articolo and qta > 0 and (scadenza is null or scadenza >= greatest(oggi, dal))
    order by scadenza nulls last, caricato, id for update
  loop
    exit when resto <= 0;
    q := least(l.qta, resto);
    update public.lotti set qta = qta - q where id = l.id;
    usati := usati || jsonb_build_object('lotto', l.id, 'codice', l.codice, 'ing', articolo, 'qta', q);
    resto := resto - q;
  end loop;
  q := case when forza then resto else least(resto, greatest(senza, 0)) end;
  if q > 0 then
    update public.ingredienti set scorta = scorta - q where id = articolo;
    usati := usati || jsonb_build_object('lotto', null, 'codice', '', 'ing', articolo, 'qta', q);
  end if;
  return usati;
end $$;

-- Scarico a mano.
create or replace function public.preleva(ingrediente text, quantita numeric) returns jsonb
language plpgsql set search_path = '' as $$
begin
  if quantita is null or quantita < 0 then raise exception 'Quantità non valida'; end if;
  return public.prendi(ingrediente, quantita, null, true);
end $$;

-- Consuma un articolo. Se è un semilavorato o un finito usa prima quello pronto,
-- poi gli ingredienti della ricetta per la sola parte che manca.
create or replace function public.consuma(articolo text, quantita numeric, dal date, livello int) returns jsonb
language plpgsql set search_path = '' as $$
declare
  a record;
  usati jsonb;
  resto numeric;
  c record;
begin
  if livello > 10 then raise exception 'Una ricetta contiene sé stessa'; end if;
  select i.tipo, coalesce(p.resa, i.resa) as resa, coalesce(p.ingredienti, i.ricetta) as ricetta into a
    from public.ingredienti i left join public.prodotti p on p.id = i.prodotto where i.id = articolo;
  if not found then return '[]'; end if;
  if a.tipo = 'materia' or a.resa is null or jsonb_array_length(a.ricetta) = 0 then
    return public.prendi(articolo, quantita, null, true);
  end if;
  usati := public.prendi(articolo, quantita, case when a.tipo = 'finito' then dal end, false);
  select quantita - coalesce(sum((e->>'qta')::numeric), 0) into resto from jsonb_array_elements(usati) e;
  if resto > 0.000001 then
    for c in select e->>'ing' as ing, (e->>'qta')::numeric as qta from jsonb_array_elements(a.ricetta) with ordinality t(e, n) order by n loop
      usati := usati || public.consuma(c.ing, c.qta / a.resa * resto, null, livello + 1);
    end loop;
  end if;
  return usati;
end $$;

-- Registra una produzione: scala gli ingredienti (se scala) e carica il lotto prodotto.
-- Per un prodotto finito l'articolo di magazzino viene creato alla prima produzione.
create or replace function public.produci(lotto text, articolo text, prodotto_id text, quantita numeric, codice_lotto text, scade date, scala boolean) returns text
language plpgsql set search_path = '' as $$
declare
  art text := articolo;
  a record;
  c record;
  usati jsonb := '[]';
begin
  if quantita is null or quantita <= 0 then raise exception 'Quantità non valida'; end if;
  perform pg_advisory_xact_lock(740001);
  if prodotto_id is not null then
    insert into public.ingredienti (id, nome, unita, tipo, prodotto)
      select 'pf-' || p.id, p.nome || ' (finito)', 'pz', 'finito', p.id from public.prodotti p where p.id = prodotto_id
      on conflict (prodotto) do nothing;
    select i.id into art from public.ingredienti i where i.prodotto = prodotto_id;
  end if;
  select i.tipo, coalesce(p.resa, i.resa) as resa, coalesce(p.ingredienti, i.ricetta) as ricetta into a
    from public.ingredienti i left join public.prodotti p on p.id = i.prodotto where i.id = art;
  if not found or a.tipo = 'materia' then raise exception 'Articolo non producibile'; end if;
  if scala then
    if a.resa is null or jsonb_array_length(a.ricetta) = 0 then raise exception 'La ricetta non ha ingredienti'; end if;
    for c in select e->>'ing' as ing, (e->>'qta')::numeric as qta from jsonb_array_elements(a.ricetta) with ordinality t(e, n) order by n loop
      usati := usati || public.consuma(c.ing, c.qta / a.resa * quantita, null, 1);
    end loop;
  end if;
  insert into public.lotti (id, ing, codice, qta, scadenza, caricato, prodotta, origine)
    values (lotto, art, codice_lotto, quantita, scade, (now() at time zone 'Europe/Rome')::date, quantita, usati);
  return lotto;
end $$;

-- Rimette a magazzino le quantità prese, sugli stessi lotti quando esistono ancora.
create or replace function public.rimetti(usati jsonb) returns void
language plpgsql set search_path = '' as $$
declare u jsonb;
begin
  for u in select e from jsonb_array_elements(coalesce(usati, '[]')) e loop
    update public.lotti set qta = qta + (u->>'qta')::numeric where id = u->>'lotto';
    if not found then update public.ingredienti set scorta = scorta + (u->>'qta')::numeric where id = u->>'ing'; end if;
  end loop;
end $$;

create or replace function public.annulla_produzione(lotto text) returns void
language plpgsql set search_path = '' as $$
declare l record;
begin
  perform pg_advisory_xact_lock(740001);
  select * into l from public.lotti where id = lotto and prodotta is not null for update;
  if not found then raise exception 'Lotto non trovato'; end if;
  if l.qta <> l.prodotta then raise exception 'Il lotto è già stato usato o modificato: non si può annullare la produzione'; end if;
  delete from public.lotti where id = lotto;
  perform public.rimetti(l.origine);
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
  c record;
  art text;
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
  if era or sara then perform pg_advisory_xact_lock(740001); end if;

  if era then
    perform public.rimetti(old.lotti);
    -- ordini chiusi quando la parte senza lotto non era ancora registrata in lotti
    update public.ingredienti i set scorta = i.scorta + r.q
      from (select s.key, s.value::numeric - coalesce((select sum((e->>'qta')::numeric)
              from jsonb_array_elements(coalesce(old.lotti, '[]')) e where e->>'ing' = s.key), 0) as q
            from jsonb_each_text(coalesce(old.scarico, '{}')) s) r
      where i.id = r.key and r.q > 0.000001;
  end if;
  if tg_op = 'DELETE' then return old; end if;

  new.scarico := null;
  new.lotti := null;
  if sara then
    new.lotti := '[]';
    for x in select e->>'prod' as prod, (e->>'qta')::numeric as qta from jsonb_array_elements(new.righe) with ordinality t(e, n) order by n loop
      select id into art from public.ingredienti where prodotto = x.prod;
      if found then
        new.lotti := new.lotti || public.consuma(art, x.qta, new.data, 0);
      else
        for c in select e->>'ing' as ing, (e->>'qta')::numeric / p.resa as qta
          from public.prodotti p, jsonb_array_elements(p.ingredienti) with ordinality t(e, n) where p.id = x.prod order by n loop
          new.lotti := new.lotti || public.consuma(c.ing, c.qta * x.qta, null, 1);
        end loop;
      end if;
    end loop;
    select coalesce(jsonb_object_agg(t.ing, t.q), '{}') into new.scarico
      from (select e->>'ing' as ing, sum((e->>'qta')::numeric) as q from jsonb_array_elements(new.lotti) e group by 1) t;
  end if;
  return new;
end $$;

drop trigger if exists ordini_scorte on public.ordini;
create trigger ordini_scorte before insert or update or delete on public.ordini
  for each row execute function public.allinea_scorte();

-- Sostituita da lotti e preleva().
drop function if exists public.movimento(text, numeric);
drop function if exists public.consumo(jsonb);

-- ---------- permessi ----------
alter table public.staff enable row level security;
alter table public.ingredienti enable row level security;
alter table public.prodotti enable row level security;
alter table public.ordini enable row level security;
alter table public.lotti enable row level security;

revoke all on public.staff, public.ingredienti, public.prodotti, public.ordini, public.lotti from anon, authenticated;
grant select, insert, update, delete on public.ingredienti, public.prodotti, public.ordini, public.lotti to authenticated;
grant all on public.staff, public.ingredienti, public.prodotti, public.ordini, public.lotti to service_role;

revoke execute on function public.is_staff(), public.allinea_scorte(), public.lotti_giacenza(), public.prendi(text, numeric, date, boolean), public.preleva(text, numeric), public.scarica_lotto(text, numeric),
  public.consuma(text, numeric, date, int), public.produci(text, text, text, numeric, text, date, boolean), public.rimetti(jsonb), public.annulla_produzione(text) from public, anon;
grant execute on function public.is_staff(), public.prendi(text, numeric, date, boolean), public.preleva(text, numeric), public.scarica_lotto(text, numeric),
  public.consuma(text, numeric, date, int), public.produci(text, text, text, numeric, text, date, boolean), public.rimetti(jsonb), public.annulla_produzione(text) to authenticated, service_role;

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
