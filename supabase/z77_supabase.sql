-- Z77 Taller · entorno de pruebas en Supabase
-- Pega TODO este texto en SQL Editor y pulsa Run. Se puede volver a ejecutar sin romper nada.

-- 1. Tablas
create table if not exists public.docs(
  col text not null,
  id text not null,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now(),
  primary key (col,id)
);
create index if not exists docs_token on public.docs ((data->>'token')) where col='citas';
create index if not exists docs_fecha on public.docs ((data->>'fecha')) where col in ('citas','retenciones');

create table if not exists public.staff(
  email text primary key,
  rol text not null default 'empleado' check (rol in ('admin','empleado')),
  creado timestamptz not null default now()
);
alter table public.docs enable row level security;
alter table public.staff enable row level security;
revoke all on public.docs, public.staff from anon;
grant select, insert, update, delete on public.docs, public.staff to authenticated;

-- 2. Quién es del equipo
create or replace function public.mi_email() returns text language sql stable
as $$ select lower(coalesce(auth.jwt()->>'email','')) $$;
create or replace function public.es_staff() returns boolean language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.staff where email=public.mi_email()) $$;
create or replace function public.es_admin() returns boolean language sql stable security definer set search_path=public
as $$ select exists(select 1 from public.staff where email=public.mi_email() and rol='admin') $$;
-- La primera cuenta que entra se queda como administrador
create or replace function public.entrar() returns text language plpgsql security definer set search_path=public
as $$
begin
  if auth.uid() is null or public.mi_email()='' then return null; end if;
  perform pg_advisory_xact_lock(7707);
  if not exists(select 1 from public.staff) then
    insert into public.staff(email,rol) values(public.mi_email(),'admin');
  end if;
  return (select rol from public.staff where email=public.mi_email());
end $$;

-- 3. Permisos (RLS): solo el equipo ve y cambia datos; los costes, solo administración
drop policy if exists docs_ver on public.docs;
drop policy if exists docs_crear on public.docs;
drop policy if exists docs_cambiar on public.docs;
drop policy if exists docs_borrar on public.docs;
create policy docs_ver on public.docs for select to authenticated using (public.es_staff() and (col<>'costes' or public.es_admin()));
create policy docs_crear on public.docs for insert to authenticated with check (public.es_staff() and (col<>'costes' or public.es_admin()));
create policy docs_cambiar on public.docs for update to authenticated using (public.es_staff() and (col<>'costes' or public.es_admin())) with check (public.es_staff() and (col<>'costes' or public.es_admin()));
create policy docs_borrar on public.docs for delete to authenticated using (public.es_staff() and (col<>'costes' or public.es_admin()));
drop policy if exists staff_ver on public.staff;
drop policy if exists staff_admin on public.staff;
create policy staff_ver on public.staff for select to authenticated using (public.es_staff());
create policy staff_admin on public.staff for all to authenticated using (public.es_admin()) with check (public.es_admin());

-- 4. Cambios en directo entre dispositivos
do $$ begin
  if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='docs') then
    alter publication supabase_realtime add table public.docs;
  end if;
end $$;

-- 5. Fotos de las tasaciones (nombres al azar; solo el equipo sube o borra)
insert into storage.buckets(id,name,public) values('fotos','fotos',true) on conflict (id) do nothing;
drop policy if exists z77_fotos_subir on storage.objects;
drop policy if exists z77_fotos_borrar on storage.objects;
create policy z77_fotos_subir on storage.objects for insert to authenticated with check (bucket_id='fotos' and public.es_staff());
create policy z77_fotos_borrar on storage.objects for delete to authenticated using (bucket_id='fotos' and public.es_staff());

