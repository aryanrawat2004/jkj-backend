begin;

alter table jkj_private.employees
  add column if not exists department text,
  add column if not exists joined_on date,
  add column if not exists branch text,
  add column if not exists designation text,
  add column if not exists active boolean not null default true,
  add column if not exists eligible boolean not null default true,
  add column if not exists exam_assigned boolean not null default true;

alter table jkj_private.settings
  add column if not exists exam_name text not null default 'JKJ Employee Profitability Assessment',
  add column if not exists total_marks integer not null default 100,
  add column if not exists access_enabled boolean not null default true,
  add column if not exists exam_code_hash bytea,
  add column if not exists exam_code_salt text,
  add column if not exists exam_code_hint text,
  add column if not exists exam_code_version integer not null default 0,
  add column if not exists code_updated_at timestamptz,
  add column if not exists code_expires_at timestamptz,
  add column if not exists exam_closes_at timestamptz;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'settings_total_marks_check'
      and conrelid = 'jkj_private.settings'::regclass
  ) then
    alter table jkj_private.settings
      add constraint settings_total_marks_check check (total_marks between 1 and 1000);
  end if;
end $$;

alter table jkj_private.attempts
  add column if not exists attempt_number integer not null default 1,
  add column if not exists is_current boolean not null default true,
  add column if not exists finalized_at timestamptz,
  add column if not exists review_flags jsonb not null default '[]'::jsonb,
  add column if not exists exam_code_version integer;

alter table jkj_private.attempts
  drop constraint if exists attempts_employee_id_key;

create unique index if not exists attempts_one_current_per_employee
  on jkj_private.attempts (employee_id) where (is_current);

-- Ensure at most one active session per employee
delete from jkj_private.employee_sessions s
using (
  select ctid, row_number() over (partition by employee_id order by expires_at desc) as rn
  from jkj_private.employee_sessions
) ranked
where s.ctid = ranked.ctid and ranked.rn > 1;

create unique index if not exists employee_sessions_one_active_per_employee
  on jkj_private.employee_sessions (employee_id);

create table if not exists jkj_private.login_rate_limits (
  rate_key text primary key,
  window_start timestamptz not null,
  attempts integer not null,
  locked_until timestamptz
);
alter table jkj_private.login_rate_limits enable row level security;

create table if not exists jkj_private.exam_activity_logs (
  id uuid primary key default gen_random_uuid(),
  employee_id uuid references jkj_private.employees(id) on delete set null,
  attempt_id uuid references jkj_private.attempts(id) on delete set null,
  event_type text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default clock_timestamp()
);
create index if not exists exam_activity_logs_created_idx
  on jkj_private.exam_activity_logs (created_at desc);
create index if not exists exam_activity_logs_employee_idx
  on jkj_private.exam_activity_logs (employee_id, created_at desc);
alter table jkj_private.exam_activity_logs enable row level security;

create or replace function jkj_private.mask_exam_code(code text)
returns text
language sql
immutable
set search_path = ''
as $fn$
  select case
    when length(code) <= 4 then repeat('*', length(code))
    when length(code) <= 6 then substr(code, 1, 2) || repeat('*', length(code) - 3) || right(code, 1)
    else substr(code, 1, 3) || repeat('*', greatest(2, length(code) - 5)) || right(code, 2)
  end;
$fn$;

create or replace function jkj_private.log_exam_event(
  p_event_type text,
  p_employee_id uuid default null,
  p_attempt_id uuid default null,
  p_details jsonb default '{}'::jsonb
)
returns void
language plpgsql
security definer
set search_path = ''
as $fn$
begin
  insert into jkj_private.exam_activity_logs (employee_id, attempt_id, event_type, details)
  values (p_employee_id, p_attempt_id, p_event_type, coalesce(p_details, '{}'::jsonb));
end;
$fn$;

revoke all on function jkj_private.mask_exam_code(text) from public, anon, authenticated;
revoke all on function jkj_private.log_exam_event(text, uuid, uuid, jsonb) from public, anon, authenticated;

