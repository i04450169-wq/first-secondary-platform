-- rate-limit-rls-fix-2027-01-01.sql — حد إرسال المنتدى/الدعم + إصلاحات RLS (v108 / 1.07)
-- شغّل الملف ده مرة واحدة في Supabase SQL Editor أثناء الصيانة (قبل نشر
-- index.html + sw.js إصدار 1.07)، وبعدين انشر، وبعدين افتح المنصة.
-- آمن للتشغيل أكتر من مرة (idempotent).
--
-- الحدود: منتدى/تعليقات دروس 6 رسائل/دقيقة و40/ساعة لكل طالب،
-- دعم 5 رسائل/دقيقة و30/ساعة لكل طالب. المالك مستثنى من الحد.
-- كمان: إزالة محارف الاتجاه (bidi) من النصوص على الخادم،
-- وanon ما يقدرش يقرأ user_id من المنتدى (أعمدة محددة بس)،
-- وleaderboard() بقت للمسجلين بس (العميل أصلًا ما بيناديهاش إلا مسجل).
-- ملحوظة انتقال: عميل قديم كضيف (anon) بيطلب select('*') من التعليقات
-- هيشوف خطأ تحميل لحد ما يتحدث لـ1.07؛ المسجلين مش متأثرين.

begin;

-- ===== 0) تأكد إن أعمدة المنتدى اللي العميل بيستخدمها موجودة =====
alter table public.lesson_comments add column if not exists user_id uuid references auth.users(id) on delete cascade;
alter table public.lesson_comments add column if not exists name text;

-- ===== 1) فهارس عدّ الحد =====
create index if not exists lesson_comments_user_created_idx
  on public.lesson_comments (user_id, created_at desc);
create index if not exists support_messages_student_sender_created_idx
  on public.support_messages (student_id, sender, created_at desc);

-- ===== 2) إزالة محارف الاتجاه على الخادم (دفاع تاني بعد العميل) =====
-- U+202A..U+202E, U+2066..U+2069, U+200E, U+200F
create or replace function public.strip_bidi(t text)
returns text language sql immutable set search_path = public as $$
  select translate(coalesce(t, ''),
    chr(8234) || chr(8235) || chr(8236) || chr(8237) || chr(8238) ||
    chr(8294) || chr(8295) || chr(8296) || chr(8297) ||
    chr(8206) || chr(8207), '')
$$;
revoke all on function public.strip_bidi(text) from public, anon, authenticated;

-- ===== 3) حد إرسال المنتدى وتعليقات الدروس =====
-- اسم التريجر بيبدأ بـ zz عشان يشتغل بعد guard_comment_name_trg
-- (اللي بيفرض user_id والاسم الحقيقي من البروفايل).
create or replace function public.rate_limit_comment()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_owner boolean := (auth.jwt() ->> 'email') = 'i04450169@gmail.com';
  v_min int;
  v_hour int;
begin
  if v_uid is null then
    raise exception 'login required';
  end if;
  new.body := public.strip_bidi(new.body);
  new.name := public.strip_bidi(new.name);
  if btrim(coalesce(new.body, '')) = '' then
    raise exception 'empty message';
  end if;
  if char_length(new.body) > 1000 or char_length(coalesce(new.lesson_key, '')) > 120 then
    raise exception 'message too long';
  end if;
  if v_owner then
    return new;
  end if;
  -- قفل لكل طالب عشان طلبين في نفس اللحظة ما يعدّوش الحد مع بعض
  perform pg_advisory_xact_lock(hashtext('lesson_comments:' || v_uid::text));
  select count(*) into v_min from public.lesson_comments c
   where c.user_id = v_uid and c.created_at > now() - interval '1 minute';
  if v_min >= 6 then
    raise exception 'rate limit exceeded: too many forum messages, wait a minute';
  end if;
  select count(*) into v_hour from public.lesson_comments c
   where c.user_id = v_uid and c.created_at > now() - interval '1 hour';
  if v_hour >= 40 then
    raise exception 'rate limit exceeded: too many forum messages this hour';
  end if;
  return new;
