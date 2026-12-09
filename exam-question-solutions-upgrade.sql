-- Apply after exam-back-lock-upgrade.sql. Includes encrypted exam code history.
begin;

create extension if not exists supabase_vault with schema vault;

create table if not exists jkj_private.exam_code_history (
  version integer primary key,
  secret_id uuid not null unique
);
alter table jkj_private.exam_code_history enable row level security;
revoke all on jkj_private.exam_code_history from public, anon, authenticated;

do $upgrade$
begin
  if not exists (
    select 1 from pg_proc
    where oid = 'public.jkj_portal(text,jsonb)'::regprocedure
      and strpos(prosrc, 'jkj_private.jkj_portal_without_code_history') > 0
  ) then
    drop function if exists jkj_private.jkj_portal_without_code_history(text, jsonb);
    alter function public.jkj_portal(text, jsonb) rename to jkj_portal_without_code_history;
    alter function public.jkj_portal_without_code_history(text, jsonb) set schema jkj_private;
  end if;
end
$upgrade$;

revoke all on function jkj_private.jkj_portal_without_code_history(text, jsonb)
  from public, anon, authenticated;

create or replace function public.jkj_portal(action text, payload jsonb default '{}'::jsonb)
returns jsonb
language plpgsql security definer set search_path = ''
as $function$
declare
  result jsonb;
  code_version integer;
  current_code text;
  activity_logs jsonb;
