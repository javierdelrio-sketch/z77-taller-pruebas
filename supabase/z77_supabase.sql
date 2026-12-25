-- SOC · Sistema de Operaciones y Clientes (Z77) · entorno de pruebas en Supabase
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
create policy docs_cambiar on public.docs for update to authenticated using (public.es_staff() and (col not in ('costes','fotosrec') or public.es_admin())) with check (public.es_staff() and (col not in ('costes','fotosrec') or public.es_admin()));
create policy docs_borrar on public.docs for delete to authenticated using (public.es_staff() and (col not in ('costes','fotosrec','articulos') or public.es_admin()));
-- Recambios: solo administración ajusta stock (ajuste/merma), archiva o recupera artículos (los borra la regla de arriba)
-- Guardar solo los campos que cambian (dos aparatos a la vez no se pisan). Usa los permisos normales (RLS).
create or replace function public.doc_merge(p_col text,p_id text,p_set jsonb,p_unset jsonb,p_base jsonb,p_add jsonb default '{}'::jsonb) returns jsonb language plpgsql security invoker set search_path=public as $$
declare d jsonb; conf jsonb; k text; v jsonb;
begin
  select data into d from docs where col=p_col and id=p_id for update;
  if not found then
    d:=coalesce(p_set,'{}'::jsonb);
    for k,v in select * from jsonb_each(coalesce(p_add,'{}'::jsonb)) loop d:=d||jsonb_build_object(k,v); end loop;
    insert into docs(col,id,data,updated_at) values(p_col,p_id,d,now());
    return jsonb_build_object('data',d,'conf','[]'::jsonb);
  end if;
  select coalesce(jsonb_agg(key),'[]'::jsonb) into conf from jsonb_each(coalesce(p_base,'{}'::jsonb)) where coalesce(d->key,'null'::jsonb) is distinct from value;
  d:=(d||coalesce(p_set,'{}'::jsonb))-array(select jsonb_array_elements_text(coalesce(p_unset,'[]'::jsonb)));
  for k,v in select * from jsonb_each(coalesce(p_add,'{}'::jsonb)) loop
    d:=d||jsonb_build_object(k,(case when jsonb_typeof(d->k)='array' then d->k else '[]'::jsonb end)||(case when jsonb_typeof(v)='array' then v else jsonb_build_array(v) end));
  end loop;
  update docs set data=d,updated_at=now() where col=p_col and id=p_id;
  return jsonb_build_object('data',d,'conf',conf);
end $$;
grant execute on function public.doc_merge(text,text,jsonb,jsonb,jsonb,jsonb) to authenticated;

create or replace function public.z_guarda_rec() returns trigger language plpgsql security definer set search_path=public as $$
begin
  if auth.uid() is null or public.es_admin() then return new; end if;
  if new.col='movimientos' and coalesce(new.data->>'tipo','') in ('ajuste','merma') then raise exception 'Solo administración puede ajustar el stock'; end if;
  if tg_op='UPDATE' and new.col='articulos' and coalesce(old.data->>'activo','true') is distinct from coalesce(new.data->>'activo','true') then raise exception 'Solo administración puede archivar artículos'; end if;
  return new;
end $$;
drop trigger if exists z_guarda_rec on public.docs;
create trigger z_guarda_rec before insert or update on public.docs for each row execute function public.z_guarda_rec();
-- Fotos de recepción y de ampliaciones: el equipo las sube; solo administración las cambia o borra (sirven de prueba)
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
create policy z77_fotos_borrar on storage.objects for delete to authenticated using (bucket_id='fotos' and public.es_admin());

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