-- 6. Ayudas internas
create or replace function public.z_cfg(k text) returns jsonb language sql stable security definer set search_path=public
as $$ select data from public.docs where col='config' and id=k $$;
create or replace function public.z_hoy() returns date language sql stable as $$ select (now() at time zone 'Europe/Madrid')::date $$;
create or replace function public.z_iso() returns text language sql stable as $$ select to_char(now() at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') $$;
create or replace function public.z_ms() returns bigint language sql stable as $$ select (extract(epoch from now())*1000)::bigint $$;
create or replace function public.z_min(h text) returns int language sql immutable
as $$ select case when h ~ '^\d{1,2}:\d{2}$' then split_part(h,':',1)::int*60+split_part(h,':',2)::int else null end $$;
create or replace function public.z_txt(v text, n int) returns text language sql immutable as $$ select left(btrim(coalesce(v,'')),n) $$;
create or replace function public.z_num(v jsonb) returns numeric language sql immutable
as $$ select case when jsonb_typeof(v)='number' then v::text::numeric when jsonb_typeof(v)='string' and v#>>'{}' ~ '^-?\d+(\.\d+)?$' then (v#>>'{}')::numeric else 0 end $$;

-- ¿Cabe una cita online de m minutos (mec minutos de mecánico) a la hora h del día f?
create or replace function public.z_cabe(f date, h text, m int, mec int, hold text) returns boolean
language plpgsql volatile security definer set search_path=public as $$
declare onl jsonb:=coalesce(z_cfg('online'),'{}'); tal jsonb:=coalesce(z_cfg('taller'),'{}');
  t int:=z_min(h); margen int:=coalesce(z_num(onl->'margen'),0)::int; elev int; ent int; capmin numeric; capsim int; usado numeric; maxrec int; x int; ra int; rc int; cierra int; n int;
  ia int[]; ib int[]; im numeric[];
begin
  if t is null or f < z_hoy() or extract(dow from f)=0 then return false; end if;
  if position(f::text in coalesce(onl->>'festivos','2026-12-25, 2027-01-01, 2027-01-06'))>0 then return false; end if;
  ra:=coalesce(z_min(tal->>'recD'),480); rc:=coalesce(z_min(tal->>'recH'),1080); cierra:=coalesce(z_min(tal->>'cierra'),960);
  if t<ra or t>=rc or t+m>cierra+margen then return false; end if;
  select count(*), coalesce(sum(case when extract(dow from f)=6 then z_num(data->'horasSab') else z_num(data->'horasDia') end),0)*60
    into ent, capmin
    from docs mm where col='mecanicos' and coalesce(data->>'activo','true')<>'false' and coalesce(data->>'rol','mecanico')='mecanico'
      and (case when extract(dow from f)=6 then z_num(data->'horasSab') else z_num(data->'horasDia') end)>0
      and not exists(select 1 from docs v where v.col='vacaciones' and v.data->>'mec'=mm.id and coalesce(v.data->>'estado','aprobada')='aprobada' and f between (v.data->>'desde')::date and (v.data->>'hasta')::date);
  elev:=nullif(z_num(onl->'elev'),0)::int; capsim:=least(ent, coalesce(elev,2)); if coalesce(capsim,0)<1 then return false; end if;
  with iv as (
    select z_min(data->>'hora') qa, z_min(data->>'hora')+(case when z_num(data->'min')>0 then z_num(data->'min') else greatest(30,z_num(data->'horas')*60) end)::int+margen qb,
      case when z_num(data->'mecMin')>0 then z_num(data->'mecMin') else z_num(data->'horas')*60 end qm
      from docs where col='citas' and data->>'fecha'=f::text and coalesce(data->>'hora','')<>'' and data->>'estado' in ('pendiente','confirmada','taller')
    union all
    select z_min(data->>'hora'), z_min(data->>'hora')+greatest(30,z_num(data->'min'))::int+margen, z_num(data->'mec')
      from docs where col='retenciones' and data->>'fecha'=f::text and z_num(data->'exp')>z_ms() and id<>coalesce(hold,''))
  select array_agg(iv.qa), array_agg(iv.qb), array_agg(iv.qm) into ia, ib, im from iv;
  usado:=coalesce((select sum(v) from unnest(im) v),0); if usado+mec>capmin then return false; end if;
  maxrec:=coalesce(nullif(z_num(tal->'maxRecep'),0),2)::int;
  if (select count(*) from unnest(ia) v where v=t)>=maxrec then return false; end if;
  n:=coalesce(array_length(ia,1),0);
  x:=t; while x < t+greatest(30,m)+margen loop
    if (select count(*) from generate_subscripts(ia,1) k where ia[k]<=x and x<ib[k])>=capsim then return false; end if; x:=x+5; end loop;
  return true;
end $$;

-- 7. Funciones públicas (las usa la página del cliente sin cuenta)
-- Estado de una moto por su enlace: solo esa moto y sin datos internos
create or replace function public.cliente_moto(t text) returns jsonb language plpgsql stable security definer set search_path=public as $$
declare c record; d jsonb;
begin
  if t is null or length(t)<20 then return null; end if;
  select * into c from docs where col='citas' and data->>'token'=t limit 1;
  if not found or coalesce(c.data->>'estado','') not in ('taller','terminada','entregada') then return null; end if;
  d:=c.data;
  return jsonb_build_object('moto',d->>'moto','estado',d->>'estado','fase',d->>'fase','llegada',d->>'llegada','ops',case when jsonb_typeof(d->'ops')='array' then d->'ops' else '[]'::jsonb end,'trabajo',d->>'trabajo',
    'hist',(select coalesce(jsonb_agg(jsonb_build_object('f',h->>'f','h',h->>'h')),'[]') from jsonb_array_elements(case when jsonb_typeof(d->'hist')='array' then d->'hist' else '[]'::jsonb end) h where h->>'f' in ('recibida','espTaller','piezas','lavado','lista')),
    'piezasDesde',d->>'piezasDesde','recogida',d->'recogida',
    'oferta',case when jsonb_typeof(d->'oferta')='object' and d->'oferta'->>'estado' in ('aprobada','enviada','interesado','reparar') then d->'oferta' else null end,
    'cfg',jsonb_build_object('taller',z_cfg('taller'),'operaciones',z_cfg('operaciones'),'online',jsonb_build_object('festivos',z_cfg('online')->'festivos')));
end $$;

create or replace function public.cliente_recogida(t text, f text, h text) returns boolean language plpgsql security definer set search_path=public as $$
declare c record; tal jsonb:=coalesce(z_cfg('taller'),'{}'); fd date;
begin
  if t is null or length(t)<20 or f !~ '^\d{4}-\d{2}-\d{2}$' or z_min(h) is null then return false; end if;
  fd:=f::date; if fd<z_hoy() or fd>z_hoy()+10 or extract(dow from fd)=0 then return false; end if;
  if z_min(h)<coalesce(z_min(tal->>'recD'),480) or z_min(h)>=coalesce(z_min(tal->>'recH'),1080) then return false; end if;
  select * into c from docs where col='citas' and data->>'token'=t and data->>'estado'='terminada' limit 1 for update;
  if not found then return false; end if;
  update docs set data=data||jsonb_build_object('recogida',jsonb_build_object('fecha',f,'hora',h,'elegida',z_iso(),'por','cliente'),'prep','{}'::jsonb,
      'hist',(case when jsonb_typeof(data->'hist')='array' then data->'hist' else '[]'::jsonb end)||jsonb_build_array(jsonb_build_object('f','recogida','h',z_iso(),'txt',to_char(fd,'DD/MM')||' '||h,'por','Cliente'))), updated_at=now()
    where col='citas' and id=c.id;
  return true;
end $$;

create or replace function public.cliente_oferta(t text, r text) returns boolean language plpgsql security definer set search_path=public as $$
declare c record; o jsonb; ta jsonb;
begin
  if t is null or length(t)<20 or r not in ('interesado','reparar') then return false; end if;
  select * into c from docs where col='citas' and data->>'token'=t limit 1 for update;
  if not found then return false; end if;
  o:=c.data->'oferta'; if o is null or jsonb_typeof(o)<>'object' or coalesce(o->>'estado','') not in ('aprobada','enviada') then return false; end if;
  update docs set data=jsonb_set(data,'{oferta}',o||jsonb_build_object('estado',r,'resp',z_iso())), updated_at=now() where col='citas' and id=c.id;
  update docs set data=data||jsonb_build_object('estado',r,'resp',z_iso()), updated_at=now() where col='tasaciones' and id=c.id returning data into ta;
  if r='interesado' then
    insert into docs(col,id,data) values('leads','rc_'||c.id,jsonb_build_object('nombre',c.data->>'cliente','tel',c.data->>'tel','email',coalesce(c.data->>'email',''),
      'interes',case when o ? 'nueva' then 'Moto nueva' else 'Moto de ocasión' end,
      'moto',concat_ws(' / ',o->'nueva'->>'modelo',o->'vo'->>'modelo'),'origen','Reparar o cambiar','estado','nuevo','proxima',z_hoy()::text,'creado',z_iso(),'rc',c.id,
      'notas',jsonb_build_array(jsonb_build_object('f',z_hoy()::text,'por','Cliente','t',
        'Quiere ver la oferta. Su moto: '||coalesce(c.data->>'moto','')||coalesce(' de '||(ta->>'anio'),'')||coalesce(', '||(ta->>'km')||' km','')||
        '. Presupuesto de taller '||coalesce(o->>'rep','?')||' €. Tasación ofrecida '||coalesce(o->>'tas','?')||' €.'||
        coalesce(' Nueva: '||(o->'nueva'->>'modelo')||', '||(o->'nueva'->>'cuota')||' €/mes, '||(o->'nueva'->>'meses')||' meses.','')||
        coalesce(' Ocasión: '||(o->'vo'->>'modelo')||', '||(o->'vo'->>'cuota')||' €/mes, '||(o->'vo'->>'meses')||' meses.','')))))
    on conflict (col,id) do nothing;
  end if;
  return true;
end $$;

-- Datos para pedir cita: catálogo, reglas y ocupación SIN nombres ni matrículas
create or replace function public.cita_datos(desde text, hasta text) returns jsonb language plpgsql stable security definer set search_path=public as $$
declare d1 date; d2 date;
begin
  if desde !~ '^\d{4}-\d{2}-\d{2}$' or hasta !~ '^\d{4}-\d{2}-\d{2}$' then return null; end if;
  d1:=greatest(desde::date,z_hoy()); d2:=least(hasta::date,z_hoy()+60);
  return jsonb_build_object('cfg',jsonb_build_object('operaciones',z_cfg('operaciones'),'online',z_cfg('online'),'taller',z_cfg('taller')),
    'mecs',(select coalesce(jsonb_agg(jsonb_build_object('k',left(md5(id),10),'horasDia',z_num(data->'horasDia'),'horasSab',z_num(data->'horasSab'))),'[]') from docs where col='mecanicos' and coalesce(data->>'activo','true')<>'false' and coalesce(data->>'rol','mecanico')='mecanico'),
    'aus',(select coalesce(jsonb_agg(jsonb_build_object('mec',left(md5(data->>'mec'),10),'desde',data->>'desde','hasta',data->>'hasta')),'[]') from docs where col='vacaciones' and coalesce(data->>'estado','aprobada')='aprobada' and data->>'hasta'>=d1::text and data->>'desde'<=d2::text),
    'ocup',(select coalesce(jsonb_agg(jsonb_build_object('fecha',data->>'fecha','hora',data->>'hora','min',z_num(data->'min'),'mecMin',z_num(data->'mecMin'),'horas',z_num(data->'horas'))),'[]') from docs where col='citas' and data->>'fecha' between d1::text and d2::text and coalesce(data->>'hora','')<>'' and data->>'estado' in ('pendiente','confirmada','taller')),
    'ret',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'fecha',data->>'fecha','hora',data->>'hora','min',z_num(data->'min'),'mec',z_num(data->'mec'),'exp',z_num(data->'exp'))),'[]') from docs where col='retenciones' and data->>'fecha' between d1::text and d2::text and z_num(data->'exp')>z_ms()));
