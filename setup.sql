-- 分帳本的雲端資料庫。整份貼到 Supabase 的 SQL Editor，按 Run 一次就好。
-- 外人不能直接讀表格，只能用帳本代碼（在邀請連結裡，猜不到）存取那一本帳。

create table if not exists public.splitbook_books (
  id text primary key,
  rev bigint not null default 0,
  created_at timestamptz not null default now()
);
create table if not exists public.splitbook_rows (
  book text not null references public.splitbook_books(id) on delete cascade,
  k text not null,
  v jsonb,
  rev bigint not null,
  updated_at timestamptz not null default now(),
  primary key (book, k)
);
create index if not exists splitbook_rows_rev on public.splitbook_rows (book, rev);

alter table public.splitbook_books enable row level security;
alter table public.splitbook_rows enable row level security;
revoke all on public.splitbook_books, public.splitbook_rows from public, anon, authenticated;

create or replace function public.splitbook_sync(
  p_book text, p_since bigint default 0, p_changes jsonb default '[]', p_create boolean default false
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare r bigint; c jsonb; n int;
begin
  if p_book is null or p_book !~ '^[A-Za-z0-9_-]{22,64}$' then raise exception 'bad book'; end if;
  if jsonb_typeof(p_changes) <> 'array' or jsonb_array_length(p_changes) > 500 then raise exception 'bad changes'; end if;

  if p_create then
    select count(*) into n from public.splitbook_books;
    if n >= 300 then raise exception 'too many books'; end if;
    insert into public.splitbook_books(id) values (p_book) on conflict do nothing;
  end if;

  if jsonb_array_length(p_changes) > 0 then
    -- 這一行會鎖住這本帳，兩個人同時存也會排隊，不會漏
    update public.splitbook_books set rev = rev + 1 where id = p_book returning rev into r;
    if r is null then return jsonb_build_object('missing', true); end if;
    for c in select value from jsonb_array_elements(p_changes) loop
      if coalesce(c->>'k','') !~ '^(meta|[pi]:[A-Za-z0-9_-]{1,40})$' or length((c->'v')::text) > 4000 then
        raise exception 'bad row';
      end if;
      insert into public.splitbook_rows(book, k, v, rev)
      values (p_book, c->>'k', nullif(c->'v', 'null'::jsonb), r)
      on conflict (book, k) do update set v = excluded.v, rev = excluded.rev, updated_at = now();
    end loop;
    select count(*) into n from public.splitbook_rows where book = p_book;
    if n > 5000 then raise exception 'book full'; end if;
  else
    select rev into r from public.splitbook_books where id = p_book;
    if r is null then return jsonb_build_object('missing', true); end if;
  end if;

  return jsonb_build_object('rev', r, 'rows', coalesce((
    select jsonb_agg(jsonb_build_object('k', t.k, 'v', t.v) order by t.rev)
    from public.splitbook_rows t where t.book = p_book and t.rev > p_since and t.rev <= r), '[]'::jsonb));
end $$;

revoke all on function public.splitbook_sync(text, bigint, jsonb, boolean) from public;
grant execute on function public.splitbook_sync(text, bigint, jsonb, boolean) to anon, authenticated;
