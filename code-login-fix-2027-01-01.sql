-- إصلاح الدخول بكود الطالب + كلمة السر (2027-01-01)
-- السبب: الدالتين كان فيهما متغير PL/pgSQL اسمه ip وعمود اسمه ip
-- في جدول code_lookup_attempts، وشرط "where ip=ip" غامض
-- (column reference "ip" is ambiguous) فالدالة بترمي خطأ بدل ما
-- ترجع نتيجة، والعميل بيترجم الخطأ لرسالة «الدخول بالكود مش متاح».
-- كمان crypt() ممكن ما تكونش موجودة لو pgcrypto مش مثبّتة.
-- الإصلاح: أسماء متغيرات مميزة (v_*) + تأهيل الأعمدة باسم الجدول
-- المستعار + التأكد من pgcrypto. حد المحاولات زي ما هو:
-- 20 فشل/ساعة من نفس الـIP + تأخير. الإيميل الكامل ما بيطلعش
-- إلا بعد التحقق من كلمة السر على الخادم.
-- آمن يتشغّل أكتر من مرة.

begin;

create schema if not exists extensions;
do $$
begin
  if not exists (select 1 from pg_extension where extname = 'pgcrypto') then
    create extension pgcrypto with schema extensions;
  end if;
end $$;

create table if not exists public.code_lookup_attempts (
  id bigint generated always as identity primary key,
  ip text not null,
  ok boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.code_lookup_attempts enable row level security;
revoke all on public.code_lookup_attempts from anon, authenticated;
create index if not exists code_lookup_attempts_ip_idx
  on public.code_lookup_attempts(ip, created_at);

-- إيميل مقنّع بس (للعرض/التذكير في إعادة تعيين كلمة السر)
create or replace function public.email_for_student_code(code text)
returns text language plpgsql security definer set search_path=public as $$
declare v_hdrs json; v_ip text; v_fails int; v_email text;
begin
  begin v_hdrs:=current_setting('request.headers',true)::json;
  exception when others then v_hdrs:=null; end;
  v_ip:=coalesce(nullif(split_part(v_hdrs->>'x-forwarded-for',',',1),''),'unknown');
  delete from public.code_lookup_attempts a
   where a.created_at<now()-interval '1 day';
  select count(*) into v_fails from public.code_lookup_attempts a
   where a.ip=v_ip and not a.ok and a.created_at>now()-interval '1 hour';
  if v_fails>=20 then
    perform pg_sleep(2);
    return null;
  end if;
  select u.email into v_email
  from public.profiles p join auth.users u on u.id=p.id
  where upper(p.student_code)=upper(trim(email_for_student_code.code)) limit 1;
  insert into public.code_lookup_attempts(ip,ok) values(v_ip, v_email is not null);
  if v_email is null then
    perform pg_sleep(0.5);
    return null;
  end if;
  return left(split_part(v_email,'@',1),1) || '•••@' || split_part(v_email,'@',2);
end $$;
revoke all on function public.email_for_student_code(text) from public;
grant execute on function public.email_for_student_code(text) to anon, authenticated;

-- الدخول بالكود: التحقق من كلمة السر على الخادم أولًا،
-- وبعدين بس يرجع الإيميل عشان العميل يسجل دخول.
create or replace function public.login_email_for_code(code text, p_password text)
returns text language plpgsql security definer set search_path=public, extensions as $$
declare v_hdrs json; v_ip text; v_fails int; v_email text; v_ok boolean;
begin
  if login_email_for_code.code is null
     or login_email_for_code.p_password is null
     or length(login_email_for_code.p_password)<6 then
    return null;
  end if;
  begin v_hdrs:=current_setting('request.headers',true)::json;
  exception when others then v_hdrs:=null; end;
  v_ip:=coalesce(nullif(split_part(v_hdrs->>'x-forwarded-for',',',1),''),'unknown');
  delete from public.code_lookup_attempts a
   where a.created_at<now()-interval '1 day';
  select count(*) into v_fails from public.code_lookup_attempts a
   where a.ip=v_ip and not a.ok and a.created_at>now()-interval '1 hour';
  if v_fails>=20 then
    perform pg_sleep(2);
    return null;
  end if;
  select u.email,
         case when u.encrypted_password like '$2%'
              then u.encrypted_password = crypt(login_email_for_code.p_password,
                                               u.encrypted_password)
              else false end
    into v_email, v_ok
  from public.profiles p join auth.users u on u.id=p.id
  where upper(p.student_code)=upper(trim(login_email_for_code.code)) limit 1;
  insert into public.code_lookup_attempts(ip,ok) values(v_ip, coalesce(v_ok,false));
  if not coalesce(v_ok,false) then
    perform pg_sleep(0.5);
    return null;
  end if;
  return v_email;
end $$;
revoke all on function public.login_email_for_code(text,text) from public;
grant execute on function public.login_email_for_code(text,text) to anon, authenticated;

commit;

-- تحقق (اختياري، بعد التشغيل):
-- select proname from pg_proc where pronamespace='public'::regnamespace
--   and proname in ('email_for_student_code','login_email_for_code');
-- select extname from pg_extension where extname='pgcrypto';
-- select public.email_for_student_code('IS-XXXXX');  -- لازم يرجع إيميل مقنّع
