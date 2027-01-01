-- security-fix-2027-01-01.sql — إصلاحات فحص الأمان 2027-01-01
-- شغّل الملف ده مرة واحدة في Supabase SQL Editor أثناء الصيانة،
-- وبعدين انشر index.html v105 + sw.js، وبعدين افتح المنصة.
-- آمن للتشغيل أكتر من مرة (idempotent).

begin;

-- ===== 1) الشهادة والتقدم من سجل الخادم (points_ledger) مش من data البروفايل =====
-- ترحيل مرة واحدة: أي تقدم موجود في data قبل الإصلاح بيتنقل للسجل
-- عشان الطلاب الحاليين ما يخسروش تقدمهم. بعد التشغيل ده، السجل
-- بيزيد من دوال award_* بس، وdata ما بقتش مصدر ثقة للشهادة.
insert into public.points_ledger (user_id, event_key, points)
select p.id, 'lesson:'||d, 10
from public.profiles p, jsonb_array_elements_text(coalesce(p.data->'done','[]'::jsonb)) d
join public.lesson_catalog c on c.lesson_id=d
on conflict (user_id, event_key) do nothing;

insert into public.points_ledger (user_id, event_key, points, best_score, passed)
select p.id, 'hw:'||kv.key, 0,
       least(6, greatest(0, coalesce((kv.value->>'bestScore')::int,(kv.value->>'score')::int,0))),
       coalesce((kv.value->>'passed')::boolean,false)
       and coalesce((kv.value->>'bestScore')::int,(kv.value->>'score')::int,0) >= 4
from public.profiles p, jsonb_each(coalesce(p.data->'lectureHw','{}'::jsonb)) kv
join public.lesson_catalog c on c.lesson_id=kv.key and c.position%3=0
on conflict (user_id, event_key) do update
  set best_score=greatest(coalesce(public.points_ledger.best_score,0), excluded.best_score),
      passed=public.points_ledger.passed or excluded.passed;

insert into public.points_ledger (user_id, event_key, points, best_score, passed)
select p.id, 'exam:'||kv.key, 0,
       least(9, greatest(0, coalesce((kv.value->>'bestScore')::int,(kv.value->>'score')::int,0))),
       coalesce((kv.value->>'passed')::boolean,false)
       and coalesce((kv.value->>'bestScore')::int,(kv.value->>'score')::int,0) >= 6
from public.profiles p, jsonb_each(coalesce(p.data->'lectureExam','{}'::jsonb)) kv
join public.lesson_catalog c on c.lesson_id=kv.key and c.position%3=0
on conflict (user_id, event_key) do update
  set best_score=greatest(coalesce(public.points_ledger.best_score,0), excluded.best_score),
      passed=public.points_ledger.passed or excluded.passed;

-- إصدار الشهادة: العدّ من points_ledger بس
create or replace function public.issue_certificate(p_subject text)
returns text language plpgsql security definer set search_path=public as $$
declare uid uuid:=auth.uid(); prof record; total int; done_n int; lec_total int; hw_n int; ex_n int; new_code text;
begin
  if uid is null then raise exception 'login required'; end if;
  select name into prof from public.profiles where id=uid;
  if prof is null then raise exception 'no profile'; end if;
  select count(*) into total from public.lesson_catalog where subject=p_subject;
  if total=0 then raise exception 'unknown subject'; end if;
  select count(*) into done_n from public.lesson_catalog c
   join public.points_ledger l
     on l.user_id=uid and l.event_key='lesson:'||c.lesson_id
   where c.subject=p_subject;
  select count(*) into lec_total from public.lesson_catalog
   where subject=p_subject and position%3=0;
  select count(*) into hw_n from public.lesson_catalog c
   join public.points_ledger l
     on l.user_id=uid and l.event_key='hw:'||c.lesson_id and l.passed
   where c.subject=p_subject and c.position%3=0;
  select count(*) into ex_n from public.lesson_catalog c
   join public.points_ledger l
     on l.user_id=uid and l.event_key='exam:'||c.lesson_id and l.passed
   where c.subject=p_subject and c.position%3=0;
  if done_n<total or hw_n<lec_total or ex_n<lec_total then
    raise exception 'requirements not complete';
  end if;
  select code into new_code from public.certificates
   where student_id=uid and subject=p_subject order by issued_at limit 1;
  if new_code is not null then return new_code; end if;
  new_code:='CERT-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,8));
  insert into public.certificates(code,student_id,name,subject,score)
  values(new_code,uid,prof.name,p_subject,100);
  return new_code;