-- Catálogo de operaciones (el guardado en Plantilla o, si no hay, el de serie)
create or replace function public.z_ops() returns jsonb language plpgsql stable security definer set search_path=public as $$
declare it jsonb:=z_cfg('operaciones')->'items';
begin
  if jsonb_typeof(it)='array' and jsonb_array_length(it)>0 then
    if not exists(select 1 from jsonb_array_elements(it) x where x->>'id'='siniestro') then it:=it||'[{"id":"siniestro","nombre":"Reparación de siniestro (golpe o caída)","min":120,"mec":120,"modo":"criba"}]'::jsonb; end if;
    return it; end if;
  return '[{"id":"aceite","nombre":"Cambio de aceite y filtro","min":45,"mec":45,"modo":"online"},{"id":"revmenor","nombre":"Revisión menor / anual","min":90,"mec":90,"modo":"online"},{"id":"revmayor","nombre":"Revisión mayor","min":180,"mec":180,"modo":"online"},{"id":"neudel","nombre":"Neumático delantero","min":45,"mec":45,"modo":"online"},{"id":"neutras","nombre":"Neumático trasero","min":60,"mec":60,"modo":"online"},{"id":"neuambos","nombre":"Neumáticos delantero y trasero","min":90,"mec":90,"modo":"online"},{"id":"pastillas","nombre":"Pastillas de freno (un eje)","min":45,"mec":45,"modo":"online"},{"id":"liqfreno","nombre":"Líquido de frenos","min":60,"mec":60,"modo":"online"},{"id":"arrastre","nombre":"Kit de arrastre o cadena","min":90,"mec":90,"modo":"online"},{"id":"bateria","nombre":"Batería (sustitución)","min":30,"mec":30,"modo":"online"},{"id":"diagnosis","nombre":"Diagnosis o avería","min":120,"mec":120,"modo":"criba"},{"id":"siniestro","nombre":"Reparación de siniestro (golpe o caída)","min":120,"mec":120,"modo":"criba"},{"id":"preitv","nombre":"Pre-ITV","min":45,"mec":45,"modo":"online"},{"id":"accesorios","nombre":"Accesorios o montajes","min":60,"mec":60,"modo":"llamar"},{"id":"otra","nombre":"Otra cosa o no lo sé","min":60,"mec":60,"modo":"llamar"}]'::jsonb;
end $$;

-- Ficha de una cita con varias operaciones: suma de tiempos menos el solape; diagnosis sola y mínimo 120 min. null = no vale.
create or replace function public.z_ficha(ids jsonb) returns jsonb language plpgsql stable security definer set search_path=public as $$
declare onl jsonb:=coalesce(z_cfg('online'),'{}'); cat jsonb:=z_ops(); o jsonb; idx text; m numeric:=0; k numeric:=0; mm numeric; kk numeric;
  n int:=0; criba boolean:=false; hayA boolean:=false; nb int:=0; sol numeric; sa text[]; sb text[]; vistos text[]:='{}'; nombres text[]:='{}';
begin
  if jsonb_typeof(ids)<>'array' or jsonb_array_length(ids) not between 1 and 8 then return null; end if;
  sa:=case when jsonb_typeof(onl->'solA')='array' then array(select jsonb_array_elements_text(onl->'solA')) else '{aceite,revmenor,revmayor}' end;
  sb:=case when jsonb_typeof(onl->'solB')='array' then array(select jsonb_array_elements_text(onl->'solB')) else '{neudel,neutras,neuambos,pastillas}' end;
  sol:=coalesce(case when onl ? 'solMin' then z_num(onl->'solMin') end,15);
  for idx in select jsonb_array_elements_text(ids) loop
    if idx = any(vistos) then continue; end if; vistos:=vistos||idx;
    select x into o from jsonb_array_elements(cat) x where x->>'id'=idx limit 1;
    if o is null or coalesce(o->>'activa','true')='false' or coalesce(o->>'modo','online') not in ('online','criba') then return null; end if;
    mm:=case when z_num(o->'min')>0 then z_num(o->'min') when z_num(o->'horas')>0 then z_num(o->'horas')*60 else 60 end;
    kk:=case when o ? 'mec' and z_num(o->'mec')>0 then z_num(o->'mec') else mm end;
    if o->>'modo'='criba' then criba:=true; mm:=greatest(mm,120); kk:=greatest(kk,120); end if;
    m:=m+mm; k:=k+kk; n:=n+1; nombres:=nombres||(o->>'nombre');
    if idx = any(sa) then hayA:=true; elsif idx = any(sb) then nb:=nb+1; end if;
  end loop;
  if criba and n>1 then return null; end if;
  if hayA then m:=m-nb*sol; k:=k-nb*sol; end if;
  return jsonb_build_object('min',greatest(30,m)::int,'mec',greatest(15,k)::int,'criba',criba,'ids',to_jsonb(vistos),'nombre',array_to_string(nombres,' + '));