end $$;

create or replace function public.cita_retener(p jsonb) returns text language plpgsql security definer set search_path=public as $$
declare i text:='r'||left(md5(random()::text||clock_timestamp()::text),12); mins int:=coalesce(nullif(z_num(z_cfg('online')->'reten'),0),10)::int;
begin
  delete from docs where col='retenciones' and z_num(data->'exp')<z_ms()-3600000;
  if coalesce(p->>'fecha','') !~ '^\d{4}-\d{2}-\d{2}$' or z_min(p->>'hora') is null then return null; end if;
  if (p->>'fecha')::date<z_hoy() or (p->>'fecha')::date>z_hoy()+60 then return null; end if;
  insert into docs(col,id,data) values('retenciones',i,jsonb_build_object('fecha',p->>'fecha','hora',p->>'hora','min',least(greatest(z_num(p->'min'),15),600),'mec',least(greatest(z_num(p->'mec'),0),600),'exp',z_ms()+mins*60000));
  return i;
end $$;

create or replace function public.cita_soltar(rid text) returns void language sql security definer set search_path=public
as $$ delete from docs where col='retenciones' and id=rid $$;

create or replace function public.cita_pedir(p jsonb, hold text) returns jsonb language plpgsql security definer set search_path=public as $$
declare f text:=p->>'fecha'; h text:=p->>'hora'; m int:=least(greatest(z_num(p->'min'),15),600)::int; mec int:=least(greatest(z_num(p->'mecMin'),0),600)::int; cod text; i text;
begin
  if coalesce(f,'') !~ '^\d{4}-\d{2}-\d{2}$' or z_min(h) is null or z_txt(p->>'cliente',80)='' or z_txt(p->>'tel',30)='' then return jsonb_build_object('ok',false,'error','datos'); end if;
  if coalesce(p->>'privacidad','')='' then return jsonb_build_object('ok',false,'error','privacidad'); end if;
  perform pg_advisory_xact_lock(hashtext('z77cita'||f));
  if not z_cabe(f::date,h,m,mec,hold) then return jsonb_build_object('ok',false,'error','ocupada'); end if;
  cod:='Z77-'||upper(left(md5(random()::text),4)); i:='o'||left(md5(random()::text||clock_timestamp()::text),12);
  insert into docs(col,id,data) values('citas',i,jsonb_build_object('estado','pendiente','origen','Online','creada',z_iso(),'fecha',f,'hora',h,'min',m,'mecMin',mec,'horas',round(mec/60.0,2),
    'ops',case when jsonb_typeof(p->'ops')='array' then p->'ops' else '[]'::jsonb end,'trabajo',z_txt(p->>'trabajo',400),'cliente',z_txt(p->>'cliente',80),'tel',z_txt(p->>'tel',30),'email',z_txt(p->>'email',120),
    'moto',z_txt(p->>'moto',80),'matricula',upper(z_txt(p->>'matricula',15)),'avisos',coalesce((p->>'avisos')::boolean,false),'codigo',cod,
    'criba',coalesce((p->>'criba')::boolean,false),'privacidad',z_iso(),'pref','Pidió online el '||f||' a las '||h,'entregaAuto',true));
  delete from docs where col='retenciones' and id=coalesce(hold,'');
  return jsonb_build_object('ok',true,'codigo',cod);
end $$;

create or replace function public.cita_llamar(p jsonb) returns boolean language plpgsql security definer set search_path=public as $$
begin
  if z_txt(p->>'nombre',80)='' or z_txt(p->>'tel',30)='' then return false; end if;
  insert into docs(col,id,data) values('contactos','w'||left(md5(random()::text||clock_timestamp()::text),12),
    jsonb_build_object('canal','Online','nombre',z_txt(p->>'nombre',80),'tel',z_txt(p->>'tel',30),'motivo',z_txt(p->>'motivo',400),'recibido',z_iso(),'privacidad',z_iso()));
  return true;
end $$;

-- 8. Quién puede llamar a cada función
revoke execute on all functions in schema public from public, anon;
grant execute on function public.cliente_moto(text), public.cliente_recogida(text,text,text), public.cliente_oferta(text,text),
  public.cita_datos(text,text), public.cita_retener(jsonb), public.cita_soltar(text), public.cita_pedir(jsonb,text), public.cita_llamar(jsonb) to anon, authenticated;
grant execute on function public.entrar(), public.es_staff(), public.es_admin(), public.mi_email() to authenticated;

select 'Listo: Z77 Taller preparado' as resultado;