end $$;
revoke all on function public.issue_certificate(text) from public, anon;
grant execute on function public.issue_certificate(text) to authenticated;

-- دوال النقاط: إجمالي الواجب 6 والامتحان 9 بالظبط (مش 1/1 ناجح)،
-- والدرجة المُدّعاة سقفها الإجمالي، والنقاط بتتحسب من التحسن بس.
create or replace function public.award_lecture(p_kind text, p_key text, p_score int, p_total int)
returns int language plpgsql security definer set search_path=public as $$
declare uid uuid:=auth.uid(); old_best int; old_passed boolean; need int; delta int; ev text; want_total int;
begin
  if uid is null then raise exception 'login required'; end if;
  if p_kind not in ('hw','exam') then raise exception 'bad kind'; end if;
  want_total:=case when p_kind='hw' then 6 else 9 end;
  if p_total is distinct from want_total or p_score<0 or p_score>p_total then
    raise exception 'bad score';
  end if;
  if not exists(select 1 from public.lesson_catalog where lesson_id=p_key and position%3=0) then
    raise exception 'unknown lecture';
  end if;
  need:=case when p_kind='hw' then 4 else 6 end;
  ev:=p_kind||':'||p_key;
  select best_score,passed into old_best,old_passed from public.points_ledger
    where user_id=uid and event_key=ev;
  delta:=greatest(0,p_score-coalesce(old_best,0))*5
        + case when p_score>=need and not coalesce(old_passed,false)
               then (case when p_kind='hw' then 10 else 15 end) else 0 end;
  insert into public.points_ledger(user_id,event_key,points,best_score,passed)
  values(uid,ev,delta,p_score,p_score>=need)
  on conflict (user_id,event_key) do update
    set points=public.points_ledger.points+excluded.points,
        best_score=greatest(coalesce(public.points_ledger.best_score,0),excluded.best_score),
        passed=public.points_ledger.passed or excluded.passed;
  if delta=0 then
    return (select coalesce(points,0) from public.profiles where id=uid);
  end if;
  return public._award(ev,delta);
end $$;
revoke all on function public.award_lecture(text,text,int,int) from public, anon;
grant execute on function public.award_lecture(text,text,int,int) to authenticated;

-- ===== 2) انتحال اسم المنتدى: الاسم ييجي من profiles غصبًا =====
-- الجدول الحي بيستخدم author_id/author_name، والمخطط القديم user_id/name.
-- بنركّب الـtrigger على الأعمدة الموجودة فعلًا.
do $$
declare
  has_author boolean;
  has_user boolean;
begin
  select exists(select 1 from information_schema.columns
    where table_schema='public' and table_name='lesson_comments'
      and column_name='author_name') into has_author;
  select exists(select 1 from information_schema.columns
    where table_schema='public' and table_name='lesson_comments'
      and column_name='name') into has_user;

  if has_author then
    execute $fn$
      create or replace function public.guard_comment_name()
      returns trigger language plpgsql security definer set search_path=public as $body$
      declare real_name text;
      begin
        new.author_id := auth.uid();
        select name into real_name from public.profiles where id = auth.uid();
        new.author_name := coalesce(nullif(trim(real_name),''), 'طالب');
        return new;
      end $body$;
    $fn$;
  elsif has_user then
    execute $fn$
      create or replace function public.guard_comment_name()
      returns trigger language plpgsql security definer set search_path=public as $body$
      declare real_name text;
      begin
        new.user_id := auth.uid();
        select name into real_name from public.profiles where id = auth.uid();
        new.name := coalesce(nullif(trim(real_name),''), 'طالب');
        return new;
      end $body$;
    $fn$;
  else
    raise notice 'lesson_comments name column not found; trigger skipped';
    return;
  end if;

  execute 'drop trigger if exists guard_comment_name_trg on public.lesson_comments';
  execute 'create trigger guard_comment_name_trg before insert or update '
       || 'on public.lesson_comments for each row '
       || 'execute function public.guard_comment_name()';