end $$;

-- ¿Cabe una entrega a la hora h del día f con mec minutos de carga prevista?
-- La cita es la hora a la que el cliente deja la moto en recepción y una previsión de carga: no bloquea un mecánico ni un elevador a esa hora.
create or replace function public.z_cabe(f date, h text, m int, mec int, hold text) returns boolean
language plpgsql volatile security definer set search_path=public as $$
declare onl jsonb:=coalesce(z_cfg('online'),'{}'); tal jsonb:=coalesce(z_cfg('taller'),'{}');
  t int:=z_min(h); capmin numeric; usado numeric; maxrec int; ra int; rc int; ahora int;
begin
  if t is null or f < z_hoy() or extract(dow from f)=0 then return false; end if;
  if position(f::text in coalesce(onl->>'festivos','2026-12-25, 2027-01-01, 2027-01-06'))>0 then return false; end if;
  ra:=coalesce(z_min(tal->>'recD'),480); rc:=coalesce(z_min(tal->>'recH'),1080);
  if t<ra or t>=rc then return false; end if;
  if f=z_hoy() then ahora:=extract(hour from now() at time zone 'Europe/Madrid')*60+extract(minute from now() at time zone 'Europe/Madrid'); if t<=ahora then return false; end if; end if;
  select coalesce(sum(case when extract(dow from f)=6 then z_num(data->'horasSab') else z_num(data->'horasDia') end),0)*60
    into capmin
    from docs mm where col='mecanicos' and coalesce(data->>'activo','true')<>'false' and coalesce(data->>'rol','mecanico')='mecanico'
      and (case when extract(dow from f)=6 then z_num(data->'horasSab') else z_num(data->'horasDia') end)>0
      and not exists(select 1 from docs v where v.col='vacaciones' and v.data->>'mec'=mm.id and coalesce(v.data->>'estado','aprobada')='aprobada' and f between (v.data->>'desde')::date and (v.data->>'hasta')::date);
  if coalesce(capmin,0)<=0 then return false; end if;
  select coalesce(sum(case when z_num(data->'mecMin')>0 then z_num(data->'mecMin') else z_num(data->'horas')*60 end),0) into usado
    from docs where col='citas' and data->>'fecha'=f::text and coalesce(data->>'hora','')<>'' and data->>'estado' in ('pendiente','confirmada','taller');
  usado:=usado+coalesce((select sum(z_num(data->'mec')) from docs where col='retenciones' and data->>'fecha'=f::text and z_num(data->'exp')>z_ms() and id<>coalesce(hold,'')),0);
  if usado+mec>capmin then return false; end if;
  maxrec:=coalesce(nullif(z_num(tal->'maxRecep'),0),2)::int;
  if (select count(*) from docs where col='citas' and data->>'fecha'=f::text and z_min(data->>'hora')=t and data->>'estado' in ('pendiente','confirmada','taller'))
   + (select count(*) from docs where col='retenciones' and data->>'fecha'=f::text and z_min(data->>'hora')=t and z_num(data->'exp')>z_ms() and id<>coalesce(hold,'')) >= maxrec then return false; end if;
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
    'hist',(select coalesce(jsonb_agg(jsonb_build_object('f',h->>'f','h',h->>'h')),'[]') from jsonb_array_elements(case when jsonb_typeof(d->'hist')='array' then d->'hist' else '[]'::jsonb end) h where h->>'f' in ('recibida','espTaller','reparacion','piezas','lavado','lista')),
    'piezasDesde',d->>'piezasDesde','recogida',d->'recogida',
    'amps',(select coalesce(jsonb_agg(jsonb_build_object('i',k-1,'desc',a->>'desc','importe',z_num(a->'importe'),'horas',z_num(a->'horas'),'estado',a->>'estado','enviada',a->>'enviada','resp',a->>'resp','fotosCli',coalesce((a->>'fotosCli')::boolean,true),'fotos',case when coalesce((a->>'fotosCli')::boolean,true) and jsonb_typeof(a->'fotos')='array' then a->'fotos' else '[]'::jsonb end) order by k),'[]')
      from jsonb_array_elements(case when jsonb_typeof(d->'ampliaciones')='array' then d->'ampliaciones' else '[]'::jsonb end) with ordinality x(a,k)
      where coalesce(a->>'enviada','')<>'' and a->>'estado' in ('pendiente','aprobada','rechazada')),
    'oferta',case when jsonb_typeof(d->'oferta')='object' and d->'oferta'->>'estado' in ('enviada','interesado','reparar') then d->'oferta' else null end,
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
  o:=c.data->'oferta'; if o is null or jsonb_typeof(o)<>'object' or coalesce(o->>'estado','')<>'enviada' then return false; end if;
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