create or replace function public.jkj_portal(action text, payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  viewer uuid := auth.uid();
  attempt jkj_private.attempts%rowtype;
  emp jkj_private.employees%rowtype;
  verified_email text;
  minutes integer;
  marks integer;
  joining_date date;
  question_options jsonb;
  norm_code text;
  new_salt text;
  new_hash bytea;
  new_hint text;
  next_expiry timestamptz;
  next_closes timestamptz;
  current_ts timestamptz := clock_timestamp();
  new_version integer;
begin
  if viewer is null then
    raise sqlstate 'PT401' using message = 'Sign in to continue.';
  end if;

  select lower(email) into verified_email from auth.users where id = viewer and email_confirmed_at is not null;
  if verified_email is null then
    raise sqlstate 'PT403' using message = 'A verified email is required.';
  end if;

  if action like 'admin.%' then
    update jkj_private.admins set user_id = viewer where email = verified_email and user_id is null;
    if not exists (select 1 from jkj_private.admins where user_id = viewer and email = verified_email) then
      raise sqlstate 'PT403' using message = 'Administrator access is required.';
    end if;

    case action
      when 'admin.overview' then
        return jsonb_build_object(
          'questionEditing', true,
          'durationMinutes', (select duration_minutes from jkj_private.settings),
          'examName', (select exam_name from jkj_private.settings),
          'totalMarks', (select total_marks from jkj_private.settings),
          'accessSettings', (
            select jsonb_build_object(
              'accessEnabled', s.access_enabled,
              'hasExamCode', (s.exam_code_hash is not null),
              'examCodeHint', s.exam_code_hint,
              'examCodeVersion', s.exam_code_version,
              'codeUpdatedAt', s.code_updated_at,
              'codeExpiresAt', s.code_expires_at,
              'examClosesAt', s.exam_closes_at
            )
            from jkj_private.settings s
          ),
          'employees', coalesce((select jsonb_agg(jsonb_build_object(
            'id', e.id,
            'name', e.name,
            'code', e.employee_code,
            'department', e.department,
            'joinedOn', e.joined_on,
            'branch', e.branch,
            'designation', e.designation,
            'active', e.active,
            'eligible', e.eligible,
            'examAssigned', e.exam_assigned,
            'attemptId', a.id,
            'attemptNumber', coalesce(a.attempt_number, 0),
            'status', case when a.submitted_at is not null then 'submitted'
              when a.deadline <= current_ts then 'expired'
              when a.id is not null then 'in_progress' else 'not_started' end
          ) order by e.name, e.id) from jkj_private.employees e
          left join jkj_private.attempts a on a.employee_id = e.id and a.is_current), '[]'::jsonb),
          'questions', coalesce((select jsonb_agg(jsonb_build_object(
            'id', q.id, 'english', q.english, 'hindi', q.hindi, 'options', q.options
          ) order by q.position) from jkj_private.questions q where q.active), '[]'::jsonb),
          'activityLogs', coalesce((
            select jsonb_agg(jsonb_build_object(
              'id', l.id,
              'employeeId', l.employee_id,
              'employeeCode', e.employee_code,
              'employeeName', e.name,
              'attemptId', l.attempt_id,
              'eventType', l.event_type,
              'details', l.details,
              'createdAt', l.created_at
            ) order by l.created_at desc, l.id)
            from (
              select * from jkj_private.exam_activity_logs order by created_at desc limit 50
            ) l
            left join jkj_private.employees e on e.id = l.employee_id
          ), '[]'::jsonb)
        );

      when 'admin.addEmployee', 'admin.addEmployeeProfile' then
        if coalesce(length(btrim(payload->>'name')), 0) not between 1 and 120
          or coalesce(upper(btrim(payload->>'code')), '') !~ '^[A-Z0-9-]{1,32}$' then
          raise sqlstate 'PT400' using message = 'Enter a name and a valid employee code.';
        end if;
        if length(btrim(coalesce(payload->>'department', ''))) > 120
          or length(btrim(coalesce(payload->>'branch', ''))) > 120
          or length(btrim(coalesce(payload->>'designation', ''))) > 120 then
          raise sqlstate 'PT400' using message = 'Department, branch, and designation must be at most 120 characters.';
        end if;
        if nullif(payload->>'joinedOn', '') is not null then
          if payload->>'joinedOn' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
            raise sqlstate 'PT400' using message = 'Enter a valid joining date.';
          end if;
          begin
            joining_date := (payload->>'joinedOn')::date;
          exception when datetime_field_overflow or invalid_datetime_format then
            raise sqlstate 'PT400' using message = 'Enter a valid joining date.';
          end;
        end if;
        insert into jkj_private.employees (
          name, employee_code, department, joined_on, branch, designation, active, eligible, exam_assigned
        )
        values (
          btrim(payload->>'name'),
          upper(btrim(payload->>'code')),
          nullif(btrim(payload->>'department'), ''),
          joining_date,
          nullif(btrim(payload->>'branch'), ''),
          nullif(btrim(payload->>'designation'), ''),
          coalesce((payload->>'active')::boolean, true),
          coalesce((payload->>'eligible')::boolean, true),
          coalesce((payload->>'examAssigned')::boolean, true)
        )
        on conflict (employee_code) do nothing;
        if not found then
          raise sqlstate 'PT409' using message = 'This employee code already exists.';
        end if;

      when 'admin.updateEmployee' then
        select * into emp from jkj_private.employees where id::text = payload->>'id' for update;
        if not found then
          raise sqlstate 'PT404' using message = 'Employee not found.';
        end if;
        if payload ? 'name' and coalesce(length(btrim(payload->>'name')), 0) not between 1 and 120 then
          raise sqlstate 'PT400' using message = 'Enter a valid employee name.';
        end if;
        if length(btrim(coalesce(payload->>'department', ''))) > 120
          or length(btrim(coalesce(payload->>'branch', ''))) > 120
          or length(btrim(coalesce(payload->>'designation', ''))) > 120 then
          raise sqlstate 'PT400' using message = 'Department, branch, and designation must be at most 120 characters.';
        end if;
        joining_date := emp.joined_on;
        if payload ? 'joinedOn' then
          if nullif(payload->>'joinedOn', '') is null then
            joining_date := null;
          else
            if payload->>'joinedOn' !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
              raise sqlstate 'PT400' using message = 'Enter a valid joining date.';
            end if;
            begin
              joining_date := (payload->>'joinedOn')::date;
            exception when datetime_field_overflow or invalid_datetime_format then
              raise sqlstate 'PT400' using message = 'Enter a valid joining date.';
            end;
          end if;
        end if;
        update jkj_private.employees
        set name = case when payload ? 'name' then btrim(payload->>'name') else emp.name end,
            department = case when payload ? 'department' then nullif(btrim(payload->>'department'), '') else emp.department end,
            branch = case when payload ? 'branch' then nullif(btrim(payload->>'branch'), '') else emp.branch end,
            designation = case when payload ? 'designation' then nullif(btrim(payload->>'designation'), '') else emp.designation end,
            joined_on = joining_date,
            active = case when payload ? 'active' then coalesce((payload->>'active')::boolean, emp.active) else emp.active end,
            eligible = case when payload ? 'eligible' then coalesce((payload->>'eligible')::boolean, emp.eligible) else emp.eligible end,
            exam_assigned = case when payload ? 'examAssigned' then coalesce((payload->>'examAssigned')::boolean, emp.exam_assigned) else emp.exam_assigned end
        where id = emp.id;

      when 'admin.authorizeRetest' then
        select * into emp from jkj_private.employees where id::text = coalesce(payload->>'employeeId', payload->>'id') for update;
        if not found then
          raise sqlstate 'PT404' using message = 'Employee not found.';
        end if;
        select * into attempt from jkj_private.attempts where employee_id = emp.id and is_current for update;
        if not found then
          raise sqlstate 'PT409' using message = 'This employee has not started an attempt yet.';
        end if;
        if attempt.submitted_at is null and attempt.deadline > current_ts then
          raise sqlstate 'PT409' using message = 'Employee currently has an active in-progress attempt.';
        end if;
        update jkj_private.attempts
        set is_current = false,
            finalized_at = coalesce(finalized_at, submitted_at, deadline)
        where id = attempt.id;
        delete from jkj_private.employee_sessions where employee_id = emp.id;
        perform jkj_private.log_exam_event('retest_authorized', emp.id, attempt.id, jsonb_build_object('authorizedBy', verified_email, 'previousAttemptNumber', attempt.attempt_number));

      when 'admin.setDuration' then
        if coalesce(payload->>'minutes', '') !~ '^[0-9]{1,3}$' then
          raise sqlstate 'PT400' using message = 'Enter a whole number of minutes from 1 to 480.';
        end if;
        minutes := (payload->>'minutes')::integer;
        if minutes not between 1 and 480 then
          raise sqlstate 'PT400' using message = 'Enter a whole number of minutes from 1 to 480.';
        end if;
        if payload ? 'examName' then
          if coalesce(length(btrim(payload->>'examName')), 0) not between 1 and 160 then
            raise sqlstate 'PT400' using message = 'Enter an examination name (1-160 characters).';
          end if;
          update jkj_private.settings set exam_name = btrim(payload->>'examName') where id;
        end if;
        if payload ? 'totalMarks' then
          if coalesce(payload->>'totalMarks', '') !~ '^[0-9]{1,4}$' then
            raise sqlstate 'PT400' using message = 'Enter total marks between 1 and 1000.';
          end if;
          marks := (payload->>'totalMarks')::integer;
          if marks not between 1 and 1000 then
            raise sqlstate 'PT400' using message = 'Enter total marks between 1 and 1000.';
          end if;
          update jkj_private.settings set total_marks = marks where id;
        end if;
        update jkj_private.settings set duration_minutes = minutes where id;

      when 'admin.setAccessSettings', 'admin.setExamCode' then
        if payload ? 'examName' then
          if coalesce(length(btrim(payload->>'examName')), 0) not between 1 and 160 then
            raise sqlstate 'PT400' using message = 'Enter an examination name (1-160 characters).';
          end if;
          update jkj_private.settings set exam_name = btrim(payload->>'examName') where id;
        end if;
        if payload ? 'totalMarks' then
          if coalesce(payload->>'totalMarks', '') !~ '^[0-9]{1,4}$' then
            raise sqlstate 'PT400' using message = 'Enter total marks between 1 and 1000.';
          end if;
          marks := (payload->>'totalMarks')::integer;
          if marks not between 1 and 1000 then
            raise sqlstate 'PT400' using message = 'Enter total marks between 1 and 1000.';
          end if;
          update jkj_private.settings set total_marks = marks where id;
        end if;
        if payload ? 'durationMinutes' then
          if coalesce(payload->>'durationMinutes', '') !~ '^[0-9]{1,3}$' then
            raise sqlstate 'PT400' using message = 'Enter a whole number of minutes from 1 to 480.';
          end if;
          minutes := (payload->>'durationMinutes')::integer;
          if minutes not between 1 and 480 then
            raise sqlstate 'PT400' using message = 'Enter a whole number of minutes from 1 to 480.';
          end if;
          update jkj_private.settings set duration_minutes = minutes where id;
        end if;
        if payload ? 'accessEnabled' then
          update jkj_private.settings
          set access_enabled = coalesce((payload->>'accessEnabled')::boolean, true)
          where id;
          perform jkj_private.log_exam_event('access_toggled', null, null, jsonb_build_object('enabled', coalesce((payload->>'accessEnabled')::boolean, true), 'by', verified_email));
        end if;
        if payload ? 'codeExpiresAt' then
          if nullif(btrim(coalesce(payload->>'codeExpiresAt', '')), '') is null then
            next_expiry := null;
          else
            begin
              next_expiry := (payload->>'codeExpiresAt')::timestamptz;
            exception when invalid_datetime_format or datetime_field_overflow then
              raise sqlstate 'PT400' using message = 'Enter a valid code expiry date and time.';
            end;
          end if;
          update jkj_private.settings set code_expires_at = next_expiry where id;
        end if;
        if payload ? 'examClosesAt' then
          if nullif(btrim(coalesce(payload->>'examClosesAt', '')), '') is null then
            next_closes := null;
          else
            begin
              next_closes := (payload->>'examClosesAt')::timestamptz;
            exception when invalid_datetime_format or datetime_field_overflow then
              raise sqlstate 'PT400' using message = 'Enter a valid examination closing date and time.';
            end;
          end if;
          update jkj_private.settings set exam_closes_at = next_closes where id;
        end if;
        if payload ? 'examCode' and nullif(btrim(coalesce(payload->>'examCode', '')), '') is not null then
          norm_code := upper(btrim(payload->>'examCode'));
          if norm_code !~ '^[A-Z0-9-]{4,32}$' then
            raise sqlstate 'PT400' using message = 'Common exam code must be 4-32 characters (letters, numbers, or hyphens).';
          end if;
          new_salt := replace(gen_random_uuid()::text, '-', '');
          new_hash := sha256(convert_to(new_salt || ':' || norm_code, 'UTF8'));
          new_hint := jkj_private.mask_exam_code(norm_code);
          update jkj_private.settings
          set exam_code_salt = new_salt,
              exam_code_hash = new_hash,
              exam_code_hint = new_hint,
              exam_code_version = exam_code_version + 1,
              code_updated_at = current_ts
          where id
          returning exam_code_version into new_version;
          perform jkj_private.log_exam_event('code_updated', null, null, jsonb_build_object('version', new_version, 'hint', new_hint, 'by', verified_email));
          return jsonb_build_object('examCodeHint', new_hint, 'examCodeVersion', new_version, 'codeUpdatedAt', current_ts);
        end if;

      when 'admin.revokeExamCode' then
        update jkj_private.settings
        set exam_code_salt = null,
            exam_code_hash = null,
            exam_code_hint = null,
            exam_code_version = exam_code_version + 1,
            code_updated_at = current_ts
        where id
        returning exam_code_version into new_version;
        perform jkj_private.log_exam_event('code_revoked', null, null, jsonb_build_object('version', new_version, 'by', verified_email));
        return jsonb_build_object('examCodeVersion', new_version);

      when 'admin.addQuestion', 'admin.editQuestion' then
        if coalesce(length(btrim(payload->>'english')), 0) not between 1 and 1000
          or length(btrim(coalesce(payload->>'hindi', ''))) > 1000
          or jsonb_typeof(payload->'options') is distinct from 'array' then
          raise sqlstate 'PT400' using message = 'Enter an English question and four options.';
        end if;
        if jsonb_array_length(payload->'options') <> 4 or exists (
          select 1 from jsonb_array_elements(payload->'options') as item
          where coalesce(length(btrim(item->>'english')), 0) not between 1 and 500
             or length(btrim(coalesce(item->>'hindi', ''))) > 500
        ) then
          raise sqlstate 'PT400' using message = 'Enter four options in English. Hindi is optional.';
        end if;
        select jsonb_agg(jsonb_build_object(
          'english', btrim(item->>'english'), 'hindi', btrim(coalesce(item->>'hindi', ''))
        ) order by ordinality) into question_options
        from jsonb_array_elements(payload->'options') with ordinality as options(item, ordinality);
        if action = 'admin.addQuestion' then
          insert into jkj_private.questions (english, hindi, options)
          values (btrim(payload->>'english'), btrim(coalesce(payload->>'hindi', '')), question_options);
        else
          update jkj_private.questions
          set english = btrim(payload->>'english'), hindi = btrim(coalesce(payload->>'hindi', '')), options = question_options
          where id::text = payload->>'id' and active;
          if not found then
            raise sqlstate 'PT404' using message = 'That question is no longer active.';
          end if;
        end if;

      when 'admin.removeQuestion' then
        update jkj_private.questions set active = false where id::text = payload->>'id' and active;
        if not found then
          raise sqlstate 'PT404' using message = 'That question is no longer active.';
        end if;

      when 'admin.review' then
        select * into attempt from jkj_private.attempts where id::text = payload->>'id';
        if not found then
          raise sqlstate 'PT404' using message = 'Attempt not found.';
        end if;
        if attempt.submitted_at is null and attempt.deadline > current_ts then
          raise sqlstate 'PT409' using message = 'Answers are available once the exam ends.';
        end if;
        return jsonb_build_object('questions', attempt.questions, 'answers', attempt.answers,
          'submittedAt', attempt.submitted_at, 'deadline', attempt.deadline,
          'employee', (select name from jkj_private.employees where id = attempt.employee_id));

      else raise sqlstate 'PT400' using message = 'Unknown action.';
    end case;
    return '{}'::jsonb;
  end if;

  raise sqlstate 'PT403' using message = 'Use the employee sign-in.';
end;
$function$;

create or replace function public.jkj_employee_portal(
  action text, payload jsonb default '{}'::jsonb, session_token text default null
) returns jsonb
language plpgsql
security definer set search_path = ''
as $function$
declare
  employee jkj_private.employees%rowtype;
  attempt jkj_private.attempts%rowtype;
  settings jkj_private.settings%rowtype;
  answer_question jsonb;
  option_index integer;
  minutes integer;
  total_active_questions integer;
  exam_questions jsonb;
  current_time_at_server timestamptz := clock_timestamp();
  token text;
  lookup_hash bytea;
  norm_emp_code text;
  norm_exam_code text;
  effective_expiry timestamptz;
  rate_key_emp text;
  existing_limit jkj_private.login_rate_limits%rowtype;
  failed_attempts integer;
  next_locked_until timestamptz;
  next_flags jsonb;
  target_q_id text;
  prev_attempt_number integer;
  event_name text;
begin
  select * into settings from jkj_private.settings where id;

  if action = 'exam.login' then
    norm_emp_code := upper(btrim(coalesce(payload->>'employeeCode', payload->>'code', '')));
    norm_exam_code := upper(btrim(coalesce(payload->>'examCode', '')));

    if norm_emp_code !~ '^[A-Z0-9-]{1,32}$' or norm_exam_code !~ '^[A-Z0-9-]{4,32}$' then
      raise sqlstate 'PT400' using message = 'Enter a valid Employee ID and Common Exam Code.';
    end if;

    rate_key_emp := 'emp:' || norm_emp_code;
    select * into existing_limit from jkj_private.login_rate_limits where rate_key = rate_key_emp for update;
    if found and existing_limit.locked_until is not null and existing_limit.locked_until > current_time_at_server then
      perform jkj_private.log_exam_event('login_locked', null, null, jsonb_build_object('employeeCode', norm_emp_code));
      return jsonb_build_object(
        'ok', false,
        'status', 429,
        'error', 'Too many failed login attempts. Access is temporarily locked for 15 minutes. Please try again later or contact HR.'
      );
    end if;

    if not settings.access_enabled then
      perform jkj_private.log_exam_event('login_denied', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'access_disabled'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'Examination access is currently disabled. Please contact HR.'
      );
    end if;

    if settings.exam_code_hash is null or settings.exam_code_salt is null then
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'Examination access code has not been configured yet. Please contact HR.'
      );
    end if;

    effective_expiry := least(
      coalesce(settings.code_expires_at, settings.exam_closes_at),
      coalesce(settings.exam_closes_at, settings.code_expires_at)
    );
    if effective_expiry is not null and current_time_at_server >= effective_expiry then
      perform jkj_private.log_exam_event('login_failed', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'code_expired'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'This examination code has expired. Please contact HR.'
      );
    end if;

    if sha256(convert_to(settings.exam_code_salt || ':' || norm_exam_code, 'UTF8')) <> settings.exam_code_hash then
      insert into jkj_private.login_rate_limits as limits (rate_key, window_start, attempts, locked_until)
      values (rate_key_emp, current_time_at_server, 1, null)
      on conflict (rate_key) do update
      set window_start = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                              then current_time_at_server else limits.window_start end,
          attempts = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                          then 1 else limits.attempts + 1 end,
          locked_until = case
            when (case when limits.window_start <= current_time_at_server - interval '15 minutes' then 1 else limits.attempts + 1 end) >= 5
              then current_time_at_server + interval '15 minutes'
            else null end
      returning attempts, locked_until into failed_attempts, next_locked_until;

      perform jkj_private.log_exam_event('login_failed', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'invalid_exam_code', 'attempts', failed_attempts));
      if next_locked_until is not null then
        return jsonb_build_object(
          'ok', false,
          'status', 429,
          'error', 'Too many failed login attempts. Access is temporarily locked for 15 minutes. Please try again later or contact HR.'
        );
      end if;
      return jsonb_build_object(
        'ok', false,
        'status', 401,
        'error', 'Invalid Employee ID or Common Exam Code. Check your details and try again.'
      );
    end if;

    select * into employee from jkj_private.employees where upper(employee_code) = norm_emp_code for update;
    if not found then
      insert into jkj_private.login_rate_limits as limits (rate_key, window_start, attempts, locked_until)
      values (rate_key_emp, current_time_at_server, 1, null)
      on conflict (rate_key) do update
      set window_start = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                              then current_time_at_server else limits.window_start end,
          attempts = case when limits.window_start <= current_time_at_server - interval '15 minutes'
                          then 1 else limits.attempts + 1 end,
          locked_until = case
            when (case when limits.window_start <= current_time_at_server - interval '15 minutes' then 1 else limits.attempts + 1 end) >= 5
              then current_time_at_server + interval '15 minutes'
            else null end
      returning attempts, locked_until into failed_attempts, next_locked_until;

      perform jkj_private.log_exam_event('login_failed', null, null, jsonb_build_object('employeeCode', norm_emp_code, 'reason', 'employee_not_found', 'attempts', failed_attempts));
      if next_locked_until is not null then
        return jsonb_build_object(
          'ok', false,
          'status', 429,
          'error', 'Too many failed login attempts. Access is temporarily locked for 15 minutes. Please try again later or contact HR.'
        );
      end if;
      return jsonb_build_object(
        'ok', false,
        'status', 401,
        'error', 'Invalid Employee ID or Common Exam Code. Check your details and try again.'
      );
    end if;

    -- Valid code and valid employee ID: clear rate limit counter
    delete from jkj_private.login_rate_limits where rate_key = rate_key_emp;

    if not employee.active then
      perform jkj_private.log_exam_event('login_denied', employee.id, null, jsonb_build_object('reason', 'inactive'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'Your employee account is inactive. Please contact HR.'
      );
    end if;

    if not employee.eligible or not employee.exam_assigned then
      perform jkj_private.log_exam_event('login_denied', employee.id, null, jsonb_build_object('reason', 'not_assigned_or_ineligible'));
      return jsonb_build_object(
        'ok', false,
        'status', 403,
        'error', 'You are not assigned or eligible for this examination. Please contact HR.'
      );
    end if;

    select * into attempt from jkj_private.attempts where employee_id = employee.id and is_current for update;
    if found then
      if attempt.submitted_at is not null then
        perform jkj_private.log_exam_event('login_denied', employee.id, attempt.id, jsonb_build_object('reason', 'already_submitted'));
        return jsonb_build_object(
          'ok', false,
          'status', 409,
          'error', 'You have already completed this examination. Please contact HR if you require further assistance.'
        );
      end if;
      if current_time_at_server >= attempt.deadline then
        update jkj_private.attempts
        set finalized_at = coalesce(finalized_at, current_time_at_server)
        where id = attempt.id;
        perform jkj_private.log_exam_event('exam_expired_finalized', employee.id, attempt.id, '{}'::jsonb);
        return jsonb_build_object(
          'ok', false,
          'status', 409,
          'error', 'Your examination time has expired and your saved answers have been finalized. Please contact HR if you require further assistance.'
        );
      end if;
    end if;

    -- Single active examination session per employee
    delete from jkj_private.employee_sessions
    where employee_id = employee.id or expires_at <= current_time_at_server;

    token := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
    insert into jkj_private.employee_sessions (token_hash, employee_id, expires_at)
    values (sha256(convert_to(token, 'UTF8')), employee.id, current_time_at_server + interval '12 hours');

    perform jkj_private.log_exam_event(
      case when attempt.id is not null then 'login_resume' else 'login_success' end,
      employee.id,
      attempt.id,
      jsonb_build_object('codeVersion', settings.exam_code_version)
    );

    return jsonb_build_object(
      'token', token,
      'hasInProgressAttempt', (attempt.id is not null),
      'employee', jsonb_build_object(
        'id', employee.id,
        'name', employee.name,
        'code', employee.employee_code,
        'branch', employee.branch,
        'department', employee.department,
        'designation', employee.designation
      )
    );
  end if;

  if coalesce(session_token, '') !~ '^[a-f0-9]{64}$' then
    raise sqlstate 'PT401' using message = 'Sign in to continue.';
  end if;
  lookup_hash := sha256(convert_to(session_token, 'UTF8'));

  if action = 'exam.logout' then
    delete from jkj_private.employee_sessions as sessions where sessions.token_hash = lookup_hash;
    return '{}'::jsonb;
  end if;

  select e.* into employee from jkj_private.employee_sessions as sessions
    join jkj_private.employees e on e.id = sessions.employee_id
    where sessions.token_hash = lookup_hash and sessions.expires_at > current_time_at_server
    for update of e;
  if not found then
    raise sqlstate 'PT401' using message = 'Your session has expired. Sign in again.';
  end if;

  if not employee.active or not employee.eligible or not employee.exam_assigned then
    delete from jkj_private.employee_sessions where employee_id = employee.id;
    raise sqlstate 'PT403' using message = 'Your examination access is no longer active. Please contact HR.';
  end if;

  select * into attempt from jkj_private.attempts where employee_id = employee.id and is_current for update;
  current_time_at_server := clock_timestamp();
  minutes := settings.duration_minutes;
  select count(*) into total_active_questions from jkj_private.questions where active;

  if attempt.id is not null and attempt.submitted_at is null and current_time_at_server >= attempt.deadline and attempt.finalized_at is null then
    update jkj_private.attempts set finalized_at = current_time_at_server where id = attempt.id returning * into attempt;
    perform jkj_private.log_exam_event('exam_expired_finalized', employee.id, attempt.id, '{}'::jsonb);
  end if;

  case action
    when 'exam.status' then
      null;

    when 'exam.start' then
      if attempt.id is null then
        if not coalesce((payload->>'confirmed')::boolean, false) then
          raise sqlstate 'PT400' using message = 'Confirm your employee details and examination instructions before starting.';
        end if;
        if not settings.access_enabled then
          raise sqlstate 'PT403' using message = 'Examination access is currently disabled. Please contact HR.';
        end if;
        effective_expiry := least(
          coalesce(settings.code_expires_at, settings.exam_closes_at),
          coalesce(settings.exam_closes_at, settings.code_expires_at)
        );
        if effective_expiry is not null and current_time_at_server >= effective_expiry then
          raise sqlstate 'PT403' using message = 'This examination has closed. Please contact HR.';
        end if;

        select jsonb_agg(
          jsonb_build_object(
            'id', q.id,
            'english', q.english,
            'hindi', q.hindi,
            'options', (
              select jsonb_agg(
                jsonb_build_object(
                  'english', opt.item->>'english',
                  'hindi', opt.item->>'hindi',
                  'sourceIndex', opt.ord - 1
                )
                order by random()
              )
              from jsonb_array_elements(q.options) with ordinality as opt(item, ord)
            )
          )
          order by random()
        )
        into exam_questions
        from jkj_private.questions q
        where q.active;

        if exam_questions is null then
          raise sqlstate 'PT409' using message = 'No questions are available.';
        end if;

        select coalesce(max(attempt_number), 0) into prev_attempt_number
        from jkj_private.attempts where employee_id = employee.id;

        current_time_at_server := clock_timestamp();
        insert into jkj_private.attempts (
          employee_id, questions, started_at, deadline, attempt_number, is_current, exam_code_version
        )
        values (
          employee.id,
          exam_questions,
          current_time_at_server,
          current_time_at_server + make_interval(mins => minutes),
          prev_attempt_number + 1,
          true,
          settings.exam_code_version
        )
        returning * into attempt;

        perform jkj_private.log_exam_event('exam_started', employee.id, attempt.id, jsonb_build_object('attemptNumber', attempt.attempt_number));
      elsif attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        perform jkj_private.log_exam_event('exam_resumed', employee.id, attempt.id, jsonb_build_object('attemptNumber', attempt.attempt_number));
      end if;

    when 'exam.answer', 'exam.submit', 'exam.flag' then
      if attempt.id is null then
        raise sqlstate 'PT409' using message = 'Start the exam first.';
      end if;
      if attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        if action = 'exam.submit' then
          update jkj_private.attempts
          set submitted_at = current_time_at_server,
              finalized_at = current_time_at_server
          where id = attempt.id returning * into attempt;
          perform jkj_private.log_exam_event('exam_submitted', employee.id, attempt.id, jsonb_build_object('answeredCount', (select count(*) from jsonb_object_keys(attempt.answers))));
        elsif action = 'exam.flag' then
          target_q_id := payload->>'questionId';
          select item into answer_question from jsonb_array_elements(attempt.questions) as item
            where item->>'id' = target_q_id;
          if answer_question is null then
            raise sqlstate 'PT400' using message = 'Choose a valid question.';
          end if;
          if coalesce(attempt.review_flags, '[]'::jsonb) @> to_jsonb(target_q_id) then
            select coalesce(jsonb_agg(elem), '[]'::jsonb) into next_flags
            from jsonb_array_elements_text(coalesce(attempt.review_flags, '[]'::jsonb)) as elem
            where elem <> target_q_id;
          else
            next_flags := coalesce(attempt.review_flags, '[]'::jsonb) || to_jsonb(target_q_id);
          end if;
          update jkj_private.attempts set review_flags = next_flags
            where id = attempt.id returning * into attempt;
        else
          select item into answer_question from jsonb_array_elements(attempt.questions) as item
            where item->>'id' = payload->>'questionId';
          if answer_question is null or coalesce(payload->>'option', '') !~ '^[0-3]$' then
            raise sqlstate 'PT400' using message = 'Choose a valid question and option.';
          end if;
          option_index := (payload->>'option')::integer;
          if answer_question->'options'->option_index is null then
            raise sqlstate 'PT400' using message = 'Choose a valid option.';
          end if;
          update jkj_private.attempts set answers = jsonb_set(
            answers, array[payload->>'questionId'], to_jsonb(option_index)
          ) where id = attempt.id returning * into attempt;
        end if;
      end if;

    when 'exam.logEvent' then
      event_name := btrim(coalesce(payload->>'eventType', ''));
      if event_name not in ('tab_hidden', 'window_blur', 'fullscreen_exit') then
        raise sqlstate 'PT400' using message = 'Invalid activity event.';
      end if;
      if attempt.id is not null and attempt.submitted_at is null and current_time_at_server < attempt.deadline then
        perform jkj_private.log_exam_event('monitor_' || event_name, employee.id, attempt.id, coalesce(payload->'details', '{}'::jsonb));
      end if;

    else raise sqlstate 'PT400' using message = 'Unknown action.';
  end case;

  return jsonb_build_object(
    'name', employee.name,
    'employee', jsonb_build_object(
      'id', employee.id,
      'name', employee.name,
      'code', employee.employee_code,
      'branch', employee.branch,
      'department', employee.department,
      'designation', employee.designation
    ),
    'examName', settings.exam_name,
    'totalQuestions', case when attempt.id is not null then jsonb_array_length(attempt.questions) else total_active_questions end,
    'totalMarks', settings.total_marks,
    'durationMinutes', minutes,
    'serverTime', current_time_at_server,
    'attempt', case when attempt.id is null then null else jsonb_build_object(
      'questions', attempt.questions,
      'answers', attempt.answers,
      'reviewFlags', coalesce(attempt.review_flags, '[]'::jsonb),
      'startedAt', attempt.started_at,
      'deadline', attempt.deadline,
      'status', case when attempt.submitted_at is not null then 'submitted'
        when current_time_at_server >= attempt.deadline then 'expired' else 'in_progress' end
    ) end
  );
end;
$function$;

revoke all on function public.jkj_portal(text, jsonb) from public, anon;
grant execute on function public.jkj_portal(text, jsonb) to authenticated;
revoke all on function public.jkj_employee_portal(text, jsonb, text) from public;
grant execute on function public.jkj_employee_portal(text, jsonb, text) to anon, authenticated;

notify pgrst, 'reload schema';
commit;
