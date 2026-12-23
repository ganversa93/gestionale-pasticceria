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
  scadenza date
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

-- Le scorte scendono quando un ordine diventa pronto e risalgono se torna indietro o viene eliminato.
-- Sugli ordini usare insert e update, mai upsert: un upsert farebbe scattare anche il ramo insert.
create or replace function public.allinea_scorte() returns trigger
language plpgsql set search_path = '' as $$
declare
  era boolean := false;
  sara boolean := false;
begin
  if tg_op <> 'INSERT' then era := old.stato in ('pronto','ritirato'); end if;
  if tg_op <> 'DELETE' then sara := new.stato in ('pronto','ritirato'); end if;

  if tg_op = 'INSERT' then
    new.scarico := null;
  elsif tg_op = 'UPDATE' then
    new.scarico := old.scarico;
    if era = sara and new.righe = old.righe then return new; end if;
  end if;

  if era and old.scarico is not null then
    update public.ingredienti i set scorta = i.scorta + s.value::numeric
      from jsonb_each_text(old.scarico) s where i.id = s.key;
  end if;
  if tg_op = 'DELETE' then return old; end if;

  new.scarico := null;
  if sara then
    new.scarico := public.consumo(new.righe);
    update public.ingredienti i set scorta = i.scorta - s.value::numeric
      from jsonb_each_text(new.scarico) s where i.id = s.key;
  end if;
  return new;
end $$;

drop trigger if exists ordini_scorte on public.ordini;
create trigger ordini_scorte before insert or update or delete on public.ordini
  for each row execute function public.allinea_scorte();

-- Carico e scarico a mano, senza sovrascrivere modifiche fatte da un altro dispositivo.
create or replace function public.movimento(ingrediente text, quantita numeric) returns numeric
language sql set search_path = '' as
$$ update public.ingredienti set scorta = scorta + quantita where id = ingrediente returning scorta $$;

-- ---------- permessi ----------
alter table public.staff enable row level security;
alter table public.ingredienti enable row level security;
alter table public.prodotti enable row level security;
alter table public.ordini enable row level security;

revoke all on public.staff, public.ingredienti, public.prodotti, public.ordini from anon, authenticated;
grant select, insert, update, delete on public.ingredienti, public.prodotti, public.ordini to authenticated;
grant all on public.staff, public.ingredienti, public.prodotti, public.ordini to service_role;

revoke execute on function public.is_staff(), public.consumo(jsonb), public.allinea_scorte(), public.movimento(text, numeric) from public, anon;
grant execute on function public.is_staff(), public.consumo(jsonb), public.movimento(text, numeric) to authenticated, service_role;

drop policy if exists "solo staff" on public.ingredienti;
create policy "solo staff" on public.ingredienti for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));
drop policy if exists "solo staff" on public.prodotti;
create policy "solo staff" on public.prodotti for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));
drop policy if exists "solo staff" on public.ordini;
create policy "solo staff" on public.ordini for all to authenticated
  using ((select public.is_staff())) with check ((select public.is_staff()));

-- ---------- primi utenti autorizzati ----------
-- Solo la prima volta (staff vuota) autorizza gli utenti già creati. Per aggiungerne altri in seguito:
--   insert into public.staff select id from auth.users where email = 'nome@esempio.it';
insert into public.staff (user_id)
  select id from auth.users where not exists (select 1 from public.staff);

-- Risultato: devono comparire solo le email di chi può entrare.
select u.email as autorizzati from public.staff s join auth.users u on u.id = s.user_id;