-- El cliente aprueba o rechaza desde su enlace una ampliación que el asesor ya le ha enviado
create or replace function public.cliente_amp(t text, i int, r text) returns boolean language plpgsql security definer set search_path=public as $$
declare c record; am jsonb; x jsonb; n jsonb;
begin
  if t is null or length(t)<20 or i is null or i<0 or r not in ('aprobada','rechazada') then return false; end if;
  select * into c from docs where col='citas' and data->>'token'=t and data->>'estado' in ('taller','terminada') limit 1 for update;
  if not found then return false; end if;
  am:=case when jsonb_typeof(c.data->'ampliaciones')='array' then c.data->'ampliaciones' else '[]'::jsonb end;
  x:=am->i; if x is null or x->>'estado'<>'pendiente' or coalesce(x->>'enviada','')='' then return false; end if;
  x:=x||jsonb_build_object('estado',r,'resp',z_iso(),'respPor','Cliente','canal','Panel del cliente');
  n:=jsonb_set(c.data,array['ampliaciones',i::text],x);
  if r='aprobada' and z_num(x->'horas')>0 then n:=n||jsonb_build_object('horas',z_num(c.data->'horas')+z_num(x->'horas')); end if;
  n:=n||jsonb_build_object('hist',(case when jsonb_typeof(c.data->'hist')='array' then c.data->'hist' else '[]'::jsonb end)||jsonb_build_array(jsonb_build_object('f','aviso','h',z_iso(),'txt','el cliente '||case when r='aprobada' then 'aprueba' else 'rechaza' end||' la ampliación','por','Cliente')));
  update docs set data=n, updated_at=now() where col='citas' and id=c.id;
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
  -- Mismo bloqueo por día que cita_pedir: si la hora ya no cabe, no se retiene (el primero se la queda)
  perform pg_advisory_xact_lock(hashtext('z77cita'||(p->>'fecha')));
  if not z_cabe((p->>'fecha')::date,p->>'hora',least(greatest(z_num(p->'min'),15),600)::int,least(greatest(z_num(p->'mec'),0),600)::int,null) then return null; end if;
  insert into docs(col,id,data) values('retenciones',i,jsonb_build_object('fecha',p->>'fecha','hora',p->>'hora','min',least(greatest(z_num(p->'min'),15),600),'mec',least(greatest(z_num(p->'mec'),0),600),'exp',z_ms()+mins*60000));
  return i;