end $$;
revoke all on function public.rate_limit_comment() from public, anon, authenticated;
drop trigger if exists zz_rate_limit_comment_trg on public.lesson_comments;
create trigger zz_rate_limit_comment_trg
  before insert on public.lesson_comments
  for each row execute function public.rate_limit_comment();

-- ===== 4) حد إرسال الدعم =====
create or replace function public.rate_limit_support()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_owner boolean := (auth.jwt() ->> 'email') = 'i04450169@gmail.com';
  v_min int;
  v_hour int;
begin
  if v_uid is null then
    raise exception 'login required';
  end if;
  new.body := public.strip_bidi(new.body);
  new.student_name := public.strip_bidi(new.student_name);
  if btrim(coalesce(new.body, '')) = '' then
    raise exception 'empty message';
  end if;
  if char_length(new.body) > 1000 then
    raise exception 'message too long';
  end if;
  if new.sender = 'owner' then
    if not v_owner then
      raise exception 'owner only';
    end if;
    return new; -- ردود المالك مستثناة من الحد
  end if;
  if new.student_id is distinct from v_uid then
    raise exception 'student mismatch';
  end if;
  perform pg_advisory_xact_lock(hashtext('support_messages:' || v_uid::text));
  select count(*) into v_min from public.support_messages m
   where m.student_id = v_uid and m.sender = 'student'
     and m.created_at > now() - interval '1 minute';
  if v_min >= 5 then
    raise exception 'rate limit exceeded: too many support messages, wait a minute';
  end if;
  select count(*) into v_hour from public.support_messages m
   where m.student_id = v_uid and m.sender = 'student'
     and m.created_at > now() - interval '1 hour';
  if v_hour >= 30 then
    raise exception 'rate limit exceeded: too many support messages this hour';
  end if;
  return new;
end $$;
revoke all on function public.rate_limit_support() from public, anon, authenticated;
drop trigger if exists zz_rate_limit_support_trg on public.support_messages;
create trigger zz_rate_limit_support_trg
  before insert on public.support_messages
  for each row execute function public.rate_limit_support();

-- ===== 5) RLS المنتدى: صفوف عامة، بس anon من غير user_id =====
alter table public.lesson_comments enable row level security;
drop policy if exists "lesson_comments_select_all" on public.lesson_comments;
create policy "lesson_comments_select_all" on public.lesson_comments
  for select to anon, authenticated using (true);
drop policy if exists "lesson_comments_insert_own" on public.lesson_comments;
create policy "lesson_comments_insert_own" on public.lesson_comments
  for insert to authenticated with check ((select auth.uid()) = user_id);
drop policy if exists "lesson_comments_delete_own_or_owner" on public.lesson_comments;
create policy "lesson_comments_delete_own_or_owner" on public.lesson_comments
  for delete to authenticated
  using ((select auth.uid()) = user_id
         or (auth.jwt() ->> 'email') = 'i04450169@gmail.com');
-- anon: أعمدة العرض بس (مفيش user_id/author_id) — العميل 1.07 بيطلبها صراحة
revoke select on public.lesson_comments from anon;
grant select (id, lesson_key, name, body, created_at)
  on public.lesson_comments to anon;
-- المسجل لسه بيقرأ الجدول كله (محتاج user_id عشان يعرف رسائله وزر الحذف)؛
-- إخفاؤه عن المسجلين كمان محتاج RPC بيرجع is_mine بدل user_id (خطوة جاية).
grant select, insert, delete on public.lesson_comments to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- ===== 6) RLS الدعم: الطالب وصاحب المنصة بس، anon مالوش أي حاجة =====
alter table public.support_messages enable row level security;
drop policy if exists "support_select_own_or_owner" on public.support_messages;
create policy "support_select_own_or_owner" on public.support_messages
  for select to authenticated
  using ((select auth.uid()) = student_id
         or (auth.jwt() ->> 'email') = 'i04450169@gmail.com');
