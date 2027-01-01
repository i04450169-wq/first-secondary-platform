-- إصلاح تعليقات المنتدى 2027-01-01
-- السبب: العميل كان بيبعت author_id/author_name والجدول الحي أعمدته user_id/name.
-- العميل اتصلح يبعت user_id/name. الـSQL ده بيثبت شكل الجدول والسياسات
-- وtrigger منع انتحال الاسم. آمن يتشغل أكتر من مرة.

-- 1) تأكد إن أعمدة user_id/name موجودة (لو الجدول اتعمل بشكل مختلف)
alter table public.lesson_comments add column if not exists user_id uuid references auth.users(id) on delete cascade;
alter table public.lesson_comments add column if not exists name text;

-- 2) لو فيه أعمدة author_id/author_name قديمة: انقل بياناتها وخفف NOT NULL عنها
--    عشان إدخال العميل الجديد (user_id/name بس) ما يقعش.
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema='public' and table_name='lesson_comments' and column_name='author_id') then
    execute 'update public.lesson_comments set user_id = author_id where user_id is null and author_id is not null';
    execute 'alter table public.lesson_comments alter column author_id drop not null';
  end if;
  if exists (select 1 from information_schema.columns
             where table_schema='public' and table_name='lesson_comments' and column_name='author_name') then
    execute 'update public.lesson_comments set name = author_name where (name is null or name='''') and author_name is not null';
    execute 'alter table public.lesson_comments alter column author_name drop not null';
  end if;
end $$;

-- 3) الاسم لازم يبقى موجود بعد الـtrigger؛ املأ أي صفوف قديمة فاضية
update public.lesson_comments set name = 'طالب' where name is null or trim(name) = '';
alter table public.lesson_comments alter column name set not null;

-- 4) RLS + سياسات: قراءة للكل، إدخال لصاحبه بس، حذف لصاحبه أو المالك
alter table public.lesson_comments enable row level security;
drop policy if exists "lesson_comments_select_all" on public.lesson_comments;
create policy "lesson_comments_select_all" on public.lesson_comments
  for select to anon, authenticated using (true);
drop policy if exists "lesson_comments_insert_own" on public.lesson_comments;
create policy "lesson_comments_insert_own" on public.lesson_comments
  for insert to authenticated with check (auth.uid() = user_id);
drop policy if exists "lesson_comments_delete_own_or_owner" on public.lesson_comments;
create policy "lesson_comments_delete_own_or_owner" on public.lesson_comments
  for delete to authenticated
  using (auth.uid() = user_id or (auth.jwt()->>'email') = 'i04450169@gmail.com');

-- 5) trigger منع انتحال الاسم: user_id والاسم بيتفرضوا من الحساب والبروفايل
create or replace function public.guard_comment_name()
returns trigger language plpgsql security definer set search_path = public as $$
declare real_name text;
begin
  new.user_id := auth.uid();
  select name into real_name from public.profiles where id = auth.uid();
  new.name := coalesce(nullif(trim(real_name), ''), 'طالب');
  return new;
end $$;
drop trigger if exists guard_comment_name_trg on public.lesson_comments;
create trigger guard_comment_name_trg
  before insert or update on public.lesson_comments
  for each row execute function public.guard_comment_name();

-- 6) GRANTs (من غيرها 42501 permission denied)
grant select on public.lesson_comments to anon, authenticated;
grant insert, delete on public.lesson_comments to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- تحقق (اختياري): الأعمدة والسياسات والـtrigger
-- select column_name from information_schema.columns
--  where table_schema='public' and table_name='lesson_comments' order by ordinal_position;
-- select policyname, cmd from pg_policies where tablename='lesson_comments';
-- select tgname from pg_trigger where tgname='guard_comment_name_trg';