end $$;

create or replace function public.cita_soltar(rid text) returns void language sql security definer set search_path=public
as $$ delete from docs where col='retenciones' and id=rid $$;

-- Consentimiento comercial (solo WhatsApp): uno por teléfono, con texto, versión, fecha, origen y baja
create or replace function public.z_telk(t text) returns text language sql immutable as $$ select right(regexp_replace(coalesce(t,''),'\D','','g'),9) $$;
create or replace function public.z_cons(tel text, nombre text, origen text, texto text, ver text) returns void language plpgsql security definer set search_path=public as $$
declare k text:=z_telk(tel); o jsonb;
begin
  if length(k)<9 or z_txt(texto,600)='' then return; end if;
  select data into o from docs where col='consentimientos' and id=k;
  o:=coalesce(o,'{}'::jsonb);
  insert into docs(col,id,data) values('consentimientos',k,o||jsonb_build_object('tel',z_txt(tel,30),'nombre',z_txt(nombre,80),'estado','activo','canal','whatsapp','texto',z_txt(texto,600),'version',z_txt(ver,40),'fecha',z_iso(),'origen',origen,'via','formulario',
      'token',coalesce(o->>'token',md5(random()::text||clock_timestamp()::text)||left(md5(k||random()::text),8)),
      'hist',(case when jsonb_typeof(o->'hist')='array' then o->'hist' else '[]'::jsonb end)||jsonb_build_array(jsonb_build_object('f','alta','h',z_iso(),'origen',origen,'via','formulario','version',z_txt(ver,40),'por','Cliente'))))
    on conflict (col,id) do update set data=excluded.data, updated_at=now();
end $$;
-- Baja desde el enlace de un aviso comercial
create or replace function public.cliente_baja(t text) returns boolean language plpgsql security definer set search_path=public as $$
declare c record;
begin
  if t is null or length(t)<20 then return false; end if;
  select * into c from docs where col='consentimientos' and data->>'token'=t limit 1 for update;
  if not found then return false; end if;
  if c.data->>'estado'<>'baja' then
    update docs set data=data||jsonb_build_object('estado','baja','baja',z_iso(),'bajaVia','enlace del aviso','hist',(case when jsonb_typeof(data->'hist')='array' then data->'hist' else '[]'::jsonb end)||jsonb_build_array(jsonb_build_object('f','baja','h',z_iso(),'via','enlace del aviso','por','Cliente'))), updated_at=now()
      where col='consentimientos' and id=c.id;
  end if;
  return true;
end $$;