end $$;

-- ===== 3) كود الطالب: مفيش إيميل كامل من غير كلمة السر =====
-- email_for_student_code بيرجع إيميل مقنّع بس (للعرض/التذكير).
-- الدخول بالكود بيتم بـlogin_email_for_code: بيتحقق من كلمة السر
-- على الخادم الأول، وبعدين بس يرجع الإيميل عشان العميل يسجل دخول.
-- حد محاولات: 20 فشل/ساعة من نفس الـIP + تأخير.
create or replace function public.email_for_student_code(code text)
returns text language plpgsql security definer set search_path=public as $$
declare hdrs json; ip text; fails int; found_email text; local_part text; domain_part text;
begin
  begin hdrs:=current_setting('request.headers',true)::json; exception when others then hdrs:=null; end;
  ip:=coalesce(split_part(hdrs->>'x-forwarded-for',',',1),'unknown');
  delete from public.code_lookup_attempts where created_at<now()-interval '1 day';
  select count(*) into fails from public.code_lookup_attempts
   where ip=ip and not ok and created_at>now()-interval '1 hour';
  if fails>=20 then
    perform pg_sleep(2);
    return null;
  end if;
  select u.email into found_email
  from public.profiles p join auth.users u on u.id=p.id
  where upper(p.student_code)=upper(trim(code)) limit 1;
  insert into public.code_lookup_attempts(ip,ok) values(ip,found_email is not null);
  if found_email is null then
    perform pg_sleep(0.5);
    return null;
  end if;
  local_part:=split_part(found_email,'@',1);
  domain_part:=split_part(found_email,'@',2);
  return left(local_part,1) || '•••@' || domain_part;
end $$;
revoke all on function public.email_for_student_code(text) from public;
grant execute on function public.email_for_student_code(text) to anon, authenticated;

create or replace function public.login_email_for_code(code text, p_password text)
returns text language plpgsql security definer set search_path=public, extensions as $$
declare hdrs json; ip text; fails int; found_email text; ok boolean;
begin
  if code is null or p_password is null or length(p_password)<6 then
    return null;
  end if;
  begin hdrs:=current_setting('request.headers',true)::json; exception when others then hdrs:=null; end;
  ip:=coalesce(split_part(hdrs->>'x-forwarded-for',',',1),'unknown');
  delete from public.code_lookup_attempts where created_at<now()-interval '1 day';
  select count(*) into fails from public.code_lookup_attempts
   where ip=ip and not ok and created_at>now()-interval '1 hour';
  if fails>=20 then
    perform pg_sleep(2);
    return null;
  end if;
  select u.email,
         (u.encrypted_password is not null
          and u.encrypted_password = extensions.crypt(p_password, u.encrypted_password))
    into found_email, ok
  from public.profiles p join auth.users u on u.id=p.id
  where upper(p.student_code)=upper(trim(code)) limit 1;
  insert into public.code_lookup_attempts(ip,ok) values(ip, coalesce(ok,false));
  if not coalesce(ok,false) then
    perform pg_sleep(0.5);
    return null;
  end if;
  return found_email;
end $$;
revoke all on function public.login_email_for_code(text,text) from public;
grant execute on function public.login_email_for_code(text,text) to anon, authenticated;

commit;

-- للمراجعة بعد التشغيل:
-- select proname from pg_proc where pronamespace='public'::regnamespace
--   and proname in ('issue_certificate','award_lecture','email_for_student_code',
--                   'login_email_for_code','guard_comment_name');
-- select tgname from pg_trigger where tgname='guard_comment_name_trg';
