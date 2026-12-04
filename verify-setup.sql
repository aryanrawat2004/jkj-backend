-- Run from the SQL Editor in the JKJ Supabase project. This only reads data.
select
  (select array_agg(table_name order by table_name)
    from information_schema.tables where table_schema = 'jkj_private' and table_type = 'BASE TABLE')
    as private_tables,
  (select count(*) from jkj_private.employees where employee_code is not null) as roster_employees,
  (select count(*) from jkj_private.questions where active) as active_questions,
  exists (select 1 from jkj_private.admins where email = 'admin@jkj.com') as admin_allowed,
  exists (select 1 from auth.users where lower(email) = 'admin@jkj.com') as auth_account_exists,
  exists (select 1 from auth.users where lower(email) = 'admin@jkj.com'
    and email_confirmed_at is not null) as admin_email_confirmed,
  exists (select 1 from auth.users where lower(email) = 'admin@jkj.com'
    and nullif(encrypted_password, '') is not null) as admin_password_configured;