create or replace function public.cita_pedir(p jsonb, hold text) returns jsonb language plpgsql security definer set search_path=public as $$
declare f text:=p->>'fecha'; h text:=p->>'hora'; fi jsonb:=z_ficha(p->'ops'); m int; mec int; cod text; i text;
begin
  if coalesce(f,'') !~ '^\d{4}-\d{2}-\d{2}$' or z_min(h) is null or z_txt(p->>'cliente',80)='' or z_txt(p->>'tel',30)=''
     or z_txt(p->>'moto',80)='' or z_txt(p->>'matricula',15)='' or length(regexp_replace(coalesce(p->>'tel',''),'\D','','g'))<9
     or length(regexp_replace(coalesce(p->>'matricula',''),'[^A-Za-z0-9]','','g'))<4 then return jsonb_build_object('ok',false,'error','datos'); end if;
  if fi is null then return jsonb_build_object('ok',false,'error','operaciones'); end if;
  m:=(fi->>'min')::int; mec:=(fi->>'mec')::int;
  if coalesce(p->>'privacidad','')='' then return jsonb_build_object('ok',false,'error','privacidad'); end if;
  perform pg_advisory_xact_lock(hashtext('z77cita'||f));
  -- Si la misma solicitud ya entró (reintento tras un corte), se devuelve la que hay: nunca se duplica
  if length(coalesce(p->>'rq',''))>=12 then
    select data->>'codigo' into cod from docs where col='citas' and data->>'rq'=p->>'rq' limit 1;
    if cod is not null then delete from docs where col='retenciones' and id=coalesce(hold,''); return jsonb_build_object('ok',true,'codigo',cod); end if;
  end if;
  if not z_cabe(f::date,h,m,mec,hold) then return jsonb_build_object('ok',false,'error','ocupada'); end if;
  cod:='Z77-'||upper(left(md5(random()::text),4)); i:='o'||left(md5(random()::text||clock_timestamp()::text),12);
  insert into docs(col,id,data) values('citas',i,jsonb_build_object('estado','pendiente','origen','Online','creada',z_iso(),'fecha',f,'hora',h,'min',m,'mecMin',mec,'horas',round(mec/60.0,2),
    'ops',fi->'ids','trabajo',z_txt(p->>'trabajo',400),'cliente',z_txt(p->>'cliente',80),'tel',z_txt(p->>'tel',30),'email',z_txt(p->>'email',120),
    'moto',z_txt(p->>'moto',80),'matricula',upper(z_txt(p->>'matricula',15)),'avisos',coalesce((p->>'com')::boolean,false),'com',coalesce((p->>'com')::boolean,false),'comVer',z_txt(p->>'comVer',40),'codigo',cod,
    'criba',(fi->>'criba')::boolean,'rq',left(coalesce(p->>'rq',''),40),'sini',case when p ? 'siniSeg' then jsonb_build_object('seguro',case when p->>'siniSeg' in ('si','no','nose') then p->>'siniSeg' else '' end,'compania',z_txt(p->>'siniCia',80)) end,'neu',case when coalesce(p->>'neuMed','')<>'' or coalesce(p->>'neuMarca','')<>'' then jsonb_build_object('medida',z_txt(p->>'neuMed',120),'marca',z_txt(p->>'neuMarca',80)) end,'privacidad',z_iso(),'pref','Pidió online el '||f||' a las '||h,'entregaAuto',true));
  delete from docs where col='retenciones' and id=coalesce(hold,'');
  if coalesce((p->>'com')::boolean,false) then perform z_cons(p->>'tel',p->>'cliente','Cita online',p->>'comTxt',p->>'comVer'); end if;
  return jsonb_build_object('ok',true,'codigo',cod);
end $$;

create or replace function public.cita_llamar(p jsonb) returns boolean language plpgsql security definer set search_path=public as $$
begin
  if z_txt(p->>'nombre',80)='' or length(regexp_replace(coalesce(p->>'tel',''),'\D','','g'))<9 then return false; end if;
  insert into docs(col,id,data) values('contactos','w'||left(md5(random()::text||clock_timestamp()::text),12),
    jsonb_build_object('canal','Online','nombre',z_txt(p->>'nombre',80),'tel',z_txt(p->>'tel',30),'motivo',z_txt(p->>'motivo',400),'recibido',z_iso(),'privacidad',z_iso(),'com',coalesce((p->>'com')::boolean,false)));
  if coalesce((p->>'com')::boolean,false) then perform z_cons(p->>'tel',p->>'nombre','Te llamamos (web)',p->>'comTxt',p->>'comVer'); end if;
  return true;
end $$;

-- 8. Quién puede llamar a cada función
revoke execute on all functions in schema public from public, anon;
grant execute on function public.cliente_moto(text), public.cliente_recogida(text,text,text), public.cliente_oferta(text,text), public.cliente_amp(text,int,text), public.cliente_baja(text),
  public.cita_datos(text,text), public.cita_retener(jsonb), public.cita_soltar(text), public.cita_pedir(jsonb,text), public.cita_llamar(jsonb) to anon, authenticated;
grant execute on function public.entrar(), public.es_staff(), public.es_admin(), public.mi_email() to authenticated;

select 'Listo: SOC preparado' as resultado;