begin
  -- The original RPC verifies the caller and applies its existing validation first.
  result := jkj_private.jkj_portal_without_code_history(action, payload);

  if action in ('admin.setExamCode', 'admin.setAccessSettings')
    and result ? 'examCodeVersion' and nullif(btrim(payload->>'examCode'), '') is not null
  then
    code_version := (result->>'examCodeVersion')::integer;
    insert into jkj_private.exam_code_history(version, secret_id)
    values (code_version, vault.create_secret(upper(btrim(payload->>'examCode'))));
  elsif action = 'admin.overview' and payload->'includeExamCodes' = 'true'::jsonb then
    select secret.decrypted_secret into current_code
    from jkj_private.exam_code_history history
    join vault.decrypted_secrets secret on secret.id = history.secret_id
    where history.version = (result #>> '{accessSettings,examCodeVersion}')::integer
      and (result #>> '{accessSettings,hasExamCode}')::boolean;

    select coalesce(jsonb_agg(
      case when secret.id is not null
        then logs.entry || jsonb_build_object('savedExamCode', secret.decrypted_secret)
        else logs.entry
      end order by logs.position), '[]'::jsonb)
    into activity_logs
    from jsonb_array_elements(result->'activityLogs') with ordinality as logs(entry, position)
    left join jkj_private.exam_code_history history
      on logs.entry->>'eventType' = 'code_updated'
      and history.version::text = logs.entry #>> '{details,version}'
    left join vault.decrypted_secrets secret on secret.id = history.secret_id;

    result := jsonb_set(result, '{activityLogs}', activity_logs);
    result := jsonb_set(result, '{accessSettings,savedExamCode}',
      coalesce(to_jsonb(current_code), 'null'::jsonb));
  end if;

  return result;
end
$function$;

revoke all on function public.jkj_portal(text, jsonb) from public, anon, authenticated;
grant execute on function public.jkj_portal(text, jsonb) to authenticated;

alter table jkj_private.questions
  add column if not exists correct_option smallint check (correct_option between 0 and 3),
  add column if not exists solution_explanation text;

create or replace function jkj_private.jkj_portal_without_code_history(action text, payload jsonb default '{}'::jsonb)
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
  solution_option smallint;
  explanation text;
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
          'questionSolutions', true,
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
            'exitReason', case when a.back_locked_at is not null then 'browser_back' end,
            'status', case when a.back_locked_at is not null then 'not_submitted'
              when a.submitted_at is not null then 'submitted'
              when a.deadline <= current_ts then 'expired'
              when a.id is not null then 'in_progress' else 'not_started' end
          ) order by e.name, e.id) from jkj_private.employees e
          left join jkj_private.attempts a on a.employee_id = e.id and a.is_current), '[]'::jsonb),
          'questions', coalesce((select jsonb_agg(jsonb_build_object(
            'id', q.id, 'english', q.english, 'hindi', q.hindi, 'options', q.options,
            'correctOption', q.correct_option, 'explanation', q.solution_explanation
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

      when 'admin.allowReentry' then
        select * into emp from jkj_private.employees where id::text = payload->>'employeeId' for update;
        if not found then raise sqlstate 'PT404' using message = 'Employee not found.'; end if;
        select * into attempt from jkj_private.attempts where employee_id = emp.id and is_current for update;
        if not found or attempt.back_locked_at is null then
          raise sqlstate 'PT409' using message = 'This attempt is no longer locked.';
        end if;
        update jkj_private.attempts
        set deadline = clock_timestamp() + (attempt.deadline - attempt.back_locked_at), back_locked_at = null
        where id = attempt.id;
        delete from jkj_private.employee_sessions where employee_id = emp.id;
        perform jkj_private.log_exam_event('exam_reentry_allowed', emp.id, attempt.id, jsonb_build_object('authorizedBy', verified_email));

      when 'admin.authorizeRetest' then
        select * into emp from jkj_private.employees where id::text = coalesce(payload->>'employeeId', payload->>'id') for update;
        if not found then
          raise sqlstate 'PT404' using message = 'Employee not found.';
        end if;
        select * into attempt from jkj_private.attempts where employee_id = emp.id and is_current for update;
        if not found then
          raise sqlstate 'PT409' using message = 'This employee has not started an attempt yet.';
        end if;
        if attempt.back_locked_at is not null then
          raise sqlstate 'PT409' using message = 'Use Allow re-entry for this interrupted attempt.';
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
        if payload ? 'correctOption' and payload->'correctOption' <> 'null'::jsonb then
          if jsonb_typeof(payload->'correctOption') <> 'number' or payload->>'correctOption' !~ '^[0-3]$' then
            raise sqlstate 'PT400' using message = 'Select a correct option from A to D.';
          end if;
          solution_option := (payload->>'correctOption')::smallint;
        end if;
        if payload ? 'explanation' and payload->'explanation' <> 'null'::jsonb then
          if jsonb_typeof(payload->'explanation') <> 'string' or length(btrim(payload->>'explanation')) > 2000 then
            raise sqlstate 'PT400' using message = 'Enter a solution explanation of up to 2,000 characters.';
          end if;
          explanation := nullif(btrim(payload->>'explanation'), '');
        end if;
        if action = 'admin.addQuestion' then
          insert into jkj_private.questions (english, hindi, options, correct_option, solution_explanation)
          values (btrim(payload->>'english'), btrim(coalesce(payload->>'hindi', '')), question_options, solution_option, explanation);
        else
          update jkj_private.questions
          set english = btrim(payload->>'english'), hindi = btrim(coalesce(payload->>'hindi', '')), options = question_options,
              correct_option = case when payload ? 'correctOption' then solution_option else questions.correct_option end,
              solution_explanation = case when payload ? 'explanation' then explanation else questions.solution_explanation end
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
        if attempt.back_locked_at is null and attempt.submitted_at is null and attempt.deadline > current_ts then
          raise sqlstate 'PT409' using message = 'Answers are available once the exam ends.';
        end if;
        return jsonb_build_object('questions', attempt.questions, 'answers', attempt.answers,
          'submittedAt', attempt.submitted_at, 'deadline', attempt.deadline,
            'exitReason', case when attempt.back_locked_at is not null then 'browser_back' end,
          'employee', (select name from jkj_private.employees where id = attempt.employee_id));

      else raise sqlstate 'PT400' using message = 'Unknown action.';
    end case;
    return '{}'::jsonb;
  end if;

  raise sqlstate 'PT403' using message = 'Use the employee sign-in.';
end;
$function$;

notify pgrst, 'reload schema';
commit;