drop policy if exists "support_insert_student_or_owner" on public.support_messages;
create policy "support_insert_student_or_owner" on public.support_messages
  for insert to authenticated
  with check (
    (sender = 'student' and (select auth.uid()) = student_id)
    or (sender = 'owner' and (auth.jwt() ->> 'email') = 'i04450169@gmail.com')
  );
drop policy if exists "support_update_read_flags" on public.support_messages;
create policy "support_update_read_flags" on public.support_messages
  for update to authenticated
  using ((select auth.uid()) = student_id
         or (auth.jwt() ->> 'email') = 'i04450169@gmail.com')
  with check ((select auth.uid()) = student_id
         or (auth.jwt() ->> 'email') = 'i04450169@gmail.com');
revoke all on public.support_messages from anon;
grant select, insert, update on public.support_messages to authenticated;

-- ===== 7) leaderboard للمسجلين بس (أسماء ونقاط الطلاب مش للعامة) =====
do $$
begin
  if to_regprocedure('public.leaderboard()') is not null then
    execute 'revoke all on function public.leaderboard() from public, anon';
    execute 'grant execute on function public.leaderboard() to authenticated';
  end if;
end $$;

-- ===== 8) lesson_ratings (لو موجود): كان select للكل بـuser_id، والعميل مش بيستخدمه =====
do $$
begin
  if to_regclass('public.lesson_ratings') is not null then
    execute 'alter table public.lesson_ratings enable row level security';
    execute 'drop policy if exists "lesson_ratings_select_all" on public.lesson_ratings';
    execute 'drop policy if exists "lesson_ratings_select_own_or_owner" on public.lesson_ratings';
    execute 'create policy "lesson_ratings_select_own_or_owner" on public.lesson_ratings '
         || 'for select to authenticated '
         || 'using ((select auth.uid()) = user_id '
         || 'or (auth.jwt() ->> ''email'') = ''i04450169@gmail.com'')';
    execute 'drop policy if exists "lesson_ratings_upsert_own" on public.lesson_ratings';
    execute 'create policy "lesson_ratings_upsert_own" on public.lesson_ratings '
         || 'for insert to authenticated with check ((select auth.uid()) = user_id)';
    execute 'drop policy if exists "lesson_ratings_update_own" on public.lesson_ratings';
    execute 'create policy "lesson_ratings_update_own" on public.lesson_ratings '
         || 'for update to authenticated '
         || 'using ((select auth.uid()) = user_id) '
         || 'with check ((select auth.uid()) = user_id)';
    execute 'revoke all on public.lesson_ratings from anon';
    execute 'grant select, insert, update on public.lesson_ratings to authenticated';
  end if;
end $$;

-- ===== 9) الشهادات: RPC بس، مفيش قراءة/كتابة مباشرة (تثبيت لإصلاح 2026-12-30) =====
do $$
begin
  if to_regclass('public.certificates') is not null then
    execute 'alter table public.certificates enable row level security';
    execute 'drop policy if exists "certificates_select_all" on public.certificates';
    execute 'drop policy if exists "certificates_insert_own" on public.certificates';
    execute 'drop policy if exists "certificates_update_own" on public.certificates';
    execute 'revoke select, insert, update, delete on public.certificates from anon, authenticated';
  end if;
end $$;

commit;

-- تحقق بعد التشغيل (اختياري):
-- select tablename, policyname, cmd, roles from pg_policies
--  where tablename in ('lesson_comments','support_messages','lesson_ratings','certificates')
--  order by tablename, policyname;
-- select tgname from pg_trigger
--  where tgname in ('zz_rate_limit_comment_trg','zz_rate_limit_support_trg','guard_comment_name_trg');
-- select column_name, privilege_type from information_schema.column_privileges
--  where table_name='lesson_comments' and grantee='anon';  -- لازم مفيش user_id
-- select has_function_privilege('anon','public.leaderboard()','execute');       -- لازم false
-- select has_function_privilege('authenticated','public.leaderboard()','execute'); -- لازم true
