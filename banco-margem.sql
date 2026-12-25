-- Margem — controle de gastos (app publicado no GitHub Pages)
-- Rodar UMA vez no SQL Editor do projeto Supabase lagos-vivo
-- (gnclbcugggauzkfdhhlw). Cria tabelas margem_* isoladas do Louvor,
-- com RLS: cada conta só enxerga os próprios dados.
-- Chave pública (publishable) no app; nenhuma chave secreta no frontend.

create extension if not exists pgcrypto;

create table if not exists public.margem_contas(
  id uuid primary key default gen_random_uuid(),
  codigo text unique not null,
  criado_em timestamptz default now());

create table if not exists public.margem_membros(
  user_id uuid primary key references auth.users(id) on delete cascade,
  conta_id uuid not null references public.margem_contas(id),
  nome text not null default '',
  email text not null default '',
  criado_em timestamptz default now());

create table if not exists public.margem_registros(
  id uuid primary key default gen_random_uuid(),
  conta_id uuid not null references public.margem_contas(id) on delete cascade,
  tipo text not null,
  dados jsonb not null default '{}'::jsonb,
  criado_por uuid,
  criado_por_nome text default '',
  criado_em timestamptz default now());
create index if not exists margem_registros_conta_idx
  on public.margem_registros(conta_id, tipo, criado_em);

alter table public.margem_contas enable row level security;
alter table public.margem_membros enable row level security;
alter table public.margem_registros enable row level security;

-- conta do usuário logado (security definer p/ não recursar nas policies)
create or replace function public.margem_minha_conta()
returns uuid language sql stable security definer set search_path = public as $$
  select conta_id from public.margem_membros where user_id = auth.uid()
$$;

-- membros: vejo a mim e quem está na minha conta; atualizo só meu nome/email
drop policy if exists margem_membros_select on public.margem_membros;
create policy margem_membros_select on public.margem_membros for select
  to authenticated using (user_id = auth.uid() or conta_id = public.margem_minha_conta());
drop policy if exists margem_membros_update on public.margem_membros;
create policy margem_membros_update on public.margem_membros for update
  to authenticated using (user_id = auth.uid())
  with check (user_id = auth.uid() and conta_id = public.margem_minha_conta());

-- contas: só vejo a minha (o código de outra conta nunca é listado)
drop policy if exists margem_contas_select on public.margem_contas;
create policy margem_contas_select on public.margem_contas for select
  to authenticated using (id = public.margem_minha_conta());

-- registros: CRUD só dentro da minha conta
drop policy if exists margem_registros_all on public.margem_registros;
create policy margem_registros_all on public.margem_registros for all
  to authenticated
  using (conta_id = public.margem_minha_conta())
  with check (conta_id = public.margem_minha_conta());

-- gera código legível tipo MG-7K2P9Q
create or replace function public.margem_gerar_codigo()
returns text language plpgsql security definer set search_path = public as $$
declare c text; letras text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; i int;
begin
  loop
    c := 'MG-';
    for i in 1..6 loop
      c := c || substr(letras, 1 + floor(random() * length(letras))::int, 1);
    end loop;
    exit when not exists (select 1 from public.margem_contas where codigo = c);
  end loop;
  return c;
end $$;

-- primeiro acesso: cria minha conta (ou devolve a existente)
create or replace function public.margem_entrar(p_nome text, p_email text)
returns table(conta_id uuid, codigo text)
language plpgsql security definer set search_path = public as $$
declare v_conta uuid; v_codigo text;
begin
  if auth.uid() is null then raise exception 'nao logado'; end if;
  select m.conta_id into v_conta from public.margem_membros m where m.user_id = auth.uid();
  if v_conta is null then
    insert into public.margem_contas(codigo) values (public.margem_gerar_codigo())
      returning id, margem_contas.codigo into v_conta, v_codigo;
    insert into public.margem_membros(user_id, conta_id, nome, email)
      values (auth.uid(), v_conta, coalesce(p_nome,''), coalesce(p_email,''));
  else
    update public.margem_membros
       set nome = case when coalesce(p_nome,'') <> '' then p_nome else nome end,
           email = case when coalesce(p_email,'') <> '' then p_email else email end
     where user_id = auth.uid();
    select c.codigo into v_codigo from public.margem_contas c where c.id = v_conta;
  end if;
  return query select v_conta, v_codigo;
end $$;

-- conectar pelo código da outra pessoa: vira uma conta só
create or replace function public.margem_conectar(p_codigo text)
returns table(conta_id uuid, codigo text)
language plpgsql security definer set search_path = public as $$
declare v_conta uuid; v_codigo text;
begin
  if auth.uid() is null then raise exception 'nao logado'; end if;
  select c.id, c.codigo into v_conta, v_codigo from public.margem_contas c
   where upper(replace(c.codigo,'-','')) = upper(replace(trim(p_codigo),'-',''));
  if v_conta is null then raise exception 'codigo nao encontrado'; end if;
  update public.margem_membros set conta_id = v_conta where user_id = auth.uid();
  return query select v_conta, v_codigo;
end $$;

-- sair da conta compartilhada: volta pra uma conta só minha (vazia)
create or replace function public.margem_sair_conta()
returns table(conta_id uuid, codigo text)
language plpgsql security definer set search_path = public as $$
declare v_conta uuid; v_codigo text;
begin
  if auth.uid() is null then raise exception 'nao logado'; end if;
  insert into public.margem_contas(codigo) values (public.margem_gerar_codigo())
    returning id, margem_contas.codigo into v_conta, v_codigo;
  update public.margem_membros set conta_id = v_conta where user_id = auth.uid();
  return query select v_conta, v_codigo;
end $$;

-- gerar novo código pra minha conta (o antigo para de valer)
create or replace function public.margem_novo_codigo()
returns text language plpgsql security definer set search_path = public as $$
declare v_codigo text;
begin
  if auth.uid() is null then raise exception 'nao logado'; end if;
  v_codigo := public.margem_gerar_codigo();
  update public.margem_contas set codigo = v_codigo
   where id = (select conta_id from public.margem_membros where user_id = auth.uid());
  return v_codigo;
end $$;

revoke all on function public.margem_gerar_codigo() from public, anon, authenticated;
grant execute on function public.margem_minha_conta() to authenticated;
grant execute on function public.margem_entrar(text, text) to authenticated;
grant execute on function public.margem_conectar(text) to authenticated;
grant execute on function public.margem_sair_conta() to authenticated;
grant execute on function public.margem_novo_codigo() to authenticated;
